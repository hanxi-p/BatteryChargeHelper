#!/system/bin/sh
# 原生公版 PD/PPS 解锁（保护原装 2717 充电器握手不被干扰）

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
. "$MODDIR/bin/lib_common.sh"

PPS_FORCED_FLAG=$STATE/pps_forced
PD_AUTH_DIR=/sys/class/xm_power/typec/strategy_pd_auth

_get_svid() {
  _sv=$(read_str "$PD_AUTH_DIR/adapter_svid" "")
  [ -n "$_sv" ] || _sv=$(read_str /sys/class/qcom-battery/adapter_svid "")
  printf '%s\n' "$_sv"
}

_get_real_type() {
  _rt=$(read_str "$CC/real_type" "")
  [ -n "$_rt" ] || _rt=$(read_str /sys/class/qcom-battery/real_type "")
  printf '%s\n' "$_rt"
}

_get_apdo_max() {
  _ap=$(read_num /sys/class/xm_power/typec/apdo_max 0)
  [ "$_ap" -le 0 ] 2>/dev/null && _ap=$(read_num /sys/class/qcom-battery/apdo_max 0)
  [ "$_ap" -le 0 ] 2>/dev/null && _ap=$(read_num "$CC/power_max" 0)
  case "$_ap" in ''|*[!0-9]*) _ap=0 ;; esac
  printf '%s\n' "$_ap"
}

_is_orig_mi_adapter() {
  case "$(_get_svid)" in
    *2717*) return 0 ;;
  esac
  return 1
}

_wait_auth_idle() {
  _wi=0
  while [ "$_wi" -lt 6 ]; do
    _vp=$(read_num "$PD_AUTH_DIR/verify_process" 0)
    [ "$_vp" != "1" ] && return 0
    sleep 0.2
    _wi=$((_wi + 1))
  done
  [ "$(read_num "$PD_AUTH_DIR/verify_process" 0)" != "1" ]
}

_is_3p_pps_candidate() {
  [ "$(read_num "$USB/online" 0)" = "1" ] || return 1
  _is_orig_mi_adapter && return 1
  _raw_t=$(_get_real_type)
  case "$_raw_t" in
    *PPS*|*pps*) return 0 ;;
  esac
  _ap_c=$(_get_apdo_max)
  [ "$_ap_c" -ge 18 ] 2>/dev/null && return 0
  return 1
}

_set_pd() {
  _val="$1"
  _ok=0
  for _n in "$PD_QCOM" "$PD_XM" "$PD_MTK" "$PD_SUBPMIC"; do
    [ -e "$_n" ] || continue
    _cur=$(read_num "$_n" -1)
    if [ "$_cur" != "$_val" ]; then
      chmod 0664 "$_n" 2>/dev/null || true
      echo "$_val" > "$_n" 2>/dev/null && _ok=1
    else
      _ok=1
    fi
  done
  [ "$_ok" = "1" ]
}

_pd_is_unlocked() {
  for _n in "$PD_QCOM" "$PD_XM" "$PD_MTK" "$PD_SUBPMIC"; do
    [ -e "$_n" ] || continue
    [ "$(read_num "$_n" 0)" = "1" ] && return 0
  done
  return 1
}

_broadcast_pps() {
  [ "$(cfg_get freepps_enable 1)" = "1" ] || return 0
  [ "$(read_num "$USB/online" 0)" = "1" ] || return 0
  _pd_is_unlocked || return 0
  command -v am >/dev/null 2>&1 || return 0

  _bp_raw=$(_get_real_type)
  case "$_bp_raw" in
    *PPS*|*pps*) ;;
    *) return 0 ;;
  esac

  _apdo=$(_get_apdo_max)
  [ "$_apdo" -ge 18 ] || return 0

  if _is_orig_mi_adapter; then
    # 私有头仅在 90W 档统一映射为 100W MAX，67W/120W 保持原生
    if [ "$_apdo" -lt 90 ] || [ "$_apdo" -ge 100 ]; then
      return 0
    fi
  fi

  _bcast_w="$_apdo"
  if [ "$_bcast_w" -ge 90 ] && [ "$_bcast_w" -lt 100 ]; then
    _bcast_w=100
  fi

  if [ "$_apdo" -ge 50 ]; then
    _qt=4
  elif [ "$_apdo" -ge 30 ]; then
    _qt=3
  else
    _qt=2
  fi

  _key="${_bcast_w}_${_qt}"
  _last=$(read_str "$STATE/pps_bcast_key" "")
  [ "$_last" = "$_key" ] && return 0

  # 若系统已发出同档位（如原生 90W 的 type=4），先发一次降档过渡避免 SystemUI 去重丢弃
  _cur_qt=$(read_num "$CC/quick_charge_type" 0)
  if [ "$_cur_qt" = "$_qt" ]; then
    /system/bin/am broadcast \
      -a miui.intent.action.ACTION_QUICK_CHARGE_TYPE \
      --ei miui.intent.extra.quick_charge_type 2 \
      --ei miui.intent.extra.POWER_MAX "$_bcast_w" \
      --ei miui.intent.extra.PD_VERIFIED 1 \
      --ei miui.intent.extra.CAR_CHARGE 0 >/dev/null 2>&1 || true
    sleep 0.15
  fi

  /system/bin/am broadcast \
    -a miui.intent.action.ACTION_QUICK_CHARGE_TYPE \
    --ei miui.intent.extra.quick_charge_type "$_qt" \
    --ei miui.intent.extra.POWER_MAX "$_bcast_w" \
    --ei miui.intent.extra.PD_VERIFIED 1 \
    --ei miui.intent.extra.CAR_CHARGE 0 >/dev/null 2>&1 || return 0

  if [ "$_qt" -ge 3 ]; then
    _dec=$(read_num /sys/class/qcom-battery/soc_decimal 0)
    case "$_dec" in ''|*[!0-9]*) _dec=0 ;; esac
    [ "$_dec" -lt 0 ] && _dec=0
    [ "$_dec" -gt 99 ] && _dec=99
    _rate=$(read_num /sys/class/qcom-battery/soc_decimal_rate 10)
    case "$_rate" in ''|*[!0-9]*) _rate=10 ;; esac
    [ "$_rate" -lt 1 ] && _rate=10
    /system/bin/am broadcast -p com.android.systemui \
      -a miui.intent.action.ACTION_SOC_DECIMAL \
      --ei miui.intent.extra.soc_decimal "$_dec" \
      --ei miui.intent.extra.soc_decimal_rate "$_rate" >/dev/null 2>&1 || true
  fi

  printf '%s\n' "$_key" > "$STATE/pps_bcast_key" 2>/dev/null
  bch_log "[公版PPS] 已为 PPS 充电头（协商 ${_apdo}W，显示 ${_bcast_w}W MAX）触发快充金标动画"
}

