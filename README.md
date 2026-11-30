# TrustTunnel VPS 一键部署与管理脚本

基于 [`TrustTunnel/TrustTunnel`](https://github.com/TrustTunnel/TrustTunnel) 的 Linux VPS 部署与管理脚本，内置内核与协议高吞吐调优，适配 **Surge**、**Shadowrocket** 与官方客户端。

## 快速开始

### 一键部署

```bash
# 零域名（自动签发 390 天合规自签证书 + SHA-256 指纹钉选）
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick

# 绑定域名（自动申请 Let's Encrypt 证书并配置自动续签）
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick \
  --domain vpn.example.com --email you@example.com

# 指定单协议（仅 H2 规避 UDP 限速，或仅 H3）
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) quick --proto h2
```

### 交互菜单 / 分步部署

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh)
```

### 已部署节点无损调优升级

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh) tune
```

---

## 日常管理命令

安装后在 VPS 终端输入 `tt` 打开管理面板，或直接执行子命令：

| 命令 | 说明 |
| :--- | :--- |
| `tt` | 打开交互主菜单 |
| `tt edit` | 修改运行配置（端口、协议、地址、SNI、状态码、IPv6、订阅） |
| `tt surge` | 导出 Surge、Shadowrocket、官方客户端配置 |
| `tt users` | 多用户增删与重置密码 |
| `tt cert` | 证书续签、重签与模式切换 |
| `tt service` | 服务状态、启停、重启、热重载与日志 |
| `tt tune` | 无损性能调优与证书合规升级 |
| `tt doctor` | 6 项环境与握手体检 |
| `tt update` | 更新核心二进制与管理脚本 |
| `tt uninstall` | 彻底卸载 |

---

## Surge 配置

- 版本要求：Surge Mac `6.4.4+` / Surge iOS 最新版（`h3=true` 需 Mac `6.9+` / iOS `5.22+`）。
- 完整通用模板：[`surge/trusttunnel-surge.conf`](surge/trusttunnel-surge.conf)（部署后 VPS 自动生成已填好账号的 `/opt/trusttunnel/surge-export.conf`）。

```ini
[Proxy]
# 正式域名
TrustTunnel-H2 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, tfo=true
TrustTunnel-H3 = trust-tunnel, vpn.example.com, 443, username=surge, password=你的密码, h3=true

# 零域名自签
TrustTunnel-H2 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>, tfo=true
TrustTunnel-H3 = trust-tunnel, <VPS_IP>, 443, username=surge, password=你的密码, sni=edge.fast-gateway.net, server-cert-fingerprint-sha256=<64位指纹>, h3=true
```

> - Surge 暂不支持 TrustTunnel UDP Relay，建议在 `[General]` 中设置 `udp-policy-not-supported-behaviour = DIRECT`。
> - 若国内宽带对 UDP 443 限速，优先使用 `TrustTunnel-H2`（TCP + BBR）或通过 `tt edit` 换用随机端口。

---

## 云安全组放行

- **H2**：入站 `TCP <端口>`
- **H3**：入站 `UDP <端口>`
- **Let's Encrypt 续签**：入站 `TCP 80`

## 许可

- 上游核心：[TrustTunnel/TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) (Apache-2.0)
- 本脚本：[MIT License](LICENSE)
