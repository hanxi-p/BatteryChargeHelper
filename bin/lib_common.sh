#!/system/bin/sh
# 电池充电助手 公共库 (纯 POSIX/mksh，严禁使用 tr 读取 /proc)

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
[ -n "${MODDIR:-}" ] || MODDIR=/data/adb/modules/battery_charge_helper

PERSIST=${BCH_PERSIST:-/data/adb/battery_charge_helper}
CONF=$PERSIST/settings.conf
STATE=$PERSIST/state
LOG=${BCH_LOG:-/data/local/tmp/battery_charge_helper.log}
LOG_MAX_BYTES=204800
CSV=$STATE/charge_data.csv
CSV_MAX_LINES=7200

BAT=/sys/class/power_supply/battery
USB=/sys/class/power_supply/usb
WLS=/sys/class/power_supply/wireless
CI=/sys/class/xm_power/charger/charge_interface
SC=/sys/class/xm_power/charger/smart_charge
QC=/sys/class/xm_power/charger/quick_charge
CC=/sys/class/xm_power/charger/charger_common
FV_NODE=$SC/smart_fv
PD_QCOM=/sys/class/qcom-battery/pd_verifed
PD_MTK=/sys/class/Charging_Adapter/pd_adapter/usbpd_verifed
PD_XM=/sys/class/xm_power/typec/strategy_pd_auth/verified
PD_SUBPMIC=/sys/class/subpmic-battery/pd_verifed
TM=/sys/class/thermal/thermal_message
TM_SCONFIG=$TM/sconfig
TM_CHG_TEMP=$TM/charger_temp
CHG_CTRL_LIM=$BAT/charge_control_limit
WIRED_CTRL_LIM=/sys/class/xm_power/charger/charger_thermal/wired_ctrl_limit
PSS=com.miui.securitycenter/com.miui.powercenter.provider.PowerSaveService
BAA_LABEL=u:object_r:batteryantiaging_cfg_file:s0

# 自动模式下的极端高温兜底保护（正常平滑控温永远不会触及）
EMERG_STOP_C=53
EMERG_RESUME_C=46

DEV_CODE=$(getprop ro.product.device 2>/dev/null)
[ -n "$DEV_CODE" ] || DEV_CODE=unknown
DEV_NAME=""
for _dp in ro.product.marketname ro.product.odm.marketname ro.product.vendor.marketname ro.product.system.marketname ro.product.model; do
  _dv=$(getprop "$_dp" 2>/dev/null)
  if [ -n "$_dv" ]; then
    DEV_NAME="$_dv"
    break
  fi
done
[ -n "$DEV_NAME" ] || DEV_NAME="$DEV_CODE"
# 按系统 libbaa_common.so 同款顺序自动探测去老化配置文件路径（兼容多机型 / 全球版 / common 兜底）
_resolve_baa_tgt() {
  for _bd_dir in /odm/etc/charger /vendor/etc/charger /product/etc/charger /system_ext/etc/charger /my_product/etc/charger; do
    [ -d "$_bd_dir" ] || continue
    for _bd_prop in ro.product.odm.device ro.product.device ro.product.odm.name ro.product.name; do
      _bd_val=$(getprop "$_bd_prop" 2>/dev/null)
      [ -n "$_bd_val" ] || continue
      if [ -f "$_bd_dir/BAA_config_${_bd_val}.json" ]; then
        printf '%s\n' "$_bd_dir/BAA_config_${_bd_val}.json"
        return 0
      fi
      _bd_base=${_bd_val%%_*}
      if [ -n "$_bd_base" ] && [ "$_bd_base" != "$_bd_val" ] && [ -f "$_bd_dir/BAA_config_${_bd_base}.json" ]; then
        printf '%s\n' "$_bd_dir/BAA_config_${_bd_base}.json"
        return 0
      fi
    done
    for _bd_f in "$_bd_dir"/BAA_config_*.json; do
      [ -f "$_bd_f" ] || continue
      case "$_bd_f" in
        */BAA_config_common.json) continue ;;
        *) printf '%s\n' "$_bd_f"; return 0 ;;
      esac
    done
    if [ -f "$_bd_dir/BAA_config_common.json" ]; then
      printf '%s\n' "$_bd_dir/BAA_config_common.json"
      return 0
    fi
  done
  printf '/odm/etc/charger/BAA_config_%s.json\n' "$DEV_CODE"
}

BAA_TGT=$(_resolve_baa_tgt)

ensure_dirs() {
  mkdir -p "$PERSIST" "$STATE" 2>/dev/null
  chmod 0755 "$PERSIST" "$STATE" 2>/dev/null
}

bch_log() {
  _ml_msg="$1"
  _ml_ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  if [ -f "$LOG" ]; then
    _ml_sz=$(wc -c < "$LOG" 2>/dev/null)
    case "$_ml_sz" in ''|*[!0-9]*) _ml_sz=0 ;; esac
    if [ "$_ml_sz" -gt "$LOG_MAX_BYTES" ]; then
      tail -n 300 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG" 2>/dev/null
    fi
  fi
  printf '%s %s\n' "${_ml_ts:-00-00 00:00:00}" "$_ml_msg" >> "$LOG" 2>/dev/null
}

fmt_temp() {
  _ft_v="$1"
  case "$_ft_v" in
    ''|'-') printf '%s\n' "未知温度"; return 0 ;;
    -*)
      _ft_abs=${_ft_v#-}
      printf '-%s.%s°C\n' "$((_ft_abs / 10))" "$((_ft_abs % 10))"
      ;;
    *[!0-9]*) printf '%s\n' "未知温度" ;;
    *) printf '%s.%s°C\n' "$((_ft_v / 10))" "$((_ft_v % 10))" ;;
  esac
}

profile_cn() {
  case "$1" in
    balanced) printf '平衡\n' ;;
    fast) printf '快速\n' ;;
    aggressive) printf '激进\n' ;;
    manual) printf '手动\n' ;;
    *) printf '平衡\n' ;;
  esac
}

suspend_reason_cn() {
  case "$1" in
    temp) printf '电池温度达到停充线\n' ;;
    emerg) printf '电池温度触及极端高温兜底保护\n' ;;
    soc) printf '电量达到上限\n' ;;
    temp+soc|emerg+soc) printf '温度与电量均达到上限\n' ;;
    auto_resume) printf '已满足恢复条件，自动恢复充电\n' ;;
    manual_resume_now) printf '你手动点击了「立即解除」\n' ;;
    boot_reset) printf '开机自动清除残留停充锁\n' ;;
    daemon_start) printf '后台服务启动时清除残留停充锁\n' ;;
    temp_stop_off) printf '已关闭温控自动停充\n' ;;
    soc_stop_off) printf '已关闭电量上限\n' ;;
    mode_switch) printf '已切换充电模式\n' ;;
    *) printf '%s\n' "${1:-策略触发}" ;;
  esac
}

# 安全读取 /proc/<pid>/cmdline（规避 toybox tr EOF 自旋 Bug）
bch_cmdline() {
  BCH_CMDLINE=""
  _mc_pid="$1"
  case "$_mc_pid" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_mc_pid/cmdline" ] || return 1
  while IFS= read -r -d '' _mc_tok; do
    BCH_CMDLINE="${BCH_CMDLINE:+$BCH_CMDLINE }$_mc_tok"
  done < "/proc/$_mc_pid/cmdline" 2>/dev/null
  [ -n "$BCH_CMDLINE" ]
}

pid_matches() {
  _pm_pid="$1"
  _pm_pat="$2"
  case "$_pm_pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_pm_pid" 2>/dev/null || return 1
  bch_cmdline "$_pm_pid" || return 1
  case "$BCH_CMDLINE" in
    *"$_pm_pat"*) return 0 ;;
  esac
  return 1
}

pid_file_alive() {
  [ -r "$1" ] || return 1
  read -r _pfa_pid < "$1" 2>/dev/null || return 1
  case "$_pfa_pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$_pfa_pid" 2>/dev/null
}

read_num() {
  _rn_file="$1"
  _rn_def="${2:-0}"
  [ -r "$_rn_file" ] || { printf '%s\n' "$_rn_def"; return 1; }
  read -r _rn_val < "$_rn_file" 2>/dev/null || { printf '%s\n' "$_rn_def"; return 1; }
  _rn_val=${_rn_val%%[[:space:]]*}
  case "$_rn_val" in
    ''|'-') printf '%s\n' "$_rn_def"; return 1 ;;
    -*[0-9]|[0-9]*)
      case "${_rn_val#-}" in
        *[!0-9]*) printf '%s\n' "$_rn_def"; return 1 ;;
        *) printf '%s\n' "$_rn_val"; return 0 ;;
      esac
      ;;
    *) printf '%s\n' "$_rn_def"; return 1 ;;
  esac
}

read_str() {
  _rs_file="$1"
  _rs_def="${2:-}"
  [ -r "$_rs_file" ] || { printf '%s\n' "$_rs_def"; return 1; }
  read -r _rs_val < "$_rs_file" 2>/dev/null || { printf '%s\n' "$_rs_def"; return 1; }
  printf '%s\n' "${_rs_val:-$_rs_def}"
}

