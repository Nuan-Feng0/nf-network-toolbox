#!/system/bin/sh
# watchdog.sh — 页面关了（没有心跳）就收摊，把 httpd 和看守自己都回收掉
# 心跳文件 $DATA/.last 存的是「最后一次请求的 epoch 秒」。
# 连续 3 次超时才退，避免长操作被误杀；空闲阈值取自 config.conf 的 web_idle。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

STALE_MAX=3

note() { log "网页服务收摊：$1"; }

mkdir -p "$DATA" 2>/dev/null
echo $$ >"$DATA/watchdog.pid"
_wdfifo="$DATA/.wd.fifo"
if [ ! -p "$_wdfifo" ]; then
  rm -f "$_wdfifo" 2>/dev/null
  mkfifo "$_wdfifo" 2>/dev/null
fi
_wd_fifo=0
if [ -p "$_wdfifo" ]; then
  exec 3<>"$_wdfifo" 2>/dev/null && _wd_fifo=1
fi
stale=0

while :; do
  if [ "$_wd_fifo" = "1" ]; then
    read -t 5 _wd_tick <&3 2>/dev/null
  else
    sleep 5
  fi
  [ -f "$DATA/.bye" ] && { note "收到退出标记"; break; }
  read_cfg
  IDLE=$WEB_IDLE

  pid=$(rd "$DATA/httpd.pid")
  [ -z "$pid" ] && { note "没有 httpd.pid"; break; }
  [ -r "/proc/$pid/cmdline" ] || { note "httpd 进程不在了（pid $pid）"; break; }

  last=$(rd "$DATA/.last")
  now=$(date +%s)
  case "$last" in
    ''|*[!0-9]*) last=$now ;;
  esac
  if [ $((now - last)) -ge "$IDLE" ]; then
    stale=$((stale + 1))
  else
    stale=0
  fi
  [ "$stale" -ge "$STALE_MAX" ] && { note "空闲 ${IDLE}s 没有请求"; break; }
done

sh "$MODDIR/stop.sh"
