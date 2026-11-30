#!/usr/bin/env bash
# TrustTunnel VPS 一键部署与管理脚本
# https://github.com/forbluehourlight/TrustTunnel

set -euo pipefail

# ------------------------------- 全局常量 -------------------------------------
SCRIPT_VERSION="2.1.0"
REPO_RAW_URL="https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh"
UPSTREAM_REPO="TrustTunnel/TrustTunnel"
FALLBACK_TT_VERSION="v1.3.1"
DEFAULT_SELFSIGNED_SNI="edge.fast-gateway.net"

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

if [[ -t 1 ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  CYAN='\033[0;36m'
  BOLD='\033[1m'
  DIM='\033[2m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' NC=''
fi

SUBCMD=""
NON_INTERACTIVE=0
IN_MENU=0
ARG_CERT_MODE=""
ARG_DOMAIN=""
ARG_SNI=""
ARG_IP=""
ARG_PORT=""
ARG_EMAIL=""
ARG_CERT_CHAIN=""
ARG_CERT_KEY=""
ARG_USER=""
ARG_PASS=""
ARG_PROTO=""
ARG_H3=""
ARG_AUTH_CODE=""
ARG_SUBSCRIPTION=""
ARG_SUB_PATH=""
ARG_BBR=""
ARG_VERSION=""

TMP_DIRS=()

# ------------------------------- 基础工具 -------------------------------------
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
err()     { echo -e "${RED}[ERR]${NC} $*" >&2; }
die()     { err "$*"; exit 1; }
hr()      { echo -e "${DIM}--------------------------------------------------${NC}"; }

# 菜单模式返回 1 不退出进程，CLI 模式直接退出
fail_or_return() {
  err "$*"
  if [[ "$IN_MENU" -eq 1 ]]; then
    return 1
  fi
  exit 1
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请以 root 权限运行"
}

check_system() {
  [[ "$(uname -s)" == "Linux" ]] || die "仅支持 Linux 系统"
  command -v systemctl >/dev/null 2>&1 || die "缺少 systemd"
  case "$(uname -m)" in
    x86_64|amd64)  SYS_ARCH="x86_64" ;;
    aarch64|arm64) SYS_ARCH="aarch64" ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
}

detect_pkg_mgr() {
  if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
  elif command -v pacman >/dev/null 2>&1; then PKG_MGR="pacman"
  elif command -v zypper >/dev/null 2>&1; then PKG_MGR="zypper"
  else PKG_MGR=""
  fi
}

pkg_install() {
  detect_pkg_mgr
  [[ $# -eq 0 ]] && return 0
  case "$PKG_MGR" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq >/dev/null 2>&1 || true
      apt-get install -y -qq "$@" >/dev/null
      ;;
    dnf)    dnf install -y -q "$@" >/dev/null ;;
    yum)    yum install -y -q "$@" >/dev/null ;;
    pacman) pacman -Sy --noconfirm --needed "$@" >/dev/null ;;
    zypper) zypper --non-interactive install -y "$@" >/dev/null ;;
    *)      die "未知包管理器，请手动安装: $*" ;;
  esac
}

ensure_base_deps() {
  local need=()
  command -v curl >/dev/null 2>&1 || need+=("curl")
  command -v tar >/dev/null 2>&1 || need+=("tar")
  command -v openssl >/dev/null 2>&1 || need+=("openssl")
  if [[ ${#need[@]} -gt 0 ]]; then
    info "安装依赖: ${need[*]}"
    pkg_install "${need[@]}"
  fi
  command -v qrencode >/dev/null 2>&1 || pkg_install qrencode >/dev/null 2>&1 || true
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
  [[ -z "$input" ]] && input="$default_val"
  printf -v "$out_var" '%s' "$input"
}

prompt_confirm() {
  local prompt="$1"
  local default_yn="${2:-y}"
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
  [[ "$ans" =~ ^[yY](es|ES)?$ ]]
}

gen_random_str() {
  local len="${1:-20}"
  openssl rand -base64 "$((len * 2))" 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$len"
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
  local proto="${2:-all}"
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
  out="$(echo "$out" | grep -v "trusttunnel_end" || true)"
  [[ -n "$out" ]]
}

is_port_listening_tt() {
  local port="$1"
  local proto="$2" # tcp | udp
  local out=""
  if command -v ss >/dev/null 2>&1; then
    if [[ "$proto" == "tcp" ]]; then
      out="$(ss -tlnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')"
    else
      out="$(ss -ulnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')"
    fi
  elif command -v netstat >/dev/null 2>&1; then
    if [[ "$proto" == "tcp" ]]; then
      out="$(netstat -tlnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')"
    else
      out="$(netstat -ulnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {print}')"
    fi
  fi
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
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

validate_username() {
  [[ "$1" =~ ^[A-Za-z0-9._-]{1,64}$ ]]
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
    | sed 's/.*=//;s/://g' | tr '[:upper:]' '[:lower:]'
}

get_cert_expiry() {
  local cert_file="$1"
  [[ -f "$cert_file" ]] || return 1
  openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'
}

get_cert_validity_days() {
  local cert_file="$1"
  [[ -f "$cert_file" ]] || return 1
  local s_str e_str s_ts e_ts
  s_str="$(openssl x509 -in "$cert_file" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')"
  e_str="$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
  s_ts="$(date -d "$s_str" +%s 2>/dev/null || echo 0)"
  e_ts="$(date -d "$e_str" +%s 2>/dev/null || echo 0)"
  if [[ "$s_ts" -gt 0 && "$e_ts" -gt "$s_ts" ]]; then
    echo $(( (e_ts - s_ts) / 86400 ))
  else
    echo 0
  fi
}

# ------------------------------- 元数据与凭据 ---------------------------------
save_meta() {
  mkdir -p "$INSTALL_DIR"
  cat > "$META_ENV" <<EOF
CERT_MODE="${CERT_MODE}"
CONNECT_HOST="${CONNECT_HOST}"
SNI_HOST="${SNI_HOST}"
PORT="${PORT}"
PROTO_MODE="${PROTO_MODE}"
ENABLE_H2="${ENABLE_H2}"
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
  [[ -f "$META_ENV" ]] || return 1
  # shellcheck disable=SC1090
  source "$META_ENV"
  ENABLE_H2="${ENABLE_H2:-true}"
  ENABLE_H3="${ENABLE_H3:-true}"
  IPV6_AVAILABLE="${IPV6_AVAILABLE:-false}"
  ENABLE_SUB="${ENABLE_SUB:-false}"
  SUB_PATH="${SUB_PATH:-/subscription}"
  AUTH_CODE="${AUTH_CODE:-404}"
  if [[ -z "${PROTO_MODE:-}" ]]; then
    if [[ "$ENABLE_H2" == "true" && "$ENABLE_H3" == "true" ]]; then
      PROTO_MODE="dual"
    elif [[ "$ENABLE_H3" == "true" ]]; then
      PROTO_MODE="h3"
    else
      PROTO_MODE="h2"
    fi
  fi
  return 0
}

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
    echo "# TrustTunnel client credentials"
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

resolve_proto_flags() {
  case "$1" in
    dual|both|h2+h3) PROTO_MODE="dual"; ENABLE_H2="true";  ENABLE_H3="true" ;;
    h2|tcp)          PROTO_MODE="h2";   ENABLE_H2="true";  ENABLE_H3="false" ;;
    h3|quic|udp)     PROTO_MODE="h3";   ENABLE_H2="false"; ENABLE_H3="true" ;;
    *) fail_or_return "无效协议模式: $1，可选 dual / h2 / h3" ;;
  esac
}

