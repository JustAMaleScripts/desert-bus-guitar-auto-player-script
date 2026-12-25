#!/usr/bin/env python3
"""
guitarfit.py  -  rewrites a .mid so it sounds FULL on Desert Bus Advanced Guitar
                 and carries its own tempo map for sections that exceed 60 FPS.

For Desert Bus Advanced Guitar (6 strings, 20 frets, notes 41..84, ~60 FPS input):
  1. Keeps ALL bass notes by folding notes below 41 up an octave (no silent holes
     like Rush E's 180 missing E2(40) bass beats!). Use --drop-low to discard them.
  2. Folds notes above 84 down an octave into guitar range.
  3. Deduplicates same-tick notes across tracks and uses adaptive chord voicing:
       - slow passages (gap >= 60ms): up to 4 notes (melody + bass + distinct harmony)
       - medium (30..60ms):           up to 3 notes
       - fast runs (< 30ms):          up to 2 notes (stays crisp at 60 FPS)
     Avoids stacking two 80..84 notes (string 0 `N` only) in one chord.
  4. Writes 0xFF 0x51 Set-Tempo events ONLY where consecutive unique onsets are
     closer than --min-dt ms (default 20ms = 50 onsets/sec), and jumps right BACK
     UP to original tempo when the dense run ends.

usage:
  python guitarfit.py "in.mid" [-o out_guitar.mid]
         [--min-dt 20] [--chord 4] [--min-speed 0.40]
         [--merge-ms 6] [--drop-low] [--no-tempo]
"""
import argparse, bisect, os, struct

NOTE_MIN, NOTE_MAX = 41, 84


def read_vlq(d, p):
    v = 0
    while True:
        b = d[p]; p += 1
        v = (v << 7) | (b & 0x7F)
        if b < 0x80:
            return v, p


def vlq(n):
    out = [n & 0x7F]
    n >>= 7
    while n:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    return bytes(reversed(out))


def parse(path):
    d = open(path, "rb").read()
    assert d[:4] == b"MThd", "not a MIDI file"
    hlen = struct.unpack(">I", d[4:8])[0]
    fmt, ntrk, div = struct.unpack(">HHH", d[8:14])
    assert div < 0x8000, "SMPTE division unsupported"
    p = 8 + hlen
    notes, tempos, names = [], [], []
    for _ in range(ntrk):
        if d[p:p + 4] != b"MTrk":
            break
        ln = struct.unpack(">I", d[p + 4:p + 8])[0]
        p += 8
        end, tick, status = p + ln, 0, 0
        while p < end:
            dt, p = read_vlq(d, p)
            tick += dt
            if d[p] >= 0x80:
                status = d[p]; p += 1
            if status == 0xFF:
                mt = d[p]; p += 1
                ml, p = read_vlq(d, p)
                if mt == 0x51 and ml == 3:
                    tempos.append((tick, int.from_bytes(d[p:p + 3], "big")))
                elif mt in (1, 3):
                    names.append(d[p:p + ml].decode("latin1", "replace"))
                p += ml
            elif status in (0xF0, 0xF7):
                ml, p = read_vlq(d, p); p += ml
            else:
                hi, ch = status & 0xF0, status & 0x0F
                d1 = d[p]; p += 1
                d2 = None
                if hi not in (0xC0, 0xD0):
                    d2 = d[p]; p += 1
                if hi == 0x90 and d2 and ch != 9:
                    notes.append((tick, d1, d2))
        p = end
    tempos.sort()
    if not tempos or tempos[0][0] > 0:
        tempos.insert(0, (0, 500000))
    notes.sort()
    return div, notes, tempos, names


def build_seconds(div, tempos):
    segs, t = [], 0.0
    for i, (tk, us) in enumerate(tempos):
        segs.append((tk, t, us))
        if i + 1 < len(tempos):
            t += (tempos[i + 1][0] - tk) * us / 1e6 / div
    keys = [s[0] for s in segs]

    def f(tick):
        i = bisect.bisect_right(keys, tick) - 1
        tk, t0, us = segs[i]
        return t0 + (tick - tk) * us / 1e6 / div
    return f


def tempo_at(tempos, tick):
    us = tempos[0][1]
    for tk, u in tempos:
        if tk <= tick:
            us = u
        else:
            break
    return us


