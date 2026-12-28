#!/system/bin/sh
# 电池充电助手 唯一白名单 CLI & WebUI 后端接口

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
. "$MODDIR/bin/lib_common.sh"

ensure_dirs
cfg_ensure

print_status() {
  _temp=$(read_num "$BAT/temp" 0)
  _soc=$(read_num "$BAT/capacity" 0)
  _vmv=$(read_voltage_mv)
  _ima_raw=$(read_current_ma)
  _ima=$(abs_val "$_ima_raw")
  _status=$(read_str "$BAT/status" "Unknown")
  _usb_on=$(read_num "$USB/online" 0)
  _wls_on=$(read_num "$WLS/online" 0)
  _real_type=$(read_protocol_cn)
  _pmax=$(read_num "$CC/power_max" 0)
  if [ "$_pmax" = "0" ]; then
    _pmax=$(read_num /sys/class/xm_power/typec/apdo_max 0)
    [ "$_pmax" = "0" ] && _pmax=$(read_num /sys/class/qcom-battery/apdo_max 0)
  fi
  if [ "$(cfg_get freepps_enable 1)" = "1" ] && [ "$_pmax" -ge 90 ] && [ "$_pmax" -lt 100 ]; then
    case "$_real_type" in
      PPS|MiPPS) _real_type="PPS"; _pmax=100 ;;
    esac
  fi
  _pd_v=$(read_num "$PD_QCOM" -1)
  [ "$_pd_v" = "-1" ] && _pd_v=$(read_num "$PD_XM" -1)
  [ "$_pd_v" = "-1" ] && _pd_v=$(read_num "$PD_SUBPMIC" -1)
  [ "$_pd_v" = "-1" ] && _pd_v=$(read_num "$PD_MTK" -1)

  _pw_mw=$((_vmv * _ima / 1000))
  _user_susp=0
  chg_is_user_suspended && _user_susp=1
  _t_stop=$(read_num "$STATE/temp_stopped" 0)
  _s_stop=$(read_num "$STATE/soc_stopped" 0)
  _mod_susp=$(read_num "$STATE/module_suspended" 0)

  calc_target
  read_cap_compare

  _d_run=0; pid_file_alive "$STATE/daemon.pid" && _d_run=1
  _fv_run=0; pid_file_alive "$STATE/fv_guard.pid" && _fv_run=1
  baa_diagnose
  _pss_st=$(pss_state_cached)
  _csv_cnt=0
  _csv_soc_delta=0
  _csv_soc_start=0
  _csv_soc_end=0
  if [ -r "$CSV" ]; then
    _csv_meta=$(awk -F',' '
      NR == 1 || NF < 5 { next }
      {
        s = $5 + 0
        c++
        if (c == 1) { first = s; mn = s; mx = s }
        if (s < mn) mn = s
        if (s > mx) mx = s
        last = s
      }
      END {
        if (c == 0) print "0 0 0 0"
        else printf "%d %d %d %d\n", c, mx - mn, first, last
      }
    ' "$CSV" 2>/dev/null)
    set -- $_csv_meta
    _csv_cnt="${1:-0}"
    _csv_soc_delta="${2:-0}"
    _csv_soc_start="${3:-0}"
    _csv_soc_end="${4:-0}"
    case "$_csv_cnt" in ''|*[!0-9]*) _csv_cnt=0 ;; esac
    case "$_csv_soc_delta" in ''|*[!0-9]*) _csv_soc_delta=0 ;; esac
    case "$_csv_soc_start" in ''|*[!0-9]*) _csv_soc_start=0 ;; esac
    case "$_csv_soc_end" in ''|*[!0-9]*) _csv_soc_end=0 ;; esac
  fi

  printf 'temp_deci=%s\n' "$_temp"
  printf 'soc=%s\n' "$_soc"
  printf 'voltage_mv=%s\n' "$_vmv"
  printf 'current_ma=%s\n' "$_ima"
  printf 'power_mw=%s\n' "$_pw_mw"
  printf 'bat_status=%s\n' "$_status"
  printf 'usb_online=%s\n' "$_usb_on"
  printf 'wls_online=%s\n' "$_wls_on"
  printf 'real_type=%s\n' "$_real_type"
  printf 'power_max_w=%s\n' "$_pmax"
  printf 'pd_verified=%s\n' "$_pd_v"
  printf 'user_suspended=%s\n' "$_user_susp"
  printf 'module_suspended=%s\n' "$_mod_susp"
  printf 'temp_stopped=%s\n' "$_t_stop"
  printf 'soc_stopped=%s\n' "$_s_stop"
  printf 'cap_w=%s\n' "$CALC_W"
  printf 'cap_max_w=%s\n' "$CALC_MAX_W"
  printf 'cap_reason=%s\n' "$CALC_CAP_REASON"
  printf 'cap_unlimited=%s\n' "$CALC_UNLIMITED"
  printf 'daemon_running=%s\n' "$_d_run"
  printf 'fv_running=%s\n' "$_fv_run"
  printf 'baa_state=%s\n' "$BAA_STATE"
  printf 'baa_code=%s\n' "$BAA_CODE"
  printf 'baa_hint=%s\n' "$BAA_HINT"
  printf 'pss_state=%s\n' "$_pss_st"
  printf 'dev_code=%s\n' "$DEV_CODE"
  printf 'dev_name=%s\n' "$DEV_NAME"

  printf 'profile=%s\n' "$(norm_profile "$(cfg_get profile balanced)")"
  printf 'manual_power_w=%s\n' "$(clamp_int "$(cfg_get manual_power_w 45)" 15 100 45)"
  printf 'temp_stop_enable=%s\n' "$(cfg_get temp_stop_enable 1)"
  printf 'temp_stop_c=%s\n' "$(clamp_int "$(cfg_get temp_stop_c 46)" 35 55 46)"
  printf 'temp_resume_c=%s\n' "$(clamp_int "$(cfg_get temp_resume_c 41)" 30 52 41)"
  printf 'soc_stop_enable=%s\n' "$(cfg_get soc_stop_enable 0)"
  printf 'soc_stop_pct=%s\n' "$(clamp_int "$(cfg_get soc_stop_pct 85)" 60 98 85)"
  printf 'soc_resume_pct=%s\n' "$(clamp_int "$(cfg_get soc_resume_pct 80)" 50 95 80)"
  printf 'freepps_enable=%s\n' "$(cfg_get freepps_enable 1)"
  printf 'unlock_enable=%s\n' "$(cfg_get unlock_enable 1)"
  printf 'cloud_guard_enable=%s\n' "$(cfg_get cloud_guard_enable 1)"
  printf 'pss_mode=%s\n' "$(norm_pss_mode "$(cfg_get pss_mode dynamic)")"
  printf 'pss_low_soc=%s\n' "$(clamp_int "$(cfg_get pss_low_soc 25)" 15 35 25)"
  printf 'csv_log_enable=%s\n' "$(cfg_get csv_log_enable 0)"
  printf 'csv_count=%s\n' "$_csv_cnt"
  printf 'csv_soc_delta=%s\n' "$_csv_soc_delta"
  printf 'csv_soc_start=%s\n' "$_csv_soc_start"
  printf 'csv_soc_end=%s\n' "$_csv_soc_end"
  printf 'therm_relax_enable=%s\n' "$(cfg_get therm_relax_enable 0)"
  printf 'screen_therm_relax_enable=%s\n' "$(cfg_get screen_therm_relax_enable 1)"
  printf 'smooth_enable=%s\n' "$(cfg_get smooth_enable 1)"
  printf 'therm_relaxed=%s\n' "$([ -f "$STATE/therm_relaxed" ] && echo 1 || echo 0)"
  printf 'cap_design_mah=%s\n' "$CAP_DESIGN_MAH"
  printf 'cap_fcc_mah=%s\n' "$CAP_FCC_MAH"
  printf 'cap_qmax_mah=%s\n' "$CAP_QMAX_MAH"
  printf 'cap_cycle=%s\n' "$CAP_CYCLE"
  printf 'cap_soh=%s\n' "$CAP_SOH"
  printf 'cap_fv_mv=%s\n' "$CAP_FV_MV"
  printf 'cap_locked_mah=%s\n' "$CAP_LOCKED_MAH"
  printf 'cap_unlocked_mah=%s\n' "$CAP_UNLOCKED_MAH"
  printf 'cap_gain_mah=%s\n' "$CAP_GAIN_MAH"
  printf 'cap_mode=%s\n' "$CAP_MODE"
  printf 'cap_basis=%s\n' "$CAP_BASIS"
}

