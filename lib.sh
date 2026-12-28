#!/system/bin/sh
# lib.sh — NF网络工具箱 公共部分：路径、配置、客户端低延迟开关、热点配置、蓝牙热点、无线 ADB 端口
# 由 ctl.sh / daemon.sh / action.sh / watchdog.sh / stop.sh / uninstall.sh 引用，不单独执行。
# 调用方必须先设置 MODDIR；测试时可用 WLL_DATA 覆盖数据目录。

# 模块数据只有 root（脚本 / CGI / WebUI）会访问：新建文件默认 600/700，
# 旧版遗留的 777 目录与 666 配置/日志在首次加载时收紧一次（用标记避免每次脚本调用都 fork chmod）。
umask 077
DATA=${WLL_DATA:-/data/adb/wifi_tuner}
CFG=$DATA/config.conf
DEFCFG=$MODDIR/config.conf
BT_DEX=$MODDIR/bin/bthelper.dex
LOG=$DATA/wifi.log

mkdir -p "$DATA" 2>/dev/null
[ -f "$CFG" ] || cp "$DEFCFG" "$CFG" 2>/dev/null
if [ ! -f "$DATA/.perm" ]; then
  chmod 700 "$DATA" 2>/dev/null
  [ -f "$CFG" ] && chmod 600 "$CFG" 2>/dev/null
  [ -f "$LOG" ] && chmod 600 "$LOG" 2>/dev/null
  : >"$DATA/.perm" 2>/dev/null
fi

# 读单行文件（去行尾换行与 \r，保留值里的空格，比如 adb.tries 的 "bootid 次数"）。
# 注意：Android mksh 里 $(...) 每次都要 fork 子 shell（实测约 10ms），printf 也是外部命令（约 20ms）。
# 所以拆成 rdv（结果放全局 RDV，热路径直接调用）+ rd（兼容旧调用方，echo 对外的写法）。
rdv() {
  _rd_v=""
  IFS= read -r _rd_v 2>/dev/null < "$1"
  RDV=${_rd_v%$'\r'}
}
rd() { rdv "$1"; print -rn -- "$RDV"; }

# 进程内「现在」（系统开机秒数，整数）。读 /proc/uptime 是纯内建读，不 fork；
# 旧版每个 TTL 判断都 $(date +%s)，一次 status 能撞十几次，每次 30~50ms。
# 只用于缓存有效期计算（与墙上时间无关更稳），日志时间仍用 date。
read -r _NF_UP _NF_IDLE < /proc/uptime 2>/dev/null
_NF_NOW=${_NF_UP%%.*}
case "$_NF_NOW" in ''|*[!0-9]*) _NF_NOW=0 ;; esac

# 当前 epoch 秒：Android mksh 自带 EPOCHREALTIME（零 fork），老 shell 没有才退回 date。
now_epoch_v() {
  case "${EPOCHREALTIME:-}" in
    *.*) EPOCH_V=${EPOCHREALTIME%%.*} ;;
    *) EPOCH_V="" ;;
  esac
  case "$EPOCH_V" in
    ''|*[!0-9]*) EPOCH_V=$(date +%s 2>/dev/null); EPOCH_V=${EPOCH_V:-0} ;;
  esac
}

# 本次开机的 boot_id，进程启动时用内建 read 读一次缓存起来；
# 旧版每次 hs_boot_id 都 cat|tr 两个 fork（每次 20~23ms），守护一轮能调用好几次。
_NF_BOOT_ID=""
read -r _NF_BOOT_ID 2>/dev/null < /proc/sys/kernel/random/boot_id
_NF_BOOT_ID=${_NF_BOOT_ID%$'\r'}

# 保持开启：每项下一次允许尝试的开机秒数（进程内状态，守护重启后从 0 开始立即检查）
_KA_WIFI_NEXT=0
_KA_DATA_NEXT=0
_KA_HS_NEXT=0
_KA_BT_NEXT=0
_KA_USBT_NEXT=0
# 保持项日志节流时间戳（重复失败/重开每 300s 只写一条日志，避免失败时刷屏）
_KA_LOG_WIFI=0
_KA_LOG_DATA=0
_KA_LOG_HS=0
_KA_LOG_BT=0
_KA_LOG_USBT=0
# 最近一轮 keep 检查结果：1=所有启用的保持项都正常，0=有空项异常/刚执行过恢复
KEEP_ACTIVE_OK=0
# 全部保持项连续正常达到 KEEP_STABLE 秒后，守护轮询放慢到 KEEP_SLOW 秒
KEEP_STABLE=${NF_KEEP_STABLE:-300}
KEEP_SLOW=${NF_KEEP_SLOW:-30}

# 三种 root 方案的 busybox 位置（Magisk / KernelSU / APatch）
find_busybox() {
  for b in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
    [ -x "$b" ] && { echo "$b"; return 0; }
  done
  command -v busybox 2>/dev/null && return 0
  return 1
}

# clamp 值 下限 上限 —— 非数字或越界都收进区间（结果放 CLAMP_V，避免热路径套 $(...)）
clamp_v() {
  _cv=$1
  case "$_cv" in ''|*[!0-9-]*) _cv=$2 ;; esac
  [ "$_cv" -lt "$2" ] && _cv=$2
  [ "$_cv" -gt "$3" ] && _cv=$3
  CLAMP_V=$_cv
}
clamp() { clamp_v "$1" "$2" "$3"; echo "$CLAMP_V"; }

# 无线 ADB 端口：1024~65535 才算有效；空 / 越界一律当「不固定」
adb_port_norm_v() {
  case "$1" in ''|*[!0-9]*) ADB_PORT_V=""; return ;; esac
  if [ "$1" -ge 1024 ] 2>/dev/null && [ "$1" -le 65535 ] 2>/dev/null; then
    ADB_PORT_V=$1
  else
    ADB_PORT_V=""
  fi
}
adb_port_norm() { adb_port_norm_v "$1"; echo "$ADB_PORT_V"; }

read_cfg() {
  ENABLED=1; MODE=off; CLIENT_GATE=auto; POLL=15; REASSERT=4; WEB_IDLE=60
  HS_ENABLED=1; HS_PROFILE=off; HS_AUTO=0; HS_BOOT=0; BT_BOOT=0; USBT_BOOT=0; WIFI_BOOT=0; DATA_BOOT=0
  KEEP_WIFI=0; KEEP_DATA=0; KEEP_HS=0; KEEP_BT=0; KEEP_USBT=0
  BILI_PCDN=0; BILI_PCDN_PORTS=""
  HS_BAND=5; HS_WIDTH=80; HS_CHANNEL=0; HS_DTIM=2; HS_MAXSTA=16; HS_LEGACY=1
  ADB_PORT=""
  LOG=$DATA/wifi.log
  [ -f "$CFG" ] && . "$CFG"

  ENABLED=${enabled:-$ENABLED}
  MODE=${mode:-$MODE}
  CLIENT_GATE=${client_gate:-$CLIENT_GATE}
  POLL=${poll:-$POLL}
  REASSERT=${reassert:-$REASSERT}
  WEB_IDLE=${web_idle:-$WEB_IDLE}
  HS_ENABLED=${hs_enabled:-$HS_ENABLED}
  HS_PROFILE=${hs_profile:-$HS_PROFILE}
  HS_AUTO=${hs_auto:-$HS_AUTO}
  HS_BOOT=${hs_boot:-$HS_BOOT}
  BT_BOOT=${bt_boot:-$BT_BOOT}
  USBT_BOOT=${usbt_boot:-$USBT_BOOT}
  WIFI_BOOT=${wifi_boot:-$WIFI_BOOT}
  DATA_BOOT=${data_boot:-$DATA_BOOT}
  KEEP_WIFI=${keep_wifi:-$KEEP_WIFI}
  KEEP_DATA=${keep_data:-$KEEP_DATA}
  KEEP_HS=${keep_hs:-$KEEP_HS}
  KEEP_BT=${keep_bt:-$KEEP_BT}
  KEEP_USBT=${keep_usbt:-$KEEP_USBT}
  BILI_PCDN=${bili_pcdn:-$BILI_PCDN}
  BILI_PCDN_PORTS=${bili_pcdn_ports:-$BILI_PCDN_PORTS}
  HS_BAND=${hs_band:-$HS_BAND}
  HS_WIDTH=${hs_width:-$HS_WIDTH}
  HS_CHANNEL=${hs_channel:-$HS_CHANNEL}
  HS_DTIM=${hs_dtim:-$HS_DTIM}
  HS_MAXSTA=${hs_maxsta:-$HS_MAXSTA}
  HS_LEGACY=${hs_legacy:-$HS_LEGACY}
  ADB_PORT=${adb_port:-$ADB_PORT}
  LOG=${log:-$LOG}

  clamp_v "$POLL" 5 120; POLL=$CLAMP_V
  clamp_v "$REASSERT" 1 60; REASSERT=$CLAMP_V
  clamp_v "$WEB_IDLE" 10 3600; WEB_IDLE=$CLAMP_V
  case "$HS_CHANNEL" in auto) ;; *) clamp_v "$HS_CHANNEL" 0 6000; HS_CHANNEL=$CLAMP_V ;; esac
  case "$HS_DTIM" in auto) ;; *) clamp_v "$HS_DTIM" 1 3; HS_DTIM=$CLAMP_V ;; esac
  case "$HS_MAXSTA" in auto) ;; *) clamp_v "$HS_MAXSTA" 1 32; HS_MAXSTA=$CLAMP_V ;; esac
  case "$MODE" in off|screen_on|always) ;; *) MODE=off ;; esac
  case "$CLIENT_GATE" in auto|always) ;; *) CLIENT_GATE=auto ;; esac
  case "$ENABLED" in 0|1) ;; *) ENABLED=1 ;; esac
  case "$HS_ENABLED" in 0|1) ;; *) HS_ENABLED=1 ;; esac
  case "$HS_AUTO" in 0|1) ;; *) HS_AUTO=0 ;; esac
  case "$HS_BOOT" in 0|1) ;; *) HS_BOOT=0 ;; esac
  case "$BT_BOOT" in 0|1) ;; *) BT_BOOT=0 ;; esac
  case "$USBT_BOOT" in 0|1) ;; *) USBT_BOOT=0 ;; esac
  case "$WIFI_BOOT" in 0|1) ;; *) WIFI_BOOT=0 ;; esac
  case "$DATA_BOOT" in 0|1) ;; *) DATA_BOOT=0 ;; esac
  case "$KEEP_WIFI" in 0|1) ;; *) KEEP_WIFI=0 ;; esac
  case "$KEEP_DATA" in 0|1) ;; *) KEEP_DATA=0 ;; esac
  case "$KEEP_HS" in 0|1) ;; *) KEEP_HS=0 ;; esac
  case "$KEEP_BT" in 0|1) ;; *) KEEP_BT=0 ;; esac
  case "$KEEP_USBT" in 0|1) ;; *) KEEP_USBT=0 ;; esac
  case "$KEEP_WIFI$KEEP_DATA$KEEP_HS$KEEP_BT$KEEP_USBT" in *1*) KEEP_ANY=1 ;; *) KEEP_ANY=0 ;; esac
  case "$BILI_PCDN" in 0|1) ;; *) BILI_PCDN=0 ;; esac
  case "$BILI_PCDN_PORTS" in *[!0-9,]*) BILI_PCDN_PORTS="" ;; esac
  case "$HS_PROFILE" in off|balanced|lowlat|compat|custom) ;; *) HS_PROFILE=off ;; esac
  case "$HS_BAND" in 5|2.4|auto) ;; *) HS_BAND=5 ;; esac
  case "$HS_WIDTH" in 20|40|80|auto) ;; *) HS_WIDTH=80 ;; esac
  case "$HS_LEGACY" in 0|1|auto) ;; *) HS_LEGACY=1 ;; esac
  adb_port_norm_v "$ADB_PORT"; ADB_PORT=$ADB_PORT_V
}

log() {
  _logd=${LOG%/*}
  [ "$_logd" = "$LOG" ] && _logd=.
  [ -d "$_logd" ] || mkdir -p "$_logd" 2>/dev/null
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$LOG" 2>/dev/null
  # 按大小轮转：旧版每写一条都 wc -l 一次，开机 2s 档下等于白烧 fork（一天几万次）
  _lsz=$(stat -c %s "$LOG" 2>/dev/null)
  case "$_lsz" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_lsz" -gt 65536 ]; then
    tail -n 300 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG" 2>/dev/null
  fi
}

# ---------- 关于 dumpsys：一律管道直读，不落盘 ----------
# 4.2 中途试过「把 dumpsys 结果缓存到 /data 复用」，实测反而是负优化：
# dumpsys tethering 一份 500KB+、dumpsys power 100KB+，写一遍就要 300ms，
# 前端 5s 一拉等于持续往闪存里灌垃圾。正确做法是管道 + grep -m1/-q 让它被 SIGPIPE 掐断，
# dumpsys wifi 全量 330ms、早退只要 18ms。热字段改用属性/接口/SETF 组合判断（见 usbt_tether_state_fast）。


# Awake / Dozing / Asleep / Unknown
# 直接管道 + grep -m1（dumpsys 会被 SIGPIPE 提前掐断，80ms 内），不再把 100KB+ 落到 /data：
# 前端 5s 一拉，落盘那份等于天天往闪存写百兆级垃圾。
screen_state_v() {
  _ss=$(dumpsys power 2>/dev/null | grep -m1 -o 'mWakefulness=[A-Za-z]*' | cut -d= -f2)
  [ -z "$_ss" ] && _ss=Unknown
  SCREEN_STATE=$_ss
}
screen_state() { screen_state_v; echo "$SCREEN_STATE"; }

# 目前生效值：enabled / disabled / 空（未知）
applied_state() { rd "$DATA/applied"; }

# WiFi 省电开关的真实状态：on / off / 空
# 2026-12-15 在 K90 上发现：cmd wifi force-low-latency-mode enabled 只置了内部锁，
# iw dev wlan0 get power_save 仍是 on，网关 ping 平均 15.6ms（PC 3.9ms）。
# 手动 iw set power_save off 后掉到 6.8ms —— 必须真关掉硬件省电才有效。
# 接口名不写死：用 sta_iface 探测（部分机型 STA 不在 wlan0）。
power_save_state() {
  # 没装 iw 的机器直接返回空：调用方 ll_apply 会跳过硬件校验，以 cmd wifi 结果为准
  command -v iw >/dev/null 2>&1 || return 0
  # busybox grep 不支持 \b，用 sed 取冒号后的值
  iw dev "$(sta_iface)" get power_save 2>/dev/null | sed -n 's/.*: *//p' | tr -d ' \r\n' | head -c 4
}

last_error() { rd "$DATA/last_error"; }

# 真正下发命令。cmd wifi 需要 root（普通 shell 会 SecurityException）
ll_apply() {
  want=$1
  out=$(cmd wifi force-low-latency-mode "$want" 2>&1)
  case "$out" in
    '') ;;
    *) echo "$out" >"$DATA/last_error" 2>/dev/null; return 1 ;;
  esac
  # 读回确认（硬件层没关掉就算失败，交给下一轮重试）；没有 iw 的机器跳过硬件校验
  if command -v iw >/dev/null 2>&1; then
    _llif=$(sta_iface)
    if [ "$want" = "enabled" ]; then
      iw dev "$_llif" set power_save off >/dev/null 2>&1
    else
      iw dev "$_llif" set power_save on >/dev/null 2>&1
    fi
    ps=$(power_save_state)
    if [ "$want" = "enabled" ] && [ "$ps" != "off" ]; then
      echo "power_save 读回=$ps，未关掉" >"$DATA/last_error" 2>/dev/null
      return 1
    fi
  fi
  echo "$want" >"$DATA/applied" 2>/dev/null
  rm -f "$DATA/last_error" 2>/dev/null
  return 0
}

