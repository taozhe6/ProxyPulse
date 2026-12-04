# Proxy Pulse v4.0.0

macOS 菜单栏全量 TUN 只读诊断工具。它通过系统网络证据识别主 TUN 与辅助 TUN，分别呈现 IPv4、IPv6、DNS、实际出口和目标服务状态。

## 核心诊断

- **主 TUN 识别**：综合 Network Service、`IsPrimaryInterface`、默认路由、目标有效路由与系统网络状态，动态识别 Shadowrocket 等主 TUN。
- **辅助 TUN 识别**：将 Tailscale 等并行 Network Extension 单列展示；接口或 Tailnet 地址形成数据通道证据，只有系统 `Connected` 的空会话进入“待确认”。
- **IPv4 / IPv6 / DNS 分层**：公共 IPv6 只采用有效目标路由形成路径结论；`scutil --nwi`、IPv6 路由表和接口地址保留为接口辅助证据。全部公共目标查询均无路由时，界面明确显示“无可用公网路由”。Fake-IP 解析结果作为 DNS 信息呈现。
- **捕获与出口分离**：TUN 捕获状态描述流量入口，出口身份描述公网结果，可识别 TUN 内 `DIRECT` 与 `PROXY` 策略产生的不同出口。
- **出口策略校验**：沿用 GitHub 旧版的 `ipapi.co/json/` 与 `api.ipify.org?format=json`；打开面板或点击刷新时分别强制 IPv4 与 IPv6，两个地址族独立呈现 verified、partial、inconsistent 与 unavailable，并支持多个允许 IP。
- **核心服务诊断**：验证 Google、GitHub、Claude、Anthropic API 与 Claude Platform，按 DNS、连接、TLS、HTTP、区域限制和上游错误分类，显示 DNS、连接、TLS、TTFB 与总耗时。
- **遥测拒绝验证**：将 `statsig.anthropic.com` 与 `sentry.io` 单列为预期拒绝的策略断言；核心服务提供可用网络基线，两条遥测路径传输失败时显示“与拒绝策略一致”。
- **辅助配置审计**：系统代理、进程环境变量、`launchctl` 变量与网络服务中保存的休眠代理/PAC 进入折叠区，并按当前生效、进程作用域、休眠配置和状态待确认分层。
- **本地监听审计**：读取 TCP LISTEN 证据，区分仅本机、指定接口与全部接口的监听范围。
- **原有工具保留**：任意 IP 查询、PixelScan 与 IP2Location 快捷入口继续可用。

## 使用

- 左键点击菜单栏图标，打开或收起诊断面板。
- 标题栏“刷新”同步更新本地网络快照与常规出口身份。
- “出口身份”首屏直接呈现双来源结果；展开“来源与连接说明”可查看固定 URL、动态连接地址、出口响应与允许 IP。
- 点击普通操作行“网络诊断…”，首次确认 5 个核心服务与 2 个遥测拒绝断言后启动；确认页可选择后续直接运行，“辅助配置”可恢复说明；运行期间可取消。
- 展开“高级诊断”查看 5+2 端点结果与原始证据，展开“辅助配置”查看说明偏好、辅助 TUN 和代理残留。
- 右键点击菜单栏图标退出应用；点击面板外自动收起。

## 原生界面

界面采用 304×580pt 的无箭头原生 `NSPanel`，宽度不超过系统 Wi‑Fi 浮层。面板内容由 macOS 26 `NSGlassEffectView` 的 Regular Liquid Glass 承载，并按明暗外观施加轻量灰阶校正，降低下层内容造成的暖色色偏；系统材质继续负责背景折射、圆角、阴影、动态外观与文字可读性，下层应用仍可透过材质辨认。面板以菜单栏图标中心为锚点并在屏幕边界内调整，点击面板外或按 Esc 自动收起；诊断说明以原生 Sheet 附着并保持交互。主结论、副证据与操作分别使用系统 headline、secondary 与普通菜单动作层级，路径状态采用左侧符号与左对齐信息层级。

## 远程端点契约

| 角色 | URL | 请求与判定 |
|---|---|---|
| 出口来源 | `https://ipapi.co/json/` | IPv4、IPv6 各一次；响应体 IP 是公网出口证据 |
| 出口来源 | `https://api.ipify.org?format=json` | IPv4、IPv6 各一次；与 ipapi 同地址族交叉验证 |
| 核心服务 | `https://google.com`、`https://github.com`、`https://claude.ai`、`https://api.anthropic.com`、`https://platform.claude.com` | 网络路径响应为服务证据 |
| 遥测拒绝 | `https://statsig.anthropic.com`、`https://sentry.io` | 传输层拒绝为策略生效；HTTP 可达进入注意状态 |

GitHub 旧版使用 ipapi 作为主请求、ipify 作为失败回退，并由系统自动选择地址族。当前版本保留两条精确 URL，将请求策略升级为“两来源 × IPv4/IPv6”，共 4 次常规出口请求。旧版把 8 个根 URL 平铺为服务探针，其中包含 `code.claude.com`；当前固定清单由 5 个核心服务可达性断言与 2 个遥测拒绝断言组成，Claude Code 无独立策略断言。来源 URL 保持固定，curl 的连接地址由 DNS/CDN 与 Fake-IP 映射动态分配；`198.18.0.0/15` 与 `::ffff:198.18.x` 会标为 Fake-IP，公网出口结论只采用服务响应体中的全局地址。

IPv6 本地路径与公网身份分别判定：有效目标路由确认本地公共 IPv6 路径；NWI、Network Service、IPv6 路由表和接口地址只描述接口状态。强制 IPv6 请求的响应体确认公网 IPv6 身份。请求经 IPv4-mapped Fake-IP 到达服务、响应体仍返回 IPv4 时，公网 IPv6 身份保持未形成，来源说明保留实际连接地址作为辅助证据。

## 隐私与权限边界

- 应用进程启动只建立菜单栏项目；每次展开面板或点击标题栏刷新都会读取本地状态，并向两个既定出口来源分别执行 IPv4/IPv6 常规校验，共 4 个出口请求。
- Proxy Pulse 以当前用户权限运行，诊断过程对系统和代理软件保持零写入。
- 5 个核心服务与 2 个遥测域名只由“网络诊断…”操作启动；首次说明确认会签发一次性授权令牌并在任务开始时立即消费。用户保存“以后直接开始”后，每次显式点击都会签发新的单次令牌。
- 远程服务会接收到请求来源 IP、目标和请求时间；目标探针使用临时 URLSession，出口校验使用无 shell 的 `/usr/bin/curl --ipv4/--ipv6` 参数数组。两条路径都具备超时与取消边界。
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
