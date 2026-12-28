#!/system/bin/sh
# 去老化配置安全挂载与云控隔离

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)

if [ "${BCH_IN_PID1:-0}" != "1" ]; then
  case "$1" in
    mount|umount|ensure)
      for _ns in /system/bin/nsenter /system/xbin/nsenter /data/adb/ksu/bin/nsenter /data/adb/ap/bin/nsenter /data/adb/magisk/nsenter; do
        if [ -x "$_ns" ]; then
          exec "$_ns" -t 1 -m -- /system/bin/env BCH_IN_PID1=1 BCH_NS_USED=1 /system/bin/sh "$0" "$@"
        fi
      done
      for _bb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
        if [ -x "$_bb" ] && "$_bb" --list 2>/dev/null | grep -qx nsenter; then
          exec "$_bb" nsenter -t 1 -m -- /system/bin/env BCH_IN_PID1=1 BCH_NS_USED=1 /system/bin/sh "$0" "$@"
        fi
      done
      export BCH_IN_PID1=1
      export BCH_NS_USED=0
      ;;
  esac
fi

. "$MODDIR/bin/lib_common.sh"

QDIR=$STATE/cloud_quarantine
CLOUD_DIRS="/data/vendor/batteryantiaging/cloud_config /mnt/vendor/persist/charger/batteryantiaging/cloud_config"

pick_src() {
  if [ -s "$MODDIR/baa/${DEV_CODE}.json" ]; then
    printf '%s\n' "$MODDIR/baa/${DEV_CODE}.json"
  elif [ -s "$MODDIR/baa/generic_plain.json" ]; then
    printf '%s\n' "$MODDIR/baa/generic_plain.json"
  else
    printf '\n'
  fi
}

is_mounted() {
  baa_is_mounted
}

_set_baa_fail() {
  printf 'fail\n' > "$STATE/baa_state" 2>/dev/null
  printf '%s\n' "$1" > "$STATE/baa_fail_code" 2>/dev/null
  printf '%s\n' "$2" > "$STATE/baa_fail_detail" 2>/dev/null
}

_clear_baa_fail() {
  rm -f "$STATE/baa_fail_code" "$STATE/baa_fail_detail" 2>/dev/null
}

do_mount() {
  ensure_dirs
  _src=$(pick_src)
  if [ ! -f "$BAA_TGT" ]; then
    _clear_baa_fail
    printf 'no_target\n' > "$STATE/baa_state" 2>/dev/null
    bch_log "[电池解容·提示] 没有目标机型配置文件（${BAA_TGT}），已跳过挂载"
    return 2
  fi
  if [ -z "$_src" ] || [ ! -s "$_src" ]; then
    _set_baa_fail "mount_fail" "未找到模块内置配置"
    bch_log "[电池解容·失败] 未找到适配机型 ${DEV_CODE} 的去老化配置"
    return 1
  fi

  _ssz=$(wc -c < "$_src" 2>/dev/null)
  case "$_ssz" in ''|*[!0-9]*) _ssz=0 ;; esac
  if [ "$_ssz" -le 32 ]; then
    _set_baa_fail "mount_fail" "配置文件异常（${_ssz} 字节）"
    bch_log "[电池解容·失败] 配置文件异常（${_ssz} 字节），已取消挂载"
    return 1
  fi

  _run_src=$PERSIST/baa_active.json
  if ! cp -f "$_src" "$_run_src.tmp" 2>/dev/null || ! mv -f "$_run_src.tmp" "$_run_src" 2>/dev/null; then
    _set_baa_fail "perm_denied" "无法写入运行时配置目录"
    bch_log "[电池解容·失败] 无法写入 ${PERSIST}，请检查 Root 权限"
    return 1
  fi
  chmod 0644 "$_run_src" 2>/dev/null

  is_mounted && umount "$BAA_TGT" 2>/dev/null || true

  _orig_ctx=$(stat -c '%C' "$BAA_TGT" 2>/dev/null)
  _use_ctx=${_orig_ctx:-$BAA_LABEL}
  chcon "$_use_ctx" "$_run_src" 2>/dev/null || true

  _mnt_err=$(mount -o bind "$_run_src" "$BAA_TGT" 2>&1)
  _mnt_rc=$?
  if [ "$_mnt_rc" -eq 0 ]; then
    _hs=$(sha256sum "$_run_src" 2>/dev/null | awk '{print $1}')
    _ht=$(sha256sum "$BAA_TGT" 2>/dev/null | awk '{print $1}')
    if [ -n "$_hs" ] && [ "$_hs" = "$_ht" ]; then
      _clear_baa_fail
      printf 'active\n' > "$STATE/baa_state" 2>/dev/null
      bch_log "[电池解容] 去老化配置已挂载生效（机型 ${DEV_CODE}，目标 $(basename "$BAA_TGT")）"
      return 0
    fi
    umount "$BAA_TGT" 2>/dev/null || true
    _set_baa_fail "hash_mismatch" "挂载后校验不一致"
    bch_log "[电池解容·失败] 挂载后内容校验不一致，已自动撤销回滚"
    return 3
  fi

  _mnt_err_1l=$(printf '%s' "$_mnt_err" | tr '\r\n' '  ' | head -c 120)
  _fcode="mount_fail"
  _fdetail="${_mnt_err_1l:-退出码 $_mnt_rc}"
  case "$_mnt_err_1l" in
    *"Permission denied"*|*"Operation not permitted"*)
      _fcode="perm_denied"
      _fdetail="$_mnt_err_1l"
      ;;
    *"Read-only file system"*)
      _fcode="ro_fs"
      _fdetail="$_mnt_err_1l"
      ;;
    *)
      if [ "${BCH_NS_USED:-1}" != "1" ]; then
        _fcode="no_nsenter"
        _fdetail="${_mnt_err_1l:-缺少 nsenter}"
      fi
      ;;
  esac
  _set_baa_fail "$_fcode" "$_fdetail"
  bch_log "[电池解容·失败] 绑定挂载失败（原因：${_fdetail}）"
  return 4
}

