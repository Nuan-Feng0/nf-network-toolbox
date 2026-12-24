#!/system/bin/sh
# action.sh — 管理器「操作」按钮（Magisk / KernelSU / APatch 通用）
# 起本地网页（只监听 127.0.0.1）并打开浏览器；页面关掉 N 秒后服务自动回收。
# 端口不固定：在 20000~60000 里随机挑一个空闲端口，避免撞端口。
# KernelSU / APatch 上直接走模块 WebUI 入口，不经过这里。

# Magisk 管理器点「操作」时会用它自带的 busybox ash 执行本脚本（不是 /system/bin/sh），
# 而 lib.sh 依赖 Android mksh 的 print 内建；非 mksh 时立刻切回 /system/bin/sh 重新执行。
# 否则 rd/touch_hb 会失败：第二次点「操作」读不到正在监听的端口，会随机取一个新端口拼 URL，
# 浏览器打到一个没人监听的地址，表现就是网页前端打不开。
if [ -z "${KSH_VERSION:-}" ] && [ -x /system/bin/sh ]; then
  exec /system/bin/sh "$0" "$@"
fi

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

BB=$(find_busybox) || { echo "找不到 busybox：需要 Magisk / KernelSU / APatch 自带的 busybox"; exit 1; }
umask 022
mkdir -p "$DATA" 2>/dev/null

alive() { web_pid >/dev/null 2>&1; }

# 一次性口令：CGI 以 root 执行，本机任意 App 都能扫 127.0.0.1 的随机端口，
# 没有口令等于把「改 ADB 端口 / 开关热点 / 开关移动数据」暴露给全机。
# 每次「操作」重新生成一份，写进 $DATA/web.token，页面从 URL 的 ?t= 里带回来。
new_token() {
  _tk=""
  [ -r /proc/sys/kernel/random/uuid ] && _tk=$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '\r\n -')
  [ -n "$_tk" ] || _tk=$("$BB" tr -dc 'a-f0-9' </dev/urandom 2>/dev/null | head -c 32)
  case "$_tk" in
    ''|*[!0-9a-zA-Z]*) _tk="nf$$$(date +%s)" ;;
  esac
  echo "$_tk" >"$DATA/web.token" 2>/dev/null
  echo "$_tk"
}

# 20000~60000 随机，再用 busybox nc 确认没人占
rand_port() {
  i=0
  while [ $i -lt 8 ]; do
    if [ -n "$RANDOM" ]; then
      p=$(( 20000 + (RANDOM * 32768 + RANDOM) % 40001 ))
    else
      p=$(( 20000 + ($$ * (i + 7)) % 40001 ))
    fi
    "$BB" nc -z 127.0.0.1 "$p" >/dev/null 2>&1 || { echo "$p"; return; }
    i=$((i+1))
  done
  echo ""
}

PORT=""
if alive; then
  PORT=$(rd "$DATA/web.port")
  # 端口文件丢失或端口实际没在监听（异常残留）：回收后重起，不能拿空端口/死端口拼 URL
  if [ -z "$PORT" ] || ! "$BB" nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
    sh "$MODDIR/stop.sh" >/dev/null 2>&1
    PORT=""
  fi
fi
if [ -n "$PORT" ]; then
  TOKEN=$(new_token)
  echo "服务已在运行：http://127.0.0.1:$PORT/?t=$TOKEN"
else
  PORT=$(rand_port)
  if [ -z "$PORT" ]; then
    echo "连续 8 次都没抢到空闲端口，无法启动本地网页"
    exit 1
  fi
  TOKEN=$(new_token)
  rm -f "$DATA/.bye"
  touch_hb
  "$BB" httpd -f -p 127.0.0.1:"$PORT" -h "$MODDIR/webroot" >/dev/null 2>&1 &
  echo $! >"$DATA/httpd.pid"
  echo "$PORT" >"$DATA/web.port"

  old=$(rd "$DATA/watchdog.pid")
  [ -n "$old" ] && kill "$old" 2>/dev/null
  # 常驻守护会顺带检查心跳并回收空闲网页（省一个约 4MB 的 sh 进程）；
  # 只有守护不在时才用 watchdog.sh 兜底。
  if daemon_pid >/dev/null 2>&1; then
    rm -f "$DATA/watchdog.pid" 2>/dev/null
  elif command -v setsid >/dev/null 2>&1; then
    setsid sh "$MODDIR/watchdog.sh" >/dev/null 2>&1 &
  else
    sh "$MODDIR/watchdog.sh" >/dev/null 2>&1 &
  fi

  i=0
  while [ $i -lt 25 ]; do
    "$BB" nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1 && break
    i=$((i+1)); sleep 0.2
  done
  echo "已启动：http://127.0.0.1:$PORT/?t=$TOKEN"
fi

/system/bin/am start --user 0 -a android.intent.action.VIEW -d "http://127.0.0.1:$PORT/?t=$TOKEN" \
  --activity-single-top --activity-clear-top --activity-exclude-from-recents >/dev/null 2>&1
echo "浏览器已打开：127.0.0.1:$PORT ；关掉页面后服务会自动回收"
