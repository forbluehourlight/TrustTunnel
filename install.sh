#!/usr/bin/env bash
# ==============================================================================
# TrustTunnel VPS 一键部署与管理脚本（深度适配 Surge / 官方客户端）
# GitHub: https://github.com/forbluehourlight/TrustTunnel
# Upstream: https://github.com/TrustTunnel/TrustTunnel
# ==============================================================================

set -euo pipefail

# ------------------------------- 全局常量 -------------------------------------
SCRIPT_VERSION="1.0.0"
REPO_RAW_URL="https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh"
UPSTREAM_REPO="TrustTunnel/TrustTunnel"
FALLBACK_TT_VERSION="v1.3.1"

INSTALL_DIR="/opt/trusttunnel"
BIN_PATH="${INSTALL_DIR}/trusttunnel_endpoint"
VPN_TOML="${INSTALL_DIR}/vpn.toml"
HOSTS_TOML="${INSTALL_DIR}/hosts.toml"
CREDS_TOML="${INSTALL_DIR}/credentials.toml"
RULES_TOML="${INSTALL_DIR}/rules.toml"
META_ENV="${INSTALL_DIR}/meta.env"
CERTS_DIR="${INSTALL_DIR}/certs"
SURGE_CONF_OUT="${INSTALL_DIR}/surge-export.conf"
MANAGER_PATH="${INSTALL_DIR}/tt-manager.sh"
SERVICE_NAME="trusttunnel"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
CERTBOT_HOOK="/etc/letsencrypt/renewal-hooks/deploy/trusttunnel-reload.sh"
SYSCTL_FILE="/etc/sysctl.d/99-trusttunnel.conf"

# 颜色定义
if [[ -t 1 ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  BLUE='\033[0;34m'
  CYAN='\033[0;36m'
  BOLD='\033[1m'
  DIM='\033[2m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' NC=''
fi

# 运行时配置变量（可通过命令行参数或向导覆盖）
SUBCMD=""
NON_INTERACTIVE=0
ARG_CERT_MODE=""      # auto | letsencrypt | self-signed | provided
ARG_DOMAIN=""
ARG_SNI=""
ARG_IP=""
ARG_PORT=""
ARG_EMAIL=""
ARG_CERT_CHAIN=""
ARG_CERT_KEY=""
ARG_USER=""
ARG_PASS=""
ARG_H3=""             # true | false
ARG_AUTH_CODE=""      # 404 | 407 | 403 | 405
ARG_SUBSCRIPTION=""   # true | false
ARG_SUB_PATH=""
ARG_BBR=""            # true | false
ARG_VERSION=""

TMP_DIRS=()

# ------------------------------- 基础工具函数 ---------------------------------
cleanup() {
  local d
  for d in "${TMP_DIRS[@]:-}"; do
    [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
  done
}
trap cleanup EXIT

make_tmp_dir() {
  local d
  d="$(mktemp -d)"
  TMP_DIRS+=("$d")
  echo "$d"
}

info()    { echo -e "${CYAN}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()     { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()     { err "$*"; exit 1; }

hr() {
  echo -e "${DIM}----------------------------------------------------------------------${NC}"
}

banner() {
  echo -e "${CYAN}${BOLD}"
  cat <<'EOF'
  _____                _  _____                       _ 
 |_   _|_ __ _   _ ___| ||_   _|   _ _ __  _ __   ___| |
   | | | '__| | | / __| __|| || | | | '_ \| '_ \ / _ \ |
   | | | |  | |_| \__ \ |_ | || |_| | | | | | | |  __/ |
   |_| |_|   \__,_|___/\__||_| \__,_|_| |_|_| |_|\___|_|
EOF
  echo -e "${NC}${DIM}  VPS 一键傻瓜式/分步骤部署与管理面板 (Surge 专用适配) v${SCRIPT_VERSION}${NC}"
  hr
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "请使用 root 权限运行本脚本，例如：sudo bash install.sh"
  fi
}

check_system() {
  local os arch
  os="$(uname -s)"
  if [[ "$os" != "Linux" ]]; then
    die "仅支持 Linux VPS（当前系统：$os）。"
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    die "未检测到 systemd（systemctl），本脚本需要基于 systemd 的 Linux 发行版（Debian/Ubuntu/CentOS/Rocky/Alma/Fedora/Arch）。"
  fi
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)   SYS_ARCH="x86_64" ;;
    aarch64|arm64)  SYS_ARCH="aarch64" ;;
    *) die "不支持的 CPU 架构：$arch（官方仅提供 x86_64 与 aarch64 预编译包）" ;;
  esac
}

detect_pkg_mgr() {
  if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
  elif command -v pacman >/dev/null 2>&1; then
    PKG_MGR="pacman"
  elif command -v zypper >/dev/null 2>&1; then
    PKG_MGR="zypper"
  else
    PKG_MGR=""
  fi
}

pkg_install() {
  detect_pkg_mgr
  local pkgs=("$@")
  [[ ${#pkgs[@]} -eq 0 ]] && return 0
  case "$PKG_MGR" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq >/dev/null 2>&1 || true
      apt-get install -y -qq "${pkgs[@]}" >/dev/null
      ;;
    dnf)
      dnf install -y -q "${pkgs[@]}" >/dev/null
      ;;
    yum)
      yum install -y -q "${pkgs[@]}" >/dev/null
      ;;
    pacman)
      pacman -Sy --noconfirm --needed "${pkgs[@]}" >/dev/null
      ;;
    zypper)
      zypper --non-interactive install -y "${pkgs[@]}" >/dev/null
      ;;
    *)
      die "无法识别系统包管理器，请手动安装依赖：${pkgs[*]}"
      ;;
  esac
}

