#!/system/bin/sh
# ctl.sh — Web 页面 / CGI / 命令行的统一后端（NF网络工具箱）
# 用法：sh ctl.sh status | set mode=always | apply | doctor | log | stopweb | restart
#       sh ctl.sh adbport port=6666 | port=      （固定 / 取消固定无线 ADB 端口）
#       sh ctl.sh btpower on=1|0                  （蓝牙开关）
#       sh ctl.sh bttether on=1|0                 （蓝牙热点开关）
#       sh ctl.sh btopen                          （打开系统热点设置）
# 输出：除 log 外一律是单行 JSON。

MODDIR=${WLL_MODDIR:-${0%/*}}
[ -f "$MODDIR/lib.sh" ] || MODDIR=/data/adb/modules/wifi_tuner
. "$MODDIR/lib.sh"

touch_hb
read_cfg

# JSON 字符串清洗：单行 JSON 里不能出现裸引号/反斜杠/换行/制表符，
# 一次 tr 全部去掉（旧版只删引号，设备名/型号里有反斜杠就会把 JSON 弄坏）
jstr() { printf '%s' "$1" | tr -d '"\\\t\r\n' | tr -s ' '; }
jnum() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
# 数字字段兜底：直接赋给全局 _JN —— 用 $(jnum x) 的话每个字段都要 fork 一次
jset() { case "$1" in ''|*[!0-9]*) _JN=0 ;; *) _JN=$1 ;; esac; }
# 十进制转 4 位十六进制（纯内建，替代 $(printf '%04X')：省两次 fork ≈60ms/次 status）
hex4_v() {
  _hv=$1; _hx=""; _hd=0
  while [ "$_hd" -lt 4 ]; do
    case $(( _hv & 15 )) in
      0) _hc=0 ;; 1) _hc=1 ;; 2) _hc=2 ;; 3) _hc=3 ;;
      4) _hc=4 ;; 5) _hc=5 ;; 6) _hc=6 ;; 7) _hc=7 ;;
      8) _hc=8 ;; 9) _hc=9 ;; 10) _hc=A ;; 11) _hc=B ;;
      12) _hc=C ;; 13) _hc=D ;; 14) _hc=E ;; 15) _hc=F ;;
    esac
    _hx="$_hc$_hx"
    _hv=$(( _hv >> 4 )); _hd=$(( _hd + 1 ))
  done
  HEX4=$_hx
}

write_cfg() {
  # 旧版每次保存都整份重写配置，用户手写的其它键会丢；先捞出模块不认识的键，写完再补回去
  _keep=""
  if [ -f "$CFG" ]; then
    _keep=$(awk '
      { k = $1; sub(/=.*/, "", k); gsub(/[ \t]/, "", k) }
      k ~ /^(enabled|mode|client_gate|poll|reassert|hs_enabled|hs_profile|hs_auto|hs_boot|bt_boot|usbt_boot|wifi_boot|data_boot|keep_wifi|keep_data|keep_hs|keep_bt|keep_usbt|bili_pcdn|bili_pcdn_ports|hs_band|hs_width|hs_channel|hs_dtim|hs_maxsta|hs_legacy|adb_port|web_idle)$/ { next }
      /=/ { print }
    ' "$CFG" 2>/dev/null)
  fi
  cat >"$CFG" <<EOF
enabled=$ENABLED
mode=$MODE
client_gate=$CLIENT_GATE
poll=$POLL
reassert=$REASSERT
hs_enabled=$HS_ENABLED
hs_profile=$HS_PROFILE
hs_auto=$HS_AUTO
hs_boot=$HS_BOOT
bt_boot=$BT_BOOT
usbt_boot=$USBT_BOOT
wifi_boot=$WIFI_BOOT
data_boot=$DATA_BOOT
keep_wifi=$KEEP_WIFI
keep_data=$KEEP_DATA
keep_hs=$KEEP_HS
keep_bt=$KEEP_BT
keep_usbt=$KEEP_USBT
bili_pcdn=$BILI_PCDN
bili_pcdn_ports=$BILI_PCDN_PORTS
hs_band=$HS_BAND
hs_width=$HS_WIDTH
hs_channel=$HS_CHANNEL
hs_dtim=$HS_DTIM
hs_maxsta=$HS_MAXSTA
hs_legacy=$HS_LEGACY
adb_port=$ADB_PORT
web_idle=$WEB_IDLE
EOF
  [ -n "$_keep" ] && printf '%s\n' "$_keep" >>"$CFG"
}

