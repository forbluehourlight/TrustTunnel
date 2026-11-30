# TrustTunnel 一键部署、高性能调优与 Surge/小火箭适配工具 (v2.0)

基于官方开源项目 [`TrustTunnel/TrustTunnel`](https://github.com/TrustTunnel/TrustTunnel)（AdGuard 开源的抗 DPI、类 HTTPS 混淆代理协议）打造的 **VPS 一键部署、传输性能深度强化与全生命周期管理脚本**，深度适配 **Surge（macOS / iOS）**、**Shadowrocket（小火箭）** 与 **TrustTunnel 官方客户端**。

---

## v2.0 核心性能与兼容性强化（重点解决慢速与 H2 不可用）

针对真实跨国链路与 Apple 生态实测暴露的瓶颈，v2.0 从内核、协议栈、TLS 证书与客户端格式四个维度做了彻底优化：

1. **彻底修复 QUIC/H3 仅 60 KB/s 限速瓶颈（对应官方 Issue #165 & #149）**：
   - TrustTunnel 服务端创建 UDP Socket 时直接继承启动瞬间的 `net.core.wmem_default` / `rmem_default`（Linux 默认仅 208 KB），高并发下 `quic_multiplexer` 遇 `EAGAIN` 会静默丢包导致拥塞窗口塌缩。
   - 脚本现在**严格先加载 8MB 默认 / 32MB 最大 UDP & TCP 缓冲区 + BBR + `fq` 队列，再启动服务**，并在 `systemd` 中配置 `After=systemd-sysctl.service` 确保 VPS 重启后依然生效。
   - QUIC `send_udp_payload_size` 调优为 RFC 9000 安全值 **`1200`**（彻底消除无 PMTU 探测导致的 PPPoE/移动网分片黑洞），连接/流窗口放大至 **64MB / 32MB**，队列容量放大至 **16384**。
2. **HTTP/2 (TCP + BBR) 满血大窗口与 Apple 证书合规修复**：
   - 自签证书改为严格遵守 **Apple macOS/iOS ≤ 398 天上限的 390 天有效期** + **`named_curve` ECDSA P-256**（修复旧版 10 年证书被 Apple TLS 栈拒绝导致 H2 握手失败的问题）。
   - 默认自签 SNI 从高敏大厂域名更换为中性域名 `edge.fast-gateway.net`，降低 TCP 443 触发主动重置的概率。
   - HTTP/2 单流窗口由 128 KB 放大 **32 倍至 4 MB**、连接窗口放大至 **32 MB**、帧大小放大至 **64 KB**，配合 Linux 内核 BBR 轻松突破国内运营商对 UDP 443 的 QoS 限速。
3. **全平台可用配置输出 + 告别残缺终端二维码**：
   - 支持自由选择 **`dual`（H2+H3 双节点）**、**`h2`（仅高速 H2）** 或 **`h3`（仅 QUIC H3）** 模式。
   - 同步输出 **Surge `[Proxy]` 配置行**、**完整 `.conf` 文件**、**Shadowrocket/Clash YAML 节点**、**`tt://` 纯文本链接** 以及官方高清网页二维码链接 `https://trusttunnel.org/qr.html#tt=...`（仅在短链接 ≤ 240 字符时绘制终端二维码，彻底避免超长自签证书在终端换行错乱扫不出的问题）。
4. **内置 `tt doctor` 6 项深度体检 + `tt tune` 无损一键提速升级**：
   - 部署后自动执行本机 TCP/UDP 监听检查 + 真实 `openssl s_client -alpn h2` 握手核验 + 证书天数合规检查 + BBR/UDP 缓冲区检查。

---

## 工作原理

```mermaid
flowchart LR
    S["Surge / Shadowrocket / 官方客户端"] -->|"主力高速: HTTP/2 over TLS (TCP + BBR)"| E["海外 VPS: TrustTunnel Endpoint<br/>8MB/32MB 内核缓冲 + 大窗口调优"]
    S -->|"弱网备用: HTTP/3 over QUIC (UDP 1200B MTU)"| E
    E -->|"未授权探测返回 404 伪装"| P["主动扫描 / DPI"]
    E -->|"认证通过直连转发"| I(("Internet"))
```

---

## 快速开始

### 已用旧版部署过？一键无损提速与修复（保留账号）

如果你此前已通过本脚本在 VPS 上部署了 TrustTunnel，直接执行以下命令即可**无损升级到 v2.0 满血调优版**（自动修复 3650 天超限自签证书、升级 8MB UDP 缓冲与大窗口 `vpn.toml`、验证 H2 握手并重新打印最新可用配置）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) tune
```

---

### 全新部署：方式一 —— 傻瓜式一键极速部署（30 秒开箱即用）

#### 场景 A：无域名（零域名 + Apple 390 天合规自签证书 + SHA-256 指纹钉选）

SSH 登录 Linux VPS（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Arch，需 root 权限），执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick
```