ensure_base_deps() {
  local need=()
  command -v curl >/dev/null 2>&1 || need+=("curl")
  command -v tar >/dev/null 2>&1 || need+=("tar")
  command -v openssl >/dev/null 2>&1 || need+=("openssl")
  if [[ ${#need[@]} -gt 0 ]]; then
    info "正在安装基础依赖：${need[*]} ..."
    pkg_install "${need[@]}"
  fi
  # 可选安装 qrencode 用于终端二维码展示（失败不阻塞）
  if ! command -v qrencode >/dev/null 2>&1; then
    pkg_install qrencode >/dev/null 2>&1 || true
  fi
}

prompt_read() {
  local prompt="$1"
  local default_val="${2:-}"
  local out_var="$3"
  local input=""

  if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    printf -v "$out_var" '%s' "$default_val"
    return 0
  fi

  if [[ -n "$default_val" ]]; then
    printf "%b%s %b[%s]%b: " "$BOLD" "$prompt" "$DIM" "$default_val" "$NC" >&2
  else
    printf "%b%s%b: " "$BOLD" "$prompt" "$NC" >&2
  fi

  if [[ -r /dev/tty ]]; then
    IFS= read -r input </dev/tty || input=""
  else
    IFS= read -r input || input=""
  fi

  input="${input#"${input%%[![:space:]]*}"}"
  input="${input%"${input##*[![:space:]]}"}"
  if [[ -z "$input" ]]; then
    input="$default_val"
  fi
  printf -v "$out_var" '%s' "$input"
}

prompt_confirm() {
  local prompt="$1"
  local default_yn="${2:-y}" # y or n
  local hint="[Y/n]"
  [[ "$default_yn" == "n" ]] && hint="[y/N]"

  if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    [[ "$default_yn" == "y" ]]
    return $?
  fi

  local ans=""
  printf "%b%s %b%s%b: " "$BOLD" "$prompt" "$DIM" "$hint" "$NC" >&2
  if [[ -r /dev/tty ]]; then
    IFS= read -r ans </dev/tty || ans=""
  else
    IFS= read -r ans || ans=""
  fi
  ans="${ans:-$default_yn}"
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

gen_random_str() {
  local len="${1:-20}"
  openssl rand -base64 "$((len * 2))" 2>/dev/null \
    | tr -dc 'A-Za-z0-9' \
    | head -c "$len"
}

detect_public_ipv4() {
  local ip="" url
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip="$(curl -4 -fsSL --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  # 回退至本机路由出口 IP
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
  echo "$ip"
}

detect_ipv6_available() {
  local ip6=""
  ip6="$(curl -6 -fsSL --max-time 3 "https://api6.ipify.org" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "$ip6" && "$ip6" == *:* ]]; then
    echo "true"
  else
    echo "false"
  fi
}

is_port_in_use() {
  local port="$1"
  local proto="${2:-all}" # tcp | udp | all
  local out=""
  if command -v ss >/dev/null 2>&1; then
    case "$proto" in
      tcp) out="$(ss -tlnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')" ;;
      udp) out="$(ss -ulnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')" ;;
      *)   out="$(ss -tulnp 2>/dev/null | awk -v p=":$port" '$5 ~ p"$" || $4 ~ p"$" {print}')" ;;
    esac
  elif command -v netstat >/dev/null 2>&1; then
    out="$(netstat -tulnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')"
  fi
  # 排除自身已运行的 trusttunnel_endpoint
  out="$(echo "$out" | grep -v "trusttunnel_end" || true)"
  [[ -n "$out" ]]
}

pick_random_port() {
  local port i
  for i in $(seq 1 30); do
    port="$(( (RANDOM % 40000) + 20000 ))"
    if ! is_port_in_use "$port" all; then
      echo "$port"
      return 0
    fi
  done
  echo "4433"
}

validate_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

resolve_domain_ips() {
  local domain="$1"
  if command -v getent >/dev/null 2>&1; then
    getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | sort -u
  elif command -v dig >/dev/null 2>&1; then
    dig +short A "$domain" AAAA "$domain" 2>/dev/null | sort -u
  fi
}

toml_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

get_cert_sha256() {
  local cert_file="$1"
  [[ -f "$cert_file" ]] || return 1
  openssl x509 -in "$cert_file" -noout -fingerprint -sha256 2>/dev/null \
    | sed 's/.*=//;s/://g' \
    | tr '[:upper:]' '[:lower:]'
}

get_cert_expiry() {
  local cert_file="$1"
  [[ -f "$cert_file" ]] || return 1
  openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'
}

# ------------------------------- 元数据与用户管理 ------------------------------
save_meta() {
  mkdir -p "$INSTALL_DIR"
  cat > "$META_ENV" <<EOF
CERT_MODE="${CERT_MODE}"
CONNECT_HOST="${CONNECT_HOST}"
SNI_HOST="${SNI_HOST}"
PORT="${PORT}"
ENABLE_H3="${ENABLE_H3}"
AUTH_CODE="${AUTH_CODE}"
CERT_CHAIN="${CERT_CHAIN}"
CERT_KEY="${CERT_KEY}"
CERT_FINGERPRINT="${CERT_FINGERPRINT}"
IPV6_AVAILABLE="${IPV6_AVAILABLE}"
ENABLE_SUB="${ENABLE_SUB}"
SUB_PATH="${SUB_PATH}"
TT_VERSION="${TT_VERSION}"
EOF
  chmod 600 "$META_ENV"
}

load_meta() {
  if [[ ! -f "$META_ENV" ]]; then
    return 1
  fi
  # shellcheck disable=SC1090
  source "$META_ENV"
  return 0
}

# 读取 credentials.toml 中的所有用户，按 "username<TAB>password" 格式输出
list_credentials() {
  [[ -f "$CREDS_TOML" ]] || return 0
  awk '
    /^\[\[client\]\]/ {
      if (u != "") { printf "%s\t%s\n", u, p }
      u=""; p=""; next
    }
    /^[[:space:]]*username[[:space:]]*=/ {
      sub(/^[^"]*"/, ""); sub(/"[^"]*$/, ""); u=$0; next
    }
    /^[[:space:]]*password[[:space:]]*=/ {
      sub(/^[^"]*"/, ""); sub(/"[^"]*$/, ""); p=$0; next
    }
    END {
      if (u != "") { printf "%s\t%s\n", u, p }
    }
  ' "$CREDS_TOML"
}

write_credentials_from_pairs() {
  local tmp_file
  tmp_file="$(mktemp)"
  {
    echo "# TrustTunnel client credentials (managed by tt)"
    while IFS=$'\t' read -r u p; do
      [[ -z "$u" ]] && continue
      echo ""
      echo "[[client]]"
      printf 'username = "%s"\n' "$(toml_escape "$u")"
      printf 'password = "%s"\n' "$(toml_escape "$p")"
    done
  } > "$tmp_file"
  mv "$tmp_file" "$CREDS_TOML"
  chmod 600 "$CREDS_TOML"
}

# ------------------------------- 下载与安装核心 -------------------------------
fetch_latest_tt_version() {
  if [[ -n "$ARG_VERSION" ]]; then
    local v="$ARG_VERSION"
    [[ "$v" != v* ]] && v="v${v}"
    echo "$v"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --max-time 8 "https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -n 1 || true)"

  if [[ -z "$tag" ]]; then
    # GitHub API 受限时通过 302 重定向获取最新版本号
    tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 8 "https://github.com/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
      | awk -F'/' '{print $NF}' || true)"
  fi

  if [[ -z "$tag" || "$tag" == "latest" ]]; then
    warn "无法获取最新版本号，将使用内置稳定版本 ${FALLBACK_TT_VERSION}"
    tag="$FALLBACK_TT_VERSION"
  fi
  echo "$tag"
}

install_tt_binary() {
  local version="$1"
  local pkg_name="trusttunnel-${version}-linux-${SYS_ARCH}.tar.gz"
  local url="https://github.com/${UPSTREAM_REPO}/releases/download/${version}/${pkg_name}"
  local tmp_dir found_bin

  tmp_dir="$(make_tmp_dir)"
  info "正在下载 TrustTunnel 官方预编译包：${pkg_name} ..."
  if ! curl -fL --progress-bar --max-time 180 "$url" -o "${tmp_dir}/${pkg_name}"; then
    die "下载失败：$url 。请检查 VPS 网络连接或 GitHub 连通性。"
  fi

  info "正在解压并安装至 ${INSTALL_DIR} ..."
  tar -xzf "${tmp_dir}/${pkg_name}" -C "$tmp_dir"
  found_bin="$(find "$tmp_dir" -type f -name "trusttunnel_endpoint" | head -n 1)"
  if [[ -z "$found_bin" ]]; then
    die "压缩包中未找到 trusttunnel_endpoint 二进制文件。"
  fi

  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"
  # 若服务运行中先停止，避免 Text file busy
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    systemctl stop "$SERVICE_NAME" || true
  fi

  install -m 755 "$found_bin" "$BIN_PATH"
  local tpl
  tpl="$(find "$tmp_dir" -type f -name "trusttunnel.service.template" | head -n 1 || true)"
  [[ -n "$tpl" ]] && cp -f "$tpl" "${INSTALL_DIR}/trusttunnel.service.template"

  local installed_ver
  installed_ver="$("$BIN_PATH" --version 2>/dev/null || echo "$version")"
  success "TrustTunnel 核心安装完成：${installed_ver}"
}

install_self_shortcut() {
  mkdir -p "$INSTALL_DIR"
  if [[ -f "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != /dev/fd/* && "${BASH_SOURCE[0]}" != /proc/self/fd/* ]]; then
    local src_abs dst_abs
    src_abs="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    dst_abs="$MANAGER_PATH"
    if [[ "$src_abs" != "$dst_abs" ]]; then
      cp -f "$src_abs" "$dst_abs"
    fi
  else
    # 通过 bash <(curl ...) 运行时，自动拉取脚本自身以便离线/随时执行 tt
    if ! curl -fsSL --max-time 15 "$REPO_RAW_URL" -o "${MANAGER_PATH}.tmp" 2>/dev/null; then
      warn "未能缓存管理脚本到本地（不影响服务运行），后续仍可通过一键命令管理。"
      return 0
    fi
    mv -f "${MANAGER_PATH}.tmp" "$MANAGER_PATH"
  fi
  chmod 755 "$MANAGER_PATH"
  ln -sf "$MANAGER_PATH" /usr/local/bin/tt
  ln -sf "$MANAGER_PATH" /usr/local/bin/trusttunnel-ctl
}

# ------------------------------- 证书签发与管理 -------------------------------
issue_self_signed_cert() {
  local sni="$1"
  local pub_ip="$2"
  local tmp_dir cnf_file
  tmp_dir="$(make_tmp_dir)"
  cnf_file="${tmp_dir}/openssl.cnf"

  mkdir -p "$CERTS_DIR"
  CERT_CHAIN="${CERTS_DIR}/cert.pem"
  CERT_KEY="${CERTS_DIR}/key.pem"

  local san_list="DNS:${sni}"
  if [[ -n "$pub_ip" ]]; then
    if [[ "$pub_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$pub_ip" == *:* ]]; then
      san_list="${san_list},IP:${pub_ip}"
    elif [[ "$pub_ip" != "$sni" ]]; then
      san_list="${san_list},DNS:${pub_ip}"
    fi
  fi

  cat > "$cnf_file" <<EOF
[req]
default_bits       = 256
prompt             = no
default_md         = sha256
distinguished_name = dn
x509_extensions    = v3_ext

[dn]
CN = ${sni}

[v3_ext]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = ${san_list}
EOF

  info "正在生成 10 年期 ECDSA P-256 自签 TLS 证书（SNI: ${sni}）..."
  if ! openssl ecparam -name prime256v1 -genkey -noout -out "$CERT_KEY" 2>/dev/null; then
    # 极端老旧环境回退到 RSA 2048
    openssl genrsa -out "$CERT_KEY" 2048 2>/dev/null
  fi
  openssl req -new -x509 -key "$CERT_KEY" -out "$CERT_CHAIN" \
    -days 3650 -config "$cnf_file" -extensions v3_ext 2>/dev/null

  chmod 600 "$CERT_KEY"
  chmod 644 "$CERT_CHAIN"
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "自签证书生成完成，SHA-256 指纹：${CERT_FINGERPRINT}"
}

install_certbot_if_needed() {
  if command -v certbot >/dev/null 2>&1; then
    return 0
  fi
  info "正在安装 Certbot（用于自动申请与续签 Let's Encrypt 证书）..."
  detect_pkg_mgr
  case "$PKG_MGR" in
    apt)    pkg_install certbot ;;
    dnf)    pkg_install certbot || { pkg_install epel-release && pkg_install certbot; } ;;
    yum)    pkg_install epel-release || true; pkg_install certbot ;;
    pacman) pkg_install certbot ;;
    zypper) pkg_install certbot ;;
    *)      die "请先手动安装 certbot 后重试。" ;;
  esac
  command -v certbot >/dev/null 2>&1 || die "Certbot 安装失败，请手动安装后重试。"
}

