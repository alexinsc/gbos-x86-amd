package org.gbos86.updater;

import android.app.Activity;
import android.content.Intent;
import android.content.IntentFilter;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.net.wifi.WifiInfo;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES20;
import android.os.BatteryManager;
import android.os.SystemClock;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;

import org.gbos86.updater.core.CpuStats;
import org.gbos86.updater.core.SysInfo;
import org.gbos86.updater.core.Util;
import org.gbos86.updater.ui.Charts;
import org.gbos86.updater.ui.M3;
import org.gbos86.updater.ui.M3Theme;

import java.io.File;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * The home's first page: the laptop at a glance. Everything is read as an app, without root and without serial numbers; what a laptop does
 * not report is hidden. update() is called every 2 s while the page shows. Only the sound and the icons go through the root service.
 */
final class Dashboard {
    private static final File CPU = new File("/sys/devices/system/cpu");
    private static final int KEEP = 31;   // a minute, a value every 2 s
    /** The last minute; it outlives the window (a new size or theme makes the window again). */
    private static final float[] cpuPast = none(), ramPast = none();
    private static long pastAt;

    private final Activity a;
    final LinearLayout view;
    private final SoundCard sound;
    private final LinearLayout iconSlot;
    private IconPacks icons;

    private TextView battery, tempPill, network, uptime, pcGpu, pcMemory, pcBattery, cpuNow, cpuClock, cpuNone, ramSummary, swapText, dataText, sysText;
    private View pcBatteryRow, pcGpuRow;
    private LinearLayout cpuBox, swapBox;
    private Charts.Line cpuLine, ramLine;
    private Charts.Cores coreBars;
    private Charts.Ring ramRing;
    private Charts.Legend ramUsed, ramFree, ramTotal;
    private Charts.Bar swapBar, dataBar, sysBar;

    // the processor is read on its own thread: a clock can take a moment to answer
    private final ExecutorService reader = Executors.newSingleThreadExecutor();
    private final CpuStats stats = new CpuStats();
    private RandomAccessFile stat;
    private boolean statClosed, reading;
    private int[] cpus, cores;
    private int misses;

    Dashboard(Activity a) {
        this.a = a;
        view = new LinearLayout(a);
        view.setOrientation(LinearLayout.VERTICAL);

        ViewGroup pills = M3.buttonRow(a);
        battery = M3.pill(a, R.drawable.ic_battery, M3Theme.GREEN, "");
        tempPill = M3.pill(a, R.drawable.ic_chip, M3Theme.AMBER, "");
        network = M3.pill(a, R.drawable.ic_network, M3Theme.BLUE, "");
        uptime = M3.pill(a, R.drawable.ic_clock, M3Theme.PURPLE, "");
        battery.setVisibility(View.GONE);
        tempPill.setVisibility(View.GONE);
        network.setVisibility(View.GONE);
        pills.addView(battery);
        pills.addView(tempPill);
        pills.addView(network);
        pills.addView(uptime);
        pills.setPadding(0, 0, 0, M3.dp(a, 16));
        view.addView(pills);

        String product = SysInfo.firstLine(readText("/sys/class/dmi/id/product_name"));
        sound = new SoundCard(a, product);
        iconSlot = new LinearLayout(a);
        iconSlot.setOrientation(LinearLayout.VERTICAL);
        View pc = pcCard(product), disk = diskCard(), ram = ramCard(), cpu = cpuCard();
        int n = M3.columns(a);
        if (n == 1) view.addView(column(pc, cpu, disk, sound.card, ram, iconSlot));
        else if (n == 2) view.addView(sideBySide(column(pc, disk, ram), column(cpu, sound.card, iconSlot)));
        else view.addView(sideBySide(column(pc, disk), column(cpu, ram), column(sound.card, iconSlot)));
        new Thread(() -> {
            final String gpu = SysInfo.gpuName(renderer());
            a.runOnUiThread(() -> { if (gpu != null) { pcGpu.setText(gpu); pcGpuRow.setVisibility(View.VISIBLE); } });
        }, "gpu-name").start();
    }

    /** What asks the root service; after the update card's own question, which matters more. */
    void load() {
        sound.load();
        resume();
    }

