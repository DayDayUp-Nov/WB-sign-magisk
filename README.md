# WorkBuddy 自动签到（纯净版）

一个用于安卓设备的 WorkBuddy 自动签到模块，支持 Magisk / KernelSU / APatch，自带 WebUI 管理界面。

当前版本：**v1.4.6**（versionCode 146）。

## 功能

- 每日定时签到 + 猫猫旅行（先领后派，达每日上限自动停），同一轮完成。
- 多账号管理，通过 WorkBuddy 官方 OAuth 扫码授权添加账号，凭据只存本机。
- WebUI：账号卡片、积分余额 / 今日获得 / 连续签到、手动签到 / 派遣、运行日志、取数诊断、执行层自检。
- 错过执行时间点时开机补跑一次，当天只跑一轮；已签账号自动跳过。
- 覆盖刷入保留账号与配置；卸载时清理凭据。

## 安全边界

- 纯 shell 实现，唯一二进制是内嵌的 arm64 静态 curl，仅用于 HTTPS 请求。
- 无后门、无第三方推送、无外联到非官方域名。代码外联域名仅 `copilot.tencent.com`、`www.workbuddy.cn`、`www.codebuddy.cn`。
- 写操作只限签到、旅行领取与派遣；审批 / 放行这类有后果的动作需要本人确认。
- 凭据不打印到日志、不进诊断输出。数据根目录为 `/data/adb/wbsign`（0700），覆盖刷入不丢账号。

## 安装

1. 在 Magisk / KernelSU / APatch 管理器中刷入 `WorkBuddy自动签到-纯净版-v1.4.6.zip`。
2. 重启设备。安装脚本会按 PID 停掉旧服务并清理旧 state 缓存。
3. 打开模块 WebUI，用 WorkBuddy App 扫码添加账号。
4. 在设置页确认执行时间（默认 `08:00`），可按需调整。

刷完若 WebUI 仍显示旧版本号，多为管理器 WebView 缓存，清缓存重开即可。

## 积分余额口径

卡片上的「积分余额」来自 App 余额接口 `POST /billing/meter/get-user-resource-summary`（不带 `/v2`）的 `data.TotalCredits`。真机该字段是带引号字符串，例如 `"860.3300051"`，模块按 App 口径截取两位小数显示。

`checkin-activity-status` 的 `total_credits` 是**签到累计**（连续天数 × 每日积分），不是余额，只在余额接口不可用时作为兜底。旧版曾长期把它当余额显示，这是 v1.4.3～v1.4.6 连续修复的问题。

## 目录结构

```
module/              模块源码（刷入包的原始文件）
  bin/wbsign.sh      核心引擎（纯 shell）
  bin/curl           arm64 静态 curl
  webroot/index.html WebUI
  config/config.json 默认配置
  *.sh               安装 / 启动 / 动作 / 卸载脚本
tools/               打包与审计脚本
docs/                使用清单、官方接口依据（第三方资料）
tests/wbmock143/     mock 测试环境（账号 token 均为假串）
```

成品 zip 通过 GitHub Release 分发，不在本仓库树内。

## 构建与审计

`tools/pack_wbsign.py` 与 `tools/audit_wbsign.py` 写在原作者本机路径上，克隆后需先把脚本顶部的 `base`、`out`、`pkg` 改成自己的目录。审计覆盖 ZIP 完整性、必需文件、作者、版本号三处一致、覆盖刷入重启逻辑、curl 架构与 SHA、危险外联特征、核心接口与函数、域名白名单、文件权限等，当前基线 **57/57 PASS**。

```bash
sh -n module/bin/wbsign.sh
sh -n module/customize.sh
node --check module/webroot/index.html
python tools/pack_wbsign.py
python tools/audit_wbsign.py
```

## 版本规则

修复 → `x.y.z+1`；新增功能 → `x.y+1.0`；架构 / 破坏性 → `x+1.0.0`。每次更新要改版本号、跑审计、更新使用清单、归档旧包。升版本必须同时改 `module.prop` 与 `webroot/index.html` 的硬编码标题——历史上出现过管理器显示新版本、WebUI 仍显示旧版本的错配。

版本沿革见 [CHANGELOG.md](CHANGELOG.md)。

## 许可与第三方

- 本模块代码：MIT，见 [LICENSE](LICENSE)，作者 JYD。
- `docs/官方接口依据/`：来自第三方技能 `totorosir-workbuddy-score`（作者 totorosir，许可证 MIT-0），仅作接口依据归档，版权归原作者。
- `module/bin/curl`：arm64 静态构建，来源见使用清单。
- 本项目与 WorkBuddy 官方无隶属关系。使用前请确认符合相应服务条款。

作者：JYD
