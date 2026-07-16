# ProxyPulse 全量 TUN 改进计划

状态：阶段 0–4 已实现并验收
基线日期：2026-07-14（America/Los_Angeles）
本轮产物：session log 调研、状态模型、诊断实现、原生玻璃 UI、自动化测试与安装候选；系统网络与 VPN 配置保持原样

## 1. 目标与产品边界

ProxyPulse 将围绕全量 TUN 提供只读网络观测，直接回答五个问题：

1. 当前主网络捕获模式是什么，主 TUN 接口是哪一个？
2. IPv4、IPv6 和 DNS 分别经过哪条路径？
3. 当前实际出口是否符合用户保存的出口策略？
4. 目标域名在哪个阶段出现问题：DNS、连接、TLS、HTTP 或区域限制？
5. 系统代理、环境变量和局域网监听中是否存在迁移残留？

应用保持纯只读：读取系统状态、执行用户可见的网络探针、展示证据；Shadowrocket、Tailscale、系统代理、环境变量和日志设置均由用户掌控。应用进程启动建立菜单栏项目；每次展开面板采集本地快照并常规校验两个既定出口来源；5 个核心服务与 2 个遥测断言由显式操作触发，并展示目标、时间、超时和隐私成本。

## 2. Session log 证据

### 2.1 日志事实

| 时间 | 证据 | 对计划的约束 |
|---|---|---|
| 2026-03-16/17 | `/Users/taozhe/.codex/sessions/2026/03/16/rollout-2026-03-16T17-27-04-019cf930-65ef-7dc3-a043-ba17a58156a7.jsonl` | 初版围绕 `scutil --proxy`、终端环境变量、`launchctl` 三条显式代理路径构建；后台执行修复了 `waitUntilExit()` 阻塞主线程造成的启动崩溃。 |
| 2026-07-09 | `/Users/taozhe/.codex/sessions/2026/07/08/rollout-2026-07-08T10-33-42-019f42ca-e9ab-7922-a572-b317d6eca361.jsonl` | 用户明确把 ProxyPulse 定义为“全局代理只读工具”，并指出旧检测方式已经失配。 |
| 2026-07-09 | 同一日志 | 全量 TUN 迁移完成后，系统 HTTP/HTTPS/SOCKS/PAC 关闭，默认路由与 DNS 进入 `utun7`，浏览器使用 `198.18.0.0/15` Fake-IP。 |
| 2026-07-09 | 同一日志 | Node 请求进入 TUN 后，Shadowrocket 的 `DIRECT` 策略仍可产生家庭公网出口。该证据要求把“流量捕获”和“出口身份”拆成两个结果。 |
| 2026-07-14 | `/Users/taozhe/.codex/sessions/2026/07/13/rollout-2026-07-13T19-49-53-019f5e87-eb0c-7830-979e-195df4c47b81.jsonl` | 代码审计将 TUN 漏判列为 P1；审计同时确认现有探针会把多数 HTTP 响应统一记作 `.ok`，从而把“服务器有响应”显示成“Claude 可用”。 |
| 2026-03-27 | `/Users/taozhe/.codex/sessions/2026/03/25/rollout-2026-03-25T15-01-11-019d2704-11f0-7f63-89dd-b627fdf6c572.jsonl` | 旧版会自动访问 8 个目标域名与 2 个出口信息服务；主动外连需要在 UI 中透明呈现，并支持超时、取消和目标控制。 |

### 2.3 GitHub 旧版端点基线

GitHub 默认分支 `taozhe6/ProxyPulse@726621b` 是旧版远程端点的权威来源：出口与地理信息使用 `https://ipapi.co/json/`，出口回退/交叉验证使用 `https://api.ipify.org?format=json`；服务探针使用 Google、GitHub 与 6 个 Claude 相关域名的 HTTPS 根地址。当前版本保留两条出口 URL，并将域名契约拆分为 5 个核心服务可达性断言与 2 个遥测拒绝断言；旧版 8 域名平铺清单中的 `code.claude.com` 随之移除。

### 2.2 当前只读现场

