#!/system/bin/sh
# 开机自启：拉起核心引擎守护循环
MODDIR=${0%/*}
[ -f "$MODDIR/bin/wbsign.sh" ] || exit 1
# 等系统网络就绪
sleep 20
# 保障 DNS（静态 curl 自带 --dns-servers 不依赖此项，这里只做兜底写文件，不 bind mount）
export PATH="$MODDIR/bin:$PATH"

# 日志优先写持久区（与账号同一处，覆盖刷入不丢），不可写才回落模块目录
PERSIST=/data/adb/wbsign
mkdir -p "$PERSIST/logs" 2>/dev/null
[ -w "$PERSIST/logs" ] || PERSIST="$MODDIR/data"

# v1.4.5：覆盖刷入时 customize.sh 已清掉旧 state 缓存，这里用新引擎重建一次，
# 避免 WebUI 打开后一片 0（也保证积分余额走新的取数代码）。后台执行，不阻塞开机。
if [ -x "$MODDIR/bin/wbsign.sh" ]; then
  nohup sh "$MODDIR/bin/wbsign.sh" sync >> "$PERSIST/logs/service.log" 2>&1 &
fi
nohup sh "$MODDIR/bin/wbsign.sh" daemon >> "$PERSIST/logs/service.log" 2>&1 &
exit 0
