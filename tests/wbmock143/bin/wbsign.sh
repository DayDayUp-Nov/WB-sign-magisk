#!/system/bin/sh
# WorkBuddy 自动签到 - 核心引擎
# 只做两件事：定时签到、猫猫旅行（先领后派）。多账号、幂等、可回滚。
# 依赖：同目录 curl（arm64 静态）、../etc/ca-certificates.crt。纯标准库 shell。
# Author: JYD
set -u

# ---------- 路径 ----------
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
MOD_DIR=$(dirname "$SELF_DIR")
CURL="$SELF_DIR/curl"
CACERT="$MOD_DIR/etc/ca-certificates.crt"

# 数据根目录（关键）：账号/配置/状态/日志一律放在模块目录**之外**。
# 原因：Magisk / KernelSU / APatch 覆盖安装模块时会整体替换模块目录，
# 放在 $MOD_DIR 下的 config/accounts 会被连锅端掉，账号得重新扫码。
# 因此固定用 /data/adb/wbsign 做持久区；实在不可写才回落到模块目录（老行为）。
PERSIST_ROOT="/data/adb/wbsign"
DATA_ROOT=""
if [ -d /data/adb ] && mkdir -p "$PERSIST_ROOT" 2>/dev/null && [ -w "$PERSIST_ROOT" ]; then
    DATA_ROOT="$PERSIST_ROOT"
    chmod 700 "$DATA_ROOT" 2>/dev/null
fi
[ -n "$DATA_ROOT" ] || DATA_ROOT="$MOD_DIR/data"

CFG_DIR="$DATA_ROOT"
ACC_DIR="$DATA_ROOT/accounts"
STATE_DIR="$DATA_ROOT/state"
LOG_DIR="$DATA_ROOT/logs"
CONF="$DATA_ROOT/config.json"
LOG_FILE="$LOG_DIR/run.log"
PID_FILE="$DATA_ROOT/wbsign.pid"
FLAG_DIR="$DATA_ROOT/flags"

mkdir -p "$ACC_DIR" "$STATE_DIR" "$LOG_DIR" "$FLAG_DIR" 2>/dev/null
chmod 700 "$DATA_ROOT" 2>/dev/null
[ -f "$CACERT" ] || CACERT=""

# ---------- 常量 ----------
API_BASE="https://copilot.tencent.com"
TRAVEL_BASE="https://www.workbuddy.cn"
# 全部固定走官方 https，不留任何可被环境变量改写出站目标的口子
UA="WorkBuddy/5.11.3 WorkBuddy/5.11.3 CLI/2.176.0"
CLIENT_VERSION="2.176.0"
# 静态 curl 不读 Android 缺失的 /etc/resolv.conf，显式指定公共 DNS（与历史 DNS 修复包同组）
DNS_SERVERS="119.29.29.29,223.5.5.5,114.114.114.114"
DNS_OPT="--dns-servers $DNS_SERVERS"
CURL_ERR="$LOG_DIR/curl.err"

# ---------- 小工具 ----------
# 日志写 stderr：stdout 只留给需要给 WebUI 解析的 JSON，避免日志污染 JSON.parse
log() {
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "-")
    printf '[%s] %s\n' "$ts" "$*" >> "$LOG_FILE" 2>/dev/null
    printf '[%s] %s\n' "$ts" "$*" >&2
}

