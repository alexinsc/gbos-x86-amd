package org.gbos86.icons;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.content.res.Resources;
import android.content.res.TypedArray;
import android.content.res.XmlResourceParser;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Rect;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.Drawable;
import android.os.IBinder;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.UserHandle;
import android.os.UserManager;
import android.system.Os;
import android.system.OsConstants;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Icon packs for Google's launcher (usb/icons.sh runs this with app_process, as root):
 *   render USER PACK DIR     pictures and DIR/plan.txt for the apps the pack covers. Gives up root first: it opens files other people made.
 *                            DIR/state.txt (if there) names what is applied already; those apps get their line, but no new pictures.
 *   apply USER DIR STATE     swap the icons that changed, give back the ones no longer in the plan, write STATE
 *   clear USER STATE         every app's own icon again
 * Exit 3: the user has not unlocked the laptop yet. Exit 4 (apply): render again without state.txt. Each swap is a fabricated overlay on the app's own resources, so the launcher, the taskbar,
 * Settings and the app switcher all show it, and no app is changed.
 */
public final class Main {
    private Main() {}

    /** Part of the stamp: raise it when the pictures come out differently, so that every icon is made again. */
    private static final int STYLE = 1;
    private static final String NAME = "gbos_icon_";
    /** Overlays of a system app from before Android 10 may also touch apps that list what may be overlaid (Chrome, Files, Contacts). */
    private static final String[] OWNERS = {"com.android.cts.ctsshim", "com.android.cts.priv.ctsshim", "com.android.shell"};
    /** An adaptive icon layer is 108 dp, of which the middle 72 are seen. */
    private static final int FULL = 432, SEEN = 288;

    public static void main(String[] a) {
        int code = 0;
        try {
            if (a.length == 4 && a[0].equals("render")) {
                Os.setgid(2000);
                Os.setuid(2000);
                if (Os.getuid() != 2000 || Os.geteuid() != 2000) throw new Exception("could not give up root");
                code = render(context(Integer.parseInt(a[1])), a[2], new File(a[3]));
            } else if (a.length == 4 && a[0].equals("apply")) {
                int user = Integer.parseInt(a[1]);
                code = apply(context(user), user, new File(a[2]), new File(a[3]));
            } else if (a.length == 3 && a[0].equals("clear")) {
                int user = Integer.parseInt(a[1]);
                code = apply(context(user), user, null, new File(a[2]));
            } else {
                System.out.println("usage: render USER PACK DIR | apply USER DIR STATE | clear USER STATE");
                code = 2;
            }
        } catch (Throwable t) {
            Throwable c = t;
            while (c.getCause() != null) c = c.getCause();
            System.out.println("error=" + c.getClass().getSimpleName() + ": " + c.getMessage());
            code = 1;
        }
        System.out.flush();
        System.exit(code);
    }

    private static Context context(int user) throws Exception {
        Looper.prepareMainLooper();
        Class<?> at = Class.forName("android.app.ActivityThread");
        Object t = at.getMethod("systemMain").invoke(null);
        Context c = (Context) at.getMethod("getSystemContext").invoke(t);
        return (Context) Context.class.getMethod("createContextAsUser", UserHandle.class, int.class)
                .invoke(c, UserHandle.getUserHandleForUid(user * 100000), 0);
    }

    private static boolean locked(Context c) { return !c.getSystemService(UserManager.class).isUserUnlocked(); }

