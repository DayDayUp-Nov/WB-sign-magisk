#!/system/bin/sh
# 安装脚本：校验架构、设置权限、初始化持久数据区、迁移老版本账号
MODDIR=${0%/*}
ui_print() { echo "$1"; }

ui_print " "
ui_print "  WorkBuddy 自动签到 v1.4.6"
ui_print "  定时签到 + 猫猫旅行 · 多账号 · WebUI"
ui_print " "

# arm64 校验（内嵌 curl 仅 arm64）
ABI=$(getprop ro.product.cpu.abi 2>/dev/null)
case "$ABI" in
  arm64-v8a) ;;
  *)
    ui_print "! 仅支持 arm64-v8a 设备，当前: $ABI"
    exit 1
    ;;
esac

# 权限：脚本与二进制可执行
set_perm_recursive "$MODDIR/bin" 0 0 0755 0755
set_perm_recursive "$MODDIR/etc" 0 0 0644 0644
set_perm_recursive "$MODDIR/config" 0 0 0700 0600
set_perm_recursive "$MODDIR/webroot" 0 0 0755 0644
chmod 0755 "$MODDIR/bin/curl" "$MODDIR/bin/wbsign.sh" 2>/dev/null

# ---------- 持久数据区 ----------
# 账号/配置/状态/日志一律放模块目录之外：覆盖刷入会整体替换模块目录，
# 放在模块里的 config/accounts 会被清掉，账号得重新扫码。
DATA_ROOT=/data/adb/wbsign
OLD_MOD=/data/adb/modules/wbsign

mkdir -p "$DATA_ROOT/accounts" "$DATA_ROOT/state" "$DATA_ROOT/logs" "$DATA_ROOT/flags" 2>/dev/null
chmod 700 "$DATA_ROOT" 2>/dev/null

# 配置：优先沿用老版本里用户改过的执行时间，其次用本包默认模板
if [ ! -f "$DATA_ROOT/config.json" ]; then
  if [ -f "$OLD_MOD/config/config.json" ]; then
    cp "$OLD_MOD/config/config.json" "$DATA_ROOT/config.json" 2>/dev/null
  else
    cp "$MODDIR/config/config.json" "$DATA_ROOT/config.json" 2>/dev/null
  fi
fi
chmod 600 "$DATA_ROOT/config.json" 2>/dev/null

# 账号：把老模块目录里的账号搬进持久区（v1.3.0 及以前存在模块目录内）
MIG=0
for f in "$OLD_MOD"/config/accounts/*.json; do
  [ -f "$f" ] || continue
  b=$(basename "$f")
  [ -f "$DATA_ROOT/accounts/$b" ] && continue
  if cp "$f" "$DATA_ROOT/accounts/$b" 2>/dev/null; then
    MIG=$((MIG + 1))
  fi
done
chmod 600 "$DATA_ROOT"/accounts/*.json 2>/dev/null
ACC_N=0
for f in "$DATA_ROOT"/accounts/*.json; do
  [ -f "$f" ] && ACC_N=$((ACC_N + 1))
done

# ---------- v1.4.5：覆盖刷入时让新取数代码立即生效 ----------
# 老问题：service.sh 只在开机拉起守护进程，覆盖刷入不会重启它，
# 于是旧进程继续用旧逻辑把旧的积分余额写进 state 缓存；WebUI 读缓存，
# 就出现「包已是新版、页面仍显示旧值」。这里按 PID 停掉旧进程、清掉旧缓存，
# 开机时 service.sh 会用新引擎重建一次 state（sync），保证取数走新代码。
PID_FILE="$DATA_ROOT/wbsign.pid"
if [ -f "$PID_FILE" ]; then
  _oldpid=$(cat "$PID_FILE" 2>/dev/null)
  case "$_oldpid" in
    ''|*[!0-9]*) : ;;
    *) kill "$_oldpid" 2>/dev/null && ui_print "- 已停止旧守护进程 PID=$_oldpid" ;;
  esac
  rm -f "$PID_FILE" 2>/dev/null
fi
# 清掉旧状态缓存：账号/配置保留，只让积分等动态数据用新代码重新取
rm -f "$DATA_ROOT"/state/*.json 2>/dev/null
ui_print "- 已清除旧数据缓存，开机后自动重建"

ui_print "- 架构: $ABI ✓"
ui_print "- 核心: 纯 shell + 静态 curl"
ui_print "- 数据区: $DATA_ROOT（覆盖刷入不丢）"
[ "$MIG" -gt 0 ] && ui_print "- 已迁移老账号: $MIG 个"
ui_print "- 现有账号: $ACC_N 个"
ui_print "- 刷入完成后重启，在管理器打开模块 WebUI"
ui_print " "