# ---------- 持久区初始化 / 老版本迁移 ----------
# ① 配置：持久区没有就拿模块内置默认模板复制一份；已有则原样保留（用户改过的执行时间不被覆盖）
# ② 账号：v1.3.0 及以前把账号存在模块目录 config/accounts，覆盖刷入会丢。
#    首次运行到这里时把残留账号搬进持久区，并写 .migrated 标记，
#    避免以后在 WebUI 删掉的账号又被老文件"复活"。
bootstrap_data() {
    if [ ! -f "$CONF" ] && [ -f "$MOD_DIR/config/config.json" ]; then
        cp "$MOD_DIR/config/config.json" "$CONF" 2>/dev/null
        chmod 600 "$CONF" 2>/dev/null
    fi
    [ -f "$DATA_ROOT/.migrated" ] && return 0
    _old="$MOD_DIR/config/accounts"
    if [ -d "$_old" ] && [ "$DATA_ROOT" != "$MOD_DIR/data" ]; then
        _mig=0
        for _f in "$_old"/*.json; do
            [ -f "$_f" ] || continue
            _b=$(basename "$_f")
            [ -f "$ACC_DIR/$_b" ] && continue
            if cp "$_f" "$ACC_DIR/$_b" 2>/dev/null; then
                chmod 600 "$ACC_DIR/$_b" 2>/dev/null
                _mig=$((_mig + 1))
            fi
        done
        [ "$_mig" -gt 0 ] && log "已从模块目录迁移 $_mig 个账号到持久区 $ACC_DIR"
    fi
    printf '%s\n' "$(date +%s 2>/dev/null)" > "$DATA_ROOT/.migrated" 2>/dev/null
    return 0
}
bootstrap_data

# 生成 32 hex 请求 ID（无 openssl 时用 /proc 兜底）
req_id() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null | cut -c1-32
    else
        date +%s%N 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1
    fi
}

# JSON 取标量字符串（Go 输出紧凑 JSON，字段唯一）
jget() {
    # $1=json  $2=key
    printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1
}
jget_num() {
    printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9]*\).*/\1/p" | head -n1
}
# 取「第一个」同名字段：按逗号切段后逐段匹配，避免嵌套 JSON 里
# 多个 uid / accessToken 被贪婪 .* 取成最后一个（两个账号因此可能拿到同一个值）。
jget_first() {
    printf '%s' "$1" | tr ',' '\n' \
      | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1
}
# 数字 / 布尔同样要「取首个」。
# 为什么关键：官方状态响应里若在个人字段之后还带一段活动/配置对象，且含同名
# total_credits / streak_days / today_credit，贪婪 .* 会取到**最后**那个公共值，
# 于是每个账号都显示同一份数字（余额/今日获得/连续签到全一样），而没有重复
# 字段的 buddy.name 却能正常区分 —— 这正是真机截图的症状。
jget_num_first() {
    printf '%s' "$1" | tr ',' '\n' \
      | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9]*\).*/\1/p" | head -n1
}
jget_bool_first() {
    # 两条 s///p 对同一行依次尝试；每行只有一个字段对，head -n1 即首个同名字段的值。
    # 不用 BRE 的 \|，兼容精简 toybox sed。
    printf '%s' "$1" | tr ',' '\n' \
      | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*true.*/true/p;
               s/.*\"$2\"[[:space:]]*:[[:space:]]*false.*/false/p" | head -n1
}
jget_bool() {
    # 不能用 \(true\|false\) 做交替：部分安卓 sed（toybox / 精简 busybox）不认 BRE 的 \|，
    # 结果恒返回空 → 已签到被判成未签到、今日获得漏掉签到积分、旅行上限保护失效。
    # 改成两次独立匹配，只依赖最基本的分组，兼容性最好。
    _jb=$(printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*true.*/true/p" | head -n1)
    [ -n "$_jb" ] && { printf 'true'; return 0; }
    _jb=$(printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*false.*/false/p" | head -n1)
    [ -n "$_jb" ] && { printf 'false'; return 0; }
    return 0
}
# 取「首个」数值字段，支持小数（App 余额 3746.72 这类带两位小数的数字）。
# jget_num_first 只认整数，余额用它会把 3746.72 截断成 3746（或整段不匹配）。
# 两段式：先试带小数点的，取不到再退回整数（复用 jget_num_first）。
# 只用 BRE 基本分组与字符类，兼容 toybox sed。
jget_dec_first() {
    _jd=$(printf '%s' "$1" | tr ',' '\n' \
      | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p" | head -n1)
    [ -n "$_jd" ] && { printf '%s' "$_jd"; return 0; }
    printf '%s' "$(jget_num_first "$1" "$2")"
}
# 真机余额接口把 TotalCredits 返回成「带引号的字符串」：
#   "TotalCredits":"860.3300051"   ← 引号 + 7 位小数
# 而 jget_dec_first 只认裸数字 "TotalCredits":860.33，因此一直解析为空 → 回退 4100。
# v1.4.6 新增：剥引号 + 按 App 口径截到 2 位小数；取首个同名字段。
# 兼容裸数字（jget_dec_first）与带引号字符串两种形态。
jget_balance_str() {
    _jbs_line=$(printf '%s' "$1" | tr ',' '\n' \
      | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1)
    [ -z "$_jbs_line" ] && { printf ''; return 0; }
    # 数字 + 可选两位小数，截掉多余的浮点尾数（860.3300051 -> 860.33）
    printf '%s' "$_jbs_line" | sed -n "s/^\(-\{0,1\}[0-9][0-9]*\)\(\.[0-9][0-9]\)\{0,1\}.*/\1\2/p" | head -n1
}

# ---------- App 积分余额（2026-11-28 v1.4.3 口径修正）----------
# 关键：App 顶部「剩余积分」与签到接口的 total_credits 是两个完全不同的指标。
#   · 签到活动接口 POST /v2/billing/meter/checkin-activity-status 的 total_credits
#     实测 = 连续签到天数 × 每日积分（41 × 100 = 4100），是「签到累计」，不是余额；
#     官方 88lin/signin.py:1077 也把它显示成「累计 %s 积分」。
#   · App 顶部「剩余积分」来自 POST /billing/meter/get-user-resource-summary
#     （**不带 /v2**，带 /v2 会 404）→ data.TotalCredits，带两位小数（如 3746.72）。
#     依据：腾讯云开发者社区《我给自己的 AI 用量做了个只读看板》2026-11-08
#     https://cloud.tencent.com.cn/developer/article/2778790
#     原文「data.TotalCredits # 与客户端顶部"剩余积分"完全一致」；
#     GitHub workbuddy-trae-checkin 独立实现同一接口、同样读 data.TotalCredits。
# 只读接口；请求头沿用官方：Authorization: Bearer + X-Account-Uid。
BALANCE_PATH="/billing/meter/get-user-resource-summary"
app_balance() {
    _ab_tok="$1"; _ab_uid="$2"
    [ -z "$_ab_tok" ] && { printf ''; return 0; }
    # X-Account-Uid 用账号 uid（OAuth 登录账号接口返回的 uid），与 App 登录态一致
    _ab_hdr="X-Account-Uid: $_ab_uid"
    _ab_r=$(http POST "$TRAVEL_BASE$BALANCE_PATH" "$_ab_tok" '{}' "$_ab_hdr")
    [ -z "$_ab_r" ] && { printf ''; return 0; }
    _ab_code=$(jget_num_first "$_ab_r" code)
    # 允许 code 缺省（部分版本无 code 字段）；有 code 且非 0 视为失败
    [ -n "$_ab_code" ] && [ "$_ab_code" != "0" ] && { printf ''; return 0; }
    # App 口径字段 TotalCredits（大小写敏感），兼容 totalCredits / total_credits。
    # v1.4.6：真机返回的是带引号字符串 "TotalCredits":"860.3300051"，必须先走
    # jget_balance_str 剥引号并截到两位小数；再退化到 jget_dec_first（裸数字）。
    for _ab_k in TotalCredits totalCredits total_credits; do
        _ab_v=$(jget_balance_str "$_ab_r" "$_ab_k")
        [ -z "$_ab_v" ] && _ab_v=$(jget_dec_first "$_ab_r" "$_ab_k")
        [ -n "$_ab_v" ] && { printf '%s' "$_ab_v"; return 0; }
    done
    printf ''
}

# 积分余额取数（口径统一入口）
# v1.4.3：优先 App 余额接口 data.TotalCredits（真余额，支持小数）；
# 该接口不可用时回退签到接口的 total_credits（旧口径，宁可给旧值也不显示空/0）。
# credential 参数（$2=token $3=uid）可选：不传则只走旧的 JSON 字段提取。
credit_balance() {
    _cb_json="${1:-}"; _cb_tok="${2:-}"; _cb_uid="${3:-}"
    if [ -n "$_cb_tok" ] && [ -n "$_cb_uid" ]; then
        _cb_app=$(app_balance "$_cb_tok" "$_cb_uid")
        [ -n "$_cb_app" ] && { printf '%s' "$_cb_app"; return 0; }
    fi
    for _cb_k in total_credits credit_balance credits_balance balance_credit; do
        _cb_v=$(jget_num_first "$_cb_json" "$_cb_k")
        [ -n "$_cb_v" ] && { printf '%s' "$_cb_v"; return 0; }
    done
    printf '0'
}
# 转义 JSON 字符串（token/nickname 用）
json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' -e 's/\r//g'
}
# 反转义 JSON 字符串（服务端把 & 转成 \u0026，URL 必须还原）
json_unescape() {
    printf '%s' "$1" | sed -e 's/\\u0026/\&/g' -e 's/\\u003d/=/g' -e 's/\\u003f/?/g' \
        -e 's/\\u003a/:/g' -e 's/\\u002f/\//g' -e 's/\\\//\//g' -e 's/\\"/"/g'
}

# curl 自愈：部分管理器（尤其覆盖安装）不保留 zip 权限位，落地后 curl 变成 0644 → Permission denied。
# 每次发请求前检查；不可执行就 chmod 0755，仍不行则给出明确诊断（写 curl.err）。
ensure_curl() {
    [ -x "$CURL" ] && return 0
    chmod 0755 "$CURL" 2>/dev/null
    [ -x "$CURL" ] && { log "curl 权限已自愈为 0755"; return 0; }
    chmod 0755 "$SELF_DIR" "$CURL" 2>/dev/null
    [ -x "$CURL" ] && return 0
    # 模块目录只读时，复制到可写的 /data/local/tmp 执行
    tmpc="/data/local/tmp/wbsign-curl"
    if cp "$CURL" "$tmpc" 2>/dev/null && chmod 0755 "$tmpc" 2>/dev/null && [ -x "$tmpc" ]; then
        CURL="$tmpc"
        log "curl 已复制到 $tmpc 执行（原目录不可写）"
        return 0
    fi
    printf 'curl not executable: %s (dir=%s)\n' "$CURL" "$(ls -ld "$SELF_DIR" 2>/dev/null)" > "$CURL_ERR" 2>/dev/null
    return 1
}

# 通用 HTTP：http METHOD URL TOKEN BODY [额外头...]
# 注意：POSIX sh 对变量里的 "\ " 不会重新解释为转义，拼字符串再无引号展开会把
# "Authorization:Bearer\ TOKEN" 切成两个词，TOKEN 被 curl 当成第二个 URL。
# 因此这里全部用 set -- 逐个追加参数，保证每个 Header 是独立且完整的参数。
http() {
    ensure_curl || return 1
    _m="$1"; _u="$2"; _tok="$3"; _body="$4"; shift 4
    _e1="${1:-}"; _e2="${2:-}"; _e3="${3:-}"; _e4="${4:-}"
    set -- -sS --compressed --max-time 25 $DNS_OPT -X "$_m"
    [ -n "$CACERT" ] && set -- "$@" --cacert "$CACERT"
    set -- "$@" -H "Accept: application/json, text/plain, */*"
    set -- "$@" -H "User-Agent: $UA"
    set -- "$@" -H "X-Product: SaaS"
    set -- "$@" -H "X-Request-ID: $(req_id)"
    # 对齐官方 web 客户端的请求头 + 显式禁用缓存。若网关按 URL 缓存了响应，
    # no-cache 头与下面的唯一 query 一起把它击穿。
    set -- "$@" -H "Accept-Language: zh-CN,zh;q=0.9,en;q=0.5"
    set -- "$@" -H "X-Client-Platform: web"
    set -- "$@" -H "Cache-Control: no-cache"
    set -- "$@" -H "Pragma: no-cache"
    [ -n "$_e1" ] && set -- "$@" -H "$_e1"
    [ -n "$_e2" ] && set -- "$@" -H "$_e2"
    [ -n "$_e3" ] && set -- "$@" -H "$_e3"
    [ -n "$_e4" ] && set -- "$@" -H "$_e4"
    [ -n "$_tok" ] && set -- "$@" -H "Authorization: Bearer $_tok"
    if [ -n "$_body" ]; then
        set -- "$@" -H "Content-Type: application/json" --data-raw "$_body"
    fi
    $CURL "$@" "$_u" 2>"$CURL_ERR"
}

# ---------- 账号文件 ----------
# 每个账号一个 JSON：{"uid","nickname","token","domain","enabled":true|false}
acc_files() { ls "$ACC_DIR"/*.json 2>/dev/null; }
acc_count() { ls "$ACC_DIR"/*.json 2>/dev/null | wc -l | tr -d ' '; }
read_acc()  { cat "$1" 2>/dev/null; }
acc_token() { jget "$(read_acc "$1")" token; }
acc_uid()   { jget "$(read_acc "$1")" uid; }
acc_nick()  { jget "$(read_acc "$1")" nickname; }
acc_domain(){ d=$(jget "$(read_acc "$1")" domain); [ -n "$d" ] && printf '%s' "$d" || printf '%s' "www.codebuddy.cn"; }
acc_ident() {
    # 老版本账号文件没有 ident 字段：就地用 token 现算，不改文件（避免升级时重写凭据）
    _i=$(jget "$(read_acc "$1")" ident)
    [ -n "$_i" ] && { printf '%s' "$_i"; return 0; }
    printf '%s' "$(jwt_identity "$(acc_token "$1")")"
}
acc_enabled(){ v=$(jget_bool "$(read_acc "$1")" enabled); [ "$v" = "false" ] && return 1 || return 0; }
# 账号唯一键 = 账号文件名（不含 .json）。
# 状态缓存、前端 uid、flags 一律以此为准：不依赖从文件内容里 jget 解析 uid，
# 解析一旦异常/取错，两个账号就会共用一份状态缓存，表现为「名字不同、其余全同」。
acc_key()  { _k=${1##*/}; printf '%s' "${_k%.json}"; }
# 凭据指纹：只用于判断两个账号是否拿到了同一个 token，不输出原 token。
# 不依赖 cksum/cut：精简 toybox 若缺这些命令，旧 fallback 取「首 6 字符」，
# 而 JWT 一律以 eyJhbG 开头 → 不同 token 会被误判成同一份授权。
# 改为「字节长度 + 末 8 字符」（签名段），只用 sed，任何 POSIX shell 都能算。
token_fp() {
    _t="${1:-}"
    _n=${#_t}
    _c=$(printf '%s' "$_t" | sed 's/.*\(........\)$/\1/')
    [ -z "$_c" ] && _c=0
    printf '%s-%s' "${_n:-0}" "$_c"
}

# 账号「稳定身份 ID」：从 JWT payload 里取 sub / uid / user_id 等用户唯一标识。
# 为什么必须做这一步：OAuth 每次授权都会签发一份全新的 JWT（iat/exp/签名都不同），
# 光比 token 字符串的话，同一个人删掉重登会拿到「不同 token」，从而绕过判重，
# 于是两张卡片查的是同一个 WorkBuddy 身份 —— 积分/签到/旅行必然一模一样。
# 纯 awk 解 base64url，不依赖系统 base64（部分安卓精简工具箱没这个命令），
# 只保留可打印 ASCII，足够把 "sub":"xxx" 这类字段抠出来。
jwt_identity() {
    _t="${1:-}"
    _p=${_t#*.}; _p=${_p%%.*}
    [ -z "$_p" ] || [ "$_p" = "$_t" ] && { printf ''; return 0; }
    _pad=''
    case $(( ${#_p} % 4 )) in 2) _pad='==' ;; 3) _pad='=' ;; esac
    _dec=$(printf '%s%s' "$_p" "$_pad" | tr '_-' '/+' | awk '
      BEGIN{ B="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
             for(i=1;i<=64;i++) V[substr(B,i,1)]=i-1; out="" }
      { s=$0; gsub(/[^A-Za-z0-9+\/]/,"",s); n=length(s);
        for(i=1;i<=n;i+=4){
          c1=V[substr(s,i,1)]+0; c2=V[substr(s,i+1,1)]+0;
          c3=(i+2<=n)?V[substr(s,i+2,1)]+0:0;
          c4=(i+3<=n)?V[substr(s,i+3,1)]+0:0;
          b1=c1*4+int(c2/16); b2=(c2%16)*16+int(c3/4); b3=(c3%4)*64+c4;
          if(b1>31&&b1<127) out=out sprintf("%c",b1);
          if(i+2<=n&&b2>31&&b2<127) out=out sprintf("%c",b2);
          if(i+3<=n&&b3>31&&b3<127) out=out sprintf("%c",b3);
        }
      }
      END{ print out }' 2>/dev/null)
    [ -z "$_dec" ] && { printf ''; return 0; }
    for _k in sub userId user_id uid accountId account_id openid openId; do
        _v=$(jget_first "$_dec" "$_k")
        [ -z "$_v" ] && _v=$(jget_num "$_dec" "$_k")
        [ -n "$_v" ] && { printf '%s' "$_v"; return 0; }
    done
    printf ''
}

save_acc() {
    # uid nickname token domain [ident]
    uid=$(json_escape "$1"); nick=$(json_escape "$2"); tok=$(json_escape "$3"); dom=$(json_escape "$4")
    ident=$(json_escape "${5:-}")
    f="$ACC_DIR/$uid.json"
    printf '{"uid":"%s","nickname":"%s","token":"%s","domain":"%s","ident":"%s","enabled":true}\n' \
        "$uid" "$nick" "$tok" "$dom" "$ident" > "$f"
    chmod 600 "$f" 2>/dev/null
}

# ---------- 配置 ----------
conf_get() {
    # 读取配置：先按带引号字符串（如 "08:00"），再按布尔/数字；缺省回落
    [ -f "$CONF" ] || { printf '%s' "$2"; return; }
    v=$(sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$CONF" | head -n1)
    [ -z "$v" ] && v=$(sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([a-z0-9-]*\).*/\1/p" "$CONF" | head -n1)
    [ -n "$v" ] && printf '%s' "$v" || printf '%s' "$2"
}

# 状态类只读请求的 URL 级缓存击穿（v1.4.2 起默认关闭）。
# 11-28 真机诊断已证伪缓存假设：同一账号「原 URL」与「加唯一参数」两次返回都是
# 逐字段相同的 665B，加不加参数毫无区别，所以这个开关不再默认开启。
# 保留开关是为了可回滚：config.json 里 cache_bust=true 可恢复旧行为。
WB_BUST_N=0
cache_bust_on() { [ "$(conf_get cache_bust false)" = "true" ]; }
bust_url() {
    _bu="${1:-}"
    cache_bust_on || { printf '%s' "$_bu"; return 0; }
    WB_BUST_N=$(( ${WB_BUST_N:-0} + 1 ))
    _bs="$(date +%s 2>/dev/null || printf 0)$$${WB_BUST_N}"
    case "$_bu" in
        *\?*) printf '%s&_wb=%s' "$_bu" "$_bs" ;;
        *)    printf '%s?_wb=%s' "$_bu" "$_bs" ;;
    esac
}

# 字段指纹：列出响应里全部「字段名=值」。字符串值只输出长度（s<长度>），
# 绝不输出原文，避免昵称/日期/凭据进诊断；数字与布尔保留原值。
# 只比数字字段会漏掉字符串差异，这个用来判断两份响应是不是真的同一份。
#
# v1.4.2 关键修复：必须剔除「请求级噪声字段」。真机诊断里成长档案/猫咪信息都带
# requestId（s32f3 / s320c / s32e6 / s3238），每次请求都不同；把它算进「原始返回」
# 会让「两个账号返回不同」恒成立，把真正该命中的 ⑤ 掩盖成 ③ —— 这就是景工
# 11-28 看到的 ③ 误判。剔除后只比业务字段，结论才可信。
field_digest() {
    printf '%s' "${1:-}" | tr ',{}' '\n\n\n' | awk '
      BEGIN { n=0 }
      /"[A-Za-z_][A-Za-z0-9_]*"[ \t]*:/ {
        if (++n > 80) exit
        s = $0
        if (match(s, /"[A-Za-z_][A-Za-z0-9_]*"[ \t]*:/)) {
          k = substr(s, RSTART, RLENGTH)
          sub(/^"/, "", k); sub(/"[ \t]*:$/, "", k)
          if (k ~ /^(requestId|request_id|requestID|traceId|trace_id|msgId|msg_id|logId|log_id|nonce|msg|message|timestamp|serverTime|server_time|clientTime|client_time|ts|signature|sign)$/) next
          r = substr(s, RSTART + RLENGTH); sub(/^[ \t]*/, "", r)
          if (match(r, /^"[^"]*"/)) {
              v = substr(r, 2, RLENGTH-2); L = length(v)
              # 只给长度会让同为 3 字的「龙焰喵」「斜杠喵」判成相同 —— 真机恰好靠
              # 猫咪名区分两份授权。故普通字段给「长度+首尾各 1 字」用于区分，
              # 不输出完整值；敏感字段名一律只给长度，绝不把凭据原文带进诊断。
              if (k ~ /^(token|accessToken|access_token|refreshToken|secret|password|cookie|authorization)$/)
                  printf "%s=s%d;", k, L
              else
                  printf "%s=s%d%s%s;", k, L, substr(v,1,1), substr(v,L,1)
          }
          else if (match(r, /^-?[0-9][0-9.]*/))    printf "%s=%s;", k, substr(r,1,RLENGTH)
          else if (r ~ /^true/)                    printf "%s=true;", k
          else if (r ~ /^false/)                   printf "%s=false;", k
        }
      }' | sed 's/;$//'
}
# 只列数字字段（诊断里给人看的一行摘要；比对结论用 field_digest 全字段）
num_fields() {
    printf '%s' "${1:-}" | tr ',{}' '\n\n\n' \
      | sed -n 's/.*"\([A-Za-z_][A-Za-z0-9_]*\)"[[:space:]]*:[[:space:]]*\(-\{0,1\}[0-9][0-9]*\).*/\1=\2/p' \
      | head -n 40 | tr '\n' ';' | sed 's/;$//'
}

# ---------- 状态查询 ----------
# 签到状态：POST /v2/billing/meter/checkin-activity-status
#
# v1.4.2：状态接口改走官方「签到域」www.codebuddy.cn，而不是 OAuth 返回的
# www.workbuddy.cn。依据（均为官方积分助手脚本，非猜测）：
#   · workbuddy_checkin.py 开头注释：「旅行接口域名是 www.workbuddy.cn（与签到的
#     www.codebuddy.cn 不同）」
#   · buddy_station.py load_auth：domain = auth.get("domain") or "www.codebuddy.cn"
#   · rt_auth.py：BILLING_BASE = "https://www.codebuddy.cn/v2"
# 真机 11-28 诊断：两个账号都用 www.workbuddy.cn 取状态，返回逐字段相同的 665B
# （4100 / 41 / 100），而同域名的成长档案、猫咪信息却按 token 区分（Lv2/Lv3、
# instance_id 不同）——说明该域在 billing 状态接口上可能走聚合层。
# 成长/猫咪/旅行接口仍走账号 OAuth 域名，只有 billing 状态接口走签到域。
# config.json 的 checkin_domain 可设 auto（回到 OAuth 域）或指定域名，一键回滚。
CHECKIN_DOMAIN_DEFAULT="www.codebuddy.cn"
checkin_domain() {
    _cd=$(conf_get checkin_domain "$CHECKIN_DOMAIN_DEFAULT")
    case "$_cd" in
        auto|"") printf '%s' "$1" ;;
        *)       printf '%s' "$_cd" ;;
    esac
}
checkin_status() {
    tok="$1"; dom="$2"
    _cd=$(checkin_domain "$dom")
    _r=$(http POST "$(bust_url "https://$_cd/v2/billing/meter/checkin-activity-status")" "$tok" '{}')
    # 签到域不可用（空返回 / code 非 0）才回落到账号自带域名，避免账号显示全 0
    if [ "$_cd" != "$dom" ] && { [ -z "$_r" ] || [ "$(jget_num_first "$_r" code)" != "0" ]; }; then
        _r=$(http POST "$(bust_url "https://$dom/v2/billing/meter/checkin-activity-status")" "$tok" '{}')
    fi
    printf '%s' "$_r"
}
# 旅行状态：GET /activity/growth/buddy/travel/status （走 www.workbuddy.cn）
travel_status() {
    tok="$1"
    http GET "$(bust_url "$TRAVEL_BASE/activity/growth/buddy/travel/status")" "$tok" ""
}
buddy_info() {
    tok="$1"; dom="$2"
    # 成长接口带 /v2 前缀且走登录态域名；只有旅行接口族走 www.workbuddy.cn 且不带 /v2
    http GET "$(bust_url "https://$dom/v2/activity/growth/buddy/info")" "$tok" ""
}

# ---------- 写操作（仅三个已验证接口） ----------
do_checkin() {
    tok="$1"; dom="$2"
    st=$(checkin_status "$tok" "$dom")
    if [ "$(jget_bool_first "$st" today_checked_in)" = "true" ]; then
        printf 'skipped'; return 0
    fi
    r=$(http POST "https://$dom/v2/billing/meter/daily-checkin" "$tok" '{}')
    code=$(jget_num "$r" code)
    if [ "$code" = "0" ]; then printf 'checked_in'; return 0; fi
    if [ "$code" = "10001" ]; then printf 'skipped'; return 0; fi
    printf 'failed:code=%s' "$code"; return 1
}

travel_auto() {
    tok="$1"
    st=$(travel_status "$tok")
    state=$(jget_first "$st" state)
    [ -z "$state" ] && { printf 'status_unavailable'; return 0; }
    # 1) 到达 → 先领
    if [ "$state" = "arrived" ]; then
        r=$(http POST "$TRAVEL_BASE/activity/growth/buddy/travel/claim" "$tok" '{}')
        c=$(jget_num "$r" code)
        log "  claim: code=$c reward=$(jget_num "$r" reward_credit)"
        st=$(travel_status "$tok"); state=$(jget_first "$st" state)
    fi
    # 2) 空闲 → 派遣（先查上限）
    if [ "$state" = "idle" ]; then
        lim=$(jget_bool_first "$st" daily_limit_reached)
        if [ "$lim" = "true" ]; then printf 'daily_limit_reached'; return 0; fi
        # 随机地点 1-4
        loc=$(( (RANDOM % 4) + 1 ))
        r=$(http POST "$TRAVEL_BASE/activity/growth/buddy/travel/depart" "$tok" "{\"location_id\":$loc}")
        c=$(jget_num "$r" code)
        log "  depart: loc=$loc code=$c"
        [ "$c" = "0" ] && printf 'departed' || printf 'depart_failed:code=%s' "$c"
        return 0
    fi
    if [ "$state" = "traveling" ]; then printf 'traveling:remaining=%s' "$(jget_num "$st" arrive_at)"; return 0; fi
    printf 'state=%s' "$state"
}

# ---------- 单账号运行 ----------
run_one() {
    f="$1"; acc_enabled "$f" || { log "跳过（已停用）: $(acc_nick "$f")"; return 0; }
    tok=$(acc_token "$f"); dom=$(acc_domain "$f"); nick=$(acc_nick "$f"); uid=$(acc_key "$f")
    [ -z "$tok" ] && { log "跳过（无 token）: $nick"; return 1; }

    log "--- 账号: $nick ($uid) ---"

    # 签到（今日已签自动跳过）—— 全局开关 + 账号级开关都要开
    c=$(conf_get checkin_enabled true)
    ac=$(cat "$FLAG_DIR/${uid}.checkin" 2>/dev/null)
    if [ "$c" != "false" ] && [ "$ac" != "0" ]; then
        r=$(do_checkin "$tok" "$dom" 2>&1); log "签到: $r"
    else
        log "签到: 已停用(全局=$c 账号=$ac)"
    fi

    # 旅行（先领后派）—— 全局开关 + 账号级开关都要开
    t=$(conf_get travel_enabled true)
    at=$(cat "$FLAG_DIR/${uid}.travel" 2>/dev/null)
    if [ "$t" != "false" ] && [ "$at" != "0" ]; then
        r=$(travel_auto "$tok" 2>&1); log "旅行: $r"
    else
        log "旅行: 已停用(全局=$t 账号=$at)"
    fi

    # 刷新状态缓存供 WebUI 读取
    refresh_state "$f"
    return 0
}

refresh_state() {
    f="$1"; uid=$(acc_key "$f"); tok=$(acc_token "$f"); dom=$(acc_domain "$f")
    sf="$STATE_DIR/$uid.json"
    # 把「这份缓存是哪个凭据查出来的」写进缓存本身。
    # 换号/重新授权后如果还留着上一份缓存，前端会直接识别为过期，而不是把旧账号的
    # 积分当成新账号的显示出来（这正是「删掉重登后数据还是一样」的第二个诱因）。
    fp=$(token_fp "$tok"); ident=$(acc_ident "$f")
    cs=$(checkin_status "$tok" "$dom")
    ts=$(travel_status "$tok")
    bi=$(buddy_info "$tok" "$dom")
    # 真机 11-28 诊断证实：成长档案与猫咪信息是按 token 区分的（Lv2/Lv3、
    # instance_id 20656719/20312713、稀有度 SR/RR），而 billing 状态接口不是。
    # 把这些「确实属于各自账号」的字段取回来展示，卡片才真正独立开。
    gp=$(http GET "$(bust_url "https://$dom/v2/activity/growth/profile")" "$tok" "")
    recs=$(http GET "$(bust_url "$TRAVEL_BASE/activity/growth/buddy/travel/records?page_size=100")" "$tok" "")
    today=$(jget_bool_first "$cs" today_checked_in)
    # 这一格显示的是「积分余额」：v1.4.3 起优先 App 余额接口 data.TotalCredits
    # （真余额、支持小数）；失败回退签到接口 total_credits（旧口径，避免显示空/0）。
    # 所有字段一律取「首个同名」：避免后缀的活动/配置对象里的公共值覆盖个人值。
    total=$(credit_balance "$cs" "$tok" "$uid")
    streak=$(jget_num_first "$cs" streak_days)
    todayc=$(jget_num_first "$cs" today_credit)
    # 今日获得合计（卡片直接展示，口径与「今日获得」弹窗一致）
    d_today=$(date +%Y-%m-%d 2>/dev/null)
    te_c=0; [ "$today" = "true" ] && te_c=$(num_or0 "$todayc")
    te_t=$(num_or0 "$(travel_reward_on "$recs" "$d_today")")
    today_earned=$(( te_c + te_t ))
    bname=$(jget_first "$bi" name)
    # 按账号区分的身份字段（来自成长档案 / 猫咪信息）
    glevel=$(jget_num_first "$gp" level)
    gdone=$(jget_num_first "$gp" completed)
    rarity=$(jget_first "$bi" rarity)
    iid=$(jget_num_first "$bi" instance_id)
    tstate=$(jget_first "$ts" state)
    # location 是嵌套对象（{"location":{"id":5,"name":"异人之下"}}），jget 只能取字符串，
    # 这里先按对象里的 name 取，取不到再退回按字符串取（兼容两种返回形态）
    tlocname=$(printf '%s' "$ts" | sed -n 's/.*"location"[[:space:]]*:[[:space:]]*{[^{}]*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
    [ -z "$tlocname" ] && tlocname=$(jget_first "$ts" location)
    treward=$(jget_num_first "$ts" reward_credit)
    tlim=$(jget_bool_first "$ts" daily_limit_reached)
    arr=$(jget_num_first "$ts" arrive_at)
    now=$(jget_num_first "$ts" server_now)
    remain=0
    [ -n "$arr" ] && [ -n "$now" ] && { remain=$(( arr - now )); [ "$remain" -lt 0 ] && remain=0; }
    # 任一请求空返回就把 curl 真实错误带进缓存，WebUI 不再只显示一片 0
    err=""
    if [ -z "$cs" ] || [ -z "$ts" ]; then
        err=$(head -c 240 "$CURL_ERR" 2>/dev/null | tr '\n' ' ')
        [ -z "$err" ] && err="checkin_status/travel_status 空返回"
    fi
    printf '{"uid":"%s","token_fp":"%s","ident":"%s","today_checked_in":%s,"credit_balance":%s,"total_credits":%s,"streak_days":%s,"today_credit":%s,"today_earned":%s,"buddy":"%s","level":%s,"completed":%s,"rarity":"%s","instance_id":%s,"travel_state":"%s","travel_location":"%s","travel_reward":%s,"travel_limit":%s,"travel_remaining":%s,"updated":%s,"error":"%s"}\n' \
        "$(json_escape "$uid")" "$(json_escape "$fp")" "$(json_escape "$ident")" \
        "${today:-false}" "${total:-0}" "${total:-0}" "${streak:-0}" "${todayc:-0}" "${today_earned:-0}" \
        "$(json_escape "$bname")" "${glevel:-0}" "${gdone:-0}" "$(json_escape "$rarity")" "${iid:-0}" \
        "${tstate:-}" "$(json_escape "$tlocname")" "${treward:-0}" \
        "${tlim:-false}" "${remain:-0}" "$(date +%s 2>/dev/null)" "$(json_escape "$err")" > "$sf"
    chmod 600 "$sf" 2>/dev/null
}

run_all() {
    log "===== 开始一轮 ====="
    n=0
    for f in $(acc_files); do run_one "$f" && n=$((n+1)); done
    log "===== 本轮完成: $n 个账号 ====="
    update_module_prop
}

# ---------- 定时调度 ----------
# 每天 run_time（HH:MM）跑一轮，签到 + 猫猫旅行在同一轮里完成。
# 错过时间点（关机/重启）后，开机第一次检查会补跑一次；当天只跑一轮。
INTERVAL=${WB2A_INTERVAL:-1800}   # 兼容旧字段，仅用于状态展示
time_to_min() {
    t="$1"
    case "$t" in
        [0-9][0-9]:[0-9][0-9]) ;;
        *) printf '0'; return ;;
    esac
    h=${t%%:*}; m=${t##*:}
    h=$(printf '%s' "$h" | sed 's/^0//'); [ -z "$h" ] && h=0
    m=$(printf '%s' "$m" | sed 's/^0//'); [ -z "$m" ] && m=0
    printf '%s' $(( h * 60 + m ))
}
daemon() {
    echo $$ > "$PID_FILE"
    rt=$(conf_get run_time "$(conf_get checkin_time 08:00)")
    log "守护启动 pid=$$ 每日执行时间=$rt（签到+猫猫旅行同轮）"
    while :; do
        today=$(date +%Y%m%d 2>/dev/null)
        last=$(cat "$FLAG_DIR/.last_run_date" 2>/dev/null)
        if [ -n "$today" ] && [ "$last" != "$today" ]; then
            rt=$(conf_get run_time "$(conf_get checkin_time 08:00)")
            now=$(date +%H:%M 2>/dev/null)
            if [ -n "$now" ]; then
                nowmin=$(time_to_min "$now")
                runmin=$(time_to_min "$rt")
                if [ "$nowmin" -ge "$runmin" ]; then
                    printf '%s' "$today" > "$FLAG_DIR/.last_run_date"
                    log "到达执行时间 $rt，开始本轮"
                    run_all
                fi
            fi
        fi
        # 30 秒检查一次；后台 sleep 可被重启信号打断
        sleep 30 &
        wait $! 2>/dev/null
    done
}

stop_daemon() {
    [ -f "$PID_FILE" ] || { printf 'not running'; return 0; }
    p=$(cat "$PID_FILE" 2>/dev/null)
    [ -n "$p" ] && kill "$p" 2>/dev/null
    rm -f "$PID_FILE"
    printf 'stopped'
}

# 手动启动（刚刷入未重启时用）：用 setsid/nohup 后台拉起，不阻塞 WebUI
start_daemon() {
    if [ -f "$PID_FILE" ]; then
        p=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            printf '{"ok":true,"status":"already","pid":"%s"}' "$p"; return 0
        fi
        rm -f "$PID_FILE"
    fi
    mkdir -p "$LOG_DIR"
    nohup sh "$SELF_DIR/wbsign.sh" daemon >> "$LOG_DIR/service.log" 2>&1 &
    sleep 2
    p=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
        log "手动启动守护 pid=$p"
        printf '{"ok":true,"status":"started","pid":"%s"}' "$p"
    else
        printf '{"ok":false,"error":"start_failed","log":"%s"}' "$(json_escape "$(tail -c 300 "$LOG_DIR/service.log" 2>/dev/null)")"
    fi
}

# ---------- 动态描述（写在 module.prop，卡片显示状态行） ----------
update_module_prop() {
    mp="$MOD_DIR/module.prop"; [ -f "$mp" ] || return 0
    total=$(acc_count)
    done_n=0
    today=$(date +%Y-%m-%d 2>/dev/null)
    for f in $(acc_files); do
        sf="$STATE_DIR/$(acc_key "$f").json"
        [ -f "$sf" ] || continue
        v=$(jget_bool "$(cat "$sf")" today_checked_in)
        [ "$v" = "true" ] && done_n=$((done_n+1))
    done
    rt=$(conf_get run_time "$(conf_get checkin_time 08:00)")
    desc="[✅ 运行中 | ${total}账号 | 今日 ${done_n}/${total} | 每日 ${rt} 执行] 定时签到+猫猫旅行，支持多账号与 WebUI 管理。"
    sed -i "s|^description=.*|description=$desc|" "$mp" 2>/dev/null
}

# ---------- OAuth 加账号（对齐上游 cmd/login 三端点 + DecorateAuthURL + 码表） ----------
# 生成 uuid v4 形态 loginSessionId（本地随机，非服务端凭证；官方仅透传）
uuid4() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        tr -d '\n' < /proc/sys/kernel/random/uuid 2>/dev/null
    else
        _h=$(date +%s%N 2>/dev/null | md5sum | cut -c1-32)
        printf '%s-%s-4%s-8%s-%s' "$(printf '%s' "$_h"|cut -c1-8)" "$(printf '%s' "$_h"|cut -c9-12)" \
            "$(printf '%s' "$_h"|cut -c14-16)" "$(printf '%s' "$_h"|cut -c17-19)" "$(printf '%s' "$_h"|cut -c20-31)"
    fi
}

# 授权链接装饰：CN(platform=workbuddy) 补 version + loginSessionId；ww_device_nonce 拿不到不补（不伪造指纹）
decorate_auth_url() {
    au="$1"
    case "$au" in *"?"*) sep='&' ;; *) sep='?' ;; esac
    case "$au" in
        *"version="*) ;;
        *) au="$au${sep}version=5.11.3"; sep='&' ;;
    esac
    case "$au" in
        *"loginSessionId="*) ;;
        *) au="$au${sep}loginSessionId=$(uuid4)" ;;
    esac
    printf '%s' "$au"
}

# pending 码：11217(token)/12151(account)；终态拒绝：12005/11212/11216
is_pending_code()  { case "$1" in 11217|12151) return 0 ;; *) return 1 ;; esac; }
is_fatal_code()    { case "$1" in 12005|11212|11216) return 0 ;; *) return 1 ;; esac; }