setup_certbot_renewal_hook() {
  mkdir -p "$(dirname "$CERTBOT_HOOK")"
  cat > "$CERTBOT_HOOK" <<EOF
#!/usr/bin/env bash
# Auto-reload TrustTunnel when Let's Encrypt certificate renews
if systemctl is-active --quiet ${SERVICE_NAME}; then
  systemctl reload ${SERVICE_NAME} || systemctl restart ${SERVICE_NAME}
fi
EOF
  chmod 755 "$CERTBOT_HOOK"

  # 确保自动续签定时器开启
  if systemctl list-unit-files 2>/dev/null | grep -q "^certbot\.timer"; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
  elif systemctl list-unit-files 2>/dev/null | grep -q "^certbot-renew\.timer"; then
    systemctl enable --now certbot-renew.timer >/dev/null 2>&1 || true
  else
    # 兜底添加 cron 任务
    if command -v crontab >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -v "certbot renew" ; echo "17 3 * * * certbot renew --quiet") | crontab - || true
    fi
  fi
}

issue_letsencrypt_cert() {
  local domain="$1"
  local email="${2:-}"

  install_certbot_if_needed

  if is_port_in_use 80 tcp; then
    warn "检测到 TCP 80 端口当前已被占用："
    ss -tlnp 2>/dev/null | grep ':80 ' || true
    warn "Let's Encrypt HTTP-01 验证需要临时使用 80 端口。请先停止占用 80 端口的程序（如 nginx/apache/caddy），或改用「已有证书」/「自签证书」模式。"
    if ! prompt_confirm "是否仍尝试继续申请？" "n"; then
      die "已取消证书申请。"
    fi
  fi

  # 临时放行 80 端口
  open_firewall_port 80 tcp || true

  local cb_args=(
    certonly --standalone
    --non-interactive
    --agree-tos
    --keep-until-expiring
    -d "$domain"
  )
  if [[ -n "$email" ]]; then
    cb_args+=(--email "$email")
  else
    cb_args+=(--register-unsafely-without-email)
  fi

  info "正在通过 Let's Encrypt 为域名 ${domain} 申请正式 TLS 证书..."
  if ! certbot "${cb_args[@]}"; then
    die "Let's Encrypt 证书申请失败！请检查：1) 域名 ${domain} 的 A/AAAA 记录是否已解析到本机公网 IP；2) 云服务商安全组是否放行入站 TCP 80 端口。"
  fi

  CERT_CHAIN="/etc/letsencrypt/live/${domain}/fullchain.pem"
  CERT_KEY="/etc/letsencrypt/live/${domain}/privkey.pem"
  [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || die "未找到 Certbot 签发的证书文件：${CERT_CHAIN}"

  setup_certbot_renewal_hook
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "Let's Encrypt 证书签发成功！已配置自动续签与无感热重载。"
}

# ------------------------------- 配置文件生成 ---------------------------------
generate_configs() {
  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"

  # 1. vpn.toml
  {
    cat <<EOF
# TrustTunnel Endpoint Main Settings (generated by tt v${SCRIPT_VERSION})
listen_address = "0.0.0.0:${PORT}"
ipv6_available = ${IPV6_AVAILABLE}
allow_private_network_connections = false

tls_handshake_timeout_secs = 10
client_listener_timeout_secs = 600
connection_establishment_timeout_secs = 30
tcp_connections_timeout_secs = 604800
udp_connections_timeout_secs = 300

credentials_file = "${CREDS_TOML}"
rules_file = "${RULES_TOML}"

# 认证失败响应码（404 伪装度最高，407 为标准代理认证码）
auth_failure_status_code = ${AUTH_CODE}
non_connect_auth_failure_status_code = ${AUTH_CODE}

[listen_protocols]

[listen_protocols.http1]
upload_buffer_size = 32768

[listen_protocols.http2]
initial_connection_window_size = 8388608
initial_stream_window_size = 131072
max_concurrent_streams = 1000
max_frame_size = 16384
header_table_size = 65536
EOF

    if [[ "$ENABLE_H3" == "true" ]]; then
      cat <<'EOF'

[listen_protocols.quic]
recv_udp_payload_size = 1350
send_udp_payload_size = 1350
initial_max_data = 104857600
initial_max_stream_data_bidi_local = 1048576
initial_max_stream_data_bidi_remote = 1048576
initial_max_stream_data_uni = 1048576
initial_max_streams_bidi = 4096
initial_max_streams_uni = 4096
max_connection_window = 25165824
max_stream_window = 16777216
disable_active_migration = true
enable_early_data = true
message_queue_capacity = 4096
EOF
    fi

    cat <<'EOF'

[forward_protocol]
direct = {}
EOF

    if [[ "$ENABLE_SUB" == "true" ]]; then
      cat <<EOF

[subscription]
enabled = true
hostname = "$(toml_escape "$SNI_HOST")"
path = "$(toml_escape "$SUB_PATH")"
address = "$(toml_escape "${CONNECT_HOST}:${PORT}")"
name = "TrustTunnel"
dns_upstreams = ["tls://1.1.1.1", "tls://8.8.8.8"]
EOF
    fi
  } > "$VPN_TOML"

  # 2. hosts.toml
  cat > "$HOSTS_TOML" <<EOF
# TrustTunnel TLS Hosts Settings
[[main_hosts]]
hostname = "$(toml_escape "$SNI_HOST")"
cert_chain_path = "$(toml_escape "$CERT_CHAIN")"
private_key_path = "$(toml_escape "$CERT_KEY")"
EOF

  # 3. rules.toml（默认留空放行已认证用户，保证 Surge 完美兼容）
  if [[ ! -f "$RULES_TOML" ]]; then
    cat > "$RULES_TOML" <<'EOF'
# TrustTunnel Connection Filtering Rules
# 默认为空（允许所有通过 credentials.toml 认证的客户端连接，完整兼容 Surge）
EOF
  fi

  chmod 600 "$VPN_TOML" "$HOSTS_TOML"
  success "配置文件已生成：${VPN_TOML}、${HOSTS_TOML}、${CREDS_TOML}"
}

# ------------------------------- Systemd 与防火墙 -----------------------------
setup_systemd_service() {
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=TrustTunnel VPN Endpoint
Documentation=https://github.com/TrustTunnel/TrustTunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_PATH} ${VPN_TOML} ${HOSTS_TOML}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME"

  sleep 1.5
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    err "TrustTunnel 服务启动失败！最近日志如下："
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager >&2 || true
    die "请根据上述日志排查问题（常见原因：端口被占用或证书权限/格式异常）。"
  fi
  success "TrustTunnel 服务已启动并设为开机自启！"
}

open_firewall_port() {
  local port="$1"
  local proto="$2" # tcp | udp

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw allow "${port}/${proto}" comment "TrustTunnel" >/dev/null 2>&1 || true
    return 0
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    return 0
  fi

  if command -v iptables >/dev/null 2>&1; then
    if ! iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1; then
      iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
    fi
  fi
}

configure_firewall() {
  info "正在尝试放行本机防火墙端口..."
  open_firewall_port "$PORT" tcp
  if [[ "$ENABLE_H3" == "true" ]]; then
    open_firewall_port "$PORT" udp
  fi
  if [[ "$CERT_MODE" == "letsencrypt" ]]; then
    open_firewall_port 80 tcp
  fi
  success "本机防火墙规则已处理（TCP ${PORT}$([[ "$ENABLE_H3" == "true" ]] && echo " + UDP ${PORT}")）。"
}

# ------------------------------- 网络栈优化 (BBR + UDP) -----------------------
apply_network_tuning() {
  info "正在配置 Linux BBR 拥塞控制与 QUIC/HTTP3 UDP 缓冲区..."
  modprobe tcp_bbr >/dev/null 2>&1 || true
  cat > "$SYSCTL_FILE" <<'EOF'
# TrustTunnel Network Optimization (BBR + QUIC UDP Buffer)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
EOF
  if sysctl --system >/dev/null 2>&1; then
    local cc
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
    success "网络优化已生效（当前拥塞控制算法：${cc}，UDP 缓冲区上限已提升至 7.5MB）。"
  else
    warn "部分内核参数未能写入（可能处于容器/受限虚拟化环境），不影响 TrustTunnel 正常运行。"
  fi
}

# ------------------------------- Surge 配置生成与展示 -------------------------
build_surge_proxy_lines() {
  local user="$1"
  local pass="$2"
  local tag_suffix="${3:-}"
  local prefix="TrustTunnel${tag_suffix}"
  local addr="$CONNECT_HOST"

  # 若为 IPv6 地址，Surge 需用方括号包裹或直接填
  if [[ "$addr" == *:* && "$addr" != \[*\] ]]; then
    addr="[${addr}]"
  fi

  if [[ "$CERT_MODE" == "self-signed" ]]; then
    local fp="$CERT_FINGERPRINT"
    if [[ -z "$fp" && -f "$CERT_CHAIN" ]]; then
      fp="$(get_cert_sha256 "$CERT_CHAIN" || true)"
    fi
    echo "# [推荐安全版] 使用 SHA-256 证书指纹钉选（免域名 + 防中间人攻击）"
    echo "${prefix}-H2 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}, sni=${SNI_HOST}, server-cert-fingerprint-sha256=${fp}"
    if [[ "$ENABLE_H3" == "true" ]]; then
      echo "${prefix}-H3 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}, sni=${SNI_HOST}, h3=true, server-cert-fingerprint-sha256=${fp}"
    fi
    echo "# [兼容备用版] 若旧版 Surge 校验报错可临时改用下方 skip-cert-verify=true"
    echo "# ${prefix}-Compat = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}, sni=${SNI_HOST}, skip-cert-verify=true"
  else
    local extra_sni=""
    if [[ "$CONNECT_HOST" != "$SNI_HOST" ]]; then
      extra_sni=", sni=${SNI_HOST}"
    fi
    echo "# [正式证书版] 完整 CA 证书校验（无需 skip-cert-verify）"
    echo "${prefix}-H2 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${extra_sni}"
    if [[ "$ENABLE_H3" == "true" ]]; then
      echo "${prefix}-H3 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${extra_sni}, h3=true"
    fi
    echo "# [进阶伪装] Surge 6.4.4+ 可附加 client-fingerprint=apple-26 或 chromium-155 模拟浏览器 TLS 指纹："
    echo "# ${prefix}-uTLS = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${extra_sni}, client-fingerprint=apple-26"
  fi
}

generate_full_surge_conf_file() {
  local first_user="" first_pass=""
  IFS=$'\t' read -r first_user first_pass < <(list_credentials | head -n 1)
  [[ -z "$first_user" ]] && return 0

  local h2_line="" h3_line="" group_nodes="TrustTunnel-H2"
  local addr="$CONNECT_HOST"
  [[ "$addr" == *:* && "$addr" != \[*\] ]] && addr="[${addr}]"

  if [[ "$CERT_MODE" == "self-signed" ]]; then
    local fp="${CERT_FINGERPRINT:-$(get_cert_sha256 "$CERT_CHAIN" || true)}"
    h2_line="TrustTunnel-H2 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}, sni=${SNI_HOST}, server-cert-fingerprint-sha256=${fp}"
    if [[ "$ENABLE_H3" == "true" ]]; then
      h3_line="TrustTunnel-H3 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}, sni=${SNI_HOST}, h3=true, server-cert-fingerprint-sha256=${fp}"
      group_nodes="TrustTunnel-H2, TrustTunnel-H3"
    fi
  else
    local extra_sni=""
    [[ "$CONNECT_HOST" != "$SNI_HOST" ]] && extra_sni=", sni=${SNI_HOST}"
    h2_line="TrustTunnel-H2 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}${extra_sni}"
    if [[ "$ENABLE_H3" == "true" ]]; then
      h3_line="TrustTunnel-H3 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}${extra_sni}, h3=true"
      group_nodes="TrustTunnel-H2, TrustTunnel-H3"
    fi
  fi

  cat > "$SURGE_CONF_OUT" <<EOF
# ==============================================================================
# TrustTunnel Surge 完整通用配置文件（已自动填入本机节点参数）
# 生成时间: $(date '+%Y-%m-%d %H:%M:%S %Z')
# 适用版本: Surge Mac 6.4.4+ / Surge iOS 最新版
# ==============================================================================

[General]
loglevel = notify
bypass-system = true
skip-proxy = 127.0.0.1, 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, localhost, *.local, captive.apple.com
bypass-tun = 192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12
dns-server = 223.5.5.5, 119.29.29.29, system
encrypted-dns-server = https://223.5.5.5/dns-query, https://doh.pub/dns-query
internet-test-url = http://connectivitycheck.gstatic.com/generate_204
proxy-test-url = http://cp.cloudflare.com/generate_204
test-timeout = 5
ipv6 = false
show-error-page-for-reject = true
exclude-simple-hostnames = true
read-etc-hosts = true
udp-policy-not-supported-behaviour = DIRECT

[Proxy]
${h2_line}
${h3_line}

[Proxy Group]
🚀 Proxy = select, ♻️ Auto, ${group_nodes}, DIRECT
♻️ Auto = url-test, ${group_nodes}, url=http://cp.cloudflare.com/generate_204, interval=600, tolerance=50
🤖 AI = select, 🚀 Proxy, ${group_nodes}, DIRECT
🍎 Apple = select, DIRECT, 🚀 Proxy
🐟 Final = select, 🚀 Proxy, DIRECT

[Rule]
IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
DOMAIN-SUFFIX,openai.com,🤖 AI
DOMAIN-SUFFIX,chatgpt.com,🤖 AI
DOMAIN-SUFFIX,anthropic.com,🤖 AI
DOMAIN-SUFFIX,claude.ai,🤖 AI
DOMAIN-SUFFIX,gemini.google.com,🤖 AI
DOMAIN-SUFFIX,generativelanguage.googleapis.com,🤖 AI
DOMAIN-SUFFIX,github.com,🚀 Proxy
DOMAIN-SUFFIX,githubusercontent.com,🚀 Proxy
DOMAIN-SUFFIX,google.com,🚀 Proxy
DOMAIN-SUFFIX,googleapis.com,🚀 Proxy
DOMAIN-SUFFIX,youtube.com,🚀 Proxy
DOMAIN-SUFFIX,googlevideo.com,🚀 Proxy
DOMAIN-SUFFIX,x.com,🚀 Proxy
DOMAIN-SUFFIX,twitter.com,🚀 Proxy
DOMAIN-SUFFIX,t.me,🚀 Proxy
DOMAIN-SUFFIX,telegram.org,🚀 Proxy
DOMAIN-SUFFIX,apple.com,🍎 Apple
DOMAIN-SUFFIX,icloud.com,🍎 Apple
DOMAIN-SUFFIX,cn,DIRECT
GEOIP,LAN,DIRECT
GEOIP,CN,DIRECT
FINAL,🐟 Final,dns-failed
EOF
  chmod 600 "$SURGE_CONF_OUT"
}

export_official_deeplink() {
  local user="$1"
  [[ -x "$BIN_PATH" && -f "$VPN_TOML" && -f "$HOSTS_TOML" ]] || return 1
  local target="${CONNECT_HOST}:${PORT}"
  (cd "$INSTALL_DIR" && "$BIN_PATH" "$VPN_TOML" "$HOSTS_TOML" -c "$user" -a "$target" --name "TrustTunnel-${user}" 2>/dev/null) \
    | grep -E '^tt://' | head -n 1 || true
}

print_surge_summary() {
  local filter_user="${1:-}"
  load_meta || die "尚未检测到已部署的 TrustTunnel，请先执行部署。"
  generate_full_surge_conf_file

  echo ""
  echo -e "${GREEN}${BOLD}======================================================================${NC}"
  echo -e "${GREEN}${BOLD}  TrustTunnel 部署信息 & Surge 通用节点配置${NC}"
  echo -e "${GREEN}${BOLD}======================================================================${NC}"
  echo -e "  连接地址 : ${CYAN}${CONNECT_HOST}:${PORT}${NC}"
  echo -e "  TLS SNI  : ${CYAN}${SNI_HOST}${NC}"
  echo -e "  证书模式 : ${CYAN}${CERT_MODE}${NC}"
  echo -e "  传输协议 : ${CYAN}HTTP/1.1 + HTTP/2$([[ "$ENABLE_H3" == "true" ]] && echo " + HTTP/3 (QUIC)")${NC}"
  if [[ -n "${CERT_FINGERPRINT:-}" ]]; then
    echo -e "  证书指纹 : ${DIM}${CERT_FINGERPRINT}${NC}"
  fi
  echo ""
  echo -e "${YELLOW}${BOLD}▼ 复制以下内容粘贴到 Surge 配置文件的 [Proxy] 段落中：${NC}"
  hr
  echo "[Proxy]"

  local count=0
  local first_u=""
  while IFS=$'\t' read -r u p; do
    [[ -z "$u" ]] && continue
    if [[ -n "$filter_user" && "$u" != "$filter_user" ]]; then
      continue
    fi
    count=$((count + 1))
    [[ -z "$first_u" ]] && first_u="$u"
    local suffix=""
    if [[ "$count" -gt 1 || -n "$filter_user" ]]; then
      suffix="-${u}"
    fi
    echo ""
    echo "# 用户: ${u}"
    build_surge_proxy_lines "$u" "$p" "$suffix"
  done < <(list_credentials)

  hr
  echo -e "${CYAN}${BOLD}▼ 完整 Surge 通用配置文件（可直接导入 Surge）：${NC}"
  echo -e "  文件路径：${BOLD}${SURGE_CONF_OUT}${NC}（查看命令：${DIM}cat ${SURGE_CONF_OUT}${NC}）"

  if [[ -n "$first_u" ]]; then
    local dl=""
    dl="$(export_official_deeplink "$first_u" || true)"
    if [[ -n "$dl" ]]; then
      echo ""
      echo -e "${CYAN}${BOLD}▼ TrustTunnel 官方 App / Shadowrocket 通用导入链接（用户: ${first_u}）：${NC}"
      echo -e "  ${DIM}${dl}${NC}"
      if command -v qrencode >/dev/null 2>&1 && [[ "${#dl}" -lt 1800 ]]; then
        echo ""
        qrencode -t ANSIUTF8 "$dl" || true
      fi
    fi
  fi

  if [[ "${ENABLE_SUB:-false}" == "true" && -n "$first_u" ]]; then
    local first_p=""
    first_p="$(list_credentials | awk -F'\t' -v u="$first_u" '$1==u {print $2; exit}')"
    echo ""
    echo -e "${CYAN}${BOLD}▼ 官方客户端订阅地址 (Subscription URL)：${NC}"
    echo -e "  https://${first_u}:${first_p}@${SNI_HOST}$([[ "$PORT" != "443" ]] && echo ":${PORT}")${SUB_PATH}"
  fi

  echo ""
  echo -e "${YELLOW}${BOLD}⚠ 重要提醒：${NC}"
  echo -e "  1. ${BOLD}云服务器安全组/防火墙${NC}：请务必在云控制台放行入站 ${BOLD}TCP ${PORT}${NC}$([[ "$ENABLE_H3" == "true" ]] && echo " 与 ${BOLD}UDP ${PORT}${NC}")。"
  if [[ "$CERT_MODE" == "letsencrypt" ]]; then
    echo -e "  2. ${BOLD}证书自动续签${NC}：请保持入站 ${BOLD}TCP 80${NC} 可访问以便 Certbot 自动续签 Let's Encrypt 证书。"
  fi
  echo -e "  3. ${BOLD}Surge 版本要求${NC}：需 Surge Mac 6.4.4+ 或 Surge iOS 最新版；TrustTunnel 在 Surge 中暂不支持 UDP Relay，建议在 [General] 中设置 ${DIM}udp-policy-not-supported-behaviour = DIRECT${NC}。"
  echo -e "  4. ${BOLD}日常管理${NC}：以后在 VPS 终端随时输入 ${GREEN}${BOLD}tt${NC} 即可打开管理菜单。"
  echo ""
}

# ------------------------------- 部署流程：极速一键 & 分步向导 -----------------
deploy_core() {
  local username="$1"
  local password="$2"
  local do_bbr="$3"

  echo ""
  hr
  info "开始执行 TrustTunnel 部署..."
  ensure_base_deps

  # 1. 安装核心二进制
  TT_VERSION="$(fetch_latest_tt_version)"
  install_tt_binary "$TT_VERSION"

  # 2. 准备证书
  case "$CERT_MODE" in
    letsencrypt)
      issue_letsencrypt_cert "$SNI_HOST" "$ARG_EMAIL"
      ;;
    self-signed)
      issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
      ;;
    provided)
      [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || die "证书文件或私钥不存在。"
      openssl x509 -in "$CERT_CHAIN" -noout >/dev/null 2>&1 || die "证书文件格式无效：$CERT_CHAIN"
      CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
      success "已验证自定义证书，SHA-256 指纹：${CERT_FINGERPRINT}"
      ;;
    *)
      die "未知的证书模式：$CERT_MODE"
      ;;
  esac

  # 3. 写入账号与配置
  printf "%s\t%s\n" "$username" "$password" | write_credentials_from_pairs
  generate_configs
  save_meta

  # 4. 启动 systemd 与配置防火墙
  setup_systemd_service
  configure_firewall

  # 5. 网络优化
  if [[ "$do_bbr" == "true" ]]; then
    apply_network_tuning
  fi

  # 6. 注册快捷管理命令 tt
  install_self_shortcut

  # 7. 打印 Surge 配置
  print_surge_summary
}

