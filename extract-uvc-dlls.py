#!/usr/bin/env python3
"""
Extract the Realtek DLLs that ezcap's "UVC Multi-Tool" carries inside its .exe.

UVC Multi-Tool embeds RTK_IO_x86.dll and RTICE_SDK_x86.dll as resources of type
"DLL" and writes them next to itself at startup. When that write fails, the tool
crashes with exception 0xC06D007E as soon as it detects the capture card. Putting
the two DLLs next to the .exe yourself avoids the crash.

Usage:
    python3 extract-uvc-dlls.py "UVC Multi-Tool-V3.6.9-20261123.exe"

The DLLs are written to the folder that contains the .exe. Existing files are
left alone unless you pass --force. Needs only the Python standard library, so it
runs on Windows, macOS or Linux.
"""
import argparse
import os
import struct
import sys


class PE:
    def __init__(self, data):
        self.d = data
        if data[:2] != b"MZ":
            raise ValueError("not a Windows executable (no MZ header)")
        pe = struct.unpack_from("<I", data, 0x3C)[0]
        if data[pe:pe + 4] != b"PE\0\0":
            raise ValueError("not a PE file")
        nsec = struct.unpack_from("<H", data, pe + 6)[0]
        optsz = struct.unpack_from("<H", data, pe + 20)[0]
        opt = pe + 24
        magic = struct.unpack_from("<H", data, opt)[0]
        dd = opt + (96 if magic == 0x10B else 112)          # data directories (PE32 / PE32+)
        self.res_rva, self.res_size = struct.unpack_from("<II", data, dd + 2 * 8)
        self.exp_rva = struct.unpack_from("<I", data, dd)[0]
        self.secs = []
        for i in range(nsec):
            o = opt + optsz + i * 40
            vsize, va, rsize, raw = struct.unpack_from("<IIII", data, o + 8)
            self.secs.append((va, max(vsize, rsize), raw, rsize))

    def off(self, rva):
        for va, size, raw, rsize in self.secs:
            if va <= rva < va + size and rva - va < rsize:
                return rva - va + raw
        raise ValueError("RVA 0x%x is not in the file" % rva)

    def _name(self, rel):
        o = self.off(self.res_rva) + rel
        n = struct.unpack_from("<H", self.d, o)[0]
        return self.d[o + 2:o + 2 + 2 * n].decode("utf-16-le")

    def _entries(self, rel):
        o = self.off(self.res_rva) + rel
        named, ids = struct.unpack_from("<HH", self.d, o + 12)
        for i in range(named + ids):
            key, val = struct.unpack_from("<II", self.d, o + 16 + 8 * i)
            k = self._name(key & 0x7FFFFFFF) if key & 0x80000000 else key
            yield k, val

    def resources(self, type_name):
        """Yield (id, bytes) for every resource of the given type."""
        if not self.res_rva:
            return
        for t, tval in self._entries(0):
            if t != type_name or not tval & 0x80000000:
                continue
            for rid, rval in self._entries(tval & 0x7FFFFFFF):
                if rval & 0x80000000:
                    leaves = list(self._entries(rval & 0x7FFFFFFF))
                else:
                    leaves = [(0, rval)]
                for _lang, leaf in leaves[:1]:
                    data_rva, size = struct.unpack_from("<II", self.d, self.off(self.res_rva) + leaf)
                    o = self.off(data_rva)
                    yield rid, self.d[o:o + size]

    def export_name(self):
        """The DLL's own name from its export directory, or None."""
        if not self.exp_rva:
            return None
        name_rva = struct.unpack_from("<I", self.d, self.off(self.exp_rva) + 12)[0]
        o = self.off(name_rva)
        return self.d[o:self.d.index(b"\0", o)].decode("ascii", "replace")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("exe", help="path to UVC Multi-Tool .exe")
    ap.add_argument("--force", action="store_true", help="overwrite DLLs that already exist")
    args = ap.parse_args()

    try:
        with open(args.exe, "rb") as f:
            exe = PE(f.read())
    except (OSError, ValueError) as e:
        print("Can't read %s: %s" % (args.exe, e), file=sys.stderr)
        return 1

    outdir = os.path.dirname(os.path.abspath(args.exe))
    found = 0
    for rid, blob in exe.resources("DLL"):
        if blob[:2] != b"MZ":
            continue                                      # not a DLL (the tool also stores a small text blob here)
        try:
            name = PE(blob).export_name()
        except ValueError:
            name = None
        if not name or not name.lower().endswith(".dll"):
            name = "resource_%d.dll" % rid
        path = os.path.join(outdir, name)
        found += 1
        if os.path.exists(path) and not args.force:
            print("exists, left alone: %s" % path)
            continue
        with open(path, "wb") as f:
            f.write(blob)
        print("wrote %s (%d bytes)" % (path, len(blob)))

    if not found:
        print("No embedded DLLs found. Is this UVC Multi-Tool?", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
