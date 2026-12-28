#!/system/bin/sh
# uninstall.sh — 模块被移除或关闭时执行（Magisk / KernelSU / APatch 都支持）
# 目标：不在用户手机上留下还在改 WiFi 状态的进程和配置。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
[ -f "$MODDIR/lib.sh" ] && . "$MODDIR/lib.sh"

# 1. 网页服务与看守
[ -f "$MODDIR/stop.sh" ] && sh "$MODDIR/stop.sh" >/dev/null 2>&1

# 1.5 看护进程：必须先停，否则它会在守护被杀后又拉起来
gp=$(guard_pid 2>/dev/null)
if [ -n "$gp" ]; then
  kill "$gp" 2>/dev/null
  sleep 1
  kill -9 "$gp" 2>/dev/null
fi
rm -f "$DATA/guard.pid" 2>/dev/null

# 2. 常驻守护（先 TERM 再 KILL）
pid=$(daemon_pid 2>/dev/null)
if [ -n "$pid" ]; then
  kill "$pid" 2>/dev/null
  sleep 1
  kill -9 "$pid" 2>/dev/null
fi
rm -f "$DATA/daemon.pid" 2>/dev/null

# 3. 只还原模块真正动过的状态：applied 是 enabled/disabled 才把 WiFi 低延迟改回系统默认并恢复省电
case "$(applied_state)" in
  enabled|disabled)
    cmd wifi force-low-latency-mode disabled >/dev/null 2>&1
    if command -v iw >/dev/null 2>&1; then
      iw dev "$(sta_iface)" set power_save on >/dev/null 2>&1
    fi ;;
esac

# 3.5 热点配置还原成系统生成的原版（下次热点启动生效，不在卸载时踢客户端）
# 先 resolve 出 conf 路径和按文件名分开的备份路径（hs_resolve_conf 内部会派生 HS_BAK）
if hs_resolve_conf 2>/dev/null && [ -n "$HS_BAK" ] && [ -f "$HS_BAK" ] && [ -f "$HS_CONF" ]; then
  cp "$HS_BAK" "$HS_CONF" 2>/dev/null
fi

# 3.6 无线 ADB 端口：模块设过的还原成原值并重启 adbd
adb_port_cleanup >/dev/null 2>&1

# 3.7 限制 B 站 PCDN：清掉两层 iptables 链与跳转（无则忽略）
command -v bili_pcdn_cleanup >/dev/null 2>&1 && bili_pcdn_cleanup >/dev/null 2>&1

# 4. 数据目录（配置、日志、pid、热点配置备份）
rm -rf "$DATA" 2>/dev/null
