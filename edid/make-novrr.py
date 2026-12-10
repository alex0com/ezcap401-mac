#!/usr/bin/env python3
"""
make-novrr.py: build VRR-free variants of the ezcap401's Default EDID.

  ./ezcap-mac edid-save 0 default.bin          # dump the card's Default table
  python3 edid/make-novrr.py default.bin        # writes the ezcap-*.bin files below
  python3 edid/make-novrr.py --dump FILE        # decode any EDID .bin

Changes made to the Default EDID:
  - HDMI Forum VSDB: VRRmin/VRRmax set to 0 (no HDMI VRR)
  - AMD FreeSync vendor block removed
  - name changed (EZ-NOVRR / EZ-NOVRR40) and product code bumped, so macOS treats
    it as a new display instead of reusing saved settings
  - ezcap-novrr-frl40/32/24.bin also cap Max_FRL_Rate at 40/32/24 Gbps. 40 is
    still enough for 3840x2160@144 8-bit RGB; 32 and 24 are for diagnosing an
    adapter that can't train FRL at higher rates
  - ezcap-tmds.bin advertises no FRL and drops DisplayID timings above 600 MHz,
    leaving every Default mode that classic (TMDS) HDMI can carry
  - ezcap-tmds-1440.bin is ezcap-tmds.bin with 2560x1440@144 as the native
    (preferred) mode, so macOS sends 1440p by default instead of 4K60
  - ezcap-tmds-1440-rgb.bin also drops deep colour, HDR, YCbCr and 4:2:0, so the
    source sends 8-bit RGB like the card's own TMDS tables. 1440p144 at 10-bit
    needs about 744 MHz, past the 600 MHz classic HDMI limit
Everything else (modes, FRL, HDR, audio) is left as is.
"""

import struct, sys

def cta_blocks(blk):
    """Yield (offset, tag, length, ext_tag) for each data block in a CTA extension."""
    dtd = blk[2]; i = 4
    while i < dtd:
        tag = blk[i] >> 5; ln = blk[i] & 0x1f
        yield i, tag, ln, (blk[i+1] if tag == 7 else None)
        i += 1 + ln

def describe_cta(blk):
    out = []
    for i, tag, ln, ext in cta_blocks(blk):
        body = blk[i+1:i+1+ln]
        name = {1:'audio',2:'video',3:'vendor',4:'speaker',7:'extended'}.get(tag, str(tag))
        if tag == 3:
            oui = body[2] << 16 | body[1] << 8 | body[0]
            name = {0x000c03:'HDMI 1.4 VSDB', 0xc45dd8:'HDMI Forum VSDB', 0x00001a:'AMD FreeSync VSDB'}.get(oui, 'vendor %06x' % oui)
            if oui == 0xc45dd8:
                v = body[3:]
                frl = v[3] >> 4
                vrrmin = v[5] & 0x3f if len(v) > 5 else 0
                vrrmax = ((v[5] >> 6) << 8 | v[6]) if len(v) > 6 else 0
                name += ' (max TMDS %d MHz, FRL code %d, ALLM %d, VRR %d-%d)' % (v[1]*5, frl, (v[4]>>1)&1 if len(v)>4 else 0, vrrmin, vrrmax)
        elif tag == 7:
            name = 'extended tag 0x%02x' % ext
        out.append('  @%02x %-60s %s' % (i, name, body.hex(' ')))
    return out

def dtd_desc(t):
    pc = (t[0] | t[1] << 8) * 10  # kHz
    if pc == 0: return None
    ha = t[2] | (t[4] >> 4) << 8; hb = t[3] | (t[4] & 15) << 8
    va = t[5] | (t[7] >> 4) << 8; vb = t[6] | (t[7] & 15) << 8
    hz = pc * 1000 / ((ha + hb) * (va + vb))
    return '%dx%d@%.2f (%.2f MHz)' % (ha, va, hz, pc / 1000)

def dispid_timings(blk):
    out = []
    i = 5; end = 5 + blk[2]
    while i < end:
        tag, rev, ln = blk[i], blk[i+1], blk[i+2]
        if tag == 0 and ln == 0: break
        body = blk[i+3:i+3+ln]
        if tag in (0x03, 0x22):
            unit = 10 if tag == 0x03 else 1
            for k in range(0, ln, 20):
                t = body[k:k+20]
                pc = (t[0] | t[1] << 8 | t[2] << 16) + 1  # units
                pc_khz = pc * unit
                ha = (t[4] | t[5] << 8) + 1; hb = (t[6] | t[7] << 8) + 1
                va = (t[12] | t[13] << 8) + 1; vb = (t[14] | t[15] << 8) + 1
                hz = pc_khz * 1000 / ((ha + hb) * (va + vb))
                out.append('  DisplayID tag %02x: %dx%d@%.2f (%.2f MHz)' % (tag, ha, va, hz, pc_khz / 1000))
        else:
            out.append('  DisplayID tag %02x len %d: %s' % (tag, ln, body.hex(' ')))
        i += 3 + ln
    return out