cmd_status() {
  _lite=${1:-0}
  # 采样临时文件必须放在 shell_data_file 标签的 /data/local/tmp（或 /tmp）：
  # 实测重定向到 /dev 或 /data/adb/...（adb_data_file）时，cmd wifi / settings 会返回
  # "Failed transaction (2147483646)"，status 会把 wifi_state/data_state 误报成 0。
  _tmp="/data/local/tmp/.nf_tuner_st.$$"
  if [ ! -d /data/local/tmp ] || [ ! -w /data/local/tmp ]; then
    _tmp="/tmp/.nf_tuner_st.$$"
    if [ ! -d /tmp ] || [ ! -w /tmp ]; then _tmp="$DATA/.nf_tuner_st.$$"; fi
  fi

  # ================= 一次采样 =================
  # 本机实测：空 fork（sh -c true）就要 30~50ms，tr/grep 这类 20~30ms。
  # 旧版每个字段一次 $( )，一次 status 六七十个 fork → 实测 2.1~2.3s，5s 轮询里一半时间在跑它。
  # 这里把所有外部命令塞进一次重定向，之后全部用 read/case 内建解析，fork 数压到十几个。
  {
    ip -o -4 addr show 2>/dev/null
    echo "@@P"
    getprop 2>/dev/null
    echo "@@S"
    if [ "$_lite" != "1" ] || [ "$MODE" != "off" ]; then
      dumpsys power 2>/dev/null | grep -m1 -o 'mWakefulness=[A-Za-z]*'
    fi
    echo "@@W"
    if [ "$_lite" != "1" ]; then
      cmd wifi status 2>/dev/null
    fi
    echo "@@H"
    # 一次 settings list global 同时拿 wifi_on / mobile_data / mobile_data1 / mobile_data2，
    # 替代旧版 2 次 settings get + 分卡时 data_state_now 又重复 2~3 次（每次约 56ms）
    settings list global 2>/dev/null
    echo "@@R"
    # 网关：Android 默认路由在分表里，ip route 主表通常为空；ip route get 按实际选路返回 via/dev
    [ "$_lite" = "1" ] || ip route get 8.8.8.8 2>/dev/null
    echo "@@N"
    # DNS：Android 实际解析器在 netd；/etc/resolv.conf 与 net.dns1 在 AOSP/Lineage 上常为空
    [ "$_lite" = "1" ] || dumpsys netd 2>/dev/null | grep -m1 'DNS: netId'
    echo "@@E"
  } >"$_tmp.all" 2>/dev/null

  sta_iface_v; _staif=$STA_IF
  hs_ap_iface_v; _apif=$AP_IF

  _staip=""; _apip=""; _anyif=""; _anyip=""; _rmnetip=""; _ethip=""
  _p_cur=""; _p_per=""; _p_model=""; _p_os=""; _p_dns=""; _p_btname=""; _p_usb=""
  _scr=""; _wtxt=""; _wn=0; _wifion=""; _mdata=""; _mdata1=""; _mdata2=""; _gw=""; _gwdev=""; _dns=""; _wstate=""
  _sec=ip
  while IFS= read -r _l <&3; do
    case "$_l" in "@@"*) _sec=${_l#@@}; continue ;; esac
    case "$_sec" in
      ip)
        case "$_l" in *" inet "*) ;; *) continue ;; esac
        _nm=${_l#*: }; _nm=${_nm%% *}
        [ "$_nm" = "lo" ] && continue
        _ad=${_l#* inet }; _ad=${_ad# }; _ad=${_ad%%/*}
        [ -n "$_ad" ] || continue
        if [ -z "$_staip" ] && [ -n "$_staif" ] && [ "$_nm" = "$_staif" ]; then _staip=$_ad; fi
        if [ -z "$_apip" ] && [ -n "$_apif" ] && [ "$_nm" = "$_apif" ]; then _apip=$_ad; fi
        if [ -z "$_anyip" ]; then _anyif=$_nm; _anyip=$_ad; fi
        case "$_nm" in
          rmnet*) [ -z "$_rmnetip" ] && _rmnetip=$_ad ;;
          eth*)   [ -z "$_ethip" ] && _ethip=$_ad ;;
        esac ;;
      P)
        case "$_l" in
          "[service.adb.tcp.port]: ["*)          _p_cur=${_l#*]: [}; _p_cur=${_p_cur%]} ;;
          "[persist.adb.tcp.port]: ["*)          _p_per=${_l#*]: [}; _p_per=${_p_per%]} ;;
          "[ro.product.model]: ["*)              _p_model=${_l#*]: [}; _p_model=${_p_model%]} ;;
          "[ro.build.version.release]: ["*)      _p_os=${_l#*]: [}; _p_os=${_p_os%]} ;;
          "[net.dns1]: ["*)                      _p_dns=${_l#*]: [}; _p_dns=${_p_dns%]} ;;
          "[bluetooth.device.default_name]: ["*) _p_btname=${_l#*]: [}; _p_btname=${_p_btname%]} ;;
          "[sys.usb.config]: ["*)                _p_usb=${_l#*]: [}; _p_usb=${_p_usb%]} ;;
        esac ;;
      S) _scr=${_l#mWakefulness=} ;;
      W) if [ "$_wn" -lt 1 ]; then _wtxt="$_wtxt $_l"; _wn=$((_wn + 1)); fi ;;
      G) ;;
      H)
        case "$_l" in
          wifi_on=*) _wifion=${_l#wifi_on=} ;;
          mobile_data=*) _mdata=${_l#mobile_data=} ;;
          mobile_data1=*) _mdata1=${_l#mobile_data1=} ;;
          mobile_data2=*) _mdata2=${_l#mobile_data2=} ;;
        esac ;;
      D) ;;
      R) case "$_l" in
           "default via "*) [ -z "$_gw" ] && { _gw=${_l#default via }; _gw=${_gw%% *}; } ;;
           *" via "*)       # ip route get 输出：8.8.8.8 via 10.x.x.x dev xxx table xxx src xxx
             if [ -z "$_gw" ]; then
               _g=${_l#* via }; _g=${_g%% *}
               case "$_g" in [0-9]*.[0-9]*) _gw=$_g ;; esac
             fi
             case "$_l" in *" dev "*) [ -z "$_gwdev" ] && { _gwdev=${_l#* dev }; _gwdev=${_gwdev%% *}; } ;; esac ;;
         esac ;;
      N) case "$_l" in
           *"servers ["*)
             # 形如：DNS: netId 100 servers [218.2.2.2, 218.4.4.4, 240e:...]；取前两个
             _srv=${_l#*servers [}; _srv=${_srv%%]*}
             _d1=${_srv%%,*}; _nr=${_srv#*,}; _d2=${_nr%%,*}
             [ "$_d2" = "$_srv" ] && _d2=""
             _d1=${_d1// /}; _d2=${_d2// /}
             if [ -n "$_d1" ]; then _dns=$_d1; [ -n "$_d2" ] && _dns="$_dns $_d2"; fi ;;
         esac ;;
    esac
  done 3<"$_tmp.all"
  rm -f "$_tmp.all" 2>/dev/null

  # ---- 接口优先级：STA 有 IP → 热点 → 其它任意有 IP 的接口 ----
  if [ -n "$_staip" ]; then _ipif=$_staif; _ip=$_staip
  elif [ -n "$_apip" ]; then _ipif=$_apif; _ip=$_apip
  elif [ -n "$_anyip" ]; then _ipif=$_anyif; _ip=$_anyip
  else _ipif=""; _ip=""; fi
  if [ -n "$_staip" ]; then _nt=WiFi
  elif [ -n "$_apip" ]; then _nt=热点
  elif [ -n "$_rmnetip" ]; then _nt=移动数据
  elif [ -n "$_ethip" ]; then _nt=以太网
  else _nt=未连接; fi

  [ -n "$_scr" ] || _scr=Unknown

  # ---- WiFi 状态：cmd wifi status 文案（认 enabled/enabling/disabled/disabling）→ settings 快照兜底 ----
  case "$_wtxt" in
    *"is enabled"*|*"is enabling"*) _wstate=1 ;;
    *"is disabling"*|*"is disabled"*) _wstate=0 ;;
  esac
  if [ -z "$_wstate" ]; then
    case "$_wifion" in
      0|1) _wstate=$_wifion ;;
      *) wifi_state_now_v; _wstate=$WIFI_STATE ;;
    esac
  fi

  # ---- STA 在不在、连没连（carrier=1 才算连上）----
  if [ -z "$_staif" ] || [ ! -d "/sys/class/net/$_staif" ]; then
    _stac=none
  else
    _carrier=""; read -r _carrier 2>/dev/null <"/sys/class/net/$_staif/carrier"
    if [ "$_carrier" = "1" ]; then _stac=on; else _stac=off; fi
  fi

  # ---- 客户端生效值（内建读，避免 $(applied_state)/$(want_state) 两次子 shell）----
  rdv "$DATA/applied"; ap=$RDV
  if [ "$MODE" = "off" ] || [ "$ENABLED" != "1" ]; then
    case "$ap" in ''|off) ap=off ;; esac
  fi
  [ -z "$ap" ] && ap=unknown
  want_state_v "$_scr"; [ "$WANT_STATE" = "na" ] && ap=na

  dm=0; daemon_pid >/dev/null 2>&1 && dm=1
  wb=0; web_pid >/dev/null 2>&1 && wb=1
  hp=0; hs_present && hp=1

  # 版本号：内建读 module.prop，不再 grep|head|cut 三连
  ver=""
  if [ -r "$MODDIR/module.prop" ]; then
    while IFS= read -r _l <&3; do
      case "$_l" in version=*) ver=${_l#version=}; break ;; esac
    done 3<"$MODDIR/module.prop"
  fi
  ver=${ver%$'\r'}

  # ---- 无线 ADB 端口：监听表内建扫描 ----
  adbl=0
  _chk=$_p_cur; [ -z "$_chk" ] && _chk=$ADB_PORT
  case "$_chk" in
    ''|*[!0-9]*) ;;
    *) hex4_v "$_chk"; hex=$HEX4
       if [ -n "$hex" ]; then
         for _tf in /proc/net/tcp /proc/net/tcp6; do
           [ -r "$_tf" ] || continue
           while IFS= read -r _l <&3; do
             case "$_l" in *":$hex "*":0000 0A "*) adbl=1; break ;; esac
           done 3<"$_tf"
           [ "$adbl" = "1" ] && break
         done
       fi ;;
  esac

  # ---- 重字段：只有当前页真要显示时才取；精简档 2s 轮询只走内建/轻量字段 ----
  hd=0; _info=""; _eff=""; _mac=""; _dns=""; _rx=""; nusbt=0
  bt_state=""; bt_name=""; bt_teth=0; bt_pan=""; rootmgr=未知
  # USB 网络共享轻量判定：接口 carrier/up + /proc/net/route 有该接口 IPv4 路由（0 fork），所有档位都算
  if usbt_tether_state_fast; then nusbt=1; fi
  if [ "$_lite" != "1" ]; then
    hs_dirty && hd=1
    [ "$hp" = "1" ] && _info=$(hs_info 2>/dev/null | tr '\n' ';')
    _eff=$(hs_effective)

    if [ -n "$_ipif" ]; then
      read -r _mac 2>/dev/null <"/sys/class/net/$_ipif/address"
      read -r _rx 2>/dev/null <"/sys/class/net/$_ipif/statistics/rx_bytes"
    fi
    case "$_mac" in *[a-f]*) _mac=$(printf '%s' "$_mac" | tr 'a-f' 'A-F') ;; esac

    # DNS 没有 netd 结果时退回 resolv.conf 内建读，再退回属性
    if [ -z "$_dns" ] && [ -r /etc/resolv.conf ]; then
      while IFS= read -r _l <&3; do
        case "$_l" in
          "nameserver "*)
            _d=${_l#nameserver }; _d=${_d%% *}
            _dns=${_dns:+$_dns }$_d
            case "$_dns" in *" "*) break ;; esac ;;
        esac
      done 3</etc/resolv.conf
    fi
    [ -n "$_dns" ] || _dns=$_p_dns
    # 有些 ROM（实测 M8 / Android 15）的 dumpsys netd 没有 "DNS: netId" 行：
    # 退回 dumpsys dnsresolver，按「默认路由那块接口」挑对应 NetId 块，取前两个 DNS 服务器
    if [ -z "$_dns" ] && [ -n "$_gwdev" ]; then
      _dns=$(dumpsys dnsresolver 2>/dev/null | awk -v dev="$_gwdev" '
        function out() { if (hit && n > 0) { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), srv[i] } }
        BEGIN { done = 0; hit = 0; n = 0; in_dns = 0 }
        /^NetId:/ {
          if (!done && hit && n > 0) { out(); done = 1 }
          delete srv; n = 0; hit = 0; in_dns = 0; next
        }
        /^  Interface names:/ {
          if (index($0, "[" dev "]") > 0) hit = 1
          in_dns = 0; next
        }
        /^  DNS servers:/ { in_dns = 1; next }
        in_dns && /^    [0-9A-Fa-f.:]+/ { if (n < 2) { srv[++n] = $1 } next }
        in_dns && /^  [^ ]/ { in_dns = 0 }
        END { if (!done && hit && n > 0) out(); print "" }
      ' 2>/dev/null)
      _dns=${_dns% }
    fi

    # 蓝牙现状：一条 dumpsys 管道 + 一次 awk（旧版落盘后 4 次 sed/grep/awk）
    dumpsys bluetooth_manager 2>/dev/null | awk '
      NR <= 16 {
        if (st == "" && match($0, /^[ \t]*[Ss]tate:[ \t]*/)) { v = substr($0, RLENGTH + 1); gsub(/^[ \t]+|[ \t\r]+$/, "", v); st = v }
        else if (nm == "" && match($0, /^[ \t]*[Nn]ame:[ \t]*/)) { v = substr($0, RLENGTH + 1); gsub(/^[ \t]+|[ \t\r]+$/, "", v); nm = v }
      }
      /^[ \t]*mTetherOn:[ \t]*true/ { th = 1 }
      {
        if (!done) {
          if ($0 ~ /Profile: PanService/) f = 1
          else if (f && $0 ~ /^Profile:/) done = 1
          else if (f && $0 ~ /mPanDevices:/) g = 1
          else if (g && $0 ~ /^[ \t]*$/) { }
          else if (g && $0 ~ /^[ \t]+[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f]/) pan = pan $1 ";"
          else if (g) done = 1
        }
      }
      END { printf "%s|%s|%s|%s\n", st, nm, (th ? "1" : "0"), pan }' >"$_tmp.bt" 2>/dev/null
    IFS='|' read -r bt_state bt_name bt_teth bt_pan 2>/dev/null <"$_tmp.bt"
    rm -f "$_tmp.bt" 2>/dev/null
    [ -z "$bt_state" ] && bt_state=UNKNOWN
    [ -z "$bt_name" ] && bt_name=$_p_btname
    [ -z "$bt_teth" ] && bt_teth=0

    if [ -d /data/adb/magisk ]; then rootmgr=Magisk
    elif [ -d /data/adb/ksu ]; then rootmgr=KernelSU
    elif [ -d /data/adb/ap ]; then rootmgr=APatch
    fi
  fi

  # ---- 字符串字段一次清洗：旧版每个字段一条 tr|tr（3 个 fork），一次 status 六七十个 ----
  # 移动数据：直接用 settings list global 快照里的 mobile_data / mobile_data1 / mobile_data2；
  # 快照缺失（极少，settings 命令异常）才退回 data_state_now。
  case "$_mdata" in
    1) _mshow=1 ;;
    *)
      case "$_mdata1$_mdata2" in
        *1*) _mshow=1 ;;
        *)
          if [ -n "$_mdata" ] || [ -n "$_mdata1" ] || [ -n "$_mdata2" ]; then
            _mshow=0
          else
            _mshow=$(data_state_now 2>/dev/null); case "$_mshow" in 0|1) ;; *) _mshow=0 ;; esac
          fi ;;
      esac ;;
  esac
  # 精简档字段少且都来自受控源：纯内建直接赋值，跳过 printf 19 行 + tr 清洗的 3 个 fork；
  # 全量档继续走 tr 清洗（含设备名/SSID 等外部文本）。
  if [ "$_lite" = "1" ]; then
    rdv "$DATA/last_error"; _s_err=$RDV
    case "$_s_err" in *\"*|*\\*) _s_err="" ;; esac
    _s_ver=${ver:-unknown}; _s_ds=$_mshow; _s_ap=$ADB_PORT
    _s_acur=$_p_cur; _s_aper=$_p_per; _s_ip=$_ip; _s_ipif=$_ipif
    case "$_s_ip$_s_ipif$_p_cur$_p_per" in *\"*|*\\*) _s_err="字段含非法字符" ;; esac
  else
    printf '%s\n' \
      "$(last_error)" "$ver" "$_mshow" "$ADB_PORT" "$_p_cur" "$_p_per" "$_ip" "$_ipif" \
      "$_info" "$_eff" "$_mac" "$_gw" "$_dns" "$_rx" "$bt_state" "$bt_name" "$bt_pan" "$_p_model" "$_p_os" \
      >"$_tmp.v" 2>/dev/null
    tr -d '"\\\t\r' <"$_tmp.v" >"$_tmp.v2" 2>/dev/null
    rm -f "$_tmp.v" 2>/dev/null
    _i=0
    _s_err=""; _s_ver=""; _s_ds=""; _s_ap=""; _s_acur=""; _s_aper=""; _s_ip=""; _s_ipif=""
    _s_info=""; _s_eff=""; _s_mac=""; _s_gw=""; _s_dns=""; _s_rx=""; _s_bts=""; _s_btn=""; _s_btp=""; _s_model=""; _s_os=""
    while IFS= read -r _l <&3; do
      _i=$((_i + 1))
      case "$_i" in
        1) _s_err=$_l ;; 2) _s_ver=$_l ;; 3) _s_ds=$_l ;; 4) _s_ap=$_l ;;
        5) _s_acur=$_l ;; 6) _s_aper=$_l ;; 7) _s_ip=$_l ;; 8) _s_ipif=$_l ;;
        9) _s_info=$_l ;; 10) _s_eff=$_l ;; 11) _s_mac=$_l ;; 12) _s_gw=$_l ;;
        13) _s_dns=$_l ;; 14) _s_rx=$_l ;; 15) _s_bts=$_l ;; 16) _s_btn=$_l ;;
        17) _s_btp=$_l ;; 18) _s_model=$_l ;; 19) _s_os=$_l ;;
        *) break ;;
      esac
    done 3<"$_tmp.v2"
    rm -f "$_tmp.v2" 2>/dev/null
    [ -n "$_s_ver" ] || _s_ver=unknown
    [ -n "$_s_bts" ] || _s_bts=UNKNOWN
  fi

  # 限制 B 站 PCDN：lite 档只带开关值；full 档再查规则是否生效、端口、本机 UID 与累计命中包数
  _bili_ok=0; _bili_hits=0; _bili_ports=$BILI_PCDN_PORTS; _bili_extra=""; _bili_uids=""
  if [ "$_lite" != "1" ]; then
    bili_ports_v; _bili_ports=$BILI_PORTS; _bili_extra=$BILI_EXTRA_PORTS
    rdv "$DATA/bili.uids"; _bili_uids=$RDV
    if [ "$BILI_PCDN" = "1" ]; then
      bili_pcdn_check && _bili_ok=1
      for _b in iptables ip6tables; do
        command -v "$_b" >/dev/null 2>&1 || continue
        _bh=$("$_b" -w 2 -L "$BILI_CHAIN" -v -n -x 2>/dev/null | awk 'NR > 2 { s += $1 } END { print s + 0 }')
        _bh2=$("$_b" -w 2 -L "$BILI_FWD_CHAIN" -v -n -x 2>/dev/null | awk 'NR > 2 { s += $1 } END { print s + 0 }')
        case "$_bh" in ''|*[!0-9]*) _bh=0 ;; esac
        case "$_bh2" in ''|*[!0-9]*) _bh2=0 ;; esac
        _bili_hits=$((_bili_hits + _bh + _bh2))
      done
    fi
  fi

  # ---- 拼 JSON（纯内建字符串拼接）----
  jset "$ENABLED";   _J="\"ok\":1,\"enabled\":$_JN"
  _J="$_J,\"mode\":\"$MODE\""
  _J="$_J,\"client_gate\":\"$CLIENT_GATE\""
  _J="$_J,\"sta\":\"$_stac\""
  jset "$POLL";      _J="$_J,\"poll\":$_JN"
  jset "$REASSERT";  _J="$_J,\"reassert\":$_JN"
  jset "$WEB_IDLE";  _J="$_J,\"idle\":$_JN"
  if [ -n "$_scr" ]; then _J="$_J,\"screen\":\"$_scr\""; fi
  _J="$_J,\"applied\":\"$ap\""
  _J="$_J,\"daemon\":$dm"
  _J="$_J,\"web\":$wb"
  _J="$_J,\"error\":\"$_s_err\""
  _J="$_J,\"version\":\"$_s_ver\""
  _J="$_J,\"hs_present\":$hp"
  jset "$HS_ENABLED"; _J="$_J,\"hs_enabled\":$_JN"
  _J="$_J,\"hs_profile\":\"$HS_PROFILE\""
  jset "$HS_AUTO";    _J="$_J,\"hs_auto\":$_JN"
  jset "$HS_BOOT";    _J="$_J,\"hs_boot\":$_JN"
  jset "$BT_BOOT";    _J="$_J,\"bt_boot\":$_JN"
  jset "$USBT_BOOT";  _J="$_J,\"usbt_boot\":$_JN"
  jset "$WIFI_BOOT";  _J="$_J,\"wifi_boot\":$_JN"
  jset "$DATA_BOOT";  _J="$_J,\"data_boot\":$_JN"
  jset "$KEEP_WIFI";  _J="$_J,\"keep_wifi\":$_JN"
  jset "$KEEP_DATA";  _J="$_J,\"keep_data\":$_JN"
  jset "$KEEP_HS";    _J="$_J,\"keep_hs\":$_JN"
  jset "$KEEP_BT";    _J="$_J,\"keep_bt\":$_JN"
  jset "$KEEP_USBT";  _J="$_J,\"keep_usbt\":$_JN"
  jset "$BILI_PCDN";  _J="$_J,\"bili_pcdn\":$_JN"
  _J="$_J,\"wifi_state\":$_wstate"
  jset "$_s_ds"; _J="$_J,\"data_state\":$_JN"
  _J="$_J,\"adb_port\":\"$_s_ap\""
  _J="$_J,\"adb_cur\":\"$_s_acur\""
  _J="$_J,\"adb_persist\":\"$_s_aper\""
  _J="$_J,\"adb_listen\":$adbl"
  _J="$_J,\"ip\":\"$_s_ip\""
  _J="$_J,\"ipif\":\"$_s_ipif\""
  _J="$_J,\"nettype\":\"$_nt\""
  _J="$_J,\"usbt\":$nusbt"

  if [ "$_lite" != "1" ]; then
    _J="$_J,\"hs_band\":\"$HS_BAND\""
    _J="$_J,\"hs_width\":\"$HS_WIDTH\""
    _J="$_J,\"hs_channel\":\"$HS_CHANNEL\""
    _J="$_J,\"hs_dtim\":\"$HS_DTIM\""
    _J="$_J,\"hs_maxsta\":\"$HS_MAXSTA\""
    _J="$_J,\"hs_legacy\":\"$HS_LEGACY\""
    _J="$_J,\"bili_pcdn_state\":$_bili_ok"
    _J="$_J,\"bili_pcdn_ports\":\"$_bili_ports\""
    _J="$_J,\"bili_pcdn_extra\":\"$_bili_extra\""
    _J="$_J,\"bili_pcdn_uids\":\"$_bili_uids\""
    jset "$_bili_hits"; _J="$_J,\"bili_pcdn_hits\":$_JN"
    _J="$_J,\"hs_dirty\":$hd"
    _J="$_J,\"hs_info\":\"$_s_info\""
    _J="$_J,\"hs_eff\":\"$_s_eff\""
    _J="$_J,\"mac\":\"$_s_mac\""
    _J="$_J,\"gw\":\"$_s_gw\""
    _J="$_J,\"dns\":\"$_s_dns\""
    _J="$_J,\"rxbytes\":\"$_s_rx\""
    _J="$_J,\"bt_state\":\"$_s_bts\""
    _J="$_J,\"bt_name\":\"$_s_btn\""
    _J="$_J,\"bt_tether\":$([ "$bt_teth" = "1" ] && echo 1 || echo 0)"
    _J="$_J,\"bt_pan\":\"$_s_btp\""
    _J="$_J,\"rootmgr\":\"$rootmgr\""
    _J="$_J,\"model\":\"$_s_model\""
    _J="$_J,\"android\":\"$_s_os\""
  fi

  print -rn -- "{$_J}"$'\n'
}