print_summary() {
  _s_temp=$(read_num "$BAT/temp" 0)
  _s_soc=$(read_num "$BAT/capacity" 0)
  _s_vmv=$(read_voltage_mv)
  _s_ima=$(abs_val "$(read_current_ma)")
  _s_pw=$((_s_vmv * _s_ima / 1000))
  _s_w1=$((_s_pw / 1000))
  _s_w2=$(( (_s_pw % 1000) / 100 ))
  _s_bstat=$(read_str "$BAT/status" "Unknown")
  _s_plug=0
  if [ "$(read_num "$USB/online" 0)" = "1" ] || [ "$(read_num "$WLS/online" 0)" = "1" ]; then
    _s_plug=1
  fi
  _s_ususp=0
  chg_is_user_suspended && _s_ususp=1
  _s_tstop=$(read_num "$STATE/temp_stopped" 0)
  _s_sstop=$(read_num "$STATE/soc_stopped" 0)
  _s_msusp=$(read_num "$STATE/module_suspended" 0)
  _s_sign=""
  if [ "$_s_ususp" = "1" ] || [ "$_s_msusp" = "1" ] || [ "$_s_tstop" = "1" ] || [ "$_s_sstop" = "1" ] || { [ "$_s_plug" = "1" ] && { [ "$_s_bstat" = "Not charging" ] || [ "$_s_bstat" = "Full" ]; }; }; then
    _s_pr=""
    [ "$_s_tstop" = "1" ] && _s_pr="温度达停充线"
    if [ "$_s_sstop" = "1" ]; then
      _s_pr="${_s_pr:+${_s_pr}、}电量达上限"
    fi
    if [ -z "$_s_pr" ]; then
      if [ "$_s_ususp" = "1" ] || [ "$_s_msusp" = "1" ]; then
        _s_pr="策略/手动停充"
      elif [ "$_s_bstat" = "Full" ]; then
        _s_pr="已充满"
      else
        _s_pr="系统暂停"
      fi
    fi
    _s_state_cn="充电暂停（${_s_pr}）"
    [ "$_s_bstat" = "Discharging" ] && _s_sign="-"
  elif [ "$_s_bstat" = "Charging" ]; then
    _s_state_cn="充电中"
  else
    _s_state_cn="耗电中"
    _s_sign="-"
  fi
  _s_w_str="${_s_w1}.${_s_w2}"
  _s_w_disp="${_s_w_str}W"
  _s_i_disp="${_s_ima}mA"
  if [ "$_s_sign" = "-" ]; then
    [ "$_s_w_str" != "0.0" ] && _s_w_disp="-${_s_w_str}W"
    [ "$_s_ima" -gt 0 ] 2>/dev/null && _s_i_disp="-${_s_ima}mA"
  fi
  _p_cn=$(profile_cn "$(cfg_get profile balanced)")
  calc_target
  read_cap_compare
  baa_diagnose
  case "$BAA_STATE" in
    active) _baa_cn="已生效" ;;
    disabled) _baa_cn="已关闭" ;;
    no_target) _baa_cn="没有目标机型配置文件" ;;
    fail) _baa_cn="挂载受限" ;;
    *) _baa_cn="未挂载（需开关一次）" ;;
  esac
  echo "=== 电池充电助手 v1.0.7-平滑开关与精准容量估算 ==="
  if [ -n "$DEV_NAME" ] && [ "$DEV_NAME" != "$DEV_CODE" ]; then
    echo "设备: ${DEV_NAME} (${DEV_CODE}) | 电量: ${_s_soc}% | 温度: $(fmt_temp "$_s_temp")"
  else
    echo "设备: $DEV_CODE | 电量: ${_s_soc}% | 温度: $(fmt_temp "$_s_temp")"
  fi
  echo "状态: ${_s_state_cn} | 实时: ${_s_w_disp} | ${_s_i_disp} | ${_s_vmv}mV"
  if [ "$_s_state_cn" = "充电中" ]; then
    echo "模式: ${_p_cn} | 当前上限: $([ "$CALC_UNLIMITED" = "1" ] && echo "全速（${CALC_CAP_REASON}）" || echo "${CALC_W}W/${CALC_MAX_W}W（${CALC_CAP_REASON}）")"
  else
    echo "模式: ${_p_cn}（峰值 $([ "$CALC_UNLIMITED" = "1" ] && echo "全速" || echo "${CALC_MAX_W}W")）"
  fi
  if [ "$CAP_FCC_MAH" -gt 0 ]; then
    if [ "$CAP_MODE" = "measured" ]; then
      echo "容量参考: 锁容前 ${CAP_LOCKED_MAH}mAh -> 实测解锁后 ${CAP_UNLOCKED_MAH}mAh（+${CAP_GAIN_MAH}mAh，仅供参考）"
    else
      echo "容量参考: 当前满充 ${CAP_LOCKED_MAH}mAh -> 预计解锁 ${CAP_UNLOCKED_MAH}mAh（+${CAP_GAIN_MAH}mAh，仅供参考）"
    fi
  fi
  echo "电量上限: $([ "$(cfg_get soc_stop_enable 0)" = "1" ] && echo "开（停$(cfg_get soc_stop_pct 85)% / 恢$(cfg_get soc_resume_pct 80)%）" || echo "关")"
  echo "公版PPS: $([ "$(cfg_get freepps_enable 1)" = "1" ] && echo "开" || echo "关") | 电池解容: ${_baa_cn}"
  echo "后台守护: $(pid_file_alive "$STATE/daemon.pid" && echo "运行中" || echo "未启动") | 低电防锁容: $([ "$(pss_state)" = "disabled" ] && echo "保护生效中" || echo "待命中")"
}