abs_val() {
  case "$1" in
    -*) printf '%s\n' "${1#-}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

cfg_ensure() {
  ensure_dirs
  if [ ! -s "$CONF" ]; then
    if [ -f "$MODDIR/config/default.conf" ]; then
      cp -f "$MODDIR/config/default.conf" "$CONF.tmp" 2>/dev/null && mv -f "$CONF.tmp" "$CONF" 2>/dev/null
    else
      cat > "$CONF.tmp" <<'EOF'
profile=balanced
manual_power_w=45
temp_stop_enable=1
temp_stop_c=46
temp_resume_c=41
soc_stop_enable=0
soc_stop_pct=85
soc_resume_pct=80
freepps_enable=1
unlock_enable=1
cloud_guard_enable=1
pss_mode=dynamic
pss_low_soc=25
csv_log_enable=0
therm_relax_enable=0
screen_therm_relax_enable=1
smooth_enable=1
EOF
      mv -f "$CONF.tmp" "$CONF" 2>/dev/null
    fi
    chmod 0644 "$CONF" 2>/dev/null
  fi
}

CFG_LOADED=0

cfg_load() {
  CFG_LOADED=1
  CFG_profile=balanced
  CFG_manual_power_w=45
  CFG_temp_stop_enable=1
  CFG_temp_stop_c=46
  CFG_temp_resume_c=41
  CFG_soc_stop_enable=0
  CFG_soc_stop_pct=85
  CFG_soc_resume_pct=80
  CFG_freepps_enable=1
  CFG_unlock_enable=1
  CFG_cloud_guard_enable=1
  CFG_pss_mode=dynamic
  CFG_pss_low_soc=25
  CFG_csv_log_enable=0
  CFG_therm_relax_enable=0
  CFG_screen_therm_relax_enable=1
  CFG_smooth_enable=1

  [ -r "$CONF" ] || return 0
  while IFS='=' read -r _cl_k _cl_v || [ -n "$_cl_k" ]; do
    case "$_cl_k" in
      ''|'#'*) continue ;;
      profile) CFG_profile="$_cl_v" ;;
      manual_power_w) CFG_manual_power_w="$_cl_v" ;;
      temp_stop_enable) CFG_temp_stop_enable="$_cl_v" ;;
      temp_stop_c) CFG_temp_stop_c="$_cl_v" ;;
      temp_resume_c) CFG_temp_resume_c="$_cl_v" ;;
      soc_stop_enable) CFG_soc_stop_enable="$_cl_v" ;;
      soc_stop_pct) CFG_soc_stop_pct="$_cl_v" ;;
      soc_resume_pct) CFG_soc_resume_pct="$_cl_v" ;;
      freepps_enable) CFG_freepps_enable="$_cl_v" ;;
      unlock_enable) CFG_unlock_enable="$_cl_v" ;;
      cloud_guard_enable) CFG_cloud_guard_enable="$_cl_v" ;;
      pss_mode) CFG_pss_mode="$_cl_v" ;;
      pss_low_soc) CFG_pss_low_soc="$_cl_v" ;;
      csv_log_enable) CFG_csv_log_enable="$_cl_v" ;;
      therm_relax_enable) CFG_therm_relax_enable="$_cl_v" ;;
      screen_therm_relax_enable) CFG_screen_therm_relax_enable="$_cl_v" ;;
      smooth_enable) CFG_smooth_enable="$_cl_v" ;;
    esac
  done < "$CONF"
}

cfg_get() {
  _cg_k="$1"
  _cg_def="${2:-}"
  [ "$CFG_LOADED" = "1" ] || cfg_load
  case "$_cg_k" in
    profile) printf '%s\n' "${CFG_profile:-$_cg_def}"; return 0 ;;
    manual_power_w) printf '%s\n' "${CFG_manual_power_w:-$_cg_def}"; return 0 ;;
    temp_stop_enable) printf '%s\n' "${CFG_temp_stop_enable:-$_cg_def}"; return 0 ;;
    temp_stop_c) printf '%s\n' "${CFG_temp_stop_c:-$_cg_def}"; return 0 ;;
    temp_resume_c) printf '%s\n' "${CFG_temp_resume_c:-$_cg_def}"; return 0 ;;
    soc_stop_enable) printf '%s\n' "${CFG_soc_stop_enable:-$_cg_def}"; return 0 ;;
    soc_stop_pct) printf '%s\n' "${CFG_soc_stop_pct:-$_cg_def}"; return 0 ;;
    soc_resume_pct) printf '%s\n' "${CFG_soc_resume_pct:-$_cg_def}"; return 0 ;;
    freepps_enable) printf '%s\n' "${CFG_freepps_enable:-$_cg_def}"; return 0 ;;
    unlock_enable) printf '%s\n' "${CFG_unlock_enable:-$_cg_def}"; return 0 ;;
    cloud_guard_enable) printf '%s\n' "${CFG_cloud_guard_enable:-$_cg_def}"; return 0 ;;
    pss_mode) printf '%s\n' "${CFG_pss_mode:-$_cg_def}"; return 0 ;;
    pss_low_soc) printf '%s\n' "${CFG_pss_low_soc:-$_cg_def}"; return 0 ;;
    csv_log_enable) printf '%s\n' "${CFG_csv_log_enable:-$_cg_def}"; return 0 ;;
    therm_relax_enable) printf '%s\n' "${CFG_therm_relax_enable:-$_cg_def}"; return 0 ;;
    screen_therm_relax_enable) printf '%s\n' "${CFG_screen_therm_relax_enable:-$_cg_def}"; return 0 ;;
    smooth_enable) printf '%s\n' "${CFG_smooth_enable:-$_cg_def}"; return 0 ;;
  esac
  [ -r "$CONF" ] || { printf '%s\n' "$_cg_def"; return 0; }
  _cg_v=$(grep "^${_cg_k}=" "$CONF" 2>/dev/null | tail -n 1)
  if [ -z "$_cg_v" ]; then
    printf '%s\n' "$_cg_def"
  else
    printf '%s\n' "${_cg_v#*=}"
  fi
}

cfg_set() {
  _cs_k="$1"
  _cs_v="$2"
  case "$_cs_k" in
    ''|*[!a-zA-Z0-9_]*) return 1 ;;
  esac
  cfg_ensure
  _cs_tmp="$CONF.tmp.$$"
  if grep -q "^${_cs_k}=" "$CONF" 2>/dev/null; then
    awk -v k="$_cs_k" -v v="$_cs_v" '
      BEGIN { found = 0 }
      index($0, k "=") == 1 { print k "=" v; found = 1; next }
      { print }
      END { if (!found) print k "=" v }
    ' "$CONF" > "$_cs_tmp" 2>/dev/null || { rm -f "$_cs_tmp" 2>/dev/null; return 1; }
  else
    cat "$CONF" > "$_cs_tmp" 2>/dev/null || { rm -f "$_cs_tmp" 2>/dev/null; return 1; }
    printf '%s=%s\n' "$_cs_k" "$_cs_v" >> "$_cs_tmp" 2>/dev/null || { rm -f "$_cs_tmp" 2>/dev/null; return 1; }
  fi
  chmod 0644 "$_cs_tmp" 2>/dev/null
  mv -f "$_cs_tmp" "$CONF" 2>/dev/null && CFG_LOADED=0
}

clamp_int() {
  _ci_v="$1"; _ci_min="$2"; _ci_max="$3"; _ci_def="$4"
  case "$_ci_v" in ''|*[!0-9]*) _ci_v="$_ci_def" ;; esac
  [ "$_ci_v" -lt "$_ci_min" ] && _ci_v="$_ci_min"
  [ "$_ci_v" -gt "$_ci_max" ] && _ci_v="$_ci_max"
  printf '%s\n' "$_ci_v"
}

norm_profile() {
  case "$1" in
    balanced|fast|aggressive|manual) printf '%s\n' "$1" ;;
    *) printf 'balanced\n' ;;
  esac
}

norm_pss_mode() {
  case "$1" in
    dynamic|always_disable|off) printf '%s\n' "$1" ;;
    *) printf 'dynamic\n' ;;
  esac
}

read_voltage_mv() {
  _rv=$(read_num "$BAT/voltage_now" 4200000)
  if [ "$_rv" -gt 100000 ]; then
    _rv=$((_rv / 1000))
  fi
  [ "$_rv" -lt 3000 ] && _rv=4200
  [ "$_rv" -gt 10500 ] && _rv=4200
  printf '%s\n' "$_rv"
}

read_current_ma() {
  _ri=$(read_num "$BAT/current_now" 0)
  _rv_raw=$(read_num "$BAT/voltage_now" 4200000)
  if [ "$_rv_raw" -gt 100000 ] || [ "$_ri" -gt 30000 ] || [ "$_ri" -lt -30000 ]; then
    _ri=$((_ri / 1000))
  fi
  printf '%s\n' "$_ri"
}

