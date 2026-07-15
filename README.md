# Proxy Pulse v4.0.0

macOS 菜单栏全量 TUN 只读诊断工具。它通过系统网络证据识别主 TUN 与辅助 TUN，分别呈现 IPv4、IPv6、DNS、实际出口和目标服务状态。

## 核心诊断

- **主 TUN 识别**：综合 Network Service、`IsPrimaryInterface`、默认路由、目标有效路由与系统网络状态，动态识别 Shadowrocket 等主 TUN。
- **辅助 TUN 识别**：将 Tailscale 等并行 Network Extension 单列展示，保留各自接口与连接证据。
- **IPv4 / IPv6 / DNS 分层**：IPv6 采用有效路由、`scutil --nwi`、IPv6 路由表和接口地址组成辅助证据链；Fake-IP 解析结果作为 DNS 信息呈现。
- **捕获与出口分离**：TUN 捕获状态描述流量入口，出口身份描述公网结果，可识别 TUN 内 `DIRECT` 与 `PROXY` 策略产生的不同出口。
- **出口策略校验**：沿用 GitHub 旧版的 `ipapi.co/json/` 与 `api.ipify.org?format=json`，在用户确认后分别强制 IPv4 与 IPv6；两个地址族独立呈现 verified、partial、inconsistent 与 unavailable，并支持多个允许 IP。
- **核心服务诊断**：验证 Google、GitHub、Claude、Anthropic API 与 Claude Platform，按 DNS、连接、TLS、HTTP、区域限制和上游错误分类，显示 DNS、连接、TLS、TTFB 与总耗时。
- **遥测拒绝验证**：将 `statsig.anthropic.com` 与 `sentry.io` 单列为预期拒绝的策略断言；核心服务提供可用网络基线，两条遥测路径传输失败时显示“与拒绝策略一致”。
- **辅助配置审计**：系统代理、进程环境变量、`launchctl` 变量与网络服务中保存的休眠代理/PAC 进入折叠区，并按当前生效、进程作用域、休眠配置和状态待确认分层。
- **本地监听审计**：读取 TCP LISTEN 证据，区分仅本机、指定接口与全部接口的监听范围。
- **原有工具保留**：任意 IP 查询、PixelScan 与 IP2Location 快捷入口继续可用。

## 使用

- 左键点击菜单栏图标，打开或收起诊断面板。
- 标题栏“刷新”只更新本地网络快照。
- 点击“运行网络诊断”，确认两个旧版出口来源的 IPv4/IPv6 请求、5 个核心服务与 2 个遥测拒绝断言后启动；运行期间可取消，关联子进程会同步终止。
- 展开“高级诊断”查看域名结果与原始证据，展开“辅助配置”查看辅助 TUN 和代理残留。
- 右键点击菜单栏图标退出应用；点击面板外自动收起。

## 原生界面

界面采用 384×520pt 的原生 `NSPopover`。macOS 26 直接提供 Liquid Glass、箭头、圆角、阴影、动态外观与辅助功能透明度适配，下层应用内容继续透过系统材质可见，原前台应用保持前台。功能文字使用系统 primary / secondary 语义色，刷新与诊断按钮采用原生 glass button style。

## 远程端点契约

| 角色 | URL | 请求与判定 |
|---|---|---|
| 出口来源 | `https://ipapi.co/json/` | IPv4、IPv6 各一次；响应体 IP 是公网出口证据 |
| 出口来源 | `https://api.ipify.org?format=json` | IPv4、IPv6 各一次；与 ipapi 同地址族交叉验证 |
| 核心服务 | `https://google.com`、`https://github.com`、`https://claude.ai`、`https://api.anthropic.com`、`https://platform.claude.com` | 网络路径响应为服务证据 |
| 遥测拒绝 | `https://statsig.anthropic.com`、`https://sentry.io` | 传输层拒绝为策略生效；HTTP 可达进入注意状态 |

GitHub 旧版使用 ipapi 作为主请求、ipify 作为失败回退，并由系统自动选择地址族。当前版本保留两条精确 URL，将请求策略升级为“两来源 × IPv4/IPv6”，共 4 次出口请求。旧版把 8 个根 URL 平铺为服务探针，因此曾包含 `code.claude.com`；当前版本按“5 个核心服务可达性断言 + 2 个遥测拒绝断言”拆分，Claude Code 条目随之移除。来源 URL 保持固定，curl 的连接地址由 DNS/CDN 与 Fake-IP 映射动态分配；`198.18.0.0/15` 与 `::ffff:198.18.x` 会标为 Fake-IP，公网出口结论只采用服务响应体中的全局地址。

## 隐私与权限边界

- 启动与本地刷新只读取系统网络状态，Shadowrocket、Tailscale、系统代理、DNS、路由和环境配置保持原样。
- Proxy Pulse 以当前用户权限运行，诊断过程对系统和代理软件保持零写入。
- 远程出口与域名请求只在用户打开“运行网络诊断”确认页并点击“开始诊断”后发出；一次性授权令牌在任务开始时立即消费。
- 远程服务会接收到请求来源 IP、目标和请求时间；目标探针使用临时 URLSession，出口验证使用无 shell 的 `/usr/bin/curl --ipv4/--ipv6` 参数数组。两条路径都具备超时与取消边界。
- 两个遥测域名只在用户确认远程诊断后发起最小 HEAD 策略断言；目标路径失败且核心服务已建立可用网络基线时，结果与拒绝策略一致。Proxy Pulse 不发送遥测载荷。
- Shadowrocket、Tailscale 与系统网络的连接、断开及配置变更始终由用户操作。

## 构建与测试

需要 macOS 26+ 与 Xcode Command Line Tools（`xcode-select --install`）。

```bash
bash run-tests.sh
swiftc -typecheck ProxyPulseCore.swift ProxyPulseRemote.swift ProxyPulse.swift \
  -framework SwiftUI \
  -framework AppKit \
  -framework SystemConfiguration
bash build.sh
```

构建完成后可在仓库目录运行或安装：

```bash
open "Proxy Pulse.app"
cp -r "Proxy Pulse.app" /Applications/
```

## GitHub

https://github.com/taozhe6/ProxyPulse