# 只在状态变了才下发；force=1 时无条件重下（用于 reassert / 手动应用）
# 重下但值没变时不写日志，免得日志被 reassert 刷满
# want=off（客户端档位关闭 / 模块停用）= 系统默认：全新安装或已是 off 什么都不下发；
# 只有之前由模块开着（applied=enabled）才恢复一次系统默认，之后不再干预。
ll_sync() {
  want=$1; force=$2
  [ "$want" = "na" ] && return 0
  rdv "$DATA/applied"; cur=$RDV
  if [ "$want" = "off" ]; then
    [ "$cur" = "off" ] && return 0
    if [ "$cur" = "enabled" ]; then
      if ll_apply disabled; then
        echo off >"$DATA/applied" 2>/dev/null
        rm -f "$DATA/last_error" 2>/dev/null
        log "客户端调优关闭 → 已恢复系统默认（模式 $MODE）"
        return 0
      else
        [ "$force" = "1" ] && log "恢复系统默认失败：$(last_error)"
        return 1
      fi
    fi
    # 之前是 disabled 或空（全新安装）：不主动下发任何命令，只记成 off
    echo off >"$DATA/applied" 2>/dev/null
    rm -f "$DATA/last_error" 2>/dev/null
    [ "$cur" = "disabled" ] && [ "$force" = "1" ] && log "客户端调优关闭（系统默认，不再干预）"
    return 0
  fi
  changed=0
  [ "$cur" = "$want" ] || changed=1
  # 文件记着 enabled，但硬件省电又被系统/驱动打开了 → 也算漂移，重下
  if [ "$want" = "enabled" ] && [ "$(power_save_state)" = "on" ]; then changed=1; fi
  [ "$force" != "1" ] && [ "$changed" = "0" ] && return 0
  if ll_apply "$want"; then
    [ "$changed" = "1" ] && log "低延迟模式 → $want（模式 $MODE，屏幕 $(screen_state)）"
    return 0
  else
    [ "$changed" = "1" ] && log "下发失败：$(last_error)"
    return 1
  fi
}

# 按配置 + 屏幕状态算出「现在应该是什么」
# off = 客户端调优关闭（保持系统默认，不下发）
# na  = 当下不适合下发（没连 WiFi 且 client_gate=auto），守护跳过、不做无意义切换
# $1=已经取到的屏幕状态（可选）；一次 status 里既算 applied 又算 want，别为它 fork 两次
want_state_v() {
  WANT_STATE=off
  [ "$ENABLED" = "1" ] || return 0
  [ "$MODE" = "off" ] && return 0
  if [ "$CLIENT_GATE" = "auto" ]; then
    sta_connected || { WANT_STATE=na; return 0; }
  fi
  case "$MODE" in
    always) WANT_STATE=enabled ;;
    screen_on)
      _ws_scr=$1
      if [ -z "$_ws_scr" ]; then screen_state_v; _ws_scr=$SCREEN_STATE; fi
      case "$_ws_scr" in
        Awake) WANT_STATE=enabled ;;
        *) WANT_STATE=disabled ;;
      esac
      ;;
    *) WANT_STATE=off ;;
  esac
}
want_state() { want_state_v "$1"; echo "$WANT_STATE"; }

# 这台机器的 STA 接口在不在、有没有真的连上（carrier=1 才算连上）。
# 热点机平时不连 WiFi，但偶尔也会临时当客户端，所以只做判定，
# 下发与否交给 client_gate：auto=连着才下发，always=不管连没连都下发。

# ---------- 接口探测（不写死 wlan0） ----------
# 不同 ROM 的接口名不一样：STA 常见 wlan0/wlan1，AP 常见 ap0/softap0，也有机型直接拿
# wlan2 当 AP（K60 就是：wlan0 空着当 STA、wlan2 当 AP）。旧版一律认 wlan0，热点机上
# 本机 IP / 流量统计 / 省电开关全读错。可用 NF_STA_IF / NF_AP_IF 手工指定。
iface_ipv4() {   # $1=接口名 → 该接口第一个 IPv4
  [ -n "$1" ] || return 0
  ip -4 addr show "$1" 2>/dev/null | sed -n 's/.*inet \([0-9][0-9.]*\)\/.*/\1/p' | head -1
}

iface_exists() { [ -d "/sys/class/net/$1" ]; }

_iface_cache() {   # $1=key  $2=值（不传=只读；探测结果缓存 60s，别每轮都扫 sysfs）
  # 缓存文件第一列存「写入时的开机秒数」，读回来纯内建 read —— 旧版 stat/date/cat 各 fork 一次，一次 status 就十几回
  _icf="$DATA/.iface.$1"
  # 现读 /proc/uptime，不用 lib 启动时缓存的 _NF_NOW：守护是长驻进程，用启动时的值会让缓存永不过期
  _iu=""; read -r _iu _ 2>/dev/null < /proc/uptime
  _iu=${_iu%%.*}
  case "$_iu" in ''|*[!0-9]*) _iu=$_NF_NOW ;; esac
  if [ -z "$2" ]; then
    [ -r "$_icf" ] || return 0
    _ict=""; _icv=""; read -r _ict _icv 2>/dev/null <"$_icf"
    case "$_ict" in ''|*[!0-9]*) return 0 ;; esac
    [ -n "$_icv" ] || return 0
    _idt=$(( _iu - _ict ))
    # 负数 = 缓存是上一次开机写的（重启后 uptime 归零），直接作废，别把旧接口名当好缓存用
    [ "$_idt" -ge 0 ] && [ "$_idt" -le 60 ] && echo "$_icv"
    return 0
  fi
  print -r -- "$_iu $2" >"$_icf" 2>/dev/null
}

_iface_cache_read_v() {   # $1=key → 结果放 ICV（纯内建，无子 shell）
  ICV=""
  _icf="$DATA/.iface.$1"
  _iu=""; read -r _iu _ 2>/dev/null < /proc/uptime
  _iu=${_iu%%.*}
  case "$_iu" in ''|*[!0-9]*) _iu=$_NF_NOW ;; esac
  [ -r "$_icf" ] || return 0
  _ict=""; _icv=""; read -r _ict _icv 2>/dev/null <"$_icf"
  case "$_ict" in ''|*[!0-9]*) return 0 ;; esac
  [ -n "$_icv" ] || return 0
  _idt=$(( _iu - _ict ))
  [ "$_idt" -ge 0 ] && [ "$_idt" -le 60 ] && ICV=$_icv
  return 0
}
_iface_cache_write_v() {  # $1=key $2=值
  _icf="$DATA/.iface.$1"
  _iu=""; read -r _iu _ 2>/dev/null < /proc/uptime
  _iu=${_iu%%.*}
  case "$_iu" in ''|*[!0-9]*) _iu=$_NF_NOW ;; esac
  print -r -- "$_iu $2" >"$_icf" 2>/dev/null
}

# 结果放全局 STA_IF，供 status 精简路径直接调用，省掉 $(sta_iface) 子 shell
sta_iface_v() {
  STA_IF=""
  if [ -n "$NF_STA_IF" ]; then STA_IF=$NF_STA_IF; return 0; fi
  _iface_cache_read_v sta
  if [ -n "$ICV" ] && [ -d "/sys/class/net/$ICV" ]; then STA_IF=$ICV; return 0; fi
  hs_ap_iface_v; _sap=$AP_IF
  _spick=""
  # 1) 有 IPv4 且不是热点口的 wlan 系接口
  for _sd in /sys/class/net/wlan* /sys/class/net/wl*; do
    [ -e "$_sd" ] || continue
    _sn=${_sd##*/}
    [ "$_sn" = "$_sap" ] && continue
    if [ -n "$(iface_ipv4 "$_sn")" ]; then _spick=$_sn; break; fi
  done
  # 2) 存在但不是热点口的 wlan 接口（没连网也算 STA 在场）
  if [ -z "$_spick" ]; then
    for _sd in /sys/class/net/wlan*; do
      [ -e "$_sd" ] || continue
      _sn=${_sd##*/}
      [ "$_sn" = "$_sap" ] && continue
      _spick=$_sn; break
    done
  fi
  [ -z "$_spick" ] && _spick=wlan0
  _iface_cache_write_v sta "$_spick"
  STA_IF=$_spick
  return 0
}
sta_iface() { sta_iface_v; echo "$STA_IF"; }

# 当前「真正在用」的接口：STA 有 IP → STA；否则 AP 有 IP → AP；再否则任意有 IPv4 的非 lo
active_iface() {
  _aif=$(sta_iface 2>/dev/null)
  [ -n "$_aif" ] && [ -n "$(iface_ipv4 "$_aif")" ] && { echo "$_aif"; return 0; }
  _aap=$(hs_ap_iface 2>/dev/null)
  [ -n "$_aap" ] && [ -n "$(iface_ipv4 "$_aap")" ] && { echo "$_aap"; return 0; }
  for _ad in /sys/class/net/*; do
    _an=${_ad##*/}
    [ "$_an" = "lo" ] && continue
    [ -n "$(iface_ipv4 "$_an")" ] && { echo "$_an"; return 0; }
  done
  return 1
}

sta_present() { [ -d "/sys/class/net/$(sta_iface)" ]; }

sta_connected() {
  _scif=$(sta_iface)
  [ -d "/sys/class/net/$_scif" ] || return 1
  [ "$(cat "/sys/class/net/$_scif/carrier" 2>/dev/null)" = "1" ]
}

# 网页服务是否在跑
# 进程名校验改成内建 read：/proc/pid/cmdline 里的 NUL 会被 shell 读成空，
# 「sh\0/data/.../httpd」读出来就是「sh/data/.../httpd」，照样能匹配关键字；
# 旧版每条都 tr|grep 两个 fork（一次 status 就 4 个），本机一个 fork 30ms。
web_pid() {
  pid=""; read -r pid 2>/dev/null <"$DATA/httpd.pid"
  [ -n "$pid" ] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  _pc=""; read -r _pc 2>/dev/null <"/proc/$pid/cmdline"
  case "$_pc" in *httpd*) echo "$pid"; return 0 ;; esac
  return 1
}

daemon_pid() {
  pid=""; read -r pid 2>/dev/null <"$DATA/daemon.pid"
  [ -n "$pid" ] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  _pc=""; read -r _pc 2>/dev/null <"/proc/$pid/cmdline"
  case "$_pc" in *daemon.sh*) echo "$pid"; return 0 ;; esac
  return 1
}

# 看护进程（guard.sh）：只负责把意外退出的守护拉回来
guard_pid() {
  pid=""; read -r pid 2>/dev/null <"$DATA/guard.pid"
  [ -n "$pid" ] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  _pc=""; read -r _pc 2>/dev/null <"/proc/$pid/cmdline"
  case "$_pc" in *guard.sh*) echo "$pid"; return 0 ;; esac
  return 1
}

# 页面心跳：每个请求刷一次，watchdog 靠它判空闲
touch_hb() { now_epoch_v; print -r -- "$EPOCH_V" >"$DATA/.last" 2>/dev/null; }

# ================= 热点侧（hostapd 配置） =================
# 澎湃 / MIUI 每次开热点都会重新生成 hostapd_wlan2.conf（实测 mtime 与热点启动时间只差 17ms），
# 所以改完必须让 hostapd 重读；SIGHUP 会踢掉所有客户端，默认只在手动确认或热点刚启动时用。

# hostapd 配置路径按机型自动探测（AOSP/Lineage 与 MIUI/澎湃路径不同）
HS_CONF_CANDIDATES="
/data/vendor/wifi/hostapd/hostapd_wlan2.conf
/data/misc/wifi/hostapd/hostapd_wlan2.conf
/data/vendor/wifi/hostapd/hostapd.conf
/data/misc/wifi/hostapd/hostapd.conf
"
HS_CONF=""
HS_BAK=""
# 备份按 conf 文件名分开存（hostapd_wlan2.conf.bak / hostapd.conf.bak），
# 换 AP 接口（wlan1↔wlan2）不会串档；旧版单份 hostapd.conf.bak 自动迁移一份过来
_hs_set_paths() {
  [ -n "$HS_CONF" ] || return 1
  _hpb=${HS_CONF##*/}
  HS_BAK="$DATA/$_hpb.bak"
  if [ ! -f "$HS_BAK" ] && [ -f "$DATA/hostapd.conf.bak" ]; then
    cp "$DATA/hostapd.conf.bak" "$HS_BAK" 2>/dev/null
  fi
}
hs_resolve_conf() {
  if [ -n "$HS_CONF" ] && [ -f "$HS_CONF" ]; then
    [ -n "$HS_BAK" ] || _hs_set_paths
    return 0
  fi
  for c in $HS_CONF_CANDIDATES; do
    if [ -f "$c" ]; then HS_CONF="$c"; _hs_set_paths; return 0; fi
  done
  # 兜底：sysfs/proc 找不到时按通配找（不同机型接口名 wlan2/softap0）
  for c in /data/vendor/wifi/hostapd/hostapd_*.conf /data/misc/wifi/hostapd/hostapd_*.conf; do
    [ -f "$c" ] && { HS_CONF="$c"; _hs_set_paths; return 0; }
  done
  return 1
}
HS_STAMP=$DATA/hs.stamp
HS_PROFILE_FILE=$DATA/hs.profile

hs_present() { hs_resolve_conf; }

# 档位 → 参数（写进 HS_* 变量；custom 直接用配置里的值）
hs_resolve() {
  case "$HS_PROFILE" in
    balanced) HS_BAND=5;   HS_WIDTH=80; HS_DTIM=2; HS_MAXSTA=16; HS_LEGACY=1 ;;
    lowlat)   HS_BAND=5;   HS_WIDTH=80; HS_DTIM=1; HS_MAXSTA=8;  HS_LEGACY=0 ;;
    compat)   HS_BAND=2.4; HS_WIDTH=20; HS_DTIM=1; HS_MAXSTA=8;  HS_LEGACY=1 ;;
    custom)   : ;;
    *) return 1 ;;
  esac
  return 0
}

