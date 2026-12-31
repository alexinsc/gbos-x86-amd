package org.gbos86.updater.core;

import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/**
 * Plain-Java parsing behind the main page's PC info, memory and storage cards (the app reads the files; CoreTest checks this).
 * Nothing here reads serial numbers or other identifiers.
 */
public final class SysInfo {
    private SysInfo() {}

    /** /proc/meminfo as name to bytes ("MemTotal:  16314916 kB" gives MemTotal = 16314916 * 1024). */
    public static Map<String, Long> meminfo(String text) {
        Map<String, Long> m = new LinkedHashMap<>();
        if (text == null) return m;
        for (String line : text.split("\n")) {
            int c = line.indexOf(':');
            if (c <= 0) continue;
            String[] v = line.substring(c + 1).trim().split("\\s+");
            if (v.length == 0 || v[0].isEmpty()) continue;
            try {
                long n = Long.parseLong(v[0]);
                if (v.length > 1 && v[1].equalsIgnoreCase("kB")) n *= 1024;
                m.put(line.substring(0, c).trim(), n);
            } catch (NumberFormatException ignored) {
                // not a number: skip
            }
        }
        return m;
    }

    /** Memory in bytes: total, available (MemAvailable, or free + cached on old kernels), swap total and free (zram). */
    public static final class Memory {
        public long total, available, swapTotal, swapFree;
        public long used() { return Math.max(0, total - available); }
        public long swapUsed() { return Math.max(0, swapTotal - swapFree); }
        /** Share of RAM in use, 0-1. */
        public float usedFraction() { return total > 0 ? Math.min(1f, used() / (float) total) : 0f; }
    }

    public static Memory memory(String meminfo) {
        Map<String, Long> m = meminfo(meminfo);
        Memory r = new Memory();
        r.total = m.getOrDefault("MemTotal", 0L);
        Long avail = m.get("MemAvailable");
        r.available = avail != null ? avail
                : m.getOrDefault("MemFree", 0L) + m.getOrDefault("Cached", 0L) + m.getOrDefault("Buffers", 0L);
        r.available = Math.min(r.available, r.total);
        r.swapTotal = m.getOrDefault("SwapTotal", 0L);
        r.swapFree = Math.min(m.getOrDefault("SwapFree", 0L), r.swapTotal);
        return r;
    }

    /**
     * The processor's name from /proc/cpuinfo ("model name"; on ARM "Hardware", else "Processor"), with the trademark marks and
     * repeated spaces removed; null if none.
     */
    public static String cpuName(String cpuinfo) {
        if (cpuinfo == null) return null;
        String model = null, hw = null, proc = null;
        for (String line : cpuinfo.split("\n")) {
            int c = line.indexOf(':');
            if (c <= 0) continue;
            String k = line.substring(0, c).trim(), v = line.substring(c + 1).trim();
            if (v.isEmpty()) continue;
            if (k.equals("model name") && model == null) model = v;
            else if (k.equals("Hardware") && hw == null) hw = v;
            else if (k.equals("Processor") && proc == null) proc = v;
        }
        String found = model != null ? model : hw != null ? hw : proc;
        if (found == null) return null;
        return found.replace("(R)", "").replace("(TM)", "").replace("(tm)", "").replaceAll("\\s+", " ").trim();
    }

    /**
     * The graphics chip from OpenGL's renderer name: without the driver's words around it ("ANGLE (...)", "Mesa", the list of versions AMD's
     * driver adds). null if there is none.
     */
    public static String gpuName(String renderer) {
        if (renderer == null || renderer.trim().isEmpty()) return null;
        String s = renderer.trim();
        java.util.regex.Matcher v = java.util.regex.Pattern.compile("Vulkan [0-9.]+ \\((.+) \\(0x[0-9A-Fa-f]+\\)\\)").matcher(s);
        if (v.find()) s = v.group(1);
        else if (s.startsWith("ANGLE (")) {
            String[] p = s.substring(7).split(", ");
            if (p.length > 1) s = p[1];
        }
        s = s.replace("(R)", "").replace("(TM)", "").replaceAll("^Mesa ", "").replaceAll(" \\([^()]*,[^()]*\\)", "");
        return s.replaceAll("\\s+", " ").trim();
    }

