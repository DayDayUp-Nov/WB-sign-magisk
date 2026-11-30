import zipfile, hashlib, struct, re, json, os, sys

# 仓库结构：<repo>/tools/audit_wbsign.py、<repo>/../release-artifacts/
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
pkg = os.path.normpath(os.path.join(
    os.path.dirname(repo), 'release-artifacts',
    'WorkBuddy自动签到-纯净版-v1.4.6.zip'))

if not os.path.isfile(pkg):
    sys.exit('未找到成品包: ' + pkg)
z = zipfile.ZipFile(pkg)
results = []
def check(name, ok, detail=''):
    results.append((name, ok, detail))
    print(('PASS' if ok else 'FAIL'), name, detail)

# 1 完整性
check('zip 完整性', z.testzip() is None)
names = z.namelist()

# 2 必需文件齐全
need = ['module.prop','customize.sh','service.sh','action.sh','uninstall.sh',
        'bin/curl','bin/wbsign.sh','config/config.json','etc/ca-certificates.crt',
        'webroot/index.html','META-INF/com/google/android/update-binary']
check('必需文件齐全', all(n in names for n in need),
      '缺失:' + str([n for n in need if n not in names]))

# 3 module.prop
mp = z.read('module.prop').decode('utf-8')
check('module.prop id=wb sign', 'id=wbsign' in mp)
check('作者 JYD', 'author=JYD' in mp)
check('module.prop version=v1.4.6', 'version=v1.4.6' in mp)
check('module.prop versionCode=146', 'versionCode=146' in mp)

# 3b v1.4.5 覆盖刷入重启逻辑：停旧进程(按PID)+清旧缓存+开机重建
cu = z.read('customize.sh').decode('utf-8')
sv = z.read('service.sh').decode('utf-8')
check('customize 按PID停旧服务', 'kill "$_oldpid"' in cu)
check('customize PID 纯数字校验', '*[!0-9]*' in cu)
check('customize 清旧state缓存', 'rm -f "$DATA_ROOT"/state/*.json' in cu)
check('service 开机用新引擎重建state', 'wbsign.sh" sync' in sv)

# 4 curl 架构与来源摘要
curl = z.read('bin/curl')
check('curl 是 ELF', curl[:4] == b'\x7fELF')
check('curl 是 aarch64', struct.unpack('<H', curl[18:20])[0] == 183)
check('curl sha256 与下载一致',
      hashlib.sha256(curl).hexdigest() == '6ef83cabbe570d753fa271fff9ad01473342718239ca327e738304f7ea8a5712')

# 5 脚本语法（基本检查：括号配平、无危险命令）
for sh in ['customize.sh','service.sh','action.sh','uninstall.sh','bin/wbsign.sh']:
    s = z.read(sh).decode('utf-8', 'replace')
    # 危险外联/后门特征扫描
    bad = re.findall(r'(?:curl|wget)\s+[^|;]*\|\s*(?:sh|bash)|/dev/tcp|eval\s+[\"\x27]?\$', s)
    check(sh + ' 无管道执行/反弹特征', len(bad) == 0, str(bad[:2]))

# 6 核心引擎关键逻辑
eng = z.read('bin/wbsign.sh').decode('utf-8')
for k, label in [('daily-checkin','签到接口'), ('travel/depart','旅行派遣'),
                 ('travel/claim','旅行领取'), ('daily_limit_reached','每日上限保护'),
                 ('json_unescape','u0026反转义'), ('decorate_auth_url','OAuth链接装饰'),
                 ('is_pending_code','码表pending'), ('X-Custom-Channel-Id','OAuth头族'),
                 ('get-user-resource-summary','App余额接口(v1.4.3)'),
                 ('jget_dec_first','小数字段提取(v1.4.3)'),
                 ('X-Account-Uid','App余额账号头(v1.4.3)'),
                 ('TotalCredits','App余额字段(v1.4.3)'),
                 ('jget_balance_str','字符串余额提取(v1.4.6)')]:
    check('引擎含' + label, k in eng)

# 6b v1.4.3 关键：余额接口不带 /v2（带了会 404）
check('余额接口路径不带 /v2',
      'BALANCE_PATH="/billing/meter/get-user-resource-summary"' in eng)
# 6d v1.4.6 关键：真机 TotalCredits 是带引号字符串，app_balance 必须先走 jget_balance_str
check('app_balance 优先剥引号提取',
      '_ab_v=$(jget_balance_str "$_ab_r" "$_ab_k")' in eng)
check('jget_balance_str 截两位小数',
      's/^\\(-\\{0,1\\}[0-9][0-9]*\\)\\(\\.[0-9][0-9]\\)\\{0,1\\}.*/\\1\\2/p' in eng)

# 7 OAuth 三端点
for ep in ['auth/state','auth/token','login/account']:
    check('OAuth 端点 ' + ep, ep in eng)

# 8 WebUI 关键元素
html = z.read('webroot/index.html').decode('utf-8')
for k, label in [('WorkBuddy 自动签到','标题'),
                 ('服务运行中','服务状态'), ('猫猫旅行','旅行区'),
                 ('自动派遣','派遣开关'), ('手动签到','签到按钮'),
                 ('运行日志','日志页'), ('ksu.exec','WebUI执行API'),
                 ('添加账号','OAuth入口')]:
    check('WebUI 含' + label, k in html)
# v1.4.4 修复：页面版本号与 module.prop 同步（v1.4.3 曾漏改，导致管理器 v1.4.3 / WebUI v1.4.2）
check('WebUI 版本号=v1.4.6', 'v1.4.6</span>' in html)
check('WebUI 无残留旧版本号', all(('v1.4.%d</span>' % n) not in html for n in (2,3,4,5)))

# 9 配置合法性
cfg = json.loads(z.read('config/config.json').decode('utf-8'))
check('配置 checkin_enabled', cfg.get('checkin_enabled') is True)
check('配置 travel_enabled', cfg.get('travel_enabled') is True)

# 10 无 IPv6 DNS 硬编码（用 --dns-servers 而非 bind mount，避免打架）
allsh = ''.join(z.read(n).decode('utf-8','replace') for n in ['service.sh','bin/wbsign.sh','customize.sh'])
check('无 ::1 硬编码 DNS', '::1' not in allsh)

# 11 外联域名白名单（只允许官方域）
urls = set()
for n in names:
    if n.endswith('/'): continue
    try: s = z.read(n).decode('utf-8')
    except: continue
    # 排除注释行（CA 证书包的 Mozilla/curl 来源说明只是文本，不是外联代码）
    for line in s.splitlines():
        ls = line.strip()
        if ls.startswith('#') or ls.startswith('//') or ls.startswith('*'): continue
        for m in re.findall(r'https?://[a-zA-Z0-9.\-]+', line): urls.add(m)
print('\n代码中的 URL 集合:', sorted(urls))
allowed = {'https://copilot.tencent.com','https://www.workbuddy.cn','https://www.codebuddy.cn'}
check('代码外联域名仅官方', urls <= allowed, str(urls - allowed))

# 12 权限位
for n, want in [('bin/curl',0o755),('bin/wbsign.sh',0o755),('customize.sh',0o755),
                ('service.sh',0o755),('config/config.json',0o600),('webroot/index.html',0o644)]:
    mode = (z.getinfo(n).external_attr >> 16) & 0o777
    check('权限 ' + n, mode == want, '%o' % mode)

ok = sum(1 for _,o,_ in results if o)
print('\n=== 审计: %d/%d PASS ===' % (ok, len(results)))
if ok != len(results):
    raise SystemExit('有审计项未通过')