cmd_set() {
  # 记下保存前的 *_boot 值：只有 0→1 跳变才把当前开机周期记为已处理（开关只对下次开机生效）；
  # 旧版按「参数里出现 xxx_boot=1」判断，整表单保存也会命中，早期开机时会把本机这轮任务吞掉
  _was_hsb=$HS_BOOT; _was_btb=$BT_BOOT; _was_usbtb=$USBT_BOOT; _was_wifib=$WIFI_BOOT; _was_dab=$DATA_BOOT; _was_bili=$BILI_PCDN
  for kv in "$@"; do
    k=${kv%%=*}
    v=${kv#*=}
    case "$k" in
      enabled) case "$v" in 0|1) ENABLED=$v ;; esac ;;
      mode) case "$v" in off|screen_on|always) MODE=$v ;; esac ;;
      client_gate) case "$v" in auto|always) CLIENT_GATE=$v ;; esac ;;
      poll) POLL=$(clamp "$v" 5 120) ;;
      reassert) REASSERT=$(clamp "$v" 1 60) ;;
      web_idle) WEB_IDLE=$(clamp "$v" 10 3600) ;;
      hs_enabled) case "$v" in 0|1) HS_ENABLED=$v ;; esac ;;
      hs_auto) case "$v" in 0|1) HS_AUTO=$v ;; esac ;;
      hs_boot) case "$v" in 0|1) HS_BOOT=$v ;; esac ;;
      bt_boot) case "$v" in 0|1) BT_BOOT=$v ;; esac ;;
      usbt_boot) case "$v" in 0|1) USBT_BOOT=$v ;; esac ;;
      wifi_boot) case "$v" in 0|1) WIFI_BOOT=$v ;; esac ;;
      data_boot) case "$v" in 0|1) DATA_BOOT=$v ;; esac ;;
      keep_wifi) case "$v" in 0|1) KEEP_WIFI=$v ;; esac ;;
      keep_data) case "$v" in 0|1) KEEP_DATA=$v ;; esac ;;
      keep_hs) case "$v" in 0|1) KEEP_HS=$v ;; esac ;;
      keep_bt) case "$v" in 0|1) KEEP_BT=$v ;; esac ;;
      keep_usbt) case "$v" in 0|1) KEEP_USBT=$v ;; esac ;;
      bili_pcdn) case "$v" in 0|1) BILI_PCDN=$v ;; esac ;;
      bili_pcdn_ports) case "$v" in *[!0-9,]*) ;; *) [ "${#v}" -le 120 ] && BILI_PCDN_PORTS=$v ;; esac ;;
      hs_profile) case "$v" in off|balanced|lowlat|compat|custom) HS_PROFILE=$v ;; esac ;;
      hs_band) case "$v" in 5|2.4|2|auto) HS_BAND=$v; [ "$HS_BAND" = "2" ] && HS_BAND=2.4 ;; esac ;;
      hs_width) case "$v" in 20|40|80|auto) HS_WIDTH=$v ;; esac ;;
      hs_channel) case "$v" in auto) HS_CHANNEL=auto ;; *) HS_CHANNEL=$(clamp "$v" 0 6000) ;; esac ;;
      hs_dtim) case "$v" in auto) HS_DTIM=auto ;; *) HS_DTIM=$(clamp "$v" 1 3) ;; esac ;;
      hs_maxsta) case "$v" in auto) HS_MAXSTA=auto ;; *) HS_MAXSTA=$(clamp "$v" 1 32) ;; esac ;;
      hs_legacy) case "$v" in 0|1|auto) HS_LEGACY=$v ;; esac ;;
    esac
  done
  write_cfg
  read_cfg
  bid=$(hs_boot_id)
  if [ "$_was_hsb" = "0" ] && [ "$HS_BOOT" = "1" ]; then
    [ -n "$bid" ] && echo "$bid" >"$DATA/hs.boot.done" 2>/dev/null
    rm -f "$DATA/hs.boot.try" 2>/dev/null
  fi
  if [ "$_was_btb" = "0" ] && [ "$BT_BOOT" = "1" ]; then
    [ -n "$bid" ] && echo "$bid" >"$DATA/bt.boot.done" 2>/dev/null
    rm -f "$DATA/bt.boot.try" 2>/dev/null
  fi
  if [ "$_was_usbtb" = "0" ] && [ "$USBT_BOOT" = "1" ]; then
    [ -n "$bid" ] && echo "$bid" >"$DATA/usbt.boot.done" 2>/dev/null
    rm -f "$DATA/usbt.boot.try" 2>/dev/null
  fi
  if [ "$_was_wifib" = "0" ] && [ "$WIFI_BOOT" = "1" ]; then
    [ -n "$bid" ] && echo "$bid" >"$DATA/wifi.boot.done" 2>/dev/null
  fi
  if [ "$_was_dab" = "0" ] && [ "$DATA_BOOT" = "1" ]; then
    [ -n "$bid" ] && echo "$bid" >"$DATA/data.boot.done" 2>/dev/null
  fi
  # 限制 B 站 PCDN：开 → 立即下发两层规则（本机 UID + 下游端口）；关 → 立即清理链与跳转
  # 端口/UID 与已下发列表不一致时也要重下（用户刚改了追加端口，check 看到的是旧规则仍会通过）
  if [ "$BILI_PCDN" = "1" ]; then
    bili_ports_v
    bili_uids_v
    rdv "$DATA/bili.ports"; _bili_old_ports=$RDV
    rdv "$DATA/bili.uids"; _bili_old_uids=$RDV
    if [ "$_was_bili" != "1" ] || [ "$BILI_PORTS" != "$_bili_old_ports" ] || [ "$BILI_UIDS" != "$_bili_old_uids" ] || ! bili_pcdn_check; then
      if bili_pcdn_apply; then
        log "限制 B 站 PCDN → 开（本机 UID: ${BILI_UIDS:-未检测到 B 站}；拦截端口: ${BILI_PORTS}）"
      else
        log "限制 B 站 PCDN → 开失败：${BILI_ERR:-未知错误}"
      fi
    fi
  elif [ "$_was_bili" = "1" ] || [ -f "$DATA/bili.on" ]; then
    bili_pcdn_cleanup
    log "限制 B 站 PCDN → 关，规则已清除"
  fi
  wake_daemon
  printf '{"ok":1,"msg":"已保存"}\n'
}