# 把模板 conf 里的关键项替换掉，其余原样保留
# $1=当前 hostapd conf 模板，$2=系统原始备份（可选，供「系统默认/auto」项回退）
hs_render() {
  _hs_tpl=$1
  _hs_base=${2:-$HS_BAK}
  awk -v band="$HS_BAND" -v chan="$HS_CHANNEL" -v dtim="$HS_DTIM" \
      -v maxsta="$HS_MAXSTA" -v width="$HS_WIDTH" -v legacy="$HS_LEGACY" \
      -v base="$_hs_base" '
    BEGIN {
      split("dtim_period max_num_sta channel hw_mode freqlist ht_capab vht_oper_chwidth he_oper_chwidth supported_rates basic_rates", k, " ")
      for (i in k) managed[k[i]] = 1
      if (base != "") {
        while ((getline line < base) > 0) {
          sub(/\r$/, "", line)
          key = line; sub(/=.*/, "", key); gsub(/[ \t]/, "", key)
          if ((key in managed) && !(key in b)) b[key] = line
        }
        close(base)
      }
    }
    {
      line = $0; sub(/\r$/, "", line)
      key = line; sub(/=.*/, "", key); gsub(/[ \t]/, "", key)
      # 原模板的 ht_capab 单独收起来：80MHz 时原样保留（别抹掉 40MHz/SGI/LDPC 等能力位）
      if (key == "ht_capab") { if (saved_ht == "") saved_ht = line; next }
      if (key in managed) next
      print line
    }
    END {
      if (band == "auto") {
        if ("hw_mode" in b) print b["hw_mode"]
        if ("freqlist" in b) print b["freqlist"]
      } else if (band == "2.4") {
        print "hw_mode=g"
        print "freqlist=2400-2500"
      } else {
        print "hw_mode=a"
        print "freqlist=5160-5885"
      }
      if (chan == "auto") {
        if ("channel" in b) print b["channel"]; else print "channel=0"
      } else print "channel=" chan
      if (dtim == "auto") {
        if ("dtim_period" in b) print b["dtim_period"]
      } else print "dtim_period=" dtim
      if (maxsta == "auto") {
        if ("max_num_sta" in b) print b["max_num_sta"]
      } else print "max_num_sta=" maxsta
      if (width == "auto") {
        if ("ht_capab" in b) print b["ht_capab"]; else if (saved_ht != "") print saved_ht
        if ("vht_oper_chwidth" in b) print b["vht_oper_chwidth"]
        if ("he_oper_chwidth" in b) print b["he_oper_chwidth"]
      } else if (width == "80") {
        if (saved_ht != "") print saved_ht; else if ("ht_capab" in b) print b["ht_capab"]
        print "vht_oper_chwidth=1"
        print "he_oper_chwidth=1"
      } else if (width == "40") {
        print "ht_capab=[HT40+]"
        print "vht_oper_chwidth=0"
        print "he_oper_chwidth=0"
      } else {
        print "vht_oper_chwidth=0"
        print "he_oper_chwidth=0"
      }
      if (legacy == "auto") {
        if ("supported_rates" in b) print b["supported_rates"]
        if ("basic_rates" in b) print b["basic_rates"]
      } else if (legacy == "0") {
        print "supported_rates=60 90 120 180 240 360 480 540"
        print "basic_rates=60 120 240"
      }
    }' "$_hs_tpl"
}

# 写配置；$1=1 时写完立刻热重载（会踢掉客户端）
hs_apply() {
  hs_resolve_conf || return 1
  now=${1:-0}
  if [ "$HS_ENABLED" != "1" ] || [ "$HS_PROFILE" = "off" ]; then
    echo "热点调优已关闭，不写配置" >&2
    return 2
  fi
  hs_present || { echo "没有 hostapd 配置文件（这台机器可能不是热点机）" >&2; return 1; }
  hs_resolve || HS_PROFILE=custom
  [ -f "$HS_BAK" ] || cp "$HS_CONF" "$HS_BAK" 2>/dev/null
  hs_render "$HS_CONF" "$HS_BAK" >"$DATA/hostapd.new" 2>/dev/null
  [ -s "$DATA/hostapd.new" ] || { echo "生成配置失败" >&2; return 1; }
  cp "$DATA/hostapd.new" "$HS_CONF" 2>/dev/null || { echo "写入失败" >&2; return 1; }
  rm -f "$DATA/hostapd.new" 2>/dev/null
  echo "$HS_PROFILE" >"$HS_PROFILE_FILE" 2>/dev/null
  log "热点配置已写入：$HS_PROFILE / 频段 $HS_BAND / 带宽 $HS_WIDTH / DTIM $HS_DTIM / 上限 $HS_MAXSTA / 低速 $HS_LEGACY"
  if [ "$now" = "1" ]; then hs_reload; fi
  stat -c %Y "$HS_CONF" 2>/dev/null >"$HS_STAMP"
  md5sum "$HS_CONF" 2>/dev/null | cut -d' ' -f1 >"$DATA/hs.md5"
  return 0
}

# 热重载：找得到独立 hostapd 就 SIGHUP；找不到则配置留到下次热点启动生效（AOSP/wificond 机型）
hs_reload() {
  hs_resolve_conf || return 1
  pid=""
  for n in hostapd hostapd_wlan0 hostapd_wlan2; do
    pid=$(pidof "$n" 2>/dev/null | head -1); [ -n "$pid" ] && break
  done
  if [ -z "$pid" ]; then
    log "没有独立 hostapd 进程（机型由 wificond 管理），配置已写入，下次开热点生效"
    stat -c %Y "$HS_CONF" 2>/dev/null >"$HS_STAMP"
    return 0
  fi
  kill -HUP "$pid" 2>/dev/null
  # 旧版固定 sleep 3：开机 2s 档时一次热重载就把 tick 拉到 5s+。
  # 现在改成轮询进程存活（最多 2s），hostapd 真挂了能立刻发现并还原，成功路径也不白等。
  _rl=0
  while [ $_rl -lt 10 ]; do
    [ -r "/proc/$pid/cmdline" ] || break
    sleep 0.2
    _rl=$((_rl + 1))
  done
  if [ -r "/proc/$pid/cmdline" ]; then
    log "已热重载（客户端会重连一次）"
    stat -c %Y "$HS_CONF" 2>/dev/null >"$HS_STAMP"
    return 0
  fi
  log "热重载后 hostapd 不在了，正在还原配置"
  [ -f "$HS_BAK" ] && cp "$HS_BAK" "$HS_CONF" 2>/dev/null
  return 1
}

# 还原成系统生成的原版（同样要热重载才生效）
hs_restore() {
  hs_resolve_conf || return 1
  [ -f "$HS_BAK" ] || { echo "还没有备份" >&2; return 1; }
  cp "$HS_BAK" "$HS_CONF" 2>/dev/null || { echo "还原失败" >&2; return 1; }
  log "热点配置已还原成系统生成的原版"
  return 0
}

# 当前 conf 的关键项（k=v 每行一个；缺的项写 -，别留空让人误判）
# 一次 awk 读完：旧版 7 次 grep -m1 各扫一遍文件，status 里光这一项就 175ms。
hs_info() {
  hs_resolve_conf || return 1
  [ -f "$HS_CONF" ] || return 1
  awk '
    { k = $0; sub(/=.*/, "", k); gsub(/[ \t]/, "", k) }
    k == "hw_mode" || k == "channel" || k == "freqlist" || k == "dtim_period" \
      || k == "max_num_sta" || k == "vht_oper_chwidth" || k == "basic_rates" {
        if (!(k in v)) { v[k] = $0; sub(/^[^=]*=/, "", v[k]) }
      }
    END {
      split("hw_mode channel freqlist dtim_period max_num_sta vht_oper_chwidth basic_rates", o, " ")
      for (i = 1; i <= 7; i++) print o[i] "=" ((o[i] in v) ? v[o[i]] : "-")
    }' "$HS_CONF" 2>/dev/null
}

# 档位解析后的目标值，页面上直接显示，免得配置项和档位两套值对不上
hs_effective() {
  b=$HS_BAND; w=$HS_WIDTH; d=$HS_DTIM; m=$HS_MAXSTA; l=$HS_LEGACY
  case "$HS_PROFILE" in
    balanced) b=5;   w=80; d=2; m=16; l=1 ;;
    lowlat)   b=5;   w=80; d=1; m=8;  l=0 ;;
    compat)   b=2.4; w=20; d=1; m=8;  l=1 ;;
    off) echo "不干预"; return ;;
  esac
  case "$b" in auto) b_t=自动 ;; *) b_t="${b}G" ;; esac
  case "$w" in auto) w_t=自动带宽 ;; *) w_t="${w}MHz" ;; esac
  case "$d" in auto) d_t=DTIM默认 ;; *) d_t="DTIM${d}" ;; esac
  case "$m" in auto) m_t=上限默认 ;; *) m_t="上限${m}" ;; esac
  case "$l" in auto) l_t=低速默认 ;; 1) l_t=低速保留 ;; *) l_t=低速关 ;; esac
  echo "${b_t}/${w_t}/${d_t}/${m_t}/${l_t}"
}

# 期望写进 conf 的关键项（每行 k=v；值里可以带空格，例如 basic_rates）
# 只列真正影响行为、且多数机型在系统重写时会保留的项。
# 注意：档位不是 custom 时，真正写进 conf 的是档位预设值而不是 config 里的原始值，
# 所以这里必须自己解析一次；否则调用方漏了 hs_resolve 就会永远判「不一致」，
# 白热重载一次把刚连上的客户端踢掉。整段放子 shell，不污染调用方的 HS_* 变量。
hs_expected() {
  (
    hs_resolve >/dev/null 2>&1 || HS_PROFILE=custom
    case "$HS_BAND" in
      2.4) echo "hw_mode=g"; echo "freqlist=2400-2500" ;;
      5)   echo "hw_mode=a"; echo "freqlist=5160-5885" ;;
      auto) ;;
    esac
    case "$HS_CHANNEL" in auto) ;; *) echo "channel=$HS_CHANNEL" ;; esac
    case "$HS_DTIM" in auto) ;; *) echo "dtim_period=$HS_DTIM" ;; esac
    case "$HS_MAXSTA" in auto) ;; *) echo "max_num_sta=$HS_MAXSTA" ;; esac
    case "$HS_WIDTH" in
      80) echo "vht_oper_chwidth=1"; echo "he_oper_chwidth=1" ;;
      40) echo "ht_capab=[HT40+]"; echo "vht_oper_chwidth=0"; echo "he_oper_chwidth=0" ;;
      20) echo "vht_oper_chwidth=0"; echo "he_oper_chwidth=0" ;;
      auto) ;;
    esac
    # 低延迟档的「低速关」靠这两行；系统若抹掉必须能发现并补写
    if [ "$HS_LEGACY" = "0" ]; then
      echo "supported_rates=60 90 120 180 240 360 480 540"
      echo "basic_rates=60 120 240"
    fi
  )
}

# conf 里的关键项是不是已经是我们想要的值。
# 2026-12-21 K60 实测：系统在 startTethering 时会重写 hostapd_wlan2.conf（mtime 变），
# 但只改它自己管的行，我们写的 dtim_period / max_num_sta / hw_mode 等被原样保留且随 hostapd
# 启动一起生效。所以判断「要不要热重载」必须看内容，不能看 mtime —— 看 mtime 就会在每次开热点
# 后无谓地 SIGHUP 一次，把刚开始关联的客户端全踢掉重连。
# 4.3：期望值通过环境变量传给 awk（ENVIRON），不再每轮往 /data 写 .hs.want 临时文件。
# 注意不能走 awk -v：BSD/Android 的 awk 遇到 -v 里带换行会报 "newline in string"。
hs_conf_ok() {
  hs_resolve_conf || return 1
  [ -f "$HS_CONF" ] || return 1
  _okw=$(hs_expected 2>/dev/null) || return 1
  [ -n "$_okw" ] || return 0
  NFWANT=$_okw awk '
    BEGIN {
      n = split(ENVIRON["NFWANT"], a, "\n")
      for (i = 1; i <= n; i++) {
        j = index(a[i], "=")
        if (j > 0) w[substr(a[i], 1, j - 1)] = substr(a[i], j + 1)
      }
    }
    {
      i = index($0, "="); if (i <= 0) next
      k = substr($0, 1, i - 1); gsub(/[ \t\r]/, "", k)
      if (k in w) {
        v = substr($0, i + 1); sub(/\r$/, "", v)
        got[k] = v; seen[k] = 1
      }
    }
    END {
      for (k in w) if (!(k in seen) || got[k] != w[k]) exit 1
      exit 0
    }' "$HS_CONF" 2>/dev/null
}

# 连续几次都判不一致才算「真被覆盖」：系统重写配置的瞬间可能读到半截文件，
# 只查一次容易误判，进而白热重载一次把客户端踢掉。
hs_conf_stable_ok() {
  _cs=0
  while [ $_cs -lt 3 ]; do
    hs_conf_ok && return 0
    sleep 0.4
    _cs=$((_cs + 1))
  done
  return 1
}

# 配置是否还是我们写进去的那一版（MIUI 重生成后就对不上了）
hs_dirty() {
  hs_resolve_conf || return 1
  [ -f "$DATA/hs.md5" ] || return 1
  want=$(rd "$DATA/hs.md5")
  [ -z "$want" ] && return 1
  cur=$(md5sum "$HS_CONF" 2>/dev/null | cut -d' ' -f1)
  [ "$cur" = "$want" ] && return 1
  return 0
}

