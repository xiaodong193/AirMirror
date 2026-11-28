#!/usr/bin/env python3
"""剥开 Apple pbzx 封装 -> 得到 pkg 里的文件树。

实测结构(2026-11-28, GStreamer 1.26.11 官方 universal pkg):
  Payload = "pbzx" + 24 字节头 + 一个或多个 xz 流(流之间还有 16 字节小块头)
  xz 魔数 = FD 37 7A 58 5A 00  ("7zXZ")
  每个 xz 流单独用 xz -dc --single-stream 解开后按顺序拼接 = 一个 cpio(odc, magic 070707)
  cpio 里是真正的文件树(与目录 /Library/Frameworks/GStreamer.framework 等)

用法: pbzx-extract.py <Payload> <输出目录>
"""
import os
import shutil
import subprocess
import sys

XZ_MAGIC = bytes([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])


def all_xz_positions(data):
    pos = []
    i = data.find(XZ_MAGIC)
    while i >= 0:
        pos.append(i)
        i = data.find(XZ_MAGIC, i + 1)
    return pos


def decode_pbzx(payload):
    data = open(payload, "rb").read()
    if data[:4] != b"pbzx":
        raise SystemExit("不是 pbzx, magic=%r" % data[:4])
    pos = all_xz_positions(data)
    if not pos:
        raise SystemExit("找不到 xz 流")
    parts = []
    for p in pos:
        r = subprocess.run(["xz", "-dc", "--single-stream"], input=data[p:],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if r.returncode != 0:
            raise SystemExit("xz 流 @%d 解压失败: %s" % (p, r.stderr.decode("utf-8", "replace")[:120]))
        parts.append(r.stdout)
    blob = b"".join(parts)
    print("  xz 流 %d 个, 解出 %d 字节" % (len(pos), len(blob)))
    return blob


def extract_odc(blob, outdir):
    """cpio odc(070707, 可移植 ASCII)解包"""
    off = 0
    n = 0
    while off + 76 <= len(blob):
        if blob[off:off + 6] != b"070707":
            break
        mode = int(blob[off + 18:off + 24], 8)
        namesize = int(blob[off + 59:off + 65], 8)
        filesize = int(blob[off + 65:off + 76], 8)
        off += 76
        name = blob[off:off + namesize - 1].decode("utf-8", "replace")
        off += namesize
        if name == "TRAILER!!!":
            break
        dest = os.path.join(outdir, name.lstrip("/"))
        ftype = mode & 0o170000
        if ftype == 0o040000:
            os.makedirs(dest, exist_ok=True)
            os.chmod(dest, 0o755)
        elif ftype == 0o120000:
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            link = blob[off:off + filesize].decode("utf-8", "replace")
            if os.path.lexists(dest):
                os.remove(dest)
            os.symlink(link, dest)
            off += filesize
        elif ftype == 0o100000:
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "wb") as fp:
                fp.write(blob[off:off + filesize])
            os.chmod(dest, mode & 0o7777)
            off += filesize
        else:
            off += filesize
        n += 1
    print("  cpio(odc) 解出 %d 个条目" % n)


def main():
    payload, outdir = sys.argv[1], sys.argv[2]
    blob = decode_pbzx(payload)
    os.makedirs(outdir, exist_ok=True)
    extract_odc(blob, outdir)
    print("PBZX_OK")


if __name__ == "__main__":
    main()
