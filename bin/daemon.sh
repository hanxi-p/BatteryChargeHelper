#!/system/bin/sh
# 电池充电助手 核心单实例守护

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
. "$MODDIR/bin/lib_common.sh"

PIDFILE=$STATE/daemon.pid
TEMP_HIT=0
LAST_PLUGGED=""
TEMP_W0=""
TEMP_W1=""
TEMP_W2=""
TEMP_W3=""
LAST_TEMP_TS=0
LAST_CTRL_TS=0
LAST_FAST_TS=0
LAST_PPS_TS=0
LAST_HOUSEKEEP_TS=0

_daemon_loop() {
  ensure_dirs
  cfg_ensure

  if [ -f "$PIDFILE" ]; then
    _old=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$_old" ] && [ "$_old" != "$$" ] && pid_matches "$_old" "daemon.sh _loop"; then
      exit 0
    fi
  fi
  printf '%s\n' "$$" > "$PIDFILE" 2>/dev/null

  rm -f "$STATE/temp_stopped" "$STATE/soc_stopped" "$STATE/apply_fail_cnt" "$STATE/apply_backoff" \
        "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
  therm_relax_restore
  if chg_is_user_suspended || [ "$(cat "$STATE/module_suspended" 2>/dev/null)" = "1" ]; then
    chg_suspend_set 0 "daemon_start" >/dev/null 2>&1 || true
  fi

  trap 'therm_relax_restore; [ "$(cat "$PIDFILE" 2>/dev/null)" = "$$" ] && rm -f "$PIDFILE" 2>/dev/null; bch_log "[守护] 后台服务已停止"; exit 0' INT TERM
  bch_log "[守护] 后台充电守护已启动（PID $$）"

  while true; do
    CFG_LOADED=0
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac

    _temp=$(read_num "$BAT/temp" 300)
    _soc=$(read_num "$BAT/capacity" 50)
    _status=$(read_str "$BAT/status" "Discharging")
    _usb_on=$(read_num "$USB/online" 0)
    _wls_on=$(read_num "$WLS/online" 0)
    _user_susp=0
    chg_is_user_suspended && _user_susp=1
    _mod_susp=$(cat "$STATE/module_suspended" 2>/dev/null)
    [ "$_mod_susp" = "1" ] || _mod_susp=0

    _plugged=0
    if [ "$_usb_on" = "1" ] || [ "$_wls_on" = "1" ]; then
      _plugged=1
    else
      case "$_status" in
        Charging|Full|"Not charging") _plugged=1 ;;
      esac
    fi

    if [ "$_plugged" = "1" ]; then
      if [ "$LAST_PLUGGED" != "1" ] || [ -z "$TEMP_W0" ]; then
        TEMP_W0="$_temp"; TEMP_W1="$_temp"; TEMP_W2="$_temp"; TEMP_W3="$_temp"
        LAST_TEMP_TS="$_now"
        LAST_CTRL_TS=0
        LAST_FAST_TS=0
        rm -f "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
        if [ "$LAST_PLUGGED" != "1" ] && [ "$(cfg_get freepps_enable 1)" = "1" ]; then
          sh "$MODDIR/bin/pps_guard.sh" boost >/dev/null 2>&1 || true
          LAST_PPS_TS="$_now"
        fi
      elif [ "$LAST_TEMP_TS" -eq 0 ] || [ $((_now - LAST_TEMP_TS)) -ge 4 ]; then
        TEMP_W0="$TEMP_W1"; TEMP_W1="$TEMP_W2"; TEMP_W2="$TEMP_W3"; TEMP_W3="$_temp"
        LAST_TEMP_TS="$_now"
      fi
      _dt=$((_temp - TEMP_W0))
    else
      _dt=0
    fi

    if [ "$LAST_PLUGGED" = "1" ] && [ "$_plugged" = "0" ]; then
      TEMP_W0=""; TEMP_W1=""; TEMP_W2=""; TEMP_W3=""
      LAST_TEMP_TS=0
      LAST_CTRL_TS=0
      LAST_FAST_TS=0
      rm -f "$STATE/apply_fail_cnt" "$STATE/apply_backoff" "$STATE/last_write_ts" \
            "$STATE/therm_trim_w" "$STATE/smooth_w" "$STATE/pps_bcast_key" 2>/dev/null
      chg_clear_limits >/dev/null 2>&1 || true
      sh "$MODDIR/bin/pps_guard.sh" unplug >/dev/null 2>&1 || true
      if [ "$_mod_susp" != "1" ]; then
        rm -f "$STATE/soc_stopped" 2>/dev/null
        bch_log "[充电状态] 检测到充电器已拔出，已重置平滑控温与限流状态"
      fi
    elif [ "$_usb_on" = "0" ] && [ "$_wls_on" = "0" ] && { [ -f "$STATE/pps_bcast_key" ] || [ -f "$STATE/pps_forced" ]; }; then
      sh "$MODDIR/bin/pps_guard.sh" unplug >/dev/null 2>&1 || true
    fi
    LAST_PLUGGED="$_plugged"

    _profile_params
    _ss_en=$(cfg_get soc_stop_enable 0)
    _ss_p=$(clamp_int "$(cfg_get soc_stop_pct 85)" 5 98 85)
    _sr_p=$(clamp_int "$(cfg_get soc_resume_pct 80)" 2 95 80)
    [ "$_sr_p" -ge $((_ss_p - 2)) ] && _sr_p=$((_ss_p - 3))
    [ "$_sr_p" -lt 2 ] && _sr_p=2

    _cd_until=$(read_num "$STATE/resume_cooldown_until" 0)
    _in_cd=0
    [ "$_cd_until" -gt "$_now" ] && _in_cd=1

    # 无死锁温控停充/恢复判定（自动模式使用 53°C 极端兜底，手动模式跟随用户设定）
    _t_stopped=$(cat "$STATE/temp_stopped" 2>/dev/null)
    [ "$_t_stopped" = "1" ] || _t_stopped=0
    if [ "$_in_cd" = "1" ] || [ "$PP_STOP_C" -ge 900 ]; then
      _t_stopped=0
      TEMP_HIT=0
      rm -f "$STATE/temp_stopped" 2>/dev/null
    elif [ "$_t_stopped" = "1" ]; then
      if [ "$_temp" -le $((PP_RESUME_C * 10)) ]; then
        _t_stopped=0
        TEMP_HIT=0
        rm -f "$STATE/temp_stopped" 2>/dev/null
        bch_log "[温控恢复] 电池温度已降至 $(fmt_temp "$_temp")（≤${PP_RESUME_C}.0°C），允许恢复充电"
      fi
    else
      if [ "$_plugged" = "1" ] && [ "$_temp" -ge $((PP_STOP_C * 10)) ]; then
        TEMP_HIT=$((TEMP_HIT + 1))
        if [ "$TEMP_HIT" -ge 2 ] || [ "$_temp" -ge $(((PP_STOP_C + 1) * 10)) ]; then
          _t_stopped=1
          TEMP_HIT=0
          printf '1\n' > "$STATE/temp_stopped" 2>/dev/null
          if [ "$PP_STOP_REASON" = "emerg" ]; then
            bch_log "[极端保护] 电池温度达到 $(fmt_temp "$_temp")（≥${PP_STOP_C}.0°C），紧急暂停充电"
          else
            bch_log "[温控停充] 电池温度达到 $(fmt_temp "$_temp")（≥${PP_STOP_C}.0°C），即将暂停充电"
          fi
        fi
      else
        TEMP_HIT=0
      fi
    fi

    # 独立电量上限停充/恢复判定（所有 4 种模式均可独立使用）
    _s_stopped=$(cat "$STATE/soc_stopped" 2>/dev/null)
    [ "$_s_stopped" = "1" ] || _s_stopped=0
    if [ "$_ss_en" != "1" ] || [ "$_in_cd" = "1" ]; then
      _s_stopped=0
      rm -f "$STATE/soc_stopped" 2>/dev/null
    elif [ "$_s_stopped" = "1" ]; then
      if [ "$_soc" -le "$_sr_p" ]; then
        _s_stopped=0
        rm -f "$STATE/soc_stopped" 2>/dev/null
        bch_log "[电量恢复] 电量已降至 ${_soc}%（≤${_sr_p}%），允许恢复充电"
      fi
    else
      if [ "$_plugged" = "1" ] && [ "$_soc" -ge "$_ss_p" ]; then
        _s_stopped=1
        printf '1\n' > "$STATE/soc_stopped" 2>/dev/null
        bch_log "[电量停充] 电量达到上限 ${_soc}%（≥${_ss_p}%），即将暂停充电"
      fi
    fi

    _want_susp=0
    if [ "$_t_stopped" = "1" ] || [ "$_s_stopped" = "1" ]; then
      _want_susp=1
    fi

    if [ "$_want_susp" = "1" ]; then
      if [ "$_mod_susp" != "1" ] || [ "$_user_susp" != "1" ]; then
        _why=""
        [ "$_t_stopped" = "1" ] && _why="$PP_STOP_REASON"
        [ "$_s_stopped" = "1" ] && _why="${_why:+$_why+}soc"
        chg_suspend_set 1 "$_why" >/dev/null 2>&1 || true
      fi
    else
      if [ "$_mod_susp" = "1" ] || [ "$_user_susp" = "1" ]; then
        chg_suspend_set 0 "auto_resume" >/dev/null 2>&1 || true
        printf '1\n' > "$STATE/force_apply" 2>/dev/null
      fi
    fi

    # 系统温控放宽（激进高危关闭温控，或全档位可选放宽系统亮屏限流）
    if [ "$PP_PROF" = "aggressive" ] && [ "$(cfg_get therm_relax_enable 0)" = "1" ] && [ "$_plugged" = "1" ] && [ "$_want_susp" = "0" ]; then
      therm_relax_apply aggressive
    elif [ "$(cfg_get screen_therm_relax_enable 1)" = "1" ] && [ "$_plugged" = "1" ] && [ "$_want_susp" = "0" ]; then
      therm_relax_apply screen
    else
      therm_relax_restore
    fi

    # 闭环预测平滑功率调节
    _force=0
    if [ -f "$STATE/force_apply" ]; then
      _force=1
      rm -f "$STATE/force_apply" "$STATE/apply_fail_cnt" "$STATE/apply_backoff" \
            "$STATE/therm_trim_w" "$STATE/smooth_w" 2>/dev/null
    fi

    if [ "$_want_susp" = "0" ] && [ "$_plugged" = "1" ]; then
      _backoff=$(cat "$STATE/apply_backoff" 2>/dev/null)
      if [ "$_backoff" != "1" ] || [ "$_force" = "1" ]; then
        _ctrl_gap=$((_now - LAST_CTRL_TS))
        if [ "$_force" = "1" ] || [ "$LAST_CTRL_TS" -eq 0 ] || [ "$_ctrl_gap" -ge 20 ]; then
          smooth_thermal_step "$_temp" "$_dt" "$_force" "$_soc"
          LAST_CTRL_TS="$_now"

          _prev_w=$(read_num "$STATE/applied_w" -1)
          _prev_ma=$(read_num "$STATE/applied_ma" -1)
          _prev_chan=$(cat "$STATE/applied_chan" 2>/dev/null)

          _need=0
          if [ "$_force" = "1" ]; then
            _need=1
          elif [ "$CALC_UNLIMITED" = "1" ] && [ "$_prev_chan" != "unlimited" ]; then
            _need=1
          elif [ "$CALC_UNLIMITED" = "0" ]; then
            _dw=$(abs_val $((CALC_W - _prev_w)))
            _dma=$(abs_val $((CALC_MA - _prev_ma)))
            if [ "$_prev_chan" = "unlimited" ] || [ "$_prev_w" = "-1" ] || [ "$_dw" -ge 2 ] || [ "$_dma" -ge 300 ]; then
              _need=1
            elif [ "$CALC_W" -gt 12 ]; then
              case "$_prev_chan" in
                ichg_limit|ichg_limit+smart_ichg)
                  _live_ma=$(abs_val "$(read_current_ma)")
                  if [ "$_live_ma" -gt $((CALC_MA + 300)) ]; then
                    _need=1
                  elif [ "$(read_num "$SC/smart_ichg" 0)" -gt 0 ] && [ "$_live_ma" -lt $((CALC_MA - 400)) ]; then
                    _need=1
                  fi
                  ;;
              esac
            fi
          fi

          if [ "$_need" = "1" ]; then
            if chg_apply_limit "$CALC_W" "$CALC_MA" "$CALC_UNLIMITED"; then
              printf '%s\n' "$_now" > "$STATE/last_write_ts" 2>/dev/null
              LAST_FAST_TS="$_now"
              rm -f "$STATE/apply_fail_cnt" "$STATE/apply_backoff" 2>/dev/null
              if [ "$CALC_UNLIMITED" = "1" ]; then
                bch_log "[平滑控温] 当前温度较低，按全速快充运行（$CALC_REASON_CN，$(fmt_temp "$_temp") / ${_soc}%）"
              else
                bch_log "[平滑控温] 上限 ${CALC_W}W（约 ${CALC_MA}mA，$(fmt_temp "$_temp")，${CALC_SMOOTH_NOTE}）"
              fi
            else
              _fc=$(read_num "$STATE/apply_fail_cnt" 0)
              _fc=$((_fc + 1))
              printf '%s\n' "$_fc" > "$STATE/apply_fail_cnt" 2>/dev/null
              if [ "$_fc" -ge 3 ]; then
                printf '1\n' > "$STATE/apply_backoff" 2>/dev/null
                bch_log "[功率调节·暂停重试] 连续 3 次写入失败，已暂停自动重试（避免耗电）；重新插拔充电器或切换模式后会再次尝试"
              else
                bch_log "[功率调节·失败] 第 ${_fc}/3 次写入限流节点失败，请点击「自检」确认节点状态"
              fi
            fi
          fi
        elif [ $((_now - LAST_FAST_TS)) -ge 4 ]; then
          # 4s 快速闭环内环：静默微调 smart_ichg，抑制 18V PPS 爬坡超调（不刷日志）
          _f_w=$(read_num "$STATE/applied_w" 0)
          _f_ma=$(read_num "$STATE/applied_ma" 0)
          _f_chan=$(cat "$STATE/applied_chan" 2>/dev/null)
          if [ "$_f_w" -gt 12 ] && [ "$_f_w" -lt 85 ] && [ "$_f_ma" -gt 0 ]; then
            case "$_f_chan" in
              ichg_limit|ichg_limit+smart_ichg)
                _f_live=$(abs_val "$(read_current_ma)")
                _f_vmv=$(read_voltage_mv)
                _f_delta=$(read_num "$SC/smart_ichg" 0)
                if [ "$_f_live" -gt $((_f_ma + 300)) ] || \
                   { [ "$_f_delta" -gt 0 ] && [ "$_f_live" -lt $((_f_ma - 400)) ]; } || \
                   { [ "$_f_vmv" -ge 4535 ] && [ "$_f_live" -gt 10800 ]; }; then
                  chg_apply_limit "$_f_w" "$_f_ma" 0 >/dev/null 2>&1 || true
                  LAST_FAST_TS="$_now"
                fi
                ;;
            esac
          fi
        fi
      fi
    fi

    if [ "$_plugged" = "1" ]; then
      if [ "$LAST_PPS_TS" -eq 0 ] || [ $((_now - LAST_PPS_TS)) -ge 4 ]; then
        sh "$MODDIR/bin/pps_guard.sh" keep >/dev/null 2>&1 || true
        LAST_PPS_TS="$_now"
      fi
    fi

    if [ "$LAST_HOUSEKEEP_TS" -eq 0 ] || [ $((_now - LAST_HOUSEKEEP_TS)) -ge 24 ]; then
      pss_apply_tick
      if [ "$_plugged" != "1" ]; then
        sh "$MODDIR/bin/pps_guard.sh" keep >/dev/null 2>&1 || true
      fi
      if [ "$(cfg_get cloud_guard_enable 1)" = "1" ]; then
        sh "$MODDIR/bin/baa_guard.sh" quarantine >/dev/null 2>&1 || true
      fi
      LAST_HOUSEKEEP_TS="$_now"
    fi

    if [ "$_plugged" = "1" ]; then
      if [ "$(cfg_get csv_log_enable 0)" = "1" ]; then
        _csv_vmv=$(read_voltage_mv)
        _csv_ima=$(abs_val "$(read_current_ma)")
        _csv_proto=$(read_protocol_cn)
        _csv_cap=$(read_num "$STATE/smooth_w" 0)
        _csv_trim=$(read_num "$STATE/therm_trim_w" 0)
        csv_append_sample "$_temp" "$_dt" "$_soc" "$_csv_vmv" "$_csv_ima" "$_status" "$_csv_cap" "$_csv_trim" "$_want_susp" "$_csv_proto"
        sleep 1
      else
        sleep 4
      fi
    else
      LAST_TEMP_TS=0
      _uw=0
      while [ "$_uw" -lt 16 ]; do
        sleep 0.5
        _uw=$((_uw + 1))
        read -r _u_now < "$USB/online" 2>/dev/null || _u_now=0
        read -r _w_now < "$WLS/online" 2>/dev/null || _w_now=0
        if [ "$_u_now" = "1" ] || [ "$_w_now" = "1" ]; then
          break
        fi
      done
    fi
  done
}