cmd_apply() {
  want=$(want_state)
  if [ "$want" = "na" ]; then
    printf '{"ok":1,"msg":"本机没连 WiFi，跳过（「只在连上 WiFi 时生效」是打开的）"}\n'
    return
  fi
  if [ "$want" = "off" ]; then
    if ll_sync off 1; then
      printf '{"ok":1,"msg":"客户端调优是关闭（系统默认），不需要下发"}\n'
    else
      printf '{"ok":0,"msg":"恢复系统默认失败：%s"}\n' "$(jstr "$(last_error)")"
    fi
    return
  fi
  if ll_sync "$want" 1; then
    case "$want" in
      enabled) printf '{"ok":1,"msg":"已执行：不打盹"}\n' ;;
      disabled) printf '{"ok":1,"msg":"已执行：放开省电"}\n' ;;
      *) printf '{"ok":1,"msg":"已执行：%s"}\n' "$want" ;;
    esac
  else
    printf '{"ok":0,"msg":"执行失败：%s"}\n' "$(jstr "$(last_error)")"
  fi
}

cmd_doctor() {
  # 真的下发一次 enabled 看能不能扛住，再恢复成该有的状态
  w=$(want_state)
  if ll_apply enabled; then
    if [ "$w" = "na" ]; then
      ll_apply disabled >/dev/null 2>&1
      echo off >"$DATA/applied" 2>/dev/null
      printf '{"ok":1,"msg":"命令可用（本机没连 WiFi，已还原）"}\n'
      return
    fi
    if ! ll_sync "$w" 1 >/dev/null 2>&1; then
      printf '{"ok":0,"msg":"命令可用，但恢复原状态失败：%s"}\n' "$(jstr "$(last_error)")"
      return
    fi
    case "$w" in
      enabled) printf '{"ok":1,"msg":"命令可用，当前生效 enabled"}\n' ;;
      disabled) printf '{"ok":1,"msg":"命令可用，当前已放开省电"}\n' ;;
      off) printf '{"ok":1,"msg":"命令可用（客户端调优关闭，已还原系统默认）"}\n' ;;
      *) printf '{"ok":1,"msg":"命令可用"}\n' ;;
    esac
  else
    printf '{"ok":0,"msg":"命令不可用：%s"}\n' "$(jstr "$(last_error)")"
  fi
}