    /** The first line of a small file's text. */
    public static String firstLine(String s) {
        int nl = s.indexOf('\n');
        return (nl >= 0 ? s.substring(0, nl) : s).trim();
    }

    /** Uptime as "3 d 4 h", "4 h 12 min" or "12 min". */
    public static String duration(long millis) {
        long min = Math.max(0, millis / 60000), h = min / 60, d = h / 24;
        if (d > 0) return d + " d " + (h % 24) + " h";
        if (h > 0) return h + " h " + (min % 60) + " min";
        return min + " min";
    }

    /** A clock in kHz (cpufreq) as "4.2 GHz" / "800 MHz". */
    public static String clock(long khz) {
        if (khz >= 1_000_000) return String.format(Locale.ROOT, "%.1f GHz", khz / 1_000_000.0);
        return (khz / 1000) + " MHz";
    }

    /** Whole percent of part in total, 0-100 (0 when total is 0). */
    public static int percent(long part, long total) {
        if (total <= 0) return 0;
        return (int) Math.max(0, Math.min(100, Math.round(part * 100.0 / total)));
    }

    /** Formats a temperature in millidegrees C as "48 °C". */
    public static String formatTemp(int milliC) {
        return Math.round(milliC / 1000f) + " °C";
    }

    /**
     * Reads live CPU and GPU temperatures from hwmon (AMD k10temp / amdgpu, falling back to coretemp/zenpower and thermal_zone*).
     * Returns a compact label such as "CPU 48 °C · GPU 44 °C", or null when no sensor is readable.
     */
    public static String readTempC(java.io.File hwmonRoot, java.io.File thermalRoot) {
        int cpu = -1, gpu = -1;
        java.io.File[] hwmons = hwmonRoot == null ? null : hwmonRoot.listFiles();
        if (hwmons != null) {
            java.util.Arrays.sort(hwmons, (a, b) -> a.getName().compareTo(b.getName()));
            for (java.io.File h : hwmons) {
                String n = firstLine(readSmall(new java.io.File(h, "name")));
                if (("k10temp".equals(n) || "coretemp".equals(n) || "zenpower".equals(n)) && cpu < 0) {
                    int v = readMilliC(new java.io.File(h, "temp1_input"));
                    if (v > 0) cpu = v;
                } else if ("amdgpu".equals(n) && gpu < 0) {
                    int v = readMilliC(new java.io.File(h, "temp1_input"));
                    if (v > 0) gpu = v;
                }
            }
        }
        if (cpu < 0 && thermalRoot != null) {
            java.io.File[] zones = thermalRoot.listFiles();
            if (zones != null) {
                java.util.Arrays.sort(zones, (a, b) -> a.getName().compareTo(b.getName()));
                for (java.io.File z : zones) {
                    if (!z.getName().startsWith("thermal_zone")) continue;
                    String t = firstLine(readSmall(new java.io.File(z, "type")));
                    if ("x86_pkg_temp".equals(t) || "acpitz".equals(t) || "soc_dts0".equals(t)) {
                        int v = readMilliC(new java.io.File(z, "temp"));
                        if (v > 0) { cpu = v; break; }
                    }
                }
            }
        }
        if (cpu > 0 && gpu > 0) return "CPU " + formatTemp(cpu) + " · GPU " + formatTemp(gpu);
        if (cpu > 0) return "CPU " + formatTemp(cpu);
        if (gpu > 0) return "GPU " + formatTemp(gpu);
        return null;
    }

    private static int readMilliC(java.io.File f) {
        String s = firstLine(readSmall(f));
        if (s.isEmpty()) return -1;
        try {
            int v = Integer.parseInt(s);
            return v >= 5000 && v <= 130000 ? v : -1;
        } catch (NumberFormatException e) {
            return -1;
        }
    }

    private static String readSmall(java.io.File f) {
        if (f == null || !f.isFile()) return "";
        try (java.io.FileInputStream in = new java.io.FileInputStream(f)) {
            byte[] b = new byte[128];
            int n = in.read(b);
            return n > 0 ? new String(b, 0, n, java.nio.charset.StandardCharsets.UTF_8) : "";
        } catch (Exception e) {
            return "";
        }
    }
}
