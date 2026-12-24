#!/system/bin/sh
# customize.sh — 安装时执行（文件解压 + 默认 0644 之后）
# busybox httpd 执行 cgi-bin 下的 CGI 需要可执行位，脚本本身也一样。

chmod 0755 "$MODPATH/action.sh" "$MODPATH/service.sh" "$MODPATH/stop.sh" \
  "$MODPATH/watchdog.sh" "$MODPATH/uninstall.sh" "$MODPATH/daemon.sh" \
  "$MODPATH/ctl.sh" "$MODPATH/lib.sh" "$MODPATH/guard.sh" 2>/dev/null
chmod 0755 "$MODPATH/webroot/cgi-bin/api" 2>/dev/null
ui_print "- 脚本权限：0755"
ui_print "- NF网络工具箱：WLAN / WLAN热点 / 蓝牙 / 其它（底部导航 + 左上角抽屉）"
ui_print "- 无线 ADB 端口默认留空（不固定）；想固定时在 WLAN 页填 1024~65535 保存"