# 将底层协议节点值翻译为直观中文/标准协议名（消除无意义的 C 等原始字符）
read_protocol_cn() {
  _rp_usb=$(read_num "$USB/online" 0)
  _rp_wls=$(read_num "$WLS/online" 0)
  if [ "$_rp_usb" != "1" ] && [ "$_rp_wls" != "1" ]; then
    printf '未连接\n'
    return 0
  fi
  if [ "$_rp_wls" = "1" ] && [ "$_rp_usb" != "1" ]; then
    _rp_wp=$(read_num "$CC/power_max" 0)
    case "$_rp_wp" in ''|*[!0-9]*) _rp_wp=0 ;; esac
    if [ "$_rp_wp" -ge 15 ]; then
      printf '无线快充\n'
    else
      printf '无线充电\n'
    fi
    return 0
  fi

  _rp_raw=$(read_str "$CC/real_type" "")
  [ -n "$_rp_raw" ] || _rp_raw=$(read_str /sys/class/qcom-battery/real_type "")
  _rp_utype=$(read_str "$USB/type" "")
  _rp_svid=$(read_str /sys/class/xm_power/typec/strategy_pd_auth/adapter_svid "")
  [ -n "$_rp_svid" ] || _rp_svid=$(read_str /sys/class/qcom-battery/adapter_svid "")

  case "$_rp_raw" in
    *PPS*|*pps*)
      case "$_rp_svid" in
        *2717*) printf 'MiPPS\n' ;;
        *) printf 'PPS\n' ;;
      esac
      return 0
      ;;
    *PD*|*pd*) printf 'PD\n'; return 0 ;;
    *HVDCP_3P5*|*QC3P5*|*QC3.5*) printf 'QC3.5\n'; return 0 ;;
    *HVDCP_3*|*QC3*) printf 'QC3.0\n'; return 0 ;;
    *HVDCP*|*QC2*) printf 'QC2.0\n'; return 0 ;;
    *DCP*) printf 'DCP\n'; return 0 ;;
    *CDP*|*SDP*) printf 'USB\n'; return 0 ;;
    *FLOAT*) printf '普通充电\n'; return 0 ;;
  esac

  case "$_rp_utype" in
    *PPS*|*pps*)
      case "$_rp_svid" in
        *2717*) printf 'MiPPS\n' ;;
        *) printf 'PPS\n' ;;
      esac
      return 0
      ;;
    *PD*|*pd*) printf 'PD\n'; return 0 ;;
    *DCP*) printf 'DCP\n'; return 0 ;;
    *CDP*|*SDP*|USB) printf 'USB\n'; return 0 ;;
  esac

  printf 'Type-C\n'
}

# 读取真实停充投票状态（忽略正常的 wire_qc 1 快充切换投票）
chg_is_user_suspended() {
  if [ -r "$CI/input_suspend" ]; then
    _cis=$(cat "$CI/input_suspend" 2>/dev/null)
    case "$_cis" in
      *"micharge 1"*|*"bch 1"*|*"mcg 1"*) return 0 ;;
    esac
  fi
  return 1
}

# 停充 / 恢复（双通道：IMiCharge Binder + charge_interface sysfs 兜底）
chg_suspend_set() {
  _cs_want="$1"
  _cs_reason="${2:-policy}"
  _cs_reason_cn=$(suspend_reason_cn "$_cs_reason")
  case "$_cs_want" in 1) _cs_want=1 ;; *) _cs_want=0 ;; esac
  _cs_ok=0

  if command -v service >/dev/null 2>&1; then
    if service call vendor.xiaomi.hardware.micharge.IMiCharge/default 42 s16 "$_cs_want" >/dev/null 2>&1; then
      _cs_ok=1
    fi
  fi

  if [ -w "$CI/input_suspend" ]; then
    for _cs_t in buck quick wl_buck; do
      echo "bch $_cs_t $_cs_want" > "$CI/input_suspend" 2>/dev/null && _cs_ok=1
    done
    # 兼容清理可能残留的旧投票名
    if [ "$_cs_want" = "0" ]; then
      for _cs_t in buck quick wl_buck; do
        echo "mcg $_cs_t 0" > "$CI/input_suspend" 2>/dev/null || true
      done
    fi
  fi

  if [ "$_cs_want" = "1" ]; then
    printf '1\n' > "$STATE/module_suspended" 2>/dev/null
    if [ "$_cs_ok" = "1" ]; then
      bch_log "[充电控制] 已暂停充电（原因：$_cs_reason_cn）"
    else
      bch_log "[充电控制·失败] 暂停充电失败（原因：$_cs_reason_cn），请点击「自检」查看节点权限"
    fi
  else
    rm -f "$STATE/module_suspended" 2>/dev/null
    if [ "$_cs_ok" = "1" ]; then
      bch_log "[充电控制] 已恢复充电（原因：$_cs_reason_cn）"
    else
      bch_log "[充电控制·失败] 恢复充电失败（原因：$_cs_reason_cn），请插拔一次充电器或点「自检」查看"
    fi
  fi
  [ "$_cs_ok" = "1" ]
}

# 清除限功率/限流投票（必须写 0，严禁写 -1）
chg_clear_limits() {
  if [ -w "$CI/power_limit" ]; then
    for _cl_t in buck quick wl_buck wl_quick; do
      echo "bch $_cl_t 0" > "$CI/power_limit" 2>/dev/null || true
      echo "mcg $_cl_t 0" > "$CI/power_limit" 2>/dev/null || true
    done
  fi
  if [ -w "$CI/ichg_limit" ]; then
    for _cl_t in buck quick wl_buck; do
      echo "bch $_cl_t 0" > "$CI/ichg_limit" 2>/dev/null || true
      echo "mcg $_cl_t 0" > "$CI/ichg_limit" 2>/dev/null || true
    done
  fi
  if [ -w "$CI/iin_limit" ]; then
    echo "bch buck 0" > "$CI/iin_limit" 2>/dev/null || true
    echo "mcg buck 0" > "$CI/iin_limit" 2>/dev/null || true
  fi
  [ -w "$SC/smart_ichg" ] && echo 0 > "$SC/smart_ichg" 2>/dev/null || true
  if [ -w "$QC/mode_enable" ]; then
    echo "div4 1" > "$QC/mode_enable" 2>/dev/null || true
    echo "div2 1" > "$QC/mode_enable" 2>/dev/null || true
    echo "div1 1" > "$QC/mode_enable" 2>/dev/null || true
  fi
  rm -f "$STATE/applied_w" "$STATE/applied_ma" "$STATE/applied_chan" "$STATE/smart_delta_ma" "$STATE/smart_prev_ma" "$STATE/smart_imax_est" 2>/dev/null
  return 0
}

# 4 档互斥充电模式参数
#   激进(90W)：完全关闭预判缓降，全速快充（仅保留 53°C 极端兜底保护）
#   快速(65W)/平衡(40W)：预判缓降强度逐级增强（k_dt: 1 -> 2）
#   手动：由用户的 manual_power_w 与温控停充开关决定
_profile_params() {
  _pp_prof=$(norm_profile "$(cfg_get profile balanced)")
  PP_PROF="$_pp_prof"
  PP_NO_THERM=0
  PP_PRED_K=2
  PP_SLEW_DOWN=6
  PP_SLEW_UP=2
  PP_STEP_LO=2
  PP_STEP_MID=4
  PP_STEP_HI=6
  case "$_pp_prof" in
    balanced)
      PP_MAX_W=40; PP_MIN_W=18; PP_T_WARN=360; PP_T_TARGET=400; PP_SS=90; PP_SFLOOR=75
      PP_PRED_K=2; PP_SLEW_DOWN=6; PP_SLEW_UP=2; PP_STEP_LO=2; PP_STEP_MID=4; PP_STEP_HI=6
      PP_STOP_C=$EMERG_STOP_C; PP_RESUME_C=$EMERG_RESUME_C; PP_STOP_REASON="emerg"
      if [ "$(cfg_get smooth_enable 1)" != "1" ]; then
        PP_NO_THERM=1; PP_PRED_K=0; PP_T_WARN=999; PP_T_TARGET=999; PP_SS=100; PP_SFLOOR=100
      fi
      ;;
    fast)
      PP_MAX_W=65; PP_MIN_W=22; PP_T_WARN=400; PP_T_TARGET=445; PP_SS=90; PP_SFLOOR=75
      PP_PRED_K=1; PP_SLEW_DOWN=4; PP_SLEW_UP=3; PP_STEP_LO=2; PP_STEP_MID=3; PP_STEP_HI=5
      PP_STOP_C=$EMERG_STOP_C; PP_RESUME_C=$EMERG_RESUME_C; PP_STOP_REASON="emerg"
      if [ "$(cfg_get smooth_enable 1)" != "1" ]; then
        PP_NO_THERM=1; PP_PRED_K=0; PP_T_WARN=999; PP_T_TARGET=999; PP_SS=100; PP_SFLOOR=100
      fi
      ;;
    aggressive)
      PP_MAX_W=90; PP_MIN_W=90; PP_T_WARN=999; PP_T_TARGET=999; PP_SS=100; PP_SFLOOR=100
      PP_NO_THERM=1; PP_PRED_K=0; PP_SLEW_DOWN=0; PP_SLEW_UP=0
      if [ "$(cfg_get therm_relax_enable 0)" = "1" ]; then
        PP_STOP_C=999; PP_RESUME_C=999; PP_STOP_REASON="none"
      else
        PP_STOP_C=$EMERG_STOP_C; PP_RESUME_C=$EMERG_RESUME_C; PP_STOP_REASON="emerg"
      fi
      ;;
    manual)
      PP_MAX_W=$(clamp_int "$(cfg_get manual_power_w 45)" 15 100 45)
      PP_MIN_W=12
      [ "$PP_MIN_W" -gt "$PP_MAX_W" ] && PP_MIN_W="$PP_MAX_W"
      PP_SS=92; PP_SFLOOR=80
      if [ "$(cfg_get temp_stop_enable 1)" = "1" ]; then
        PP_STOP_C=$(clamp_int "$(cfg_get temp_stop_c 46)" 35 55 46)
        PP_RESUME_C=$(clamp_int "$(cfg_get temp_resume_c 41)" 30 52 41)
        [ "$PP_RESUME_C" -gt $((PP_STOP_C - 2)) ] && PP_RESUME_C=$((PP_STOP_C - 2))
        [ "$PP_RESUME_C" -lt 30 ] && PP_RESUME_C=30
        PP_T_TARGET=$(((PP_STOP_C - 1) * 10))
        PP_T_WARN=$((PP_T_TARGET - 30))
        [ "$PP_T_WARN" -lt 300 ] && PP_T_WARN=300
        PP_PRED_K=2; PP_SLEW_DOWN=6; PP_SLEW_UP=2; PP_STEP_LO=2; PP_STEP_MID=4; PP_STEP_HI=6
        PP_STOP_REASON="temp"
      else
        PP_NO_THERM=1; PP_PRED_K=0; PP_T_WARN=999; PP_T_TARGET=999
        PP_STOP_C=$EMERG_STOP_C; PP_RESUME_C=$EMERG_RESUME_C; PP_STOP_REASON="emerg"
      fi
      ;;
  esac
}