cmd_log() {
  n=$(clamp "${1:-30}" 10 200)
  tail -n "$n" "$DATA/wifi.log" 2>/dev/null
  [ -s "$DATA/wifi.log" ] || echo "（暂无日志）"
}

cmd_stopweb() {
  sh "$MODDIR/stop.sh" >/dev/null 2>&1
  printf '{"ok":1,"msg":"网页服务已回收"}\n'
}

cmd_restart() {
  # 写重启标记：新 guard.sh（wait 模型）看到 20s 内标记会立即拉起新守护且不计入异常退避
  date +%s >"$DATA/.restarting" 2>/dev/null
  pid=$(daemon_pid 2>/dev/null)
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null
    _ri=0
    while [ -r "/proc/$pid/cmdline" ] && [ $_ri -lt 10 ]; do sleep 0.1; _ri=$((_ri + 1)); done
    # 有的环境 setsid 子进程不认 TERM：等 1s 还在就 KILL -9，并确认进程真的没了
    if [ -r "/proc/$pid/cmdline" ]; then
      kill -9 "$pid" 2>/dev/null
      sleep 0.2
    fi
  fi
  rm -f "$DATA/daemon.pid" 2>/dev/null
  # 看护是父进程时由它 wait 感知退出后立即拉起，这里最多等 6s 新 pid
  if guard_pid >/dev/null 2>&1; then
    _ri=0
    while [ $_ri -lt 60 ]; do
      _np=$(rd "$DATA/daemon.pid")
      [ -n "$_np" ] && [ "$_np" != "$pid" ] && [ -r "/proc/$_np/cmdline" ] && break
      sleep 0.1; _ri=$((_ri + 1))
    done
  fi
  # 没有看护、或看护没及时拉起（例如旧版轮询看护还在 .restarting 冷静期）时直接兜底启动
  if ! daemon_pid >/dev/null 2>&1; then
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$MODDIR/daemon.sh" >/dev/null 2>&1 </dev/null &
    else
      sh "$MODDIR/daemon.sh" >/dev/null 2>&1 </dev/null &
    fi
    _ri=0
    while [ $_ri -lt 30 ]; do
      _np=$(rd "$DATA/daemon.pid")
      [ -n "$_np" ] && [ -r "/proc/$_np/cmdline" ] && break
      sleep 0.1; _ri=$((_ri + 1))
    done
  fi
  rm -f "$DATA/.restarting" 2>/dev/null
  printf '{"ok":1,"msg":"守护已重启"}\n'
}

cmd_hsapply() {
  now=${1:-0}
  out=$(hs_apply "$now" 2>&1)
  rc=$?
  if [ "$rc" = "0" ]; then
    if [ "$now" = "1" ]; then
      printf '{"ok":1,"msg":"已写入并热重载（客户端会重连一次）"}\n'
    else
      printf '{"ok":1,"msg":"已写入，下次热点启动生效"}\n'
    fi
  elif [ "$rc" = "2" ]; then
    printf '{"ok":1,"msg":"热点调优当前是「关闭」，没有写配置"}\n'
  else
    printf '{"ok":0,"msg":"%s"}\n' "$(jstr "$out")"
  fi
}

cmd_hsrestore() {
  out=$(hs_restore 2>&1)
  rc=$?
  if [ "$rc" = "0" ]; then
    printf '{"ok":1,"msg":"已还原成系统原配置（下次启动生效）"}\n'
  else
    printf '{"ok":0,"msg":"%s"}\n' "$(jstr "$out")"
  fi
}

# ---- 无线 ADB 端口固定 ----
cmd_adbport() {
  raw=""
  for kv in "$@"; do
    case "$kv" in port=*) raw=${kv#port=} ;; esac
  done
  p=$(adb_port_norm "$raw")
  if [ -n "$raw" ] && [ -z "$p" ]; then
    printf '{"ok":0,"msg":"端口范围 1024~65535；留空表示不固定"}\n'
    return
  fi
  ADB_PORT=$p
  write_cfg
  read_cfg
  if [ -z "$ADB_PORT" ]; then
    if adb_port_cleanup; then
      printf '{"ok":1,"msg":"已取消固定，恢复原来的无线 ADB 设置（adbd 已重启）"}\n'
    else
      printf '{"ok":1,"msg":"已设为不固定（未改动系统）"}\n'
    fi
    return
  fi
  if adb_port_apply; then
    printf '{"ok":1,"msg":"已固定无线 ADB 端口 %s（adbd 已重启）"}\n' "$ADB_PORT"
  else
    printf '{"ok":0,"msg":"已保存端口 %s，但生效失败：请查看日志（可能缺少重启 adbd 权限）"}\n' "$ADB_PORT"
  fi
}

# ---- 蓝牙开关 ----
cmd_btpower() {
  on=""
  for kv in "$@"; do
    case "$kv" in on=*) on=${kv#on=} ;; esac
  done
  if [ "$on" = "1" ]; then
    if bt_wait_state on; then
      printf '{"ok":1,"msg":"蓝牙已经是开启状态"}\n'; return
    fi
    bt_switch enable
    if bt_wait_state on; then
      log "蓝牙 → 开"
      printf '{"ok":1,"msg":"蓝牙已开启"}\n'
    else
      printf '{"ok":0,"msg":"蓝牙开启超时，请稍后再看状态"}\n'
    fi
  else
    if bt_wait_state off; then
      printf '{"ok":1,"msg":"蓝牙已经是关闭状态"}\n'; return
    fi
    bt_switch disable
    if bt_wait_state off; then
      log "蓝牙 → 关"
      printf '{"ok":1,"msg":"蓝牙已关闭"}\n'
    else
      printf '{"ok":0,"msg":"蓝牙关闭超时，请稍后再看状态"}\n'
    fi
  fi
}

# ---- WiFi / 移动数据开关 ----
cmd_wifi_switch() {
  on=""; for kv in "$@"; do case "$kv" in on=*) on=${kv#on=} ;; esac; done
  cur=$(wifi_state_now)
  if [ "$on" = "1" ]; then
    [ "$cur" = "1" ] && { printf '{"ok":1,"msg":"WiFi 已经是开启状态"}\n'; return; }
    svc wifi enable >/dev/null 2>&1; sleep 1
    [ "$(wifi_state_now)" = "1" ] && printf '{"ok":1,"msg":"WiFi 已开启"}\n' || printf '{"ok":0,"msg":"WiFi 开启失败"}\n'
  else
    [ "$cur" = "0" ] && { printf '{"ok":1,"msg":"WiFi 已经是关闭状态"}\n'; return; }
    svc wifi disable >/dev/null 2>&1; sleep 1
    [ "$(wifi_state_now)" = "0" ] && printf '{"ok":1,"msg":"WiFi 已关闭"}\n' || printf '{"ok":0,"msg":"WiFi 关闭失败"}\n'
  fi
}
cmd_data_switch() {
  on=""; for kv in "$@"; do case "$kv" in on=*) on=${kv#on=} ;; esac; done
  cur=$(data_state_now)
  if [ "$on" = "1" ]; then
    [ "$cur" = "1" ] && { printf '{"ok":1,"msg":"移动数据已经是开启状态"}\n'; return; }
    svc data enable >/dev/null 2>&1; sleep 1
    [ "$(data_state_now)" = "1" ] && printf '{"ok":1,"msg":"移动数据已开启"}\n' || printf '{"ok":0,"msg":"移动数据开启失败"}\n'
  else
    [ "$cur" = "0" ] && { printf '{"ok":1,"msg":"移动数据已经是关闭状态"}\n'; return; }
    svc data disable >/dev/null 2>&1; sleep 1
    [ "$(data_state_now)" = "0" ] && printf '{"ok":1,"msg":"移动数据已关闭"}\n' || printf '{"ok":0,"msg":"移动数据关闭失败"}\n'
  fi
}

# ---- USB 网络共享开关 ----
cmd_usbtether() {
  on=""
  for kv in "$@"; do case "$kv" in on=*) on=${kv#on=} ;; esac; done
  if [ "$on" = "1" ]; then
    if usbt_tether_state; then printf '{"ok":1,"msg":"USB 网络共享已经是开启状态"}\n'; return; fi
    USB_ERR=""
    if usbt_tether_apply 1; then
      log "USB 网络共享 → 开"
      printf '{"ok":1,"msg":"USB 网络共享已开启（需数据线连接电脑）"}\n'
    else
      printf '{"ok":0,"msg":"开启失败：%s"}\n' "$(jstr "${USB_ERR:-未知错误}")"
    fi
  else
    if ! usbt_tether_state; then printf '{"ok":1,"msg":"USB 网络共享已经是关闭状态"}\n'; return; fi
    USB_ERR=""
    if usbt_tether_apply 0; then
      log "USB 网络共享 → 关"
      printf '{"ok":1,"msg":"USB 网络共享已关闭"}\n'
    else
      printf '{"ok":0,"msg":"关闭失败：%s"}\n' "$(jstr "${USB_ERR:-未知错误}")"
    fi
  fi
}

