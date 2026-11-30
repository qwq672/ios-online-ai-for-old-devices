#!/usr/bin/env python3
"""
Lower the Mach-O deployment version from 6.0 to 5.0 so iOS 5's dyld will
load the binary. Run AFTER patch_macho.py (which fixes the cmd type).

The binary is compiled with the iPhoneOS7.1 SDK at deployment 6.0 (same as
the main build -- preserves iOS 7+ flat UI and avoids SDK header downgrade
chains). Only this LC_VERSION_MIN version field is lowered. A lower
minimum-OS requirement is always forward-compatible: iOS 5/6/7 all accept
a binary that declares min 5.0.

Load command layout (version_min_command):
    uint32 cmd;       // 0x24 = LC_VERSION_MIN_IPHONEOS
    uint32 cmdsize;   // 16
    uint32 version;   // e.g. 0x00060000 = 6.0
    uint32 sdk;       // e.g. 0x00070100 = 7.1
version encoding: (major<<16) | (minor<<8) | patch
"""
import struct, sys

LC_VERSION_MIN_IPHONEOS = 0x24
LC_VERSION_MIN_MACOSX   = 0x25
NEW_VERSION = (5 << 16) | (0 << 8) | 0   # 5.0 -> 0x00050000


def patch_slice(data, off, size, label):
    patched = 0
    magic = struct.unpack_from('<I', data, off)[0]
    if magic not in (0xFEEDFACE, 0xFEEDFACF):
        return 0
    hdr = 32 if magic == 0xFEEDFACF else 28
    ncmds = struct.unpack_from('<I', data, off + 16)[0]
    cur = off + hdr
    for _ in range(ncmds):
        if cur + 8 > off + size:
            break
        cmd, cmdsize = struct.unpack_from('<II', data, cur)
        if cmd in (LC_VERSION_MIN_IPHONEOS, LC_VERSION_MIN_MACOSX) and cmdsize >= 16:
            old = struct.unpack_from('<I', data, cur + 8)[0]
            struct.pack_into('<I', data, cur + 8, NEW_VERSION)
            oldv = f"{(old>>16)&0xff}.{(old>>8)&0xff}.{old&0xff}"
            print(f"  {label}: cmd=0x{cmd:x} version {oldv} -> 5.0")
            patched += 1
        if cmdsize < 8:
            break
        cur += cmdsize
    return patched


def patch(path):
    with open(path, 'rb') as f:
        data = bytearray(f.read())
    total = 0
    magic = struct.unpack_from('>I', data, 0)[0]
    if magic == 0xCAFEBABE:
        n = struct.unpack_from('>I', data, 4)[0]
        for i in range(n):
            b = 8 + i * 20
            _, _, off, size, _ = struct.unpack_from('>iiIII', data, b)
            total += patch_slice(data, off, size, f"slice{i}")
    elif magic in (0xFEEDFACE, 0xFEEDFACF):
        total += patch_slice(data, 0, len(data), "thin")
    if total > 0:
        with open(path, 'wb') as f:
            f.write(data)
    print(f"patch_macho_ios5: {total} LC_VERSION_MIN version(s) lowered to 5.0")


if __name__ == '__main__':
    patch(sys.argv[1])