oauth_url() {
    # $1 非空 = 为这个已有账号重新授权（换凭据），不新增账号文件
    _reauth="${1:-}"
    rm -f "$FLAG_DIR/oauth.reauth" 2>/dev/null
    if [ -n "$_reauth" ] && [ ! -f "$ACC_DIR/$_reauth.json" ]; then
        printf '{"ok":false,"error":"no_account"}'; return 1
    fi
    if ! ensure_curl; then
        printf '{"ok":false,"error":"curl_perm","curl":"%s"}' "$(json_escape "$(head -c 300 "$CURL_ERR" 2>/dev/null)")"; return 1
    fi
    rid=$(req_id)
    hdrs="-H Content-Type:application/json -H X-Domain:www.workbuddy.cn -H X-Custom-Channel-Id:unknown"
    hdrs="$hdrs -H X-No-User-Id:true -H X-No-Enterprise-Id:true -H X-No-Department-Info:true -H X-No-Authorization:true"
    # shellcheck disable=SC2086
    r=$($CURL -sS --max-time 25 $DNS_OPT -X POST "$API_BASE/v2/plugin/auth/state?platform=workbuddy" \
        -H "Accept: application/json, text/plain, */*" -H "User-Agent: $UA" \
        -H "X-Product: SaaS" -H "X-Request-ID: $rid" $hdrs --data-raw '{}' 2>"$CURL_ERR")
    st=$(jget "$r" state)
    au=$(jget "$r" authUrl)
    if [ -z "$st" ] || [ -z "$au" ]; then
        code=$(jget_num "$r" code); msg=$(jget "$r" msg)
        cerr=$(head -c 300 "$CURL_ERR" 2>/dev/null)
        printf '{"ok":false,"error":"state_failed","code":"%s","msg":"%s","curl":"%s"}' "$code" "$(json_escape "$msg")" "$(json_escape "$cerr")"; return 1
    fi
    au=$(json_unescape "$au")
    au=$(decorate_auth_url "$au")
    [ -n "$_reauth" ] && printf '%s' "$_reauth" > "$FLAG_DIR/oauth.reauth"
    [ -n "$_reauth" ] && chmod 600 "$FLAG_DIR/oauth.reauth" 2>/dev/null
    rm -f "$FLAG_DIR/oauth.state" 2>/dev/null
    printf '%s' "$st" > "$FLAG_DIR/oauth.state"
    chmod 600 "$FLAG_DIR/oauth.state" 2>/dev/null
    log "OAuth 授权链接已生成 state=${st}… reauth=${_reauth:-new}"
    printf '{"ok":true,"state":"%s","authUrl":"%s","reauth":%s,"uid":"%s"}' \
        "$(json_escape "$st")" "$(json_escape "$au")" \
        "$([ -n "$_reauth" ] && echo true || echo false)" "$(json_escape "$_reauth")"
}