# 热点启动后套用调优（hs_auto=1 才启用，daemon 每轮调用）
# 判据是「配置内容对不对」，不是 mtime：内容已经是我们想要的就连碰都不碰（不热重载、不踢客户端），
# 只有被系统/其它工具真正改掉时才写回 + 热重载一次。
hs_watch() {
  [ "$HS_ENABLED" = "1" ] && [ "$HS_AUTO" = "1" ] || return 0
  hs_resolve_conf || return 1
  hs_present || return 0
  # 热点 0→1 边沿：手动开热点、或系统恢复热点时也走「起热点后立即套用」快路径。
  # 旧版只给开机那条路加了快路径，手动开热点要等一轮 poll（最多 15s）+ 20s 静默期，
  # 正好撞在客户端关联的时候被踢一次。
  _hwnow=0; softap_on && _hwnow=1
  rdv "$DATA/.hs.on"; _hwprev=$RDV
  case "$_hwprev" in ''|*[!0-9]*) _hwprev=0 ;; esac
  # 只在状态变化时写 flash：旧版每 15s 无条件写一次 .hs.on
  [ "$_hwnow" != "$_hwprev" ] && echo "$_hwnow" >"$DATA/.hs.on" 2>/dev/null
  [ "$_hwnow" = "1" ] || return 0
  hs_resolve || HS_PROFILE=custom
  if [ "$_hwprev" = "0" ]; then
    hs_after_start
    return 0
  fi
  # 廉价门（内建 -nt，零 fork）：conf 自上次确认/写入后没被动过 mtime，就先不做内容解析；
  # 真变了才走 hs_conf_ok 的内容判定 —— 保留「按内容不重载」的语义，同时省掉稳态下每轮的 awk 子 shell
  if [ -f "$HS_STAMP" ] && [ ! "$HS_CONF" -nt "$HS_STAMP" ]; then
    return 0
  fi
  if hs_conf_stable_ok; then
    [ -f "$HS_STAMP" ] && [ "$HS_CONF" -nt "$HS_STAMP" ] && stat -c %Y "$HS_CONF" 2>/dev/null >"$HS_STAMP"
    return 0
  fi
  # 刚开机起完热点时 hs_after_start 正在处理这一轮，给它一段安静期，
  # 免得系统启动过程中多次写配置导致来回热重载、把刚连上的客户端反复踢掉。
  rdv "$DATA/hs.tuned.ts"; _hts=$RDV; case "$_hts" in ''|*[!0-9]*) _hts=0 ;; esac
  [ $(( $(date +%s) - _hts )) -lt 20 ] && return 0
  hs_apply 1
}

# ================= 网络信息（IP/MAC/网关/DNS/类型） =================
# 全部按「实际在用的接口」取（active_iface），不再写死 wlan0：
# 热点机的 AP 口可能是 wlan2 / ap0，用 wlan0 取会永远读不到 IP 和流量。
netinfo_mac() {
  _nim=$(active_iface 2>/dev/null)
  m=""
  if [ -n "$_nim" ]; then
    m=$(cat "/sys/class/net/$_nim/address" 2>/dev/null | tr -d '\r\n ' | tr 'a-f' 'A-F')
    [ -z "$m" ] && m=$(ip link show "$_nim" 2>/dev/null | sed -n 's/.*link\/ether \([0-9a-fA-F:]*\).*/\1/p' | head -1 | tr 'a-f' 'A-F')
  fi
  [ -z "$m" ] && m=$(cat /sys/class/net/wlan0/address 2>/dev/null | tr -d '\r\n ' | tr 'a-f' 'A-F')
  echo "$m"
}
netinfo_gw() {
  # Android 的默认路由在分网络路由表里，主表通常没有 default；ip route get 会按实际选路返回
  g=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* via \([0-9][0-9.]*\) .*/\1/p' | head -1)
  [ -z "$g" ] && g=$(ip route show table all 2>/dev/null | awk '$1 == "default" && $2 == "via" { print $3; exit }')
  echo "$g"
}
netinfo_dns() {
  # Android 实际生效的 DNS 在 netd 的解析器里（/etc/resolv.conf 通常不存在，net.dns1 也可能为空）
  d=$(dumpsys netd 2>/dev/null | sed -n 's/.*servers \[\([^]]*\)\].*/\1/p' | head -1 | cut -d, -f1-2 | sed 's/, */ /g; s/^ *//; s/ *$//')
  [ -z "$d" ] && d=$(cat /etc/resolv.conf 2>/dev/null | sed -n 's/^nameserver[[:space:]]\{1,\}\([0-9.]*\).*/\1/p' | head -2 | tr '\n' ' ' | sed 's/ *$//')
  [ -z "$d" ] && d=$(getprop net.dns1 2>/dev/null | tr -d '\r\n ')
  echo "$d"
}
netinfo_type() {
  # 按「实际有 IP 的接口」判断，而不是按接口是否存在（rmnet_data 常驻但未必在用）
  _nts=$(sta_iface 2>/dev/null)
  [ -n "$_nts" ] && [ -n "$(iface_ipv4 "$_nts")" ] && { echo "WiFi"; return; }
  _nta=$(hs_ap_iface 2>/dev/null)
  [ -n "$_nta" ] && [ -n "$(iface_ipv4 "$_nta")" ] && { echo "热点"; return; }
  if ip -4 addr show 2>/dev/null | grep -q 'inet .*rmnet'; then echo "移动数据"
  elif ip -4 addr show eth0 2>/dev/null | grep -q 'inet '; then echo "以太网"
  else echo "未连接"; fi
}
netinfo_signal() {
  _nrs=$(active_iface 2>/dev/null)
  [ -n "$_nrs" ] || return 0
  cat "/sys/class/net/$_nrs/statistics/rx_bytes" 2>/dev/null | head -1
}

# ================= 本机信息 =================
# 取「当前在用接口」的 IPv4。旧版只看 wlan0，热点机（AP 在 wlan2）会永远返回空；
# 而且旧版第二行是条写坏的 sed（括号/反斜杠丢了），每次 status 都往 stderr 喷
# 「sed: bad pattern ').*//1/p'@2 (.)」——WebUI 通道若合并 stderr 会让 JSON 解析失败。
wlan_ip() {
  _wiif=$(active_iface 2>/dev/null)
  [ -n "$_wiif" ] || return 0
  iface_ipv4 "$_wiif"
}

# 当前 IP 属于哪个接口（页面上一起显示，免得猜是哪块网卡）
wlan_ip_iface() {
  active_iface 2>/dev/null
}

detect_rootmgr() {
  if [ -d /data/adb/magisk ]; then echo Magisk
  elif [ -d /data/adb/ksu ]; then echo KernelSU
  elif [ -d /data/adb/ap ]; then echo APatch
  else echo 未知
  fi
}

# ================= 无线 ADB 端口固定（可选，默认空=不干预） =================
# 原理：service.adb.tcp.port / persist.adb.tcp.port 设为固定端口，重启 adbd 后监听该端口；
# 与系统自带的无线调试 TLS 端口互不影响。首次改动前记录原 service 值，取消/卸载时还原。

# 端口是否在监听（解析 /proc/net/tcp*，十六进制本地端口 + 状态 0A）
# 4.3：纯内建实现。旧版每次 printf 转十六进制 + grep 两个 fork，约 45ms；现在约 2~3ms。
adb_listening() {
  _alp=$1
  case "$_alp" in ''|*[!0-9]*) return 1 ;; esac
  _alh=0123456789ABCDEF
  _alx=""
  _ali=0
  while [ "$_ali" -lt 4 ]; do
    _alx="${_alh:$((_alp % 16)):1}$_alx"
    _alp=$((_alp / 16))
    _ali=$((_ali + 1))
  done
  for _alf in /proc/net/tcp /proc/net/tcp6; do
    while read -r _alsl _alloc _alrem _alst _alrest 2>/dev/null; do
      case "$_alloc" in *":$_alx")
        [ "$_alst" = "0A" ] && return 0 ;;
      esac
    done < "$_alf"
  done
  return 1
}

adb_restart() {
  stop adbd >/dev/null 2>&1
  sleep 1
  start adbd >/dev/null 2>&1
}

# 记录「无线 ADB 端口刚刚确认可用」的时间戳（开机秒数），供 adb_port_watch 做短时正缓存：
# 端口确认过之后 15s 内不再反复 fork getprop；跨重启 uptime 变小会自动失效。
adb_ok_stamp_write() {
  _aou=""; read -r _aou _ 2>/dev/null < /proc/uptime
  _aou=${_aou%%.*}
  case "$_aou" in ''|*[!0-9]*) return ;; esac
  echo "$ADB_PORT $_aou" >"$DATA/adb.ok" 2>/dev/null
}

# 应用固定端口（force 由调用方决定）；成功 0 / 失败 1
adb_port_apply() {
  want=$ADB_PORT
  [ -n "$want" ] || return 2
  cur=$(getprop service.adb.tcp.port 2>/dev/null); cur=${cur%$'\r'}
  per=$(getprop persist.adb.tcp.port 2>/dev/null); per=${per%$'\r'}
  if [ "$cur" = "$want" ] && [ "$per" = "$want" ] && adb_listening "$want"; then
    echo "$want" >"$DATA/adb.port.applied" 2>/dev/null
    adb_ok_stamp_write
    return 0
  fi
  # 首次改动记下原来的 service.adb.tcp.port，取消固定 / 卸载时还原
  if [ ! -f "$DATA/adb.port.orig" ]; then
    [ -n "$cur" ] && echo "$cur" >"$DATA/adb.port.orig" 2>/dev/null || echo "none" >"$DATA/adb.port.orig" 2>/dev/null
  fi
  setprop persist.adb.tcp.port "$want" 2>/dev/null
  setprop service.adb.tcp.port "$want" 2>/dev/null
  if [ "$(getprop service.adb.tcp.port 2>/dev/null | tr -d ' \r\n')" != "$want" ]; then
    log "无线 ADB 端口固定失败：service.adb.tcp.port 写入后读回不一致"
    return 1
  fi
  adb_restart
  i=0
  while [ $i -lt 16 ]; do
    if adb_listening "$want"; then
      echo "$want" >"$DATA/adb.port.applied" 2>/dev/null
      adb_ok_stamp_write
      log "无线 ADB 端口已固定：$want（adbd 已重启）"
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  log "无线 ADB 端口固定失败：已重启 adbd，但端口 $want 未在监听"
  return 1
}

# 取消固定：还原首次改动前的值并重启 adbd（只处理模块自己设过的）
adb_port_cleanup() {
  [ -f "$DATA/adb.port.applied" ] || return 1
  applied=$(rd "$DATA/adb.port.applied")
  orig=$(rd "$DATA/adb.port.orig")
  [ "$orig" = "none" ] && orig=""
  cur=$(getprop service.adb.tcp.port 2>/dev/null | tr -d ' \r\n')
  per=$(getprop persist.adb.tcp.port 2>/dev/null | tr -d ' \r\n')
  if [ "$cur" = "$applied" ] || [ "$per" = "$applied" ]; then
    setprop service.adb.tcp.port "$orig" 2>/dev/null
    setprop persist.adb.tcp.port "$orig" 2>/dev/null
    adb_restart
    sleep 1
  fi
  rm -f "$DATA/adb.port.applied" "$DATA/adb.port.orig" "$DATA/adb.ok" 2>/dev/null
  if [ -n "$orig" ]; then
    log "已取消无线 ADB 端口固定，恢复原值 $orig"
  else
    log "已取消无线 ADB 端口固定，已清除固定端口"
  fi
  return 0
}

# 守护每轮调用：配置了端口就维持属性+监听；配置清空但之前设过就还原
adb_port_watch() {
  if [ -n "$ADB_PORT" ]; then
    # 正缓存：最近 15s 内已确认端口可用，直接返回（省掉每次 2 个 getprop ≈ 40ms）
    rdv "$DATA/adb.ok"
    case "$RDV" in
      "$ADB_PORT "*)
        _aokt=${RDV#"$ADB_PORT "}
        case "$_aokt" in ''|*[!0-9]*) _aokt="" ;; esac
        if [ -n "$_aokt" ]; then
          _aoun=""; read -r _aoun _ 2>/dev/null < /proc/uptime
          _aoun=${_aoun%%.*}
          case "$_aoun" in ''|*[!0-9]*) _aoun=0 ;; esac
          _aokd=$((_aoun - _aokt))
          [ "$_aokd" -ge 0 ] && [ "$_aokd" -le 15 ] && return 0
        fi ;;
    esac
    cur=$(getprop service.adb.tcp.port 2>/dev/null); cur=${cur%$'\r'}
    per=$(getprop persist.adb.tcp.port 2>/dev/null); per=${per%$'\r'}
    if [ "$cur" = "$ADB_PORT" ] && [ "$per" = "$ADB_PORT" ] && adb_listening "$ADB_PORT"; then
      adb_ok_stamp_write
      return 0
    fi
    rm -f "$DATA/adb.ok" 2>/dev/null
    # 每次开机最多试 3 轮：每轮失败都会重启 adbd，无限重试等于把调试连接打成「每 30s 断一次」
    _abid=$_NF_BOOT_ID; [ -n "$_abid" ] || _abid="uptime${_NF_NOW}"
    rdv "$DATA/adb.tries"; _atr=$RDV
    case "$_atr" in "$_abid "*) _an=${_atr#"$_abid "} ;; *) _an=0 ;; esac
    case "$_an" in ''|*[!0-9]*) _an=0 ;; esac
    [ "$_an" -ge 3 ] && return 0
    now=$(date +%s)
    rdv "$DATA/adb.lasttry"; last=$RDV; case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((now - last)) -lt 30 ] && return 0
    echo "$now" >"$DATA/adb.lasttry" 2>/dev/null
    _an=$((_an + 1)); echo "$_abid $_an" >"$DATA/adb.tries" 2>/dev/null
    adb_port_apply >/dev/null 2>&1 || true
  elif [ -f "$DATA/adb.port.applied" ]; then
    adb_port_cleanup
  fi
  return 0
}

# ================= 开机自启：就绪判定 =================
# 旧版三个开机任务都写死「uptime < 90 直接跳过」。安全，但慢：实测 K60 开机 +14s 就
# boot_completed、+23s WiFi 与 AP 能力已就绪，却要空转到 90s 之后的下一轮轮询（15s 一轮）
# 才动手，热点 100s 才起来。现在改成按「系统真的就绪」判定，另留一个最迟时间兜底：
# 到点无论如何都试一次，失败交给各自的多次重试 + 实际状态复核兜住。
# 判定只用通用接口（sys.boot_completed / /proc/uptime），不认具体机型或 ROM 字段。
BOOT_LATE=${NF_BOOT_LATE:-60}

boot_uptime_v() {
  _bu=""; read -r _bu _ 2>/dev/null < /proc/uptime
  _bu=${_bu%%.*}
  case "$_bu" in ''|*[!0-9]*) _bu=0 ;; esac
  BOOT_UPTIME=$_bu
}
boot_uptime() { boot_uptime_v; echo "$BOOT_UPTIME"; }