- Shadowrocket 已连接，`IsPrimaryInterface=1`，主接口为 `utun7`。
- IPv4 默认路由与首选 DNS 经 `utun7`；DNS 地址位于 `198.18.0.0/15` Fake-IP 网段。
- Tailscale Network Extension 可处于系统 `Connected`、应用后端 `NeedsLogin` 的空会话；接口或 Tailnet 地址负责确认辅助 TUN 数据通道。
- `scutil --proxy` 只含 `FTPPassive`；进程环境与 `launchctl` 常见代理变量为空。
- Shadowrocket 的 `1082` 监听仅绑定 `127.0.0.1` 与 `::1`。
- IPv6 同时出现物理接口和多个 `utun` 路由信号，需要独立做有效路由与出口验真。
- 仓库为 734 行单文件 SwiftUI/AppKit 应用，自动化测试覆盖为 0；`swiftc -typecheck` 通过。
- Git 工作树在计划写入前保持干净，`main` 比 `origin/main` 多一个 README 截图提交；该提交完整保留。

## 3. 当前缺陷与优先级

### P0：状态真相错误

1. 三通道卡把全量 TUN 显示成三个“断”。
2. 任意 `utun` 都可能来自 Tailscale、iCloud Private Relay 或其他 Network Extension；主 TUN 需要 `IsPrimaryInterface` 与有效路由共同确认。
3. IPv4、IPv6、DNS 当前混成一个模糊的“代理开启”概念，旁路风险缺少独立状态。

### P1：诊断语义过度承诺

1. HTTP `403/404/405/500` 当前都会进入 `.ok`。
2. “网络可达”“HTTP 端点状态”“已登录服务可用”缺少分层。
3. 单个目标 IP 难以适配轮换出口、双栈网络和同一地区的多个住宅出口。
4. 单一 IP 信息服务可能受分流策略或短时故障影响。
5. 打开菜单会自动触发多组外连，用户难以在发出请求前看到目标与测试范围。

### P2：工程可靠性

1. 单文件结构让命令解析、状态推导和 UI 映射难以单测。
2. Shell 命令经 `/bin/bash -c` 执行，后续加入动态目标时会扩大参数边界。
3. 快速连续刷新可能出现旧任务晚到并覆盖新结果。
4. 当前构建只有 arm64、ad-hoc 签名和手工安装验证。
5. `Info.plist` 允许任意 ATS 加载，而当前业务请求均为 HTTPS。

## 4. 目标状态模型

状态拆为五个彼此独立的维度，UI 再基于它们生成总览：

| 维度 | 建议枚举 | 证据来源 |
|---|---|---|
| 捕获模式 | `fullTun` / `systemProxy` / `direct` / `indeterminate` | `scutil --nc list/status`、`route`、`scutil --nwi` |
| 地址族路径 | `tunneled(interface)` / `physical(interface)` / `unavailable` / `ambiguous` | IPv4/IPv6 默认路由与代表性目标的有效路由 |
| DNS 路径 | `tunneled(interface)` / `physical(interface)` / `ambiguous` | `scutil --dns`、`scutil --nwi`、解析结果 |
| 出口策略 | `allowed` / `mismatch` / `inconsistent` / `unknown` | 至少两个独立 HTTPS 出口源、用户保存的策略 |
| 目标服务 | `reachable` / `restricted` / `rateLimited` / `upstreamError` / `unreachable` | URLSession 错误、HTTP 状态、重定向目标、Task Metrics |

总览状态建议：

- **全量 TUN 正常**：主 TUN 证据一致，IPv4 与 DNS 进入主 TUN，启用的地址族出口符合策略。
- **需要关注**：IPv6 物理旁路、DNS 接口分歧、出口不匹配或部分目标异常。
- **网络中断**：系统网络不可达或全部关键探针失败。
- **证据不足**：系统命令失败、输出格式未知或多个信号冲突。

“证据不足”保留真实不确定性，避免把解析失败显示成直连或泄漏。

## 5. 检测设计

### 5.1 主 TUN 识别

