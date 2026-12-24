#!/system/bin/sh
# service.sh — 开机只起常驻看护（guard.sh），由看护作为父进程启动并看管 daemon.sh。
# 网页由「操作」按钮或管理器 WebUI 按需提供，空闲时由守护顺带回收。
# 开机时 WiFi 可能还没起来，守护自己会按轮询节奏重试，不需要在这里等。
# 重复执行不会起两份。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

read_cfg
[ "$ENABLED" = "1" ] || { log "模块已停用，守护不启动"; exit 0; }

# 看护同时是守护的父进程（wait 模型）：已有时不再重复起；
# 没有 guard.sh 时才退回直接启动 daemon。
if guard_pid >/dev/null 2>&1; then
  exit 0
fi
if [ -f "$MODDIR/guard.sh" ]; then
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$MODDIR/guard.sh" >/dev/null 2>&1 </dev/null &
  else
    sh "$MODDIR/guard.sh" >/dev/null 2>&1 </dev/null &
  fi
else
  pid=$(daemon_pid 2>/dev/null)
  if [ -z "$pid" ]; then
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$MODDIR/daemon.sh" >/dev/null 2>&1 </dev/null &
    else
      sh "$MODDIR/daemon.sh" >/dev/null 2>&1 </dev/null &
    fi
  fi
fi