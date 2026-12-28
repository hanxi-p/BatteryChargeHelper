#!/system/bin/sh
MODDIR=${0%/*}
PERSIST=/data/adb/battery_charge_helper
STATE=$PERSIST/state
LOG=/data/local/tmp/battery_charge_helper.log
PSS=com.miui.securitycenter/com.miui.powercenter.provider.PowerSaveService

[ -f "$MODDIR/bin/lib_common.sh" ] && . "$MODDIR/bin/lib_common.sh"

[ -f "$MODDIR/bin/daemon.sh" ] && sh "$MODDIR/bin/daemon.sh" stop >/dev/null 2>&1 || true
[ -f "$MODDIR/bin/fv_guard.sh" ] && sh "$MODDIR/bin/fv_guard.sh" stop >/dev/null 2>&1 || true

for _pf in "$STATE/daemon.pid" "$STATE/fv_guard.pid" "$STATE/fv_inotify.pid"; do
  if [ -f "$_pf" ]; then
    _p=$(cat "$_pf" 2>/dev/null)
    case "$_p" in ''|*[!0-9]*) ;; *) kill -9 "$_p" 2>/dev/null || true ;; esac
  fi
done

service call vendor.xiaomi.hardware.micharge.IMiCharge/default 42 s16 0 >/dev/null 2>&1 || true
if [ -w /sys/class/xm_power/charger/charge_interface/input_suspend ]; then
  for _t in buck quick wl_buck; do
    echo "bch $_t 0" > /sys/class/xm_power/charger/charge_interface/input_suspend 2>/dev/null || true
  done
fi
if [ -w /sys/class/xm_power/charger/charge_interface/ichg_limit ]; then
  for _t in buck quick wl_buck; do
    echo "bch $_t 0" > /sys/class/xm_power/charger/charge_interface/ichg_limit 2>/dev/null || true
  done
fi
if [ -w /sys/class/xm_power/charger/charge_interface/iin_limit ]; then
  echo "bch buck 0" > /sys/class/xm_power/charger/charge_interface/iin_limit 2>/dev/null || true
fi
if [ -w /sys/class/xm_power/charger/charge_interface/power_limit ]; then
  for _t in buck quick wl_buck wl_quick; do
    echo "bch $_t 0" > /sys/class/xm_power/charger/charge_interface/power_limit 2>/dev/null || true
  done
fi
[ -w /sys/class/xm_power/charger/smart_charge/smart_ichg ] && echo 0 > /sys/class/xm_power/charger/smart_charge/smart_ichg 2>/dev/null || true

for _n in \
  /sys/class/qcom-battery/pd_verifed \
  /sys/class/xm_power/typec/strategy_pd_auth/verified \
  /sys/class/subpmic-battery/pd_verifed \
  /sys/class/Charging_Adapter/pd_adapter/usbpd_verifed; do
  [ -e "$_n" ] && echo 0 > "$_n" 2>/dev/null || true
done

if [ -f "$MODDIR/bin/baa_guard.sh" ]; then
  sh "$MODDIR/bin/baa_guard.sh" umount >/dev/null 2>&1 || true
  sh "$MODDIR/bin/baa_guard.sh" restore_cloud >/dev/null 2>&1 || true
fi
setprop ctl.restart batteryantiaging >/dev/null 2>&1 || true

if [ -f "$STATE/fv_default" ] && [ -w /sys/class/xm_power/charger/smart_charge/smart_fv ]; then
  _fvd=$(cat "$STATE/fv_default" 2>/dev/null)
  case "$_fvd" in ''|*[!0-9]*) ;; *) echo "$_fvd" > /sys/class/xm_power/charger/smart_charge/smart_fv 2>/dev/null || true ;; esac
fi

if [ "$(cat "$STATE/pss_disabled_by_bch" 2>/dev/null)" = "1" ]; then
  pm enable "$PSS" >/dev/null 2>&1 || true
fi

if [ -f "$STATE/therm_relaxed" ] && [ -w /sys/class/thermal/thermal_message/sconfig ]; then
  echo 0 > /sys/class/thermal/thermal_message/sconfig 2>/dev/null || true
fi

rm -rf "$STATE" "$PERSIST/baa_active.json" "$PERSIST/baa_active.json.tmp" "$LOG" "$LOG.old" /data/local/tmp/battery_charge_helper.* 2>/dev/null || true
exit 0
