#!/system/bin/sh
# 卸载：停止守护 → 清除持久数据区（账号凭据属于敏感信息，卸载即销毁）
MODDIR=${0%/*}
sh "$MODDIR/bin/wbsign.sh" stop >/dev/null 2>&1

# 停止兜底：万一引擎已不可执行，按 pid 文件收尾
PIDF=/data/adb/wbsign/wbsign.pid
if [ -f "$PIDF" ]; then
    kill "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null
    rm -f "$PIDF"
fi

rm -rf /data/adb/wbsign 2>/dev/null
# 老版本残留在模块目录里的账号与状态
rm -rf "$MODDIR/config/accounts" "$MODDIR/data" 2>/dev/null
exit 0
