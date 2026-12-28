#!/system/bin/sh
MODDIR=${0%/*}
[ -f "$MODDIR/bin/lib_common.sh" ] || exit 0
. "$MODDIR/bin/lib_common.sh"

ensure_dirs
cfg_ensure

_i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_i" -lt 90 ]; do
  sleep 2
  _i=$((_i + 1))
done

bch_log "[启动] 系统启动完成（设备 ${DEV_CODE}，等待 $((_i * 2)) 秒），开始初始化电池充电助手"

# 启动不变量：开机必须强制清理可能遗留的停充锁与旧平滑状态
rm -f "$STATE/temp_stopped" "$STATE/soc_stopped" "$STATE/module_suspended" \
      "$STATE/applied_w" "$STATE/applied_ma" "$STATE/apply_fail_cnt" \
      "$STATE/apply_backoff" "$STATE/last_write_ts" "$STATE/resume_cooldown_until" \
      "$STATE/therm_trim_w" "$STATE/smooth_w" "$STATE/pps_bcast_key" \
      "$STATE/therm_relaxed" "$STATE/orig_sconfig" 2>/dev/null
chg_suspend_set 0 "boot_reset" >/dev/null 2>&1 || true
chg_clear_limits >/dev/null 2>&1 || true

if [ "$(cfg_get unlock_enable 1)" = "1" ]; then
  sh "$MODDIR/bin/baa_guard.sh" ensure >/dev/null 2>&1 || true
  sh "$MODDIR/bin/fv_guard.sh" start >/dev/null 2>&1 || true
else
  sh "$MODDIR/bin/fv_guard.sh" stop >/dev/null 2>&1 || true
  sh "$MODDIR/bin/baa_guard.sh" umount >/dev/null 2>&1 || true
fi

if [ "$(cfg_get freepps_enable 1)" = "1" ]; then
  sh "$MODDIR/bin/pps_guard.sh" on >/dev/null 2>&1 || true
else
  sh "$MODDIR/bin/pps_guard.sh" off >/dev/null 2>&1 || true
fi

pss_state >/dev/null 2>&1 || true
sh "$MODDIR/bin/daemon.sh" start >/dev/null 2>&1 || true

bch_log "[启动] 初始化完成，电池充电助手已就绪"
exit 0