1. 用 `getifaddrs` 枚举 `UP + RUNNING + POINTOPOINT` 候选接口，用 `SCDynamicStore` 读取系统名义主接口。
2. 用 `scutil --nc list` 枚举已连接 Network Service；对每个服务读取 `scutil --nc status <service>`，提取 `IsPrimaryInterface`、`InterfaceName`、`ServerAddress`、`TunnelIncludeAllNetworksKey` 和连接状态。
3. 用 `route -n get default`、多个代表性 IPv4 目标路由与 `scutil --nwi` 交叉确认主接口。
4. IPv6 使用默认路由、多个代表性 IPv6 目标路由、`netstat -rn -f inet6` 与 reachability 交叉确认。
5. `IsPrimaryInterface=1` 且关键目标的有效路由一致时，服务进入 `primaryTunnel`；其余已连接服务由接口或隧道地址确认后进入 `secondaryTunnels`，仅有系统会话状态的服务进入 `unverifiedTunnels`。
6. 双 `/1`、多默认路由和 split route 依靠具体目标路由消歧。
7. 接口名动态读取，界面与测试均不写死 `utun7`。

`NETunnelProviderManager` 只能读取调用应用自行创建的配置，因此核心判定采用公开系统状态与有效路由证据。

### 5.2 DNS 路径

1. 解析 `scutil --dns` 的首选 resolver、nameserver、`if_index` 与接口名。
2. 将 resolver 接口与 `primaryTunnel.interface` 比对。
3. 将 `198.18.0.0/15` 解析结果标为 Fake-IP 信息，保持中性状态。
4. 本地证据用于判断“DNS 是否交给主 TUN”；完整 DNS 出口归属需要受控远端测试，因此放入可选增强，并在运行前展示隐私说明。

### 5.3 遗留配置

- `scutil --proxy`、当前进程环境、`launchctl getenv` 进入“辅助配置”折叠区。
- 全量 TUN 下的空值显示为“整洁”。
- loopback 本地监听显示为“仅本机”；非 loopback 监听显示为“局域网可达”。
- 代理资产按 `active`、`process-scoped`、`dormant`、`uncertain` 分类；休眠网络服务中的 PAC/代理地址与 LaunchAgent 单列展示。
- 遗留配置参与风险提示，同时保持捕获模式结论独立。

### 5.4 出口身份

1. 使用无 shell 的 `/usr/bin/curl` 参数数组查询两个独立 HTTPS 出口源，并显式强制 IPv4 / IPv6 地址族。
2. IPv4 与 IPv6 分开探测；地址族缺失进入 `unavailable`。
3. 两个来源返回同一地址后形成一致出口；结果分歧进入 `inconsistent`。
4. 现有单个目标 IP 升级为出口策略，第一版支持多个允许 IP；后续可扩展 CIDR、ASN、国家与地区。
5. 捕获状态与出口策略分别展示，因为 TUN 内部的 `DIRECT` 与 `PROXY` 规则会产生不同公网身份。
6. 每次展开面板与标题栏刷新常规执行“两来源 × IPv4/IPv6”；固定来源 URL、动态连接地址和响应体出口身份在首屏相邻的来源说明中呈现。
7. IPv6 本地捕获与公网身份分层判定；IPv4-mapped Fake-IP 连接成功且响应体返回 IPv4 时显示“路径已捕获，公网身份未形成”，连接地址作为辅助证据保留。

### 5.5 目标服务探针

1. 用户在确认页授权后，诊断固定执行 5 个核心服务可达性断言与 2 个遥测拒绝断言；`code.claude.com` 条目已移除。
2. 每个目标定义明确 URL、HTTP 方法、预期结果、允许状态集合与特殊重定向规则。
3. URLSession 错误细分为 DNS、连接超时、连接拒绝、TLS、连接中断和无网络。
4. `URLSessionTaskMetrics` 提供 DNS、连接、TLS 与首字节耗时。
5. HTTP 状态采用以下语义：
   - `2xx`：端点成功。
   - 普通 `3xx`：端点可达并发生重定向。
   - 区域限制重定向：`restricted`。
   - `401`：端点可达，需要认证。
   - `403`：端点可达，访问受限。
   - `404/405`：网络路径可达，端点契约需要核对。
   - `429`：端点可达，触发限流。
   - `5xx`：上游服务错误。