boot_completed_now() {
  [ "$(getprop sys.boot_completed 2>/dev/null | tr -d ' \r\n')" = "1" ]
}

# 0 = 现在可以动手；1 = 再等等
boot_ready() {
  boot_uptime_v; _br=$BOOT_UPTIME
  [ "$_br" -ge 8 ] || return 1                 # init / 系统服务还没起来，下发也白下发
  [ "$_br" -ge "$BOOT_LATE" ] && return 0      # 兜底：不再等判定，直接试
  boot_completed_now
}

# 这个开机周期还有没有没落地的开机任务（守护据此在开机阶段缩短轮询）
# done 匹配当前 boot_id = 成功；fail 匹配 = 本开机已放弃（重试耗尽/等待超时），都算已结束，
# 否则像 M8 蓝牙系统崩溃这种永远起不来的任务会把 boot_pending 一直顶成真，60s 空闲档永远进不去。
boot_pending() {
  _pb=$_NF_BOOT_ID
  [ -n "$_pb" ] || return 1
  if [ "$WIFI_BOOT" = "1" ]; then rdv "$DATA/wifi.boot.done"; [ "$RDV" != "$_pb" ] && { rdv "$DATA/wifi.boot.fail"; [ "$RDV" != "$_pb" ] && return 0; }; fi
  if [ "$DATA_BOOT" = "1" ]; then rdv "$DATA/data.boot.done"; [ "$RDV" != "$_pb" ] && { rdv "$DATA/data.boot.fail"; [ "$RDV" != "$_pb" ] && return 0; }; fi
  if [ "$HS_BOOT" = "1" ]; then rdv "$DATA/hs.boot.done"; [ "$RDV" != "$_pb" ] && { rdv "$DATA/hs.boot.fail"; [ "$RDV" != "$_pb" ] && return 0; }; fi
  if [ "$BT_BOOT" = "1" ]; then rdv "$DATA/bt.boot.done"; [ "$RDV" != "$_pb" ] && { rdv "$DATA/bt.boot.fail"; [ "$RDV" != "$_pb" ] && return 0; }; fi
  if [ "$USBT_BOOT" = "1" ]; then rdv "$DATA/usbt.boot.done"; [ "$RDV" != "$_pb" ] && { rdv "$DATA/usbt.boot.fail"; [ "$RDV" != "$_pb" ] && return 0; }; fi
  return 1
}

# ================= WiFi / 移动数据：开机自启 =================
# WiFi 开没开：三级判定，任何一级缺失都还能往下走。
# 旧版只认 dumpsys 里的英文串「Wi-Fi is enabled」；cmd wifi status 输出的是「Wifi is enabled」
# （没有连字符），MIUI/ColorOS 又是另一套文案 —— 认不出来就会把「已开」判成「关闭」，
# 连带 hs_boot_apply 死等、wifi_boot 白下发。
wifi_state_now_v() {
  WIFI_STATE=0
  _ws=$(cmd wifi status 2>/dev/null | head -1)
  case "$_ws" in
    *"is enabled"*) WIFI_STATE=1; return ;;
    *"is enabling"*) WIFI_STATE=1; return ;;
    *"is disabling"*) WIFI_STATE=0; return ;;
    *"is disabled"*) WIFI_STATE=0; return ;;
  esac
  _ws=$(settings get global wifi_on 2>/dev/null | tr -d '\r\n ')
  case "$_ws" in 0|1) WIFI_STATE=$_ws; return ;; esac
  dumpsys wifi 2>/dev/null | grep -qim1 -E '(wi-?fi|wlan) is (enabled|enabling)' && WIFI_STATE=1 || WIFI_STATE=0
}
wifi_state_now() { wifi_state_now_v; echo "$WIFI_STATE"; }
# 一次 settings list global 快照：解析 wifi_on / mobile_data / mobile_data1 / mobile_data2。
# 旧版 keep 每轮 1 次 cmd wifi status + 最多 3 次 settings get（每次约 56ms），
# 合并成一次 settings list global（约 60ms），纯内建 case 解析，不写临时文件。
settings_snapshot_v() {
  SET_SNAPSHOT_OK=0
  SET_WIFI_ON=""; SET_MOBILE_DATA=""; SET_MOBILE_DATA1=""; SET_MOBILE_DATA2=""
  _sgs=$(settings list global 2>/dev/null)
  [ -n "$_sgs" ] || return 1
  _sgs=$'\n'"$_sgs"$'\n'
  case "$_sgs" in *$'\n'wifi_on=1$'\n'*) SET_WIFI_ON=1 ;; *$'\n'wifi_on=0$'\n'*) SET_WIFI_ON=0 ;; esac
  case "$_sgs" in *$'\n'mobile_data=1$'\n'*) SET_MOBILE_DATA=1 ;; *$'\n'mobile_data=0$'\n'*) SET_MOBILE_DATA=0 ;; esac
  case "$_sgs" in *$'\n'mobile_data1=1$'\n'*) SET_MOBILE_DATA1=1 ;; *$'\n'mobile_data1=0$'\n'*) SET_MOBILE_DATA1=0 ;; esac
  case "$_sgs" in *$'\n'mobile_data2=1$'\n'*) SET_MOBILE_DATA2=1 ;; *$'\n'mobile_data2=0$'\n'*) SET_MOBILE_DATA2=0 ;; esac
  case "$SET_WIFI_ON$SET_MOBILE_DATA$SET_MOBILE_DATA1$SET_MOBILE_DATA2" in
    ''|*[!0-9]*) ;;
    *) SET_SNAPSHOT_OK=1 ;;
  esac
  return 0
}

data_state_now() {
  # 双卡/多用户机型上 Android 把移动数据开关放在分卡设置里（mobile_data1/mobile_data2），
  # global mobile_data 可能永远是 0（M8 实测 mobile_data1=1、global=0，旧版一直误判成没开）。
  _dvs=$(settings get global mobile_data 2>/dev/null | tr -d '\r\n ')
  if [ "$_dvs" != "1" ]; then
    _dv1=$(settings get global mobile_data1 2>/dev/null | tr -d '\r\n ')
    [ "$_dv1" = "1" ] && _dvs=1
  fi
  if [ "$_dvs" != "1" ]; then
    _dv2=$(settings get global mobile_data2 2>/dev/null | tr -d '\r\n ')
    [ "$_dv2" = "1" ] && _dvs=1
  fi
  case "$_dvs" in 0|1) echo "$_dvs" ;; *) echo 0 ;; esac
}

wifi_data_boot_apply() {
  # 先看开关和 done/fail 再取系统状态：已经处理过/已放弃的开机完全不读系统状态，省掉每轮的 dumpsys
  [ "$WIFI_BOOT" = "1" ] || [ "$DATA_BOOT" = "1" ] || return 0
  _wbid=$_NF_BOOT_ID; [ -n "$_wbid" ] || return 0
  _wneed=0
  if [ "$WIFI_BOOT" = "1" ]; then rdv "$DATA/wifi.boot.done"; [ "$RDV" != "$_wbid" ] && { rdv "$DATA/wifi.boot.fail"; [ "$RDV" != "$_wbid" ] && _wneed=1; }; fi
  if [ "$DATA_BOOT" = "1" ]; then rdv "$DATA/data.boot.done"; [ "$RDV" != "$_wbid" ] && { rdv "$DATA/data.boot.fail"; [ "$RDV" != "$_wbid" ] && _wneed=1; }; fi
  [ "$_wneed" = "1" ] || return 0
  boot_ready || return 0
  _wnow=$(date +%s)
  # wifi: 独立 done 文件。只有「读回确认已开」才写 done ——
  # 旧版下发完就写，一旦判定链在个别 ROM 上误报「已开」，这一整轮开机都不会再动 WiFi。
  # 没确认就按节流重试，额度与其它开机任务一致（BOOT_TRIES）。
  if [ "$WIFI_BOOT" = "1" ]; then
    df="$DATA/wifi.boot.done"
    rdv "$df"
    if [ "$RDV" != "$_wbid" ]; then
      rdv "$DATA/wifi.boot.fail"
      if [ "$RDV" != "$_wbid" ]; then
        wifi_state_now_v
        if [ "$WIFI_STATE" = "1" ]; then
          echo "$_wbid" >"$df" 2>/dev/null
          rm -f "$DATA/wifi.boot.try" "$DATA/wifi.boot.last" "$DATA/wifi.boot.fail" 2>/dev/null
          log "开机 WiFi：已在开启状态"
        else
          IFS= read -r _wt 2>/dev/null <"$DATA/wifi.boot.try"
          _wt=${_wt%$'\r'}
          case "$_wt" in "$_wbid "*) _wt=${_wt#"$_wbid "}; _wt=${_wt%% *} ;; *) _wt=0 ;; esac
          case "$_wt" in ''|*[!0-9]*) _wt=0 ;; esac
          rdv "$DATA/wifi.boot.last"; _wl=$RDV; case "$_wl" in ''|*[!0-9]*) _wl=0 ;; esac
          if [ "$_wt" -ge "$BOOT_TRIES" ]; then
            echo "$_wbid" >"$DATA/wifi.boot.fail" 2>/dev/null
            log "开机自动开启 WiFi：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
          elif [ $((_wnow - _wl)) -ge "$BOOT_RETRY_GAP" ]; then
            echo "$_wnow" >"$DATA/wifi.boot.last" 2>/dev/null
            _wt=$((_wt + 1)); echo "$_wbid $_wt" >"$DATA/wifi.boot.try" 2>/dev/null
            svc wifi enable >/dev/null 2>&1
            [ "$_wt" = "1" ] && log "开机自动开启 WiFi：已下发($_wt/$BOOT_TRIES)"
          fi
        fi
      fi
    fi
  fi
  # 移动数据：独立 done 文件，同样「确认后才写 done」
  if [ "$DATA_BOOT" = "1" ]; then
    df="$DATA/data.boot.done"
    rdv "$df"
    if [ "$RDV" != "$_wbid" ]; then
      rdv "$DATA/data.boot.fail"
      if [ "$RDV" != "$_wbid" ]; then
        _ds=$(data_state_now 2>/dev/null)
        if [ "$_ds" = "1" ]; then
          echo "$_wbid" >"$df" 2>/dev/null
          rm -f "$DATA/data.boot.try" "$DATA/data.boot.last" "$DATA/data.boot.fail" 2>/dev/null
          log "开机移动数据：已在开启状态"
        else
          IFS= read -r _dt 2>/dev/null <"$DATA/data.boot.try"
          _dt=${_dt%$'\r'}
          case "$_dt" in "$_wbid "*) _dt=${_dt#"$_wbid "}; _dt=${_dt%% *} ;; *) _dt=0 ;; esac
          case "$_dt" in ''|*[!0-9]*) _dt=0 ;; esac
          rdv "$DATA/data.boot.last"; _dl=$RDV; case "$_dl" in ''|*[!0-9]*) _dl=0 ;; esac
          if [ "$_dt" -ge "$BOOT_TRIES" ]; then
            echo "$_wbid" >"$DATA/data.boot.fail" 2>/dev/null
            log "开机自动开启移动数据：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
          elif [ $((_wnow - _dl)) -ge "$BOOT_RETRY_GAP" ]; then
            echo "$_wnow" >"$DATA/data.boot.last" 2>/dev/null
            _dt=$((_dt + 1)); echo "$_wbid $_dt" >"$DATA/data.boot.try" 2>/dev/null
            svc data enable >/dev/null 2>&1
            [ "$_dt" = "1" ] && log "开机自动开启移动数据：已下发($_dt/$BOOT_TRIES)"
          fi
        fi
      fi
    fi
  fi
}

