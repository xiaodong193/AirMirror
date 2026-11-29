#!/usr/bin/env python3
"""用真实 UxPlay 引擎抓一段真实 stdout, 用来验证 AirMirror 的日志解析器。

做法:
  1. 用 pty 起引擎(pty => libc 行缓冲, 日志能实时看到)
  2. 用 socket 发一条真实的 RTSP SETUP 请求(带 binary plist: ekey/eiv/deviceID/model/name)
     —— 这条请求会走到引擎的 raop_handler_setup, 引擎会真的打印
        "connection request from <名字> (<型号>) with deviceID = <id>"
  3. 把抓到的真实 stdout 落盘, 供 selftest-clientinfo 复现

用法: python3 tools/capture-engine-log.py [引擎路径] [输出文件]
"""
import os, plistlib, socket, subprocess, sys, time

engine = sys.argv[1] if len(sys.argv) > 1 else "engine/build/uxplay"
outfile = sys.argv[2] if len(sys.argv) > 2 else "/tmp/am-engine-log.txt"
port = 45977

master, slave = os.openpty()
proc = subprocess.Popen([engine, "-p", str(port), "-n", "AirMirrorCapture"],
                        stdout=slave, stderr=slave, close_fds=True)
os.close(slave)

import select

def drain(seconds):
    """非阻塞地读 pty 上的输出(必须用 select, 否则没有数据时 os.read 会一直等)"""
    buf = b""
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.2)
        if not r:
            continue
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    return buf

lines = []
try:
    # 等引擎把端口监听起来(冷启动可能要扫插件, 给足 90 秒)
    # 注意: 引擎的 RTSP 端口是 -p 端口 + 1(tcp[1]), 这里把三个端口都探一遍,
    # 用 RTSP OPTIONS 探活, 免得猜错端口。
    sock = None
    deadline = time.time() + 90
    while time.time() < deadline and sock is None:
        for cand in (port, port + 1, port + 2):
            try:
                t = socket.create_connection(("127.0.0.1", cand), timeout=2)
            except OSError:
                continue
            try:
                t.sendall(b"OPTIONS rtsp://127.0.0.1/stream RTSP/1.0\r\nCSeq: 1\r\n\r\n")
                t.settimeout(3)
                data = t.recv(200)
            except OSError:
                data = b""
            t.close()
            if data.startswith(b"RTSP/1.0"):
                sock = socket.create_connection(("127.0.0.1", cand), timeout=5)
                print("引擎 RTSP 端口:", cand)
                break
        if sock is None:
            drain(0.5)
    if sock is None:
        raw = drain(2.0)
        print("---- 引擎没起来, 输出如下 ----")
        print(raw.decode("utf-8", "replace")[:3000])
        raise SystemExit(2)
    # 真实 SETUP: 引擎的 raop_handler_setup 会解析这个 binary plist
    plist = {
        "ekey": bytes(range(72)),
        "eiv": bytes(range(16)),
        "deviceID": "AA:BB:CC:DD:EE:FF",
        "model": "iPhone14,2",
        "name": "呆呆的 iPhone",
    }
    body = plistlib.dumps(plist, fmt=plistlib.FMT_BINARY)
    req = ("SETUP rtsp://127.0.0.1:%d/stream RTSP/1.0\r\n"
           "CSeq: 1\r\n"
           "User-Agent: AirPlay/550.10 (iPhone14,2; U; CPU OS 17_0 like Mac OS X)\r\n"
           "Content-Type: application/x-apple-binary-plist\r\n"
           "Content-Length: %d\r\n\r\n" % (port, len(body))).encode() + body
    s = sock
    s.sendall(req)
    time.sleep(1.0)
    try:
        resp = s.recv(4096)
        print("---- 引擎回包 ----")
        print(resp.decode("utf-8", "replace")[:400])
    except Exception as e:
        print("读取回包失败:", e)
    s.close()
    raw = drain(2.0)
    text = raw.decode("utf-8", "replace")
    lines = [l for l in text.replace("\r", "\n").split("\n") if l.strip()]
finally:
    try:
        proc.terminate()
        proc.wait(timeout=5)
    except Exception:
        proc.kill()
    os.close(master)

print("---- 抓到的真实引擎日志 ----")
for l in lines:
    print(l)
with open(outfile, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
print("已保存:", outfile, os.path.getsize(outfile), "字节")
