#!/system/bin/sh
MODDIR=${0%/*}
[ -f "$MODDIR/bin/lib_common.sh" ] || exit 0
. "$MODDIR/bin/lib_common.sh"

ensure_dirs
cfg_ensure

for _ksud in /data/adb/ksud /data/adb/ksu/bin/ksud; do
  if [ -x "$_ksud" ]; then
    KSU_MODULE=battery_charge_helper "$_ksud" module config set manage.kernel_umount false >/dev/null 2>&1 || true
    break
  fi
done

if [ "$(cfg_get unlock_enable 1)" = "1" ]; then
  sh "$MODDIR/bin/baa_guard.sh" mount >/dev/null 2>&1 || true
fi

if [ "$(cfg_get cloud_guard_enable 1)" = "1" ]; then
  sh "$MODDIR/bin/baa_guard.sh" quarantine >/dev/null 2>&1 || true
fi

exit 0