# ================= 蓝牙热点 / USB 供网：开机自动开启 =================
# 通用「每开机只处理一次」：成功写 <boot_id> 到独立 done 文件，失败最多重试 BOOT_TRIES 轮；
# 用尽后写 <task>.boot.fail（同 boot_id），让 boot_pending 放行空闲档、后续 tick 不再重复尝试。
BOOT_TRIES=24
BOOT_RETRY_GAP=2
BT_ON_TIMEOUT=${NF_BT_ON_TIMEOUT:-30}
conn_boot_apply() {
  _ck=$1   # bt | usbt
  _cw=$2
  [ "$_cw" = "1" ] || return 0
  _cbid=$_NF_BOOT_ID
  [ -n "$_cbid" ] || return 0
  _cdone="$DATA/$_ck.boot.done"
  rdv "$_cdone"; [ "$RDV" = "$_cbid" ] && return 0
  rdv "$DATA/$_ck.boot.fail"; [ "$RDV" = "$_cbid" ] && return 0
  boot_ready || return 0
  _cnow=$(date +%s)
  if [ "$_ck" = "bt" ]; then
    # 系统会保留关机前的蓝牙开关状态：先看状态——
    #   ON          → 直接开蓝牙热点（已共享则直接算成功），不再下发 enable
    #   TURNING_ON  → 只等系统自己走完，绝不重复 enable（重复 enable 会把开启过程重置，M8 就是这么卡死的）
    #   OFF         → 才下发 enable，最多 3 次、间隔 6 秒；非 ON 状态全程 30 秒仍未就绪就本开机放弃
    _cs=$(bt_state_now)
    if [ "$_cs" = "ON" ]; then
      rm -f "$DATA/bt.boot.start" "$DATA/bt.boot.en" 2>/dev/null
      if bt_tether_state; then
        echo "$_cbid" >"$_cdone" 2>/dev/null
        rm -f "$DATA/bt.boot.try" "$DATA/bt.boot.last" "$DATA/bt.boot.fail" 2>/dev/null
        log "开机自动开启[bt]：成功"
        return 0
      fi
      IFS= read -r _ct 2>/dev/null <"$DATA/bt.boot.try"
      _ct=${_ct%$'\r'}
      case "$_ct" in "$_cbid "*) _cn=${_ct#"$_cbid "}; _cn=${_cn%% *} ;; *) _cn=0 ;; esac
      case "$_cn" in ''|*[!0-9]*) _cn=0 ;; esac
      if [ "$_cn" -ge "$BOOT_TRIES" ]; then
        echo "$_cbid" >"$DATA/bt.boot.fail" 2>/dev/null
        log "开机自动开启[bt]：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
        return 0
      fi
      rdv "$DATA/bt.boot.last"; _cl=$RDV; case "$_cl" in ''|*[!0-9]*) _cl=0 ;; esac
      [ $((_cnow - _cl)) -ge "$BOOT_RETRY_GAP" ] || return 0
      echo "$_cnow" >"$DATA/bt.boot.last" 2>/dev/null
      _cn=$((_cn + 1)); echo "$_cbid $_cn" >"$DATA/bt.boot.try" 2>/dev/null
      if bt_tether_apply 1; then
        echo "$_cbid" >"$_cdone" 2>/dev/null
        rm -f "$DATA/bt.boot.try" "$DATA/bt.boot.last" "$DATA/bt.boot.fail" "$DATA/bt.boot.start" "$DATA/bt.boot.en" 2>/dev/null
        log "开机自动开启[bt]：成功"
      else
        log "开机自动开启[bt]失败($_cn/$BOOT_TRIES)：$BT_ERR"
        if [ "$_cn" -ge "$BOOT_TRIES" ]; then
          echo "$_cbid" >"$DATA/bt.boot.fail" 2>/dev/null
          log "开机自动开启[bt]：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
        fi
      fi
      return 0
    fi
    # 非 ON：记录首次观察时间，超时放弃本开机
    rdv "$DATA/bt.boot.start"; _bs=$RDV
    case "$_bs" in
      "$_cbid "*) _bse=${_bs#"$_cbid "}; _bse=${_bse%% *} ;;
      *) _bse="" ;;
    esac
    case "$_bse" in
      ''|*[!0-9]*) _bse=$_cnow; echo "$_cbid $_cnow" >"$DATA/bt.boot.start" 2>/dev/null ;;
    esac
    if [ $((_cnow - _bse)) -ge "$BT_ON_TIMEOUT" ]; then
      echo "$_cbid" >"$DATA/bt.boot.fail" 2>/dev/null
      log "开机自动开启[bt]：蓝牙 ${BT_ON_TIMEOUT}s 内未就绪（当前 ${_cs:-未知}），放弃本次开机"
      return 0
    fi
    if [ "$_cs" = "OFF" ]; then
      IFS= read -r _ben 2>/dev/null <"$DATA/bt.boot.en"
      _ben=${_ben%$'\r'}
      case "$_ben" in
        "$_cbid "*) _bn=${_ben#"$_cbid "}; _bl=${_bn##* }; _bn=${_bn%% *} ;;
        *) _bn=0; _bl=0 ;;
      esac
      case "$_bn" in ''|*[!0-9]*) _bn=0 ;; esac
      case "$_bl" in ''|*[!0-9]*) _bl=0 ;; esac
      if [ "$_bn" -ge 3 ]; then
        echo "$_cbid" >"$DATA/bt.boot.fail" 2>/dev/null
        log "开机自动开启[bt]：蓝牙多次开启未成功，放弃本次开机"
        return 0
      fi
      if [ $((_cnow - _bl)) -ge 6 ]; then
        _bn=$((_bn + 1)); echo "$_cbid $_bn $_cnow" >"$DATA/bt.boot.en" 2>/dev/null
        bt_switch enable
        [ "$_bn" = "1" ] && log "开机自动开启[bt]：蓝牙处于关闭状态，已下发开启"
      fi
    fi
    return 0
  fi
  # USB 共享
  IFS= read -r _ct 2>/dev/null <"$DATA/usbt.boot.try"
  _ct=${_ct%$'\r'}
  case "$_ct" in "$_cbid "*) _cn=${_ct#"$_cbid "}; _cn=${_cn%% *} ;; *) _cn=0 ;; esac
  case "$_cn" in ''|*[!0-9]*) _cn=0 ;; esac
  if [ "$_cn" -ge "$BOOT_TRIES" ]; then
    echo "$_cbid" >"$DATA/usbt.boot.fail" 2>/dev/null
    log "开机自动开启[usbt]：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
    return 0
  fi
  rdv "$DATA/usbt.boot.last"; _cl=$RDV; case "$_cl" in ''|*[!0-9]*) _cl=0 ;; esac
  [ $((_cnow - _cl)) -ge "$BOOT_RETRY_GAP" ] || return 0
  echo "$_cnow" >"$DATA/usbt.boot.last" 2>/dev/null
  _cn=$((_cn + 1)); echo "$_cbid $_cn" >"$DATA/usbt.boot.try" 2>/dev/null
  if usbt_tether_apply 1; then
    echo "$_cbid" >"$_cdone" 2>/dev/null
    rm -f "$DATA/usbt.boot.try" "$DATA/usbt.boot.last" "$DATA/usbt.boot.fail" 2>/dev/null
    log "开机自动开启[usbt]：成功"
  else
    log "开机自动开启[usbt]失败($_cn/$BOOT_TRIES)：$USB_ERR"
    if [ "$_cn" -ge "$BOOT_TRIES" ]; then
      echo "$_cbid" >"$DATA/usbt.boot.fail" 2>/dev/null
      log "开机自动开启[usbt]：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
    fi
  fi
  return 0
}

# ================= USB 网络共享 =================
# 只认 dumpsys tethering 当前 "Tether state:" 里的活动条目（格式：接口名 - TetheredState - lastError = N），
# 不匹配历史事件日志里的 "[ncm0] TetheredState got ..."；接口名按 usb 共享常见前缀匹配（rndis0 / ncm0 / usb0 ...）
usbt_tether_state() {
  # 权威判定：dumpsys tethering 的 Tether state 里 USB 类接口处于 TetheredState。
  # 只管道直读、不落盘（这份 dump 有 500KB+，落盘是 status 里最贵的一笔）
  dumpsys tethering 2>/dev/null | grep -m1 -E '^[[:space:]]+(rndis|ncm|usb)[A-Za-z0-9_]*[[:space:]]+-[[:space:]]+TetheredState' >/dev/null 2>&1
}

# /proc/net/route 里是否存在该接口的 IPv4 路由（纯内建读，0 fork）。
# USB tether 真正启动后系统才会给 ncm0/rndis0 配地址并加路由；只挂默认 NCM 功能时没有这条路由。
iface_route4() {
  [ -n "$1" ] && [ -r /proc/net/route ] || return 1
  while read -r _ir_if _ir_dst _ir_gw _ir_flags _ir_rest; do
    [ "$_ir_if" = "$1" ] || continue
    case "$_ir_flags" in ''|*[!0-9A-Fa-f]*) continue ;; esac
    return 0
  done </proc/net/route 2>/dev/null
  return 1
}

# 轻量判定（status / keep 用）：USB 共享网卡接口存在、carrier=1 或 up，且 /proc/net/route 有该接口 IPv4 路由。
# 4.7：默认 USB 配成 ncm,adb 后 sys.usb.config 会一直带 ncm，不能再靠它直接判「共享中」；
# 用「接口 + IPv4 路由」区分「默认 NCM 已挂上但 tethering 没启动」。全靠内建读，0 fork；
# 真正下发/校验仍用权威的 usbt_tether_state。
usbt_tether_state_fast() {
  for _ud in /sys/class/net/ncm* /sys/class/net/rndis* /sys/class/net/usb*; do
    [ -e "$_ud" ] || continue
    _un=${_ud##*/}
    _uc=""; read -r _uc 2>/dev/null <"/sys/class/net/$_un/carrier"
    _uo=""; read -r _uo 2>/dev/null <"/sys/class/net/$_un/operstate"
    if [ "$_uc" = "1" ] || [ "$_uo" = "up" ]; then
      iface_route4 "$_un" && return 0
    fi
  done
  return 1
}

# 只走系统 TetheringManager（TetherCtl → startTethering/stopTethering(TETHERING_USB)）：
# 由系统自己按需切/恢复 USB 功能，模块不写 sys.usb.config、不执行 svc usb setFunctions。
# 旧版失败后的 rndis/ncm 兜底会直接改当前 USB 功能（可能顶掉正在用的 USB adb，还留下残留 ncm0），
# 4.3 起已移除：开始失败就如实报错，不自动改用底层命令强开。
usbt_tether_apply() {
  _uw=$1
  USB_ERR=""
  [ -f "$BT_DEX" ] || { USB_ERR="缺少 bin/bthelper.dex"; return 1; }
  APP=$(command -v app_process 2>/dev/null); [ -n "$APP" ] || APP=/system/bin/app_process
  if [ "$_uw" = "1" ]; then
    usbt_tether_state && return 0
    _uo=$("$APP" -Djava.class.path="$BT_DEX" /system/bin com.nf.net.TetherCtl on usb 2>&1)
    case "$_uo" in
      *"ON ok"*|*"DUP "*)
        _ui=0
        while [ $_ui -lt 10 ]; do usbt_tether_state && return 0; sleep 0.5; _ui=$((_ui + 1)); done
        USB_ERR="系统已受理请求，但未确认 USB 共享开启（需数据线连接电脑）"
        return 1 ;;
    esac
    USB_ERR=$(printf '%s' "$_uo" | tail -1)
    [ -n "$USB_ERR" ] || USB_ERR="系统未确认 USB 共享已开启（需数据线连接电脑）"
    return 1
  fi
  # 关闭：只调系统接口，停不掉就报错，不再直接清空 USB 功能
  usbt_tether_state || return 0
  _uo=$("$APP" -Djava.class.path="$BT_DEX" /system/bin com.nf.net.TetherCtl off usb 2>&1)
  case "$_uo" in
    *"OFF ok"*) ;;
    *) USB_ERR=$(printf '%s' "$_uo" | tail -1)
       [ -n "$USB_ERR" ] || USB_ERR="系统未确认关闭 USB 共享请求"
       return 1 ;;
  esac
  _ui=0
  while [ $_ui -lt 10 ]; do
    usbt_tether_state || return 0
    sleep 0.5
    _ui=$((_ui + 1))
  done
  USB_ERR="系统仍显示 USB 共享开启中"
  return 1
}

# ================= WLAN 热点：开机自动开启 =================
hs_boot_id() { print -rn -- "$_NF_BOOT_ID"; }

# 热点接口名（不写死：ap0 / softap0 / wlan2 / wlan0 ... 逐机探测；找不到返回空）
# 便宜的走法优先：hostapd 在跑时直接用它的 conf 文件名反推接口名（K60: hostapd_wlan2.conf → wlan2），
# 全内建判断；只有找不到 conf / 名字不成型时才 fork iw。
hs_ap_iface_v() {   # 结果放全局 AP_IF
  AP_IF=""
  _hif=""
  if hs_resolve_conf 2>/dev/null; then
    _hbn=${HS_CONF##*/}
    case "$_hbn" in
      hostapd_*.conf) _hif=${_hbn#hostapd_}; _hif=${_hif%.conf} ;;
    esac
  fi
  # 1) conf 名就是 AP 接口名（热点开没开都返回它，供 sta_iface 排除；不再每次 pidof hostapd，K60 上省约 45ms）
  [ -n "$_hif" ] && [ -d "/sys/class/net/$_hif" ] && { AP_IF=$_hif; return 0; }
  # 2) 传统 ap* / softap* 接口且 carrier=1
  for _ai in /sys/class/net/ap* /sys/class/net/softap*; do
    [ -e "$_ai" ] || continue
    _an=${_ai##*/}
    _ac=""; read -r _ac 2>/dev/null <"$_ai/carrier"
    [ "$_ac" = "1" ] && { AP_IF=$_an; return 0; }
  done
  # 3) 兜底：iw 找 type AP（接口名完全不成型的机器）
  command -v iw >/dev/null 2>&1 || return 1
  AP_IF=$(iw dev 2>/dev/null | awk '/^[ \t]*Interface /{ifn=$2} /^[ \t]*type AP$/{print ifn; exit}')
}
hs_ap_iface() { hs_ap_iface_v; [ -n "$AP_IF" ] && echo "$AP_IF"; }

# 当前热点上已连的客户端数（接口都找不到就当 0）
hs_sta_count() {
  _hc=$(hs_ap_iface)
  [ -n "$_hc" ] || { echo 0; return; }
  iw dev "$_hc" station dump 2>/dev/null | grep -c '^Station'
}

# 热点当前是否真的开着（多方式兼容；接口名因机型而异：ap0 / softap0 / wlan2 / wlan0 ...）
# 顺序按「便宜的先查」排：热点常开时第一条 pidof 就命中，不会每轮白跑 300ms 的 dumpsys。
softap_on() {
  # 0) 快路径（零 fork）：conf 文件名反推 AP 接口（K60: hostapd_wlan2.conf → wlan2），
  #    内建读 carrier。旧版每轮 pidof hostapd，K60 进程多时一次 ~45ms，改后约 0ms。
  _sif=""
  if hs_resolve_conf 2>/dev/null; then
    _sbn=${HS_CONF##*/}
    case "$_sbn" in
      hostapd_*.conf)
        _sif=${_sbn#hostapd_}; _sif=${_sif%.conf}
        if [ -d "/sys/class/net/$_sif" ]; then
          _sc=""; read -r _sc 2>/dev/null < "/sys/class/net/$_sif/carrier"
          [ "$_sc" = "1" ] && return 0
        fi ;;
    esac
  fi
  # 1) 传统 ap* / softap* 接口 carrier=1
  for _sf in /sys/class/net/*; do
    _sn=${_sf##*/}
    case "$_sn" in
      ap*|softap*)
        _sc=""; read -r _sc 2>/dev/null < "$_sf/carrier"
        [ "$_sc" = "1" ] && return 0 ;;
    esac
  done
  # 2) iw 能看到接口处于 AP 模式（不依赖接口名；没有 iw 的机器跳过）
  if command -v iw >/dev/null 2>&1; then
    iw dev 2>/dev/null | grep -qE '^[[:space:]]*type AP$' && return 0
  fi
  # conf 反推的 AP 接口在 sysfs 里存在但 carrier=0：这台机器热点口就是没起来，直接判关
  [ -n "$_sif" ] && [ -d "/sys/class/net/$_sif" ] && return 1
  # 3) 纯内建扫 /proc/*/comm 找 hostapd（K60 802 进程下约 13ms，pidof 要 42ms）
  for _pd in /proc/[0-9]*; do
    _pc=""; read -r _pc 2>/dev/null < "$_pd/comm"
    [ "$_pc" = "hostapd" ] && return 0
  done
  # 4) tethering 当前 Tether state 里有 WLAN 类接口处于 TetheredState（只认活动条目，不认历史日志）
  dumpsys tethering 2>/dev/null | grep -m1 -E '^[[:space:]]+(ap|softap|wlan)[A-Za-z0-9_]*[[:space:]]+-[[:space:]]+TetheredState' >/dev/null 2>&1 && return 0
  return 1
}

wifi_tether_apply() {
  _ww=$1
  HS_ERR=""
  [ -f "$BT_DEX" ] || { HS_ERR="缺少 bin/bthelper.dex"; return 1; }
  # 开热点前先确认：已经开着就直接成功，避免重复 startTethering 触发 DUPLICATE_REQUEST
  if [ "$_ww" = "1" ]; then
    softap_on && return 0
  else
    softap_on || return 0
  fi
  APP=$(command -v app_process 2>/dev/null)
  [ -n "$APP" ] || APP=/system/bin/app_process
  _wact=on; [ "$_ww" = "1" ] || _wact=off
  _wout=$("$APP" -Djava.class.path="$BT_DEX" /system/bin com.nf.net.TetherCtl "$_wact" wifi 2>&1)
  case "$_wout" in
    *"ON ok"*)
      [ "$_ww" = "1" ] || { HS_ERR="请求关闭时返回了开启结果"; return 1; }
      # 回调成功不代表热点真的起来了：按实际状态复核（接口名不写死，走 softap_on）
      _wi=0
      while [ $_wi -lt 12 ]; do
        softap_on && return 0
        sleep 0.5
        _wi=$((_wi + 1))
      done
      HS_ERR="系统已受理但热点接口未起（可能被其它共享占用）"
      return 1 ;;
    *"DUP "*)
      # TETHER_ERROR_DUPLICATE_REQUEST：已有同类型请求在排队/进行中，按实际状态复核
      if [ "$_ww" = "1" ]; then
        _wi=0
        while [ $_wi -lt 12 ]; do
          softap_on && return 0
          sleep 0.5
          _wi=$((_wi + 1))
        done
      fi
      HS_ERR="系统已有同类型请求在排队（$(printf '%s' "$_wout" | tail -1)），热点未起来"
      return 1 ;;
    *"OFF ok"*)
      [ "$_ww" != "1" ] || { HS_ERR="请求开启时返回了关闭结果"; return 1; }
      _wi=0
      while [ $_wi -lt 12 ]; do
        softap_on || return 0
        sleep 0.5
        _wi=$((_wi + 1))
      done
      HS_ERR="系统已受理关闭但热点仍在运行"
      return 1 ;;
  esac
  HS_ERR=$(printf '%s' "$_wout" | tail -1)
  [ -n "$HS_ERR" ] || HS_ERR="系统未确认 WLAN 热点状态"
  return 1
}

