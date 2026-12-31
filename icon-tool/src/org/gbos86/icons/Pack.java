package org.gbos86.icons;

import android.content.ComponentName;
import android.content.Context;
import android.content.res.Resources;
import android.graphics.drawable.Drawable;
import android.util.Xml;

import org.xmlpull.v1.XmlPullParser;

import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;

/** An installed icon pack in the format every launcher reads: appfilter.xml says which app's activity gets which drawable. */
final class Pack {
    private final Resources res;
    private final String pkg;
    private final Map<String, String> byActivity = new HashMap<>(), byPackage = new HashMap<>();

    Pack(Context c, String pkg) throws Exception {
        this.pkg = pkg;
        res = c.getPackageManager().getResourcesForApplication(pkg);
        int id = res.getIdentifier("appfilter", "xml", pkg);
        if (id != 0) { read(res.getXml(id)); return; }
        int raw = res.getIdentifier("appfilter", "raw", pkg);
        try (InputStream in = raw != 0 ? res.openRawResource(raw) : res.getAssets().open("appfilter.xml")) {
            XmlPullParser x = Xml.newPullParser();
            x.setInput(in, null);
            read(x);
        }
    }

    private void read(XmlPullParser x) throws Exception {
        for (int e = x.next(); e != XmlPullParser.END_DOCUMENT; e = x.next()) {
            if (e != XmlPullParser.START_TAG || !"item".equals(x.getName())) continue;
            String c = x.getAttributeValue(null, "component"), d = x.getAttributeValue(null, "drawable");
            if (c == null || d == null || !c.startsWith("ComponentInfo{") || !c.endsWith("}")) continue;
            ComponentName n = ComponentName.unflattenFromString(c.substring(14, c.length() - 1));
            if (n == null) continue;
            byActivity.putIfAbsent(n.getPackageName() + "/" + n.getClassName(), d);
            byPackage.putIfAbsent(n.getPackageName(), d);
        }
    }

    int size() { return byActivity.size(); }

    /** The pack's picture for this activity, else one it has for the same app, else null. */
    Drawable icon(String app, String activity) {
        for (String d : new String[] {byActivity.get(app + "/" + activity), byPackage.get(app)}) {
            if (d == null) continue;
            int id = res.getIdentifier(d, "drawable", pkg);
            if (id == 0) id = res.getIdentifier(d, "mipmap", pkg);
            try {
                if (id != 0) return res.getDrawableForDensity(id, 640, null);
            } catch (Resources.NotFoundException | OutOfMemoryError e) {
                System.out.println("  picture " + d + " cannot be read");
            }
        }
        return null;
    }
}