do_self_check() {
  echo "【系统自检报告】"
  echo "1. 停充锁：$(chg_is_user_suspended && echo '当前被暂停充电（可点上方「立即解除」）' || echo '正常（未锁定）')"
  echo "2. 充电控制通道："
  for _item in \
    "$CI/power_limit:功率限制" \
    "$CI/ichg_limit:电流限制" \
    "$CI/iin_limit:输入限流" \
    "$CI/input_suspend:停充控制" \
    "$SC/smart_ichg:智能限流" \
    "$FV_NODE:满充电压保护" \
    "$PD_QCOM:公版PPS验证" \
    "$PD_XM:PPS协议认证"; do
    _n=${_item%%:*}
    _label=${_item#*:}
    if [ -w "$_n" ]; then echo "   [正常] ${_label}"
    elif [ -e "$_n" ]; then echo "   [受限] ${_label}（只读）"
    else echo "   [缺失] ${_label}（当前内核无此接口）"
    fi
  done
  for _item in "$PD_SUBPMIC:玄戒PPS验证" "$PD_MTK:联发科PPS验证" "$TM_SCONFIG:系统场景温控" "$TM_CHG_TEMP:系统充电温控"; do
    _n=${_item%%:*}
    _label=${_item#*:}
    if [ -e "$_n" ]; then
      if [ -w "$_n" ]; then echo "   [正常] ${_label}"
      else echo "   [受限] ${_label}（只读）"
      fi
    fi
  done
  echo "3. 后台服务：充电守护=$(pid_file_alive "$STATE/daemon.pid" && echo '运行中' || echo '未启动') | 电压保护=$(pid_file_alive "$STATE/fv_guard.pid" && echo '运行中' || echo '未启动')"
  baa_diagnose
  case "$BAA_STATE" in
    active) _baa_cn="已生效" ;;
    disabled) _baa_cn="已关闭" ;;
    no_target) _baa_cn="没有目标机型配置文件" ;;
    fail) _baa_cn="挂载受限" ;;
    *) _baa_cn="未挂载" ;;
  esac
  echo "4. 电池解容：去老化配置=${_baa_cn} | 低电防锁容=$([ "$(pss_state)" = "disabled" ] && echo '保护生效中' || echo '待命中')"
  [ -n "$BAA_HINT" ] && echo "   说明：${BAA_HINT}"
  _ts=$(clamp_int "$(cfg_get temp_stop_c 46)" 35 55 46)
  _tr=$(clamp_int "$(cfg_get temp_resume_c 41)" 30 52 41)
  _ss=$(clamp_int "$(cfg_get soc_stop_pct 85)" 60 98 85)
  _sr=$(clamp_int "$(cfg_get soc_resume_pct 80)" 50 95 80)
  echo "5. 保护阈值：手动温度 停${_ts}°C/恢${_tr}°C $([ "$_tr" -le $((_ts - 2)) ] && echo '[正常]' || echo '[异常]') | 电量上限 停${_ss}%/恢${_sr}% $([ "$_sr" -le $((_ss - 3)) ] && echo '[正常]' || echo '[异常]')"
  echo "6. 当前日志：$([ -f "$LOG" ] && wc -c < "$LOG" || echo 0) 字节（上限 $((LOG_MAX_BYTES / 1024))KB）"
  _csv_cnt=0
  _csv_soc_delta=0
  _csv_soc_start=0
  _csv_soc_end=0
  if [ -r "$CSV" ]; then
    _csv_meta=$(awk -F',' '
      NR == 1 || NF < 5 { next }
      {
        s = $5 + 0
        c++
        if (c == 1) { first = s; mn = s; mx = s }
        if (s < mn) mn = s
        if (s > mx) mx = s
        last = s
      }
      END {
        if (c == 0) print "0 0 0 0"
        else printf "%d %d %d %d\n", c, mx - mn, first, last
      }
    ' "$CSV" 2>/dev/null)
    set -- $_csv_meta
    _csv_cnt="${1:-0}"
    _csv_soc_delta="${2:-0}"
    _csv_soc_start="${3:-0}"
    _csv_soc_end="${4:-0}"
    case "$_csv_cnt" in ''|*[!0-9]*) _csv_cnt=0 ;; esac
    case "$_csv_soc_delta" in ''|*[!0-9]*) _csv_soc_delta=0 ;; esac
    case "$_csv_soc_start" in ''|*[!0-9]*) _csv_soc_start=0 ;; esac
    case "$_csv_soc_end" in ''|*[!0-9]*) _csv_soc_end=0 ;; esac
  fi
  echo "7. 实验数据：采集$([ "$(cfg_get csv_log_enable 0)" = "1" ] && echo '开启' || echo '关闭') | 已记录 ${_csv_cnt} 条 CSV 样本（上限 ${CSV_MAX_LINES} 条）"
  echo "8. 生效通道：$(read_str "$STATE/applied_chan" "暂无")"
  _sc_proto=$(read_protocol_cn)
  _sc_apdo=$(read_num /sys/class/xm_power/typec/apdo_max 0)
  [ "$_sc_apdo" -le 0 ] 2>/dev/null && _sc_apdo=$(read_num /sys/class/qcom-battery/apdo_max 0)
  _sc_svid=$(read_str /sys/class/xm_power/typec/strategy_pd_auth/adapter_svid "")
  [ -n "$_sc_svid" ] || _sc_svid=$(read_str /sys/class/qcom-battery/adapter_svid "无")
  _sc_vp=$(read_num /sys/class/xm_power/typec/strategy_pd_auth/verify_process -1)
  _sc_pd=$(read_num "$PD_QCOM" -1)
  [ "$_sc_pd" = "-1" ] && _sc_pd=$(read_num "$PD_XM" -1)
  [ "$_sc_pd" = "-1" ] && _sc_pd=$(read_num "$PD_SUBPMIC" -1)
  [ "$_sc_pd" = "-1" ] && _sc_pd=$(read_num "$PD_MTK" -1)
  _sc_vmv=$(read_voltage_mv)
  _sc_ima=$(read_current_ma)
  _sc_plim=$(tr '\r\n' '  ' < "$CI/power_limit" 2>/dev/null | head -c 80)
  _sc_ilim=$(tr '\r\n' '  ' < "$CI/ichg_limit" 2>/dev/null | head -c 80)
  _sc_me=$(tr '\r\n' '  ' < "$QC/mode_enable" 2>/dev/null | head -c 50)
  _sc_sichg=$(read_num "$SC/smart_ichg" 0)
  echo "9. 充电实时诊断：协议=${_sc_proto} | apdo=${_sc_apdo}W | svid=${_sc_svid} | verify_process=${_sc_vp} | pd_verifed=${_sc_pd} | ${_sc_vmv}mV/${_sc_ima}mA"
  echo "   限流投票：power_limit=[${_sc_plim:-空}] | ichg_limit=[${_sc_ilim:-空}]"
  echo "   快充通道：mode_enable=[${_sc_me:-无}] | smart_ichg=${_sc_sichg}"
  echo "   系统温控：sconfig=$(read_num "$TM_SCONFIG" NA) | charger_temp=$(read_num "$TM_CHG_TEMP" NA)"
}

