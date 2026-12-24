#!/system/bin/sh
# stop.sh — 回收本地网页与看守（不动常驻守护）

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

pid=$(rd "$DATA/httpd.pid")
if [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ]; then
  tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q "httpd" && kill "$pid" 2>/dev/null
fi
rm -f "$DATA/httpd.pid" "$DATA/.bye" "$DATA/.last" "$DATA/web.port" "$DATA/web.token" 2>/dev/null

wd=$(rd "$DATA/watchdog.pid")
[ -n "$wd" ] && kill "$wd" 2>/dev/null
rm -f "$DATA/watchdog.pid" 2>/dev/null
