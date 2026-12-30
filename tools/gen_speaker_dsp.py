#!/usr/bin/env python3
"""Writes speaker DSP profiles usb/audio/dsp/latitude_7320_<profile>.ini and laptop_<profile>.ini.

dsp.ini as Google's audio service (dras, ChromeOS CRAS format, build 17068098) reads it from /vendor/etc/audio/<card dir>/dsp.ini:
  [src] source -> [eq] eq2 -> [comp] drc -> [snk] sink, device=speaker.
  eq2: input_4.. = stages of 8 values (type, Hz, Q, gain dB for the left channel, the same for the right), at most 10 stages
       (dras EQ2::new_from_ini_sequence: len <= 80 and len % 8 == 0). Types (CRAS biquad): 2 highpass, 4 lowshelf,
       5 highshelf, 6 peaking. For highpass the "Q" is the resonance in dB (0 = no peak).
  drc: input_4.. = exactly 25 values (DRCParams::new_from_ini_sequence): emphasis_disabled, then 3 bands, each
       "crossover Hz (0 for the first), enable, threshold dB, knee dB, ratio, attack s, release s, post gain dB".
Both channels get the same filters.
Ported from Stark869/project-dessert-x86 commits 7fbf4f1, 794d1d1, and 822915d (defaulting SPEAKER_PROFILE=off in gbos-x86).
The laptop profiles are for small speakers that sound thin: more from 150 to 400 Hz, less around 3 kHz, and high-pass below
80-150 Hz so small drivers do not rattle. The compressor lowers full-scale post gain (commit 794d1d1) because CRAS DRC adds
automatic makeup gain (~0.6 * full-scale attenuation). movie lifts quiet dialogue and limits loud peaks; music boosts bass
and treble with lighter compression.
Run: python3 tools/gen_speaker_dsp.py   (rewrites the files; tools/test_audio_config.sh checks them)
"""
import os