oauth_poll() {
    if ! ensure_curl; then
        printf '{"ok":false,"error":"curl_perm","curl":"%s"}' "$(json_escape "$(head -c 300 "$CURL_ERR" 2>/dev/null)")"; return 1
    fi
    st="$1"
    [ -z "$st" ] && st=$(cat "$FLAG_DIR/oauth.state" 2>/dev/null)
    [ -z "$st" ] && { printf '{"ok":false,"error":"no_state"}'; return 1; }
    # token 端点：无 x-domain，四个 x-no-*
    hdrs="-H X-No-User-Id:true -H X-No-Enterprise-Id:true -H X-No-Department-Info:true -H X-No-Authorization:true"
    # shellcheck disable=SC2086
    tr=$($CURL -sS --max-time 25 $DNS_OPT -X GET "$API_BASE/v2/plugin/auth/token?state=$st" \
        -H "Accept: application/json, text/plain, */*" -H "User-Agent: $UA" \
        -H "X-Product: SaaS" -H "X-Request-ID: $(req_id)" $hdrs 2>"$CURL_ERR")
    tok=$(jget_first "$tr" accessToken)
    if [ -z "$tok" ]; then
        code=$(jget_num "$tr" code); msg=$(jget "$tr" msg)
        if is_fatal_code "$code"; then
            printf '{"ok":false,"error":"fatal","code":"%s","msg":"%s"}' "$code" "$(json_escape "$msg")"; return 1
        fi
        if is_pending_code "$code"; then
            printf '{"ok":false,"error":"waiting","code":"%s"}' "$code"; return 1
        fi
        printf '{"ok":false,"error":"token_failed","code":"%s","msg":"%s"}' "$code" "$(json_escape "$msg")"; return 1
    fi
    # account 端点：x-domain + Bearer + 三个 x-no-*（无 x-no-authorization）
    hdrs2="-H X-Domain:www.workbuddy.cn -H X-No-User-Id:true -H X-No-Enterprise-Id:true -H X-No-Department-Info:true"
    # shellcheck disable=SC2086
    ar=$($CURL -sS --max-time 25 $DNS_OPT -X GET "$API_BASE/v2/plugin/login/account?state=$st" \
        -H "Accept: application/json, text/plain, */*" -H "User-Agent: $UA" \
        -H "X-Product: SaaS" -H "X-Request-ID: $(req_id)" $hdrs2 \
        -H "Authorization: Bearer $tok" 2>"$CURL_ERR")
    acode=$(jget_num "$ar" code)
    # 12151 = token 已发、账号信息还没落库 → pending，保留 state 供重试
    if is_pending_code "$acode"; then
        printf '{"ok":false,"error":"account_pending","code":"%s"}' "$acode"; return 1
    fi
    uid=$(jget_first "$ar" uid); [ -z "$uid" ] && uid=$(jget_first "$tr" uid)
    nick=$(jget "$ar" nickname); [ -z "$nick" ] && nick=$(jget "$ar" nickName)
    [ -z "$nick" ] && nick="WorkBuddy用户"
    dom=$(jget "$tr" domain); [ -z "$dom" ] && dom="www.codebuddy.cn"
    if [ -z "$uid" ]; then
        printf '{"ok":false,"error":"no_uid","raw":%s}' "$(json_escape "$ar")"; return 1
    fi
    # 重新授权：沿用原账号文件名，只换 token/nickname/domain，不新增账号
    _rk=$(cat "$FLAG_DIR/oauth.reauth" 2>/dev/null)
    _key="$uid"; [ -n "$_rk" ] && _key="$_rk"
    _ident=$(jwt_identity "$tok")
    # 按「稳定身份 ID」判重。同一个人每次扫码签发的 JWT 都不一样，
    # 只比 token 字符串会漏判 —— 这就是删掉重登后仍然两张卡片查同一个人的原因。
    for _of in $(acc_files); do
        [ "$(acc_key "$_of")" = "$uid" ] && continue
        [ -n "$_rk" ] && [ "$(acc_key "$_of")" = "$_rk" ] && continue
        _otok=$(acc_token "$_of"); _oident=$(acc_ident "$_of")
        _same=0; _why=token
        [ -n "$_otok" ] && [ "$_otok" = "$tok" ] && _same=1
        [ -n "$_ident" ] && [ -n "$_oident" ] && [ "$_ident" = "$_oident" ] && { _same=1; _why=identity; }
        if [ "$_same" = 1 ]; then
            _onick=$(acc_nick "$_of")
            rm -f "$FLAG_DIR/oauth.state" "$FLAG_DIR/oauth.reauth"
            log "拒绝重复身份: $nick 与已有账号 $_onick 相同 (by=$_why ident=${_ident:-none})"
            printf '{"ok":false,"error":"same_identity","nickname":"%s","by":"%s","ident":"%s"}' \
                "$(json_escape "$_onick")" "$_why" "$(json_escape "$_ident")"
            return 1
        fi
    done
    save_acc "$_key" "$nick" "$tok" "$dom" "$_ident"
    # 换凭据后旧状态缓存必须作废，否则新身份会继续显示上一任账号的积分
    rm -f "$FLAG_DIR/oauth.state" "$FLAG_DIR/oauth.reauth" "$STATE_DIR/$_key.json"
    log "账号已保存: $nick ($_key) ident=${_ident:-none} reauth=${_rk:-new} domain=$dom"
    refresh_state "$ACC_DIR/$_key.json" 2>/dev/null
    printf '{"ok":true,"uid":"%s","nickname":"%s","domain":"%s","ident":"%s","reauth":%s}' \
        "$(json_escape "$_key")" "$(json_escape "$nick")" "$(json_escape "$dom")" \
        "$(json_escape "$_ident")" "$([ -n "$_rk" ] && echo true || echo false)"
}

