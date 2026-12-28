#!/system/bin/sh
# 满充电压保护守护（smart_fv=0）

[ -n "${MODDIR:-}" ] || MODDIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
. "$MODDIR/bin/lib_common.sh"

PID_LOOP=$STATE/fv_guard.pid
PID_INO=$STATE/fv_inotify.pid

_write_zero() {
  [ -w "$FV_NODE" ] || return 0
  _fv_cur=$(read_num "$FV_NODE" 0)
  if [ "$_fv_cur" != "0" ]; then
    if [ ! -f "$STATE/fv_default" ]; then
      printf '%s\n' "$_fv_cur" > "$STATE/fv_default" 2>/dev/null
    fi
    if echo 0 > "$FV_NODE" 2>/dev/null; then
      bch_log "[电池解容] 检测到系统尝试降压（-${_fv_cur}mV），已自动归零拦截"
    else
      bch_log "[电池解容·失败] 拦截降压（-${_fv_cur}mV）失败，节点可能不可写"
    fi
  fi
}

_spawn_loop() {
  ensure_dirs
  [ -e "$FV_NODE" ] || { bch_log "[电池解容·提示] 当前机型未找到电压保护节点，已跳过"; exit 0; }
  _write_zero

  if [ -x /system/bin/inotifyd ]; then
    /system/bin/inotifyd "$MODDIR/bin/fv_guard.sh" "$FV_NODE:w" >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$PID_INO" 2>/dev/null
  fi

  printf '%s\n' "$$" > "$PID_LOOP" 2>/dev/null
  trap '[ "$(cat "$PID_LOOP" 2>/dev/null)" = "$$" ] && rm -f "$PID_LOOP" 2>/dev/null; exit 0' INT TERM
  while true; do
    _write_zero
    sleep 15
  done
}

case "$1" in
  start)
    ensure_dirs
    if [ -f "$PID_LOOP" ] && pid_matches "$(cat "$PID_LOOP" 2>/dev/null)" "fv_guard.sh _loop"; then
      exit 0
    fi
    rm -f "$PID_LOOP" "$PID_INO" 2>/dev/null
    ( setsid sh "$MODDIR/bin/fv_guard.sh" _loop >/dev/null 2>&1 < /dev/null & )
    sleep 0.5
    bch_log "[电池解容] 满充电压保护守护已启动"
    ;;
  _loop)
    _spawn_loop
    ;;
  stop)
    for _pf in "$PID_LOOP" "$PID_INO"; do
      if [ -f "$_pf" ]; then
        _p=$(cat "$_pf" 2>/dev/null)
        case "$_p" in ''|*[!0-9]*) ;; *) kill "$_p" 2>/dev/null || true ;; esac
      fi
    done
    sleep 0.3
    for _pf in "$PID_LOOP" "$PID_INO"; do
      if [ -f "$_pf" ]; then
        _p=$(cat "$_pf" 2>/dev/null)
        case "$_p" in ''|*[!0-9]*) ;; *) kill -9 "$_p" 2>/dev/null || true ;; esac
        rm -f "$_pf" 2>/dev/null
      fi
    done
    bch_log "[电池解容] 满充电压保护守护已停止"
    ;;
  status)
    _fv_v=$(read_num "$FV_NODE" -1)
    if [ -f "$PID_LOOP" ] && pid_matches "$(cat "$PID_LOOP" 2>/dev/null)" "fv_guard.sh _loop"; then
      echo "running (smart_fv=$_fv_v)"
    else
      echo "stopped (smart_fv=$_fv_v)"
    fi
    ;;
  w|*)
    if [ "$1" = "w" ] || [ "$2" = "$FV_NODE" ]; then
      _write_zero
    else
      echo "用法: $0 start|stop|status"
      exit 1
    fi
    ;;
esac
