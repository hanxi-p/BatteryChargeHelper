#!/system/bin/sh
MODDIR=${0%/*}
if [ -f "$MODDIR/bin/ctl.sh" ]; then
  sh "$MODDIR/bin/ctl.sh" summary
else
  echo "电池充电助手: 缺少控制脚本 ctl.sh"
  exit 1
fi
