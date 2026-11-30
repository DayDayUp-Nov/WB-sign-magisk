#!/system/bin/sh
# Magisk 动作：立即执行一轮（签到+旅行）
MODDIR=${0%/*}
sh "$MODDIR/bin/wbsign.sh" run 2>&1
echo ""
echo "完成。打开模块 WebUI 查看账号与运行状态。"