# 模式一：一键极速傻瓜部署（全自动）
run_quick_deploy() {
  NON_INTERACTIVE=1
  banner
  info "模式：一键极速傻瓜部署（自动检测环境并生成最佳默认配置）"

  local pub_ip
  pub_ip="${ARG_IP:-$(detect_public_ipv4)}"
  [[ -n "$pub_ip" ]] || die "无法自动探测 VPS 公网 IP，请使用 --ip <你的公网IP> 指定。"
  IPV6_AVAILABLE="$(detect_ipv6_available)"

  # 决定证书模式
  if [[ -n "$ARG_CERT_MODE" && "$ARG_CERT_MODE" != "auto" ]]; then
    CERT_MODE="$ARG_CERT_MODE"
  elif [[ -n "$ARG_CERT_CHAIN" && -n "$ARG_CERT_KEY" ]]; then
    CERT_MODE="provided"
  elif [[ -n "$ARG_DOMAIN" ]]; then
    CERT_MODE="letsencrypt"
  else
    CERT_MODE="self-signed"
  fi

  case "$CERT_MODE" in
    letsencrypt)
      [[ -n "$ARG_DOMAIN" ]] || die "Let's Encrypt 模式需要通过 --domain 指定域名。"
      SNI_HOST="$ARG_DOMAIN"
      CONNECT_HOST="$ARG_DOMAIN"
      ;;
    self-signed)
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-www.bing.com}}"
      CONNECT_HOST="$pub_ip"
      ;;
    provided)
      [[ -n "$ARG_CERT_CHAIN" && -n "$ARG_CERT_KEY" ]] || die "provided 模式需同时指定 --cert-chain 与 --cert-key。"
      CERT_CHAIN="$ARG_CERT_CHAIN"
      CERT_KEY="$ARG_CERT_KEY"
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-$pub_ip}}"
      CONNECT_HOST="${ARG_DOMAIN:-$pub_ip}"
      ;;
    *)
      die "不支持的 --cert-mode：$CERT_MODE"
      ;;
  esac

  # 决定监听端口（优先 443，如被占用则自动随机）
  if [[ -n "$ARG_PORT" ]]; then
    if [[ "$ARG_PORT" == "random" ]]; then
      PORT="$(pick_random_port)"
    else
      validate_port "$ARG_PORT" || die "无效端口：$ARG_PORT"
      PORT="$ARG_PORT"
    fi
  else
    if is_port_in_use 443 tcp; then
      PORT="$(pick_random_port)"
      warn "443 端口已被其他服务占用，已自动分配空闲端口：${PORT}"
    else
      PORT="443"
    fi
  fi

  ENABLE_H3="${ARG_H3:-true}"
  AUTH_CODE="${ARG_AUTH_CODE:-404}"
  ENABLE_SUB="${ARG_SUBSCRIPTION:-false}"
  SUB_PATH="${ARG_SUB_PATH:-/subscription}"
  local do_bbr="${ARG_BBR:-true}"
  local user="${ARG_USER:-surge}"
  local pass="${ARG_PASS:-$(gen_random_str 20)}"

  info "自动参数：模式=${CERT_MODE} | 地址=${CONNECT_HOST}:${PORT} | SNI=${SNI_HOST} | H3=${ENABLE_H3} | 用户=${user}"
  deploy_core "$user" "$pass" "$do_bbr"
}