    /** The icon card again when Settings showed one of its own meanwhile (or the first time). */
    void resume() {
        if (icons != null && IconPacks.isShown(icons)) return;
        icons = IconPacks.dashboard(a);
        iconSlot.removeAllViews();
        iconSlot.addView(icons.card);
    }

    void close() {
        reader.execute(() -> { try { if (stat != null) stat.close(); } catch (Exception e) { /* closed is closed */ } });
        reader.shutdown();
    }

    private LinearLayout sideBySide(View... columns) {
        LinearLayout row = new LinearLayout(a);
        row.setBaselineAligned(false);
        for (int i = 0; i < columns.length; i++) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            if (i > 0) lp.setMarginStart(M3.dp(a, 16));
            row.addView(columns[i], lp);
        }
        return row;
    }

    private LinearLayout column(View... cards) {
        LinearLayout col = new LinearLayout(a);
        col.setOrientation(LinearLayout.VERTICAL);
        for (View c : cards) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            lp.bottomMargin = M3.dp(a, 16);
            col.addView(c, lp);
        }
        return col;
    }

    // ---------------------------------------------------------------- the cards
    private View pcCard(String product) {
        LinearLayout card = M3.card(a, M3Theme.BLUE, R.drawable.ic_laptop, "This PC", model(product));
        TextView cpuRow = row(card, "Processor");
        pcGpu = row(card, "Graphics");
        pcGpuRow = (View) pcGpu.getParent();
        pcGpuRow.setVisibility(View.GONE);
        pcMemory = row(card, "Memory");
        TextView display = row(card, "Display");
        pcBattery = row(card, "Battery");
        pcBatteryRow = (View) pcBattery.getParent();
        pcBatteryRow.setVisibility(View.GONE);
        TextView version = row(card, "Android"), kernel = row(card, "Kernel");

        String cpu = SysInfo.cpuName(readText("/proc/cpuinfo"));
        long max = Math.max(0, CpuStats.number(new File(CPU, "cpu0/cpufreq/cpuinfo_max_freq")));
        cpuRow.setText((cpu != null ? cpu : "Unknown") + "\n" + Runtime.getRuntime().availableProcessors() + " threads" + (max > 0 ? ", up to " + SysInfo.clock(max) : ""));
        version.setText(android.os.Build.VERSION.RELEASE + " (API " + android.os.Build.VERSION.SDK_INT + ")");
        String k = System.getProperty("os.version", "");
        kernel.setText(k.isEmpty() ? "Unknown" : k);
        android.view.Display d = a.getDisplay();
        if (d != null) {
            android.view.Display.Mode m = d.getMode();
            display.setText(m.getPhysicalWidth() + " × " + m.getPhysicalHeight() + ", " + Math.round(m.getRefreshRate()) + " Hz, "
                    + a.getResources().getDisplayMetrics().densityDpi + " dpi");
        }
        return card;
    }

    private View cpuCard() {
        LinearLayout card = M3.card(a, M3Theme.TEAL, R.drawable.ic_chip, "Processor", "The last minute");
        cpuBox = new LinearLayout(a);
        cpuBox.setOrientation(LinearLayout.VERTICAL);
        LinearLayout top = new LinearLayout(a);
        top.setGravity(Gravity.CENTER_VERTICAL);
        cpuNow = M3.headline(a, "…");
        cpuNow.setTextColor(M3Theme.accent(a, M3Theme.TEAL));
        top.addView(cpuNow, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        cpuClock = M3.bodySmall(a, "");
        cpuClock.setGravity(Gravity.END);
        top.addView(cpuClock);
        cpuBox.addView(top);
        cpuLine = new Charts.Line(a, M3Theme.accent(a, M3Theme.TEAL), 104);
        ((LinearLayout.LayoutParams) cpuLine.getLayoutParams()).setMargins(0, M3.dp(a, 8), 0, M3.dp(a, 16));
        cpuBox.addView(cpuLine);
        TextView each = M3.bodySmall(a, "Each core");
        each.setPadding(0, 0, 0, M3.dp(a, 8));
        cpuBox.addView(each);
        coreBars = new Charts.Cores(a, M3Theme.accent(a, M3Theme.TEAL), M3Theme.accentContainer(a, M3Theme.TEAL));
        cpuBox.addView(coreBars);
        card.addView(cpuBox);
        cpuNone = M3.body(a, "This laptop does not show its processor load to apps.");
        cpuNone.setVisibility(View.GONE);
        card.addView(cpuNone);
        return card;
    }

    private View ramCard() {
        int c = M3Theme.accent(a, M3Theme.PURPLE), t = M3Theme.accentContainer(a, M3Theme.PURPLE);
        LinearLayout card = M3.card(a, M3Theme.PURPLE, R.drawable.ic_memory, "RAM", "Memory in use");
        LinearLayout row = new LinearLayout(a);
        row.setGravity(Gravity.CENTER_VERTICAL);
        ramRing = new Charts.Ring(a, "in use", c, t);
        LinearLayout.LayoutParams rlp = (LinearLayout.LayoutParams) ramRing.getLayoutParams();
        rlp.setMarginEnd(M3.dp(a, 24));
        row.addView(ramRing, rlp);
        LinearLayout side = new LinearLayout(a);
        side.setOrientation(LinearLayout.VERTICAL);
        ramUsed = new Charts.Legend(a, c, "Used");
        ramFree = new Charts.Legend(a, t, "Available");
        ramTotal = new Charts.Legend(a, 0, "Total");
        side.addView(ramUsed.view);
        side.addView(ramFree.view);
        side.addView(ramTotal.view);
        row.addView(side, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        card.addView(row);
        ramLine = new Charts.Line(a, c, 64);
        ((LinearLayout.LayoutParams) ramLine.getLayoutParams()).topMargin = M3.dp(a, 16);
        card.addView(ramLine);
        ramSummary = M3.bodySmall(a, "");
        ramSummary.setPadding(0, M3.dp(a, 8), 0, 0);
        card.addView(ramSummary);

        swapBox = new LinearLayout(a);
        swapBox.setOrientation(LinearLayout.VERTICAL);
        swapBox.setPadding(0, M3.dp(a, 16), 0, 0);
        swapBox.addView(M3.titleSmall(a, "Compressed swap (zram)"));
        swapBar = new Charts.Bar(a, c, t);
        ((LinearLayout.LayoutParams) swapBar.getLayoutParams()).topMargin = M3.dp(a, 8);
        swapBox.addView(swapBar);
        swapText = M3.bodySmall(a, "");
        swapText.setPadding(0, M3.dp(a, 8), 0, 0);
        swapBox.addView(swapText);
        swapBox.setVisibility(View.GONE);
        card.addView(swapBox);
        return card;
    }

    private View diskCard() {
        int c = M3Theme.accent(a, M3Theme.GREEN), t = M3Theme.accentContainer(a, M3Theme.GREEN);
        LinearLayout card = M3.card(a, M3Theme.GREEN, R.drawable.ic_disk, "Disk", "Space in use");
        card.addView(M3.titleSmall(a, "Apps and data"));
        dataBar = new Charts.Bar(a, c, t);
        ((LinearLayout.LayoutParams) dataBar.getLayoutParams()).topMargin = M3.dp(a, 8);
        card.addView(dataBar);
        dataText = M3.bodySmall(a, "");
        dataText.setPadding(0, M3.dp(a, 8), 0, M3.dp(a, 16));
        card.addView(dataText);
        card.addView(M3.titleSmall(a, "gbOS86 system"));
        sysBar = new Charts.Bar(a, c, t);
        ((LinearLayout.LayoutParams) sysBar.getLayoutParams()).topMargin = M3.dp(a, 8);
        sysBar.setVisibility(View.GONE);   // shown once the root service gives the partition's size
        card.addView(sysBar);
        sysText = M3.bodySmall(a, "Asking the system ...");
        sysText.setPadding(0, M3.dp(a, 8), 0, 0);
        card.addView(sysText);
        return card;
    }

    /** A label / value line (label 96dp wide, value selectable); returns the value view, whose parent is the line. */
    private TextView row(LinearLayout card, String label) {
        LinearLayout row = new LinearLayout(a);
        row.setPadding(0, M3.dp(a, 4), 0, M3.dp(a, 4));
        TextView l = M3.body(a, label);
        l.setTextColor(M3Theme.onSurfaceVariant(a));
        row.addView(l, new LinearLayout.LayoutParams(M3.dp(a, 96), ViewGroup.LayoutParams.WRAP_CONTENT));
        TextView v = M3.body(a, "…");
        v.setTextIsSelectable(true);
        row.addView(v, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        card.addView(row);
        return v;
    }

    // ---------------------------------------------------------------- every 2 s
    void update() {
        long now = SystemClock.elapsedRealtime();
        if (now - pastAt > 10000) { Arrays.fill(cpuPast, -1f); Arrays.fill(ramPast, -1f); }   // the app was away: do not join the two times
        pastAt = now;
        text(uptime, "Up " + SysInfo.duration(now));
        showBattery();
        showNetwork();
        showMemory();
        showDisk();
        if (!reading) { reading = true; reader.execute(this::readCpu); }
    }

    private void showMemory() {
        SysInfo.Memory m = SysInfo.memory(readText("/proc/meminfo"));
        if (m.total <= 0) { ramSummary.setText("This system does not show its memory to apps."); return; }
        float f = m.usedFraction();
        ramRing.setValue(f);
        ramRing.setContentDescription("Memory " + SysInfo.percent(m.used(), m.total) + "% in use");
        push(ramPast, f);
        ramLine.set(ramPast);
        text(ramUsed.value, Util.size(m.used()));
        text(ramFree.value, Util.size(m.available));
        text(ramTotal.value, Util.size(m.total));
        text(ramSummary, f >= Charts.HIGH ? "Almost full: close apps you are not using." : "The last minute");
        ramSummary.setTextColor(f >= Charts.HIGH ? M3Theme.error(a) : M3Theme.onSurfaceVariant(a));
        text(pcMemory, Util.size(m.total) + " usable");
        swapBox.setVisibility(m.swapTotal > 0 ? View.VISIBLE : View.GONE);
        if (m.swapTotal > 0) {
            swapBar.setValue(m.swapUsed() / (float) m.swapTotal);
            swapBar.setContentDescription("Swap " + SysInfo.percent(m.swapUsed(), m.swapTotal) + "% used");
            text(swapText, Util.size(m.swapUsed()) + " used of " + Util.size(m.swapTotal));
        }
    }

    private void showDisk() {
        try {
            android.os.StatFs st = new android.os.StatFs(android.os.Environment.getDataDirectory().getPath());
            long total = st.getTotalBytes(), free = st.getAvailableBytes(), used = Math.max(0, total - free);
            dataBar.setValue(total > 0 ? used / (float) total : 0f);
            dataBar.setContentDescription("Apps and data " + SysInfo.percent(used, total) + "% used");
            text(dataText, Util.size(used) + " used of " + Util.size(total) + " • " + Util.size(free) + " free");
        } catch (Exception e) {
            text(dataText, "Unknown");
        }
    }

    private void showBattery() {
        Intent b = a.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        int level = b == null ? -1 : b.getIntExtra(BatteryManager.EXTRA_LEVEL, -1), scale = b == null ? 0 : b.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        boolean there = level >= 0 && scale > 0 && b.getBooleanExtra(BatteryManager.EXTRA_PRESENT, true);
        battery.setVisibility(there ? View.VISIBLE : View.GONE);
        pcBatteryRow.setVisibility(battery.getVisibility());
        if (!there) return;
        int st = b.getIntExtra(BatteryManager.EXTRA_STATUS, 0);
        String s = level * 100 / scale + "%" + (st == BatteryManager.BATTERY_STATUS_CHARGING ? ", charging" : st == BatteryManager.BATTERY_STATUS_FULL ? ", full"
                : b.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0 ? ", plugged in" : "");
        text(battery, "Battery " + s);
        int turns = android.os.Build.VERSION.SDK_INT >= 34 ? b.getIntExtra(BatteryManager.EXTRA_CYCLE_COUNT, 0) : 0;
        text(pcBattery, s + (turns > 0 ? "\n" + turns + " charge cycles" : ""));
    }

    private void showNetwork() {
        String s = null;
        try {
            ConnectivityManager cm = a.getSystemService(ConnectivityManager.class);
            NetworkCapabilities n = cm.getNetworkCapabilities(cm.getActiveNetwork());
            if (n == null) s = "Offline";
            else if (n.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                WifiInfo w = n.getTransportInfo() instanceof WifiInfo ? (WifiInfo) n.getTransportInfo() : null;
                int std = w == null ? 0 : w.getWifiStandard();
                s = "Wi-Fi" + (std >= 4 && std <= 6 ? " " + std : std == 8 ? " 7" : "") + (w != null && w.getLinkSpeed() > 0 ? ", " + w.getLinkSpeed() + " Mbps" : "");
            }
            else if (n.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) s = "Network cable";
            else if (n.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) s = "Mobile network";
            else s = "Online";
        } catch (Exception e) {
            // no answer: no pill
        }
        network.setVisibility(s == null ? View.GONE : View.VISIBLE);
        if (s != null) text(network, s);
    }

    /** On the reader's thread. */
    private void readCpu() {
        float[] load = null;
        long khz = 0;
        int degrees = 0;
        String tempLabel = null;
        int[] c = null;
        try {
            if (cpus == null) { cpus = CpuStats.cpus(CPU); cores = CpuStats.cores(CPU, cpus); }
            if (stat == null && !statClosed) {
                try { stat = new RandomAccessFile("/proc/stat", "r"); } catch (Exception e) { statClosed = true; }   // SELinux blocks
            }
            // the file stays open: with SELinux only watching, every opening would be a line in the log
            load = stat != null ? stats.fromStat(readStat()) : stats.fromIdle(CPU, cpus, System.nanoTime() / 1000);
            c = load != null && load.length == cores.length ? cores : null;
            khz = CpuStats.fastest(CPU, cpus);
            degrees = temperature();
            tempLabel = SysInfo.readTempC(new File("/sys/class/hwmon"), new File("/sys/class/thermal"));
        } catch (Exception e) {
            // this round has no answer
        }
        final float[] l = load;
        final int[] co = c;
        final long k = khz;
        final int t = degrees;
        final String tl = tempLabel;
        a.runOnUiThread(() -> showCpu(l, co, k, t, tl));
    }

    private String readStat() throws Exception {
        stat.seek(0);
        byte[] b = new byte[65536];
        int n = 0, r;
        while (n < b.length && (r = stat.read(b, n, b.length - n)) > 0) n += r;
        return new String(b, 0, n, StandardCharsets.US_ASCII);
    }

    private void showCpu(float[] load, int[] c, long khz, int degrees, String tempLabel) {
        reading = false;
        if (tempLabel != null && !tempLabel.isEmpty()) {
            tempPill.setVisibility(View.VISIBLE);
            text(tempPill, tempLabel);
        } else {
            tempPill.setVisibility(View.GONE);
        }
        text(cpuClock, (khz > 0 ? "Fastest core " + SysInfo.clock(khz) : "") + (khz > 0 && degrees > 0 ? "\n" : "") + (degrees > 0 ? degrees + " °C" : ""));
        if (load == null) {
            if (++misses == 4) { cpuBox.setVisibility(View.GONE); cpuNone.setVisibility(View.VISIBLE); }
            return;
        }
        if (misses >= 4) { cpuBox.setVisibility(View.VISIBLE); cpuNone.setVisibility(View.GONE); }
        misses = 0;
        float all = CpuStats.average(load);
        push(cpuPast, all);
        cpuLine.set(cpuPast);
        text(cpuNow, Math.round(all * 100) + "% busy");
        float[] each = c == null ? load : CpuStats.byCore(load, c);
        coreBars.set(each);
        StringBuilder say = new StringBuilder("Busy cores:");
        for (int i = 0; i < each.length; i++) say.append(' ').append(i + 1).append(": ").append(Math.round(each[i] * 100)).append("%.");
        coreBars.setContentDescription(say);
    }

    /** The processor's temperature in °C, 0 when the laptop does not tell apps. */
    private static int temperature() {
        long t = sensor("/sys/class/thermal", "thermal_zone", "type", "temp", "x86_pkg_temp");
        if (t <= 0) t = sensor("/sys/class/hwmon", "hwmon", "name", "temp1_input", "k10temp", "coretemp", "zenpower");
        return t > 1000 && t < 150000 ? Math.round(t / 1000f) : 0;
    }

    private static long sensor(String dir, String prefix, String name, String value, String... wanted) {
        File[] all = new File(dir).listFiles((d, n) -> n.startsWith(prefix));
        if (all != null) for (File f : all) if (Arrays.asList(wanted).contains(SysInfo.firstLine(readText(new File(f, name).getPath())))) return CpuStats.number(new File(f, value));
        return 0;
    }

    /** GBOSSYS from the root service's answer: a bar when it gives the partition's size, else the free space alone. */
    void showSystemPartition(Updater.Info i) {
        if (i == null) return;
        if (i.freeKb < 0) { sysText.setText("Free space unknown."); sysBar.setVisibility(View.GONE); return; }
        String logs = i.logsKb > 0 ? "\nThe logs of the last starts use " + Util.size(i.logsKb * 1024) + "." : "";
        boolean size = i.totalKb > 0 && i.totalKb >= i.freeKb;
        sysBar.setVisibility(size ? View.VISIBLE : View.GONE);
        if (size) {
            long used = i.totalKb - i.freeKb;
            sysBar.setValue(used / (float) i.totalKb);
            sysBar.setContentDescription("gbOS86 system " + SysInfo.percent(used, i.totalKb) + "% used");
            sysText.setText(Util.size(used * 1024) + " used of " + Util.size(i.totalKb * 1024) + " • " + Util.size(i.freeKb * 1024) + " free" + logs);
        } else {
            sysText.setText(Util.size(i.freeKb * 1024) + " free" + logs);
        }
    }

    void noSystemPartition(String why) {
        sysBar.setVisibility(View.GONE);
        sysText.setText(why);
    }

    // ---------------------------------------------------------------- helpers
    /** The laptop's maker and model from the firmware (DMI) when the system lets an app read it, else Android's own name. */
    private static String model(String product) {
        String vendor = SysInfo.firstLine(readText("/sys/class/dmi/id/sys_vendor"));
        if (!product.isEmpty()) {
            if (vendor.toLowerCase(java.util.Locale.ROOT).startsWith("dell")) vendor = "Dell";
            return (vendor.isEmpty() || product.startsWith(vendor) ? "" : vendor + " ") + product;
        }
        String mf = android.os.Build.MANUFACTURER, md = android.os.Build.MODEL;
        return mf.isEmpty() || md.toLowerCase(java.util.Locale.ROOT).startsWith(mf.toLowerCase(java.util.Locale.ROOT)) ? md
                : Character.toUpperCase(mf.charAt(0)) + mf.substring(1) + " " + md;
    }

    /** What the graphics driver calls itself (GL_RENDERER), or null. */
    private static String renderer() {
        EGLDisplay d = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
        int[] n = new int[2];
        if (d == EGL14.EGL_NO_DISPLAY || !EGL14.eglInitialize(d, n, 0, n, 1)) return null;
        EGLConfig[] cf = new EGLConfig[1];
        int[] want = {EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT, EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT, EGL14.EGL_NONE};
        if (!EGL14.eglChooseConfig(d, want, 0, cf, 0, 1, n, 0) || n[0] < 1) return null;
        EGLContext c = EGL14.eglCreateContext(d, cf[0], EGL14.EGL_NO_CONTEXT, new int[] {EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE}, 0);
        EGLSurface s = EGL14.eglCreatePbufferSurface(d, cf[0], new int[] {EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE}, 0);
        String r = null;
        if (EGL14.eglMakeCurrent(d, s, s, c)) r = GLES20.glGetString(GLES20.GL_RENDERER);
        EGL14.eglMakeCurrent(d, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT);
        EGL14.eglDestroySurface(d, s);
        EGL14.eglDestroyContext(d, c);
        EGL14.eglReleaseThread();
        return r;
    }

    private static float[] none() {
        float[] f = new float[KEEP];
        Arrays.fill(f, -1f);
        return f;
    }

    private static void push(float[] past, float v) {
        System.arraycopy(past, 1, past, 0, past.length - 1);
        past[past.length - 1] = v;
    }

    /** Sets a text only when it changed (a new layout every 2 s would undo a selection). */
    private static void text(TextView v, String s) {
        if (!s.contentEquals(v.getText())) v.setText(s);
    }

    /** A small text file (at most 64 KB), or "" if it cannot be read. */
    static String readText(String path) {
        try (java.io.FileInputStream in = new java.io.FileInputStream(path)) {
            byte[] b = new byte[65536];
            int n = 0, r;
            while (n < b.length && (r = in.read(b, n, b.length - n)) > 0) n += r;
            return new String(b, 0, n, StandardCharsets.UTF_8);
        } catch (Exception e) {
            return "";
        }
    }
}