_unlock_3p_if_needed() {
  [ "$(cfg_get freepps_enable 1)" = "1" ] || return 0
  [ "$(read_num "$USB/online" 0)" = "1" ] || return 0
  _wait_auth_idle || return 0
  if _is_orig_mi_adapter; then
    _broadcast_pps
    return 0
  fi
  if _is_3p_pps_candidate; then
    if _set_pd 1; then
      ensure_dirs
      printf '1\n' > "$PPS_FORCED_FLAG" 2>/dev/null || true
    fi
    _broadcast_pps
  fi
}

_do_unplug() {
  rm -f "$STATE/pps_bcast_key" 2>/dev/null
  if [ -f "$PPS_FORCED_FLAG" ]; then
    _set_pd 0 >/dev/null 2>&1 || true
    rm -f "$PPS_FORCED_FLAG" 2>/dev/null
  fi
}

_keep_pd() {
  [ "$(cfg_get freepps_enable 1)" = "1" ] || return 0
  [ "$(read_num "$USB/online" 0)" = "1" ] || return 0
  if _is_orig_mi_adapter; then
    _broadcast_pps
    return 0
  fi
  [ "$(read_num "$PD_AUTH_DIR/verify_process" 0)" = "1" ] && return 0
  if _is_3p_pps_candidate; then
    _wrote=0
    for _n in "$PD_QCOM" "$PD_XM" "$PD_MTK" "$PD_SUBPMIC"; do
      [ -e "$_n" ] || continue
      if [ "$(read_num "$_n" -1)" != "1" ]; then
        chmod 0664 "$_n" 2>/dev/null || true
        echo 1 > "$_n" 2>/dev/null && _wrote=1
      fi
    done
    if [ "$_wrote" = "1" ]; then
      ensure_dirs
      printf '1\n' > "$PPS_FORCED_FLAG" 2>/dev/null || true
      bch_log "[公版PPS] 检测到第三方 PPS 验证被重置，已自动补回开启"
    fi
    _broadcast_pps
  fi
}

case "$1" in
  on)
    if [ "$(read_num "$USB/online" 0)" != "1" ]; then
      rm -f "$STATE/pps_bcast_key" 2>/dev/null
      bch_log "[公版PPS] 已开启（将在插入第三方 PPS 充电器后自动生效，不干扰原装握手）"
      exit 0
    fi
    rm -f "$STATE/pps_bcast_key" 2>/dev/null
    _unlock_3p_if_needed
    bch_log "[公版PPS] 已开启（不干扰原装充电器握手）"
    exit 0
    ;;
  off)
    _do_unplug
    _set_pd 0 >/dev/null 2>&1 || true
    bch_log "[公版PPS] 已关闭并恢复系统默认"
    exit 0
    ;;
  keep)
    _keep_pd
    ;;
  boost)
    if [ "$(cfg_get freepps_enable 1)" = "1" ]; then
      _wait_auth_idle || true
      _bi=0
      while [ "$_bi" -lt 4 ]; do
        [ "$(read_num "$USB/online" 0)" = "1" ] || break
        if _is_orig_mi_adapter; then
          _bqt=$(read_num "$CC/quick_charge_type" 0)
          if [ "$_bqt" -ge 3 ] 2>/dev/null; then
            break
          fi
        else
          _unlock_3p_if_needed
          _pd_is_unlocked && break
        fi
        _bi=$((_bi + 1))
        [ "$_bi" -lt 4 ] && sleep 0.25
      done
      _broadcast_pps
    fi
    ;;
  unplug)
    _do_unplug
    ;;
  status)
    echo "qcom=$(read_num "$PD_QCOM" NA) xm=$(read_num "$PD_XM" NA) subpmic=$(read_num "$PD_SUBPMIC" NA) mtk=$(read_num "$PD_MTK" NA) forced=$([ -f "$PPS_FORCED_FLAG" ] && echo 1 || echo 0)"
    ;;
  *)
    echo "用法: $0 on|off|keep|boost|unplug|status"
    exit 1
    ;;
esac