case "$1" in
  status) print_status ;;
  summary) print_summary ;;
  self_check) do_self_check ;;
  logs)
    if [ -s "$LOG" ]; then tail -n 60 "$LOG"; else echo "暂无运行日志"; fi
    ;;
  csv)
    if [ -s "$CSV" ]; then
      head -n 1 "$CSV"
      tail -n +2 "$CSV" | tail -n 20
    else
      echo "暂无充电实验数据（开启采集并插电后每秒记录 1 次）"
    fi
    ;;
  csv_plot)
    [ -s "$CSV" ] || exit 0
    awk -F',' '
      NR == 1 { next }
      NF < 11 { next }
      { rows[++n] = $1 "," $8 "," $11 "," $6 "," $5 }
      END {
        if (n == 0) exit 0
        max_pts = 240
        if (n <= max_pts) {
          for (i = 1; i <= n; i++) print rows[i]
        } else {
          for (k = 0; k < max_pts; k++) {
            idx = int(k * (n - 1) / (max_pts - 1) + 0.5) + 1
            if (idx < 1) idx = 1
            if (idx > n) idx = n
            print rows[idx]
          }
        }
      }
    ' "$CSV" 2>/dev/null
    ;;
  set_csv_log)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set csv_log_enable "$_en" || exit 1
    if [ "$_en" = "1" ]; then
      csv_ensure_header
      bch_log "[设置] 充电数据采集已开启"
    else
      bch_log "[设置] 充电数据采集已关闭"
    fi
    kick_daemon
    echo "OK"
    ;;
  export_csv)
    _exp_rows=0
    if [ -f "$CSV" ]; then
      _exp_rows=$(wc -l < "$CSV" 2>/dev/null)
      case "$_exp_rows" in ''|*[!0-9]*) _exp_rows=0 ;; *) [ "$_exp_rows" -gt 0 ] && _exp_rows=$((_exp_rows - 1)) ;; esac
    fi
    if [ "$_exp_rows" -le 0 ]; then
      echo "暂无可导出的充电数据（开启采集并插电后每秒记录 1 次）"
      exit 0
    fi
    _exp_dir=/sdcard/Download
    mkdir -p "$_exp_dir" 2>/dev/null || true
    _exp_file="$_exp_dir/BatteryChargeHelper_$(date +%Y%m%d_%H%M%S).csv"
    if cp -f "$CSV" "$_exp_file" 2>/dev/null; then
      echo "已导出 ${_exp_rows} 条数据至："
      echo "$_exp_file"
    else
      echo "导出失败：无法写入 $_exp_dir"
      exit 1
    fi
    ;;
  clear_csv)
    rm -f "$CSV" 2>/dev/null
    csv_ensure_header
    echo "已清空充电实验数据"
    ;;
  resume_now)
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    printf '%s\n' "$((_now + 120))" > "$STATE/resume_cooldown_until" 2>/dev/null
    rm -f "$STATE/temp_stopped" "$STATE/soc_stopped" 2>/dev/null
    chg_suspend_set 0 "manual_resume_now" >/dev/null 2>&1 || true
    kick_daemon
    echo "已立即解除停充（2 分钟内不会重复自动停充）"
    ;;
  set_profile)
    _v=$(norm_profile "$2")
    cfg_set profile "$_v" || exit 1
    rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" "$STATE/temp_stopped" 2>/dev/null
    [ "$_v" != "aggressive" ] && [ "$(cfg_get screen_therm_relax_enable 1)" != "1" ] && therm_relax_restore
    if [ "$(cat "$STATE/soc_stopped" 2>/dev/null)" != "1" ] && chg_is_user_suspended; then
      chg_suspend_set 0 "mode_switch" >/dev/null 2>&1 || true
    fi
    kick_daemon
    bch_log "[设置] 充电模式切换为：$(profile_cn "$_v")"
    echo "OK"
    ;;
  set_therm_relax)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set therm_relax_enable "$_en" || exit 1
    if [ "$_en" = "0" ]; then
      [ "$(cfg_get screen_therm_relax_enable 1)" != "1" ] && therm_relax_restore
      bch_log "[设置] 激进档关闭温控已关闭，已恢复温控策略"
    else
      rm -f "$STATE/temp_stopped" 2>/dev/null
      if [ "$(cat "$STATE/soc_stopped" 2>/dev/null)" != "1" ] && chg_is_user_suspended; then
        chg_suspend_set 0 "temp_stop_off" >/dev/null 2>&1 || true
      fi
      bch_log "[设置] 激进档关闭温控已开启（无软件高温停充，已知晓风险并自担后果）"
    fi
    kick_daemon
    echo "OK"
    ;;
  set_screen_therm_relax)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set screen_therm_relax_enable "$_en" || exit 1
    if [ "$_en" = "0" ]; then
      if [ "$(norm_profile "$(cfg_get profile balanced)")" != "aggressive" ] || [ "$(cfg_get therm_relax_enable 0)" != "1" ]; then
        therm_relax_restore
      fi
      bch_log "[设置] 已关闭放宽系统亮屏限流，已恢复系统默认温控"
    else
      bch_log "[设置] 已开启放宽系统亮屏限流（保留本模块控温与高温停充）"
    fi
    kick_daemon
    echo "OK"
    ;;
  set_smooth)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set smooth_enable "$_en" || exit 1
    rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
    if [ "$_en" = "1" ]; then
      bch_log "[设置] 已开启自动档平滑控温"
    else
      bch_log "[设置] 已关闭自动档平滑控温（按档位峰值固定输出，保留 53°C 兜底）"
    fi
    kick_daemon
    echo "OK"
    ;;
  set_manual_power)
    _w=$(clamp_int "$2" 15 100 45)
    cfg_set manual_power_w "$_w" || exit 1
    rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
    kick_daemon
    bch_log "[设置] 手动功率上限已设为：${_w}W"
    echo "OK"
    ;;
  set_temp_enable)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set temp_stop_enable "$_en" || exit 1
    rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
    if [ "$_en" = "0" ]; then
      rm -f "$STATE/temp_stopped" 2>/dev/null
      [ "$(cat "$STATE/soc_stopped" 2>/dev/null)" != "1" ] && chg_suspend_set 0 "temp_stop_off" >/dev/null 2>&1 || true
      bch_log "[设置] 手动温控停充已关闭"
    else
      bch_log "[设置] 手动温控停充已开启"
    fi
    kick_daemon
    echo "OK"
    ;;
  set_temp)
    _ts=$(clamp_int "$2" 35 55 46)
    _tr=$(clamp_int "$3" 30 52 41)
    if [ "$_tr" -gt $((_ts - 2)) ]; then _tr=$((_ts - 2)); fi
    [ "$_tr" -lt 30 ] && _tr=30
    cfg_set temp_stop_c "$_ts" || exit 1
    cfg_set temp_resume_c "$_tr" || exit 1
    rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
    kick_daemon
    bch_log "[设置] 手动温控阈值已更新：${_ts}°C 停充，${_tr}°C 恢复"
    echo "OK"
    ;;
  set_soc_enable)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set soc_stop_enable "$_en" || exit 1
    if [ "$_en" = "0" ]; then
      rm -f "$STATE/soc_stopped" 2>/dev/null
      [ "$(cat "$STATE/temp_stopped" 2>/dev/null)" != "1" ] && chg_suspend_set 0 "soc_stop_off" >/dev/null 2>&1 || true
      bch_log "[设置] 独立电量上限已关闭"
    else
      bch_log "[设置] 独立电量上限已开启"
    fi
    kick_daemon
    echo "OK"
    ;;
  set_soc)
    _ss=$(clamp_int "$2" 60 98 85)
    _sr=$(clamp_int "$3" 50 95 80)
    if [ "$_sr" -gt $((_ss - 3)) ]; then _sr=$((_ss - 3)); fi
    [ "$_sr" -lt 50 ] && _sr=50
    cfg_set soc_stop_pct "$_ss" || exit 1
    cfg_set soc_resume_pct "$_sr" || exit 1
    kick_daemon
    bch_log "[设置] 电量上限阈值已更新：${_ss}% 停充，${_sr}% 恢复"
    echo "OK"
    ;;
  set_freepps)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set freepps_enable "$_en" || exit 1
    if [ "$_en" = "1" ]; then
      sh "$MODDIR/bin/pps_guard.sh" on >/dev/null 2>&1 || true
    else
      sh "$MODDIR/bin/pps_guard.sh" off >/dev/null 2>&1 || true
    fi
    echo "OK"
    ;;
  set_unlock)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set unlock_enable "$_en" || exit 1
    if [ "$_en" = "1" ]; then
      sh "$MODDIR/bin/baa_guard.sh" ensure >/dev/null 2>&1 || true
      sh "$MODDIR/bin/fv_guard.sh" start >/dev/null 2>&1 || true
      bch_log "[设置] 电池解容已开启"
    else
      sh "$MODDIR/bin/fv_guard.sh" stop >/dev/null 2>&1 || true
      sh "$MODDIR/bin/baa_guard.sh" umount >/dev/null 2>&1 || true
      bch_log "[设置] 电池解容已关闭"
    fi
    pss_apply_tick
    setprop ctl.restart batteryantiaging >/dev/null 2>&1 || true
    echo "OK"
    ;;
  set_cloud)
    _en="$2"; case "$_en" in 1) _en=1 ;; *) _en=0 ;; esac
    cfg_set cloud_guard_enable "$_en" || exit 1
    if [ "$_en" = "1" ]; then
      sh "$MODDIR/bin/baa_guard.sh" quarantine >/dev/null 2>&1 || true
      bch_log "[设置] 云控屏蔽已开启"
    else
      sh "$MODDIR/bin/baa_guard.sh" restore_cloud >/dev/null 2>&1 || true
      bch_log "[设置] 云控屏蔽已关闭"
    fi
    echo "OK"
    ;;
  set_pss)
    _m=$(norm_pss_mode "$2")
    _low=$(clamp_int "$3" 15 35 25)
    cfg_set pss_mode "$_m" || exit 1
    cfg_set pss_low_soc "$_low" || exit 1
    pss_apply_tick
    case "$_m" in
      dynamic) _mcn="智能动态（低于 ${_low}% 生效）" ;;
      always_disable) _mcn="始终开启" ;;
      *) _mcn="关闭" ;;
    esac
    bch_log "[设置] 低电防锁容已设为：${_mcn}"
    echo "OK"
    ;;
  init_runtime)
    ensure_dirs
    cfg_ensure
    if [ "$(cfg_get unlock_enable 1)" = "1" ]; then
      sh "$MODDIR/bin/baa_guard.sh" ensure >/dev/null 2>&1 || true
      sh "$MODDIR/bin/fv_guard.sh" start >/dev/null 2>&1 || true
    fi
    if [ "$(cfg_get freepps_enable 1)" = "1" ]; then
      sh "$MODDIR/bin/pps_guard.sh" on >/dev/null 2>&1 || true
    fi
    pss_apply_tick >/dev/null 2>&1 || true
    sh "$MODDIR/bin/daemon.sh" start >/dev/null 2>&1 || true
    kick_daemon
    bch_log "[启动] 已手动一键初始化后台服务（守护/防降压/PPS/解容）"
    echo "OK"
    ;;
  *)
    echo "用法: ctl.sh status|summary|self_check|logs|csv|csv_plot|set_csv_log|export_csv|clear_csv|resume_now|init_runtime|set_profile|set_smooth|set_therm_relax|set_screen_therm_relax|set_manual_power|set_temp_enable|set_temp|set_soc_enable|set_soc|set_freepps|set_unlock|set_cloud|set_pss"
    exit 1
    ;;
esac
