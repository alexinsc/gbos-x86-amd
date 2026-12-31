package org.gbos86.icons;

import org.gbos86.icons.LayerPick.Node;
import org.gbos86.icons.LayerPick.Pick;
import org.gbos86.icons.LayerPick.Ref;

/** The parts of the icon tool that need no Android: which layer is swapped, what a picture looks like, the plan file. */
public final class PlainTest {
    private static int fails;
    private static void is(String what, Object got, Object want) {
        boolean ok = String.valueOf(got).equals(String.valueOf(want));
        if (!ok) fails++;
        System.out.println((ok ? "ok   " : "FAIL ") + what + (ok ? "" : ": " + got + ", expected " + want));
    }
    private static Node n(String name, Object... in) {
        Node x = new Node(name);
        for (Object o : in) {
            if (o instanceof Node) x.kids.add((Node) o);
            else if (((String) o).startsWith("+")) { String[] f = ((String) o).substring(1).split("="); x.attrs.put(f[0], f[1]); }
            else {
                String[] f = ((String) o).split("[=:/]");      // attribute=package:type/name, "!" in front: cannot be found by name
                x.attrs.put(f[0].replace("!", ""), "@");
                x.refs.put(f[0].replace("!", ""), new Ref(f[1], f[2], f[3], !((String) o).startsWith("!") && f[1].equals("a") && !f[2].equals("color")));
            }
        }
        return x;
    }
    private static String pick(Node... layers) {
        Pick p = LayerPick.pick(n("adaptive-icon", (Object[]) layers));
        return p == null ? "none" : p.main + " " + (p.inset > 0 ? Math.round(p.inset * 10) / 10.0 + " " : "") + p.hide;
    }
    private static int[] art(int size, java.util.function.IntBinaryOperator f) {
        int[] p = new int[size * size];
        for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) p[y * size + x] = f.applyAsInt(x, y);
        return p;
    }

    public static void main(String[] args) {
        Node bg = n("background", "drawable=a:color/back");
        is("plain foreground", pick(bg, n("foreground", "drawable=a:mipmap/front")), "mipmap/front []");
        is("a bitmap tag cannot load a swapped picture (Google Photos)", pick(bg, n("foreground", n("bitmap", "src=a:mipmap/front"))), "none");
        is("the first full layer, the rest made clear", pick(bg, n("foreground", n("layer-list", n("item", "drawable=a:mipmap/one"), n("item", "drawable=a:drawable/day")))),
                "mipmap/one [drawable/day]");
        is("a clock: hands made clear", pick(bg, n("foreground", n("layer-list", n("item", "drawable=android:color/transparent"),
                n("item", n("rotate", "drawable=a:mipmap/hour")), n("item", "drawable=a:mipmap/top")))), "mipmap/top []");
        is("a hand above the full layer", pick(bg, n("foreground", n("layer-list", n("item", "drawable=a:mipmap/top"), n("item", n("rotate", "drawable=a:mipmap/hour"))))),
                "mipmap/top [mipmap/hour]");
        is("a drawing under a full layer does not matter", pick(bg, n("foreground", n("layer-list", n("item", n("vector")), n("item", "drawable=a:mipmap/banner")))), "mipmap/banner []");
        is("a drawing above it does", pick(bg, n("foreground", n("layer-list", n("item", "drawable=a:mipmap/x"), n("item", n("vector"))))), "none");
        is("empty foreground: the background", pick(n("background", n("layer-list", n("item", "drawable=android:color/white"), n("item", "drawable=a:mipmap/art"))),
                n("foreground", "drawable=android:color/transparent")), "mipmap/art []");
        is("name lost by the app's builder", pick(bg, n("foreground", "!drawable=a:mipmap/gone")), "none");
        is("inset layer is too small", pick(bg, n("foreground", n("inset", "drawable=a:drawable/x", "+inset=30.0%"))), "none");
        is("placed item is too small", pick(bg, n("foreground", n("layer-list", n("item", "drawable=a:drawable/x", "+top=20.0dip")))), "none");
        is("a layer drawn a little inside the edge (YouTube)", pick(n("background", n("layer-list", n("item", "drawable=android:color/white"),
                n("item", "drawable=a:mipmap/art", "+left=8.5dip", "+top=8.5dip", "+right=8.5dip", "+bottom=8.5dip"))), n("foreground", "drawable=android:color/transparent")), "mipmap/art 8.5 []");
        is("inset by a share", pick(bg, n("foreground", n("inset", "drawable=a:drawable/x", "+inset=16.0%"))), "drawable/x 17.3 []");
        is("inset in an inset item is too small", pick(bg, n("foreground", n("layer-list", n("item", n("inset", "drawable=a:drawable/x", "+inset=16.0%"), "+left=8.0dip", "+top=8.0dip",
                "+right=8.0dip", "+bottom=8.0dip")))), "none");
        is("the same picture twice", pick(bg, n("foreground", n("layer-list", n("item", "drawable=a:drawable/x"), n("item", "drawable=a:drawable/x")))), "none");
        is("not an adaptive icon", LayerPick.pick(n("vector")), "null");

        Art a = Art.look(art(200, (x, y) -> Math.hypot(x - 99.5, y - 99.5) < 90 ? 0xff336699 : 0), 200, 200);
        is("disc", a.plate + " " + Integer.toHexString(a.back) + " " + a.left + "-" + a.right, "true ff336699 10-190");
        a = Art.look(art(200, (x, y) -> x > 20 && x < 180 && y > 20 && y < 180 ? 0xffaa0000 : 0), 200, 200);
        is("square", a.plate, true);
        a = Art.look(art(200, (x, y) -> Math.abs(x - 100) < 12 || Math.abs(y - 100) < 12 ? 0xffaa0000 : 0), 200, 200);
        is("cross: free drawing on white", a.plate + " " + Integer.toHexString(a.back), "false ffffffff");
        a = Art.look(art(200, (x, y) -> Math.abs(x - 100) < 12 || Math.abs(y - 100) < 12 ? 0xffffffff : 0), 200, 200);
        is("white cross: on dark", Integer.toHexString(a.back), "ff202124");
        a = Art.look(art(200, (x, y) -> y > 70 && y < 130 ? 0xff0000aa : 0), 200, 200);
        is("wide bar is no plate", a.plate, false);
        a = Art.look(art(200, (x, y) -> { double d = Math.hypot(x - 99.5, y - 99.5); return d < 80 ? 0xff10a010 : d < 98 ? 0x30000000 : 0; }), 200, 200);
        is("a soft shadow does not count", a.plate + " " + a.left, "true 20");
        is("nothing to see", Art.look(new int[400], 20, 20), "null");

        is("plan: round trip", Plan.read("com.a.b\t1.2.-3.4\tmipmap/x=0.png\tdrawable/y=clear.png\ncom.c.d\t1\n").values().stream().map(Plan.App::line).reduce("", String::concat),
                "com.a.b\t1.2.-3.4\tmipmap/x=0.png\tdrawable/y=clear.png\ncom.c.d\t1\n");
        is("plan: a path is refused", Plan.read("com.a.b\t1\tmipmap/x=../../secret\ncom.a.b\t1\tmipmap/x=/etc/passwd\ncom.a.b\t1\tstring/x=0.png\n../x\t1\n").size(), 0);
        if (fails > 0) { System.out.println(fails + " failed"); System.exit(1); }
    }
}