# 热点一起就把调优配置写回（hs_boot_apply 成功后调用）。
# 2026-12-21 K60 实测：系统 startTethering 时会按 SoftApConfiguration 把 hostapd 配置**整份重写**
# （hw_mode=any、freqlist 两段、dtim_period 与 max_num_sta 被抹掉），我们写的参数必然丢失，
# 所以必须再写一遍 + 热重载。关键在于「趁 AP 还没开始广播、客户端还没连上来就做完」：
# 旧版等下一轮轮询（最多 15s）+ 固定 sleep 3 才做，正好撞在客户端关联的时候，
# 客户端被踢掉要重新扫描重连，白等十几秒。
# 若某机型重写后仍保留我们的值（hs_conf_ok 为真），那就一点不碰，客户端完全不受影响。
hs_after_start() {
  [ "$HS_ENABLED" = "1" ] && [ "$HS_PROFILE" != "off" ] || return 0
  hs_resolve_conf || return 0
  hs_resolve || HS_PROFILE=custom
  _as_i=0
  while [ $_as_i -lt 15 ]; do
    if hs_conf_ok; then
      date +%s >"$DATA/hs.tuned.ts" 2>/dev/null
      stat -c %Y "$HS_CONF" 2>/dev/null >"$HS_STAMP"
      log "热点配置已在位（本机型起热点后保留），无需热重载"
      return 0
    fi
    # 等系统把配置写完：同一份内容连续两次读到一致才动手，别写到半截文件上
    _as_a=$(md5sum "$HS_CONF" 2>/dev/null | cut -d' ' -f1)
    sleep 0.2
    _as_b=$(md5sum "$HS_CONF" 2>/dev/null | cut -d' ' -f1)
    if [ -n "$_as_b" ] && [ "$_as_a" = "$_as_b" ]; then
      hs_apply 1
      date +%s >"$DATA/hs.tuned.ts" 2>/dev/null
      return 0
    fi
    _as_i=$((_as_i + 1))
  done
  log "起热点后没能确认调优配置（配置一直在变），按原样留给下次开热点"
  return 1
}

# 每个开机周期只自动开一次热点：成功记 boot_id，失败最多重试 BOOT_TRIES 轮（间隔≥2s）
hs_boot_apply() {
  [ "$HS_BOOT" = "1" ] || return 0
  _hbid=$_NF_BOOT_ID
  [ -n "$_hbid" ] || return 0
  rdv "$DATA/hs.boot.done"; [ "$RDV" = "$_hbid" ] && return 0
  rdv "$DATA/hs.boot.fail"; [ "$RDV" = "$_hbid" ] && return 0
  boot_ready || return 0
  _hnow=$(date +%s)
  # 热点依赖 WiFi 打开：WiFi 关着就先下发打开，不在这一轮死等；最多等 10 秒就照试不误
  wifi_state_now_v
  if [ "$WIFI_STATE" != "1" ]; then
    rdv "$DATA/hs.wifi.try"; _hw=$RDV
    case "$_hw" in
      "$_hbid "*) _hwt=${_hw#"$_hbid "}; _hwt=${_hwt%% *} ;;
      "$_hbid") _hwt=0 ;;
      *) _hwt="" ;;
    esac
    if [ -z "$_hwt" ]; then
      svc wifi enable >/dev/null 2>&1
      echo "$_hbid $_hnow" >"$DATA/hs.wifi.try" 2>/dev/null
      log "热点依赖 WiFi：已下发开启 WiFi，等它就绪"
      return 0
    fi
    case "$_hwt" in ''|*[!0-9]*) _hwt=0 ;; esac
    [ $((_hnow - _hwt)) -ge 10 ] || return 0
  fi
  IFS= read -r _ht 2>/dev/null <"$DATA/hs.boot.try"
  _ht=${_ht%$'\r'}
  case "$_ht" in
    "$_hbid "*) _hn=${_ht#"$_hbid "} ;;
    *) _hn=0 ;;
  esac
  case "$_hn" in ''|*[!0-9]*) _hn=0 ;; esac
  if [ "$_hn" -ge "$BOOT_TRIES" ]; then
    echo "$_hbid" >"$DATA/hs.boot.fail" 2>/dev/null
    log "开机自动开启热点：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
    return 0
  fi
  _hlt="$DATA/hs.boot.last"
  rdv "$_hlt"; _hl=$RDV; case "$_hl" in ''|*[!0-9]*) _hl=0 ;; esac
  [ $((_hnow - _hl)) -ge "$BOOT_RETRY_GAP" ] || return 0
  echo "$_hnow" >"$_hlt" 2>/dev/null
  _hn=$((_hn + 1))
  echo "$_hbid $_hn" >"$DATA/hs.boot.try" 2>/dev/null
  HS_ERR=""
  if wifi_tether_apply 1; then
    echo "$_hbid" >"$DATA/hs.boot.done" 2>/dev/null
    rm -f "$DATA/hs.boot.try" "$DATA/hs.boot.err" "$_hlt" "$DATA/hs.boot.fail" "$DATA/hs.wifi.try" 2>/dev/null
    log "开机自动开启热点：成功（uptime $(boot_uptime)s）"
    echo 1 >"$DATA/.hs.on" 2>/dev/null   # 已在这里套用，别让 hs_watch 的 0→1 边沿再走一次
    hs_after_start
  else
    printf '%s' "$HS_ERR" >"$DATA/hs.boot.err" 2>/dev/null
    log "开机自动开启热点失败($_hn/$BOOT_TRIES)：$HS_ERR"
    if [ "$_hn" -ge "$BOOT_TRIES" ]; then
      echo "$_hbid" >"$DATA/hs.boot.fail" 2>/dev/null
      log "开机自动开启热点：重试 $BOOT_TRIES 次仍未成功，本开机不再尝试"
    fi
  fi
}

# ================= 蓝牙 / 蓝牙热点（PAN） =================
bt_state_now() {
  dumpsys bluetooth_manager 2>/dev/null | head -16 | sed -n 's/^[[:space:]]*[Ss]tate:[[:space:]]*//p' | head -1 | tr -d ' \r\n'
}

bt_switch() {
  if cmd bluetooth_manager 2>&1 | grep -q "Bluetooth Manager Commands"; then
    cmd bluetooth_manager "$1" >/dev/null 2>&1
  else
    svc bluetooth "$1" >/dev/null 2>&1
  fi
}

bt_wait_state() {
  want=$1; i=0
  while [ $i -lt 24 ]; do
    s=$(bt_state_now)
    [ "$want" = "on" ] && [ "$s" = "ON" ] && return 0
    [ "$want" = "off" ] && [ "$s" = "OFF" ] && return 0
    sleep 0.4
    i=$((i + 1))
  done
  return 1
}

bt_tether_state() {
  dumpsys bluetooth_manager 2>/dev/null | grep -m1 -E '^[[:space:]]*mTetherOn:[[:space:]]*true' >/dev/null 2>&1
}

bt_tether_apply() {
  want=$1
  [ -f "$BT_DEX" ] || { BT_ERR="缺少 bin/bthelper.dex"; return 1; }
  APP=$(command -v app_process 2>/dev/null)
  [ -n "$APP" ] || APP=/system/bin/app_process
  if [ "$want" = "1" ]; then
    # 已经共享中直接算成功；避免重复请求返回 DUP 被当失败
    bt_tether_state && return 0
    out=$("$APP" -Djava.class.path="$BT_DEX" /system/bin com.nf.net.TetherCtl on 2>&1)
    case "$out" in
      *"ON ok"*|*"DUP "*)
        i=0
        while [ $i -lt 8 ]; do
          bt_tether_state && return 0
          sleep 0.4
          i=$((i + 1))
        done
        BT_ERR="系统已受理请求，但未确认蓝牙热点开启"
        return 1 ;;
    esac
    BT_ERR=$(printf '%s' "$out" | tail -1)
    [ -n "$BT_ERR" ] || BT_ERR="系统未确认蓝牙热点已开启"
    return 1
  else
    out=$("$APP" -Djava.class.path="$BT_DEX" /system/bin com.nf.net.TetherCtl off 2>&1)
    case "$out" in
      *"OFF ok"*)
        i=0
        while [ $i -lt 8 ]; do
          bt_tether_state || return 0
          sleep 0.4
          i=$((i + 1))
        done
        BT_ERR="系统仍显示蓝牙热点开启中"
        return 1
        ;;
    esac
    BT_ERR=$(printf '%s' "$out" | tail -1)
    [ -n "$BT_ERR" ] || BT_ERR="关闭蓝牙热点失败"
    return 1
  fi
}

bt_open_settings() {
  /system/bin/am start --user 0 -a android.settings.TETHER_SETTINGS >/dev/null 2>&1
}

# 叫醒守护的 FIFO 等待（ctl set 改完配置后调用），让保持开关立即生效、不用等下一轮 poll
wake_daemon() {
  daemon_pid >/dev/null 2>&1 || return 0
  [ -p "$DATA/.tickfifo" ] || return 0
  (printf '\n' >"$DATA/.tickfifo" 2>/dev/null &)
}

