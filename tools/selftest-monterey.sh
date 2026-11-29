#!/bin/bash
# =============================================================================
#  AirMirror 真机自检脚本（在运行 AirMirror 的那台 Monterey 机器上执行）
# =============================================================================
#  用法：在「终端」里粘贴执行
#      bash <(curl -s https://raw.githubusercontent.com/xiaodong193/AirMirror/main/tools/selftest-monterey.sh)
#  或把脚本存成 selftest.sh 后执行 bash selftest.sh
#
#  它会做：
#    1. 找到 AirMirror 与引擎进程、监听端口
#    2. 核对 mDNS 广播出去的端口 == 实际监听端口
#    3. 打印引擎实际启动参数（确认 -fs -srgb -fps 60 -vd vtdec 是否生效）
#    4. 列出屏幕上所有窗口及其尺寸，判断投屏窗口是否已铺满工作区
#    5. 截全屏图保存到桌面（screencapture），方便回传
#    6. 给出结论
# =============================================================================
echo "===== AirMirror 自检 ====="
date

echo ""
echo "--- 1. 进程与端口 ---"
APP=$(ls -d "/Applications/AirMirror-Monterey.app" "/Applications/AirMirror.app" "$HOME/Applications/AirMirror-Monterey.app" 2>/dev/null | head -1)
echo "App 路径: ${APP:-未找到}"
PID=$(pgrep -x uxplay | head -1)
if [ -z "$PID" ]; then
  echo "!! uxplay 引擎没在运行 —— 请先双击打开 AirMirror.app"
  exit 1
fi
echo "引擎 pid: $PID"
PORT=$(lsof -nP -a -p $PID -iTCP -sTCP:LISTEN 2>/dev/null | tail -n +2 | head -1 | awk "{print \$9}" | sed "s/.*://")
echo "实际监听端口: ${PORT:-无}"

echo ""
echo "--- 2. mDNS 广播端口核对 ---"
if command -v dns-sd >/dev/null; then
  ( dns-sd -L "AirMirror@Mac" _airplay._tcp local. > /tmp/am-resolve.txt 2>&1 & echo $! > /tmp/am-resolve.pid )
  sleep 6
  kill $(cat /tmp/am-resolve.pid) 2>/dev/null
  grep "can be reached" /tmp/am-resolve.txt | head -2
  BP=$(grep -oE ":[0-9]+ " /tmp/am-resolve.txt | head -1 | tr -d ": ")
  echo "广播端口: ${BP:-无}"
  if [ -n "$PORT" ] && [ "$BP" = "$PORT" ]; then
    echo "==> 一致 (端口 $PORT)"
  else
    echo "==> 不一致或无法获取(实际=${PORT:-?} 广播=${BP:-?})"
  fi
fi

echo ""
echo "--- 3. 引擎启动参数 ---"
ps -o command= -p $PID | tr " " "\n" | grep -E "^-" | tr "\n" " "
echo ""
echo "(应看到: -p -n -fs -srgb -fps -vd ...; 若没有 -fs/-srgb 说明引擎不是最新版本)"

echo ""
echo "--- 4. 屏幕上的窗口 ---"
python3 - <<'PYEOF'
try:
    from Quartz import CGWindowListCopyWindowInfo, kCGWindowListOptionOnScreenOnly, kCGNullWindowID
    wins = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)
    print("屏幕可见窗口:")
    for w in wins:
        o = str(w.get("kCGWindowOwnerName",""))
        n = str(w.get("kCGWindowName",""))
        b = w.get("kCGWindowBounds",{})
        if o in ("uxplay","AirMirror","GStreamer") or "uxplay" in o.lower() or "gstreamer" in n.lower() or "airmirror" in o.lower():
            print("   *", o, "|", n, "|", b)
    print("提示: uxplay/GStreamer 窗口的宽高若约等于屏幕工作区(例如 1470x845), 说明『投屏窗口全屏』已生效")
except Exception as e:
    print("无法查询窗口(需要 python3 + pyobjc):", e)
PYEOF

echo ""
echo "--- 5. 截图 ---"
SHOT="$HOME/Desktop/airmirror-screen-$(date +%H%M%S).png"
if command -v screencapture >/dev/null; then
  screencapture -x "$SHOT" 2>/dev/null && echo "已保存: $SHOT" || echo "截图失败"
else
  echo "无 screencapture"
fi

echo ""
echo "--- 5b. 引擎日志里的连接信息(投屏一轮之后才有内容) ---"
LOG=/tmp/airmirror-engine.log
if [ -f "$LOG" ]; then
  echo "文件: $LOG ($(wc -l < "$LOG" | tr -d ' ') 行)"
  grep -E "connection request from|starting mirroring|closed by client|no longer true|^Remote:" "$LOG" | tail -12
  echo "(解读: 'connection request from 名字 (型号)' = 外壳已认出发送端;"
  echo "       'starting mirroring' = 画面已起流;"
  echo "       'closed by client' / 'no longer true' = 客户端断开)"
else
  echo "!! 没找到 $LOG —— 引擎日志没落盘, 或 App 还没启动过"
fi

echo ""
echo "--- 6. 结论 ---"
echo "请把上面全部输出 + 截图发回, 重点看:"
echo "  a) 引擎参数里有没有 -fs / -srgb"
echo "  b) uxplay 窗口尺寸是否等于屏幕工作区"
echo "  c) 截图里画面是否发灰、是否铺满"
