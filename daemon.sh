#!/system/bin/sh
# daemon.sh — 常驻轻量守护：按档位 + 屏幕状态维持低延迟开关，兼顾热点重写、无线 ADB 固定端口、网页空闲回收
# 每次醒来算一次「现在该开还是该关」，变了才下发命令。
# 灭屏省电靠这里放开，亮屏立刻收回，比系统自己那套更跟手。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

mkdir -p "$DATA" 2>/dev/null
# 轮询等待用 FIFO + 内建 read -t：Android mksh 的 sleep 是 /system/bin/sleep 外部命令，
# 每轮多 fork 一次约 20ms（2s 开机轮询下白烧 1% CPU）。
_slp_fifo="$DATA/.tickfifo"
if [ ! -p "$_slp_fifo" ]; then
  rm -f "$_slp_fifo" 2>/dev/null
  mkfifo "$_slp_fifo" 2>/dev/null
fi
_have_fifo=0
if [ -p "$_slp_fifo" ]; then
  exec 3<>"$_slp_fifo" 2>/dev/null && _have_fifo=1
fi
echo $$ >"$DATA/daemon.pid"

# 配置只在变化时重读：mtime 变化或 FIFO 被 ctl 唤醒（ctl set 后写一行）都强制重读，
# 避免每轮 source 配置；用 mksh 内建 -nt 比较，不 fork stat。
_cfg_seen="$DATA/.cfg.seen"
read_cfg
: >"$_cfg_seen" 2>/dev/null
_force_cfg=0
log "守护启动（pid $$）"

tick=0
_ka_mask_prev=""
_keep_ok_since=""
_ka_slow=0
while :; do
  if [ "$_force_cfg" = "1" ] || [ "$CFG" -nt "$_cfg_seen" ]; then
    read_cfg
    : >"$_cfg_seen" 2>/dev/null
    _force_cfg=0
  fi
  tick=$((tick + 1))
  boot_uptime_v; up=$BOOT_UPTIME

  want_state_v; want=$WANT_STATE
  force=0
  [ $((tick % REASSERT)) -eq 0 ] && force=1
  ll_sync "$want" "$force"

  wifi_data_boot_apply
  hs_boot_apply
  conn_boot_apply bt "$BT_BOOT"
  conn_boot_apply usbt "$USBT_BOOT"
  # 保持开启（掉线自动恢复，真保持）：放在 hs_watch 前，热点被重新拉起时同一轮还能走 0→1 套用调优
  keep_apply
  # 限制 B 站 PCDN：开关开时每轮快速校验两层规则（掉了就重建），并周期性复查 B 站 UID/端口变化；
  # 开关关且有残留标记就清理。只做少量 iptables -C，空闲时几乎零开销。
  if [ "$BILI_PCDN" = "1" ]; then
    if ! bili_pcdn_check; then
      if bili_pcdn_apply; then
        log "限制 B 站 PCDN：已生效（本机 UID: ${BILI_UIDS:-未检测到 B 站}；拦截端口: ${BILI_PORTS}）"
      else
        log "限制 B 站 PCDN：规则下发失败（${BILI_ERR:-未知错误}）"
      fi
    elif [ $((tick % 20)) -eq 1 ]; then
      rdv "$DATA/bili.uids"; _bui_old=$RDV
      rdv "$DATA/bili.ports"; _bpo_old=$RDV
      bili_uids_v
      bili_ports_v
      if [ "$BILI_UIDS" != "$_bui_old" ] || [ "$BILI_PORTS" != "$_bpo_old" ]; then
        if bili_pcdn_apply; then
          log "限制 B 站 PCDN：B 站 UID/端口变化，已更新（本机 UID: ${BILI_UIDS:-未检测到 B 站}；拦截端口: ${BILI_PORTS}）"
        else
          log "限制 B 站 PCDN：规则更新失败（${BILI_ERR:-未知错误}）"
        fi
      fi
    fi
  elif [ -f "$DATA/bili.on" ]; then
    bili_pcdn_cleanup
    log "限制 B 站 PCDN：已关闭，规则已清除"
  fi
  # 保持项稳定一段时间后把轮询从 poll 放慢到 keep_slow（默认 30s）；一有异常/配置变化立刻恢复。
  _ka_mask="$KEEP_WIFI$KEEP_DATA$KEEP_HS$KEEP_BT$KEEP_USBT"
  if [ "$_ka_mask" != "$_ka_mask_prev" ]; then
    _ka_mask_prev=$_ka_mask
    _keep_ok_since=""
    if [ "$_ka_slow" = "1" ]; then
      _ka_slow=0
      log "保持开启配置变化，恢复 ${POLL}s 轮询"
    fi
  fi
  if [ "$KEEP_ANY" = "1" ]; then
    if [ "$KEEP_ACTIVE_OK" = "1" ]; then
      [ -n "$_keep_ok_since" ] || _keep_ok_since=$up
      if [ "$_ka_slow" != "1" ] && [ $((up - _keep_ok_since)) -ge "$KEEP_STABLE" ]; then
        _ka_slow=1
        log "保持开启已稳定 ${KEEP_STABLE}s，轮询放慢到 ${KEEP_SLOW}s"
      fi
    else
      if [ "$_ka_slow" = "1" ]; then
        log "保持开启检测到异常，恢复 ${POLL}s 轮询"
      fi
      _keep_ok_since=""
      _ka_slow=0
    fi
  else
    _keep_ok_since=""
    _ka_slow=0
  fi

  hs_watch
  # ADB 端口看护：开机前 3 分钟每轮查（尽早固定端口）；稳定后每 8 轮（约 60~120s）查一次。
  if [ "$up" -lt 180 ] || [ $((tick % 8)) -eq 1 ]; then
    adb_port_watch
  fi
  # 网页空闲回收：网页开着时由守护做心跳检查，页面关闭空闲 web_idle 秒后自动回收 httpd，
  # 不用额外常驻 watchdog.sh 进程。
  web_watch

  # 无事可做时把轮询拉长，少唤醒 CPU：客户端关闭（系统默认）或没连 WiFi（客户端半边跳过），
  # 也没开「热点启动自动套用」，且本开机周期的开机任务都已落地——这时每轮只是几次内建读文件。
  sl=$POLL
  # 开机阶段：还有开机任务没落地就用 1s 短轮询，让热点/WiFi/移动数据/蓝牙/USB 尽早动手；
  # 开机 3 分钟后不论有没有任务都回到 poll，避免因为有任务一直失败而长期高频唤醒 CPU。
  if [ "$up" -lt 180 ] && boot_pending; then
    sl=1
  elif [ "$KEEP_ANY" = "1" ]; then
    if [ "$_ka_slow" = "1" ] && [ "$sl" -lt "$KEEP_SLOW" ]; then
      sl=$KEEP_SLOW
    fi
  elif { [ "$want" = "na" ] || [ "$want" = "off" ]; } && [ "$HS_AUTO" != "1" ] && ! boot_pending; then
    [ "$sl" -lt 60 ] && sl=60
  fi
  if [ "$_have_fifo" = "1" ]; then
    if read -t "$sl" _slp_dummy <&3 2>/dev/null; then
      _force_cfg=1
    fi
  else
    sleep "$sl"
  fi
done