_base_wattage() {
  _bw_soc="$1"
  _bw_vmv="$2"
  _bw_sp=100
  if [ "$PP_NO_THERM" != "1" ]; then
    if [ "$_bw_soc" -ge 100 ]; then
      _bw_sp=$PP_SFLOOR
    elif [ "$_bw_soc" -gt "$PP_SS" ]; then
      _bw_sspan=$((100 - PP_SS))
      _bw_spos=$((_bw_soc - PP_SS))
      _bw_sp=$((100 - (100 - PP_SFLOOR) * _bw_spos / _bw_sspan))
    fi
  fi

  _bw_pct="$_bw_sp"
  _bw_w=$((PP_MAX_W * _bw_pct / 100))
  [ "$_bw_w" -lt "$PP_MIN_W" ] && _bw_w="$PP_MIN_W"
  [ "$_bw_w" -gt "$PP_MAX_W" ] && _bw_w="$PP_MAX_W"
  BW_W="$_bw_w"
  BW_PCT="$_bw_pct"
  BW_SOC_LIMITED=0
  [ "$_bw_w" -lt "$PP_MAX_W" ] && BW_SOC_LIMITED=1
}

# 闭环分级预测平滑温控步进（仅由 daemon.sh 调用）
smooth_thermal_step() {
  _st_temp="$1"
  _st_dt="${2:-0}"
  _st_force="${3:-0}"
  _st_soc="${4:-$(read_num "$BAT/capacity" 50)}"
  _st_vmv="${5:-$(read_voltage_mv)}"

  _profile_params

  # 激进模式：完全不做预判降功，解除本模块全部限流，跑全速
  if [ "$PP_PROF" = "aggressive" ]; then
    printf '0\n' > "$STATE/therm_trim_w" 2>/dev/null
    printf '90\n' > "$STATE/smooth_w" 2>/dev/null
    CALC_W=90
    CALC_MAX_W=90
    CALC_MA=20000
    CALC_PCT=100
    CALC_UNLIMITED=1
    CALC_REASON_CN="激进模式"
    if [ "$(cfg_get therm_relax_enable 0)" = "1" ]; then
      CALC_CAP_REASON="激进全速·已关闭软件温控"
    else
      CALC_CAP_REASON="激进全速不限流"
    fi
    CALC_SMOOTH_NOTE="激进模式不做预判降功，全速快充"
    return 0
  fi

  _base_wattage "$_st_soc" "$_st_vmv"

  # 固定功率模式（手动关闭温控停充，或自动档关闭平滑控温）
  if [ "$PP_NO_THERM" = "1" ]; then
    printf '0\n' > "$STATE/therm_trim_w" 2>/dev/null
    printf '%s\n' "$BW_W" > "$STATE/smooth_w" 2>/dev/null
    _st_ma=$((BW_W * 1000000 / _st_vmv))
    [ "$_st_ma" -lt 1200 ] && _st_ma=1200
    [ "$_st_ma" -gt 20000 ] && _st_ma=20000
    CALC_W="$BW_W"
    CALC_MAX_W="$PP_MAX_W"
    CALC_MA="$_st_ma"
    CALC_PCT="$BW_PCT"
    CALC_UNLIMITED=0
    CALC_REASON_CN="$(profile_cn "$PP_PROF")模式"
    if [ "$PP_PROF" = "manual" ]; then
      CALC_CAP_REASON="手动固定功率"
      CALC_SMOOTH_NOTE="手动模式固定功率上限"
    else
      CALC_CAP_REASON="固定峰值功率"
      CALC_SMOOTH_NOTE="已关闭平滑控温，按档位峰值固定输出"
    fi
    return 0
  fi

  if [ "$_st_dt" -gt 0 ] && [ "$PP_PRED_K" -gt 0 ]; then
    _st_add=$((_st_dt * PP_PRED_K))
    [ "$_st_add" -gt 40 ] && _st_add=40
    _st_pred=$((_st_temp + _st_add))
  else
    _st_pred="$_st_temp"
  fi

  _st_max_trim=$((PP_MAX_W - PP_MIN_W))
  [ "$_st_max_trim" -lt 0 ] && _st_max_trim=0

  if [ "$_st_force" = "1" ]; then
    _st_trim=0
    _st_note="已按新模式重置平滑基准"
  else
    _st_trim=$(read_num "$STATE/therm_trim_w" 0)
    [ "$_st_trim" -lt 0 ] && _st_trim=0
    [ "$_st_trim" -gt "$_st_max_trim" ] && _st_trim="$_st_max_trim"

    if [ "$_st_pred" -ge $((PP_T_TARGET + 15)) ]; then
      _st_trim=$((_st_trim + PP_STEP_HI))
      _st_note="温度偏高，柔和降功防撞温度墙"
    elif [ "$_st_pred" -ge $((PP_T_TARGET + 5)) ]; then
      _st_trim=$((_st_trim + PP_STEP_MID))
      _st_note="接近温控线，提前降功防撞温度墙"
    elif [ "$_st_pred" -ge "$PP_T_TARGET" ] && [ "$_st_dt" -gt 0 ]; then
      _st_trim=$((_st_trim + PP_STEP_LO))
      _st_note="升温接近温控线，小幅下调稳住温度"
    elif [ "$_st_pred" -ge "$PP_T_WARN" ] && [ "$_st_dt" -ge 3 ]; then
      _st_trim=$((_st_trim + PP_STEP_LO))
      _st_note="升温较快，提前预判缓降避免过冲"
    elif [ "$_st_temp" -le $((PP_T_TARGET - 15)) ] && [ "$_st_dt" -le 0 ] && [ "$_st_trim" -gt 0 ]; then
      _st_trim=$((_st_trim - PP_SLEW_UP))
      [ "$_st_trim" -lt 0 ] && _st_trim=0
      _st_note="温度已安全回落，缓慢回升功率"
    else
      _st_note="温度平稳，维持匀速充电"
    fi
  fi
  [ "$_st_trim" -gt "$_st_max_trim" ] && _st_trim="$_st_max_trim"

  _st_raw=$((BW_W - _st_trim))

  # 温和比例兜底曲线
  if [ "$_st_temp" -ge $((PP_T_TARGET + 10)) ]; then
    _st_cap="$PP_MIN_W"
  elif [ "$_st_temp" -gt "$PP_T_WARN" ]; then
    _st_cspan=$((PP_T_TARGET + 10 - PP_T_WARN))
    _st_cpos=$((_st_temp - PP_T_WARN))
    _st_cap=$((PP_MAX_W - (PP_MAX_W - PP_MIN_W) * _st_cpos / _st_cspan))
  else
    _st_cap="$PP_MAX_W"
  fi
  [ "$_st_cap" -lt "$_st_raw" ] && _st_raw="$_st_cap"
  [ "$_st_raw" -lt "$PP_MIN_W" ] && _st_raw="$PP_MIN_W"
  [ "$_st_raw" -gt "$PP_MAX_W" ] && _st_raw="$PP_MAX_W"

  # 分级非对称变化率限制
  _st_final="$_st_raw"
  if [ "$_st_force" != "1" ] && [ -r "$STATE/smooth_w" ]; then
    _st_prev=$(read_num "$STATE/smooth_w" "$_st_raw")
    if [ "$_st_final" -lt $((_st_prev - PP_SLEW_DOWN)) ]; then
      _st_final=$((_st_prev - PP_SLEW_DOWN))
    elif [ "$_st_final" -gt $((_st_prev + PP_SLEW_UP)) ]; then
      _st_final=$((_st_prev + PP_SLEW_UP))
    fi
  fi
  [ "$_st_final" -gt "$PP_MAX_W" ] && _st_final="$PP_MAX_W"

  printf '%s\n' "$_st_trim" > "$STATE/therm_trim_w" 2>/dev/null
  printf '%s\n' "$_st_final" > "$STATE/smooth_w" 2>/dev/null

  _st_ma=$((_st_final * 1000000 / _st_vmv))
  [ "$_st_ma" -lt 1200 ] && _st_ma=1200
  [ "$_st_ma" -gt 20000 ] && _st_ma=20000

  CALC_W="$_st_final"
  CALC_MAX_W="$PP_MAX_W"
  CALC_MA="$_st_ma"
  CALC_PCT="$BW_PCT"
  CALC_UNLIMITED=0
  CALC_REASON_CN="$(profile_cn "$PP_PROF")模式"
  CALC_SMOOTH_NOTE="$_st_note"
}

