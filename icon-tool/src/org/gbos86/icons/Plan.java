package org.gbos86.icons;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * plan.txt (render writes it, apply checks it) and state.txt (what was applied), one app per line, tab separated:
 *   package, stamp (app + pack version), then resource=picture ...            picture: a file name in the same folder
 * A package with no resource: the pack has an icon for it, but the app gives us nothing to swap.
 */
final class Plan {
    private Plan() {}

    static final String PKG = "[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+", RES = "(drawable|mipmap)/[A-Za-z0-9_.$]{1,200}", PNG = "[0-9]{1,5}\\.png|clear\\.png";

    static final class App {
        String pkg, stamp;
        final Map<String, String> swaps = new LinkedHashMap<>();
        String line() {
            StringBuilder b = new StringBuilder(pkg).append('\t').append(stamp);
            for (Map.Entry<String, String> e : swaps.entrySet()) b.append('\t').append(e.getKey()).append('=').append(e.getValue());
            return b.append('\n').toString();
        }
    }

    /** Lines that are not exactly in the format are dropped. */
    static Map<String, App> read(String text) {
        Map<String, App> m = new LinkedHashMap<>();
        next:
        for (String l : text.split("\n")) {
            String[] f = l.split("\t");
            if (f.length < 2 || !f[0].matches(PKG) || !f[1].matches("[0-9a-f.-]{1,80}")) continue;
            App a = new App();
            a.pkg = f[0]; a.stamp = f[1];
            for (int i = 2; i < f.length; i++) {
                int eq = f[i].indexOf('=');
                if (eq < 0 || !f[i].substring(0, eq).matches(RES) || !f[i].substring(eq + 1).matches(PNG)) continue next;
                a.swaps.put(f[i].substring(0, eq), f[i].substring(eq + 1));
            }
            m.put(a.pkg, a);
        }
        return m;
    }
}
