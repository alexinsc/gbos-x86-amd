package org.gbos86.icons;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Which resource of an app's adaptive icon takes the new picture. Android can swap a resource for a picture (a fabricated overlay), not for an
 * XML file, and a launcher shrinks a plain picture onto a white disc. So the icon's own XML stays, and one layer of it that covers all that is seen becomes the
 * picture. The picture is opaque: what lies under it does not matter, what lies over it has to be made transparent.
 */
final class LayerPick {
    private LayerPick() {}

    /** A resource an attribute points to. usable: a picture of the app itself that can be found again by its name. */
    static final class Ref {
        final String pkg, type, name;
        final boolean usable;
        Ref(String pkg, String type, String name, boolean usable) { this.pkg = pkg; this.type = type; this.name = name; this.usable = usable; }
        String res() { return type + "/" + name; }
        boolean clear() { return pkg.equals("android") && type.equals("color") && name.equals("transparent"); }
    }

    static final class Node {
        final String name;
        final Map<String, Ref> refs = new LinkedHashMap<>();
        final Map<String, String> attrs = new LinkedHashMap<>();
        final List<Node> kids = new ArrayList<>();
        Node(String name) { this.name = name; }
        Node kid(String n) { for (Node k : kids) if (k.name.equals(n)) return k; return null; }
    }

    static final class Pick {
        String main;
        /** How far inside the 108 dp layer it is drawn, in dp, on every side. */
        double inset;
        final List<String> hide = new ArrayList<>();
    }

    /** One thing drawn, bottom first. ref null: drawn by the XML itself, cannot be changed. inset: as in Pick, NO = placed in some other way. */
    private static final class Slot {
        final Ref ref;
        final double inset;
        Slot(Ref ref, double inset) { this.ref = ref; this.inset = inset; }
    }
    private static final double NO = 1000, UNSEEN = 18.2;          // of the 108 dp, 18 on each side are never seen

    /** null: this icon has no layer that can take the picture. */
    static Pick pick(Node icon) {
        if (icon == null || !icon.name.equals("adaptive-icon")) return null;
        List<Slot> fg = slots(icon.kid("foreground"));
        if (!fg.isEmpty()) return choose(fg);
        return choose(slots(icon.kid("background")));
    }

    private static Pick choose(List<Slot> s) {
        int from = 0;
        for (int i = 0; i < s.size(); i++) if (s.get(i).ref == null) from = i + 1;
        for (int i = from; i < s.size(); i++) {
            if (s.get(i).inset > UNSEEN) continue;
            Pick p = new Pick();
            p.main = s.get(i).ref.res();
            p.inset = s.get(i).inset;
            for (int k = i + 1; k < s.size(); k++) {
                String r = s.get(k).ref.res();
                if (r.equals(p.main)) return null;
                if (!p.hide.contains(r)) p.hide.add(r);
            }
            return p;
        }
        return null;
    }

    private static List<Slot> slots(Node layer) {
        List<Slot> out = new ArrayList<>();
        if (layer != null) walk(layer, 0, out);
        return out;
    }

    private static final List<String> SIDES = List.of("left", "top", "right", "bottom"), PLACED = List.of("width", "height", "start", "end", "gravity",
            "insetLeft", "insetTop", "insetRight", "insetBottom");

    /** "8.5dip" or "16.7%" of the layer -> dp; anything else: NO. */
    private static double dp(String v) {
        if (v == null || !v.matches("[0-9.]+(dip|dp|%)")) return NO;
        try {
            double n = Double.parseDouble(v.replaceAll("[^0-9.]", ""));
            return v.endsWith("%") ? n * 1.08 : n;
        } catch (NumberFormatException e) {
            return NO;
        }
    }

    private static double inset(Node n) {
        for (String a : n.attrs.keySet()) if (PLACED.contains(a)) return NO;
        if (n.name.equals("inset")) return dp(n.attrs.get("inset"));
        String l = n.attrs.get("left");
        for (String side : SIDES) if (!java.util.Objects.equals(n.attrs.get(side), l)) return NO;
        return l == null ? 0 : dp(l);
    }

    private static void walk(Node n, double in, List<Slot> out) {
        switch (n.name) {
            case "foreground": case "background": case "layer-list": break;
            case "item": case "inset": in += inset(n); break;
            case "rotate": case "scale": in = NO; break;
            default: out.add(new Slot(null, NO)); return;          // vector, shape, selector; and bitmap, which cannot load a swapped picture
        }
        Ref r = n.refs.get("drawable");
        if (r != null) {
            if (!r.clear()) out.add(r.usable ? new Slot(r, in) : new Slot(null, NO));
            return;
        }
        for (Node k : n.kids) walk(k, in, out);
    }
}