# 只读计算当前功率上限（供 ctl.sh status / summary 使用，不修改状态）
calc_target() {
  _ct_temp=$(read_num "$BAT/temp" 300)
  _ct_soc=$(read_num "$BAT/capacity" 50)
  _ct_vmv=$(read_voltage_mv)
  _profile_params

  if [ "$PP_PROF" = "aggressive" ]; then
    CALC_W=90
    CALC_MAX_W=90
    CALC_MA=20000
    CALC_PCT=100
    CALC_UNLIMITED=1
    CALC_REASON_CN="激进模式"
    if [ "$(cfg_get therm_relax_enable 0)" = "1" ]; then
      CALC_CAP_REASON="激进全速·已关闭软件温控"
    else
      CALC_CAP_REASON="激进全速不限流"
    fi
    return 0
  fi

  _base_wattage "$_ct_soc" "$_ct_vmv"
  _ct_trim=$(read_num "$STATE/therm_trim_w" 0)

  if [ "$PP_NO_THERM" = "1" ]; then
    _final_w="$PP_MAX_W"
    _final_ma=$((_final_w * 1000000 / _ct_vmv))
    [ "$_final_ma" -lt 1200 ] && _final_ma=1200
    [ "$_final_ma" -gt 20000 ] && _final_ma=20000
    CALC_W="$_final_w"
    CALC_MAX_W="$PP_MAX_W"
    CALC_MA="$_final_ma"
    CALC_PCT=100
    CALC_UNLIMITED=0
    CALC_REASON_CN="$(profile_cn "$PP_PROF")模式"
    if [ "$PP_PROF" = "manual" ]; then
      CALC_CAP_REASON="手动固定功率"
    else
      CALC_CAP_REASON="固定峰值功率"
    fi
    return 0
  fi

  if [ -r "$STATE/smooth_w" ]; then
    _final_w=$(read_num "$STATE/smooth_w" "$BW_W")
  else
    _final_w=$((BW_W - _ct_trim))
    if [ "$_ct_temp" -ge $((PP_T_TARGET + 10)) ]; then
      _ct_cap="$PP_MIN_W"
    elif [ "$_ct_temp" -gt "$PP_T_WARN" ]; then
      _ct_cspan=$((PP_T_TARGET + 10 - PP_T_WARN))
      _ct_cpos=$((_ct_temp - PP_T_WARN))
      _ct_cap=$((PP_MAX_W - (PP_MAX_W - PP_MIN_W) * _ct_cpos / _ct_cspan))
    else
      _ct_cap="$PP_MAX_W"
    fi
    [ "$_ct_cap" -lt "$_final_w" ] && _final_w="$_ct_cap"
  fi
  [ "$_final_w" -lt "$PP_MIN_W" ] && _final_w="$PP_MIN_W"
  [ "$_final_w" -gt "$PP_MAX_W" ] && _final_w="$PP_MAX_W"

  if [ "$_final_w" -lt "$BW_W" ] || [ "$_ct_trim" -gt 0 ] || [ "$_ct_temp" -gt "$PP_T_WARN" ]; then
    CALC_CAP_REASON="当前温度智能控制"
  elif [ "$BW_SOC_LIMITED" = "1" ]; then
    CALC_CAP_REASON="高电量保护缓降"
  else
    CALC_CAP_REASON="当前温度平稳满速"
  fi

  _final_ma=$((_final_w * 1000000 / _ct_vmv))
  [ "$_final_ma" -lt 1200 ] && _final_ma=1200
  [ "$_final_ma" -gt 20000 ] && _final_ma=20000

  CALC_W="$_final_w"
  CALC_MAX_W="$PP_MAX_W"
  CALC_MA="$_final_ma"
  CALC_PCT="$BW_PCT"
  CALC_UNLIMITED=0
  CALC_REASON_CN="$(profile_cn "$PP_PROF")模式"
}

# 充电实验 CSV 数据记录（便于后续调参分析）
csv_ensure_header() {
  ensure_dirs
  if [ ! -s "$CSV" ]; then
    printf 'time,epoch,mode,status,soc_pct,temp_c,dt_c,power_w,current_ma,voltage_mv,cap_w,trim_w,suspended,protocol\n' > "$CSV" 2>/dev/null
  fi
}

csv_append_sample() {
  _ca_temp="$1"
  _ca_dt="$2"
  _ca_soc="$3"
  _ca_vmv="$4"
  _ca_ima="$5"
  _ca_status="$6"
  _ca_cap="$7"
  _ca_trim="$8"
  _ca_susp="$9"
  _ca_proto="${10}"

  csv_ensure_header
  _ca_lines=$(wc -l < "$CSV" 2>/dev/null)
  case "$_ca_lines" in ''|*[!0-9]*) _ca_lines=0 ;; esac
  if [ "$_ca_lines" -gt "$CSV_MAX_LINES" ]; then
    {
      head -n 1 "$CSV" 2>/dev/null
      tail -n 6000 "$CSV" 2>/dev/null
    } > "$CSV.tmp" 2>/dev/null && mv -f "$CSV.tmp" "$CSV" 2>/dev/null
  fi

  _ca_ts=$(date '+%m-%d %H:%M:%S' 2>/dev/null)
  _ca_ep=$(date +%s 2>/dev/null)
  _ca_mode=$(norm_profile "$(cfg_get profile balanced)")
  _ca_pw=$((_ca_vmv * _ca_ima / 1000))
  _ca_w1=$((_ca_pw / 1000))
  _ca_w2=$(( (_ca_pw % 1000) / 100 ))

  case "$_ca_temp" in
    -*) _ca_ta=${_ca_temp#-}; _ca_tc="-$((_ca_ta / 10)).$((_ca_ta % 10))" ;;
    *[!0-9]*|'') _ca_tc="0.0" ;;
    *) _ca_tc="$((_ca_temp / 10)).$((_ca_temp % 10))" ;;
  esac
  case "$_ca_dt" in
    -*) _ca_da=${_ca_dt#-}; _ca_dtc="-$((_ca_da / 10)).$((_ca_da % 10))" ;;
    0|'') _ca_dtc="0.0" ;;
    *[!0-9]*) _ca_dtc="0.0" ;;
    *) _ca_dtc="+$((_ca_dt / 10)).$((_ca_dt % 10))" ;;
  esac

  printf '%s,%s,%s,%s,%s,%s,%s,%s.%s,%s,%s,%s,%s,%s,%s\n' \
    "${_ca_ts:-00-00 00:00:00}" "${_ca_ep:-0}" "$_ca_mode" "${_ca_status:-Unknown}" \
    "${_ca_soc:-0}" "$_ca_tc" "$_ca_dtc" "$_ca_w1" "$_ca_w2" "${_ca_ima:-0}" "${_ca_vmv:-0}" \
    "${_ca_cap:-0}" "${_ca_trim:-0}" "${_ca_susp:-0}" "${_ca_proto:-None}" >> "$CSV" 2>/dev/null
}