# ------------------------------- 核心安装与脚本同步 ---------------------------
fetch_latest_tt_version() {
  if [[ -n "$ARG_VERSION" ]]; then
    local v="$ARG_VERSION"
    [[ "$v" != v* ]] && v="v${v}"
    echo "$v"
    return 0
  fi

  local tag=""
  tag="$(curl -fsSL --max-time 8 "https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"

  if [[ -z "$tag" ]]; then
    tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 8 "https://github.com/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
      | awk -F'/' '{print $NF}' || true)"
  fi

  if [[ -z "$tag" || "$tag" == "latest" ]]; then
    warn "获取最新版失败，回退至 ${FALLBACK_TT_VERSION}"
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
  info "下载 ${pkg_name}"
  if ! curl -fL --progress-bar --max-time 180 "$url" -o "${tmp_dir}/${pkg_name}"; then
    fail_or_return "下载失败: $url" || return 1
  fi

  tar -xzf "${tmp_dir}/${pkg_name}" -C "$tmp_dir"
  found_bin="$(find "$tmp_dir" -type f -name "trusttunnel_endpoint" | head -n 1)"
  [[ -n "$found_bin" ]] || { fail_or_return "压缩包异常: 缺少 trusttunnel_endpoint"; return 1; }

  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && systemctl stop "$SERVICE_NAME" || true
  install -m 755 "$found_bin" "$BIN_PATH"

  local tpl
  tpl="$(find "$tmp_dir" -type f -name "trusttunnel.service.template" | head -n 1 || true)"
  [[ -n "$tpl" ]] && cp -f "$tpl" "${INSTALL_DIR}/trusttunnel.service.template"

  success "已安装核心 $("$BIN_PATH" --version 2>/dev/null || echo "$version")"
}

install_self_shortcut() {
  local force_remote="${1:-false}"
  mkdir -p "$INSTALL_DIR"
  if [[ "$force_remote" != "true" && -f "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != /dev/fd/* && "${BASH_SOURCE[0]}" != /proc/self/fd/* ]]; then
    local src_abs
    src_abs="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    [[ "$src_abs" != "$MANAGER_PATH" ]] && cp -f "$src_abs" "$MANAGER_PATH"
  else
    if curl -fsSL --max-time 15 "$REPO_RAW_URL" -o "${MANAGER_PATH}.tmp" 2>/dev/null; then
      mv -f "${MANAGER_PATH}.tmp" "$MANAGER_PATH"
    else
      rm -f "${MANAGER_PATH}.tmp"
      return 0
    fi
  fi
  chmod 755 "$MANAGER_PATH"
  ln -sf "$MANAGER_PATH" /usr/local/bin/tt
  ln -sf "$MANAGER_PATH" /usr/local/bin/trusttunnel-ctl
}

# ------------------------------- 证书管理 -------------------------------------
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
prompt             = no
default_md         = sha256
distinguished_name = dn
x509_extensions    = v3_ext

[dn]
CN = ${sni}

[v3_ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = ${san_list}
EOF

  info "生成 390 天 ECDSA 自签证书: ${sni}"
  if ! openssl ecparam -name prime256v1 -param_enc named_curve -genkey -noout -out "$CERT_KEY" 2>/dev/null; then
    openssl genrsa -out "$CERT_KEY" 2048 2>/dev/null
  fi
  openssl req -new -x509 -key "$CERT_KEY" -out "$CERT_CHAIN" \
    -days 390 -config "$cnf_file" -extensions v3_ext 2>/dev/null

  chmod 600 "$CERT_KEY"
  chmod 644 "$CERT_CHAIN"
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "证书已生成，指纹: ${CERT_FINGERPRINT}"
}

install_certbot_if_needed() {
  command -v certbot >/dev/null 2>&1 && return 0
  info "安装 certbot"
  detect_pkg_mgr
  case "$PKG_MGR" in
    apt)    pkg_install certbot ;;
    dnf)    pkg_install certbot || { pkg_install epel-release && pkg_install certbot; } ;;
    yum)    pkg_install epel-release || true; pkg_install certbot ;;
    pacman) pkg_install certbot ;;
    zypper) pkg_install certbot ;;
    *)      fail_or_return "请手动安装 certbot"; return 1 ;;
  esac
  command -v certbot >/dev/null 2>&1 || { fail_or_return "certbot 安装失败"; return 1; }
}

setup_certbot_renewal_hook() {
  mkdir -p "$(dirname "$CERTBOT_HOOK")"
  cat > "$CERTBOT_HOOK" <<EOF
#!/usr/bin/env bash
if systemctl is-active --quiet ${SERVICE_NAME}; then
  systemctl reload ${SERVICE_NAME} || systemctl restart ${SERVICE_NAME}
fi
EOF
  chmod 755 "$CERTBOT_HOOK"

  if systemctl list-unit-files 2>/dev/null | grep -q "^certbot\.timer"; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
  elif systemctl list-unit-files 2>/dev/null | grep -q "^certbot-renew\.timer"; then
    systemctl enable --now certbot-renew.timer >/dev/null 2>&1 || true
  elif command -v crontab >/dev/null 2>&1; then
    (crontab -l 2>/dev/null | grep -v "certbot renew" ; echo "17 3 * * * certbot renew --quiet") | crontab - || true
  fi
}