# ---------- WebUI 数据接口 ----------
cmd_accounts() {
    printf '['
    first=1
    for f in $(acc_files); do
        uid=$(acc_key "$f"); nick=$(acc_nick "$f"); dom=$(acc_domain "$f")
        fp=$(token_fp "$(acc_token "$f")")
        ident=$(acc_ident "$f")
        cred=${fp#"${fp%??????}"}
        # 重复凭据判定放到 WebUI 做（纯 JS，零 fork）：这里对每个账号再跑一遍
        # token_fp 会产生嵌套命令替换，多账号时在精简 shell 上明显拖慢 accounts。
        # 后端只输出 token_fp / cred，前端按指纹分组即可得出确定结论。
        en=$(jget_bool "$(read_acc "$f")" enabled); [ "$en" = "false" ] && en=false || en=true
        ac=$(cat "$FLAG_DIR/${uid}.checkin" 2>/dev/null); [ "$ac" = "0" ] && ac=false || ac=true
        at=$(cat "$FLAG_DIR/${uid}.travel" 2>/dev/null); [ "$at" = "0" ] && at=false || at=true
        sf="$STATE_DIR/$uid.json"
        stale=false
        if [ -f "$sf" ]; then
            js=$(cat "$sf")
            # 缓存与当前凭据不一致 = 这份数据属于换号前的那个人，不能拿来显示
            _sfp=$(jget "$js" token_fp)
            [ -n "$_sfp" ] && [ "$_sfp" != "$fp" ] && stale=true
        else
            js='{"today_checked_in":false,"credit_balance":0,"total_credits":0,"streak_days":0,"today_credit":0,"today_earned":0,"buddy":"","level":0,"completed":0,"rarity":"","instance_id":0,"travel_state":"","travel_location":"","travel_reward":0,"travel_limit":false,"travel_remaining":0}'
        fi
        # 合并账号基础信息与状态：用 JS 侧解析两段
        [ $first -eq 0 ] && printf ','
        printf '{"uid":"%s","nickname":"%s","domain":"%s","ident":"%s","token_fp":"%s","cred":"%s","cache_stale":%s,"enabled":%s,"auto_checkin":%s,"auto_travel":%s,"state":%s}' \
            "$(json_escape "$uid")" "$(json_escape "$nick")" "$(json_escape "$dom")" \
            "$(json_escape "$ident")" "$(json_escape "$fp")" "$(json_escape "$cred")" "$stale" \
            "$en" "$ac" "$at" "$js"
        first=0
    done
    printf ']'
}

# ---------- 当日获得积分（只读，不做推测） ----------
# 官方没有积分流水接口（实测 22 个候选路径全 404），也没有「当日获得」聚合字段。
# 但「当日获得」是可精确拆解的：
#   当日获得 = 今日签到积分（today_credit，仅今日已签时计入）
#            + 今日旅行奖励合计（travel/records 里 travel_date == 今天 的 reward_credit 求和）
# 因此不需要本地快照、不需要日切基准、不需要任何推算，字段全部来自官方接口。

# 纯数字校验：非数字一律当 0，避免 $(( )) 因空串/字母报错中断
num_or0() {
    case "${1:-}" in
        ''|*[!0-9-]*) printf '0' ;;
        -)           printf '0' ;;
        *)           printf '%s' "$1" ;;
    esac
}