do_umount() {
  _clear_baa_fail
  if is_mounted; then
    if umount "$BAA_TGT" 2>/dev/null; then
      printf 'inactive\n' > "$STATE/baa_state" 2>/dev/null
      bch_log "[电池解容] 已卸载去老化配置，恢复系统默认"
    else
      bch_log "[电池解容·失败] 卸载去老化配置失败，重启手机后将自动恢复"
    fi
  else
    printf 'inactive\n' > "$STATE/baa_state" 2>/dev/null
  fi
  return 0
}

do_quarantine() {
  ensure_dirs
  _moved=0
  for _d in $CLOUD_DIRS; do
    [ -d "$_d" ] || continue
    for _f in "$_d"/*; do
      [ -f "$_f" ] || continue
      mkdir -p "$QDIR" 2>/dev/null
      _base=$(basename "$_f")
      _tag=$(printf '%s' "$_d" | sed 's|/|_|g')
      _dst="$QDIR/${_tag}__${_base}"
      if mv -f "$_f" "$_dst" 2>/dev/null; then
        _moved=$((_moved + 1))
      elif cp -f "$_f" "$_dst" 2>/dev/null && rm -f "$_f" 2>/dev/null; then
        _moved=$((_moved + 1))
      fi
    done
  done
  [ "$_moved" -gt 0 ] && bch_log "[云控屏蔽] 已拦截并隔离 ${_moved} 个云端下发的电池老化配置"
  return 0
}

do_restore_cloud() {
  [ -d "$QDIR" ] || return 0
  _restored=0
  for _f in "$QDIR"/*; do
    [ -f "$_f" ] || continue
    _bn=$(basename "$_f")
    _orig_name=${_bn#*__}
    for _d in $CLOUD_DIRS; do
      _tag=$(printf '%s' "$_d" | sed 's|/|_|g')
      case "$_bn" in
        "${_tag}__"*)
          mkdir -p "$_d" 2>/dev/null
          mv -f "$_f" "$_d/$_orig_name" 2>/dev/null && _restored=$((_restored + 1))
          break
          ;;
      esac
    done
  done
  rmdir "$QDIR" 2>/dev/null || true
  [ "$_restored" -gt 0 ] && bch_log "[云控屏蔽] 已归还 ${_restored} 个此前隔离的云控文件"
  return 0
}

case "$1" in
  mount) do_mount ;;
  umount) do_umount ;;
  ensure)
    if is_mounted; then
      printf 'active\n' > "$STATE/baa_state" 2>/dev/null
    else
      do_mount
    fi
    ;;
  quarantine) do_quarantine ;;
  restore_cloud) do_restore_cloud ;;
  status)
    if is_mounted; then echo "active"; else echo "inactive"; fi
    ;;
  *)
    echo "用法: $0 mount|umount|ensure|quarantine|restore_cloud|status"
    exit 1
    ;;
esac