issue_letsencrypt_cert() {
  local domain="$1"
  local email="${2:-}"

  install_certbot_if_needed || return 1

  if is_port_in_use 80 tcp; then
    warn "TCP 80 已被占用，HTTP-01 验证可能失败"
    if ! prompt_confirm "仍继续申请" "n"; then
      return 1
    fi
  fi

  open_firewall_port 80 tcp || true

  local cb_args=(certonly --standalone --non-interactive --agree-tos --keep-until-expiring -d "$domain")
  if [[ -n "$email" ]]; then
    cb_args+=(--email "$email")
  else
    cb_args+=(--register-unsafely-without-email)
  fi

  info "申请 Let's Encrypt 证书: ${domain}"
  if ! certbot "${cb_args[@]}"; then
    fail_or_return "证书申请失败，请检查域名解析与 TCP 80 放行" || return 1
  fi

  CERT_CHAIN="/etc/letsencrypt/live/${domain}/fullchain.pem"
  CERT_KEY="/etc/letsencrypt/live/${domain}/privkey.pem"
  [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { fail_or_return "证书文件缺失: ${CERT_CHAIN}"; return 1; }

  setup_certbot_renewal_hook
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "证书签发成功，已开启自动续签"
}

# ------------------------------- 内核网络调优 ---------------------------------
apply_network_tuning() {
  local restart_if_running="${1:-false}"
  info "应用内核调优: BBR + fq + 8MB/32MB 缓冲"
  modprobe tcp_bbr >/dev/null 2>&1 || true
  modprobe sch_fq >/dev/null 2>&1 || true

  cat > "$SYSCTL_FILE" <<'EOF'
# TrustTunnel Network Optimization
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_default = 8388608
net.core.wmem_default = 8388608
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.udp_rmem_min = 65536
net.ipv4.udp_wmem_min = 65536
net.core.netdev_max_backlog = 32768
net.core.somaxconn = 8192
net.ipv4.tcp_rmem = 4096 262144 33554432
net.ipv4.tcp_wmem = 4096 262144 33554432
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_window_scaling = 1
EOF

  local line key val applied=0 failed=0
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    key="${line%%=*}"; val="${line#*=}"
    key="${key// /}"; val="${val#"${val%%[![:space:]]*}"}"
    if sysctl -w "${key}=${val}" >/dev/null 2>&1; then
      applied=$((applied + 1))
    else
      failed=$((failed + 1))
    fi
  done < "$SYSCTL_FILE"

  local cc wmem_def
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  if [[ "$failed" -gt 0 ]]; then
    warn "内核调优生效 ${applied} 项、跳过 ${failed} 项 | cc=${cc} wmem=$((wmem_def / 1024))KB"
  else
    success "内核调优完成 | cc=${cc} wmem=$((wmem_def / 1048576))MB"
  fi

  if [[ "$restart_if_running" == "true" ]] && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    if systemctl restart "$SERVICE_NAME"; then
      success "服务已重启，新缓冲已生效"
    else
      err "服务重启失败"
      return 1
    fi
  fi
}

# ------------------------------- 配置文件生成 ---------------------------------
generate_configs() {
  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"

  {
    cat <<EOF
# TrustTunnel Endpoint Config (v${SCRIPT_VERSION})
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

auth_failure_status_code = ${AUTH_CODE}
non_connect_auth_failure_status_code = ${AUTH_CODE}

[listen_protocols]
EOF

    if [[ "$ENABLE_H2" == "true" ]]; then
      cat <<'EOF'

[listen_protocols.http1]
upload_buffer_size = 65536

[listen_protocols.http2]
initial_connection_window_size = 33554432
initial_stream_window_size = 4194304
max_concurrent_streams = 1000
max_frame_size = 65536
header_table_size = 65536
EOF
    fi

    if [[ "$ENABLE_H3" == "true" ]]; then
      cat <<'EOF'

[listen_protocols.quic]
recv_udp_payload_size = 1350
send_udp_payload_size = 1200
initial_max_data = 134217728
initial_max_stream_data_bidi_local = 8388608
initial_max_stream_data_bidi_remote = 8388608
initial_max_stream_data_uni = 2097152
initial_max_streams_bidi = 4096
initial_max_streams_uni = 4096
max_connection_window = 67108864
max_stream_window = 33554432
disable_active_migration = true
enable_early_data = true
message_queue_capacity = 16384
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

  cat > "$HOSTS_TOML" <<EOF
[[main_hosts]]
hostname = "$(toml_escape "$SNI_HOST")"
cert_chain_path = "$(toml_escape "$CERT_CHAIN")"
private_key_path = "$(toml_escape "$CERT_KEY")"
EOF

  if [[ ! -f "$RULES_TOML" ]]; then
    echo "# TrustTunnel filtering rules" > "$RULES_TOML"
  fi

  chmod 600 "$VPN_TOML" "$HOSTS_TOML"
}

# ------------------------------- Systemd 与防火墙 -----------------------------
setup_systemd_service() {
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=TrustTunnel VPN Endpoint
After=network-online.target systemd-sysctl.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${BIN_PATH} ${VPN_TOML} ${HOSTS_TOML}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
TasksMax=infinity

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  if ! systemctl restart "$SERVICE_NAME"; then
    err "服务启动失败:"
    journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2 || true
    return 1
  fi

  sleep 1.8
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    err "服务启动异常:"
    journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2 || true
    return 1
  fi
  success "服务已启动"
}

open_firewall_port() {
  local port="$1"
  local proto="$2"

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
    iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 \
      || iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
  fi
}

configure_firewall() {
  [[ "$ENABLE_H2" == "true" ]] && open_firewall_port "$PORT" tcp
  [[ "$ENABLE_H3" == "true" ]] && open_firewall_port "$PORT" udp
  [[ "$CERT_MODE" == "letsencrypt" ]] && open_firewall_port 80 tcp
}

apply_runtime_changes() {
  generate_configs
  save_meta
  configure_firewall
  generate_full_surge_conf_file
  setup_systemd_service || return 1
}

# ------------------------------- 环境体检 -------------------------------------
run_doctor() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }

  echo ""
  echo -e "${BOLD}环境体检${NC}"
  hr
  local issues=0

  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    success "1. 服务状态: active"
  else
    err "1. 服务状态: 未运行"
    issues=$((issues + 1))
  fi

  if [[ "$ENABLE_H2" == "true" ]]; then
    if is_port_listening_tt "$PORT" tcp; then
      success "2. TCP 监听: ${PORT}"
    else
      err "2. TCP 监听: ${PORT} 未监听"
      issues=$((issues + 1))
    fi
  else
    info "2. TCP 监听: 已关闭"
  fi

  if [[ "$ENABLE_H3" == "true" ]]; then
    if is_port_listening_tt "$PORT" udp; then
      success "3. UDP 监听: ${PORT}"
    else
      err "3. UDP 监听: ${PORT} 未监听"
      issues=$((issues + 1))
    fi
  else
    info "3. UDP 监听: 已关闭"
  fi

  if [[ "$ENABLE_H2" == "true" ]]; then
    local hs_out="" alpn_val="" cmd_prefix=()
    command -v timeout >/dev/null 2>&1 && cmd_prefix=(timeout 5)
    hs_out="$("${cmd_prefix[@]}" openssl s_client -connect "127.0.0.1:${PORT}" -servername "${SNI_HOST}" -alpn h2 </dev/null 2>&1 || true)"
    alpn_val="$(echo "$hs_out" | awk -F': ' '/ALPN protocol:/ {print $2; exit}' | tr -d '\r ')"
    if [[ "$alpn_val" == "h2" ]]; then
      success "4. H2 握手: 通过 (ALPN=h2)"
    else
      err "4. H2 握手: 失败"
      issues=$((issues + 1))
    fi
  else
    info "4. H2 握手: 已跳过"
  fi

  if [[ -f "$CERT_CHAIN" ]]; then
    local days
    days="$(get_cert_validity_days "$CERT_CHAIN" || echo 0)"
    if [[ "$days" -gt 398 ]]; then
      warn "5. 证书检查: 有效期 ${days} 天 > 398 天，建议运行性能调优重签"
      issues=$((issues + 1))
    else
      success "5. 证书检查: 合规 (${days} 天，到期 $(get_cert_expiry "$CERT_CHAIN"))"
    fi
  else
    err "5. 证书检查: 文件不存在"
    issues=$((issues + 1))
  fi

  local cc qdisc wmem_def rmem_def
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  rmem_def="$(sysctl -n net.core.rmem_default 2>/dev/null || echo 0)"
  if [[ "$cc" == "bbr" && "$wmem_def" -ge 4194304 && "$rmem_def" -ge 4194304 ]]; then
    success "6. 内核参数: ${cc}/${qdisc}, UDP缓冲 $((wmem_def/1048576))MB"
  else
    warn "6. 内核参数: ${cc}/${qdisc}, wmem=${wmem_def}B，建议运行性能调优"
    issues=$((issues + 1))
  fi

  hr
  if [[ "$issues" -eq 0 ]]; then
    success "体检通过"
  else
    warn "发现 ${issues} 项异常，可执行 tt tune 修复"
  fi
}

# ------------------------------- 节点配置导出 ---------------------------------
build_surge_proxy_lines() {
  local user="$1"
  local pass="$2"
  local suffix="${3:-}"
  local prefix="TrustTunnel${suffix}"
  local addr="$CONNECT_HOST"
  [[ "$addr" == *:* && "$addr" != \[*\] ]] && addr="[${addr}]"

  local tls_opts=""
  if [[ "$CERT_MODE" == "self-signed" ]]; then
    local fp="${CERT_FINGERPRINT:-$(get_cert_sha256 "$CERT_CHAIN" || true)}"
    tls_opts=", sni=${SNI_HOST}, server-cert-fingerprint-sha256=${fp}"
  else
    [[ "$CONNECT_HOST" != "$SNI_HOST" ]] && tls_opts=", sni=${SNI_HOST}"
  fi

  if [[ "$ENABLE_H2" == "true" ]]; then
    echo "${prefix}-H2 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${tls_opts}, tfo=true"
  fi
  if [[ "$ENABLE_H3" == "true" ]]; then
    echo "${prefix}-H3 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${tls_opts}, h3=true"
  fi
}

