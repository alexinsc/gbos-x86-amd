package org.gbos86.icons;

/** What an icon pack's picture looks like, from its pixels (ARGB, not premultiplied). */
final class Art {
    /** The box around what can be seen. */
    int left, top, right, bottom;
    /** A filled disc, square or anything between: it can take the whole icon. Otherwise a free-standing drawing. */
    boolean plate;
    /** The colour behind the drawing: near a plate's own edge, else white, or dark under a light drawing. */
    int back;

    static final int WHITE = 0xffffffff, DARK = 0xff202124;

    /** null: nothing to see. */
    static Art look(int[] px, int w, int h) {
        Art a = new Art();
        a.left = w; a.top = h; a.right = -1; a.bottom = -1;
        double light = 0, weight = 0;
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            int c = px[y * w + x], al = c >>> 24;
            if (al < 128) continue;
            a.left = Math.min(a.left, x); a.right = Math.max(a.right, x + 1);
            a.top = Math.min(a.top, y); a.bottom = Math.max(a.bottom, y + 1);
            light += (0.299 * (c >> 16 & 255) + 0.587 * (c >> 8 & 255) + 0.114 * (c & 255)) / 255;
            weight++;
        }
        if (a.right < 0) return null;
        double bw = a.right - a.left, bh = a.bottom - a.top, r = Math.min(bw, bh) / 2, cx = (a.left + a.right) / 2.0, cy = (a.top + a.bottom) / 2.0;
        a.back = light / weight > 0.8 ? DARK : WHITE;
        if (Math.max(bw, bh) > Math.min(bw, bh) * 1.12 || r < 8) return a;
        long in = 0, solid = 0, n = 0, sr = 0, sg = 0, sb = 0;
        for (int y = a.top; y < a.bottom; y++) for (int x = a.left; x < a.right; x++) {
            double d = Math.hypot(x + 0.5 - cx, y + 0.5 - cy) / r;
            if (d > 0.95) continue;
            int c = px[y * w + x];
            in++;
            if (c >>> 24 >= 230) solid++;
            if (d > 0.86) { sr += c >> 16 & 255; sg += c >> 8 & 255; sb += c & 255; n++; }
        }
        if (solid >= in * 0.98 && n > 0) {
            a.plate = true;
            a.back = 0xff000000 | (int) (sr / n) << 16 | (int) (sg / n) << 8 | (int) (sb / n);
        }
        return a;
    }
}