# ---- 蓝牙热点（PAN）开关 ----
cmd_bttether() {
  on=""
  for kv in "$@"; do
    case "$kv" in on=*) on=${kv#on=} ;; esac
  done
  if [ "$on" = "1" ]; then
    if bt_tether_state; then
      printf '{"ok":1,"msg":"蓝牙热点已经是开启状态"}\n'; return
    fi
    s=$(bt_state_now)
    if [ "$s" != "ON" ]; then
      bt_switch enable
      if ! bt_wait_state on; then
        printf '{"ok":0,"msg":"蓝牙未能开启，无法开启蓝牙热点"}\n'; return
      fi
    fi
    BT_ERR=""
    if bt_tether_apply 1; then
      log "蓝牙热点 → 开"
      printf '{"ok":1,"msg":"蓝牙热点已开启，其他设备可通过蓝牙共享本机网络"}\n'
    else
      log "蓝牙热点开启失败：$BT_ERR"
      printf '{"ok":0,"msg":"开启失败：%s"}\n' "$(jstr "${BT_ERR:-未知错误}")"
    fi
  else
    if ! bt_tether_state; then
      printf '{"ok":1,"msg":"蓝牙热点已经是关闭状态"}\n'; return
    fi
    BT_ERR=""
    if bt_tether_apply 0; then
      log "蓝牙热点 → 关"
      printf '{"ok":1,"msg":"蓝牙热点已关闭"}\n'
    else
      log "蓝牙热点关闭失败：$BT_ERR"
      printf '{"ok":0,"msg":"关闭失败：%s"}\n' "$(jstr "${BT_ERR:-未知错误}")"
    fi
  fi
}

cmd_btopen() {
  bt_open_settings
  printf '{"ok":1,"msg":"已打开系统热点设置"}\n'
}

# ================= 网络测速（异步任务 + 实时速率） =================
_sp_err() { printf '{"ok":0,"msg":"%s"}\n' "$(jstr "$1")"; }

_sp_state_write() {
  printf '%s\n' "$1" >"$DATA/sp.state.tmp" 2>/dev/null && mv "$DATA/sp.state.tmp" "$DATA/sp.state" 2>/dev/null
}

_sp_iface_for() {
  _if=$(ip route get "$1" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
  [ -n "$_if" ] || _if=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
  [ -n "$_if" ] || _if=$(active_iface 2>/dev/null)
  SP_IFACE="$_if"
}

_sp_if_read() {
  _f="/sys/class/net/${SP_IFACE:-wlan0}/statistics/$([ "$1" = "tx" ] && printf tx_bytes || printf rx_bytes)"
  _v=""
  read -r _v <"$_f" 2>/dev/null
  case "$_v" in ''|*[!0-9]*) _v=0 ;; esac
  printf '%s' "$_v"
}

_sp_emit_running() {
  _sp_now=$(date '+%F %T')
  _sp_json=$(printf '{"ok":1,"state":"running","mode":"%s","stage":"%s","progress":%s,"speed":%s,"dl":%s,"ul":%s,"lat":%s,"jitter":%s,"ttfb":%s,"dns":%s,"tcp":%s,"tls":%s,"node":"%s","peer":"%s","url":"%s","ts":"%s"}' \
    "$SP_MODE" "$1" "$2" "${3:-0}" "$SP_DL" "$SP_UL" "$SP_LAT" "$SP_JIT" "$SP_TTFB" "$SP_DNS" "$SP_TCP" "$SP_TLS" "$(jstr "$SP_NODE_NAME")" "$(jstr "$SP_PEER")" "$(jstr "$SP_URL")" "$_sp_now")
  _sp_state_write "$_sp_json"
}

_sp_emit_done() {
  _sp_now=$(date '+%F %T')
  _sp_json=$(printf '{"ok":1,"state":"done","mode":"%s","progress":100,"speed":0,"dl":%s,"ul":%s,"lat":%s,"jitter":%s,"ttfb":%s,"dns":%s,"tcp":%s,"tls":%s,"node":"%s","peer":"%s","url":"%s","ts":"%s"}' \
    "$SP_MODE" "$SP_DL" "$SP_UL" "$SP_LAT" "$SP_JIT" "$SP_TTFB" "$SP_DNS" "$SP_TCP" "$SP_TLS" "$(jstr "$SP_NODE_NAME")" "$(jstr "$SP_PEER")" "$(jstr "$SP_URL")" "$_sp_now")
  _sp_state_write "$_sp_json"
}

_sp_emit_error() {
  _sp_now=$(date '+%F %T')
  _sp_json=$(printf '{"ok":0,"state":"error","mode":"%s","msg":"%s","ts":"%s"}' "$SP_MODE" "$(jstr "$1")" "$_sp_now")
  _sp_state_write "$_sp_json"
}

# 在后台测速进程运行期间，每 0.35s 采样网卡字节数换算实时 bytes/s 并写入状态文件
_sp_watch_speed() {
  _wp=$1; _wdir=$2; _wstage=$3; _wbase=$4; _wspan=$5; _wdur=$6
  _bprev=$(_sp_if_read "$_wdir"); _bprev=${_bprev:-0}
  _tprev=""; _dummy=""; read -r _tprev _dummy </proc/uptime 2>/dev/null; [ -n "$_tprev" ] || _tprev=0
  _wel=0
  while kill -0 "$_wp" 2>/dev/null; do
    sleep 0.35
    kill -0 "$_wp" 2>/dev/null || break
    _bcur=$(_sp_if_read "$_wdir"); _bcur=${_bcur:-0}
    _tcur=""; read -r _tcur _dummy </proc/uptime 2>/dev/null; [ -n "$_tcur" ] || _tcur=$_tprev
    _spd=$(awk -v d="$((_bcur - _bprev))" -v a="$_tprev" -v b="$_tcur" 'BEGIN{dt=b-a; if(dt<=0) dt=0.35; v=d/dt; if(v<0) v=0; printf "%.0f", v}')
    _prog=$(awk -v base="$_wbase" -v span="$_wspan" -v el="$_wel" -v dur="$_wdur" 'BEGIN{p=base+span*(el/dur); if(p>base+span) p=base+span; printf "%.0f", p}')
    _sp_emit_running "$_wstage" "$_prog" "$_spd"
    _bprev=$_bcur; _tprev=$_tcur
    _wel=$(awk -v e="$_wel" 'BEGIN{printf "%.2f", e+0.35}')
  done
}

_sp_mirror_def() {
  case "$1" in
    huawei) SP_MIRROR_NAME="华为云镜像"; SP_MIRROR_URL="https://mirrors.huaweicloud.com/ubuntu/ls-lR.gz" ;;
    tencent) SP_MIRROR_NAME="腾讯云镜像"; SP_MIRROR_URL="https://mirrors.cloud.tencent.com/ubuntu/ls-lR.gz" ;;
    tuna) SP_MIRROR_NAME="清华 TUNA 镜像"; SP_MIRROR_URL="https://mirrors.tuna.tsinghua.edu.cn/ubuntu/ls-lR.gz" ;;
    aliyun) SP_MIRROR_NAME="阿里云镜像"; SP_MIRROR_URL="https://mirrors.aliyun.com/ubuntu/ls-lR.gz" ;;
    *) return 1 ;;
  esac
}

_sp_mirror_pick_auto() {
  _best=""; _bests=""
  for _mid in huawei tencent tuna; do
    _sp_mirror_def "$_mid" || continue
    _res=$(curl -sS -L -r 0-524287 --connect-timeout 2 --max-time 2 -o /dev/null -w '%{http_code} %{speed_download}' "$SP_MIRROR_URL" 2>/dev/null)
    _code=$(printf '%s' "$_res" | awk '{print $1}')
    _spd=$(printf '%s' "$_res" | awk '{print $2}')
    case "$_code" in 200|206) ;; *) continue ;; esac
    if [ -n "$_spd" ] && awk -v s="$_spd" 'BEGIN{exit !(s>0)}'; then
      if [ -z "$_bests" ] || awk -v s="$_spd" -v b="$_bests" 'BEGIN{exit !(s>b)}'; then
        _best=$_mid; _bests=$_spd
      fi
    fi
  done
  [ -n "$_best" ] || return 1
  SP_NODE=$_best
  _sp_mirror_def "$_best" || return 1
}

