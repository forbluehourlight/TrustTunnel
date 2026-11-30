# TrustTunnel 一键部署与 Surge 适配工具

基于官方开源项目 [`TrustTunnel/TrustTunnel`](https://github.com/TrustTunnel/TrustTunnel)（由 AdGuard 开源的高性能、抗 DPI 深度包检测、类 HTTPS 混淆代理协议）打造的 **VPS 一键傻瓜式 / 分步骤部署与全生命周期管理脚本**，深度适配 **Surge（macOS / iOS）**。

> **为什么需要这个脚本？**
> TrustTunnel 官方脚本仅负责下载二进制文件，仍需手动配置 `vpn.toml` / `hosts.toml` / `credentials.toml` / `rules.toml`、手动配置 TLS 证书与自动续签、手动编写 systemd 与放行防火墙、手动拼装 Surge 的 `trust-tunnel` 参数与 SHA-256 证书指纹。
> 本工具将以上全部步骤自动化，**无论你有没有域名，30 秒即可在 VPS 上跑通并直接输出可粘贴进 Surge 的节点配置与完整通用 `.conf` 文件**。

---

## 核心特性

- **两种零门槛部署模式**：
  - **一键极速傻瓜模式（`quick`）**：无需域名、无需交互，自动探测公网 IP、自动生成强密码与 10 年期 ECDSA 自签证书、自动提取 **64 位 SHA-256 证书指纹（Certificate Pinning）**、自动开启 HTTP/2 + HTTP/3 (QUIC)、自动配置 systemd、防火墙与 BBR 优化，直接输出 Surge 配置。
  - **分步骤中文交互向导（`install`）**：7 步清晰引导，支持 **Let's Encrypt 正式域名证书（自动签发 + 自动续签 + SIGHUP 无感热重载）**、零域名自签证书、已有证书、自定义/随机端口、反探测伪装状态码（`404`/`407`）、官方客户端订阅地址等。
- **深度适配 Surge**：
  - 自动输出可直接复制粘贴进 Surge `[Proxy]` 的 **HTTP/2（最稳）** 与 **HTTP/3 QUIC（低延迟）** 双节点行。
  - 零域名模式默认启用 Surge 原生 `server-cert-fingerprint-sha256` 证书钉选（免域名且安全防 MITM），同时附带 `skip-cert-verify=true` 兼容备用行。
  - 自动在 VPS 上生成填好真实账号的完整通用 Surge 配置文件（`/opt/trusttunnel/surge-export.conf`），仓库中也提供通用模板 [`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)。
  - 同步导出官方 `tt://` Deep-Link 与终端二维码，兼顾 TrustTunnel 官方 iOS/macOS/Android App 与 Shadowrocket。
- **全生命周期管理面板（`tt`）**：部署完成后在 VPS 随时输入 `tt` 即可增删改多用户、续签/切换证书、热重载、查看实时日志、升级核心或一键卸载。

---

## 工作原理

```mermaid
flowchart LR
    S["Surge (macOS / iOS)<br/>trust-tunnel 协议"] -->|"HTTP/2 over TLS (TCP)<br/>或 HTTP/3 QUIC (UDP)"| E["海外 VPS: TrustTunnel Endpoint<br/>/opt/trusttunnel (443 端口)"]
    E -->|"认证失败返回 404 伪装<br/>防主动探测"| P["未授权扫描 / DPI"]
    E -->|"认证通过直连转发"| I(("Internet"))
```

---

## 环境要求

- **服务端 VPS**：主流 Linux 发行版（Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Fedora / Arch），`x86_64` 或 `aarch64` 架构，支持 `systemd`，需 `root` 权限。
- **客户端 Surge**：
  - **Surge Mac**: `6.4.4` 及以上版本
  - **Surge iOS**: 支持 `trust-tunnel` 的最新版本（建议更新至 App Store 最新版）

---

## 快速开始

### 方式一：一键极速傻瓜部署（推荐新手，30 秒开箱即用）

#### 场景 A：无域名（零域名 + 自签证书 + SHA-256 指纹钉选）

SSH 登录你的 Linux VPS（root 用户），直接执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick
```

脚本将全自动完成：
1. 下载官方最新版 `trusttunnel_endpoint`
2. 探测公网 IP 与 IPv6 能力，自动选用 `443` 端口（被占用则自动分配空闲高位端口）
3. 生成 10 年期 ECDSA P-256 自签证书并提取 64 位 SHA-256 指纹
4. 开启 HTTP/1.1 + HTTP/2 + HTTP/3 (QUIC)，认证失败返回 `404` 反探测伪装
5. 配置 `systemd` 开机自启、放行本机防火墙、启用 BBR + QUIC UDP 缓冲区优化
6. 在屏幕直接打印 **Surge `[Proxy]` 节点配置**、完整 `.conf` 路径及官方 `tt://` 导入链接与二维码

#### 场景 B：有域名（全自动 Let's Encrypt 正式证书 + 自动续签）

提前将你的域名（例如 `vpn.example.com`）的 **A 记录**解析到 VPS 公网 IP，并确保云安全组放行入站 **TCP `80`**、**TCP `443`**、**UDP `443`**，然后执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com \
  --email you@example.com
```

脚本会自动通过 Certbot 申请正式可信的 Let's Encrypt 证书，并配置好续签定时器与 `systemctl reload trusttunnel` 无感热重载钩子，**一次部署、永久自动续签**。

---

### 方式二：分步骤交互式自定义部署

执行以下命令打开中文主菜单（或直接带子命令 `install` 进入 7 步向导）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh)
```

向导将逐步引导你确认以下 7 项（每步均有推荐默认值，一路回车即可）：

1. **TLS 证书方案**：零域名自签 + 指纹钉选 / Let's Encrypt 正式域名证书 / 已有证书文件
2. **域名 / 伪装 SNI 与连接地址**：域名模式下自动校验 DNS 解析是否指向本机 IP
3. **监听端口**：默认 `443`（HTTPS 伪装度最高），支持自定义或输入 `random` 随机空闲高位端口
4. **传输协议与反探测策略**：开启 H2 + H3 QUIC 或仅 H2；认证失败状态码（默认 `404` 隐蔽伪装，可选 `407` 标准代理认证）
5. **首个用户账号与密码**：默认 `surge` + 20 位强随机密码
6. **可选官方客户端订阅端点（`[subscription]`）**：供官方 TrustTunnel App 自动拉取配置
7. **网络栈性能优化**：开启 Linux BBR + 7.5MB QUIC UDP 缓冲区

#### 支持的命令行非交互参数

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com \
  --port 443 \
  --user myuser \
  --pass MyStrongPass123 \
  --auth-code 404 \
  --h3 \
  --bbr
```

| 参数 | 说明 | 默认值 |
| :--- | :--- | :--- |
| `--domain <域名>` | 绑定域名（`quick` 模式下自动启用 Let's Encrypt） | - |
| `--sni <SNI>` | 自定义 TLS SNI（自签模式伪装域名） | `www.bing.com` |
| `--ip <公网IP>` | 手动指定 VPS 公网 IP | 自动探测 |
| `--port <端口\|random>` | 监听端口（支持 `random` 随机空闲端口） | `443` |
| `--cert-mode <模式>` | `auto` / `letsencrypt` / `self-signed` / `provided` | `auto` |
| `--cert-chain <路径>` | `provided` 模式证书链路径 (`fullchain.pem`) | - |
| `--cert-key <路径>` | `provided` 模式私钥路径 (`privkey.pem`) | - |
| `--email <邮箱>` | Let's Encrypt 通知邮箱 | 可选 |
| `--user <用户名>` | 首个客户端用户名 | `surge` |
| `--pass <密码>` | 首个客户端密码 | 20 位随机密码 |
| `--h3` / `--no-h3` | 开启 / 关闭 HTTP/3 (QUIC) | 开启 (`--h3`) |
| `--auth-code <状态码>` | 认证失败响应码：`404` / `407` / `403` / `405` | `404` |
| `--subscription` | 开启官方客户端 `[subscription]` 订阅端点 | 关闭 |
| `--bbr` / `--no-bbr` | 开启 / 关闭 BBR 与 QUIC UDP 缓冲区优化 | 开启 (`--bbr`) |
| `--version <vX.Y.Z>` | 指定 TrustTunnel 核心版本 | 最新 Release |
| `--yes`, `-y` | 非交互自动执行 | - |

---

## Surge 通用配置指南

### 1. 快速添加节点到你现有的 Surge 配置

只需将脚本输出的节点行粘贴到你 Surge 配置的 `[Proxy]` 段落，并在 `[Proxy Group]` 中引用即可：

#### 情况 A：正式域名（Let's Encrypt 证书，推荐）

```ini
[Proxy]
# HTTP/2 模式（默认推荐，TCP/TLS 伪装度最高、连接最稳）
TrustTunnel-H2 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码

# HTTP/3 (QUIC) 模式（UDP 通道，弱网/高丢包下更快，需 VPS 放行 UDP 443）
TrustTunnel-H3 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, h3=true

# 可选进阶：模拟真实客户端 TLS 指纹（Surge Mac 6.4.4+ / iOS 支持，可选 apple-26 / chromium-155）
# TrustTunnel-uTLS = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, client-fingerprint=apple-26
```

#### 情况 B：零域名模式（自签证书 + SHA-256 指纹钉选）

```ini
[Proxy]
# 推荐安全版：使用脚本输出的 64 位 SHA-256 指纹钉选，无需域名也能防中间人攻击
TrustTunnel-H2 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=www.bing.com, server-cert-fingerprint-sha256=<64位指纹>
TrustTunnel-H3 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=www.bing.com, h3=true, server-cert-fingerprint-sha256=<64位指纹>

# 兼容备用版：若旧版 Surge 报错，可临时改用 skip-cert-verify=true（安全性低于指纹钉选）
# TrustTunnel-Compat = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=www.bing.com, skip-cert-verify=true
```

### 2. 使用完整通用 Surge 配置文件

如果你还没有现成的 Surge 配置：

- 仓库提供完整注释模板：[`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)
- VPS 部署完成后，脚本已在 `/opt/trusttunnel/surge-export.conf` 自动生成**已填入你真实节点信息的完整 `.conf` 文件**，在 VPS 上执行 `cat /opt/trusttunnel/surge-export.conf` 复制保存为 `.conf` 导入 Surge 即可使用。

### 3. Surge 参数速查与注意事项

| 参数 | 说明 |
| :--- | :--- |
| `username` / `password` | **必填**，对应服务端 `credentials.toml` 中的账号密码 |
| `h3=true` | 切换为 HTTP/3 (QUIC/UDP) 传输（默认 `false` 走 HTTP/2） |
| `sni` | 自定义 TLS 握手 SNI（零域名自签模式必填，须与服务端 `hosts.toml` 一致） |
| `server-cert-fingerprint-sha256` | 64 位小写十六进制 SHA-256 证书指纹（自签证书强烈推荐，防 MITM） |
| `skip-cert-verify=true` | 跳过证书验证（仅在无法使用指纹钉选时作为临时备选） |
| `client-fingerprint` | 模拟 uTLS 客户端指纹（如 `apple-26`、`chromium-155`、`none`） |
| `alpn` | 自定义 ALPN 列表（Surge 6.7.0+，如 `h2`） |

> **关于 UDP 转发的特别说明**：
> 根据 Surge 官方文档，Surge 中的 `trust-tunnel` 节点目前**暂不支持 UDP Relay 转发**。
> 建议在 Surge `[General]` 中保留：
> ```ini
> udp-policy-not-supported-behaviour = DIRECT
> ```
> 这样网页、流媒体、AI、开发工具等 TCP 流量全部高速走 TrustTunnel，而少数 UDP 流量会自动优雅回退直连而不会报错；若你有海外游戏/语音 UDP 刚需，可将对应规则分流至支持 UDP 的节点（如 WireGuard / Hysteria2）。

---

## 日常管理命令

安装完成后，脚本已自动注册系统快捷命令 **`tt`**（或 `trusttunnel-ctl`），在 VPS 终端随时输入即可唤出管理面板：

```bash
tt              # 打开中文交互管理菜单
tt status       # 查看服务状态、监听端口与证书到期时间
tt surge        # 重新打印 Surge 节点配置与官方 tt:// 链接
tt users        # 多用户管理（添加 / 删除 / 重置密码）
tt cert         # 证书管理（手动续签 / 刷新指纹 / 切换为 Let's Encrypt）
tt bbr          # 一键应用 BBR + QUIC UDP 缓冲区优化
tt update       # 更新 TrustTunnel 官方核心至最新版
tt uninstall    # 彻底卸载 TrustTunnel
```

---

## 云服务商防火墙 / 安全组放行清单

脚本已自动配置 VPS 系统内部防火墙（`ufw` / `firewalld` / `iptables`），但云厂商（AWS、Oracle Cloud、阿里云、腾讯云、GCP、Vultr、DigitalOcean 等）通常还有外层安全组，请确保放行：

| 端口 | 协议 | 用途 | 是否必须 |
| :--- | :--- | :--- | :--- |
| `443`（或自定义端口） | **TCP** | TrustTunnel HTTP/1.1 & HTTP/2 主隧道 | **必须** |
| `443`（或自定义端口） | **UDP** | TrustTunnel HTTP/3 (QUIC) 加速隧道 | 开启 `h3=true` 时必须 |
| `80` | **TCP** | Let's Encrypt HTTP-01 申请与自动续签 | 仅 Let's Encrypt 域名模式必须 |

---

## 常见问题 (FAQ)

<details>
<summary><b>1. 节点连不上 / Surge 提示 TLS 握手失败怎么办？</b></summary>

1. 运行 `tt status` 确认 `trusttunnel` 服务处于 `active` 状态且正在监听预期端口。
2. 确认云服务商控制面板的**安全组/防火墙**已放行对应 **TCP（及 UDP）端口**。
3. 若使用零域名自签模式，确认 Surge 节点行中包含 `sni=<与服务端一致的SNI>`，且 `server-cert-fingerprint-sha256` 与 `tt status` 显示的 64 位指纹完全一致（或先用 `skip-cert-verify=true` 测试排除证书校验问题）。
4. 运行 `journalctl -u trusttunnel -n 50 --no-pager` 查看服务端实时日志。

</details>

<details>
<summary><b>2. HTTP/2 和 HTTP/3 (h3=true) 该选哪个？</b></summary>

- **日常默认推荐 HTTP/2**：基于标准 TCP/TLS 443，与普通 HTTPS 网页流量几乎无法区分，不易遭遇运营商 UDP QoS 限速。
- **弱网/跨国高丢包推荐 HTTP/3 (`h3=true`)**：基于 QUIC (UDP)，连接建立更快、无队头阻塞，但前提是你的本地网络与 VPS 之间 UDP 通畅且已放行 UDP 端口。
- 在 Surge 中推荐同时加入两个节点并放进 `url-test` 测速策略组，自动优选延迟最低的通道。

</details>

<details>
<summary><b>3. 为什么脚本默认没有开启 rules.toml 的 client_random 规则？</b></summary>

TrustTunnel 的 `client_random_prefix` / `client_random_auth_key` 是较新的握手层附加校验特性，目前主要面向官方 TrustTunnel Client。为保证 **Surge 开箱即用不报错**，脚本默认将 `rules.toml` 留空（所有连接依然强制经过 TLS 加密 + `credentials.toml` 强密码认证，且认证失败默认返回 `404` 伪装）。

</details>

<details>
<summary><b>4. 已经有 Nginx/Caddy 占用了 443 或 80 端口怎么办？</b></summary>

- 在分步骤向导中可指定其他空闲端口（或输入 `random` 随机高位端口），并使用 `provided` 模式直接复用你现有 Nginx/Caddy 已签发好的 TLS 证书文件路径（`fullchain.pem` 与 `privkey.pem`）。

</details>

---

## 致谢与许可

- 核心协议与服务端：[TrustTunnel/TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) (Apache-2.0)
- 本部署脚本采用 [MIT License](LICENSE) 开源。