# 模式二：分步骤交互式自定义向导
run_step_by_step_wizard() {
  if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    run_quick_deploy
    return 0
  fi

  banner
  echo -e "${BOLD}欢迎使用 TrustTunnel 分步骤部署向导（每步均有推荐默认值，直接回车即可）${NC}"
  echo ""

  local pub_ip
  pub_ip="${ARG_IP:-$(detect_public_ipv4)}"
  IPV6_AVAILABLE="$(detect_ipv6_available)"
  info "检测到本机公网 IPv4：${pub_ip:-未检测到} | IPv6 可用：${IPV6_AVAILABLE}"
  echo ""

  # ---------- 步骤 1/7：证书模式 ----------
  echo -e "${CYAN}${BOLD}[步骤 1/7] 选择 TLS 证书方案${NC}"
  echo "  1) 零域名自签证书 + SHA-256 指纹钉选（无需域名，30秒部署，Surge 安全防 MITM）[新手推荐]"
  echo "  2) Let's Encrypt 正式域名证书（需要已解析到本机的域名 + 开放 80 端口，自动续签）[进阶推荐]"
  echo "  3) 使用已有证书文件（自备 fullchain.pem 与 privkey.pem）"
  local cert_choice="1"
  [[ -n "$ARG_DOMAIN" ]] && cert_choice="2"
  prompt_read "请选择证书方案 (1/2/3)" "$cert_choice" cert_choice
  case "$cert_choice" in
    1) CERT_MODE="self-signed" ;;
    2) CERT_MODE="letsencrypt" ;;
    3) CERT_MODE="provided" ;;
    *) die "无效选项：$cert_choice" ;;
  esac
  echo ""

  # ---------- 步骤 2/7：域名 / SNI / 地址 ----------
  echo -e "${CYAN}${BOLD}[步骤 2/7] 配置域名 / 伪装 SNI 与连接地址${NC}"
  if [[ "$CERT_MODE" == "letsencrypt" ]]; then
    local dom="${ARG_DOMAIN:-}"
    while [[ -z "$dom" ]]; do
      prompt_read "请输入已解析到本机 VPS 的域名（如 vpn.example.com）" "" dom
    done
    SNI_HOST="$dom"
    CONNECT_HOST="$dom"
    local resolved
    resolved="$(resolve_domain_ips "$dom" || true)"
    if [[ -n "$pub_ip" && -n "$resolved" ]] && ! echo "$resolved" | grep -qx "$pub_ip"; then
      warn "域名 ${dom} 当前解析结果（$(echo "$resolved" | tr '\n' ' ')）与本机 IP（${pub_ip}）不一致！"
      if ! prompt_confirm "确认 DNS 已正确指向本机并继续申请证书？" "n"; then
        die "请先完成域名 A 记录解析后再运行本脚本。"
      fi
    elif [[ -n "$resolved" ]]; then
      success "DNS 解析校验通过：${dom} -> ${pub_ip}"
    fi
    prompt_read "Let's Encrypt 通知邮箱（可留空跳过）" "${ARG_EMAIL:-}" ARG_EMAIL
  elif [[ "$CERT_MODE" == "self-signed" ]]; then
    prompt_read "VPS 公网连接地址（IP 或域名）" "${pub_ip}" CONNECT_HOST
    [[ -n "$CONNECT_HOST" ]] || die "连接地址不能为空。"
    prompt_read "TLS 伪装 SNI 域名（与客户端保持一致即可）" "${ARG_SNI:-www.bing.com}" SNI_HOST
  else
    prompt_read "证书链文件路径 (fullchain.pem)" "${ARG_CERT_CHAIN:-}" CERT_CHAIN
    prompt_read "私钥文件路径 (privkey.pem)" "${ARG_CERT_KEY:-}" CERT_KEY
    [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || die "指定的证书或私钥文件不存在。"
    local cert_cn
    cert_cn="$(openssl x509 -in "$CERT_CHAIN" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' || true)"
    prompt_read "证书对应的域名 (SNI)" "${ARG_SNI:-${cert_cn:-$pub_ip}}" SNI_HOST
    prompt_read "Surge 连接地址（域名或公网 IP）" "${ARG_DOMAIN:-${SNI_HOST}}" CONNECT_HOST
  fi
  echo ""

  # ---------- 步骤 3/7：监听端口 ----------
  echo -e "${CYAN}${BOLD}[步骤 3/7] 配置监听端口${NC}"
  local default_port="${ARG_PORT:-443}"
  if [[ "$default_port" == "443" ]] && is_port_in_use 443 tcp; then
    warn "检测到 443 端口已被占用，建议输入 random 或其他高位端口。"
    default_port="$(pick_random_port)"
  fi
  local input_port=""
  while true; do
    prompt_read "监听端口（推荐 443 伪装度最高，输入 random 随机分配）" "$default_port" input_port
    if [[ "$input_port" == "random" ]]; then
      PORT="$(pick_random_port)"
      info "已随机选择空闲端口：${PORT}"
      break
    elif validate_port "$input_port"; then
      if is_port_in_use "$input_port" tcp; then
        warn "端口 ${input_port} 当前已被其他程序占用，请换一个端口。"
        continue
      fi
      PORT="$input_port"
      break
    else
      warn "请输入 1-65535 之间的合法端口号或 random。"
    fi
  done
  echo ""

  # ---------- 步骤 4/7：传输协议与隐蔽伪装 ----------
  echo -e "${CYAN}${BOLD}[步骤 4/7] 传输协议与反探测策略${NC}"
  echo "  1) HTTP/2 + HTTP/3 (QUIC) 全协议开启（Surge 可自由切换 H2/H3）[推荐]"
  echo "  2) 仅 HTTP/2 (TCP/TLS)（若 VPS 禁 UDP 或仅需 TCP）"
  local proto_choice="1"
  prompt_read "请选择协议模式 (1/2)" "$proto_choice" proto_choice
  if [[ "$proto_choice" == "2" ]]; then
    ENABLE_H3="false"
  else
    ENABLE_H3="true"
  fi

  echo "  认证失败响应码：404（伪装为普通不存在页面，防主动探测）[推荐] | 407（标准代理认证码）"
  local ac="${ARG_AUTH_CODE:-404}"
  prompt_read "认证失败 HTTP 状态码 (404/407/403/405)" "$ac" ac
  case "$ac" in
    404|407|403|405) AUTH_CODE="$ac" ;;
    *) warn "无效状态码，使用默认值 404"; AUTH_CODE="404" ;;
  esac
  echo ""

  # ---------- 步骤 5/7：用户账号 ----------
  echo -e "${CYAN}${BOLD}[步骤 5/7] 配置首个客户端账号${NC}"
  local default_pass="${ARG_PASS:-$(gen_random_str 20)}"
  local user="" pass=""
  prompt_read "用户名" "${ARG_USER:-surge}" user
  prompt_read "密码（默认自动生成 20 位强随机密码）" "$default_pass" pass
  [[ -n "$user" && -n "$pass" ]] || die "用户名和密码不能为空。"
  echo ""

  # ---------- 步骤 6/7：官方客户端订阅服务 ----------
  ENABLE_SUB="false"
  SUB_PATH="/subscription"
  if [[ "$CERT_MODE" != "self-signed" ]]; then
    echo -e "${CYAN}${BOLD}[步骤 6/7] 可选：开启官方客户端 HTTPS 订阅地址${NC}"
    echo -e "  ${DIM}提示：Surge 只需粘贴 [Proxy] 节点行，无需订阅端点；若同时使用官方 TrustTunnel App 可开启。${NC}"
    if prompt_confirm "是否开启 [subscription] 官方订阅端点？" "n"; then
      ENABLE_SUB="true"
      prompt_read "订阅路径（以 / 开头）" "/subscription-$(gen_random_str 8)" SUB_PATH
      [[ "$SUB_PATH" != /* ]] && SUB_PATH="/${SUB_PATH}"
    fi
    echo ""
  else
    info "[步骤 6/7] 零域名自签模式已自动跳过官方订阅端点配置。"
    echo ""
  fi

  # ---------- 步骤 7/7：网络优化 ----------
  echo -e "${CYAN}${BOLD}[步骤 7/7] 网络栈性能优化${NC}"
  local do_bbr="false"
  if prompt_confirm "是否开启 BBR 拥塞控制并调大 QUIC UDP 缓冲区？（推荐）" "y"; then
    do_bbr="true"
  fi

  # ---------- 摘要确认 ----------
  echo ""
  hr
  echo -e "${BOLD}部署配置摘要：${NC}"
  echo "  证书模式     : ${CERT_MODE}"
  echo "  连接地址     : ${CONNECT_HOST}:${PORT}"
  echo "  TLS SNI      : ${SNI_HOST}"
  echo "  HTTP/3 QUIC  : ${ENABLE_H3}"
  echo "  伪装状态码   : ${AUTH_CODE}"
  echo "  首个账号     : ${user} / ${pass}"
  echo "  官方订阅     : ${ENABLE_SUB}"
  echo "  BBR + UDP优化: ${do_bbr}"
  hr

  if ! prompt_confirm "确认以上配置并立即开始部署？" "y"; then
    info "已取消部署。"
    exit 0
  fi

  deploy_core "$user" "$pass" "$do_bbr"
}

# ------------------------------- 日常管理功能 ---------------------------------
show_status() {
  banner
  if [[ ! -x "$BIN_PATH" ]]; then
    warn "当前尚未安装 TrustTunnel。"
    return 0
  fi

  local ver active_state
  ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    active_state="${GREEN}运行中 (active)${NC}"
  else
    active_state="${RED}未运行 (inactive)${NC}"
  fi

  echo -e "  运行状态 : ${active_state}"
  echo -e "  核心版本 : ${CYAN}${ver}${NC}"
  if load_meta; then
    echo -e "  监听端口 : ${CYAN}${PORT}${NC} (TCP$([[ "$ENABLE_H3" == "true" ]] && echo " + UDP/QUIC"))"
    echo -e "  连接地址 : ${CYAN}${CONNECT_HOST}:${PORT}${NC}"
    echo -e "  证书模式 : ${CYAN}${CERT_MODE}${NC} (SNI: ${SNI_HOST})"
    if [[ -f "$CERT_CHAIN" ]]; then
      echo -e "  证书到期 : $(get_cert_expiry "$CERT_CHAIN" || echo 未知)"
      echo -e "  SHA-256  : ${DIM}$(get_cert_sha256 "$CERT_CHAIN" || echo 未知)${NC}"
    fi
  fi

  local user_count
  user_count="$(list_credentials | wc -l | tr -d ' ')"
  echo -e "  用户数量 : ${user_count}"
  echo ""
  echo -e "${BOLD}端口监听检查：${NC}"
  ss -tulnp 2>/dev/null | grep -E "trusttunnel_end|:${PORT:-443} " || echo "  (未检测到监听套接字)"
  echo ""
}

manage_users_menu() {
  load_meta || die "请先部署 TrustTunnel。"
  while true; do
    echo ""
    hr
    echo -e "${BOLD}多用户管理${NC}"
    echo "  当前用户列表："
    local idx=0
    while IFS=$'\t' read -r u p; do
      [[ -z "$u" ]] && continue
      idx=$((idx + 1))
      echo -e "    ${idx}. ${CYAN}${u}${NC}  ${DIM}(密码: ${p})${NC}"
    done < <(list_credentials)
    echo ""
    echo "  1) 添加新用户（并输出专属 Surge 配置）"
    echo "  2) 删除用户"
    echo "  3) 重置用户密码"
    echo "  4) 查看所有用户的 Surge 配置"
    echo "  0) 返回上一级"
    local ch=""
    prompt_read "请选择操作" "0" ch
    case "$ch" in
      1)
        local nu="" np=""
        prompt_read "新用户名" "user$((idx + 1))" nu
        [[ -z "$nu" ]] && { warn "用户名不能为空"; continue; }
        if list_credentials | awk -F'\t' -v u="$nu" '$1==u {found=1} END {exit !found}'; then
          warn "用户 ${nu} 已存在！"
          continue
        fi
        prompt_read "新密码（回车自动生成强密码）" "$(gen_random_str 20)" np
        {
          list_credentials
          printf "%s\t%s\n" "$nu" "$np"
        } | write_credentials_from_pairs
        systemctl restart "$SERVICE_NAME"
        success "用户 ${nu} 已添加并重启生效！"
        print_surge_summary "$nu"
        ;;
      2)
        if [[ "$idx" -le 1 ]]; then
          warn "至少需要保留一个用户，无法删除最后一个用户。"
          continue
        fi
        local du=""
        prompt_read "请输入要删除的用户名" "" du
        [[ -z "$du" ]] && continue
        if ! list_credentials | awk -F'\t' -v u="$du" '$1==u {found=1} END {exit !found}'; then
          warn "未找到用户：${du}"
          continue
        fi
        list_credentials | awk -F'\t' -v u="$du" '$1!=u {print}' | write_credentials_from_pairs
        systemctl restart "$SERVICE_NAME"
        success "用户 ${du} 已删除并重启生效。"
        ;;
      3)
        local ru="" rp=""
        prompt_read "请输入要重置密码的用户名" "" ru
        [[ -z "$ru" ]] && continue
        if ! list_credentials | awk -F'\t' -v u="$ru" '$1==u {found=1} END {exit !found}'; then
          warn "未找到用户：${ru}"
          continue
        fi
        prompt_read "新密码（回车自动生成强密码）" "$(gen_random_str 20)" rp
        list_credentials | awk -F'\t' -v u="$ru" -v p="$rp" 'BEGIN{OFS="\t"} $1==u{$2=p} {print}' | write_credentials_from_pairs
        systemctl restart "$SERVICE_NAME"
        success "用户 ${ru} 密码已更新并重启生效！"
        print_surge_summary "$ru"
        ;;
      4)
        print_surge_summary
        ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

manage_cert_menu() {
  load_meta || die "请先部署 TrustTunnel。"
  while true; do
    echo ""
    hr
    echo -e "${BOLD}证书管理${NC}"
    echo "  当前模式 : ${CERT_MODE}"
    echo "  证书路径 : ${CERT_CHAIN}"
    echo "  到期时间 : $(get_cert_expiry "$CERT_CHAIN" 2>/dev/null || echo 未知)"
    echo "  SHA-256  : $(get_cert_sha256 "$CERT_CHAIN" 2>/dev/null || echo 未知)"
    echo ""
    echo "  1) 手动测试/执行 Let's Encrypt 续签并热重载"
    echo "  2) 重新生成自签证书（同时刷新 SHA-256 指纹并热重载）"
    echo "  3) 从自签切换为 Let's Encrypt 正式域名证书"
    echo "  0) 返回上一级"
    local ch=""
    prompt_read "请选择操作" "0" ch
    case "$ch" in
      1)
        if ! command -v certbot >/dev/null 2>&1; then
          warn "未安装 certbot。"
          continue
        fi
        certbot renew && (systemctl reload "$SERVICE_NAME" || systemctl restart "$SERVICE_NAME")
        CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN" || true)"
        save_meta
        success "证书续签与热重载已完成。"
        ;;
      2)
        local new_sni=""
        prompt_read "自签证书 SNI 域名" "$SNI_HOST" new_sni
        CERT_MODE="self-signed"
        SNI_HOST="$new_sni"
        issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
        generate_configs
        save_meta
        systemctl reload "$SERVICE_NAME" 2>/dev/null || systemctl restart "$SERVICE_NAME"
        success "自签证书已重新生成并生效！注意：Surge 中的指纹已变化，请更新配置："
        print_surge_summary
        ;;
      3)
        local new_dom="" new_email=""
        prompt_read "请输入已解析到本机的域名" "" new_dom
        [[ -z "$new_dom" ]] && continue
        prompt_read "Let's Encrypt 通知邮箱（可留空）" "" new_email
        CERT_MODE="letsencrypt"
        SNI_HOST="$new_dom"
        CONNECT_HOST="$new_dom"
        issue_letsencrypt_cert "$new_dom" "$new_email"
        generate_configs
        save_meta
        systemctl restart "$SERVICE_NAME"
        success "已切换为 Let's Encrypt 正式域名证书！"
        print_surge_summary
        ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

manage_service_menu() {
  while true; do
    echo ""
    hr
    echo -e "${BOLD}服务运行管理${NC}"
    echo "  1) 查看运行状态与端口监听"
    echo "  2) 启动服务"
    echo "  3) 停止服务"
    echo "  4) 重启服务"
    echo "  5) 无感热重载证书/配置 (SIGHUP)"
    echo "  6) 查看实时日志（按 Ctrl+C 退出日志）"
    echo "  0) 返回上一级"
    local ch=""
    prompt_read "请选择操作" "0" ch
    case "$ch" in
      1) show_status ;;
      2) systemctl start "$SERVICE_NAME" && success "服务已启动" ;;
      3) systemctl stop "$SERVICE_NAME" && success "服务已停止" ;;
      4) systemctl restart "$SERVICE_NAME" && success "服务已重启" ;;
      5) systemctl reload "$SERVICE_NAME" && success "已发送 SIGHUP 热重载" ;;
      6) journalctl -u "$SERVICE_NAME" -n 50 -f || true ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

update_trusttunnel() {
  [[ -x "$BIN_PATH" ]] || die "尚未安装 TrustTunnel，请先执行部署。"
  local cur_ver new_ver
  cur_ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  new_ver="$(fetch_latest_tt_version)"
  info "当前版本：${cur_ver} | 目标版本：${new_ver}"

  install_tt_binary "$new_ver"
  if load_meta; then
    TT_VERSION="$new_ver"
    save_meta
  fi
  systemctl start "$SERVICE_NAME"
  sleep 1
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    success "TrustTunnel 已升级至 ${new_ver} 并正常运行！"
  else
    err "升级后服务启动失败，请检查日志：journalctl -u ${SERVICE_NAME} -n 30"
  fi
}

uninstall_trusttunnel() {
  warn "即将卸载 TrustTunnel 服务、二进制文件与配置目录（${INSTALL_DIR}）！"
  if ! prompt_confirm "确定要彻底卸载 TrustTunnel 吗？" "n"; then
    info "已取消卸载。"
    return 0
  fi

  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" 2>/dev/null || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload 2>/dev/null || true
  rm -f "$CERTBOT_HOOK" /usr/local/bin/tt /usr/local/bin/trusttunnel-ctl
  rm -rf "$INSTALL_DIR"
  success "TrustTunnel 已彻底卸载完成。（若使用了 Let's Encrypt，/etc/letsencrypt 下证书已保留）"
}

# ------------------------------- 交互主菜单 -----------------------------------
show_main_menu() {
  while true; do
    banner
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      echo -e "  当前状态：${GREEN}● 运行中${NC}$(load_meta 2>/dev/null && echo "  (${CONNECT_HOST}:${PORT} | ${CERT_MODE})")"
    elif [[ -x "$BIN_PATH" ]]; then
      echo -e "  当前状态：${YELLOW}● 已安装但未运行${NC}"
    else
      echo -e "  当前状态：${DIM}○ 未安装${NC}"
    fi
    hr
    echo "  1) 🚀 一键极速傻瓜部署（全自动，零域名也能 30 秒开箱即用）"
    echo "  2) 🧭 分步骤自定义部署向导（支持 Let's Encrypt 域名 / 自定义端口 / 进阶选项）"
    echo "  3) 📋 查看 Surge 节点配置 / 完整 .conf / 官方导入链接"
    echo "  4) 👥 多用户管理（添加 / 删除 / 重置密码）"
    echo "  5) 🔐 证书管理（续签 / 指纹查看 / 切换域名证书）"
    echo "  6) ⚙️  服务管理（状态 / 启停 / 重启 / 热重载 / 实时日志）"
    echo "  7) ⚡ 一键网络优化（开启 BBR + 调大 QUIC UDP 缓冲区）"
    echo "  8) 🔄 更新 TrustTunnel 官方核心至最新版"
    echo "  9) 🗑️  彻底卸载 TrustTunnel"
    echo "  0) 退出"
    hr
    local choice=""
    prompt_read "请输入选项编号" "1" choice
    case "$choice" in
      1) run_quick_deploy; NON_INTERACTIVE=0 ;;
      2) run_step_by_step_wizard ;;
      3) print_surge_summary ;;
      4) manage_users_menu ;;
      5) manage_cert_menu ;;
      6) manage_service_menu ;;
      7) apply_network_tuning ;;
      8) update_trusttunnel ;;
      9) uninstall_trusttunnel ;;
      0) exit 0 ;;
      *) warn "无效选项：$choice" ;;
    esac
    echo ""
    if [[ -r /dev/tty ]]; then
      printf "%b按回车键返回主菜单...%b" "$DIM" "$NC" >&2
      read -r _ </dev/tty || true
    fi
  done
}

# ------------------------------- 命令行参数解析 -------------------------------
usage() {
  cat <<EOF
TrustTunnel 一键部署与管理脚本 v${SCRIPT_VERSION}

用法:
  bash install.sh [子命令] [选项]

子命令:
  menu        打开中文交互主菜单（默认）
  quick       一键极速傻瓜部署（零交互，自动生成配置并输出 Surge 节点）
  install     分步骤自定义部署向导（配合 --yes 可全自动非交互部署）
  surge       查看当前 Surge 节点配置、完整 .conf 路径与官方导入链接
  status      查看服务状态、端口监听与证书有效期
  users       进入多用户管理
  cert        进入证书管理
  bbr         一键应用 BBR + QUIC UDP 缓冲区优化
  update      更新 TrustTunnel 官方核心至最新版本
  uninstall   彻底卸载 TrustTunnel

常用部署选项:
  --domain <域名>         指定绑定域名（配合 quick/install 将自动申请 Let's Encrypt 证书）
  --sni <SNI>             自定义 TLS SNI（零域名自签模式默认 www.bing.com）
  --ip <公网IP>           手动指定 VPS 公网连接 IP
  --port <端口|random>    指定监听端口（默认 443，填 random 随机分配空闲端口）
  --cert-mode <模式>      auto | letsencrypt | self-signed | provided
  --cert-chain <路径>     provided 模式下的证书链路径 (fullchain.pem)
  --cert-key <路径>       provided 模式下的私钥路径 (privkey.pem)
  --email <邮箱>          Let's Encrypt 通知邮箱（可选）
  --user <用户名>         首个客户端用户名（默认 surge）
  --pass <密码>           首个客户端密码（默认自动生成 20 位强随机密码）
  --h3 / --no-h3          开启（默认）或关闭 HTTP/3 (QUIC)
  --auth-code <状态码>    认证失败 HTTP 响应码：404(默认) | 407 | 403 | 405
  --subscription          开启官方客户端 [subscription] 订阅端点
  --bbr / --no-bbr        部署时是否开启 BBR + UDP 优化（quick 默认开启）
  --version <vX.Y.Z>      指定安装的 TrustTunnel 核心版本（默认最新）
  --yes, -y               非交互全自动执行
  --help, -h              显示此帮助信息

快捷示例:
  # 1. 零域名一键傻瓜部署（30 秒输出 Surge 配置）
  bash <(curl -fsSL ${REPO_RAW_URL}) quick

  # 2. 有域名一键部署（自动申请并续签 Let's Encrypt 正式证书）
  bash <(curl -fsSL ${REPO_RAW_URL}) quick --domain vpn.example.com --email you@example.com

  # 3. 打开交互菜单 / 分步骤向导
  bash <(curl -fsSL ${REPO_RAW_URL})
EOF
}

parse_args() {
  if [[ $# -gt 0 ]]; then
    case "$1" in
      menu|quick|install|surge|status|users|user|cert|bbr|update|uninstall)
        SUBCMD="$1"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
    esac
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes|-y)         NON_INTERACTIVE=1; shift ;;
      --h3)             ARG_H3="true"; shift ;;
      --no-h3)          ARG_H3="false"; shift ;;
      --subscription)   ARG_SUBSCRIPTION="true"; shift ;;
      --bbr)            ARG_BBR="true"; shift ;;
      --no-bbr)         ARG_BBR="false"; shift ;;
      -h|--help)        usage; exit 0 ;;
      --domain|--sni|--ip|--port|--cert-mode|--cert-chain|--cert-key|--email|--user|--pass|--auth-code|--sub-path|--version)
        [[ $# -ge 2 ]] || die "选项 $1 缺少参数值（使用 --help 查看用法）"
        case "$1" in
          --domain)     ARG_DOMAIN="$2" ;;
          --sni)        ARG_SNI="$2" ;;
          --ip)         ARG_IP="$2" ;;
          --port)       ARG_PORT="$2" ;;
          --cert-mode)  ARG_CERT_MODE="$2" ;;
          --cert-chain) ARG_CERT_CHAIN="$2" ;;
          --cert-key)   ARG_CERT_KEY="$2" ;;
          --email)      ARG_EMAIL="$2" ;;
          --user)       ARG_USER="$2" ;;
          --pass)       ARG_PASS="$2" ;;
          --auth-code)  ARG_AUTH_CODE="$2" ;;
          --sub-path)   ARG_SUB_PATH="$2" ;;
          --version)    ARG_VERSION="$2" ;;
        esac
        shift 2
        ;;
      *)                die "未知参数：$1（使用 --help 查看用法）" ;;
    esac
  done
}

main() {
  parse_args "$@"
  require_root
  check_system

  case "${SUBCMD:-menu}" in
    quick)      run_quick_deploy ;;
    install)    run_step_by_step_wizard ;;
    surge)      print_surge_summary ;;
    status)     show_status ;;
    users|user) manage_users_menu ;;
    cert)       manage_cert_menu ;;
    bbr)        apply_network_tuning ;;
    update)     update_trusttunnel ;;
    uninstall)  uninstall_trusttunnel ;;
    menu)
      if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
        run_quick_deploy
      else
        show_main_menu
      fi
      ;;
  esac
}

main "$@"