chg_apply_limit() {
  _ca_w="$1"
  _ca_ma="$2"
  _ca_unlim="${3:-0}"

  if [ "$_ca_unlim" = "1" ]; then
    chg_clear_limits
    printf '0\n' > "$STATE/applied_w" 2>/dev/null
    printf '0\n' > "$STATE/applied_ma" 2>/dev/null
    printf 'unlimited\n' > "$STATE/applied_chan" 2>/dev/null
    return 0
  fi

  _ca_ok=0
  _ca_chan=""

  # Tier 1: power_limit（强制读回校验，避免 HyperOS MCA 静默空操作）
  if [ -w "$CI/power_limit" ]; then
    if echo "bch buck $_ca_w" > "$CI/power_limit" 2>/dev/null && \
       echo "bch quick $_ca_w" > "$CI/power_limit" 2>/dev/null; then
      echo "bch wl_buck $_ca_w" > "$CI/power_limit" 2>/dev/null || true
      echo "bch wl_quick $_ca_w" > "$CI/power_limit" 2>/dev/null || true
      _ca_plim=""
      [ -r "$CI/power_limit" ] && _ca_plim=$(cat "$CI/power_limit" 2>/dev/null)
      case "$_ca_plim" in
        *bch*|*eff_client*)
          _ca_ok=1
          _ca_chan="power_limit"
          # 仅使用单一限功通道，清理 ichg_limit 遗留投票避免单位差异（mA/uA）导致异常慢充
          if [ -w "$CI/ichg_limit" ]; then
            for _cl_t in buck quick wl_buck; do
              echo "bch $_cl_t 0" > "$CI/ichg_limit" 2>/dev/null || true
              echo "mcg $_cl_t 0" > "$CI/ichg_limit" 2>/dev/null || true
            done
          fi
          ;;
        *)
          # 读回为空视为平台静默忽略，清理 bch 投票并回落至真实生效通道
          for _cl_t in buck quick wl_buck wl_quick; do
            echo "bch $_cl_t 0" > "$CI/power_limit" 2>/dev/null || true
          done
          ;;
      esac
    fi
  fi

  # Tier 2: ichg_limit 精准控流 + MCA 电荷泵协调（mode_enable / smart_ichg）
  if [ "$_ca_ok" = "0" ] && [ -w "$CI/ichg_limit" ]; then
    _ca_ichg_val="$_ca_ma"
    if [ -r "$CI/ichg_limit" ]; then
      _ca_cur_ichg=$(cat "$CI/ichg_limit" 2>/dev/null)
      if printf '%s\n' "$_ca_cur_ichg" | grep -Eq '[0-9]{6,}'; then
        _ca_ichg_val=$((_ca_ma * 1000))
      fi
    fi
    if echo "bch buck $_ca_ichg_val" > "$CI/ichg_limit" 2>/dev/null; then
      echo "bch wl_buck $_ca_ichg_val" > "$CI/ichg_limit" 2>/dev/null || true
      _ca_ilim_rb=""
      [ -r "$CI/ichg_limit" ] && _ca_ilim_rb=$(cat "$CI/ichg_limit" 2>/dev/null)
      case "$_ca_ilim_rb" in
        *bch*|*eff_client*)
          _ca_ok=1
          _ca_chan="ichg_limit"
          if [ "$_ca_w" -le 12 ]; then
            # 低功率段（≤12W）：关闭 div4/div2 切入 Buck，由 bch buck 精准控流（误差 <1%）
            if [ -w "$QC/mode_enable" ]; then
              echo "div4 0" > "$QC/mode_enable" 2>/dev/null || true
              echo "div2 0" > "$QC/mode_enable" 2>/dev/null || true
              _ca_chan="ichg_limit+cp_buck"
            fi
            [ -w "$SC/smart_ichg" ] && echo 0 > "$SC/smart_ichg" 2>/dev/null || true
            rm -f "$STATE/smart_delta_ma" "$STATE/smart_prev_ma" "$STATE/smart_imax_est" 2>/dev/null
          else
            # 高功率段（>12W）：保持电荷泵开启，避免纯 PPS 充电头 9V→5V 折叠导致功率掉一半
            if [ -w "$QC/mode_enable" ]; then
              _ca_me=$(cat "$QC/mode_enable" 2>/dev/null)
              case "$_ca_me" in
                *"div4_en=0"*|*"div2_en=0"*)
                  echo "div4 1" > "$QC/mode_enable" 2>/dev/null || true
                  echo "div2 1" > "$QC/mode_enable" 2>/dev/null || true
                  echo "div1 1" > "$QC/mode_enable" 2>/dev/null || true
                  ;;
              esac
            fi
            # 18V PPS 自适应 I_max_est 死区辨识 + 指数快跳 + 前馈闭环 smart_ichg (delta_ichg)
            if [ "$_ca_w" -lt 85 ] && [ -w "$SC/smart_ichg" ]; then
              _cur_ma=$(abs_val "$(read_current_ma)")
              _cur_vmv=$(read_voltage_mv)
              _eff_ma="$_ca_ma"
              # 主动防 CpVbatOvp 软护栏（实测 4560~4573mV @ 11.5~13.1A 易触发 909002006 复位）
              if [ "$_cur_vmv" -ge 4535 ] && [ "$_eff_ma" -gt 10500 ]; then
                _eff_ma=10500
              fi
              _cur_delta=$(read_num "$SC/smart_ichg" 0)
              _prev_ma=$(read_num "$STATE/smart_prev_ma" 0)
              _imax=$(read_num "$STATE/smart_imax_est" 0)
              _prev_target=$(read_num "$STATE/applied_ma" 0)

              # 1. 检测到有效限流响应时辨识/更新平台 cur_max 估值
              if [ "$_cur_delta" -gt 0 ] && [ "$_prev_ma" -gt 0 ] && [ "$_cur_ma" -ge 1500 ] && [ "$_cur_ma" -le $((_prev_ma - 350)) ]; then
                _obs_imax=$((_cur_delta + _cur_ma))
                [ "$_obs_imax" -lt 8000 ] && _obs_imax=8000
                [ "$_obs_imax" -gt 24000 ] && _obs_imax=24000
                if [ "$_imax" -eq 0 ]; then
                  _imax="$_obs_imax"
                else
                  _imax=$(( (_imax + _obs_imax) / 2 ))
                fi
                printf '%s\n' "$_imax" > "$STATE/smart_imax_est" 2>/dev/null
              fi

              # 2. 切档即时前馈 / 升档即时释放（置 _ff_applied=1 避免同周期叠加反馈）
              _ff_applied=0
              if [ "$_imax" -gt 0 ] && [ "$_prev_target" -gt 0 ] && [ "$(abs_val $((_ca_ma - _prev_target)))" -ge 500 ]; then
                _ff_delta=$((_imax - _eff_ma))
                [ "$_ff_delta" -lt 0 ] && _ff_delta=0
                [ "$_ff_delta" -gt 18500 ] && _ff_delta=18500
                echo "$_ff_delta" > "$SC/smart_ichg" 2>/dev/null || true
                printf '%s\n' "$_ff_delta" > "$STATE/smart_delta_ma" 2>/dev/null
                _cur_delta="$_ff_delta"
                _ff_applied=1
                [ "$_cur_delta" -gt 0 ] && _ca_chan="ichg_limit+smart_ichg"
              elif [ "$_cur_delta" -gt 0 ] && [ "$_prev_target" -gt 0 ] && [ "$_ca_ma" -gt $((_prev_target + 500)) ]; then
                _rel=$((_ca_ma - _prev_target))
                _new_delta=$((_cur_delta - _rel))
                [ "$_new_delta" -lt 0 ] && _new_delta=0
                echo "$_new_delta" > "$SC/smart_ichg" 2>/dev/null || true
                printf '%s\n' "$_new_delta" > "$STATE/smart_delta_ma" 2>/dev/null
                _cur_delta="$_new_delta"
                _ff_applied=1
                [ "$_cur_delta" -gt 0 ] && _ca_chan="ichg_limit+smart_ichg"
              fi

              if [ "$_ff_applied" = "0" ]; then
                # 3. 过冲收敛 / 死区指数快跳
                if [ "$_cur_ma" -gt $((_eff_ma + 300)) ]; then
                  _err=$((_cur_ma - _eff_ma))
                  if [ "$_imax" -gt 0 ]; then
                    if [ "$_prev_ma" -gt 0 ] && [ "$_cur_ma" -ge $((_prev_ma - 250)) ]; then
                      # 仍高于新 cur_max（死区漂移），放开步进并重新辨识 I_max_est
                      _step=$((_err))
                      [ "$_step" -lt 2000 ] && _step=2000
                      [ "$_step" -gt 5000 ] && _step=5000
                      rm -f "$STATE/smart_imax_est" 2>/dev/null
                    else
                      _step="$_err"
                      [ "$_step" -lt 300 ] && _step=300
                      [ "$_step" -gt 4000 ] && _step=4000
                    fi
                  else
                    if [ "$_cur_delta" -eq 0 ]; then
                      _step=4000
                      [ "$_err" -gt 4000 ] && _step="$_err"
                      [ "$_step" -gt 6000 ] && _step=6000
                    elif [ "$_prev_ma" -gt 0 ] && [ "$_cur_ma" -ge $((_prev_ma - 250)) ]; then
                      if [ "$_cur_delta" -ge 12000 ]; then
                        _step=3500
                      else
                        _step=6000
                      fi
                    else
                      _step=$((_err * 3 / 4))
                      [ "$_step" -lt 300 ] && _step=300
                      [ "$_step" -gt 2500 ] && _step=2500
                    fi
                  fi
                  _new_delta=$((_cur_delta + _step))
                  [ "$_new_delta" -gt 18500 ] && _new_delta=18500
                  echo "$_new_delta" > "$SC/smart_ichg" 2>/dev/null || true
                  printf '%s\n' "$_new_delta" > "$STATE/smart_delta_ma" 2>/dev/null
                  _ca_chan="ichg_limit+smart_ichg"
                # 4. 欠冲 / 塌陷快速释放
                elif [ "$_cur_delta" -gt 0 ] && [ "$_cur_ma" -lt $((_eff_ma - 400)) ]; then
                  _err=$((_eff_ma - _cur_ma))
                  if [ "$_cur_ma" -lt 1500 ]; then
                    _step=$((_cur_delta / 2))
                    [ "$_step" -lt 3000 ] && _step=3000
                    rm -f "$STATE/smart_imax_est" 2>/dev/null
                  else
                    _step=$((_err * 3 / 4))
                    [ "$_step" -lt 400 ] && _step=400
                    [ "$_step" -gt 3500 ] && _step=3500
                  fi
                  _new_delta=$((_cur_delta - _step))
                  [ "$_new_delta" -lt 0 ] && _new_delta=0
                  echo "$_new_delta" > "$SC/smart_ichg" 2>/dev/null || true
                  printf '%s\n' "$_new_delta" > "$STATE/smart_delta_ma" 2>/dev/null
                  [ "$_new_delta" -gt 0 ] && _ca_chan="ichg_limit+smart_ichg"
                elif [ "$_cur_delta" -gt 0 ]; then
                  _ca_chan="ichg_limit+smart_ichg"
                fi
              fi
              printf '%s\n' "$_cur_ma" > "$STATE/smart_prev_ma" 2>/dev/null
            elif [ -w "$SC/smart_ichg" ]; then
              echo 0 > "$SC/smart_ichg" 2>/dev/null || true
              rm -f "$STATE/smart_delta_ma" "$STATE/smart_prev_ma" "$STATE/smart_imax_est" 2>/dev/null
            fi
          fi
          ;;
      esac
    fi
  fi

  # Tier 3: 旧平台 smart_ichg 兜底
  if [ "$_ca_ok" = "0" ] && [ -w "$SC/smart_ichg" ]; then
    if echo "$_ca_ma" > "$SC/smart_ichg" 2>/dev/null; then
      _ca_ok=1
      _ca_chan="smart_ichg"
    fi
  fi

  if [ "$_ca_ok" = "1" ]; then
    printf '%s\n' "$_ca_w" > "$STATE/applied_w" 2>/dev/null
    printf '%s\n' "$_ca_ma" > "$STATE/applied_ma" 2>/dev/null
    printf '%s\n' "$_ca_chan" > "$STATE/applied_chan" 2>/dev/null
    return 0
  fi
  return 1
}

