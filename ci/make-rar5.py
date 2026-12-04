"""把一个文件夹打成 RAR5 压缩包（不压缩，“存储”方法），给端到端测试用。

GitHub 的 Windows 机器上没有 WinRAR，7-Zip 也只能解不能打 RAR，所以照 RAR5 格式规范
（https://www.rarlab.com/technote.htm）自己写：签名、主头、每项一个文件头（文件夹没有数据区），
最后是结束头。每个头前面是它的 CRC32，数字都是 vint（每字节 7 位，低位在前，最高位表示后面还有）。

用法：python make-rar5.py 输出.rar 源文件夹
"""

import os
import struct
import sys
import zlib

SIGNATURE = b"Rar!\x1a\x07\x01\x00"


def vint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def header(body: bytes) -> bytes:
    """body 从“头类型”开始；前面补上头大小和 CRC32（CRC 覆盖头大小和 body）。"""
    sized = vint(len(body)) + body
    return struct.pack("<I", zlib.crc32(sized) & 0xFFFFFFFF) + sized


def file_header(name: str, data: bytes | None, mtime: int) -> bytes:
    is_dir = data is None
    flags = 0x0002 | (0x0001 if is_dir else 0x0004)  # 有修改时间；文件夹 / 有数据 CRC
    body = vint(2)  # 头类型：文件
    body += vint(0 if is_dir else 0x0002)  # 头标志：文件有数据区
    if not is_dir:
        body += vint(len(data))  # 数据区大小（不压缩 = 原大小）
    body += vint(flags)
    body += vint(0 if is_dir else len(data))  # 解开后的大小
    body += vint(0x10 if is_dir else 0x20)  # Windows 属性
    body += struct.pack("<I", mtime)
    if not is_dir:
        body += struct.pack("<I", zlib.crc32(data) & 0xFFFFFFFF)
    body += vint(0)  # 压缩信息：版本 0、不固实、方法 0（存储）
    body += vint(0)  # 主机系统：Windows
    raw = name.encode("utf-8")
    body += vint(len(raw)) + raw
    return header(body) + (b"" if is_dir else data)


def main() -> None:
    out, src = sys.argv[1], sys.argv[2]
    parts = [SIGNATURE, header(vint(1) + vint(0) + vint(0))]  # 主头：类型 1，无标志
    for root, dirs, files in os.walk(src):
        dirs.sort()
        rel_root = os.path.relpath(root, src)
        for d in dirs:
            p = os.path.join(root, d)
            rel = os.path.normpath(os.path.join(rel_root, d)).replace(os.sep, "/")
            parts.append(file_header(rel, None, int(os.path.getmtime(p))))
        for f in sorted(files):
            p = os.path.join(root, f)
            rel = os.path.normpath(os.path.join(rel_root, f)).replace(os.sep, "/")
            with open(p, "rb") as fh:
                parts.append(file_header(rel, fh.read(), int(os.path.getmtime(p))))
    parts.append(header(vint(5) + vint(0) + vint(0)))  # 结束头
    with open(out, "wb") as fh:
        fh.write(b"".join(parts))


if __name__ == "__main__":
    main()