    private static Map<String, List<ActivityInfo>> launcherApps(PackageManager pm) {
        Map<String, List<ActivityInfo>> m = new LinkedHashMap<>();
        for (ResolveInfo r : pm.queryIntentActivities(new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), PackageManager.GET_META_DATA))
            m.computeIfAbsent(r.activityInfo.packageName, k -> new ArrayList<>()).add(r.activityInfo);
        return m;
    }

    private static String readText(File f) throws Exception {
        return f != null && f.isFile() ? new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8) : "";
    }

    // ---------------------------------------------------------------- render
    private static int render(Context c, String packName, File dir) throws Exception {
        if (locked(c)) return 3;
        PackageManager pm = c.getPackageManager();
        long packTime = pm.getPackageInfo(packName, 0).lastUpdateTime;
        Pack pack = new Pack(c, packName);
        Map<String, Plan.App> old = Plan.read(readText(new File(dir, "state.txt")));
        Map<String, List<ActivityInfo>> apps = launcherApps(pm);
        StringBuilder plan = new StringBuilder();
        int n = 0, made = 0;
        for (Map.Entry<String, List<ActivityInfo>> e : apps.entrySet()) {
            String pkg = e.getKey();
            if (!pkg.matches(Plan.PKG)) continue;
            Plan.App app = new Plan.App();
            app.pkg = pkg;
            app.stamp = STYLE + "." + Long.toHexString(packTime) + "." + Integer.toHexString(packName.hashCode()) + "."
                    + Long.toHexString(pm.getPackageInfo(pkg, 0).lastUpdateTime);
            Plan.App was = old.get(pkg);
            if (was != null && was.stamp.equals(app.stamp)) { plan.append(was.line()); continue; }
            try {
                Resources own = ownResources(pm, e.getValue().get(0).applicationInfo);
                Drawable first = null;
                for (ActivityInfo ai : e.getValue()) {
                    Drawable d = pack.icon(pkg, ai.name);
                    if (d == null) continue;
                    if (first == null) first = d;
                    Set<Integer> ids = new HashSet<>();
                    ids.add(ai.getIconResource());
                    addDayIcons(own, ai, ids);
                    n = swap(own, pkg, ids, d, dir, n, app);
                }
                if (first == null) continue;                       // the pack does not know this app
                Set<Integer> ids = new HashSet<>();                // the icon Settings shows, when it is another one
                ids.add(e.getValue().get(0).applicationInfo.icon);
                n = swap(own, pkg, ids, first, dir, n, app);
            } catch (Exception | OutOfMemoryError x) {
                System.out.println("  " + pkg + ": " + x);
                app.swaps.clear();
            }
            plan.append(app.line());
            made++;
        }
        png(Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888), new File(dir, "clear.png"));
        Files.write(new File(dir, "plan.txt").toPath(), plan.toString().getBytes(StandardCharsets.UTF_8));
        System.out.println("apps=" + apps.size() + "\npack_icons=" + pack.size() + "\nnew_pictures=" + made);
        return 0;
    }

    /** The app's resources without any overlay: ours would hide the icon's layers. */
    private static Resources ownResources(PackageManager pm, ApplicationInfo from) throws Exception {
        ApplicationInfo ai = new ApplicationInfo(from);
        for (String f : new String[] {"overlayPaths", "resourceDirs"}) {
            java.lang.reflect.Field x = ApplicationInfo.class.getDeclaredField(f);
            x.setAccessible(true);
            x.set(ai, null);
        }
        return pm.getResourcesForApplication(ai);
    }

    /** Google Calendar has one icon for each day of the month, named in the manifest. */
    private static void addDayIcons(Resources r, ActivityInfo ai, Set<Integer> ids) {
        if (ai.metaData == null) return;
        for (String k : ai.metaData.keySet()) {
            if (!k.endsWith(".dynamic_icons") && !k.endsWith(".dynamic_icons_nexus_round")) continue;
            try (TypedArray t = r.obtainTypedArray(ai.metaData.getInt(k))) {
                for (int i = 0; i < t.length() && i < 31; i++) ids.add(t.getResourceId(i, 0));
            } catch (Resources.NotFoundException x) {
                System.out.println("  " + ai.packageName + ": no " + k);
            }
        }
    }

    private static int swap(Resources r, String pkg, Set<Integer> ids, Drawable d, File dir, int n, Plan.App app) throws Exception {
        Map<Double, String> whole = new java.util.HashMap<>();
        String small = null;
        for (int id : ids) {
            if (id == 0) continue;
            LayerPick.Pick p = null;
            try (XmlResourceParser x = r.getXml(id)) {
                p = LayerPick.pick(tree(r, pkg, x));
            } catch (Resources.NotFoundException e) {
                p = null;                                          // a plain picture
            }
            if (p != null) {
                if (!app.swaps.containsKey(p.main)) {
                    String f = whole.get(p.inset);
                    if (f == null) {
                        whole.put(p.inset, f = n++ + ".png");
                        int cut = (int) Math.round(p.inset * FULL / 108);
                        png(Bitmap.createBitmap(picture(d, true), cut, cut, FULL - 2 * cut, FULL - 2 * cut), new File(dir, f));
                    }
                    app.swaps.put(p.main, f);
                }
                for (String h : p.hide) app.swaps.putIfAbsent(h, "clear.png");
                continue;
            }
            LayerPick.Ref self = ref(r, pkg, id);
            if (self == null || !self.usable || app.swaps.containsKey(self.res())) continue;
            if (small == null) { small = n++ + ".png"; png(picture(d, false), new File(dir, small)); }
            app.swaps.put(self.res(), small);
        }
        return n;
    }

    private static LayerPick.Ref ref(Resources r, String pkg, int id) {
        try {
            String p = r.getResourcePackageName(id), t = r.getResourceTypeName(id), n = r.getResourceEntryName(id);
            boolean ours = p.equals(pkg) && (t + "/" + n).matches(Plan.RES) && r.getIdentifier(n, t, p) == id;
            return new LayerPick.Ref(p, t, n, ours);
        } catch (Resources.NotFoundException e) {
            return null;
        }
    }

    private static LayerPick.Node tree(Resources r, String pkg, XmlResourceParser x) throws Exception {
        List<LayerPick.Node> open = new ArrayList<>();
        LayerPick.Node root = null;
        for (int e = x.next(), count = 0; e != XmlResourceParser.END_DOCUMENT && count < 2000; e = x.next(), count++) {
            if (e == XmlResourceParser.START_TAG) {
                LayerPick.Node n = new LayerPick.Node(x.getName());
                for (int i = 0; i < x.getAttributeCount(); i++) {
                    n.attrs.put(x.getAttributeName(i), x.getAttributeValue(i));
                    int id = x.getAttributeResourceValue(i, 0);
                    LayerPick.Ref f = id == 0 ? null : ref(r, pkg, id);
                    if (id != 0) n.refs.put(x.getAttributeName(i), f != null ? f : new LayerPick.Ref("?", "?", "?", false));
                }
                if (open.isEmpty()) root = n; else open.get(open.size() - 1).kids.add(n);
                open.add(n);
            } else if (e == XmlResourceParser.END_TAG) {
                open.remove(open.size() - 1);
            }
        }
        return root;
    }

    /** whole: a full layer, opaque to its edges. Otherwise the drawing alone, for a launcher that puts it on a disc. */
    static Bitmap picture(Drawable d, boolean whole) {
        Bitmap out = Bitmap.createBitmap(FULL, FULL, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(out);
        if (d instanceof AdaptiveIconDrawable) {
            AdaptiveIconDrawable a = (AdaptiveIconDrawable) d;
            if (whole) c.drawColor(Art.WHITE);
            else { c.scale(1.5f, 1.5f, FULL / 2f, FULL / 2f); android.graphics.Path p = new android.graphics.Path();
                p.addCircle(FULL / 2f, FULL / 2f, SEEN / 2f, android.graphics.Path.Direction.CW); c.clipPath(p); }
            for (Drawable l : new Drawable[] {a.getBackground(), a.getForeground()})
                if (l != null) { l.setBounds(0, 0, FULL, FULL); l.draw(c); }
            return out;
        }
        Bitmap in = Bitmap.createBitmap(FULL, FULL, Bitmap.Config.ARGB_8888);
        int iw = d.getIntrinsicWidth(), ih = d.getIntrinsicHeight(), w = FULL, h = FULL;
        if (iw > 0 && ih > 0) { w = FULL * iw / Math.max(iw, ih); h = FULL * ih / Math.max(iw, ih); }
        d.setBounds((FULL - w) / 2, (FULL - h) / 2, (FULL + w) / 2, (FULL + h) / 2);
        d.draw(new Canvas(in));
        int[] px = new int[FULL * FULL];
        in.getPixels(px, 0, FULL, 0, 0, FULL, FULL);
        Art a = Art.look(px, FULL, FULL);
        if (a == null) throw new IllegalArgumentException("the pack's picture is empty");
        if (whole) c.drawColor(a.back);
        float size = !whole ? FULL : a.plate ? SEEN + 4 : SEEN * 0.62f;
        float k = size / Math.max(a.right - a.left, a.bottom - a.top), hw = (a.right - a.left) * k / 2, hh = (a.bottom - a.top) * k / 2, m = FULL / 2f;
        c.drawBitmap(in, new Rect(a.left, a.top, a.right, a.bottom), new android.graphics.RectF(m - hw, m - hh, m + hw, m + hh),
                new android.graphics.Paint(android.graphics.Paint.FILTER_BITMAP_FLAG | android.graphics.Paint.ANTI_ALIAS_FLAG));
        return out;
    }

    private static void png(Bitmap b, File f) throws Exception {
        try (FileOutputStream o = new FileOutputStream(f)) {
            if (!b.compress(Bitmap.CompressFormat.PNG, 100, o)) throw new Exception("cannot write " + f);
        }
        b.recycle();
    }

    // ---------------------------------------------------------------- apply
    private static Object overlays;
    private static Class<?> iface;

    private static void commit(Object builder) throws Exception {
        Object t = builder.getClass().getMethod("build").invoke(builder);
        iface.getMethod("commit", t.getClass()).invoke(overlays, t);
    }

    private static Object transaction() throws Exception {
        return Class.forName("android.content.om.OverlayManagerTransaction$Builder").getConstructor().newInstance();
    }

    /** Ours for this app, whichever owner they were made with: identifier -> switched on for this user. */
    private static Map<Object, Boolean> ours(String pkg, int user) throws Exception {
        Map<Object, Boolean> m = new LinkedHashMap<>();
        for (Object i : (List<?>) iface.getMethod("getOverlayInfosForTarget", String.class, int.class).invoke(overlays, pkg, user))
            if ((NAME + pkg).equals(i.getClass().getMethod("getOverlayName").invoke(i)))
                m.put(i.getClass().getMethod("getOverlayIdentifier").invoke(i), (Boolean) i.getClass().getMethod("isEnabled").invoke(i));
        return m;
    }

    private static void drop(Object id) throws Exception {
        Object b = transaction();
        b.getClass().getMethod("unregisterFabricatedOverlay", id.getClass()).invoke(b, id);
        commit(b);
    }

    private static boolean put(String owner, Plan.App app, File dir, int user) throws Exception {
        Class<?> bc = Class.forName("android.content.om.FabricatedOverlay$Builder");
        Object b = bc.getConstructor(String.class, String.class, String.class).newInstance(owner, NAME + app.pkg, app.pkg);
        List<ParcelFileDescriptor> open = new ArrayList<>();
        try {
            Method set = bc.getMethod("setResourceValue", String.class, ParcelFileDescriptor.class, String.class);
            for (Map.Entry<String, String> e : app.swaps.entrySet()) {
                // written by the part that gave up root: never through a link
                ParcelFileDescriptor f = ParcelFileDescriptor.dup(Os.open(new File(dir, e.getValue()).getPath(), OsConstants.O_RDONLY | OsConstants.O_NOFOLLOW, 0));
                open.add(f);
                set.invoke(b, e.getKey(), f, null);
            }
            Object fo = bc.getMethod("build").invoke(b), id = fo.getClass().getMethod("getIdentifier").invoke(fo);
            Object t = transaction();
            t.getClass().getMethod("registerFabricatedOverlay", fo.getClass()).invoke(t, fo);
            t.getClass().getMethod("setEnabled", id.getClass(), boolean.class, int.class).invoke(t, id, true, user);
            commit(t);
            if (Boolean.TRUE.equals(ours(app.pkg, user).get(id))) return true;
            drop(id);
            return false;
        } finally {
            for (ParcelFileDescriptor f : open) f.close();
        }
    }

    private static int apply(Context c, int user, File dir, File state) throws Exception {
        if (locked(c)) return 3;
        iface = Class.forName("android.content.om.IOverlayManager");
        overlays = Class.forName("android.content.om.IOverlayManager$Stub").getMethod("asInterface", IBinder.class)
                .invoke(null, Class.forName("android.os.ServiceManager").getMethod("getService", String.class).invoke(null, "overlay"));
        PackageManager pm = c.getPackageManager();
        Map<String, Plan.App> plan = Plan.read(readText(dir == null ? null : new File(dir, "plan.txt")));
        Map<String, Plan.App> old = Plan.read(readText(state));
        StringBuilder now = new StringBuilder();
        Set<String> changed = new HashSet<>();
        int on = 0, not = 0, refused = 0;
        // Android lost an overlay we made earlier, and its pictures are gone: the caller has to render everything again
        for (Plan.App app : plan.values()) {
            Plan.App was = old.get(app.pkg);
            if (was != null && was.stamp.equals(app.stamp) && !app.swaps.isEmpty() && !ours(app.pkg, user).containsValue(true)) return 4;
        }
        for (Plan.App app : plan.values()) {
            Plan.App was = old.get(app.pkg);
            boolean same = was != null && was.stamp.equals(app.stamp), done = false;
            Map<Object, Boolean> have = ours(app.pkg, user);
            if (app.swaps.isEmpty()) {
                for (Object id : have.keySet()) { drop(id); changed.add(app.pkg); }
            } else if (same && have.containsValue(true)) {
                done = true;
            } else {
                for (Object id : have.keySet()) drop(id);
                for (String owner : OWNERS) {
                    try {
                        pm.getPackageInfo(owner, PackageManager.MATCH_SYSTEM_ONLY);
                        if (done = put(owner, app, dir, user)) break;
                    } catch (PackageManager.NameNotFoundException e) {
                        continue;
                    } catch (Exception e) {
                        Throwable x = e.getCause() != null ? e.getCause() : e;
                        System.out.println("  " + app.pkg + " (" + owner + "): " + x);
                    }
                }
                if (!done) refused++;
                changed.add(app.pkg);
            }
            if (done) on++; else { not++; app.swaps.clear(); System.out.println("  kept: " + app.pkg); }
            now.append(app.line());
        }
        // everything of ours that the plan does not name: no longer in the pack, or the app is gone
        Map<?, ?> all = (Map<?, ?>) iface.getMethod("getAllOverlays", int.class).invoke(overlays, user);
        for (Object target : all.keySet())
            if (!plan.containsKey((String) target))
                for (Object id : ours((String) target, user).keySet()) { drop(id); changed.add((String) target); }
        File part = new File(state.getPath() + ".part");
        Files.write(part.toPath(), now.toString().getBytes(StandardCharsets.UTF_8));
        if (!part.renameTo(state)) throw new Exception("cannot write " + state);
        refresh(pm, changed);
        if (on == 0 && refused > 1) {                                  // not the apps' fault: forget it, so that the next run tries again
            Files.write(state.toPath(), new byte[0]);
            System.out.println("Android refused all the icons.");
            return 1;
        }
        System.out.println("icons=" + on + "\nkept=" + not + "\nchanged=" + changed.size());
        return 0;
    }

    /**
     * The launcher keeps its own copies of icons and only looks again when a package changed. So one part of each app is set to "enabled" and
     * back to its default (which is enabled): nothing about the app is different afterwards, and it is not stopped.
     */
    private static void refresh(PackageManager pm, Set<String> pkgs) throws InterruptedException {
        List<ComponentName> parts = new ArrayList<>();
        for (String p : pkgs) {
            try {
                PackageInfo i = pm.getPackageInfo(p, PackageManager.GET_ACTIVITIES);
                if (i.activities == null) continue;
                for (ActivityInfo x : i.activities) {
                    ComponentName n = new ComponentName(p, x.name);
                    if (!x.enabled || pm.getComponentEnabledSetting(n) != PackageManager.COMPONENT_ENABLED_STATE_DEFAULT) continue;
                    parts.add(n);
                    break;
                }
            } catch (PackageManager.NameNotFoundException gone) {
                continue;
            }
        }
        for (int s : new int[] {PackageManager.COMPONENT_ENABLED_STATE_ENABLED, PackageManager.COMPONENT_ENABLED_STATE_DEFAULT}) {
            for (ComponentName n : parts) {
                try {
                    pm.setComponentEnabledSetting(n, s, PackageManager.DONT_KILL_APP);
                } catch (RuntimeException e) {
                    System.out.println("  not refreshed: " + n.getPackageName() + ": " + e.getMessage());
                }
            }
            if (!parts.isEmpty()) Thread.sleep(1500);
        }
    }
}