pss_state() {
  _ps_out=$(pm list packages -d com.miui.securitycenter 2>/dev/null)
  if [ -n "$_ps_out" ]; then
    _ps_res="disabled"
  elif dumpsys package com.miui.securitycenter 2>/dev/null | awk '
    /disabledComponents:/ { in_dis = 1; next }
    /enabledComponents:|queriesPackages:|dexopt:|User [0-9]+:/ { in_dis = 0 }
    in_dis && /com\.miui\.powercenter\.provider\.PowerSaveService/ { found = 1; exit }
    END { exit (found ? 0 : 1) }
  '; then
    _ps_res="disabled"
  else
    _ps_res="enabled"
  fi
  printf '%s\n' "$_ps_res" > "$STATE/pss_state" 2>/dev/null
  printf '%s\n' "$_ps_res"
}

pss_state_cached() {
  if [ -r "$STATE/pss_state" ]; then
    read -r _psc_v < "$STATE/pss_state" 2>/dev/null
    case "$_psc_v" in
      enabled|disabled) printf '%s\n' "$_psc_v"; return 0 ;;
    esac
  fi
  pss_state
}

pss_apply_tick() {
  _pa_mode=$(norm_pss_mode "$(cfg_get pss_mode dynamic)")
  _pa_low=$(clamp_int "$(cfg_get pss_low_soc 25)" 15 35 25)
  _pa_hyst=$((_pa_low + 5))
  _pa_soc=$(read_num "$BAT/capacity" 50)
  _pa_unlock=$(cfg_get unlock_enable 1)
  _pa_by=$(cat "$STATE/pss_disabled_by_bch" 2>/dev/null)

  if [ "$_pa_unlock" != "1" ] || [ "$_pa_mode" = "off" ]; then
    if [ "$_pa_by" = "1" ]; then
      if pm enable "$PSS" >/dev/null 2>&1; then
        rm -f "$STATE/pss_disabled_by_bch" 2>/dev/null
        printf 'enabled\n' > "$STATE/pss_state" 2>/dev/null
        bch_log "[低电保护] 已恢复系统服务（可正常查看电池健康度）"
      else
        bch_log "[低电保护·失败] 恢复系统服务失败，请重启手机后重试"
      fi
    else
      pss_state >/dev/null
    fi
    return 0
  fi

  if [ "$_pa_mode" = "always_disable" ]; then
    if [ "$_pa_by" != "1" ]; then
      if pm disable "$PSS" >/dev/null 2>&1; then
        printf '1\n' > "$STATE/pss_disabled_by_bch" 2>/dev/null
        printf 'disabled\n' > "$STATE/pss_state" 2>/dev/null
        bch_log "[低电保护] 已始终开启低电防锁容"
      else
        bch_log "[低电保护·失败] 开启低电防锁容失败，请检查系统权限"
      fi
    fi
    return 0
  fi

  if [ "$_pa_soc" -le "$_pa_low" ]; then
    if [ "$_pa_by" != "1" ]; then
      if pm disable "$PSS" >/dev/null 2>&1; then
        printf '1\n' > "$STATE/pss_disabled_by_bch" 2>/dev/null
        printf 'disabled\n' > "$STATE/pss_state" 2>/dev/null
        bch_log "[低电保护] 电量 ${_pa_soc}% 已低于 ${_pa_low}%，已临时开启防锁容"
      else
        bch_log "[低电保护·失败] 低电量开启防锁容失败（当前 ${_pa_soc}%）"
      fi
    fi
  elif [ "$_pa_soc" -ge "$_pa_hyst" ]; then
    if [ "$_pa_by" = "1" ]; then
      if pm enable "$PSS" >/dev/null 2>&1; then
        rm -f "$STATE/pss_disabled_by_bch" 2>/dev/null
        printf 'enabled\n' > "$STATE/pss_state" 2>/dev/null
        bch_log "[低电保护] 电量回升至 ${_pa_soc}%，已恢复系统电池健康度显示"
      else
        bch_log "[低电保护·失败] 恢复系统健康度服务失败（当前 ${_pa_soc}%）"
      fi
    else
      [ -r "$STATE/pss_state" ] || pss_state >/dev/null
    fi
  fi
}

kick_daemon() {
  ensure_dirs
  printf '1\n' > "$STATE/force_apply" 2>/dev/null
}

# 放宽系统温控（仅插电且未停充时调用；退出/拔电/停充/卸载必须还原）
therm_relax_apply() {
  _tr_mode="${1:-aggressive}"
  if [ ! -f "$STATE/therm_relaxed" ]; then
    _tr_orig=$(read_num "$TM_SCONFIG" 0)
    [ "$_tr_orig" = "10" ] && _tr_orig=0
    printf '%s\n' "$_tr_orig" > "$STATE/orig_sconfig" 2>/dev/null
    printf '1\n' > "$STATE/therm_relaxed" 2>/dev/null
    if [ "$_tr_mode" = "screen" ]; then
      bch_log "[系统温控] 已放宽系统亮屏限流（sconfig=10，仍保留本模块控温与高温停充）"
    else
      bch_log "[系统温控] 已关闭软件温控并放宽系统温控（sconfig=10，无软件高温停充，风险自担）"
    fi
  fi
  if [ -w "$TM_SCONFIG" ] && [ "$(read_num "$TM_SCONFIG" 0)" != "10" ]; then
    echo 10 > "$TM_SCONFIG" 2>/dev/null || true
  fi
  for _tr_n in "$TM_CHG_TEMP" "$CHG_CTRL_LIM" "$WIRED_CTRL_LIM"; do
    if [ -w "$_tr_n" ] && [ "$(read_num "$_tr_n" 0)" != "0" ]; then
      echo 0 > "$_tr_n" 2>/dev/null || true
    fi
  done
}

# 检查去老化配置是否已在全局命名空间挂载（兼容临时 Root 隔离命名空间）
baa_is_mounted() {
  if [ -r /proc/1/mounts ] && grep -F " $BAA_TGT " /proc/1/mounts >/dev/null 2>&1; then
    return 0
  fi
  grep -F " $BAA_TGT " /proc/mounts >/dev/null 2>&1
}