_sp_pub_latency() {
  _sp_lat=""; _i=0
  while [ "$_i" -lt 3 ]; do
    if [ "$SP_NODE" = cloudflare ]; then
      _w=$(curl -sS -o /dev/null --connect-timeout 2 --max-time 4 -w '%{time_namelookup} %{time_connect}' 'https://speed.cloudflare.com/cdn-cgi/trace' 2>/dev/null)
      _rc=$?
    else
      _w=$(curl -sS -L -r 0-0 --connect-timeout 2 --max-time 4 -o /dev/null -w '%{http_code} %{time_namelookup} %{time_connect}' "$SP_MIRROR_URL" 2>/dev/null)
      _rc=$?
      _wc=$(printf '%s' "$_w" | awk '{print $1}')
      case "$_wc" in 200|206) ;; *) _rc=1 ;; esac
      _w=$(printf '%s' "$_w" | awk '{print $2, $3}')
    fi
    _c=$(printf '%s' "$_w" | awk '{ if (NF>=2) { v=($2-$1)*1000; if (v<0) v=0; printf "%.0f", v } }')
    if [ "$_rc" = "0" ] && [ -n "$_c" ]; then
      _sp_lat="$_sp_lat $_c"
    elif [ "$_i" = "0" ]; then
      return 1
    fi
    _i=$((_i + 1))
  done
  [ -n "$_sp_lat" ] || return 1
  _lj=$(awk -v s="$_sp_lat" 'BEGIN{n=split(s,a," "); sum=0; for(i=1;i<=n;i++) sum+=a[i]; avg=sum/n; jit=0; if(n>1){for(i=2;i<=n;i++){d=a[i]-a[i-1]; if(d<0)d=-d; jit+=d}; jit/=n-1} printf "%.1f %.1f", avg, jit}')
  SP_LAT=${_lj%% *}; SP_JIT=${_lj#* }
  return 0
}

_sp_worker_public() {
  SP_UL=0
  if [ "$SP_NODE" = auto ]; then
    _sp_emit_running latency 3 0
    if ! _sp_mirror_pick_auto; then _sp_emit_error "国内测速节点都连不上，请检查联网或换节点"; return 1; fi
    SP_NODE_NAME="国内优选 · ${SP_MIRROR_NAME}"
  elif [ "$SP_NODE" = cloudflare ]; then
    SP_NODE_NAME="Cloudflare 公共节点"
  else
    if ! _sp_mirror_def "$SP_NODE"; then _sp_emit_error "测速节点无效"; return 1; fi
    SP_NODE_NAME="${SP_MIRROR_NAME}"
  fi
  _sp_emit_running latency 6 0
  if ! _sp_pub_latency; then _sp_emit_error "连接测速节点失败（${SP_NODE_NAME}）"; return 1; fi
  _sp_emit_running latency 15 0
  _sp_iface_for 1.1.1.1
  _sp_emit_running download 20 0

  if [ "$SP_NODE" = cloudflare ]; then
    _dlurl='https://speed.cloudflare.com/__down?bytes=50000000'
  else
    _dlurl="$SP_MIRROR_URL"
  fi
  if [ "$SP_NODE" = cloudflare ]; then
    curl -sS -L --connect-timeout 3 --max-time 6 -o /dev/null -w '%{speed_download} %{size_download} %{http_code}' "$_dlurl" >"$SP_TMP.out" 2>"$SP_TMP.err" &
  else
    curl -sS -L -r 0-31457279 --connect-timeout 3 --max-time 6 -o /dev/null -w '%{speed_download} %{size_download} %{http_code}' "$_dlurl" >"$SP_TMP.out" 2>"$SP_TMP.err" &
  fi
  _cpid=$!
  _sp_watch_speed "$_cpid" rx download 20 45 5.5
  wait "$_cpid"; _rc=$?
  _dw=$(cat "$SP_TMP.out" 2>/dev/null)
  _dl=$(printf '%s' "$_dw" | awk '{ if (NF>=3 && ($3=="200"||$3=="206") && $2+0>10000) printf "%.1f", $1*8/1000000 }')
  if [ -z "$_dl" ]; then
    _code=$(printf '%s' "$_dw" | awk '{print $3}')
    _ec=$(tr '\n' ' ' <"$SP_TMP.err" 2>/dev/null | cut -c1-100)
    _sp_emit_error "下载测速失败${_code:+（HTTP $_code）}${_ec:+：$_ec}"; return 1
  fi
  SP_DL=$_dl
  if [ "$SP_NODE" != cloudflare ]; then
    SP_UL=-1
    _sp_emit_running download 65 0
    _sp_emit_done
    return 0
  fi
  _sp_emit_running upload 68 0
  _mb=2
  awk -v d="$SP_DL" 'BEGIN{exit !(d+0>=20)}' && _mb=16
  dd if=/dev/zero of="$SP_TMP.up" bs=1048576 count="$_mb" 2>/dev/null
  curl -sS --connect-timeout 3 --max-time 8 -H 'Expect:' -o /dev/null -w '%{speed_upload} %{size_upload} %{http_code}' -X POST --data-binary "@$SP_TMP.up" -H 'Content-Type: application/octet-stream' 'https://speed.cloudflare.com/__up' >"$SP_TMP.out" 2>"$SP_TMP.err" &
  _cpid=$!
  _sp_watch_speed "$_cpid" tx upload 68 27 7.5
  wait "$_cpid"; _rc=$?
  rm -f "$SP_TMP.up" 2>/dev/null
  _uw=$(cat "$SP_TMP.out" 2>/dev/null)
  _ul=$(printf '%s' "$_uw" | awk '{ if (NF>=3 && $2+0>262144 && ($3=="200"||$3=="100"||$3=="000")) printf "%.1f", $1*8/1000000 }')
  [ -n "$_ul" ] || _ul=0.0
  SP_UL=$_ul
  _sp_emit_done
  return 0
}

_sp_worker_domain() {
  _t="$SP_TARGET"
  [ -n "$_t" ] || { _sp_emit_error "请输入域名或 URL"; return 1; }
  if printf '%s' "$_t" | grep -q '[[:space:]]'; then _sp_emit_error "域名或 URL 不能包含空格"; return 1; fi
  [ "${#_t}" -le 512 ] || { _sp_emit_error "域名或 URL 过长"; return 1; }
  if ! command -v curl >/dev/null 2>&1; then _sp_emit_error "缺少 curl，无法测速"; return 1; fi
  case "$_t" in
    http://*|https://*) SP_URL="$_t" ;;
    *) SP_URL="https://$_t" ;;
  esac
  _sp_iface_for 1.1.1.1
  _sp_emit_running download 6 0
  curl -sS -L -r 0-31457279 --connect-timeout 3 --max-time 6 -o /dev/null \
    -w '%{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total} %{size_download} %{speed_download} %{http_code}' \
    "$SP_URL" >"$SP_TMP.out" 2>"$SP_TMP.err" &
  _cpid=$!
  _sp_watch_speed "$_cpid" rx download 10 80 7
  wait "$_cpid"; _rc=$?
  _we=$(cat "$SP_TMP.out" 2>/dev/null)
  _ec=$(tr '\n' ' ' <"$SP_TMP.err" 2>/dev/null | cut -c1-140)
  _sp_res=$(printf '%s' "$_we" | awk '{
    if (NF<8) { print "0 0 0 0 0 000"; exit }
    dns=$1*1000; tcp=($2-$1)*1000; tls=($3>0)?($3-$2)*1000:0; ttfb=$4*1000; dl=$7*8/1000000; code=$8;
    if (tcp<0) tcp=0; if (tls<0) tls=0; if (dl<0) dl=0;
    printf "%.0f %.0f %.0f %.0f %.1f %s", dns, tcp, tls, ttfb, dl, code
  }')
  SP_DNS=0; SP_TCP=0; SP_TLS=0; SP_TTFB=0; SP_DL=0; _code=000
  set -- $_sp_res
  SP_DNS=${1:-0}; SP_TCP=${2:-0}; SP_TLS=${3:-0}; SP_TTFB=${4:-0}; SP_DL=${5:-0}; _code=${6:-000}
  case "$_code" in
    2*|3*) ;;
    *) _sp_emit_error "访问失败（HTTP ${_code:-?}）${_ec:+：$_ec}"; return 1 ;;
  esac
  SP_UL=0
  _sp_emit_done
  return 0
}

