# TrustTunnel VPS 一键部署与管理脚本

基于 AdGuard 开源协议 [TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) 的 Linux VPS 部署脚本。安装后用 `tt` 命令管理，自动生成 **Surge**、**Shadowrocket**、**Clash Meta** 与官方客户端配置，并内置性能调优和测速诊断。

TrustTunnel 把代理流量封装在标准 HTTPS 中传输，外观接近普通网站访问：

- **H2 节点**：HTTP/2 over TLS，走 TCP。稳定，不受运营商 UDP 限速影响，**推荐日常使用**。
- **H3 节点**：HTTP/3 over QUIC，走 UDP。丢包环境下握手更快，但国内运营商常对出境 UDP 限速。

---

## 快速开始

用 root 登录 VPS，支持 Debian、Ubuntu、CentOS、Rocky、Alma、Fedora、Arch，架构 x86_64 或 aarch64。

```bash
# 无域名：自动生成自签证书，客户端用 SHA-256 指纹校验
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick

# 有域名：自动申请 Let's Encrypt 证书并自动续签，更像正规网站
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com --email you@example.com

# 打开交互菜单，可选择分步部署
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh)
```

部署结束后终端会直接打印节点配置。之后随时输入 `tt` 打开管理面板。

**已用旧版部署过？** 执行一次 `tt update` 更新脚本，再执行 `tt tune` 应用最新优化，账号不变。

> 云服务商的安全组需要放行：H2 用 **TCP 端口**，H3 用 **UDP 端口**，Let's Encrypt 续签用 **TCP 80**。

---

## 管理面板功能

| 菜单 | 命令 | 作用 |
| :--- | :--- | :--- |
| 一键部署 | `tt quick` | 全自动安装，零交互 |
| 分步部署 | `tt install` | 6 步向导，逐项选择证书、端口、协议、账号 |
| 修改配置 | `tt edit` | 在线修改端口、协议、连接地址、SNI、认证失败码、IPv6、测速、订阅，保存后自动重启生效 |
| 查看节点 | `tt surge` | 输出 Surge、小火箭、Clash 配置与 `tt://` 链接 |
| 用户管理 | `tt users` | 添加、删除用户，重置密码 |
| 证书管理 | `tt cert` | 续签、重签自签证书，切换 Let's Encrypt 或已有证书 |
| 服务管理 | `tt service` | 启动、停止、重启、热重载、查看日志 |
| 性能调优 | `tt tune` | 重新应用内核参数与服务端配置，账号不变 |
| 环境体检 | `tt doctor` | 检查服务、端口、TLS 握手、证书、内核参数、CPU 抢占、IPv6 |
| 测速诊断 | `tt speedtest` | 判断慢在 VPS、服务端还是线路 |
| 更新核心 | `tt update` | 升级 TrustTunnel 官方核心与本脚本 |
| 彻底卸载 | `tt uninstall` | 删除服务、配置与自签证书 |

常用部署参数：`--proto h2|h3|dual` 选择协议，`--port 8443` 或 `--port random` 指定端口，`--ipv6` 开启 IPv6 出站。完整列表见 `tt --help`。

---

## Surge 配置

需要 Surge Mac 6.4.4+ 或 Surge iOS 最新版；`h3=true` 需要 Surge Mac 6.9+ / iOS 5.22+。

```ini
[Proxy]
# 有域名
TrustTunnel-H2 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码
TrustTunnel-H3 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, h3=true

# 无域名：sni 与指纹必须与 tt surge 输出一致
TrustTunnel-H2 = trust-tunnel, 1.2.3.4, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>

[Rule]
# 放在最前面：服务器地址直连，防止流量绕回自身
IP-CIDR,1.2.3.4/32,DIRECT,no-resolve
```

- 完整模板见 [`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)。部署后 VPS 上的 `/opt/trusttunnel/surge-export.conf` 已填好真实参数，可直接导入。
- Surge 的 TrustTunnel 不支持 UDP 转发，模板已设置 `udp-policy-not-supported-behaviour = DIRECT`。

---

## 速度慢怎么办

按顺序排查：

1. **在 VPS 执行 `tt doctor`**，修复所有异常项。多数问题执行 `tt tune` 即可解决。
2. **在 VPS 执行 `tt speedtest`**，它会分三段测量：
   - VPS 直连下载速度：VPS 自身带宽
   - 经本机隧道下载速度：服务端加密转发能力
   - 在电脑上执行它给出的命令：本地到 VPS 的**原始线路速度**，不经过代理协议
3. **对比结果**：
   - 电脑端原始线路速度本身就慢 → 问题在线路，换协议参数无效。常见原因是晚高峰国际出口拥堵、运营商对该 IP 或端口限速。可尝试换端口、换 IP、换线路更好的 VPS。
   - 原始线路快，Surge H2 节点慢 → 请把两个结果反馈到 Issues。
   - H2 快、H3 慢 → 运营商在限速 UDP，日常使用 H2 即可。

---

## 性能优化做了什么

| 优化项 | 原因 | 效果 |
| :--- | :--- | :--- |
| H2 流量窗口 128KB → 4MB | 单连接上传速度上限约等于 窗口 ÷ 延迟 | 实测上传提升 10 倍以上，见下表 |
| UDP 默认缓冲 208KB → 8MB | 服务端 QUIC 不设置缓冲区，缓冲满时直接丢包并压缩发送窗口 | 避免高并发时 H3 自我限速 |
| BBR + fq | 跨境链路丢包较多，BBR 比默认 CUBIC 更能维持带宽 | 提升 H2 下载 |
| 默认关闭 IPv6 出站 | 服务端只连接域名解析出的第一个地址，IPv6 不通时不会回退 IPv4 | 避免部分网站卡顿直至超时 |
| 去掉 `tfo=true` | 服务端未启用 TCP Fast Open，部分网络会丢弃带 TFO 的握手包 | 减少连接失败 |
| Surge 规则加入服务器直连 | 防止流量绕回自身，也是原始线路测速的前提 | 避免回环 |

**本地实测**：官方客户端 v1.3.0 + 服务端 v1.3.1，通过延迟注入模拟跨境 RTT。

| 场景 | 旧配置 | 新配置 |
| :--- | ---: | ---: |
| H2 上传，RTT 60ms | 1.78 MB/s | 17.41 MB/s |
| H2 上传，RTT 150ms | 0.76 MB/s | 10.93 MB/s |
| H2 下载，RTT 60ms | 4.34 MB/s | 3.77 MB/s |
| H3 上传，RTT 60ms | 8.1–10.5 MB/s | 8.6–9.1 MB/s |
| H3 下载，RTT 60ms | 11.5 MB/s | 11.6 MB/s |

> H2 下载由**客户端**的接收窗口决定，服务端无法调整；H3 速度主要受服务端 QUIC 实现限制，调参没有明显差异。真实网络中的丢包与限速不在本地测试范围内，请以 `tt speedtest` 的结果为准。

---

## 许可

- 上游核心：[TrustTunnel/TrustTunnel](https://github.com/TrustTunnel/TrustTunnel)，Apache-2.0
- 本脚本：[MIT License](LICENSE)