6. 遥测目标路径失败并且核心服务至少一个路径可达时，结果与拒绝策略一致；`.offline` 与 `.cancelled` 保持证据不足。
7. 总览文案使用“网络路径可达”“目标受限”“上游错误”“拒绝断言符合”等可验证表述；登录态由用户实际会话确认。
8. 基础页面默认展示本地快照与常规出口身份；5 个核心服务和 2 个遥测断言进入按需诊断，首次运行展示精确 URL、可见数据与超时说明，并提供后续直接运行偏好和恢复入口。

## 6. 代码结构计划

### 6.1 原生 SwiftUI 视觉约束

现有界面由多张等权灰色卡片、重复刷新按钮、绿色状态胶囊、彩色快捷入口和分段入场动画构成。新版采用 macOS 原生信息面板语义，让网络事实成为视觉焦点。

#### 信息结构

```text
标题栏：Proxy Pulse                         刷新
状态摘要：全量 TUN 正常 · Shadowrocket · utun7
────────────────────────────────────────────
IPv4 路径        经 utun7
IPv6 路径        需要关注 / 不可用 / 经 utun7
DNS 路径         经 utun7 · Fake-IP
出口身份         IPv4 / IPv6 已验证
来源与连接说明 ▸ 固定 URL / 动态连接地址 / 响应体出口
────────────────────────────────────────────
网络诊断…        普通操作行
高级诊断 ▸
辅助配置 ▸
```

- 首屏按“总览 / 本地路径 / 出口身份 / 目标状态 / 普通操作”分层，主值使用 semibold，副证据左对齐并使用 secondary。
- 5 个核心服务、2 个遥测拒绝断言、原始证据、辅助 TUN、系统代理残留和监听端口进入自定义克制折叠行。
- PixelScan、IP2Location、Claude 与 Usage 作为低层级 `Link` 或菜单项。
- 每次展开面板与标题栏刷新负责本地快照和常规出口身份；“网络诊断…”普通操作行负责 5+2 端点。
- ChatGPT 26.707.72221 的原生 Tray 菜单与本机 HotspotTraffic 的 `NSStatusItem + NSMenu` 提供参考：系统材质、三项上限、主副标题、分隔线分组与底部普通操作。

#### 控件与材质

- 使用原生 `NSPopover` 承载状态栏内容；macOS 26 自动提供 Liquid Glass、箭头、圆角、阴影与辅助功能透明度适配。
- Popover 通过状态栏锚点显示，原前台应用继续保持前台；浅深色可读性由系统语义色与低强度动态背景偏置共同保证。
- 内容采用 `ScrollView`、`Label`、细分隔线和自定义左对齐状态行；`LabeledContent` 保留给展开后的窄证据项。
- 整块 Popover 使用系统原生动态玻璃；刷新使用 `.glass`，首屏诊断使用 `.plain` 普通操作行，确认 Sheet 的“取消”和“开始诊断”均使用中性 `.bordered`。
- 菜单栏图标继续采用单色 SF Symbol 与模板渲染。
- 状态图标采用 SF Symbols；文字始终携带完整状态，颜色提供辅助线索。
- 蓝色保留为系统 accent；绿色、橙色、红色只表达健康、注意和故障。
- IP、接口名与延迟使用 `.monospacedDigit()`；标题、说明和域名使用系统字体层级。

#### 密度与动效

- 原生 `NSPopover` 内容宽度为 384pt、高度为 580pt；主结论、常规出口与诊断动作在首屏呈现，展开内容在原生滚动区内承载。
- 使用 8/12/16pt 系统化间距，分隔线承担分组，系统 inset 承担边界。
- 动效限定为系统默认展开、折叠和加载反馈。
- 核心状态在默认尺寸首屏完整可见；高级证据按需展开。
- 深色模式、增大文字、键盘焦点与 VoiceOver 纳入视觉验收。

