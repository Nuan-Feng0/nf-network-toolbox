#!/system/bin/sh
# guard.sh — 守护的看护，同时是 daemon.sh 的父进程（wait 模型，不再每 30s 轮询）。
# daemon 退出时 wait 立刻返回：如果是 ctl restart 触发的（.restarting 标记 20s 内）就立即拉起；
# 如果是异常退出则按 10 分钟最多 5 次的退避策略拉起；模块停用时休眠等待。
# 平时完全阻塞在 wait 上，零周期唤醒、零 CPU 占用。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

mkdir -p "$DATA" 2>/dev/null
echo $$ >"$DATA/guard.pid"
log "看护启动（pid $$）"

# 如果已有一个不是本看护子进程的守护在跑（旧版或手动起的），先等它退出再接管。
# 用 1s 短等，避免 ctl restart 时接管延迟超过 ctl 等待时间。
if daemon_pid >/dev/null 2>&1; then
  while daemon_pid >/dev/null 2>&1; do
    sleep 1
  done
fi

starts=0
win_start=$(date +%s)
while :; do
  read_cfg
  if [ "$ENABLED" != "1" ]; then
    sleep 30
    continue
  fi

  # 直接把 daemon 作为子进程启动并 wait；daemon 异常退出时 wait 立即返回。
  sh "$MODDIR/daemon.sh" >/dev/null 2>&1 </dev/null &
  cpid=$!
  wait "$cpid"

  read_cfg
  [ "$ENABLED" = "1" ] || { sleep 1; continue; }

  # 手动重启：ctl.sh 先写 .restarting 再杀旧 daemon，这里看到标记立即拉起，不计入异常退避
  rdv "$DATA/.restarting"; _rmk=$RDV
  case "$_rmk" in ''|*[!0-9]*) _rmk=0 ;; esac
  now=$(date +%s)
  if [ "$_rmk" != "0" ] && [ $((now - _rmk)) -lt 20 ]; then
    log "看护：按重启指令重新拉起守护"
    sleep 0.2
    continue
  fi

  # 10 分钟滑动窗口内最多拉起 5 次，连续崩溃时停 10 分钟
  if [ $((now - win_start)) -gt 600 ]; then starts=0; win_start=$now; fi
  if [ "$starts" -ge 5 ]; then
    log "看护：10 分钟内守护反复退出（已重启 $starts 次），暂停 10 分钟后再试"
    sleep 600
    starts=0
    win_start=$(date +%s)
    continue
  fi
  starts=$((starts + 1))
  log "看护：守护退出（pid $cpid），重新拉起（第 $starts 次）"
  sleep 1
done