#### 场景 B：有域名（强烈推荐！全自动 Let's Encrypt 正式证书 + 自动续签热重载）

提前将域名（如 `vpn.example.com`）的 **A 记录**解析到 VPS 公网 IP，云安全组放行 **TCP 80 / TCP 443 / UDP 443** 后执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com \
  --email you@example.com
```

#### 场景 C：按需只开启单一协议（仅高速 H2 或 仅 H3）

```bash
# 仅开启 HTTP/2（TCP + BBR，彻底规避国内运营商 UDP 限速，只输出 1 个高速 H2 节点）
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick --proto h2

# 仅开启 HTTP/3（QUIC/UDP，只输出 1 个 H3 节点）
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick --proto h3
```

---

### 全新部署：方式二 —— 分步骤中文交互向导

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh)
```

向导将分 7 步引导你确认：证书方案（Let's Encrypt / 零域名自签 / 已有证书）、域名/SNI、监听端口（支持 `random` 随机端口规避 443 限速）、协议模式（双栈 / 仅 H2 / 仅 H3）、反探测状态码（`404`/`407`）、账号密码、官方订阅端点与内核优化。

---

## Surge / 小火箭 通用配置指南

### 1. Surge（Mac 6.4.4+ / iOS 最新版）

复制脚本输出的节点行粘贴到 Surge 配置的 `[Proxy]` 段落，并加入 `[Proxy Group]`：

```ini
[Proxy]
# 正式域名（Let's Encrypt 推荐）
TrustTunnel-H2 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, tfo=true
TrustTunnel-H3 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, h3=true

# 零域名（Apple 390 天合规自签 + SHA-256 指纹钉选）
# TrustTunnel-H2 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>, tfo=true
# TrustTunnel-H3 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, h3=true, server-cert-fingerprint-sha256=<64位指纹>
```