# 从旅行记录里按 travel_date 精确汇总当天奖励
# 用 awk 按「字段对」解析，不依赖 travel_date / reward_credit 的先后顺序，
# 也不用 sed 的跨字段正则（真实负载里两者可能被嵌套对象隔开）。
travel_reward_on() {
    # $1=records json  $2=date(YYYY-MM-DD)
    printf '%s' "$1" | tr '{' '\n' | awk -v d="$2" '
    BEGIN { pend = ""; sum = 0 }
    {
      dt = ""; rc = ""
      if (match($0, /"travel_date"[ \t]*:[ \t]*"[^"]*"/)) {
        v = substr($0, RSTART, RLENGTH)
        sub(/^.*"travel_date"[ \t]*:[ \t]*"/, "", v); sub(/".*$/, "", v); dt = v
      }
      if (match($0, /"reward_credit"[ \t]*:[ \t]*-?[0-9]+/)) {
        v = substr($0, RSTART, RLENGTH)
        sub(/^.*:[ \t]*/, "", v); rc = v + 0
      }
      if (dt != "" && rc != "") { if (dt == d) sum += rc; pend = ""; next }
      if (dt != "") { pend = dt; next }
      if (rc != "") { if (pend == d) sum += rc; pend = "" }
    }
    END { print sum + 0 }'
}