def pick_chord_notes(note_vel_pairs, chord_max):
    """Smart voicing: highest (melody) + lowest (bass) + distinct pitch classes (harmony).
    Avoids stacking two 80..84 notes (string 0 `N` only) into the same chord."""
    best = {}
    for n, v in note_vel_pairs:
        if n not in best or v > best[n]:
            best[n] = v
    if not best:
        return []

    asc = sorted(best.items(), key=lambda x: x[0])
    desc = list(reversed(asc))

    chosen = []
    used_notes = set()
    used_pcs = set()
    str0_only_used = False

    def try_add(n, v):
        nonlocal str0_only_used
        if n in used_notes or len(chosen) >= chord_max:
            return False
        if n >= 80 and str0_only_used:
            return False
        chosen.append((n, v))
        used_notes.add(n)
        used_pcs.add(n % 12)
        if n >= 80:
            str0_only_used = True
        return True

    # 1. melody (highest)
    try_add(desc[0][0], desc[0][1])
    # 2. bass (lowest) if distinct from melody
    if len(asc) > 1 and asc[0][0] != desc[0][0]:
        try_add(asc[0][0], asc[0][1])
    # 3. distinct pitch classes (prefer richer chords over octave doubles), highest first
    for n, v in desc:
        if len(chosen) >= chord_max:
            break
        if (n % 12) not in used_pcs:
            try_add(n, v)
    # 4. fill remaining slots with highest octave doubles if desired
    for n, v in desc:
        if len(chosen) >= chord_max:
            break
        try_add(n, v)
    return chosen


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("input")
    ap.add_argument("-o", "--output")
    ap.add_argument("--min-dt", type=float, default=20.0,
                    help="minimum ms between consecutive onsets before tempo slows down (default 20ms = 50/s)")
    ap.add_argument("--chord", type=int, default=4,
                    help="max notes kept per slow onset (adaptive: 4 slow, 3 med, 2 fast)")
    ap.add_argument("--min-speed", type=float, default=0.40,
                    help="slowest allowed fraction of original tempo (default 0.40)")
    ap.add_argument("--merge-ms", type=float, default=6.0,
                    help="merge near-simultaneous onsets within this many ms (default 6ms)")
    ap.add_argument("--drop-low", action="store_true",
                    help="drop notes below 41 instead of folding them up an octave")
    ap.add_argument("--no-tempo", action="store_true",
                    help="keep original tempo map untouched")
    a = ap.parse_args()

    div, notes, tempos, names = parse(a.input)
    secs0 = build_seconds(div, tempos)
    total0 = secs0(notes[-1][0]) if notes else 0.0
    print(f"input  : {len(notes)} notes, {total0:.1f}s, {len(tempos)} tempo event(s), start BPM {60e6 / tempos[0][1]:.1f}")

    # 1. Fit to guitar range 41..84 (fold low notes UP by default so bass beats never vanish!)
    fitted = []
    folded_low = 0
    for tk, n, v in notes:
        if n < NOTE_MIN:
            if a.drop_low:
                continue
            folded_low += 1
            while n < NOTE_MIN:
                n += 12
        while n > NOTE_MAX:
            n -= 12
        fitted.append((tk, n, v))
    print(f"range  : kept {len(fitted)} notes (folded_low={folded_low}, drop_low={a.drop_low})")

    # 2. Group by onset (same tick or within merge-ms), dedupe across tracks
    onsets = []
    merge_s = a.merge_ms / 1000.0
    for tk, n, v in fitted:
        t = secs0(tk)
        if onsets and (tk == onsets[-1][0] or (t - onsets[-1][1]) < merge_s):
            onsets[-1][2].append((n, v))
        else:
            onsets.append((tk, t, [(n, v)]))

    # Adaptive chord cap per onset based on local spacing (smaller of prev/next gap)
    final = []
    onset_ticks = []
    for i, (tk, t, pairs) in enumerate(onsets):
        dt_prev = (t - onsets[i - 1][1]) if i > 0 else 1.0
        dt_next = (onsets[i + 1][1] - t) if i + 1 < len(onsets) else 1.0
        local_dt = min(dt_prev, dt_next)
        if local_dt >= 0.060:
            cap = a.chord
        elif local_dt >= 0.030:
            cap = min(a.chord, 3)
        else:
            cap = min(a.chord, 2)
        picked = pick_chord_notes(pairs, cap)
        if not picked:
            continue
        onset_ticks.append((tk, t))
        for n, v in picked:
            final.append((tk, n, v))

    print(f"onsets : {len(onset_ticks)} unique onsets, {len(final)} notes (adaptive chord<={a.chord})")

    # 3. Surgical tempo map: ONLY slow down spans where consecutive onsets are closer than --min-dt ms.
    if a.no_tempo or len(onset_ticks) < 2:
        new_tempos = list(tempos)
    else:
        min_dt_s = a.min_dt / 1000.0
        gaps = []
        for i in range(len(onset_ticks) - 1):
            tk0, t0 = onset_ticks[i]
            tk1, t1 = onset_ticks[i + 1]
            dt = max(t1 - t0, 1e-6)
            need = min(1.0, max(a.min_speed, dt / min_dt_s))
            gaps.append((tk0, tk1, t0, t1, need))

        segs = []
        for tk0, tk1, t0, t1, need in gaps:
            if need < 0.999:
                if segs and (t0 - segs[-1][3]) < 0.25:
                    segs[-1][1] = tk1
                    segs[-1][2] = min(segs[-1][2], need)
                    segs[-1][3] = t1
                else:
                    segs.append([tk0, tk1, need, t1])

        events = {tk: us for tk, us in tempos}
        for s_tk, e_tk, fac, _ in segs:
            orig_us = tempo_at(tempos, s_tk)
            slow_us = max(1, min(int(round(orig_us / fac)), 0xFFFFFF))
            events[s_tk] = slow_us
            for tk in list(events.keys()):
                if s_tk < tk < e_tk:
                    events[tk] = max(1, min(int(round(tempo_at(tempos, tk) / fac)), 0xFFFFFF))
            events[e_tk] = tempo_at(tempos, e_tk)

        new_tempos = []
        for tk in sorted(events):
            us = events[tk]
            if not new_tempos or new_tempos[-1][1] != us:
                new_tempos.append((tk, us))

    secs1 = build_seconds(div, new_tempos)
    total1 = secs1(final[-1][0]) if final else 0.0
    bpms = [60e6 / us for _, us in new_tempos]
    final_dts = [secs1(onset_ticks[i + 1][0]) - secs1(onset_ticks[i][0]) for i in range(len(onset_ticks) - 1)]
    min_before = min((onset_ticks[i + 1][1] - onset_ticks[i][1]) for i in range(len(onset_ticks) - 1)) * 1000 if len(onset_ticks) > 1 else 0
    min_after = min(final_dts) * 1000 if final_dts else 0
    print(f"tempo  : {len(new_tempos)} events, BPM {min(bpms):.1f}..{max(bpms):.1f}")
    print(f"timing : min onset gap {min_before:.1f}ms -> {min_after:.1f}ms | length {total0:.1f}s -> {total1:.1f}s")
    for tk, us in new_tempos:
        print(f"  tempo@{secs0(tk):6.2f}s (orig) / {secs1(tk):6.2f}s (new): {60e6 / us:6.1f} BPM")

    # 4. Write format-0 MIDI
    trk = bytearray()
    base = os.path.splitext(os.path.basename(a.input))[0]
    name_bytes = (base + " (guitar fit)").encode("latin1", "replace")
    trk.extend(vlq(0) + b"\xFF\x03" + vlq(len(name_bytes)) + name_bytes)

    ev = [(tk, 0, b"\xFF\x51\x03" + us.to_bytes(3, "big")) for tk, us in new_tempos]
    ln = max(div // 8, 1)
    for tk, n, v in final:
        ev.append((tk, 2, bytes([0x90, n, v])))
        ev.append((tk + ln, 1, bytes([0x80, n, 0])))
    ev.sort(key=lambda e: (e[0], e[1]))
    last = 0
    for tk, _, data in ev:
        trk.extend(vlq(tk - last) + data)
        last = tk
    trk.extend(vlq(0) + b"\xFF\x2F\x00")

    out = a.output or os.path.join(os.path.dirname(os.path.abspath(a.input)), base + "_guitar.mid")
    with open(out, "wb") as f:
        f.write(b"MThd" + struct.pack(">IHHH", 6, 0, 1, div) + b"MTrk" + struct.pack(">I", len(trk)) + bytes(trk))
    print("wrote  :", out)


if __name__ == "__main__":
    main()
