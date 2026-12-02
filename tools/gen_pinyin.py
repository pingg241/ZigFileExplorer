#!/usr/bin/env python3
"""生成 src/core/pinyin.bin（拼音搜索用的汉字 → 拼音表）。

数据来自 pypinyin 0.55.0 的 pinyin_dict.json（MIT，mozillazg；源头是 Unicode Unihan 的读音字段），
不带声调，ü 写成 v（和输入法习惯一致）。用法：

    python3 -m pip download --no-deps pypinyin==0.55.0
    # 解压 wheel 后
    python3 tools/gen_pinyin.py pypinyin/pinyin_dict.json src/core/pinyin.bin

格式（小端）：
    u16 S；S 个音节，每个 8 字节 ASCII 大写、不足补 0
    u16 × N：三个区间（3400–4DBF、4E00–9FFF、F900–FAFF）里每个字的第一个读音（音节下标 + 1，0 = 没有）
    u32 E；E 个 (u16 码位, u16 音节下标 + 1)：多音字的其余读音，按码位排序
"""
import json
import struct
import sys
import unicodedata

RANGES = [(0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xF900, 0xFAFF)]


def plain(s):
    # 先分解：ǘ ǚ ǜ 这些带声调的 ü 分解后是 u + U+0308 + 声调符号
    s = unicodedata.normalize('NFD', s).replace('u\u0308', 'v').replace('U\u0308', 'V')
    return ''.join(c for c in s if not unicodedata.combining(c)).upper()


def main(src, dst):
    with open(src, encoding='utf8') as f:
        d = {int(k): v for k, v in json.load(f).items()}
    readings = {}
    for lo, hi in RANGES:
        for c in range(lo, hi + 1):
            if c not in d:
                continue
            r = []
            for p in d[c].split(','):
                q = plain(p.strip())
                if q and q.isascii() and q.isalpha() and q not in r:
                    r.append(q)
            if r:
                readings[c] = r
    syl = sorted({s for r in readings.values() for s in r})
    assert len(syl) < 0xFFFF and all(len(s) <= 8 for s in syl)
    idx = {s: i + 1 for i, s in enumerate(syl)}
    out = bytearray(struct.pack('<H', len(syl)))
    for s in syl:
        out += s.encode('ascii').ljust(8, b'\0')
    extras = []
    for lo, hi in RANGES:
        for c in range(lo, hi + 1):
            r = readings.get(c, [])
            out += struct.pack('<H', idx[r[0]] if r else 0)
            for s in r[1:]:
                extras.append((c, idx[s]))
    out += struct.pack('<I', len(extras))
    for c, i in extras:
        out += struct.pack('<HH', c, i)
    with open(dst, 'wb') as f:
        f.write(out)
    print(f'{len(readings)} 个字，{len(syl)} 个音节，{len(extras)} 个多音读音，{len(out)} 字节')


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