_sp_worker_lan() {
  _t="$SP_TARGET"
  [ -n "$_t" ] || { _sp_emit_error "请输入局域网对端地址"; return 1; }
  case "$_t" in *[!A-Za-z0-9._:-]*) _sp_emit_error "地址格式无效（支持 IP/主机名，可带 :端口）"; return 1 ;; esac
  case "$_t" in
    *:*:*) _sp_emit_error "暂不支持 IPv6，请填 IPv4 或主机名"; return 1 ;;
    *:*) _host=${_t%:*}; _port=${_t##*:} ;;
    *) _host=$_t; _port=5201 ;;
  esac
  case "$_host" in ''|-*) _sp_emit_error "对端地址无效"; return 1 ;; esac
  case "$_port" in ''|*[!0-9]*) _sp_emit_error "端口必须是数字"; return 1 ;; esac
  [ "$_port" -ge 1 ] && [ "$_port" -le 65535 ] || { _sp_emit_error "端口范围 1~65535"; return 1; }
  if ! command -v iperf3 >/dev/null 2>&1; then _sp_emit_error "缺少 iperf3，无法局域网测速"; return 1; fi
  SP_PEER="$_host:$_port"
  _sp_iface_for "$_host"
  _sp_emit_running latency 4 0
  _pj=$(ping -c 3 -W 1 "$_host" 2>/dev/null | awk -F'=' '/min\/avg|round-trip/ { split($2,a,"/"); gsub(/ /,"",a[2]); gsub(/ ms/,"",a[4]); if (a[2]!="") print a[2], a[4]; exit }')
  if [ -n "$_pj" ]; then set -- $_pj; SP_LAT=${1:-0.0}; SP_JIT=${2:-0.0}; fi
  _sp_emit_running download 16 0
  _to=""
  command -v timeout >/dev/null 2>&1 && _to="timeout 12"
  # shellcheck disable=SC2086
  $_to iperf3 -c "$_host" -p "$_port" -t 3 -R -J >"$SP_TMP.out" 2>"$SP_TMP.err" &
  _cpid=$!
  _sp_watch_speed "$_cpid" rx download 18 37 3.2
  wait "$_cpid"
  _dlraw=$(awk '/"sum_received":/{w=1} w && /"bits_per_second":/{ sub(/.*"bits_per_second":[ \t]*/,""); sub(/[,}].*/,""); print; exit }' "$SP_TMP.out" 2>/dev/null)
  if [ -z "$_dlraw" ]; then
    _ec=$(tr '\n' ' ' <"$SP_TMP.err" 2>/dev/null | cut -c1-120)
    _sp_emit_error "连不上对端测速服务（确认对方已运行 iperf3 -s）${_ec:+：$_ec}"; return 1
  fi
  SP_DL=$(awk -v b="$_dlraw" 'BEGIN{printf "%.1f", b/1000000}')
  _sp_emit_running download 55 0
  sleep 0.4
  _sp_emit_running upload 60 0
  # shellcheck disable=SC2086
  $_to iperf3 -c "$_host" -p "$_port" -t 3 -J >"$SP_TMP.out" 2>"$SP_TMP.err" &
  _cpid=$!
  _sp_watch_speed "$_cpid" tx upload 62 33 3.2
  wait "$_cpid"
  _ulraw=$(awk '/"sum_sent":/{w=1} w && /"bits_per_second":/{ sub(/.*"bits_per_second":[ \t]*/,""); sub(/[,}].*/,""); print; exit }' "$SP_TMP.out" 2>/dev/null)
  if [ -n "$_ulraw" ]; then SP_UL=$(awk -v b="$_ulraw" 'BEGIN{printf "%.1f", b/1000000}'); else SP_UL=0.0; fi
  _sp_emit_done
  return 0
}

cmd_speedtest_worker() {
  SP_MODE=public; SP_NODE=auto; SP_TARGET_HEX=""; SP_TARGET=""
  [ -f "$DATA/sp.job" ] && . "$DATA/sp.job"
  SP_NODE_NAME=""; SP_URL=""; SP_PEER=""; SP_IFACE=""
  SP_LAT=0; SP_JIT=0; SP_DL=0; SP_UL=0; SP_TTFB=0; SP_DNS=0; SP_TCP=0; SP_TLS=0
  echo $$ >"$DATA/sp.pid" 2>/dev/null
  SP_TMP=""
  if [ -d /data/local/tmp ] && [ -w /data/local/tmp ]; then SP_TMP="/data/local/tmp/.nf_sp.$$"; elif [ -d /tmp ] && [ -w /tmp ]; then SP_TMP="/tmp/.nf_sp.$$"; else SP_TMP="$DATA/.nf_sp.$$"; fi
  if [ -n "$SP_TARGET_HEX" ]; then
    case "$SP_TARGET_HEX" in *[!0-9a-fA-F]*) _sp_emit_error "输入格式无效（非十六进制）"; return 1 ;; esac
    SP_TARGET=$(printf '%s' "$SP_TARGET_HEX" | xxd -r -p 2>/dev/null | tr -d '\r\n')
  fi
  case "$SP_MODE" in
    public) _sp_worker_public ;;
    domain) _sp_worker_domain ;;
    lan) _sp_worker_lan ;;
    *) _sp_emit_error "测速模式无效" ;;
  esac
  _rc=$?
  rm -f "$SP_TMP.out" "$SP_TMP.err" "$SP_TMP.up" "$DATA/sp.job" 2>/dev/null
  return $_rc
}

cmd_speedtest_start() {
  _sp_mode=""; _sp_hex=""; _sp_node="auto"
  for kv in "$@"; do
    case "$kv" in
      mode=*) _sp_mode=${kv#mode=} ;;
      target=*) _sp_hex=${kv#target=} ;;
      node=*) _sp_node=${kv#node=} ;;
    esac
  done
  case "$_sp_mode" in public|lan|domain) ;; *) _sp_err "测速模式无效"; return 1 ;; esac
  case "$_sp_node" in ''|auto|huawei|tencent|tuna|aliyun|cloudflare) [ -n "$_sp_node" ] || _sp_node=auto ;; *) _sp_err "测速节点无效"; return 1 ;; esac
  if [ -n "$_sp_hex" ]; then
    case "$_sp_hex" in *[!0-9a-fA-F]*) _sp_err "输入格式无效（非十六进制）"; return 1 ;; esac
    [ "${#_sp_hex}" -le 2048 ] || { _sp_err "输入过长"; return 1; }
  fi
  # 停掉上一次未结束的测速进程（忽略其状态）
  cmd_speedtest_stop >/dev/null 2>&1
  printf "SP_MODE='%s'\nSP_NODE='%s'\nSP_TARGET_HEX='%s'\n" "$_sp_mode" "$_sp_node" "$_sp_hex" >"$DATA/sp.job" 2>/dev/null
  rm -f "$DATA/sp.pid" 2>/dev/null
  _sp_state_write "$(printf '{"ok":1,"state":"running","mode":"%s","stage":"starting","progress":1,"speed":0,"dl":0,"ul":0,"lat":0,"jitter":0,"ttfb":0,"dns":0,"tcp":0,"tls":0,"node":"","peer":"","url":"","ts":"%s"}' "$_sp_mode" "$(date '+%F %T')")"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$MODDIR/ctl.sh" speedtest_worker >/dev/null 2>&1 </dev/null &
  else
    sh "$MODDIR/ctl.sh" speedtest_worker >/dev/null 2>&1 </dev/null &
  fi
  # 等 worker 写好自己的 pid（最多 0.3s），避免 setsid 分包后取到父进程 pid
  _i=0
  while [ "$_i" -lt 6 ]; do
    [ -s "$DATA/sp.pid" ] && break
    sleep 0.05
    _i=$((_i + 1))
  done
  printf '{"ok":1,"state":"running"}\n'
}

cmd_speedtest_stop() {
  _pid=""
  [ -f "$DATA/sp.pid" ] && read -r _pid <"$DATA/sp.pid" 2>/dev/null
  case "$_pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$_pid" 2>/dev/null; then
        kill -TERM -"$_pid" 2>/dev/null || kill -TERM "$_pid" 2>/dev/null
        sleep 0.2
        kill -KILL -"$_pid" 2>/dev/null || kill -KILL "$_pid" 2>/dev/null
      fi
      ;;
  esac
  rm -f "$DATA/sp.pid" "$DATA/sp.job" 2>/dev/null
  _sp_state_write '{"ok":0,"state":"aborted","msg":"已停止测速"}'
  printf '{"ok":1,"msg":"已停止测速"}\n'
}

cmd_speedtest_poll() {
  if [ ! -f "$DATA/sp.state" ]; then printf '{"ok":0,"state":"idle","msg":"没有测速记录"}\n'; return; fi
  _st=$(cat "$DATA/sp.state" 2>/dev/null)
  [ -n "$_st" ] || { printf '{"ok":0,"state":"idle","msg":"没有测速记录"}\n'; return; }
  case "$_st" in
    *'"state":"running"'*)
      _pid=""
      [ -f "$DATA/sp.pid" ] && read -r _pid <"$DATA/sp.pid" 2>/dev/null
      _alive=0
      case "$_pid" in
        ''|*[!0-9]*) _alive=2 ;;
        *) if kill -0 "$_pid" 2>/dev/null; then _alive=1; fi ;;
      esac
      if [ "$_alive" = "1" ]; then
        :
      elif [ "$_alive" = "2" ] && [ -f "$DATA/sp.job" ]; then
        : # worker 刚启动，pid 尚未写入
      else
        _st='{"ok":0,"state":"error","msg":"测速进程已退出"}'
        _sp_state_write "$_st"
      fi
      ;;
  esac
  printf '%s\n' "$_st"
}

case "$1" in
  status) shift; case " $* " in *" lite=1 "*) cmd_status 1 ;; *) cmd_status 0 ;; esac ;;
  set) shift; cmd_set "$@" ;;
  apply) cmd_apply ;;
  doctor) cmd_doctor ;;
  log) shift; cmd_log "${1:-30}" ;;
  stopweb) cmd_stopweb ;;
  restart) cmd_restart ;;
  hsapply) shift; cmd_hsapply "${1:-0}" ;;
  hsrestore) cmd_hsrestore ;;
  hsinfo) hs_info ;;
  adbport) shift; cmd_adbport "$@" ;;
  btpower) shift; cmd_btpower "$@" ;;
  bttether) shift; cmd_bttether "$@" ;;
  usbtether) shift; cmd_usbtether "$@" ;;
  wifi) shift; cmd_wifi_switch "$@" ;;
  data) shift; cmd_data_switch "$@" ;;
  btopen) cmd_btopen ;;
  speedtest_start) shift; cmd_speedtest_start "$@" ;;
  speedtest_poll) cmd_speedtest_poll ;;
  speedtest_stop) cmd_speedtest_stop ;;
  speedtest_worker) cmd_speedtest_worker ;;
  *) printf '{"ok":0,"msg":"未知命令"}\n' ;;
esac