# 当天旅行记录条数
travel_count_on() {
    printf '%s' "$1" | tr '{' '\n' | awk -v d="$2" '
    BEGIN { n = 0 }
    {
      if (match($0, /"travel_date"[ \t]*:[ \t]*"[^"]*"/)) {
        v = substr($0, RSTART, RLENGTH)
        sub(/^.*:[ \t]*"/, "", v); sub(/".*$/, "", v)
        if (v == d) n++
      }
    }
    END { print n + 0 }'
}

# 当天获得积分小结：总分 + 拆解（签到 / 旅行）
cmd_detail_earn() {
    f="$ACC_DIR/$1.json"
    [ -f "$f" ] || { printf '{"ok":false,"error":"no_account"}'; return 1; }
    tok=$(acc_token "$f"); dom=$(acc_domain "$f"); uid=$(acc_key "$f")
    today=$(date +%Y-%m-%d 2>/dev/null)

    cs=$(checkin_status "$tok" "$dom")
    r=$(http GET "$TRAVEL_BASE/activity/growth/buddy/travel/records?page_size=100" "$tok" "")
    [ -z "$cs" ] && cs='{}'
    [ -z "$r" ] && r='{}'

    # 签到侧
    t_checked=$(jget_bool_first "$cs" today_checked_in)
    t_credit=$(num_or0 "$(jget_num_first "$cs" today_credit)")
    # 余额改为透传字符串（可能是 3746.72 这类小数），不再过 num_or0 截断
    t_total=$(credit_balance "$cs" "$tok" "$uid")
    [ -n "$t_total" ] || t_total=0
    c_earn=0
    [ "$t_checked" = "true" ] && c_earn=$t_credit

    # 旅行侧（当天到账的奖励，含多次出行）
    tr_earn=$(num_or0 "$(travel_reward_on "$r" "$today")")

    earn=$(( c_earn + tr_earn ))

    printf '{"ok":true,"date":"%s","earned_today":%s,"earned_checkin":%s,"earned_travel":%s,"today_checked_in":%s,"today_credit":%s,"credit_balance":%s,"credits_total":%s,"travel_records_today":%s,"records":%s}\n' \
        "$(json_escape "$today")" "$earn" "$c_earn" "$tr_earn" \
        "$([ "$t_checked" = "true" ] && echo true || echo false)" \
        "$t_credit" "$t_total" "$t_total" "$(travel_count_on "$r" "$today")" "$r"
}

# 当天旅行记录条数
travel_count_on() {
    printf '%s' "$1" | tr '{' '\n' \
        | sed -n 's/.*"travel_date"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        | awk -v d="$2" '$1==d{n++} END{print n+0}'
}

# 取数诊断：把每个账号「官方状态接口实际返回了什么」摆出来。
# 只输出字段名与数字值、白名单用户标识，绝不输出 token / 凭据 / 完整原文。
# 用途：两个账号显示一样时，一眼分清是「服务端返回同一份数据」还是「本地取数/渲染错了」。
cmd_diag() {
    printf '['
    first=1
    for f in $(acc_files); do
        uid=$(acc_key "$f"); tok=$(acc_token "$f"); dom=$(acc_domain "$f")
        fp=$(token_fp "$tok"); cred=${fp#"${fp%??????}"}
        ident=$(acc_ident "$f")
        _cd=$(checkin_domain "$dom")
        # ① 账号 OAuth 自带域名（www.workbuddy.cn）：作为「聚合层」对照组
        c=$(http POST "https://$dom/v2/billing/meter/checkin-activity-status" "$tok" '{}')
        # ② 模块实际取数通道：v1.4.2 起走官方签到域 www.codebuddy.cn（失败自动回落 ①）
        b=$(checkin_status "$tok" "$dom")
        # ③④ 另外两个只读接口：确认服务端到底认不认这两份 token
        p=$(http GET "https://$dom/v2/activity/growth/profile" "$tok" "")
        bi=$(buddy_info "$tok" "$dom")
        ids=$(printf '%s' "$c" | tr ',{}' '\n\n\n' | awk '
          /"(uid|userId|user_id|sub|openid|nickname|name)"[ \t]*:/ {
            if (match($0, /"[A-Za-z_][A-Za-z0-9_]*"[ \t]*:[ \t]*"[^"]*"/)) {
              kv = substr($0, RSTART, RLENGTH); gsub(/[ \t]/, "", kv); print kv
            }
          }' | head -n 12 | tr '\n' ';' | sed 's/;$//')
        code=$(jget_num_first "$c" code)
        [ $first -eq 0 ] && printf ','
        printf '{"uid":"%s","domain":"%s","c_domain":"%s","b_domain":"%s","fp":"%s","cred":"%s","ident":"%s","code":%s,"c_bytes":%s,"b_bytes":%s,"p_bytes":%s,"bi_bytes":%s,"c_fields":"%s","b_fields":"%s","c_all":"%s","b_all":"%s","p_all":"%s","bi_all":"%s","ids":"%s"}' \
            "$(json_escape "$uid")" "$(json_escape "$dom")" \
            "$(json_escape "$dom")" "$(json_escape "$_cd")" \
            "$(json_escape "$fp")" "$(json_escape "$cred")" "$(json_escape "$ident")" "${code:--1}" \
            "${#c}" "${#b}" "${#p}" "${#bi}" \
            "$(json_escape "$(num_fields "$c")")" "$(json_escape "$(num_fields "$b")")" \
            "$(json_escape "$(field_digest "$c")")" "$(json_escape "$(field_digest "$b")")" \
            "$(json_escape "$(field_digest "$p")")" "$(json_escape "$(field_digest "$bi")")" \
            "$(json_escape "$ids")"
        first=0
    done
    printf ']'
}

cmd_logs() { tail -n 200 "$LOG_FILE" 2>/dev/null || printf '(暂无日志)'; }

cmd_service_status() {
    total=$(acc_count); done_n=0
    for f in $(acc_files); do
        sf="$STATE_DIR/$(acc_key "$f").json"; [ -f "$sf" ] || continue
        [ "$(jget_bool "$(cat "$sf")" today_checked_in)" = "true" ] && done_n=$((done_n+1))
    done
    running=false; [ -f "$PID_FILE" ] && running=true
    rt=$(conf_get run_time "$(conf_get checkin_time 08:00)")
    printf '{"running":%s,"accounts":%s,"checked":%s,"interval":%s,"run_time":"%s"}' "$running" "$total" "$done_n" "$INTERVAL" "$(json_escape "$rt")"
}

set_toggle() {
    # $1=uid  $2=checkin|travel  $3=0|1  -> 存到 config 的 per-uid 段（简化：独立文件）
    uid="$1"; key="$2"; val="$3"
    printf '%s' "$val" > "$FLAG_DIR/${uid}.${key}"
    log "开关: $uid $key=$val"
    printf '{"ok":true}'
}

set_config() {
    # $1=key  $2=value -> 改 config.json 顶层值（逐行重建，避免 sed 分区不匹配）
    # HH:MM 这类时间值必须写成 JSON 字符串，否则配置直接变成非法 JSON
    key="$1"; val="$2"
    out="$val"
    case "$val" in
        [0-9][0-9]:[0-9][0-9]) out="\"$val\"" ;;
    esac
    [ -f "$CONF" ] || printf '{\n  "checkin_enabled": true,\n  "travel_enabled": true\n}\n' > "$CONF"
    tmp="$CONF.tmp"; : > "$tmp"
    replaced=0
    while IFS= read -r line; do
        case "$line" in
            *"\"$key\""*)
                case "$line" in *,*) comma="," ;; *) comma="" ;; esac
                printf '  "%s": %s%s\n' "$key" "$out" "$comma" >> "$tmp"
                replaced=1 ;;
            *) printf '%s\n' "$line" >> "$tmp" ;;
        esac
    done < "$CONF"
    if [ "$replaced" -eq 0 ]; then
        { printf '{\n  "%s": %s,\n' "$key" "$out"; tail -n +2 "$tmp"; } > "$CONF.new"
        mv "$CONF.new" "$tmp"
    fi
    mv "$tmp" "$CONF"
    chmod 600 "$CONF" 2>/dev/null
    # 改执行时间即清除当日已跑标记：新时间点若已过，下一轮检查立即补跑一次
    case "$key" in
        run_time|checkin_time) rm -f "$FLAG_DIR/.last_run_date" ;;
    esac
    log "配置: $key=$val"
    printf '{"ok":true,"key":"%s","value":"%s"}' "$key" "$val"
}

