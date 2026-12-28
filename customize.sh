#!/system/bin/sh
SKIPUNZIP=0

PERSIST=/data/adb/battery_charge_helper
CONF=$PERSIST/settings.conf
STATE=$PERSIST/state

ui_print "****************************************"
ui_print "  电池充电助手 v1.0.7-平滑开关与精准容量估算"
ui_print "  author: HXP & Gemini"
ui_print "****************************************"

DEV=$(getprop ro.product.device 2>/dev/null)
API=$(getprop ro.build.version.sdk 2>/dev/null)
ui_print "- 设备代号: ${DEV:-unknown} (API ${API:-unknown})"

for _old_id in battery_tune_mc mi_charge_guard; do
  if [ -d "/data/adb/modules/$_old_id" ] && [ ! -f "/data/adb/modules/$_old_id/disable" ] && [ ! -f "/data/adb/modules/$_old_id/remove" ]; then
    ui_print "! 检测到旧模块 $_old_id 仍处于启用状态"
    ui_print "! 建议停用或卸载旧模块，避免后台同时控制充电"
  fi
done

mkdir -p "$PERSIST" "$STATE" 2>/dev/null
chmod 0755 "$PERSIST" "$STATE" 2>/dev/null

if [ ! -s "$CONF" ]; then
  cp -f "$MODPATH/config/default.conf" "$CONF" 2>/dev/null
  chmod 0644 "$CONF" 2>/dev/null
  ui_print "- 已初始化默认配置"
else
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      ''|'#'*) continue ;;
      *=*)
        _k=${_line%%=*}
        if ! grep -q "^${_k}=" "$CONF" 2>/dev/null; then
          printf '%s\n' "$_line" >> "$CONF"
        fi
        ;;
    esac
  done < "$MODPATH/config/default.conf"
  chmod 0644 "$CONF" 2>/dev/null
  ui_print "- 已保留现有用户配置"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm_recursive "$MODPATH/bin" 0 0 0755 0755

for _req in "$MODPATH/bin/lib_common.sh" "$MODPATH/bin/daemon.sh" "$MODPATH/bin/ctl.sh" "$MODPATH/webroot/index.html"; do
  if [ ! -f "$_req" ]; then
    abort "! 关键文件缺失: $_req"
  fi
done

ui_print "- 安装完成，不修改系统分区，重启后生效。"
