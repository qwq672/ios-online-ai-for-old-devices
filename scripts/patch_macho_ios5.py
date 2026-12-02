#!/usr/bin/env python3
"""
兜底：把 Mach-O 的 minOS 版本字段降到 5.0，保证 iOS5 dyld 能加载。
在 patch_macho.py 之后运行（后者修正 cmd 类型）。

v261202-4 澄清：Makefile.ios5 实际以 SDK 7.1 + deployment 5.0 全程编译
（TARGET := iphone:clang:7.1:5.0），因此正常情况下链接器直接产出 5.0，
本脚本多数时候是幂等确认。旧注释说"deployment 6.0 再 patch"已过时且
有误导性 —— 那种做法会产出 LC_MAIN，iOS5 无法加载。请保持 deployment 5.0。

支持两种版本 load command（现代 ld64 可能产出后者）：
  version_min_command (0x24/0x25): cmd,cmdsize,version(+8),sdk(+12)
  build_version_command (0x32):     cmd,cmdsize,platform(+8),minos(+12),sdk(+16),ntools(+20)
version 编码: (major<<16) | (minor<<8) | patch
"""
import struct, sys

LC_VERSION_MIN_IPHONEOS = 0x24
LC_VERSION_MIN_MACOSX   = 0x25
LC_BUILD_VERSION        = 0x32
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
        elif cmd == LC_BUILD_VERSION and cmdsize >= 24:
            # v261202-4: 现代 ld64 产出 LC_BUILD_VERSION；minos 在 +12。
            old = struct.unpack_from('<I', data, cur + 12)[0]
            struct.pack_into('<I', data, cur + 12, NEW_VERSION)
            oldv = f"{(old>>16)&0xff}.{(old>>8)&0xff}.{old&0xff}"
            print(f"  {label}: cmd=0x{cmd:x} LC_BUILD_VERSION minos {oldv} -> 5.0")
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