#### 视觉验收

1. 默认界面最多出现一个高强调按钮。
2. 标题栏只出现一个刷新动作。
3. 高级诊断默认折叠，核心状态无需滚动即可读取。
4. 每个状态同时具备图标或文字标签，颜色不承担唯一语义。
5. 界面使用系统字体、系统色、系统材质和系统控件样式。
6. 自定义阴影、彩色卡片底、状态胶囊和分段入场动画数量为 0。
7. 浅色与深色截图均通过层级、对比度、截断和布局检查。

### 6.2 文件结构

建议新增以下文件，同时保留 `ProxyPulse.swift` 作为 App/UI 入口：

```text
ProxyPulse.swift
ProxyPulseCore.swift
Package.swift
Tests/
  ProxyPulseCoreTests/
    NetworkSnapshotParserTests.swift
    NetworkAssessmentTests.swift
    ProbeClassifierTests.swift
    RefreshGenerationTests.swift
    Fixtures/
      full-tun-primary-plus-secondary/
      legacy-system-proxy/
      direct-network/
      ipv6-physical-bypass/
      dns-interface-mismatch/
```

核心类型：

- `CommandRunning`：可注入命令执行接口。
- `SystemCommandRunner`：使用 `Process.executableURL + arguments`、固定 `LC_ALL=C`、超时与退出码。
- `InterfaceInventory`：使用 `getifaddrs` 与 `SCDynamicStore` 采集接口和系统主路由事实。
- `NetworkSnapshot`：保存原始证据与解析结果。
- `NetworkDetector`：并发采集 Network Service、路由、DNS、代理残留。
- `NetworkAssessment`：纯函数推导状态与风险。
- `ProbeClassifier`：纯函数映射 URLSession/HTTP 结果。
- `RefreshGeneration`：每轮刷新携带 generation ID，仅当前轮次更新 UI。

`build.sh` 将编译 `ProxyPulse.swift`、`ProxyPulseCore.swift` 与 `ProxyPulseRemote.swift`；SwiftPM 负责 Core 与测试，生产 App 继续保持轻量菜单栏形态。

## 7. 分阶段实施

### 阶段 0：固化证据与测试夹具

- 输出：当前 Shadowrocket 主 TUN + Tailscale 辅助 TUN 的脱敏命令夹具。
- 验证：夹具可稳定复现 `primary=Shadowrocket/utun7`、`secondary=Tailscale`、IPv4/DNS 主路径。

### 阶段 1：建立状态真相层（P0）

- 输出：`CommandRunner`、parser、`NetworkSnapshot`、`NetworkAssessment` 与单元测试。
- 验证：覆盖多 `utun`、主/辅 TUN、全量 TUN、系统代理模式、物理直连、命令失败。

### 阶段 2：替换三通道 UI（P0）

- 输出：按原生 SwiftUI 视觉约束重构 popover；主区改为“捕获模式 / IPv4 / IPv6 / DNS / 常规出口”；旧三通道移入辅助配置区；打开面板执行 4 个既定出口请求，5 个核心服务与 2 个遥测拒绝断言改为带精确 URL 清单、说明偏好和取消能力的显式操作。
- 验证：当前机器显示 Shadowrocket 为主 TUN，Tailscale 为辅助 TUN，空系统代理显示为整洁状态；打开面板只出现两个出口来源的 4 个请求，5+2 端点保持静默直至诊断操作；核心状态在 384pt 宽首屏形成稳定层级。

### 阶段 3：修复出口与服务语义（P1）

- 输出：双来源出口一致性、IPv4/IPv6 分离、出口 IP 集合、精确 HTTP/URL 错误分类、主动探针透明控制、代理资产分层。
- 验证：`401/403/404/405/429/5xx` 与 DNS/TLS/timeout 均映射到独立结果；`5xx` 不进入健康状态。

### 阶段 4：集成、视觉与发布验收（P2）

- 输出：README 更新、ATS 收紧、完整测试、构建产物、菜单栏 UI 截图和安装验证记录。
- 验证：构建二进制哈希与安装二进制一致，运行进程启动时间晚于安装时间，当前界面显示新状态模型。