# ---------- 入口 ----------
case "${1:-}" in
    daemon)        daemon ;;
    run)           run_all ;;
    run-one)       run_one "$2" ;;
    # 后台跑一轮：命令本身立即返回，避免同步 ksu.exec 把 WebView 线程堵死
    run-bg)        mkdir -p "$LOG_DIR"
                   mark="WEBUI_RUN_$(date +%s 2>/dev/null)"
                   printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$mark" >> "$LOG_FILE"
                   nohup sh "$SELF_DIR/wbsign.sh" run >> "$LOG_FILE" 2>&1 < /dev/null &
                   printf '{"ok":true,"status":"background","mark":"%s"}' "$mark" ;;
    # 只刷新状态缓存，不做签到/派遣。
    # WebUI 走 sync-bg 后台执行 + sync-status 轮询：同步 ksu.exec 会卡住 WebView 线程，
    # 多账号 × 多个 HTTPS 请求必然超时，表现为「点刷新没反应」。
    sync)          printf '%s' "$(date +%s 2>/dev/null)" > "$FLAG_DIR/sync.running"
                   n=0; for f in $(acc_files); do refresh_state "$f" && n=$((n+1)); done
                   rm -f "$FLAG_DIR/sync.running"
                   printf '{"ok":true,"synced":%s}' "$n" ;;
    sync-bg)       mkdir -p "$LOG_DIR"
                   printf '%s' "$(date +%s 2>/dev/null)" > "$FLAG_DIR/sync.running"
                   mark="WEBUI_SYNC_$(date +%s 2>/dev/null)"
                   printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$mark" >> "$LOG_FILE"
                   nohup sh "$SELF_DIR/wbsign.sh" sync >> "$LOG_FILE" 2>&1 < /dev/null &
                   printf '{"ok":true,"status":"background","mark":"%s"}' "$mark" ;;
    # 标记超过 150 秒视为上次同步被中断，清掉避免前端一直显示「同步中」
    # 单账号独立刷新：只查这一个账号、只写它自己的 state 文件，不碰其他账号。
    # 后台执行 + 复用 sync-status 轮询，避免同步 ksu.exec 卡住 WebView。
    refresh-bg)    mkdir -p "$LOG_DIR"
                   printf '%s' "$(date +%s 2>/dev/null)" > "$FLAG_DIR/sync.running"
                   nohup sh "$SELF_DIR/wbsign.sh" refresh "$2" >> "$LOG_FILE" 2>&1 < /dev/null &
                   printf '{"ok":true,"status":"background","uid":"%s"}' "$(json_escape "$2")" ;;
    sync-status)   if [ -f "$FLAG_DIR/sync.running" ]; then
                       _st=$(cat "$FLAG_DIR/sync.running" 2>/dev/null)
                       _now=$(date +%s 2>/dev/null)
                       case "${_st:-0}" in ''|*[!0-9]*) _st=0 ;; esac
                       case "${_now:-0}" in ''|*[!0-9]*) _now=0 ;; esac
                       if [ $(( _now - _st )) -gt 150 ]; then
                           rm -f "$FLAG_DIR/sync.running"; printf '{"running":false,"stale":true}'
                       else
                           printf '{"running":true}'
                       fi
                   else
                       printf '{"running":false}'
                   fi ;;
    status)        cmd_service_status ;;
    accounts)      cmd_accounts ;;
    earn)          cmd_detail_earn "$2" ;;
    logs)          cmd_logs ;;
    # 取数诊断：后台跑（每账号 4 次只读请求），结果落盘，前端轮询读取
    diag)          cmd_diag > "$FLAG_DIR/diag.result" 2>/dev/null
                   rm -f "$FLAG_DIR/diag.running"; printf '{"ok":true}' ;;
    diag-bg)       mkdir -p "$LOG_DIR"; rm -f "$FLAG_DIR/diag.result"
                   printf '%s' "$(date +%s 2>/dev/null)" > "$FLAG_DIR/diag.running"
                   nohup sh "$SELF_DIR/wbsign.sh" diag >> "$LOG_FILE" 2>&1 < /dev/null &
                   printf '{"ok":true,"status":"background"}' ;;
    diag-status)   if [ -f "$FLAG_DIR/diag.running" ]; then
                       _ds=$(cat "$FLAG_DIR/diag.running" 2>/dev/null); _dn=$(date +%s 2>/dev/null)
                       case "${_ds:-0}" in ''|*[!0-9]*) _ds=0 ;; esac
                       case "${_dn:-0}" in ''|*[!0-9]*) _dn=0 ;; esac
                       if [ $(( _dn - _ds )) -gt 240 ]; then
                           rm -f "$FLAG_DIR/diag.running"; printf '{"running":false,"error":"timeout"}'
                       else
                           printf '{"running":true}'
                       fi
                   elif [ -f "$FLAG_DIR/diag.result" ]; then
                       cat "$FLAG_DIR/diag.result"
                   else
                       printf '[]'
                   fi ;;
    # 手动签到/旅行：做完立刻刷新状态缓存，否则 WebUI 拿到的还是旧状态
    # （已签到却仍显示「手动签到」、按钮不变灰，就是这个原因）
    checkin)       tok=$(acc_token "$ACC_DIR/$2.json")
                   _r=$(do_checkin "$tok" "$(acc_domain "$ACC_DIR/$2.json")")
                   refresh_state "$ACC_DIR/$2.json" 2>/dev/null
                   printf '%s' "$_r" ;;
    travel)        tok=$(acc_token "$ACC_DIR/$2.json")
                   _r=$(travel_auto "$tok")
                   refresh_state "$ACC_DIR/$2.json" 2>/dev/null
                   printf '%s' "$_r" ;;
    refresh)       refresh_state "$ACC_DIR/$2.json"; rm -f "$FLAG_DIR/sync.running"; printf '{"ok":true}' ;;
    oauth-url)     oauth_url "" ;;
    reauth-url)    oauth_url "$2" ;;
    oauth-poll)    oauth_poll "$2" ;;
    # 删除账号要把该账号的开关、授权标记、状态缓存一起清掉。
    # 残留的 oauth.reauth 会把下一次扫码写进这个已删账号的文件名，
    # 残留的 state 会让重新登录后继续显示上一任账号的积分。
    remove)        rm -f "$ACC_DIR/$2.json" "$STATE_DIR/$2.json" \
                          "$FLAG_DIR/$2.checkin" "$FLAG_DIR/$2.travel" \
                          "$FLAG_DIR/oauth.reauth" "$FLAG_DIR/oauth.state"
                   log "账号已删除（连状态/开关/授权标记）: $2"; printf '{"ok":true}' ;;
    toggle)        set_toggle "$2" "$3" "$4" ;;
    config)        set_config "$2" "$3" ;;
    curlcheck)     if ensure_curl; then
                       printf '正常：root shell 与 curl 均可执行 (uid=%s)' "$(id -u 2>/dev/null)"
                   else
                       printf '异常：curl 不可执行 → %s' "$(head -c 200 "$CURL_ERR" 2>/dev/null)"
                   fi ;;
    start)         start_daemon ;;
    stop)          stop_daemon ;;
    *)             printf 'usage: wbsign.sh {daemon|run|run-bg|sync|sync-bg|sync-status|refresh|refresh-bg|diag|diag-bg|diag-status|status|accounts|earn|logs|checkin|travel|oauth-url|reauth-url|oauth-poll|remove|toggle|config|start|stop}\n' ;;
esac