build_clash_yaml_lines() {
  local user="$1"
  local pass="$2"
  local skip="false"
  [[ "$CERT_MODE" == "self-signed" ]] && skip="true"

  if [[ "$ENABLE_H2" == "true" ]]; then
    cat <<EOF
  - name: "TrustTunnel-H2-${user}"
    type: trusttunnel
    server: ${CONNECT_HOST}
    port: ${PORT}
    username: "${user}"
    password: "${pass}"
    sni: "${SNI_HOST}"
    quic: false
    skip-cert-verify: ${skip}
EOF
  fi
  if [[ "$ENABLE_H3" == "true" ]]; then
    cat <<EOF
  - name: "TrustTunnel-H3-${user}"
    type: trusttunnel
    server: ${CONNECT_HOST}
    port: ${PORT}
    username: "${user}"
    password: "${pass}"
    sni: "${SNI_HOST}"
    quic: true
    skip-cert-verify: ${skip}
EOF
  fi
}

generate_full_surge_conf_file() {
  local first_user="" first_pass=""
  IFS=$'\t' read -r first_user first_pass < <(list_credentials | head -n 1)
  [[ -z "$first_user" ]] && return 0

  local addr="$CONNECT_HOST"
  [[ "$addr" == *:* && "$addr" != \[*\] ]] && addr="[${addr}]"
  local tls_opts=""
  if [[ "$CERT_MODE" == "self-signed" ]]; then
    local fp="${CERT_FINGERPRINT:-$(get_cert_sha256 "$CERT_CHAIN" || true)}"
    tls_opts=", sni=${SNI_HOST}, server-cert-fingerprint-sha256=${fp}"
  else
    [[ "$CONNECT_HOST" != "$SNI_HOST" ]] && tls_opts=", sni=${SNI_HOST}"
  fi

  local proxy_block="" group_nodes=""
  if [[ "$ENABLE_H2" == "true" ]]; then
    proxy_block="TrustTunnel-H2 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}${tls_opts}, tfo=true"
    group_nodes="TrustTunnel-H2"
  fi
  if [[ "$ENABLE_H3" == "true" ]]; then
    local h3_line="TrustTunnel-H3 = trust-tunnel, ${addr}, ${PORT}, username=${first_user}, password=${first_pass}${tls_opts}, h3=true"
    proxy_block="${proxy_block:+${proxy_block}$'\n'}${h3_line}"
    group_nodes="${group_nodes:+${group_nodes}, }TrustTunnel-H3"
  fi

  cat > "$SURGE_CONF_OUT" <<EOF
# TrustTunnel Surge Config (v${SCRIPT_VERSION})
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
${proxy_block}

[Proxy Group]
Proxy = select, ${group_nodes}, Auto, DIRECT
Auto = url-test, ${group_nodes}, url=http://cp.cloudflare.com/generate_204, interval=600, tolerance=50
AI = select, Proxy, ${group_nodes}, DIRECT
Apple = select, DIRECT, Proxy
Final = select, Proxy, DIRECT

[Rule]
IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
DOMAIN-SUFFIX,openai.com,AI
DOMAIN-SUFFIX,chatgpt.com,AI
DOMAIN-SUFFIX,anthropic.com,AI
DOMAIN-SUFFIX,claude.ai,AI
DOMAIN-SUFFIX,gemini.google.com,AI
DOMAIN-SUFFIX,generativelanguage.googleapis.com,AI
DOMAIN-SUFFIX,github.com,Proxy
DOMAIN-SUFFIX,githubusercontent.com,Proxy
DOMAIN-SUFFIX,google.com,Proxy
DOMAIN-SUFFIX,googleapis.com,Proxy
DOMAIN-SUFFIX,youtube.com,Proxy
DOMAIN-SUFFIX,googlevideo.com,Proxy
DOMAIN-SUFFIX,x.com,Proxy
DOMAIN-SUFFIX,twitter.com,Proxy
DOMAIN-SUFFIX,t.me,Proxy
DOMAIN-SUFFIX,telegram.org,Proxy
DOMAIN-SUFFIX,apple.com,Apple
DOMAIN-SUFFIX,icloud.com,Apple
DOMAIN-SUFFIX,cn,DIRECT
GEOIP,LAN,DIRECT
GEOIP,CN,DIRECT
FINAL,Final,dns-failed
EOF
  chmod 600 "$SURGE_CONF_OUT"
}

export_official_deeplink_info() {
  local user="$1"
  [[ -x "$BIN_PATH" && -f "$VPN_TOML" && -f "$HOSTS_TOML" ]] || return 1
  (cd "$INSTALL_DIR" && "$BIN_PATH" "$VPN_TOML" "$HOSTS_TOML" -c "$user" -a "${CONNECT_HOST}:${PORT}" --name "TrustTunnel-${user}" 2>/dev/null) || true
}

print_surge_summary() {
  local filter_user="${1:-}"
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }
  generate_full_surge_conf_file

  local ports_tip=""
  [[ "$ENABLE_H2" == "true" ]] && ports_tip="TCP ${PORT}"
  [[ "$ENABLE_H3" == "true" ]] && ports_tip="${ports_tip:+${ports_tip}, }UDP ${PORT}"

  echo ""
  hr
  echo -e "${BOLD}节点信息${NC}  ${CYAN}${CONNECT_HOST}:${PORT}${NC} | SNI: ${SNI_HOST} | ${CERT_MODE} | ${PROTO_MODE}"
  hr
  echo -e "${YELLOW}[Surge]${NC}"
  echo "[Proxy]"

  local count=0 first_u="" first_p=""
  while IFS=$'\t' read -r u p; do
    [[ -z "$u" ]] && continue
    [[ -n "$filter_user" && "$u" != "$filter_user" ]] && continue
    count=$((count + 1))
    if [[ -z "$first_u" ]]; then
      first_u="$u"; first_p="$p"
    fi
    local suffix=""
    [[ "$count" -gt 1 || -n "$filter_user" ]] && suffix="-${u}"
    build_surge_proxy_lines "$u" "$p" "$suffix"
  done < <(list_credentials)

  echo -e "${DIM}完整配置: ${SURGE_CONF_OUT}${NC}"

  if [[ -n "$first_u" ]]; then
    local raw_dl="" dl="" qr_url=""
    raw_dl="$(export_official_deeplink_info "$first_u")"
    dl="$(echo "$raw_dl" | grep -E '^tt://' | head -n 1 || true)"
    qr_url="$(echo "$raw_dl" | grep -oE 'https://trusttunnel\.org/qr\.html#tt=[^[:space:]]+' | head -n 1 || true)"

    echo ""
    echo -e "${YELLOW}[Shadowrocket / 官方客户端]${NC}"
    if [[ -n "$dl" ]]; then
      echo "tt:// 链接:"
      echo "$dl"
      if [[ "${#dl}" -le 240 ]] && command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 "$dl" || true
      elif [[ -n "$qr_url" ]]; then
        echo "网页二维码: ${qr_url}"
      fi
    fi
    echo "YAML:"
    echo "proxies:"
    build_clash_yaml_lines "$first_u" "$first_p"
  fi

  if [[ "${ENABLE_SUB:-false}" == "true" && -n "$first_u" ]]; then
    echo ""
    echo -e "${YELLOW}[官方订阅]${NC}"
    echo "https://${first_u}:${first_p}@${SNI_HOST}$([[ "$PORT" != "443" ]] && echo ":${PORT}")${SUB_PATH}"
  fi

  hr
  echo -e "云安全组需放行: ${BOLD}${ports_tip}${NC}$([[ "$CERT_MODE" == "letsencrypt" ]] && echo ", TCP 80") | 管理命令: ${GREEN}tt${NC}"
}