def dump(e):
    n = 1 + e[126]
    print('blocks:', n)
    b0 = e[:128]
    for k in range(4):
        d = b0[54+18*k:72+18*k]
        if d[0] or d[1]: print('  base DTD', dtd_desc(d))
        else: print('  base descriptor 0x%02x' % d[3], d[5:].hex(' '))
    for b in range(1, n):
        blk = e[b*128:(b+1)*128]
        print('block %d tag %02x checksum %s' % (b, blk[0], 'ok' if sum(blk) % 256 == 0 else 'BAD'))
        if blk[0] == 0x02:
            print('\n'.join(describe_cta(blk)))
            off = blk[2]
            while off + 18 <= 127 and (blk[off] or blk[off+1]):
                print('  CTA DTD', dtd_desc(blk[off:off+18])); off += 18
        elif blk[0] == 0x70:
            print('\n'.join(dispid_timings(blk)))

def fix_checksums(e):
    e = bytearray(e)
    for b in range(len(e) // 128):
        blk = e[b*128:(b+1)*128]
        if blk[0] == 0x70:  # DisplayID section checksum is the byte after the section
            end = 5 + blk[2]
            e[b*128 + end] = (-sum(blk[1:end])) & 0xff
        e[b*128 + 127] = (-sum(e[b*128:b*128+127])) & 0xff
    return bytes(e)


def build(src, name, product, frl=None, max_mhz=None, native_1440=False, rgb8=False):
    e = bytearray(src)
    # Base block: product code (bytes 10-11) and monitor name descriptor (0xFC)
    e[10] = product & 0xff; e[11] = product >> 8
    for k in range(4):
        o = 54 + 18 * k
        if e[o] == 0 and e[o+1] == 0 and e[o+3] == 0xfc:
            txt = name.encode()[:13]
            e[o+5:o+18] = (txt + b'\n' + b' ' * 13)[:13]
    cta = bytearray(e[128:256])
    if rgb8:
        e[0x18] &= ~0x18 & 0xff          # base block: RGB 4:4:4 only
        cta[3] &= ~0x30 & 0xff           # CTA: no YCbCr 4:4:4 / 4:2:2
    keep = []
    for i, tag, ln, ext in cta_blocks(cta):
        body = bytearray(cta[i+1:i+1+ln])
        if rgb8 and tag == 7 and ext in (0x05, 0x06, 0x0f):
            continue                     # colorimetry, HDR static metadata, 4:2:0 map
        if rgb8 and tag == 3 and body[:3] == b'\x03\x0c\x00' and len(body) > 5:
            body[5] &= 0x87              # HDMI 1.4 VSDB: drop deep colour (30/36/48-bit, Y444)
        if tag == 3:
            oui = body[2] << 16 | body[1] << 8 | body[0]
            if oui == 0x00001a:          # AMD FreeSync VSDB: drop
                continue
            if oui == 0xc45dd8:          # HDMI Forum VSDB
                v = 3                    # payload after OUI
                body[v+5] &= 0x00        # VRRmin + VRRmax high bits
                body[v+6] = 0            # VRRmax low bits
                if frl is not None:
                    body[v+3] = (frl << 4) | (body[v+3] & 0x0f)
        keep.append(bytes([cta[i]]) + bytes(body))
    dbc = b''.join(keep)
    dtd_old = cta[2]
    dtds = bytes(cta[dtd_old:127])
    new = bytearray(128)
    new[0:4] = cta[0:4]
    new[4:4+len(dbc)] = dbc
    new[2] = 4 + len(dbc)
    rest = dtds[:127 - new[2]]
    new[new[2]:new[2]+len(rest)] = rest
    e[128:256] = new
    if max_mhz is not None:
        drop_displayid_above(e, max_mhz)
    if native_1440:
        make_native_1440(e)
    return fix_checksums(e)


def displayid_to_dtd(t, size_mm):
    """Convert a 20-byte DisplayID type I timing into an 18-byte EDID DTD."""
    g = lambda o: (t[o] | t[o+1] << 8)
    pc = (t[0] | t[1] << 8 | t[2] << 16) + 1           # 10 kHz units, same as a DTD
    ha, hb = g(4) + 1, g(6) + 1
    hso, hsw = (g(8) & 0x7fff) + 1, g(10) + 1
    hpos = g(8) >> 15
    va, vb = g(12) + 1, g(14) + 1
    vso, vsw = (g(16) & 0x7fff) + 1, g(18) + 1
    vpos = g(16) >> 15
    d = bytearray(18)
    d[0], d[1] = pc & 0xff, pc >> 8
    d[2], d[3], d[4] = ha & 0xff, hb & 0xff, (ha >> 8) << 4 | (hb >> 8)
    d[5], d[6], d[7] = va & 0xff, vb & 0xff, (va >> 8) << 4 | (vb >> 8)
    d[8], d[9] = hso & 0xff, hsw & 0xff
    d[10] = (vso & 15) << 4 | (vsw & 15)
    d[11] = (hso >> 8) << 6 | (hsw >> 8) << 4 | (vso >> 4) << 2 | (vsw >> 4)
    d[12:15] = size_mm
    d[17] = 0x18 | vpos << 2 | hpos << 1               # digital separate sync
    return bytes(d)


def find_displayid_timing(e, w, h, hz):
    for b in range(1, 1 + e[126]):
        blk = e[b*128:(b+1)*128]
        if blk[0] != 0x70:
            continue
        i = 5
        while i < 5 + blk[2]:
            tag, ln = blk[i], blk[i+2]
            if tag == 0 and ln == 0:
                break
            if tag == 0x03:
                for k in range(0, ln, 20):
                    t = blk[i+3+k:i+3+k+20]
                    pc = ((t[0] | t[1] << 8 | t[2] << 16) + 1) * 10e3
                    tw, th = (t[4] | t[5] << 8) + 1, (t[12] | t[13] << 8) + 1
                    tot = ((t[4] | t[5] << 8) + (t[6] | t[7] << 8) + 2) * ((t[12] | t[13] << 8) + (t[14] | t[15] << 8) + 2)
                    if (tw, th) == (w, h) and round(pc / tot) == hz:
                        return bytes(t)
            i += 3 + ln
    raise SystemExit('no DisplayID timing %dx%d@%d in the source EDID' % (w, h, hz))


def make_native_1440(e):
    """Make 2560x1440@144 the preferred (native) timing. The old base DTDs
    (4K60, 1440p120) move along: 4K60 into base slot 2, 1440p120 into the CTA block."""
    d1, d2 = bytes(e[54:72]), bytes(e[72:90])
    native = displayid_to_dtd(find_displayid_timing(e, 2560, 1440, 144), d1[12:15])
    native = native[:17] + b'\x1e'      # +H +V sync, as in the card's own 1440p144 table (table 4)
    e[54:72] = native
    e[72:90] = d1
    cta = e[128:256]
    off = cta[2]
    while off + 18 <= 127 and (cta[off] or cta[off+1]):
        off += 18
    if off + 18 <= 127:
        e[128+off:128+off+18] = d2
    else:
        print('note: no room in the CTA block for', d2.hex())


def drop_displayid_above(e, max_mhz):
    """Remove DisplayID type I/VII timings whose pixel clock is above max_mhz."""
    for b in range(1, 1 + e[126]):
        blk = e[b*128:(b+1)*128]
        if blk[0] != 0x70:
            continue
        out = bytearray(); i = 5; end = 5 + blk[2]
        while i < end:
            tag, rev, ln = blk[i], blk[i+1], blk[i+2]
            if tag == 0 and ln == 0:
                break
            body = blk[i+3:i+3+ln]
            if tag in (0x03, 0x22):
                unit = 10 if tag == 0x03 else 1
                kept = b''.join(body[k:k+20] for k in range(0, ln, 20)
                                if ((body[k] | body[k+1] << 8 | body[k+2] << 16) + 1) * unit / 1000 <= max_mhz)
                if kept:
                    out += bytes([tag, rev, len(kept)]) + kept
            else:
                out += bytes([tag, rev, ln]) + body
            i += 3 + ln
        newblk = bytearray(128)
        newblk[0:5] = blk[0:5]
        newblk[2] = 121                      # keep the section length the original used (padded)
        newblk[5:5+len(out)] = out
        e[b*128:(b+1)*128] = newblk


VARIANTS = [
    # file                    name          product FRL code  drop timings above (MHz)
    ('ezcap-novrr.bin',       'EZ-NOVRR',   0x1112, None, None),  # Default minus VRR, FRL 12G x4 (48G)
    ('ezcap-novrr-frl40.bin', 'EZ-NOVRR40', 0x1113, 5,    None),  # FRL capped at 10G x4 (40G): 4K144 8-bit fits
    ('ezcap-novrr-frl32.bin', 'EZ-NOVRR32', 0x1114, 4,    None),  # 8G x4 (32G): diagnostic, too slow for 4K144 RGB
    ('ezcap-novrr-frl24.bin', 'EZ-NOVRR24', 0x1115, 3,    None),  # 6G x4 (24G): diagnostic
    ('ezcap-tmds.bin',        'EZ-TMDS',    0x1116, 0,    600),   # no FRL; every Default mode that fits classic HDMI
    ('ezcap-tmds-1440.bin',   'EZ-1440',    0x1117, 0,    600, True),  # same, but 2560x1440@144 is the native mode
    ('ezcap-tmds-1440-rgb.bin', 'EZ-1440RGB', 0x1118, 0,  600, True, True),  # and 8-bit RGB only (no deep colour/HDR), like table 4
]

if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--dump':
        dump(open(sys.argv[2], 'rb').read()); sys.exit(0)
    if len(sys.argv) != 2:
        print(__doc__); sys.exit(2)
    src = bytearray(open(sys.argv[1], 'rb').read())
    if src[:8] != bytes([0, 255, 255, 255, 255, 255, 255, 0]) or len(src) < 256 or src[128] != 0x02:
        sys.exit('%s does not look like an EDID with a CTA-861 extension' % sys.argv[1])
    for fn, name, prod, frl, max_mhz, *opt in VARIANTS:
        out = build(src, name, prod, frl, max_mhz, *opt)
        open(fn, 'wb').write(out)
        print('wrote', fn)
        dump(out)