case "$1" in
  start)
    ensure_dirs
    if [ -f "$PIDFILE" ] && pid_matches "$(cat "$PIDFILE" 2>/dev/null)" "daemon.sh _loop"; then
      exit 0
    fi
    rm -f "$PIDFILE" 2>/dev/null
    ( setsid sh "$MODDIR/bin/daemon.sh" _loop >/dev/null 2>&1 < /dev/null & )
    sleep 0.6
    if [ -f "$PIDFILE" ] && pid_matches "$(cat "$PIDFILE" 2>/dev/null)" "daemon.sh _loop"; then
      echo "started"
      exit 0
    fi
    echo "start_failed"
    exit 1
    ;;
  _loop)
    _daemon_loop
    ;;
  stop)
    if [ -f "$PIDFILE" ]; then
      _p=$(cat "$PIDFILE" 2>/dev/null)
      case "$_p" in ''|*[!0-9]*) ;; *) kill "$_p" 2>/dev/null || true ;; esac
      sleep 0.3
      case "$_p" in ''|*[!0-9]*) ;; *) kill -9 "$_p" 2>/dev/null || true ;; esac
      rm -f "$PIDFILE" 2>/dev/null
    fi
    echo "stopped"
    ;;
  status)
    if [ -f "$PIDFILE" ] && pid_matches "$(cat "$PIDFILE" 2>/dev/null)" "daemon.sh _loop"; then
      echo "running (pid $(cat "$PIDFILE" 2>/dev/null))"
    else
      echo "stopped"
    fi
    ;;
  *)
    echo "用法: $0 start|stop|status"
    exit 1
    ;;
esac