# ------------------------------- 修改运行配置 ---------------------------------
edit_config_menu() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }

  while true; do
    echo ""
    echo -e "${BOLD}修改运行配置${NC}"
    hr
    echo " 1) 监听端口       : ${PORT}"
    echo " 2) 传输协议       : ${PROTO_MODE} (H2=${ENABLE_H2}, H3=${ENABLE_H3})"
    echo " 3) 连接地址       : ${CONNECT_HOST}"
    echo " 4) TLS SNI        : ${SNI_HOST}"
    echo " 5) 认证失败码     : ${AUTH_CODE}"
    echo " 6) IPv6 转发      : ${IPV6_AVAILABLE}"
    echo " 7) 官方订阅端点   : ${ENABLE_SUB} (${SUB_PATH})"
    echo " 8) 查看 vpn.toml / hosts.toml"
    echo " 0) 返回"
    hr
    local ch=""
    prompt_read "选择修改项" "0" ch
    case "$ch" in
      1)
        local np=""
        prompt_read "新端口或 random" "$PORT" np
        if [[ "$np" == "random" ]]; then
          np="$(pick_random_port)"
        fi
        if ! validate_port "$np"; then
          warn "端口无效"
          continue
        fi
        if [[ "$np" != "$PORT" ]] && is_port_in_use "$np" all; then
          warn "端口 ${np} 已被占用"
          continue
        fi
        PORT="$np"
        apply_runtime_changes && success "端口已改为 ${PORT}" && print_surge_summary
        ;;
      2)
        echo "  1) dual (H2+H3)  2) h2  3) h3"
        local pc=""
        prompt_read "选择协议" "1" pc
        case "$pc" in
          1|dual) resolve_proto_flags "dual" ;;
          2|h2)   resolve_proto_flags "h2" ;;
          3|h3)   resolve_proto_flags "h3" ;;
          *) warn "无效选项"; continue ;;
        esac
        apply_runtime_changes && success "协议已改为 ${PROTO_MODE}" && print_surge_summary
        ;;
      3)
        local nh=""
        prompt_read "新连接地址" "$CONNECT_HOST" nh
        [[ -z "$nh" ]] && { warn "地址不能为空"; continue; }
        CONNECT_HOST="$nh"
        apply_runtime_changes && success "连接地址已改为 ${CONNECT_HOST}" && print_surge_summary
        ;;
      4)
        local ns=""
        prompt_read "新 SNI 域名" "$SNI_HOST" ns
        [[ -z "$ns" ]] && { warn "SNI 不能为空"; continue; }
        if [[ "$CERT_MODE" == "self-signed" ]]; then
          SNI_HOST="$ns"
          issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
        elif [[ "$CERT_MODE" == "letsencrypt" ]]; then
          if prompt_confirm "为 ${ns} 申请新 Let's Encrypt 证书" "y"; then
            issue_letsencrypt_cert "$ns" "" || continue
            SNI_HOST="$ns"
            CONNECT_HOST="$ns"
          else
            continue
          fi
        else
          SNI_HOST="$ns"
        fi
        apply_runtime_changes && success "SNI 已改为 ${SNI_HOST}" && print_surge_summary
        ;;
      5)
        local ac=""
        prompt_read "认证失败状态码 (404/407/403/405)" "$AUTH_CODE" ac
        case "$ac" in
          404|407|403|405)
            AUTH_CODE="$ac"
            apply_runtime_changes && success "认证失败码已改为 ${AUTH_CODE}"
            ;;
          *) warn "仅支持 404/407/403/405" ;;
        esac
        ;;
      6)
        if [[ "$IPV6_AVAILABLE" == "true" ]]; then
          IPV6_AVAILABLE="false"
        else
          IPV6_AVAILABLE="true"
        fi
        apply_runtime_changes && success "IPv6 转发已设为 ${IPV6_AVAILABLE}"
        ;;
      7)
        if [[ "$CERT_MODE" == "self-signed" ]]; then
          warn "自签证书模式不支持官方订阅端点"
          continue
        fi
        if [[ "$ENABLE_SUB" == "true" ]]; then
          ENABLE_SUB="false"
        else
          ENABLE_SUB="true"
          local sp=""
          prompt_read "订阅路径" "$SUB_PATH" sp
          [[ "$sp" != /* ]] && sp="/${sp}"
          SUB_PATH="$sp"
        fi
        apply_runtime_changes && success "订阅端点已设为 ${ENABLE_SUB}"
        ;;
      8)
        echo "--- ${VPN_TOML} ---"
        cat "$VPN_TOML" 2>/dev/null || warn "文件不存在"
        echo "--- ${HOSTS_TOML} ---"
        cat "$HOSTS_TOML" 2>/dev/null || warn "文件不存在"
        ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

# ------------------------------- 性能调优升级 ---------------------------------
run_tune_existing() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }
  info "执行无损性能调优升级"

  local cert_reissued=0
  if [[ "$CERT_MODE" == "self-signed" && -f "$CERT_CHAIN" ]]; then
    local days
    days="$(get_cert_validity_days "$CERT_CHAIN" || echo 0)"
    if [[ "$days" -gt 398 ]]; then
      warn "原证书 ${days} 天超 Apple 398 天上限，自动重签 390 天证书"
      [[ "$SNI_HOST" == "www.bing.com" ]] && SNI_HOST="$DEFAULT_SELFSIGNED_SNI"
      issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
      cert_reissued=1
    fi
  fi

  apply_network_tuning false
  apply_runtime_changes || return 1
  install_self_shortcut
  run_doctor
  [[ "$cert_reissued" -eq 1 ]] && warn "证书指纹已更新，请同步到客户端"
  print_surge_summary
}

# ------------------------------- 部署流程 -------------------------------------
deploy_core() {
  local username="$1"
  local password="$2"
  local do_bbr="$3"

  ensure_base_deps
  TT_VERSION="$(fetch_latest_tt_version)"
  install_tt_binary "$TT_VERSION" || return 1

  case "$CERT_MODE" in
    letsencrypt) issue_letsencrypt_cert "$SNI_HOST" "$ARG_EMAIL" || return 1 ;;
    self-signed) issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST" ;;
    provided)
      [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { fail_or_return "证书或私钥不存在"; return 1; }
      openssl x509 -in "$CERT_CHAIN" -noout >/dev/null 2>&1 || { fail_or_return "证书格式无效"; return 1; }
      CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
      ;;
    *) fail_or_return "未知证书模式: $CERT_MODE"; return 1 ;;
  esac

  [[ "$do_bbr" == "true" ]] && apply_network_tuning false
  printf "%s\t%s\n" "$username" "$password" | write_credentials_from_pairs
  apply_runtime_changes || return 1
  install_self_shortcut
  run_doctor
  print_surge_summary
}

run_quick_deploy() {
  local prev_ni="$NON_INTERACTIVE"
  NON_INTERACTIVE=1

  local pub_ip
  pub_ip="${ARG_IP:-$(detect_public_ipv4)}"
  if [[ -z "$pub_ip" ]]; then
    NON_INTERACTIVE="$prev_ni"
    fail_or_return "无法探测公网 IP，请用 --ip 指定"
    return 1
  fi
  IPV6_AVAILABLE="$(detect_ipv6_available)"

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
      [[ -n "$ARG_DOMAIN" ]] || { NON_INTERACTIVE="$prev_ni"; fail_or_return "缺少 --domain"; return 1; }
      SNI_HOST="$ARG_DOMAIN"; CONNECT_HOST="$ARG_DOMAIN"
      ;;
    self-signed)
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-$DEFAULT_SELFSIGNED_SNI}}"
      CONNECT_HOST="$pub_ip"
      ;;
    provided)
      [[ -n "$ARG_CERT_CHAIN" && -n "$ARG_CERT_KEY" ]] || { NON_INTERACTIVE="$prev_ni"; fail_or_return "缺少 --cert-chain 或 --cert-key"; return 1; }
      CERT_CHAIN="$ARG_CERT_CHAIN"; CERT_KEY="$ARG_CERT_KEY"
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-$pub_ip}}"
      CONNECT_HOST="${ARG_DOMAIN:-$pub_ip}"
      ;;
    *) NON_INTERACTIVE="$prev_ni"; fail_or_return "无效 --cert-mode"; return 1 ;;
  esac

  if [[ -n "$ARG_PORT" ]]; then
    if [[ "$ARG_PORT" == "random" ]]; then
      PORT="$(pick_random_port)"
    elif validate_port "$ARG_PORT"; then
      PORT="$ARG_PORT"
    else
      NON_INTERACTIVE="$prev_ni"; fail_or_return "无效端口: $ARG_PORT"; return 1
    fi
  else
    if is_port_in_use 443 tcp; then
      PORT="$(pick_random_port)"
      warn "443 已占用，改用 ${PORT}"
    else
      PORT="443"
    fi
  fi

  if [[ -n "$ARG_PROTO" ]]; then
    resolve_proto_flags "$ARG_PROTO" || { NON_INTERACTIVE="$prev_ni"; return 1; }
  elif [[ "$ARG_H3" == "false" ]]; then
    resolve_proto_flags "h2"
  else
    resolve_proto_flags "dual"
  fi

  AUTH_CODE="${ARG_AUTH_CODE:-404}"
  ENABLE_SUB="${ARG_SUBSCRIPTION:-false}"
  SUB_PATH="${ARG_SUB_PATH:-/subscription}"
  local do_bbr="${ARG_BBR:-true}"
  local user="${ARG_USER:-surge}"
  local pass="${ARG_PASS:-$(gen_random_str 20)}"

  info "一键部署: ${CONNECT_HOST}:${PORT} | ${CERT_MODE} | ${PROTO_MODE}"
  local rc=0
  deploy_core "$user" "$pass" "$do_bbr" || rc=$?
  NON_INTERACTIVE="$prev_ni"
  return "$rc"
}

run_step_by_step_wizard() {
  if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
    run_quick_deploy
    return $?
  fi

  local pub_ip
  pub_ip="${ARG_IP:-$(detect_public_ipv4)}"
  IPV6_AVAILABLE="$(detect_ipv6_available)"
  echo ""
  echo -e "${BOLD}分步部署${NC}  IPv4: ${pub_ip:-未知} | IPv6: ${IPV6_AVAILABLE}"
  hr

  # 1. 证书
  echo "1) Let's Encrypt 域名证书  2) 自签证书  3) 已有证书"
  local cert_choice="2"
  [[ -n "$ARG_DOMAIN" ]] && cert_choice="1"
  prompt_read "1/6 证书模式" "$cert_choice" cert_choice
  case "$cert_choice" in
    1) CERT_MODE="letsencrypt" ;;
    2) CERT_MODE="self-signed" ;;
    3) CERT_MODE="provided" ;;
    *) warn "无效选项"; return 1 ;;
  esac

  # 2. 地址与 SNI
  if [[ "$CERT_MODE" == "letsencrypt" ]]; then
    local dom="${ARG_DOMAIN:-}"
    while [[ -z "$dom" ]]; do
      prompt_read "2/6 绑定域名" "" dom
    done
    SNI_HOST="$dom"; CONNECT_HOST="$dom"
    local resolved
    resolved="$(resolve_domain_ips "$dom" || true)"
    if [[ -n "$pub_ip" && -n "$resolved" ]] && ! echo "$resolved" | grep -qx "$pub_ip"; then
      warn "DNS 解析与本机 IP 不一致"
      prompt_confirm "仍继续" "n" || return 1
    fi
    prompt_read "邮箱(可空)" "${ARG_EMAIL:-}" ARG_EMAIL
  elif [[ "$CERT_MODE" == "self-signed" ]]; then
    prompt_read "2/6 连接地址" "${pub_ip}" CONNECT_HOST
    [[ -n "$CONNECT_HOST" ]] || { warn "地址不能为空"; return 1; }
    prompt_read "TLS SNI" "${ARG_SNI:-$DEFAULT_SELFSIGNED_SNI}" SNI_HOST
  else
    prompt_read "2/6 证书路径" "${ARG_CERT_CHAIN:-}" CERT_CHAIN
    prompt_read "私钥路径" "${ARG_CERT_KEY:-}" CERT_KEY
    [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { warn "文件不存在"; return 1; }
    local cert_cn
    cert_cn="$(openssl x509 -in "$CERT_CHAIN" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' || true)"
    prompt_read "TLS SNI" "${ARG_SNI:-${cert_cn:-$pub_ip}}" SNI_HOST
    prompt_read "连接地址" "${ARG_DOMAIN:-${SNI_HOST}}" CONNECT_HOST
  fi

  # 3. 端口
  local default_port="${ARG_PORT:-443}"
  if [[ "$default_port" == "443" ]] && is_port_in_use 443 tcp; then
    default_port="$(pick_random_port)"
  fi
  local input_port=""
  while true; do
    prompt_read "3/6 监听端口(可填 random)" "$default_port" input_port
    if [[ "$input_port" == "random" ]]; then
      PORT="$(pick_random_port)"; break
    elif validate_port "$input_port"; then
      if is_port_in_use "$input_port" tcp; then
        warn "端口 ${input_port} 已占用"; continue
      fi
      PORT="$input_port"; break
    else
      warn "端口无效"
    fi
  done

  # 4. 协议与伪装
  echo "1) dual(H2+H3)  2) h2  3) h3"
  local pc="1"
  prompt_read "4/6 传输协议" "$pc" pc
  case "$pc" in
    2|h2) resolve_proto_flags "h2" ;;
    3|h3) resolve_proto_flags "h3" ;;
    *)    resolve_proto_flags "dual" ;;
  esac

  local ac="${ARG_AUTH_CODE:-404}"
  prompt_read "认证失败码(404/407)" "$ac" ac
  case "$ac" in
    404|407|403|405) AUTH_CODE="$ac" ;;
    *) AUTH_CODE="404" ;;
  esac

  # 5. 账号
  local user="" pass=""
  while true; do
    prompt_read "5/6 用户名" "${ARG_USER:-surge}" user
    validate_username "$user" && break
    warn "用户名仅允许字母/数字/._-"
  done
  prompt_read "密码" "${ARG_PASS:-$(gen_random_str 20)}" pass
  [[ -n "$pass" ]] || { warn "密码不能为空"; return 1; }

  # 6. 内核优化与订阅
  ENABLE_SUB="false"
  SUB_PATH="/subscription"
  if [[ "$CERT_MODE" != "self-signed" ]] && prompt_confirm "开启官方订阅端点" "n"; then
    ENABLE_SUB="true"
    prompt_read "订阅路径" "/sub-$(gen_random_str 8)" SUB_PATH
    [[ "$SUB_PATH" != /* ]] && SUB_PATH="/${SUB_PATH}"
  fi
  local do_bbr="false"
  prompt_confirm "6/6 开启 BBR 与大缓冲调优" "y" && do_bbr="true"

  hr
  echo "地址: ${CONNECT_HOST}:${PORT} | SNI: ${SNI_HOST} | 协议: ${PROTO_MODE} | 用户: ${user}"
  prompt_confirm "确认部署" "y" || return 0
  deploy_core "$user" "$pass" "$do_bbr"
}

# ------------------------------- 日常管理模块 ---------------------------------
show_status() {
  echo ""
  echo -e "${BOLD}运行状态${NC}"
  hr
  if [[ ! -x "$BIN_PATH" ]]; then
    warn "尚未安装"
    return 0
  fi

  local ver state
  ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    state="${GREEN}active${NC}"
  else
    state="${RED}inactive${NC}"
  fi
  echo -e "状态: ${state} | 版本: ${ver}"
  if load_meta; then
    echo "地址: ${CONNECT_HOST}:${PORT} | 协议: ${PROTO_MODE} | 证书: ${CERT_MODE}"
    echo "SNI : ${SNI_HOST} | 到期: $(get_cert_expiry "$CERT_CHAIN" 2>/dev/null || echo 未知)"
  fi
  local cc wmem_def ucnt
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  ucnt="$(list_credentials | wc -l | tr -d ' ')"
  echo "内核: ${cc} | wmem: $((wmem_def / 1024))KB | 用户数: ${ucnt}"
  hr
  ss -tulnp 2>/dev/null | grep -E "trusttunnel_end|:${PORT:-443}([[:space:]]|$)" || echo "无监听端口"
}

manage_users_menu() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }
  while true; do
    echo ""
    echo -e "${BOLD}用户管理${NC}"
    hr
    local idx=0
    while IFS=$'\t' read -r u p; do
      [[ -z "$u" ]] && continue
      idx=$((idx + 1))
      echo -e "  ${idx}. ${CYAN}${u}${NC}  ${DIM}${p}${NC}"
    done < <(list_credentials)
    hr
    echo " 1) 添加用户  2) 删除用户  3) 重置密码  4) 导出配置  0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    case "$ch" in
      1)
        local nu="" np=""
        prompt_read "用户名" "user$((idx + 1))" nu
        validate_username "$nu" || { warn "用户名仅允许字母/数字/._-"; continue; }
        if list_credentials | awk -F'\t' -v u="$nu" '$1==u {found=1} END {exit !found}'; then
          warn "用户已存在"; continue
        fi
        prompt_read "密码" "$(gen_random_str 20)" np
        [[ -z "$np" ]] && { warn "密码不能为空"; continue; }
        { list_credentials; printf "%s\t%s\n" "$nu" "$np"; } | write_credentials_from_pairs
        generate_full_surge_conf_file
        if systemctl restart "$SERVICE_NAME"; then
          success "已添加 ${nu}"
          print_surge_summary "$nu"
        else
          err "服务重启失败"
        fi
        ;;
      2)
        [[ "$idx" -le 1 ]] && { warn "至少保留 1 个用户"; continue; }
        local du=""
        prompt_read "要删除的用户名" "" du
        [[ -z "$du" ]] && continue
        if ! list_credentials | awk -F'\t' -v u="$du" '$1==u {found=1} END {exit !found}'; then
          warn "用户不存在"; continue
        fi
        list_credentials | awk -F'\t' -v u="$du" '$1!=u {print}' | write_credentials_from_pairs
        generate_full_surge_conf_file
        systemctl restart "$SERVICE_NAME" && success "已删除 ${du}" || err "服务重启失败"
        ;;
      3)
        local ru="" rp=""
        prompt_read "用户名" "" ru
        [[ -z "$ru" ]] && continue
        if ! list_credentials | awk -F'\t' -v u="$ru" '$1==u {found=1} END {exit !found}'; then
          warn "用户不存在"; continue
        fi
        prompt_read "新密码" "$(gen_random_str 20)" rp
        [[ -z "$rp" ]] && { warn "密码不能为空"; continue; }
        list_credentials | awk -F'\t' -v u="$ru" -v p="$rp" 'BEGIN{OFS="\t"} $1==u{$2=p} {print}' | write_credentials_from_pairs
        generate_full_surge_conf_file
        if systemctl restart "$SERVICE_NAME"; then
          success "已重置 ${ru} 密码"
          print_surge_summary "$ru"
        else
          err "服务重启失败"
        fi
        ;;
      4) print_surge_summary ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

manage_cert_menu() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }
  while true; do
    echo ""
    echo -e "${BOLD}证书管理${NC}"
    hr
    echo "模式: ${CERT_MODE} | SNI: ${SNI_HOST}"
    echo "路径: ${CERT_CHAIN}"
    echo "到期: $(get_cert_expiry "$CERT_CHAIN" 2>/dev/null || echo 未知) ($(get_cert_validity_days "$CERT_CHAIN" 2>/dev/null || echo 0) 天)"
    echo "指纹: $(get_cert_sha256 "$CERT_CHAIN" 2>/dev/null || echo 未知)"
    hr
    echo " 1) 续签 Let's Encrypt"
    echo " 2) 重签 390 天自签证书"
    echo " 3) 切换为 Let's Encrypt 域名证书"
    echo " 4) 切换为已有证书文件"
    echo " 0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    case "$ch" in
      1)
        if [[ "$CERT_MODE" != "letsencrypt" ]]; then
          warn "当前非 Let's Encrypt 模式"; continue
        fi
        command -v certbot >/dev/null 2>&1 || { warn "未安装 certbot"; continue; }
        if certbot renew; then
          systemctl reload "$SERVICE_NAME" 2>/dev/null || systemctl restart "$SERVICE_NAME" || true
          CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN" || true)"
          save_meta
          success "续签并重载完成"
        else
          err "续签失败"
        fi
        ;;
      2)
        local ns=""
        prompt_read "自签 SNI" "$SNI_HOST" ns
        [[ -z "$ns" ]] && continue
        CERT_MODE="self-signed"
        ENABLE_SUB="false"
        SNI_HOST="$ns"
        issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
        apply_runtime_changes && print_surge_summary
        ;;
      3)
        local nd="" ne=""
        prompt_read "域名" "" nd
        [[ -z "$nd" ]] && continue
        prompt_read "邮箱(可空)" "" ne
        if issue_letsencrypt_cert "$nd" "$ne"; then
          CERT_MODE="letsencrypt"
          SNI_HOST="$nd"
          CONNECT_HOST="$nd"
          apply_runtime_changes && print_surge_summary
        fi
        ;;
      4)
        local nc="" nk="" ns=""
        prompt_read "证书链路径" "" nc
        prompt_read "私钥路径" "" nk
        [[ -f "$nc" && -f "$nk" ]] || { warn "文件不存在"; continue; }
        openssl x509 -in "$nc" -noout >/dev/null 2>&1 || { warn "证书格式无效"; continue; }
        prompt_read "对应 SNI" "$SNI_HOST" ns
        CERT_MODE="provided"
        CERT_CHAIN="$nc"; CERT_KEY="$nk"; SNI_HOST="$ns"
        CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
        apply_runtime_changes && print_surge_summary
        ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

manage_service_menu() {
  while true; do
    echo ""
    echo -e "${BOLD}服务管理${NC}"
    hr
    echo " 1) 状态  2) 启动  3) 停止  4) 重启  5) 热重载  6) 日志  0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    case "$ch" in
      1) show_status ;;
      2) [[ -f "$SERVICE_FILE" ]] || { warn "服务未安装"; continue; }
         systemctl start "$SERVICE_NAME" && success "已启动" || err "启动失败" ;;
      3) [[ -f "$SERVICE_FILE" ]] || { warn "服务未安装"; continue; }
         systemctl stop "$SERVICE_NAME" && success "已停止" || err "停止失败" ;;
      4) [[ -f "$SERVICE_FILE" ]] || { warn "服务未安装"; continue; }
         systemctl restart "$SERVICE_NAME" && success "已重启" || err "重启失败" ;;
      5) [[ -f "$SERVICE_FILE" ]] || { warn "服务未安装"; continue; }
         systemctl reload "$SERVICE_NAME" && success "已热重载" || err "热重载失败" ;;
      6) [[ -f "$SERVICE_FILE" ]] || { warn "服务未安装"; continue; }
         journalctl -u "$SERVICE_NAME" -n 50 -f || true ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

update_trusttunnel() {
  [[ -x "$BIN_PATH" ]] || { fail_or_return "尚未安装 TrustTunnel"; return 1; }
  local cur_ver new_ver
  cur_ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  new_ver="$(fetch_latest_tt_version)"
  info "当前: ${cur_ver} -> 目标: ${new_ver}"

  install_tt_binary "$new_ver" || return 1
  if load_meta; then
    TT_VERSION="$new_ver"
    save_meta
  fi
  install_self_shortcut true
  if systemctl start "$SERVICE_NAME"; then
    sleep 1
    systemctl is-active --quiet "$SERVICE_NAME" && success "核心与管理脚本已更新至 ${new_ver}" || err "启动异常"
  else
    err "启动失败，请查看日志"
  fi
}

uninstall_trusttunnel() {
  prompt_confirm "确认彻底卸载 TrustTunnel" "n" || return 0
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" 2>/dev/null || true
  rm -f "$SERVICE_FILE" "$CERTBOT_HOOK" "$SYSCTL_FILE" /usr/local/bin/tt /usr/local/bin/trusttunnel-ctl
  systemctl daemon-reload 2>/dev/null || true
  rm -rf "$INSTALL_DIR"
  success "已卸载完成"
  [[ "$IN_MENU" -eq 1 ]] && exit 0
}

# ------------------------------- 交互主菜单 -----------------------------------
show_main_menu() {
  IN_MENU=1
  while true; do
    local status_line="${DIM}未安装${NC}"
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      local extra=""
      extra="$(load_meta 2>/dev/null && echo "${CONNECT_HOST}:${PORT} ${PROTO_MODE}" || true)"
      status_line="${GREEN}运行中${NC} ${extra}"
    elif [[ -x "$BIN_PATH" ]]; then
      status_line="${YELLOW}已停止${NC}"
    fi

    echo ""
    echo -e "${CYAN}${BOLD}TrustTunnel v${SCRIPT_VERSION}${NC}  |  ${status_line}"
    hr
    echo "  1) 一键部署"
    echo "  2) 分步部署"
    echo "  3) 修改配置"
    echo "  4) 查看节点"
    echo "  5) 用户管理"
    echo "  6) 证书管理"
    echo "  7) 服务管理"
    echo "  8) 性能调优"
    echo "  9) 环境体检"
    echo " 10) 更新核心"
    echo " 11) 彻底卸载"
    echo "  0) 退出"
    hr

    local choice=""
    prompt_read "输入编号" "1" choice
    case "$choice" in
      1)  run_quick_deploy || true ;;
      2)  run_step_by_step_wizard || true ;;
      3)  edit_config_menu || true ;;
      4)  print_surge_summary || true ;;
      5)  manage_users_menu || true ;;
      6)  manage_cert_menu || true ;;
      7)  manage_service_menu || true ;;
      8)  run_tune_existing || true ;;
      9)  run_doctor || true ;;
      10) update_trusttunnel || true ;;
      11) uninstall_trusttunnel || true ;;
      0)  exit 0 ;;
      *)  warn "无效选项" ;;
    esac

    if [[ -r /dev/tty ]]; then
      printf "\n%b回车继续...%b" "$DIM" "$NC" >&2
      read -r _ </dev/tty || true
    fi
  done
}

# ------------------------------- CLI 解析 -------------------------------------
usage() {
  cat <<EOF
TrustTunnel 管理脚本 v${SCRIPT_VERSION}

用法: tt [子命令] [选项]

子命令:
  menu        交互菜单
  quick       一键部署
  install     分步部署
  edit        修改运行配置
  surge       查看节点配置
  users       用户管理
  cert        证书管理
  service     服务管理
  tune        无损性能调优
  doctor      环境体检
  status      运行状态
  bbr         内核调优并重启
  update      更新核心与脚本
  uninstall   彻底卸载

部署选项:
  --domain <域名>        绑定域名
  --sni <SNI>            TLS SNI
  --ip <IP>              公网 IP
  --port <端口|random>   监听端口
  --proto <dual|h2|h3>   传输协议
  --cert-mode <模式>     auto|letsencrypt|self-signed|provided
  --cert-chain <路径>    证书链文件
  --cert-key <路径>      私钥文件
  --email <邮箱>         ACME 邮箱
  --user <用户名>        初始用户名
  --pass <密码>          初始密码
  --auth-code <码>       404|407|403|405
  --subscription         开启官方订阅
  --bbr / --no-bbr       内核调优开关
  --version <vX.Y.Z>     指定核心版本
  --yes, -y              非交互执行
EOF
}

parse_args() {
  if [[ $# -gt 0 ]]; then
    case "$1" in
      menu|quick|install|edit|surge|status|users|user|cert|service|tune|doctor|bbr|update|uninstall)
        SUBCMD="$1"; shift ;;
      -h|--help)
        usage; exit 0 ;;
    esac
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes|-y)       NON_INTERACTIVE=1; shift ;;
      --h3)           ARG_H3="true"; shift ;;
      --no-h3)        ARG_H3="false"; shift ;;
      --subscription) ARG_SUBSCRIPTION="true"; shift ;;
      --bbr)          ARG_BBR="true"; shift ;;
      --no-bbr)       ARG_BBR="false"; shift ;;
      -h|--help)      usage; exit 0 ;;
      --domain|--sni|--ip|--port|--proto|--cert-mode|--cert-chain|--cert-key|--email|--user|--pass|--auth-code|--sub-path|--version)
        [[ $# -ge 2 ]] || die "缺少参数值: $1"
        case "$1" in
          --domain)     ARG_DOMAIN="$2" ;;
          --sni)        ARG_SNI="$2" ;;
          --ip)         ARG_IP="$2" ;;
          --port)       ARG_PORT="$2" ;;
          --proto)      ARG_PROTO="$2" ;;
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
      *) die "未知参数: $1" ;;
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
    edit)       edit_config_menu ;;
    surge)      print_surge_summary ;;
    status)     show_status ;;
    users|user) manage_users_menu ;;
    cert)       manage_cert_menu ;;
    service)    manage_service_menu ;;
    tune)       run_tune_existing ;;
    doctor)     run_doctor ;;
    bbr)        apply_network_tuning true ;;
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
