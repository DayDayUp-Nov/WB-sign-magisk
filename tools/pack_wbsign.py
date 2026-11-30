import os, zipfile, stat, hashlib

import sys

# 仓库结构：<repo>/tools/pack_wbsign.py、<repo>/module/、<repo>/../release-artifacts/
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
base = os.path.normpath(os.path.join(repo, 'module'))
out = os.path.normpath(os.path.join(
    os.path.dirname(repo), 'release-artifacts',
    'WorkBuddy自动签到-纯净版-v1.4.6.zip'))

if not os.path.isdir(base):
    sys.exit('未找到模块源码目录: ' + base)
os.makedirs(os.path.dirname(out), exist_ok=True)

# Magisk 刷入所需的最小 META-INF
updater_script = 'require(firmwareprop = "ro.build.version.release") == "" || true;\n'
# 注意：Magisk 实际不依赖 updater-script 内容，只需文件存在

files = []
for root, dirs, fs in os.walk(base):
    dirs.sort(); fs.sort()
    for fn in fs:
        p = os.path.join(root, fn)
        rel = os.path.relpath(p, base).replace('\\', '/')
        files.append((rel, p))

with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    seen = set()
    # 目录项
    for rel, _ in files:
        parts = rel.split('/')
        for i in range(1, len(parts)):
            d = '/'.join(parts[:i]) + '/'
            if d not in seen:
                di = zipfile.ZipInfo(d)
                di.external_attr = (stat.S_IFDIR | 0o755) << 16
                z.writestr(di, b'')
                seen.add(d)
    # META-INF（Magisk 兼容）
    for meta in ['META-INF/', 'META-INF/com/', 'META-INF/com/google/', 'META-INF/com/google/android/']:
        if meta not in seen:
            di = zipfile.ZipInfo(meta)
            di.external_attr = (stat.S_IFDIR | 0o755) << 16
            z.writestr(di, b''); seen.add(meta)
    updater = 'META-INF/com/google/android/updater-script'
    zi = zipfile.ZipInfo(updater)
    zi.external_attr = (stat.S_IFREG | 0o644) << 16
    z.writestr(zi, updater_script)
    binary = 'META-INF/com/google/android/update-binary'
    zi = zipfile.ZipInfo(binary)
    zi.external_attr = (stat.S_IFREG | 0o755) << 16
    z.writestr(zi, b'#!/sbin/sh\nexit 0\n')
    # 实际文件
    for rel, p in files:
        zi = zipfile.ZipInfo(rel)
        if rel.endswith('.sh') or rel.startswith('bin/'):
            mode = 0o755
        elif rel.startswith('config/') or rel.startswith('data/'):
            mode = 0o600
        else:
            mode = 0o644
        zi.external_attr = (stat.S_IFREG | mode) << 16
        zi.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(zi, open(p, 'rb').read())

print('PACKED:', out, os.path.getsize(out), 'bytes')
print('SHA256:', hashlib.sha256(open(out, 'rb').read()).hexdigest())
with zipfile.ZipFile(out) as z:
    print('INTEGRITY:', 'PASS' if z.testzip() is None else 'FAIL')
    for n in z.namelist():
        if n.endswith('/'): continue
        i = z.getinfo(n)
        print('  %8d  %04o  %s' % (i.file_size, (i.external_attr >> 16) & 0o777, n))