# ================= 保持开启（真保持：掉线轮询自动重开，不区分手动关闭） =================
# 每项独立开关（keep_*），默认关；开启后守护每轮检查对应状态，发现未开启就重新下发。
# 不判断是不是用户手动关闭：只要开关是 1 就重新打开。
# 节流：两次尝试至少间隔 KEEP_GAP 秒；失败后等 KEEP_FAIL_GAP 秒再试（仍会继续重试，不放弃）。
KEEP_GAP=${NF_KEEP_GAP:-5}
KEEP_FAIL_GAP=${NF_KEEP_FAIL_GAP:-30}
keep_apply() {
  KEEP_ACTIVE_OK=0
  if [ "$KEEP_WIFI" != "1" ]; then _KA_WIFI_NEXT=0; _KA_LOG_WIFI=0; fi
  if [ "$KEEP_DATA" != "1" ]; then _KA_DATA_NEXT=0; _KA_LOG_DATA=0; fi
  if [ "$KEEP_HS" != "1" ]; then _KA_HS_NEXT=0; _KA_LOG_HS=0; fi
  if [ "$KEEP_BT" != "1" ]; then _KA_BT_NEXT=0; _KA_LOG_BT=0; fi
  if [ "$KEEP_USBT" != "1" ]; then _KA_USBT_NEXT=0; _KA_LOG_USBT=0; fi
  [ "$ENABLED" = "1" ] || return 0
  [ "$KEEP_ANY" = "1" ] || return 0
  boot_ready || return 0
  boot_uptime_v; _ka_up=$BOOT_UPTIME
  # 一次 settings 快照供 WiFi / 移动数据 / 热点判断复用，替代每轮多次 settings get
  SET_SNAPSHOT_OK=0
  if [ "$KEEP_WIFI" = "1" ] || [ "$KEEP_DATA" = "1" ] || [ "$KEEP_HS" = "1" ]; then
    settings_snapshot_v
  fi
  _ka_bad=0

  if [ "$KEEP_WIFI" = "1" ]; then
    if [ "$SET_SNAPSHOT_OK" = "1" ] && [ -n "$SET_WIFI_ON" ]; then
      _kw_state=$SET_WIFI_ON
    else
      wifi_state_now_v; _kw_state=$WIFI_STATE
    fi
    if [ "$_kw_state" != "1" ]; then
      _ka_bad=1
      if [ "$_ka_up" -ge "$_KA_WIFI_NEXT" ]; then
        svc wifi enable >/dev/null 2>&1
        _KA_WIFI_NEXT=$((_ka_up + KEEP_GAP))
        if [ "$_ka_up" -ge "$_KA_LOG_WIFI" ]; then
          log "保持开启[WiFi]：检测到未开启，已重新打开"
          _KA_LOG_WIFI=$((_ka_up + 300))
        fi
      fi
    else
      _KA_LOG_WIFI=0
    fi
  fi

  if [ "$KEEP_DATA" = "1" ]; then
    if [ "$SET_SNAPSHOT_OK" = "1" ] && { [ -n "$SET_MOBILE_DATA" ] || [ -n "$SET_MOBILE_DATA1" ] || [ -n "$SET_MOBILE_DATA2" ]; }; then
      case "$SET_MOBILE_DATA$SET_MOBILE_DATA1$SET_MOBILE_DATA2" in
        *1*) _kd_state=1 ;;
        *) _kd_state=0 ;;
      esac
    else
      _kd_state=$(data_state_now 2>/dev/null)
    fi
    if [ "$_kd_state" != "1" ]; then
      _ka_bad=1
      if [ "$_ka_up" -ge "$_KA_DATA_NEXT" ]; then
        svc data enable >/dev/null 2>&1
        _KA_DATA_NEXT=$((_ka_up + KEEP_GAP))
        if [ "$_ka_up" -ge "$_KA_LOG_DATA" ]; then
          log "保持开启[移动数据]：检测到未开启，已重新打开"
          _KA_LOG_DATA=$((_ka_up + 300))
        fi
      fi
    else
      _KA_LOG_DATA=0
    fi
  fi

  if [ "$KEEP_HS" = "1" ]; then
    if ! softap_on; then
      _ka_bad=1
      if [ "$_ka_up" -ge "$_KA_HS_NEXT" ]; then
        if [ "$SET_SNAPSHOT_OK" = "1" ] && [ -n "$SET_WIFI_ON" ]; then
          _kh_wifi=$SET_WIFI_ON
        else
          wifi_state_now_v; _kh_wifi=$WIFI_STATE
        fi
        if [ "$_kh_wifi" != "1" ]; then
          svc wifi enable >/dev/null 2>&1
          _KA_HS_NEXT=$((_ka_up + KEEP_GAP))
          if [ "$_ka_up" -ge "$_KA_LOG_HS" ]; then
            log "保持开启[热点]：WiFi 未开启，已先打开 WiFi"
            _KA_LOG_HS=$((_ka_up + 300))
          fi
        else
          if wifi_tether_apply 1; then
            _KA_HS_NEXT=$((_ka_up + KEEP_GAP))
            if [ "$_ka_up" -ge "$_KA_LOG_HS" ]; then
              log "保持开启[热点]：已重新开启"
              _KA_LOG_HS=$((_ka_up + 300))
            fi
          else
            _KA_HS_NEXT=$((_ka_up + KEEP_FAIL_GAP))
            if [ "$_ka_up" -ge "$_KA_LOG_HS" ]; then
              log "保持开启[热点]失败：${HS_ERR:-未知错误}（${KEEP_FAIL_GAP}s 后重试）"
              _KA_LOG_HS=$((_ka_up + 300))
            fi
          fi
        fi
      fi
    else
      _KA_LOG_HS=0
    fi
  fi

  if [ "$KEEP_BT" = "1" ]; then
    _kbs=$(bt_state_now)
    case "$_kbs" in
      ON)
        if ! bt_tether_state; then
          _ka_bad=1
          if [ "$_ka_up" -ge "$_KA_BT_NEXT" ]; then
            if bt_tether_apply 1; then
              _KA_BT_NEXT=$((_ka_up + KEEP_GAP))
              if [ "$_ka_up" -ge "$_KA_LOG_BT" ]; then
                log "保持开启[蓝牙热点]：已重新开启"
                _KA_LOG_BT=$((_ka_up + 300))
              fi
            else
              _KA_BT_NEXT=$((_ka_up + KEEP_FAIL_GAP))
              if [ "$_ka_up" -ge "$_KA_LOG_BT" ]; then
                log "保持开启[蓝牙热点]失败：${BT_ERR:-未知错误}（${KEEP_FAIL_GAP}s 后重试）"
                _KA_LOG_BT=$((_ka_up + 300))
              fi
            fi
          fi
        else
          _KA_LOG_BT=0
        fi
        ;;
      OFF)
        _ka_bad=1
        if [ "$_ka_up" -ge "$_KA_BT_NEXT" ]; then
          bt_switch enable
          _KA_BT_NEXT=$((_ka_up + KEEP_GAP))
          if [ "$_ka_up" -ge "$_KA_LOG_BT" ]; then
            log "保持开启[蓝牙热点]：蓝牙已关闭，已重新打开蓝牙"
            _KA_LOG_BT=$((_ka_up + 300))
          fi
        fi
        ;;
      *)
        _ka_bad=1
        ;;
    esac
  fi

  if [ "$KEEP_USBT" = "1" ]; then
    if usbt_tether_state_fast; then
      _KA_LOG_USBT=0
    elif usbt_tether_state; then
      _KA_LOG_USBT=0
    else
      _ka_bad=1
      if [ "$_ka_up" -ge "$_KA_USBT_NEXT" ]; then
        if usbt_tether_apply 1; then
          _KA_USBT_NEXT=$((_ka_up + KEEP_GAP))
          if [ "$_ka_up" -ge "$_KA_LOG_USBT" ]; then
            log "保持开启[USB]：已重新开启"
            _KA_LOG_USBT=$((_ka_up + 300))
          fi
        else
          _KA_USBT_NEXT=$((_ka_up + KEEP_FAIL_GAP))
          if [ "$_ka_up" -ge "$_KA_LOG_USBT" ]; then
            log "保持开启[USB]失败：${USB_ERR:-未知错误}（${KEEP_FAIL_GAP}s 后重试）"
            _KA_LOG_USBT=$((_ka_up + 300))
          fi
        fi
      fi
    fi
  fi

  [ "$_ka_bad" = "0" ] && KEEP_ACTIVE_OK=1
  return 0
}

# 网页空闲回收：由常驻守护顺带检查，不再单起 watchdog.sh 进程（省一个约 4MB 的 sh 进程）。
# 页面每次请求都会 touch_hb 刷新 $DATA/.last；超过 web_idle 秒无请求就回收 httpd。
web_watch() {
  web_pid >/dev/null 2>&1 || return 0
  now_epoch_v; _wwn=$EPOCH_V
  rdv "$DATA/.last"; _wwl=$RDV
  case "$_wwl" in
    ''|*[!0-9]*) print -r -- "$_wwn" >"$DATA/.last" 2>/dev/null; return 0 ;;
  esac
  if [ $((_wwn - _wwl)) -ge "$WEB_IDLE" ]; then
    log "网页服务收摊：空闲 ${WEB_IDLE}s 没有请求"
    sh "$MODDIR/stop.sh" >/dev/null 2>&1
  fi
}

# ================= 限制 B 站 PCDN（4.9；5.2 补端口与自定义追加；5.3 默认去掉 4483） =================
# 一个开关同时管两层：
#   1) 本机：OUTPUT 链 NF_BILI_PCDN —— 按 B 站 App 的 UID 拦 TCP 端口
#      （默认 8082/8000/4480，另加 bili_pcdn_ports 里用户自定义追加的端口，只影响本机 B 站）；
#   2) 下游：FORWARD 链 NF_BILI_PCDN_FWD —— 按目标端口拦经本机转发的流量（连本机热点/共享的设备，
#      转发包认不出 App/UID，所以下游所有设备的所有应用都按端口拦）。
# REJECT --reject-with tcp-reset：让播放器立刻回退普通 CDN，不傻等超时。
# 端口来源：8000 来自「满格WI-FI，为什么你的B站一直黑屏转圈？」；8082 实测主用；4480 K90 实测出现在
# ijkservice。4483 经实测是电脑端 B 站也会用的口—— K60 上游拦了它会导致电脑版 B 站视频全打不开，
# 所以默认不拦（真需要可在页面「追加端口」里自己加，但别加在上游热点机上）。
BILI_CHAIN="NF_BILI_PCDN"
BILI_FWD_CHAIN="NF_BILI_PCDN_FWD"
BILI_DEFAULT_PORTS="8082,8000,4480"

# 找 B 站 App 的 UID：运行时从 pm list packages -U 解析（主包 tv.danmaku.bili / 含 bilibili 的包），
# 支持一个包多个 UID（多用户/分身），去重后放进 BILI_UIDS（空格分隔）。
# 不用 grep -i bili：主包名 tv.danmaku.bili 不含 "bilibili"，而 accessibilitymenu 含 "bili" 会误伤
bili_uids_v() {
  BILI_UIDS=""
  _bu=$(pm list packages -U 2>/dev/null | awk '/^package:(tv\.danmaku\.bili|.*bilibili.*) /{ sub(/^.*uid:/, ""); gsub(/,/, " "); print }' 2>/dev/null)
  for _u in $_bu; do
    case "$_u" in ''|*[!0-9]*) continue ;; esac
    case " $BILI_UIDS " in *" $_u "*) continue ;; esac
    BILI_UIDS="$BILI_UIDS $_u"
  done
  BILI_UIDS=${BILI_UIDS# }
}

# 校验并合成最终拦截端口列表：BILI_PORTS（逗号，默认 + 自定义追加，去重）
#   BILI_EXTRA_PORTS（只含不在默认里的自定义追加端口，页面回显用）
#   BILI_PORT_ARGS（空格分隔，iptables 循环用）
bili_ports_v() {
  BILI_PORTS=""
  BILI_EXTRA_PORTS=""
  for _p in $(printf '%s' "$BILI_DEFAULT_PORTS" | tr ',' ' '); do
    case ",$BILI_PORTS," in *",$_p,"*) continue ;; esac
    BILI_PORTS="${BILI_PORTS:+$BILI_PORTS,}$_p"
  done
  for _p in $(printf '%s' "${BILI_PCDN_PORTS:-}" | tr ',' ' '); do
    case "$_p" in ''|*[!0-9]*) continue ;; esac
    [ "$_p" -ge 1 ] 2>/dev/null && [ "$_p" -le 65535 ] 2>/dev/null || continue
    case ",$BILI_PORTS," in *",$_p,"*) continue ;; esac
    BILI_PORTS="${BILI_PORTS:+$BILI_PORTS,}$_p"
    BILI_EXTRA_PORTS="${BILI_EXTRA_PORTS:+$BILI_EXTRA_PORTS,}$_p"
  done
  BILI_PORT_ARGS=$(printf '%s' "$BILI_PORTS" | tr ',' ' ')
}

# 建立/重建两层规则（幂等）。成功返回 0；失败把原因放 BILI_ERR 返回 1。
bili_pcdn_apply() {
  BILI_ERR=""
  bili_uids_v
  bili_ports_v
  _bini=""
  for _b in iptables ip6tables; do
    command -v "$_b" >/dev/null 2>&1 || continue
    # 本机 OUTPUT：按 B 站 UID 拦
    "$_b" -w 2 -F "$BILI_CHAIN" 2>/dev/null || "$_b" -w 2 -N "$BILI_CHAIN" 2>/dev/null
    for _u in $BILI_UIDS; do
      for _p in $BILI_PORT_ARGS; do
        "$_b" -w 2 -A "$BILI_CHAIN" -m owner --uid-owner "$_u" -p tcp --dport "$_p" -j REJECT --reject-with tcp-reset 2>/dev/null
      done
    done
    "$_b" -w 2 -C OUTPUT -j "$BILI_CHAIN" 2>/dev/null || "$_b" -w 2 -I OUTPUT 1 -j "$BILI_CHAIN" 2>/dev/null
    # 下游 FORWARD：按目标端口拦
    "$_b" -w 2 -F "$BILI_FWD_CHAIN" 2>/dev/null || "$_b" -w 2 -N "$BILI_FWD_CHAIN" 2>/dev/null
    for _p in $BILI_PORT_ARGS; do
      "$_b" -w 2 -A "$BILI_FWD_CHAIN" -p tcp --dport "$_p" -j REJECT --reject-with tcp-reset 2>/dev/null
    done
    "$_b" -w 2 -C FORWARD -j "$BILI_FWD_CHAIN" 2>/dev/null || "$_b" -w 2 -I FORWARD 1 -j "$BILI_FWD_CHAIN" 2>/dev/null
    "$_b" -w 2 -C OUTPUT -j "$BILI_CHAIN" 2>/dev/null && "$_b" -w 2 -C FORWARD -j "$BILI_FWD_CHAIN" 2>/dev/null && _bini="$_bini $_b"
  done
  if [ -z "$_bini" ]; then
    BILI_ERR="iptables 规则写入失败（缺少 iptables 或被系统拦截）"
    return 1
  fi
  printf '%s\n' "$BILI_UIDS" >"$DATA/bili.uids" 2>/dev/null
  printf '%s\n' "$BILI_PORTS" >"$DATA/bili.ports" 2>/dev/null
  : >"$DATA/bili.on" 2>/dev/null
  return 0
}

# 快速检查两层规则是否都在（OUTPUT/FORWARD 跳转 + 已下发的每个端口，不调用 pm）
bili_pcdn_check() {
  command -v iptables >/dev/null 2>&1 || return 1
  iptables -w 2 -C OUTPUT -j "$BILI_CHAIN" 2>/dev/null || return 1
  iptables -w 2 -C FORWARD -j "$BILI_FWD_CHAIN" 2>/dev/null || return 1
  rdv "$DATA/bili.ports"; _bcps=$RDV
  [ -n "$_bcps" ] || _bcps=$BILI_DEFAULT_PORTS
  rdv "$DATA/bili.uids"; _bcu=$RDV
  [ -n "$_bcu" ] && _bcu=${_bcu%% *}
  for _bcp in $(printf '%s' "$_bcps" | tr ',' ' '); do
    iptables -w 2 -C "$BILI_FWD_CHAIN" -p tcp --dport "$_bcp" -j REJECT --reject-with tcp-reset 2>/dev/null || return 1
    if [ -n "$_bcu" ]; then
      iptables -w 2 -C "$BILI_CHAIN" -m owner --uid-owner "$_bcu" -p tcp --dport "$_bcp" -j REJECT --reject-with tcp-reset 2>/dev/null || return 1
    fi
  done
  return 0
}

# 清掉两层规则与链（重复执行无害）
bili_pcdn_cleanup() {
  for _b in iptables ip6tables; do
    command -v "$_b" >/dev/null 2>&1 || continue
    _bci=0
    while [ $_bci -lt 4 ] && "$_b" -w 2 -C OUTPUT -j "$BILI_CHAIN" 2>/dev/null; do
      "$_b" -w 2 -D OUTPUT -j "$BILI_CHAIN" 2>/dev/null
      _bci=$((_bci + 1))
    done
    _bci=0
    while [ $_bci -lt 4 ] && "$_b" -w 2 -C FORWARD -j "$BILI_FWD_CHAIN" 2>/dev/null; do
      "$_b" -w 2 -D FORWARD -j "$BILI_FWD_CHAIN" 2>/dev/null
      _bci=$((_bci + 1))
    done
    "$_b" -w 2 -F "$BILI_CHAIN" 2>/dev/null
    "$_b" -w 2 -X "$BILI_CHAIN" 2>/dev/null
    "$_b" -w 2 -F "$BILI_FWD_CHAIN" 2>/dev/null
    "$_b" -w 2 -X "$BILI_FWD_CHAIN" 2>/dev/null
  done
  rm -f "$DATA/bili.on" "$DATA/bili.uids" "$DATA/bili.ports" 2>/dev/null
  return 0
}