# 诊断去老化挂载状态，供 ctl.sh / WebUI 显示具体原因与解决办法
baa_diagnose() {
  BAA_STATE="not_mounted"
  BAA_CODE="not_mounted"
  BAA_HINT=""

  if baa_is_mounted; then
    BAA_STATE="active"
    BAA_CODE="active"
    return 0
  fi

  if [ "$(cfg_get unlock_enable 1)" != "1" ]; then
    BAA_STATE="disabled"
    BAA_CODE="disabled"
    return 0
  fi

  if [ ! -f "$BAA_TGT" ]; then
    BAA_STATE="no_target"
    BAA_CODE="no_target"
    if [ -e "$FV_NODE" ] && pid_file_alive "$STATE/fv_guard.pid"; then
      BAA_HINT="没有目标机型配置文件（该机型无 BAA 锁容，无需挂载）；实时防降压守护已生效，其余充电功能正常"
    else
      BAA_HINT="没有目标机型配置文件（该机型无 BAA 锁容，无需挂载）；其余充电控制功能不受影响"
    fi
    return 0
  fi

  if [ -s "$STATE/baa_fail_code" ]; then
    _bd_code=$(read_str "$STATE/baa_fail_code" "mount_fail")
    _bd_detail=$(read_str "$STATE/baa_fail_detail" "未知错误")
    BAA_STATE="fail"
    BAA_CODE="$_bd_code"
    case "$_bd_code" in
      perm_denied)
        BAA_HINT="挂载被系统拦截（${_bd_detail}）：临时 Root 可能未完整修补 SELinux 或挂载权限，建议使用完整 Root（KernelSU/SukiSU/APatch）重启后生效"
        ;;
      ro_fs)
        BAA_HINT="挂载失败（${_bd_detail}）：目标分区受只读保护，请检查 Root 挂载配置或重启后重试"
        ;;
      no_nsenter)
        BAA_HINT="挂载失败（${_bd_detail}）：当前环境缺少 nsenter 无法切入全局命名空间，请更新 Root 管理器或重启后重试"
        ;;
      hash_mismatch)
        BAA_HINT="挂载后内容校验不一致已自动回滚：请将「电池解容」开关关一下再重新打开，或重启手机"
        ;;
      *)
        BAA_HINT="挂载失败（${_bd_detail}）：请将「电池解容」开关关一下再重新打开，或查看下方「日志」"
        ;;
    esac
    return 0
  fi

  BAA_STATE="not_mounted"
  BAA_CODE="not_mounted"
  BAA_HINT="尚未挂载（常见于临时 Root 未跑开机脚本）：点上方「一键启动」或将「电池解容」开关关一下再打开即可"
}

therm_relax_restore() {
  [ -f "$STATE/therm_relaxed" ] || return 0
  _tr_orig=$(read_num "$STATE/orig_sconfig" 0)
  [ "$_tr_orig" = "10" ] && _tr_orig=0
  if [ -w "$TM_SCONFIG" ]; then
    echo "$_tr_orig" > "$TM_SCONFIG" 2>/dev/null || true
  fi
  rm -f "$STATE/therm_relaxed" "$STATE/orig_sconfig" 2>/dev/null
  bch_log "[系统温控] 已恢复系统默认温控（sconfig=${_tr_orig}）"
}

read_mah_node() {
  _rm_v=$(read_num "$1" 0)
  if [ "$_rm_v" -gt 100000 ]; then
    _rm_v=$((_rm_v / 1000))
  fi
  if [ "$_rm_v" -lt 1000 ] || [ "$_rm_v" -gt 20000 ]; then
    printf '0\n'
  else
    printf '%s\n' "$_rm_v"
  fi
}

# 读取锁容前/解锁后容量对比（仅供参考，纯 POSIX 整数运算）
read_cap_compare() {
  CAP_DESIGN_MAH=0
  CAP_FCC_MAH=0
  CAP_QMAX_MAH=0
  CAP_CYCLE=0
  CAP_SOH=0
  CAP_FV_MV=0
  CAP_LOCKED_MAH=0
  CAP_UNLOCKED_MAH=0
  CAP_GAIN_MAH=0
  CAP_MODE="none"
  CAP_BASIS=""

  CAP_DESIGN_MAH=$(read_mah_node "$BAT/charge_full_design")
  [ "$CAP_DESIGN_MAH" = "0" ] && CAP_DESIGN_MAH=$(read_mah_node /sys/class/xm_power/fg_master/design_capacity)

  CAP_FCC_MAH=$(read_mah_node "$BAT/charge_full")
  [ "$CAP_FCC_MAH" = "0" ] && CAP_FCC_MAH=$(read_mah_node /sys/class/xm_power/fg_master/charger_full)
  [ "$CAP_FCC_MAH" = "0" ] && CAP_FCC_MAH=$(read_mah_node /sys/class/power_supply/bms/charge_full)

  CAP_QMAX_MAH=$(read_mah_node /sys/class/xm_power/fg_master/qmax)

  CAP_CYCLE=$(read_num "$BAT/cycle_count" 0)
  [ "$CAP_CYCLE" = "0" ] && CAP_CYCLE=$(read_num /sys/class/xm_power/fg_master/cyclecount 0)
  [ "$CAP_CYCLE" -lt 0 ] && CAP_CYCLE=0

  CAP_SOH=$(read_num /sys/class/xm_power/fg_master/soh 0)
  [ "$CAP_SOH" = "0" ] && CAP_SOH=$(read_num /sys/class/qcom-battery/soh 0)
  if [ "$CAP_SOH" = "0" ] && [ "$CAP_FCC_MAH" -gt 0 ] && [ "$CAP_DESIGN_MAH" -gt 0 ]; then
    CAP_SOH=$((CAP_FCC_MAH * 100 / CAP_DESIGN_MAH))
  fi
  if [ "$CAP_SOH" -lt 0 ] || [ "$CAP_SOH" -gt 120 ]; then
    CAP_SOH=0
  fi

  _cc_fv_live=$(read_num "$FV_NODE" 0)
  [ "$_cc_fv_live" -lt 0 ] && _cc_fv_live=0
  _cc_fv_def=$(read_num "$STATE/fv_default" 0)
  [ "$_cc_fv_def" -lt 0 ] && _cc_fv_def=0
  CAP_FV_MV="$_cc_fv_live"
  [ "$_cc_fv_def" -gt "$CAP_FV_MV" ] && CAP_FV_MV="$_cc_fv_def"

  [ "$CAP_FCC_MAH" -gt 0 ] || return 0

  _cc_unlock=$(cfg_get unlock_enable 1)
  _cc_base_file="$PERSIST/cap_baseline_fcc"
  _cc_base=0
  if [ -r "$_cc_base_file" ]; then
    _cc_base=$(read_mah_node "$_cc_base_file")
  fi
  if [ "$_cc_base" = "0" ]; then
    ensure_dirs
    printf '%s\n' "$CAP_FCC_MAH" > "$_cc_base_file" 2>/dev/null || true
    _cc_base="$CAP_FCC_MAH"
  elif [ "$_cc_unlock" = "0" ] && [ "$_cc_fv_live" -gt 0 ]; then
    printf '%s\n' "$CAP_FCC_MAH" > "$_cc_base_file" 2>/dev/null || true
    _cc_base="$CAP_FCC_MAH"
  fi

  _cc_ref="$CAP_DESIGN_MAH"
  [ "$_cc_ref" -le 0 ] && _cc_ref="$CAP_FCC_MAH"
  _cc_max_gain=$((_cc_ref * 10 / 100))
  _cc_fv_gain=0
  if [ "$CAP_FV_MV" -gt 0 ]; then
    # 按经验物理关系保守估算：每 10mV 满充降压约影响 1.2% 可用容量
    _cc_fv_gain=$((CAP_FCC_MAH * CAP_FV_MV * 12 / 10000))
    [ "$_cc_fv_gain" -gt "$_cc_max_gain" ] && _cc_fv_gain="$_cc_max_gain"
  fi

  if [ "$_cc_unlock" = "1" ] && [ "$_cc_base" -gt 1000 ] && [ "$CAP_FCC_MAH" -gt $((_cc_base + 30)) ]; then
    CAP_MODE="measured"
    CAP_LOCKED_MAH="$_cc_base"
    CAP_UNLOCKED_MAH="$CAP_FCC_MAH"
    CAP_BASIS="实测满充容量提升"
  elif [ "$CAP_FV_MV" -gt 0 ]; then
    CAP_MODE="estimated"
    CAP_LOCKED_MAH="$CAP_FCC_MAH"
    CAP_UNLOCKED_MAH=$((CAP_FCC_MAH + _cc_fv_gain))
    if [ "$CAP_QMAX_MAH" -gt 0 ] && [ "$CAP_UNLOCKED_MAH" -gt "$CAP_QMAX_MAH" ]; then
      CAP_UNLOCKED_MAH="$CAP_QMAX_MAH"
    fi
    if [ "$CAP_DESIGN_MAH" -gt 0 ] && [ "$CAP_UNLOCKED_MAH" -gt "$CAP_DESIGN_MAH" ]; then
      CAP_UNLOCKED_MAH="$CAP_DESIGN_MAH"
    fi
    if [ "$_cc_unlock" = "1" ]; then
      CAP_BASIS="已拦截 -${CAP_FV_MV}mV 降压，完整充放 1~2 次后自学习更新"
    else
      CAP_BASIS="当前降压 -${CAP_FV_MV}mV，开启解容后预计释放"
    fi
  else
    CAP_MODE="none"
    CAP_LOCKED_MAH="$CAP_FCC_MAH"
    CAP_UNLOCKED_MAH="$CAP_FCC_MAH"
    CAP_BASIS="当前未检测到降压锁容"
  fi

  CAP_GAIN_MAH=$((CAP_UNLOCKED_MAH - CAP_LOCKED_MAH))
  [ "$CAP_GAIN_MAH" -lt 0 ] && CAP_GAIN_MAH=0
}
