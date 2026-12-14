# -*- coding: utf-8 -*-
"""生成公开仓库用占位符版 build-profile.json5（清单 §17.5）。
真实材料已备份到 signing/build-profile.local.json5（gitignore）。"""
import re, pathlib, sys

p = pathlib.Path(r'C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56/twindesk-hmos/build-profile.json5')
s = p.read_text(encoding='utf-8')

# 按 key 名整体替换值，模式里不出现反斜杠，避免 shell/正则双重转义问题
def repl_key(key, placeholder):
    global s
    pat = re.compile('("' + key + r'": )"[^"]*"')
    s2 = pat.sub(lambda m: m.group(1) + '"' + placeholder + '"', s, count=1)
    assert s2 != s, 'NO MATCH: ' + key
    s = s2

repl_key('certpath', '<DevEco-auto-sign .cer path: C:/Users/<user>/.ohos/config/default_twindesk-hmos_<hash>.cer>')
repl_key('keyPassword', '<hex-keyPassword from DevEco auto-sign>')
repl_key('profile', '<DevEco-auto-sign .p7b path>')
repl_key('storeFile', '<DevEco-auto-sign .p12 path>')
repl_key('storePassword', '<hex-storePassword from DevEco auto-sign>')

# 头部注释追加 §17.5 约定
marker = '//       生成后把对应 signingConfig 填到下面即可，或直接沿用 build-hap.sh 的'
assert marker in s, 'marker not found'
s = s.replace(marker,
'''//       【清单 §17.5 约定】本文件在公开仓库里是「占位符版」：真实证书路径/加密
//       口令存于 signing/build-profile.local.json5（已 gitignore）。build-hap.sh
//       打包前自动用本地备份覆盖本文件、打包后恢复占位符，勿把真实材料提交上公网。
//       生成后把对应 signingConfig 填到下面即可，或直接沿用 build-hap.sh 的''')

p.write_text(s, encoding='utf-8')

# 校验：占位符版不得残留真实证书路径/加密口令
txt = p.read_text(encoding='utf-8')
bad = []
if 'C:\\Users\\mingh' in txt or 'C:/Users/mingh' in txt:
    bad.append('mingh-path')
if re.search(r'"(key|store)Password": "[0-9A-Fa-f]{20,}"', txt):
    bad.append('hex-password')
if bad:
    print('FAIL:', bad); sys.exit(1)
print('PLACEHOLDER-OK; hex-pw-left=False; mingh-path-left=False')
# 本地备份完好性
loc = pathlib.Path(r'C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56/twindesk-hmos/signing/build-profile.local.json5')
ltxt = loc.read_text(encoding='utf-8')
assert re.search(r'"(key|store)Password": "[0-9A-Fa-f]{20,}"', ltxt), 'local backup lost hex pw!'
print('LOCAL-BACKUP-INTACT')