TABLET = {
    # name: (eq stages [(type, Hz, Q, dB)], drc bands [(crossover Hz, threshold, knee, ratio, attack, release, post gain)])
    "balanced": ([(2, 140, 0.0, 0.0), (6, 220, 1.0, 3.5), (6, 600, 1.4, -2.0), (6, 3000, 1.0, 1.5), (5, 9000, 0.707, 2.0)],
                 [(0, -24, 20, 3.0, 0.005, 0.2, 2.0), (250, -20, 20, 2.0, 0.005, 0.2, 2.0), (2500, -22, 15, 3.0, 0.002, 0.15, 0.5)]),
    "bass":     ([(2, 120, 0.0, 0.0), (6, 190, 0.9, 4.5), (6, 600, 1.4, -2.0), (6, 3000, 1.0, 1.0), (5, 9000, 0.707, 1.5)],
                 [(0, -26, 20, 3.5, 0.005, 0.25, 2.5), (250, -20, 20, 2.0, 0.005, 0.2, 1.5), (2500, -22, 15, 3.0, 0.002, 0.15, 0.0)]),
    "vocal":    ([(2, 170, 0.0, 0.0), (6, 250, 1.0, 1.0), (6, 600, 1.4, -2.5), (6, 2500, 1.0, 3.0), (5, 8000, 0.707, 1.0)],
                 [(0, -24, 20, 2.0, 0.005, 0.2, 0.5), (300, -22, 20, 2.5, 0.005, 0.2, 2.5), (3000, -22, 15, 3.0, 0.002, 0.15, 1.0)]),
    "movie":    ([(2, 140, 0.0, 0.0), (6, 220, 1.0, 3.0), (6, 600, 1.4, -2.0), (6, 2500, 0.9, 2.5), (5, 9000, 0.707, 1.5)],
                 [(0, -34, 20, 3.0, 0.005, 0.35, 0), (250, -34, 20, 2.8, 0.005, 0.35, 0.5), (2500, -34, 20, 3.0, 0.003, 0.3, -1)]),
    "music":    ([(2, 125, 0.0, 0.0), (6, 200, 0.9, 4.5), (6, 600, 1.0, -2.0), (6, 3000, 1.0, 1.0), (5, 8000, 0.707, 3.0)],
                 [(0, -28, 20, 3.0, 0.01, 0.25, 0), (250, -20, 20, 1.8, 0.01, 0.25, 0), (2500, -24, 20, 2.0, 0.005, 0.2, -1.5)]),
}
LAPTOP = {
    "balanced": ([(2, 90, 0.0, 0.0), (4, 220, 0.0, 3.5), (6, 320, 0.8, 2.0), (6, 3000, 0.9, -2.5), (5, 9000, 0.707, 1.0)],
                 [(0, -24, 20, 3.0, 0.005, 0.2, -1.5), (250, -20, 20, 2.0, 0.005, 0.2, -2), (2500, -22, 15, 2.5, 0.002, 0.15, -3.5)]),
    "bass":     ([(2, 80, 0.0, 0.0), (4, 220, 0.0, 5.5), (6, 320, 0.8, 2.0), (6, 3000, 0.9, -3.0), (5, 9000, 0.707, 0.5)],
                 [(0, -26, 20, 4.0, 0.005, 0.25, -0.5), (250, -20, 20, 2.0, 0.005, 0.2, -2.5), (2500, -22, 15, 2.5, 0.002, 0.15, -4)]),
    "vocal":    ([(2, 150, 0.0, 0.0), (6, 300, 0.8, 1.5), (6, 700, 1.4, -1.5), (6, 2200, 1.0, 2.5), (5, 8000, 0.707, 0.5)],
                 [(0, -24, 20, 2.0, 0.005, 0.2, -3), (300, -22, 20, 2.5, 0.005, 0.2, -1), (3000, -22, 15, 3.0, 0.002, 0.15, -3)]),
    "movie":    ([(2, 95, 0.0, 0.0), (4, 220, 0.0, 3.5), (6, 500, 1.2, -1.5), (6, 2400, 0.9, 2.0), (5, 9000, 0.707, 1.0)],
                 [(0, -34, 20, 3.0, 0.005, 0.35, -1), (250, -34, 20, 2.8, 0.005, 0.35, -0.5), (2500, -34, 20, 3.0, 0.003, 0.3, -1.5)]),
    "music":    ([(2, 85, 0.0, 0.0), (4, 200, 0.0, 5.0), (6, 500, 1.0, -1.5), (6, 3000, 0.9, -1.0), (5, 8000, 0.707, 3.0)],
                 [(0, -28, 20, 3.0, 0.01, 0.25, -1), (250, -20, 20, 1.8, 0.01, 0.25, -1), (2500, -24, 20, 2.0, 0.005, 0.2, -2)]),
}


def fmt(v):
    return ("%g" % v)


def ini(laptop, name, eq, drc):
    out = ["; gbos %sspeaker profile: %s (written by tools/gen_speaker_dsp.py, do not edit)" % (laptop, name),
           "[src]", "label=source", "device=speaker", "output_0={w0:0}", "output_1={w0:1}", "",
           "[eq]", "label=eq2", "input_0={w0:0}", "input_1={w0:1}", "output_2={w1:0}", "output_3={w1:1}"]
    vals = []
    for t, f, q, g in eq:
        vals += [t, f, q, g] * 2
    assert len(vals) % 8 == 0 and len(vals) <= 80
    out += ["input_%d=%s" % (4 + i, fmt(v)) for i, v in enumerate(vals)]
    out += ["", "[comp]", "label=drc", "input_0={w1:0}", "input_1={w1:1}", "output_2={w2:0}", "output_3={w2:1}"]
    d = [1]
    for f, thr, knee, ratio, att, rel, post in drc:
        d += [f, 1, thr, knee, ratio, att, rel, post]
    assert len(d) == 25
    out += ["input_%d=%s" % (4 + i, fmt(v)) for i, v in enumerate(d)]
    out += ["", "[snk]", "label=sink", "device=speaker", "input_0={w2:0}", "input_1={w2:1}", ""]
    return "\n".join(out)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    for laptop, start, profiles in (("Latitude 7320 Detachable ", "latitude_7320", TABLET), ("", "laptop", LAPTOP)):
        for name, (eq, drc) in profiles.items():
            p = os.path.join(here, "..", "usb", "audio", "dsp", "%s_%s.ini" % (start, name))
            with open(p, "w", newline="\n") as fh:
                fh.write(ini(laptop, name, eq, drc))
            print(os.path.normpath(p))


if __name__ == "__main__":
    main()
