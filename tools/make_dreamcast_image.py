#!/usr/bin/env python3
"""make_dreamcast_image.py <disc.cue | disc.gdi> [<output folder>]

Turns a GD-ROM dump (a Redump-style .cue with one .bin per track, or a .gdi with its track files) into the two files the Game Bub Dreamcast
core reads on the stock firmware:

  <name>.bin   the whole disc as one raw image: the sector at LBA L (FAD L + 150) at byte L * 2352; the gap
               between the single-density and the high-density area (which starts at LBA 45000) is zeros
  <name>.gdt   4096 bytes, the disc's table: the two tables of contents, the disc type and the sessions as
               the GD-ROM drive reports them, and the mark that tells the core a disc is in

Copy both to the card, in the same folder, and pick the .bin in the menu. A CHD is converted first with
`chdman extractcd -i game.chd -o game.gdi` and this script is run on the .gdi.
"""
import os, re, struct, sys

SEC, HD_LBA = 2352, 45000

def parse_cue(path):
    tracks, hd, cur, fname, used = [], False, None, None, {}
    d = os.path.dirname(os.path.abspath(path))
    for line in open(path, encoding='utf-8', errors='replace'):
        t = line.strip()
        if t.upper().startswith('REM HIGH-DENSITY'): hd = True
        m = re.match(r'FILE\s+"(.*)"\s+BINARY', t, re.I)
        if m: fname = os.path.join(d, m.group(1))
        m = re.match(r'TRACK\s+(\d+)\s+(\S+)', t, re.I)
        if m:
            cur = dict(n=int(m.group(1)), mode=m.group(2).upper(), file=fname, hd=hd, idx={})
            tracks.append(cur)
        m = re.match(r'INDEX\s+(\d+)\s+(\d+):(\d+):(\d+)', t, re.I)
        if m and cur: cur['idx'][int(m.group(1))] = (int(m.group(2)) * 60 + int(m.group(3))) * 75 + int(m.group(4))
        m = re.match(r'PREGAP\s+(\d+):(\d+):(\d+)', t, re.I)       # sectors that are on the disc and not in the file
        if m and cur: cur['gap'] = (int(m.group(1)) * 60 + int(m.group(2))) * 75 + int(m.group(3))
    if not tracks: raise SystemExit('%s: no tracks' % path)
    if not any(t['hd'] for t in tracks): print('note: no "REM HIGH-DENSITY AREA" line, treated as a CD-ROM')
    for t in tracks: used.setdefault(t['file'], []).append(t)
    for f, ts in used.items():
        size = os.path.getsize(f)
        if size % SEC: raise SystemExit('%s: not a multiple of 2352 bytes' % f)
        first = lambda t: t['idx'].get(0, t['idx'].get(1, 0))          # the track's first sector in its file
        for i, t in enumerate(ts):
            t['skip'] = first(t)
            t['sectors'] = (first(ts[i + 1]) if i + 1 < len(ts) else size // SEC) - first(t)
            t['pregap'] = t['idx'].get(1, 0) - first(t)
    for t in tracks:
        if t['mode'] != 'AUDIO' and not t['mode'].endswith('/2352'): raise SystemExit('track %d: %s, need 2352-byte sectors' % (t['n'], t['mode']))
        t['ctrl'] = 0 if t['mode'] == 'AUDIO' else 4
    return tracks

def layout(tracks):
    ld, hd = 0, HD_LBA
    for t in tracks:
        cur = (hd if t['hd'] else ld) + t.get('gap', 0)
        t['lba'], t['start'], t['end'] = cur, cur + t['pregap'], cur + t['sectors']
        if t['hd']: hd = t['end']
        else: ld = t['end']
    return tracks

def parse_gdi(path):
    d, tracks = os.path.dirname(os.path.abspath(path)), []
    for line in [l for l in open(path, encoding='utf-8', errors='replace') if l.strip()][1:]:
        m = re.match(r'\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(?:"(.*)"|(\S+))\s+(\d+)', line)
        if not m: raise SystemExit('%s: cannot read the line %r' % (path, line.strip()))
        n, lba, ctrl, size = (int(m.group(i)) for i in range(1, 5))
        if size != SEC: raise SystemExit('track %d: %d-byte sectors, need 2352' % (n, size))
        f = os.path.join(d, m.group(5) or m.group(6))
        sectors = os.path.getsize(f) // SEC
        tracks.append(dict(n=n, mode='AUDIO' if ctrl == 0 else 'MODE1/2352', ctrl=ctrl, file=f, hd=lba >= HD_LBA, skip=0,
                           sectors=sectors, lba=lba, start=lba, end=lba + sectors))
    if not tracks: raise SystemExit('%s: no tracks' % path)
    return tracks

def toc(tracks, hd):
    area = [t for t in tracks if t['hd'] == hd]
    b = bytearray(b'\xff' * 408)
    be = lambda fad: struct.pack('>I', fad)[1:]
    for t in area: b[(t['n'] - 1) * 4:(t['n'] - 1) * 4 + 4] = bytes([t['ctrl'] << 4 | 1]) + be(t['start'] + 150)
    f, l = area[0], area[-1]
    b[396:400] = bytes([f['ctrl'] << 4 | 1, f['n'], 0, 0])
    b[400:404] = bytes([l['ctrl'] << 4 | 1, l['n'], 0, 0])
    b[404:408] = bytes([l['ctrl'] << 4 | 1]) + be(l['end'] + 150)
    return bytes(b)

def table(tracks):
    b = bytearray(4096)
    hd = any(t['hd'] for t in tracks)
    b[0:408] = toc(tracks, False)
    if hd: b[0x200:0x200 + 408] = toc(tracks, True)
    b[0x400], b[0x401] = (0x80 if hd else 0x10), (2 if hd else 1)
    ses = [(2 if hd else 1, tracks[-1]['end'] + 150), (1, [t for t in tracks if not t['hd']][0]['start'] + 150)]
    if hd: ses.append((2, [t for t in tracks if t['hd']][0]['start'] + 150))
    b[0x402] = len(ses)
    for i, (n, fad) in enumerate(ses): b[0x408 + 4 * i:0x40c + 4 * i] = bytes([n]) + struct.pack('>I', fad)[1:]
    struct.pack_into('<I', b, 0x800, 0)                  # the image starts at LBA 0
    struct.pack_into('<I', b, 0xFFC, 0x44430001)         # "DC", one file
    return bytes(b)

def main():
    if len(sys.argv) not in (2, 3): raise SystemExit(__doc__)
    cue = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) == 3 else os.path.dirname(os.path.abspath(cue))
    name = os.path.splitext(os.path.basename(cue))[0]
    tracks = parse_gdi(cue) if cue.lower().endswith('.gdi') else layout(parse_cue(cue))
    os.makedirs(out, exist_ok=True)
    image = os.path.join(out, name + '.bin')
    if any(os.path.abspath(t['file']) == os.path.abspath(image) for t in tracks):
        raise SystemExit('the output %s is one of the dump\'s own files: give another output folder' % image)
    with open(image, 'wb') as o:
        for t in tracks:
            o.seek(t['lba'] * SEC)
            with open(t['file'], 'rb') as f:
                f.seek(t['skip'] * SEC); left = t['sectors'] * SEC
                while left:
                    blk = f.read(min(left, 1 << 22))
                    if not blk: break
                    o.write(blk); left -= len(blk)
            print('track %2d %-10s %s LBA %6d, INDEX 01 at FAD %6d, %6d sectors' % (t['n'], t['mode'], 'HD' if t['hd'] else 'SD', t['lba'], t['start'] + 150, t['sectors']))
        o.write(bytes(150 * SEC))                        # the lead-out: silence
    open(os.path.join(out, name + '.gdt'), 'wb').write(table(tracks))
    print('wrote %s (%d MB) and %s.gdt' % (image, os.path.getsize(image) >> 20, name))

if __name__ == '__main__': main()