生产 App 保持当前版本，直到阶段 1–3 的自动化测试与阶段 4 的离线构建全部通过；随后先备份现有 App，再安装候选版本。涉及 Shadowrocket/Tailscale 断开与重连的真实场景测试，在执行前单独确认。

## 8. 测试矩阵

### 8.1 Parser 与状态推导

| 场景 | 预期 |
|---|---|
| Shadowrocket primary + Tailscale secondary | 主 TUN 选择 Shadowrocket，Tailscale 进入辅助列表 |
| 多个闲置 `utun` + 默认路由 `en0` | 捕获模式显示物理直连 |
| IPv4 经主 TUN + IPv6 经物理接口 | 总览显示需要关注，IPv6 标记旁路风险 |
| DNS resolver 绑定主 TUN | DNS 显示由 TUN 接管 |
| DNS resolver 绑定物理接口 | DNS 显示路径分歧 |
| `198.18.0.0/15` Fake-IP | 显示 Fake-IP 信息，保持 DNS 接管判断独立 |
| 系统代理开启 + 主 TUN 存在 | 主 TUN保持主模式，辅助配置显示叠加状态 |
| 命令超时、缺失字段、未知输出 | 状态显示证据不足，应用继续运行 |

### 8.2 网络探针

| 输入 | 预期分类 |
|---|---|
| `200/204` | 成功 |
| 普通 `301/302/307/308` | 可达并重定向 |
| `unavailable-in-region` 重定向 | 区域限制 |
| `401` | 可达，需要认证 |
| `403` | 可达，访问受限 |
| `404/405` | 可达，端点契约异常 |
| `429` | 可达，触发限流 |
| `500/502/503/504` | 上游错误 |
| DNS/TLS/timeout/connection lost | 对应传输阶段失败 |

### 8.3 运行态

1. 全量 TUN 已连接。
2. Shadowrocket 主 TUN与 Tailscale 辅助 TUN同时在线。
3. TUN 重连后接口编号变化。
4. Wi-Fi、手机热点切换。
5. IPv4 可用、IPv6 缺失。
6. IPv4 经 TUN、IPv6 物理旁路。
7. Fake-IP DNS 与真实 IP DNS 两种模式。
8. 快速连续刷新、关闭弹窗、重新打开弹窗。

## 9. 验收条件

1. 当前全量 TUN 环境显示主接口 `utun7`，并动态适配后续接口编号变化。
2. Tailscale 同时在线时保持辅助身份。
3. 系统代理与环境变量为空时，界面呈现整洁状态。
4. IPv4、IPv6、DNS 各自给出接口、证据与状态。
5. 出口 IP 与允许策略分开显示，双来源分歧会触发提示。
6. `403/404/405/500` 均获得精确分类；界面只对可验证事实作结论。
7. 命令失败、网络切换和快速刷新均保持 UI 响应，旧任务结果不会覆盖新任务。
8. ProxyPulse 对系统与代理软件保持零写入。
9. `swift test`、`swiftc -typecheck`、`build.sh` 全部通过。
10. 安装版二进制、运行进程与本次构建可通过哈希和时间戳对应。
11. 本地诊断在 2 秒内收口，远程诊断在 10 秒内收口，并支持取消与代际隔离。
12. UI 满足原生 SwiftUI 视觉验收：单一强调动作、系统控件、零自定义阴影、零彩色卡片底、零分段入场动画，并通过浅色与深色截图检查。

## 10. 当前实施记录

阶段 0–4 已落地并验收：测试夹具、主/辅 TUN、IPv4/IPv6/DNS 独立状态、`scutil --nwi` 与 Network Service 的 IPv6 辅助证据、双来源 × 双地址族常规出口验证、多允许 IP、精确 HTTP/URL 错误分类、Task Metrics、一次性显式授权、说明偏好与恢复入口、取消能力、代理资产分层、监听范围审计、原生 Liquid Glass Popover、浅深色视觉证据、严格编译、完整测试、签名和安装态哈希对应。
