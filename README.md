# TrustTunnel VPS 一键部署与管理脚本 (v2.3)

基于 AdGuard 开源协议 [TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) 的 Linux VPS 一键部署与管理脚本。安装后用 `tt` 命令管理，针对**跨境高丢包线路与 Surge 性能瓶颈**做了深度优化，同时输出 **Surge**、**Shadowrocket**、**Clash Meta** 与官方客户端配置。

---

## 为什么此前 Surge 只有 40 KB/s ~ 2 MB/s？v2.3 如何彻底解决

在真实跨境晚高峰链路（RTT ~75ms、丢包 15~20%，同机 Hysteria2 可达 20 MB/s）上，对同一台 TrustTunnel VPS 逐层实测对比：

| 模式 | 底层机制 | 实测下行速率 | 原因 |
| :--- | :--- | ---: | :--- |
| 旧版 `TrustTunnel-H3` | 官方核心 `quiche` 硬编码 **CUBIC** | **0.03 MB/s (30~40 KB/s)** | 15~20% 丢包下 CUBIC 窗口彻底塌缩 |
| 旧版 `TrustTunnel-H2` / `tt://` | 多路复用（默认 `max-streams=3`） | **0.04 ~ 2.0 MB/s** | 多条流挤在 1 条 TCP 连接上，单包丢失引发跨流队头阻塞 + 客户端小窗口 |
| **v2.3 `TrustTunnel-H2` (`max-streams=1`)** | TrustTunnel H2 独立连接 | **7 ~ 12+ MB/s** | 每条并发流独享 1 条 TCP+BBR 连接，消除跨流队头阻塞 |
| **v2.3 `TrustTunnel-Fast` (`https`)** | 直连服务端 HTTP/1.1 over TLS 1.3 | **10 ~ 20+ MB/s** | 零 H2 多路复用开销与小窗口限制，每流跑满 TCP+BBR，追平 Hysteria2 |

**v2.3 核心改进**：
1. **默认启用极速 TCP 模式（`fast`）**：输出 **`TrustTunnel-Fast`**（首选极速主力，使用 Surge 原生 `https` 直连 TrustTunnel 服务端的 `[listen_protocols.http1]`，共享同一套 TLS 1.3 证书、SNI、指纹钉选与 `404` 反探测伪装）与 **`TrustTunnel-H2`**（附加 `max-streams=1` 强制独立 TCP 连接）。
2. **服务端同步强化**：`http1.upload_buffer_size` 提升至 `256KB`，`http2` 窗口放大至 `4MB/32MB`，内核开启 **BBR + `fq` + SACK/DSACK + 512KB 初始 TCP 窗口 + 8MB/32MB 缓冲**。
3. **可选 BBR2 源码编译（`tt build-bbr2`）**：如果仍需要 HTTP/3 (QUIC)，可一键拉取官方源码并注入 **`quiche` BBR2 拥塞控制 + PMTU 探测**补丁，从底层根治官方 H3 的 CUBIC 丢包降速。

---

## 快速开始

用 root 登录 Linux VPS（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Arch，`x86_64` 或 `aarch64`）：

```bash
# 无域名：自动生成 390 天自签证书 + SHA-256 指纹钉选
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick

# 有域名：自动申请 Let's Encrypt 证书并配置自动续签
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com --email you@example.com

# 打开交互菜单 / 分步部署
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh)
```

**已部署旧版？一键无损升级提速（保留原账号与证书）**：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) tune
```

> 云服务商安全组放行：默认极速模式只需放行 **TCP 端口**；若开启 H3 需额外放行 **UDP 端口**；Let's Encrypt 模式需放行 **TCP 80**。

---

## 管理面板功能

安装后在 VPS 终端输入 `tt` 打开菜单，或直接运行子命令：

| 菜单 | 命令 | 作用 |
| :--- | :--- | :--- |
| 一键部署 | `tt quick` | 全自动安装极速 TCP 模式 |
| 分步部署 | `tt install` | 6 步向导，逐项选择证书、端口、协议、账号 |
| 修改配置 | `tt edit` | 在线修改端口、协议、地址、SNI、认证失败码、IPv6、测速、订阅，自动重启生效 |
| 查看节点 | `tt surge` | 输出 Surge（Fast + H2）、小火箭、Clash 配置与 `tt://` 链接 |
| 用户管理 | `tt users` | 添加、删除用户，重置密码 |
| 证书管理 | `tt cert` | 续签、重签自签证书，切换 Let's Encrypt 或已有证书 |
| 服务管理 | `tt service` | 启动、停止、重启、热重载、查看日志 |
| 性能调优 | `tt tune` | 无损应用最新内核与服务端配置，账号不变 |
| 环境体检 | `tt doctor` | 8 项检查：服务、端口、H1/H2 真实握手、证书、BBR/fq、CPU 抢占、IPv6 |
| 测速诊断 | `tt speedtest` | 分段测量 VPS 出口、本机隧道与电脑直连，快速定位慢速根因 |
| 编译 BBR2 | `tt build-bbr2` | 进阶：源码编译 QUIC BBR2 + PMTU 探测版核心（需 ≥2GB 内存含 Swap） |
| 更新核心 | `tt update` | 升级 TrustTunnel 官方核心与本脚本 |
| 彻底卸载 | `tt uninstall` | 删除服务、配置与自签证书 |

---

## Surge 配置

- **`TrustTunnel-Fast`**：适用所有 Surge 版本（Mac / iOS），主力推荐。
- **`TrustTunnel-H2`**：适用 Surge Mac `6.6+` / iOS 最新版（`max-streams=1` 独立流优化）。
- 完整模板：[`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)（部署后 VPS 自动生成已填好账号的 `/opt/trusttunnel/surge-export.conf`）。

```ini
[Proxy]
# 有域名
TrustTunnel-Fast = https, vpn.example.com, 443, username=surge, password=你的密码
TrustTunnel-H2 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, max-streams=1

# 无域名（sni 与指纹与 tt surge 输出一致）
TrustTunnel-Fast = https, 1.2.3.4, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>
TrustTunnel-H2 = trust-tunnel, 1.2.3.4, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>, max-streams=1

[Rule]
# 放在 [Rule] 最前面，服务器地址直连防止流量回环
IP-CIDR,1.2.3.4/32,DIRECT,no-resolve
```

---

## 许可

- 上游核心：[TrustTunnel/TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) (Apache-2.0)
- 本脚本：[MIT License](LICENSE)