- **完整通用 `.conf` 模板**：见 [`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)（VPS 部署后也会自动生成填入真实账号的 `/opt/trusttunnel/surge-export.conf`）。
- **高并发测速进阶提速**：Surge Mac `6.6+` 可在节点行末尾追加 `max-streams=2`，让并发请求分配到更多底层连接，减少单连接队头阻塞。
- **UDP 转发说明**：Surge 的 `trust-tunnel` 暂不支持 UDP Relay，建议在 `[General]` 中配置 `udp-policy-not-supported-behaviour = DIRECT`。

### 2. Shadowrocket（小火箭 v2.2.82+）与官方客户端

- **方式 A**：复制脚本输出的 **`tt://?...`** 纯文本链接直接粘贴导入。
- **方式 B**：使用浏览器打开脚本输出的 **`https://trusttunnel.org/qr.html#tt=...`** 高清网页二维码扫码导入（避免自签内嵌证书导致终端二维码过大错乱）。
- **方式 C**：使用脚本输出的 **Clash / Shadowrocket YAML 片段**（`type: trusttunnel`）。

---

## 日常管理与排障命令

部署完成后在 VPS 终端随时输入 **`tt`** 即可打开中文管理面板，或直接执行子命令：

```bash
tt              # 打开交互管理菜单
tt doctor       # 一键 6 项深度体检（TCP/UDP 监听、H2 真实握手、证书天数、BBR/UDP 缓冲）
tt tune         # 一键无损性能优化升级（修复 H2 握手与 H3 60KB/s 瓶颈）
tt surge        # 重新打印 Surge / 小火箭 / 官方客户端可用配置
tt status       # 查看服务状态、端口监听与当前生效的内核参数
tt users        # 多用户管理（添加 / 删除 / 重置密码）
tt cert         # 证书管理（续签 / 刷新 390 天合规证书 / 切换 Let's Encrypt）
tt bbr          # 重新应用内核优化并自动重启服务生效
tt update       # 更新 TrustTunnel 官方核心至最新版
tt uninstall    # 彻底卸载 TrustTunnel
```

---

## 云服务商安全组放行清单

| 端口 | 协议 | 用途 | 是否必须 |
| :--- | :--- | :--- | :--- |
| `443`（或自定义端口） | **TCP** | TrustTunnel HTTP/2 主力高速隧道 | 开启 H2 时**必须** |
| `443`（或自定义端口） | **UDP** | TrustTunnel HTTP/3 (QUIC) 隧道 | 开启 H3 时**必须** |
| `80` | **TCP** | Let's Encrypt 证书申请与自动续签 | 仅域名证书模式必须 |

---

## 常见问题排查

<details>
<summary><b>1. 为什么此前 H3 只有 ~60 KB/s？升级后如何最大化速率？</b></summary>

造成 60 KB/s 的两大元凶：
1. **服务端 208 KB UDP Socket 默认缓冲丢包（已由 v2.0 彻底修复）**：旧版在服务启动后才执行 `sysctl`，导致 `trusttunnel_endpoint` 一直使用 208 KB 小缓冲，并发时遇 `EAGAIN` 静默丢包使 QUIC 拥塞窗口塌缩。升级运行 `tt tune` 后会自动提升至 8MB/32MB 并重启进程生效，同时将 QUIC 发包 payload 调为 1200B 消除 MTU 黑洞。
2. **国内运营商 UDP 443 QoS 限速**：国内电信/联通/移动宽带普遍对出境 **UDP 443** 实施 0.5 Mbps（约 60 KB/s）级别的 QoS 限速，而 **TCP 443（HTTP/2 + BBR）** 不受 UDP 限速影响。运行 `tt tune` 修复 H2 后，在 Surge 中优先使用 **`TrustTunnel-H2`** 通常可立享 10×~50× 的带宽提升；如果确实偏爱 H3，也可以改用非 443 高位随机端口（`--port random`）绕开运营商对 UDP 443 的特征限速。

</details>

<details>
<summary><b>2. 为什么此前只有 H3 能用，H2 无法在 Surge 连接？</b></summary>

主要原因有三点（v2.0 已全部定位并修复）：
1. **Apple 398 天证书有效期红线**：旧版自签证书有效期设为 3650 天（10 年），违反 Apple macOS/iOS TLS 叶子证书 ≤ 398 天限制，导致 Surge H2 TLS 栈拒绝握手。v2.0 已改为 390 天合规 ECDSA `named_curve` 证书。
2. **云安全组仅放行了部分协议或 TCP 443 端口冲突**：请运行 `tt doctor` 确认本机 TCP 443 真实 H2 握手通过，并在云控制台核对入站 **TCP** 与 **UDP** 均已放行。
3. **高敏 SNI 干扰**：旧版默认使用 `www.bing.com` 作为自签 SNI，在 TCP 443 上容易触发干扰。v2.0 已更换为中性 SNI，且最推荐使用自己的域名 + Let's Encrypt 正式证书。

</details>

---

## 许可协议

- 上游核心：[TrustTunnel/TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) (Apache-2.0)
- 本工具采用 [MIT License](LICENSE) 开源。
