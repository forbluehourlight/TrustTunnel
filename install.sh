#!/usr/bin/env bash
# TrustTunnel VPS 一键部署与管理脚本
# https://github.com/forbluehourlight/TrustTunnel
#
# 架构概览:
#   部署层   quick / install            下载核心、签发证书、内核调优、启动服务
#   配置层   edit / users / cert        在线修改参数，自动重写配置并重启生效
#   运维层   service / update / uninstall 服务启停、日志、升级核心与本脚本
#   性能层   tune / doctor / speedtest / build-bbr2  调优、体检、测速、可选编译 BBR2 H3
#   输出层   surge                      生成 Surge / 小火箭 / Clash / 官方客户端配置

set -euo pipefail

# ------------------------------- 全局常量 -------------------------------------
SCRIPT_VERSION="2.3.0"
REPO_RAW_URL="https://raw.githubusercontent.com/forbluehourlight/TrustTunnel/main/install.sh"
UPSTREAM_REPO="TrustTunnel/TrustTunnel"
FALLBACK_TT_VERSION="v1.3.1"
DEFAULT_SELFSIGNED_SNI="edge.fast-gateway.net"
SPEED_TEST_URL="https://speed.cloudflare.com/__down?bytes=52428800"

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
ARG_IPV6=""
ARG_VERSION=""

# 运行时状态默认值
CERT_MODE="" CONNECT_HOST="" SNI_HOST="" PORT="" PROTO_MODE="fast" ENABLE_H2="true" ENABLE_H3="false"
AUTH_CODE="404" CERT_CHAIN="" CERT_KEY="" CERT_FINGERPRINT="" IPV6_AVAILABLE="false"
ENABLE_SUB="false" SUB_PATH="/subscription" TT_VERSION="" SPEEDTEST_ENABLE="true" SPEEDTEST_PATH=""
BBR2_BUILD="false"

TMP_DIRS=()

# ------------------------------- 基础工具 -------------------------------------
cleanup() {
  local d
  for d in "${TMP_DIRS[@]:-}"; do
    if [[ -n "$d" && -d "$d" ]]; then
      rm -rf "$d"
    fi
  done
  return 0
}
trap cleanup EXIT

make_tmp_dir() {
  local d
  d="$(mktemp -d)"
  TMP_DIRS+=("$d")
  echo "$d"
}

info()    { echo -e "${CYAN}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()     { echo -e "${RED}[ERR ]${NC} $*" >&2; }
die()     { err "$*"; exit 1; }
hr()      { echo -e "${DIM}------------------------------------------------------------${NC}"; }
tip()     { echo -e "${DIM}  $*${NC}"; }
title()   { echo ""; echo -e "${BOLD}$*${NC}"; hr; }

fail_or_return() {
  err "$*"
  if [[ "$IN_MENU" -eq 1 ]]; then
    return 1
  fi
  exit 1
}

with_timeout() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  else
    "$@"
  fi
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请以 root 权限运行，例如: sudo bash install.sh"
}

check_system() {
  [[ "$(uname -s)" == "Linux" ]] || die "仅支持 Linux 系统"
  command -v systemctl >/dev/null 2>&1 || die "缺少 systemd，本脚本需要 systemd 管理服务"
  case "$(uname -m)" in
    x86_64|amd64)  SYS_ARCH="x86_64" ;;
    aarch64|arm64) SYS_ARCH="aarch64" ;;
    *) die "不支持的 CPU 架构: $(uname -m)，官方仅提供 x86_64 与 aarch64" ;;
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
    *)      die "无法识别包管理器，请手动安装: $*" ;;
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
    printf "%b%s %b[默认 %s]%b: " "$BOLD" "$prompt" "$DIM" "$default_val" "$NC" >&2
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
  [[ "$ans" =~ ^[yY]([eE][sS])?$ ]]
}

gen_random_str() {
  local len="${1:-20}"
  openssl rand -base64 "$((len * 2))" 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$len"
}

is_ip_addr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$1" == *:* ]]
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

ipv6_outbound_ok() {
  curl -6 -fsS -o /dev/null --max-time 5 "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null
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

is_port_listening() {
  local port="$1"
  local proto="$2"
  local flag="-tln"
  [[ "$proto" == "udp" ]] && flag="-uln"
  if command -v ss >/dev/null 2>&1; then
    ss "$flag" 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {found=1} END {exit !found}'
  elif command -v netstat >/dev/null 2>&1; then
    netstat "$flag" 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" {found=1} END {exit !found}'
  else
    return 1
  fi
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

fmt_speed() {
  awk -v b="${1:-0}" 'BEGIN { printf "%.2f MB/s (%.0f Mbps)", b/1048576, b*8/1000000 }'
}

cpu_steal_percent() {
  [[ -r /proc/stat ]] || { echo 0; return 0; }
  local a b
  a="$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $9}' /proc/stat)"
  sleep 1
  b="$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $9}' /proc/stat)"
  awk -v a="$a" -v b="$b" 'BEGIN {
    split(a, x, " "); split(b, y, " ");
    t = y[1] - x[1]; s = y[2] - x[2];
    if (t <= 0) { print 0 } else { printf "%.1f", s * 100 / t }
  }'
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
SPEEDTEST_ENABLE="${SPEEDTEST_ENABLE}"
SPEEDTEST_PATH="${SPEEDTEST_PATH}"
BBR2_BUILD="${BBR2_BUILD}"
TT_VERSION="${TT_VERSION}"
EOF
  chmod 600 "$META_ENV"
}

load_meta() {
  [[ -f "$META_ENV" ]] || return 1
  # shellcheck disable=SC1090
  source "$META_ENV"
  ENABLE_H2="${ENABLE_H2:-true}"
  ENABLE_H3="${ENABLE_H3:-false}"
  IPV6_AVAILABLE="${IPV6_AVAILABLE:-false}"
  ENABLE_SUB="${ENABLE_SUB:-false}"
  SUB_PATH="${SUB_PATH:-/subscription}"
  AUTH_CODE="${AUTH_CODE:-404}"
  SPEEDTEST_ENABLE="${SPEEDTEST_ENABLE:-true}"
  SPEEDTEST_PATH="${SPEEDTEST_PATH:-}"
  BBR2_BUILD="${BBR2_BUILD:-false}"
  TT_VERSION="${TT_VERSION:-}"
  if [[ -z "${PROTO_MODE:-}" ]]; then
    if [[ "$ENABLE_H2" == "true" && "$ENABLE_H3" == "true" ]]; then
      PROTO_MODE="dual"
    elif [[ "$ENABLE_H3" == "true" ]]; then
      PROTO_MODE="h3"
    else
      PROTO_MODE="fast"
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

first_credential() {
  list_credentials | head -n 1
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
    fast|h2|tcp|h1+h2)   PROTO_MODE="fast"; ENABLE_H2="true";  ENABLE_H3="false" ;;
    dual|full|both|all)  PROTO_MODE="dual"; ENABLE_H2="true";  ENABLE_H3="true" ;;
    h3|quic|udp)         PROTO_MODE="h3";   ENABLE_H2="false"; ENABLE_H3="true" ;;
    *) fail_or_return "无效协议模式: $1，可选 fast / dual / h3" ;;
  esac
}

proto_label() {
  case "$PROTO_MODE" in
    fast|h2) echo "极速 TCP (H1+H2)" ;;
    dual)    echo "全协议 (H1+H2+H3)" ;;
    h3)      echo "仅 QUIC (H3)" ;;
    *)       echo "$PROTO_MODE" ;;
  esac
}

# ------------------------------- 核心安装与 BBR2 编译 -------------------------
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
    warn "获取最新版本失败，使用内置稳定版 ${FALLBACK_TT_VERSION}" >&2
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
  info "下载官方核心 ${pkg_name}"
  if ! curl -fL --progress-bar --max-time 180 "$url" -o "${tmp_dir}/${pkg_name}"; then
    fail_or_return "下载失败，请检查 VPS 能否访问 GitHub: $url" || return 1
  fi

  tar -xzf "${tmp_dir}/${pkg_name}" -C "$tmp_dir"
  found_bin="$(find "$tmp_dir" -type f -name "trusttunnel_endpoint" | head -n 1)"
  [[ -n "$found_bin" ]] || { fail_or_return "压缩包异常: 缺少 trusttunnel_endpoint"; return 1; }

  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    systemctl stop "$SERVICE_NAME" || true
  fi
  install -m 755 "$found_bin" "$BIN_PATH"
  BBR2_BUILD="false"

  success "核心已安装: $("$BIN_PATH" --version 2>/dev/null || echo "$version")"
}

# 可选进阶功能：源码编译 BBR2 + PMTU 探测版核心，解决官方 H3 在丢包链路下 CUBIC 降速问题
build_bbr2_binary() {
  load_meta || { fail_or_return "请先完成基础部署后再编译 BBR2 核心"; return 1; }
  title "编译 BBR2 增强版核心  将官方 H3 (QUIC) 的 CUBIC 替换为 BBR2 + PMTU 探测"
  tip "官方二进制 QUIC 硬编码 CUBIC，丢包时速度会跌到几十 KB/s"
  tip "编译需要约 2GB 可用内存(含 Swap)与 5~10 分钟，不影响已有账号与证书"

  local mem_mb swap_mb total_mb
  mem_mb="$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  swap_mb="$(awk '/SwapTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  total_mb=$((mem_mb + swap_mb))
  info "检测到内存 ${mem_mb}MB + Swap ${swap_mb}MB = ${total_mb}MB"
  if [[ "$total_mb" -lt 1800 ]]; then
    warn "总内存不足 1.8GB，编译 Rust 极易 OOM 失败，建议先增加 2GB Swap 或直接使用极速 TCP 模式"
    prompt_confirm "仍尝试继续编译" "n" || return 0
  else
    prompt_confirm "开始下载源码并编译 BBR2 增强版核心" "y" || return 0
  fi

  info "安装编译依赖: git / cmake / build-essential / clang"
  detect_pkg_mgr
  case "$PKG_MGR" in
    apt)    pkg_install git cmake build-essential pkg-config clang perl ;;
    dnf)    pkg_install git cmake gcc gcc-c++ make pkgconfig clang perl ;;
    yum)    pkg_install git cmake gcc gcc-c++ make pkgconfig clang perl ;;
    pacman) pkg_install git cmake base-devel clang perl ;;
    *)      fail_or_return "请手动安装 git、cmake、gcc、clang 后重试"; return 1 ;;
  esac

  if ! command -v cargo >/dev/null 2>&1; then
    info "安装 Rust 工具链"
    curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null
    # shellcheck disable=SC1091
    source "${HOME}/.cargo/env"
  fi
  export PATH="${HOME}/.cargo/bin:${PATH}"

  local tmp_dir src_dir quic_rs
  tmp_dir="$(make_tmp_dir)"
  src_dir="${tmp_dir}/TrustTunnel"
  local tag
  tag="$(fetch_latest_tt_version)"

  info "拉取 TrustTunnel ${tag} 源码"
  if ! git clone --depth 1 --branch "$tag" "https://github.com/${UPSTREAM_REPO}.git" "$src_dir" 2>/dev/null; then
    git clone --depth 1 "https://github.com/${UPSTREAM_REPO}.git" "$src_dir"
  fi

  quic_rs="${src_dir}/lib/src/quic_multiplexer.rs"
  [[ -f "$quic_rs" ]] || { fail_or_return "源码结构变更，未找到 quic_multiplexer.rs"; return 1; }

  info "注入 QUIC BBR2 拥塞控制与 PMTU 探测补丁"
  python3 - "$quic_rs" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
anchor = "cfg.set_application_protos(h3::APPLICATION_PROTOCOL)"
if anchor not in s:
    sys.exit("patch anchor not found")
patch = (
    "cfg.set_cc_algorithm(quiche::CongestionControlAlgorithm::BBR2);\n"
    "    cfg.discover_pmtu(true);\n    " + anchor
)
if "CongestionControlAlgorithm::BBR2" not in s:
    s = s.replace(anchor, patch, 1)
    open(p, "w", encoding="utf-8").write(s)
PY

  info "开始编译 release 二进制，请耐心等待..."
  if ! (cd "$src_dir" && cargo build --release --bin trusttunnel_endpoint); then
    fail_or_return "编译失败，可检查内存或网络后重试" || return 1
  fi

  local built_bin="${src_dir}/target/release/trusttunnel_endpoint"
  [[ -x "$built_bin" ]] || { fail_or_return "未生成目标二进制"; return 1; }

  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  cp -f "$BIN_PATH" "${BIN_PATH}.official.bak" 2>/dev/null || true
  install -m 755 "$built_bin" "$BIN_PATH"
  BBR2_BUILD="true"
  TT_VERSION="${tag}-bbr2"
  resolve_proto_flags "dual"
  apply_network_tuning false
  apply_runtime_changes || return 1
  success "BBR2 增强版核心已编译并启动，已自动开启全协议 (H1+H2+H3)"
  print_surge_summary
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
    if is_ip_addr "$pub_ip"; then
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

  info "生成自签证书: ${sni}，ECDSA P-256，有效期 390 天"
  if ! openssl ecparam -name prime256v1 -param_enc named_curve -genkey -noout -out "$CERT_KEY" 2>/dev/null; then
    openssl genrsa -out "$CERT_KEY" 2048 2>/dev/null
  fi
  openssl req -new -x509 -key "$CERT_KEY" -out "$CERT_CHAIN" \
    -days 390 -config "$cnf_file" -extensions v3_ext 2>/dev/null

  chmod 600 "$CERT_KEY"
  chmod 644 "$CERT_CHAIN"
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "证书已生成，SHA-256 指纹: ${CERT_FINGERPRINT}"
}

install_certbot_if_needed() {
  command -v certbot >/dev/null 2>&1 && return 0
  info "安装 certbot，用于申请和续签 Let's Encrypt 证书"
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

  if systemctl list-unit-files 2>/dev/null | grep "^certbot\.timer" >/dev/null; then
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
  elif systemctl list-unit-files 2>/dev/null | grep "^certbot-renew\.timer" >/dev/null; then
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
    warn "TCP 80 已被其他程序占用，证书验证可能失败"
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
    fail_or_return "申请失败。请确认域名已解析到本机，且云安全组放行 TCP 80" || return 1
  fi

  CERT_CHAIN="/etc/letsencrypt/live/${domain}/fullchain.pem"
  CERT_KEY="/etc/letsencrypt/live/${domain}/privkey.pem"
  [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { fail_or_return "证书文件缺失: ${CERT_CHAIN}"; return 1; }

  setup_certbot_renewal_hook
  CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN")"
  success "证书签发成功，已开启自动续签并在续签后自动重载服务"
}

# ------------------------------- 内核网络调优 ---------------------------------
default_iface() {
  ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}'
}

ensure_fq_qdisc() {
  command -v tc >/dev/null 2>&1 || return 0
  local iface
  iface="$(default_iface)"
  [[ -n "$iface" ]] || return 0
  tc qdisc show dev "$iface" 2>/dev/null | grep -w "fq" >/dev/null && return 0
  tc qdisc del dev "$iface" root >/dev/null 2>&1 || true
  if ! tc qdisc show dev "$iface" 2>/dev/null | grep -w "fq" >/dev/null; then
    tc qdisc replace dev "$iface" root fq >/dev/null 2>&1 || true
  fi
}

apply_network_tuning() {
  local restart_if_running="${1:-false}"
  info "应用内核调优: BBR + fq 队列 + 抗丢包 SACK + 大收发缓冲区"
  modprobe tcp_bbr >/dev/null 2>&1 || true
  modprobe sch_fq >/dev/null 2>&1 || true

  cat > "$SYSCTL_FILE" <<'EOF'
# TrustTunnel High-Throughput Network Optimization (v2.3.0)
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
net.ipv4.tcp_rmem = 4096 524288 33554432
net.ipv4.tcp_wmem = 4096 524288 33554432
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 131072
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
  ensure_fq_qdisc

  local cc wmem_def
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  if [[ "$failed" -gt 0 ]]; then
    warn "内核调优: 生效 ${applied} 项，${failed} 项不可写，常见于受限容器"
    tip "当前拥塞控制 ${cc}，默认缓冲 $((wmem_def / 1024))KB"
  else
    success "内核调优完成: 拥塞控制 ${cc}，默认缓冲 $((wmem_def / 1048576))MB"
  fi

  if [[ "$restart_if_running" == "true" ]] && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    if systemctl restart "$SERVICE_NAME"; then
      success "服务已重启，新的内核与缓冲参数已生效"
    else
      err "服务重启失败"
      return 1
    fi
  fi
}

# ------------------------------- 配置文件生成 ---------------------------------
generate_configs() {
  mkdir -p "$INSTALL_DIR" "$CERTS_DIR"
  if [[ "$SPEEDTEST_ENABLE" == "true" && -z "$SPEEDTEST_PATH" ]]; then
    SPEEDTEST_PATH="/$(gen_random_str 16)"
  fi

  {
    cat <<EOF
# TrustTunnel Endpoint Config (generated by tt v${SCRIPT_VERSION})
listen_address = "0.0.0.0:${PORT}"
# 仅在 VPS 有稳定 IPv6 出站时开启，否则目标站点首地址为 IPv6 时不会回退 IPv4
ipv6_available = ${IPV6_AVAILABLE}
allow_private_network_connections = false

tls_handshake_timeout_secs = 10
client_listener_timeout_secs = 600
connection_establishment_timeout_secs = 15
tcp_connections_timeout_secs = 604800
udp_connections_timeout_secs = 300

credentials_file = "${CREDS_TOML}"
rules_file = "${RULES_TOML}"

auth_failure_status_code = ${AUTH_CODE}
non_connect_auth_failure_status_code = ${AUTH_CODE}
EOF

    if [[ "$SPEEDTEST_ENABLE" == "true" ]]; then
      cat <<EOF

speedtest_enable = true
speedtest_path = "${SPEEDTEST_PATH}"
EOF
    fi

    echo ""
    echo "[listen_protocols]"

    if [[ "$ENABLE_H2" == "true" ]]; then
      cat <<'EOF'

# HTTP/1.1 over TLS 1.3: 供 Surge 原生 https 极速节点直连，每流独立 TCP+BBR，零多路复用队头阻塞
[listen_protocols.http1]
upload_buffer_size = 262144

# HTTP/2 over TLS 1.3: 大窗口调优，配合 Surge max-streams=1 独立连接消除队头阻塞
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

  [[ -f "$RULES_TOML" ]] || echo "# TrustTunnel filtering rules" > "$RULES_TOML"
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
Restart=always
RestartSec=2
LimitNOFILE=1048576
TasksMax=infinity

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  if ! systemctl restart "$SERVICE_NAME"; then
    err "服务启动失败，最近日志:"
    journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2 || true
    return 1
  fi

  sleep 1.8
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    err "服务启动后异常退出，最近日志:"
    journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2 || true
    return 1
  fi
  success "服务已启动，并已设为开机自启"
}

open_firewall_port() {
  local port="$1"
  local proto="$2"

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -i "Status: active" >/dev/null; then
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
  return 0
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

  title "环境体检  检查服务、端口、握手、证书与内核参数"
  local issues=0 n=0

  n=$((n + 1))
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    success "${n}. 服务进程: 运行中 $([[ "$BBR2_BUILD" == "true" ]] && echo "(BBR2 增强版)")"
  else
    err "${n}. 服务进程: 未运行，查看日志: journalctl -u ${SERVICE_NAME} -n 30"
    issues=$((issues + 1))
  fi

  n=$((n + 1))
  if [[ "$ENABLE_H2" == "true" ]]; then
    if is_port_listening "$PORT" tcp; then
      success "${n}. TCP ${PORT}: 已监听，极速 Fast 与 H2 节点可用"
    else
      err "${n}. TCP ${PORT}: 未监听，TCP 节点将无法连接"
      issues=$((issues + 1))
    fi
  else
    info "${n}. TCP 监听: 仅 H3 模式，已跳过"
  fi

  n=$((n + 1))
  if [[ "$ENABLE_H3" == "true" ]]; then
    if is_port_listening "$PORT" udp; then
      success "${n}. UDP ${PORT}: 已监听，H3 节点可用"
    else
      err "${n}. UDP ${PORT}: 未监听，H3 节点将无法连接"
      issues=$((issues + 1))
    fi
  else
    info "${n}. UDP 监听: 当前为极速 TCP 模式，未启用 CUBIC H3"
  fi

  n=$((n + 1))
  if [[ "$ENABLE_H2" == "true" ]]; then
    local hs_h1="" hs_h2="" alpn_h1="" alpn_h2=""
    hs_h1="$(with_timeout 6 openssl s_client -connect "127.0.0.1:${PORT}" -servername "${SNI_HOST}" -alpn http/1.1 </dev/null 2>&1 || true)"
    hs_h2="$(with_timeout 6 openssl s_client -connect "127.0.0.1:${PORT}" -servername "${SNI_HOST}" -alpn h2 </dev/null 2>&1 || true)"
    alpn_h1="$(echo "$hs_h1" | awk -F': ' '/ALPN protocol:/ {print $2; exit}' | tr -d '\r ')"
    alpn_h2="$(echo "$hs_h2" | awk -F': ' '/ALPN protocol:/ {print $2; exit}' | tr -d '\r ')"
    if [[ "$alpn_h1" == "http/1.1" && "$alpn_h2" == "h2" ]]; then
      success "${n}. 本机 TLS 握手: 通过，http/1.1 与 h2 均正常协商"
    else
      err "${n}. 本机 TLS 握手异常: http/1.1=${alpn_h1:-失败}, h2=${alpn_h2:-失败}"
      issues=$((issues + 1))
    fi
  else
    info "${n}. 本机 TLS 握手: 仅 H3 模式，已跳过"
  fi

  n=$((n + 1))
  if [[ -f "$CERT_CHAIN" ]]; then
    success "${n}. 证书: ${CERT_MODE}，到期 $(get_cert_expiry "$CERT_CHAIN")"
  else
    err "${n}. 证书: 文件不存在 ${CERT_CHAIN}"
    issues=$((issues + 1))
  fi

  n=$((n + 1))
  local cc qdisc wmem_def iface cur_q
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  iface="$(default_iface)"
  cur_q="$(tc qdisc show dev "${iface:-lo}" 2>/dev/null | awk 'NR==1{print $2}' || true)"
  if [[ "$cc" == "bbr" && "$wmem_def" -ge 4194304 ]]; then
    success "${n}. 内核参数: ${cc} / ${qdisc}，网卡队列 ${cur_q:-未知}，默认缓冲 $((wmem_def / 1048576))MB"
  else
    warn "${n}. 内核参数: ${cc} / ${qdisc}，默认缓冲 $((wmem_def / 1024))KB，建议执行 tt tune"
    issues=$((issues + 1))
  fi

  n=$((n + 1))
  local steal
  steal="$(cpu_steal_percent)"
  if awk -v s="$steal" 'BEGIN{exit !(s < 10)}'; then
    success "${n}. CPU 抢占: ${steal}%，正常"
  else
    warn "${n}. CPU 抢占: ${steal}%，宿主机抢占较高，会拖慢加解密"
    issues=$((issues + 1))
  fi

  n=$((n + 1))
  if [[ "$IPV6_AVAILABLE" == "true" ]]; then
    if ipv6_outbound_ok; then
      success "${n}. IPv6 出站: 已开启且可用"
    else
      warn "${n}. IPv6 出站: 已开启但不可用，建议在修改配置中关闭"
      issues=$((issues + 1))
    fi
  else
    success "${n}. IPv6 出站: 已关闭，目标网站统一走 IPv4"
  fi

  hr
  if [[ "$issues" -eq 0 ]]; then
    success "体检全部通过。若客户端仍慢，请执行 tt speedtest 定位原因"
  else
    warn "发现 ${issues} 项异常，多数可通过 tt tune 自动修复"
  fi
}

# ------------------------------- 测速诊断 -------------------------------------
curl_supports_https_proxy() {
  local help_text
  help_text="$(curl --help all 2>/dev/null || curl --help 2>/dev/null || true)"
  [[ "$help_text" == *"--proxy-insecure"* ]]
}

speedtest_client_cmd() {
  local size="${1:-50}"
  [[ "$SPEEDTEST_ENABLE" == "true" && -n "$SPEEDTEST_PATH" ]] || return 1
  if [[ "$CERT_MODE" == "self-signed" ]]; then
    echo "curl -s -k --resolve ${SNI_HOST}:${PORT}:${CONNECT_HOST} -o /dev/null -w '%{speed_download}' https://${SNI_HOST}:${PORT}${SPEEDTEST_PATH}/${size}mb.bin | awk '{printf \"%.2f MB/s\\n\", \$1/1048576}'"
  else
    echo "curl -s -o /dev/null -w '%{speed_download}' https://${SNI_HOST}:${PORT}${SPEEDTEST_PATH}/${size}mb.bin | awk '{printf \"%.2f MB/s\\n\", \$1/1048576}'"
  fi
}

run_speedtest() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }

  title "测速诊断  对比 VPS 出口、本机隧道与电脑直连，快速定位瓶颈"
  tip "测试会下载约 50MB 数据，耗时约 25 秒"

  local steal direct_bps="0" tunnel_bps="0"
  steal="$(cpu_steal_percent)"
  echo -e "1. CPU 抢占率: ${BOLD}${steal}%${NC}  ${DIM}高于 10% 说明 VPS 算力受宿主机限制${NC}"

  direct_bps="$(curl -4 -s -o /dev/null --max-time 20 -w '%{speed_download}' "$SPEED_TEST_URL" 2>/dev/null || echo 0)"
  echo -e "2. VPS 直连下载: ${BOLD}$(fmt_speed "$direct_bps")${NC}  ${DIM}VPS 自身出口带宽${NC}"

  if [[ "$ENABLE_H2" == "true" ]] && curl_supports_https_proxy; then
    local u="" p=""
    IFS=$'\t' read -r u p < <(first_credential) || true
    tunnel_bps="$(curl -s -o /dev/null --max-time 20 -w '%{speed_download}' \
      -x "https://${SNI_HOST}:${PORT}" --proxy-insecure --proxy-user "${u}:${p}" \
      --resolve "${SNI_HOST}:${PORT}:127.0.0.1" "$SPEED_TEST_URL" 2>/dev/null || echo 0)"
    echo -e "3. 经本机隧道下载: ${BOLD}$(fmt_speed "$tunnel_bps")${NC}  ${DIM}含 TLS 加密与转发开销${NC}"
  else
    echo -e "3. 经本机隧道下载: ${DIM}已跳过，需开启 TCP 协议且 curl 支持 HTTPS 代理${NC}"
  fi

  hr
  local direct_mb tunnel_mb
  direct_mb="$(awk -v b="$direct_bps" 'BEGIN{printf "%.2f", b/1048576}')"
  tunnel_mb="$(awk -v b="$tunnel_bps" 'BEGIN{printf "%.2f", b/1048576}')"
  if awk -v d="$direct_mb" 'BEGIN{exit !(d < 2)}'; then
    warn "结论: VPS 自身出口偏低，请检查 VPS 带宽限制"
  elif [[ "$ENABLE_H2" == "true" ]] && awk -v t="$tunnel_mb" -v d="$direct_mb" 'BEGIN{exit !(t > 0 && t < d * 0.5 && t < 12)}'; then
    warn "结论: 隧道转发明显低于直连，服务端 CPU 可能是瓶颈"
  else
    success "结论: VPS 服务端转发性能正常。请在 Surge 中优先选用 TrustTunnel-Fast"
  fi

  local cmd=""
  cmd="$(speedtest_client_cmd 50 || true)"
  if [[ -n "$cmd" ]]; then
    echo ""
    echo -e "${BOLD}在电脑终端执行以下命令，测量本地到 VPS 的单线程原始速度:${NC}"
    echo "$cmd"
    tip "执行前请确保服务器 IP 已加入 Surge 直连规则"
    tip "若单线程原始速度为 2~5 MB/s，使用 TrustTunnel-Fast (4并发) 可达 10~20 MB/s"
  fi
}

# ------------------------------- 节点配置导出 ---------------------------------
surge_tls_opts() {
  if [[ "$CERT_MODE" == "self-signed" ]]; then
    local fp="${CERT_FINGERPRINT:-$(get_cert_sha256 "$CERT_CHAIN" || true)}"
    echo ", sni=${SNI_HOST}, server-cert-fingerprint-sha256=${fp}"
  elif [[ "$CONNECT_HOST" != "$SNI_HOST" ]]; then
    echo ", sni=${SNI_HOST}"
  fi
}

surge_server_addr() {
  local addr="$CONNECT_HOST"
  [[ "$addr" == *:* && "$addr" != \[*\] ]] && addr="[${addr}]"
  echo "$addr"
}

surge_direct_rule() {
  if is_ip_addr "$CONNECT_HOST"; then
    if [[ "$CONNECT_HOST" == *:* ]]; then
      echo "IP-CIDR6,${CONNECT_HOST}/128,DIRECT,no-resolve"
    else
      echo "IP-CIDR,${CONNECT_HOST}/32,DIRECT,no-resolve"
    fi
  else
    echo "DOMAIN,${CONNECT_HOST},DIRECT"
  fi
}

# 关键性能优化说明:
# 1. TrustTunnel-Fast 使用 Surge 原生 https 协议直连服务端 [listen_protocols.http1]:
#    每条流独立走 TCP + TLS 1.3 + Linux BBR，彻底消除丢包时的 HTTP/2 跨流队头阻塞
#    与 Surge trust-tunnel 小窗口限制，实测并发可达 10~20+ MB/s。
# 2. TrustTunnel-H2 使用 trust-tunnel + max-streams=1:
#    强迫 Surge 为并发请求打开独立 TCP 连接，彻底摆脱默认 max-streams=3 挤占单连接的瓶颈。
# 3. TrustTunnel-H3 仅在开启 H3 时输出；官方核心为 CUBIC，丢包链路请先执行 tt build-bbr2。
build_surge_proxy_lines() {
  local user="$1"
  local pass="$2"
  local suffix="${3:-}"
  local prefix="TrustTunnel${suffix}"
  local addr tls_opts
  addr="$(surge_server_addr)"
  tls_opts="$(surge_tls_opts)"

  if [[ "$ENABLE_H2" == "true" ]]; then
    echo "${prefix}-Fast = https, ${addr}, ${PORT}, username=${user}, password=${pass}${tls_opts}"
    echo "${prefix}-H2 = trust-tunnel, ${addr}, ${PORT}, username=${user}, password=${pass}${tls_opts}, max-streams=1"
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
  IFS=$'\t' read -r first_user first_pass < <(first_credential) || true
  [[ -z "$first_user" ]] && return 0

  local proxy_block group_nodes=""
  proxy_block="$(build_surge_proxy_lines "$first_user" "$first_pass" "")"
  if [[ "$ENABLE_H2" == "true" ]]; then
    group_nodes="TrustTunnel-Fast, TrustTunnel-H2"
  fi
  if [[ "$ENABLE_H3" == "true" ]]; then
    group_nodes="${group_nodes:+${group_nodes}, }TrustTunnel-H3"
  fi

  cat > "$SURGE_CONF_OUT" <<EOF
# TrustTunnel Surge 配置 (tt v${SCRIPT_VERSION})
# TrustTunnel-Fast 为主力极速节点，每流独立 TCP+BBR，无多路复用队头阻塞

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
Proxy = select, ${group_nodes}, DIRECT
AI = select, Proxy, ${group_nodes}, DIRECT
Apple = select, DIRECT, Proxy
Final = select, Proxy, DIRECT

[Rule]
# 服务器地址直连，避免流量绕回自身
$(surge_direct_rule)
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
  [[ "$ENABLE_H3" == "true" ]] && ports_tip="${ports_tip:+${ports_tip} 与 }UDP ${PORT}"
  [[ "$CERT_MODE" == "letsencrypt" ]] && ports_tip="${ports_tip}，以及 TCP 80 用于续签"

  title "节点信息"
  echo "地址: ${CONNECT_HOST}:${PORT}    SNI: ${SNI_HOST}"
  echo "证书: ${CERT_MODE}    协议: $(proto_label)$([[ "$BBR2_BUILD" == "true" ]] && echo " [BBR2 核心]")"

  echo ""
  echo -e "${YELLOW}${BOLD}[Surge]${NC} 将以下节点粘贴到配置的 [Proxy] 段落"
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

  echo ""
  if [[ "$ENABLE_H2" == "true" ]]; then
    tip "TrustTunnel-Fast : 首选极速主力，每流独立 TCP+BBR，避开 H2 队头阻塞与小窗口限制"
    tip "TrustTunnel-H2   : TrustTunnel 协议 + max-streams=1 独立流，兼顾原生协议与高并发"
  fi
  if [[ "$ENABLE_H3" == "true" && "$BBR2_BUILD" != "true" ]]; then
    tip "TrustTunnel-H3   : 官方 H3 为 CUBIC，高丢包链路可能很慢，如需提速请执行 tt build-bbr2"
  fi

  echo ""
  echo "同时在 [Rule] 段落最前面加入下面这行，让服务器地址直连:"
  surge_direct_rule
  tip "完整配置文件: ${SURGE_CONF_OUT}，可直接导入 Surge"

  if [[ -n "$first_u" ]]; then
    local raw_dl="" dl="" qr_url=""
    raw_dl="$(export_official_deeplink_info "$first_u")"
    dl="$(echo "$raw_dl" | grep -E '^tt://' | head -n 1 || true)"
    qr_url="$(echo "$raw_dl" | grep -oE 'https://trusttunnel\.org/qr\.html#tt=[^[:space:]]+' | head -n 1 || true)"

    echo ""
    echo -e "${YELLOW}${BOLD}[Shadowrocket / TrustTunnel 官方 App]${NC}"
    if [[ -n "$dl" ]]; then
      echo "复制下方 tt:// 链接，在客户端从剪贴板导入:"
      echo "$dl"
      if [[ "${#dl}" -le 240 ]] && command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 "$dl" || true
      elif [[ -n "$qr_url" ]]; then
        tip "链接较长，可在浏览器打开下方地址扫码:"
        echo "$qr_url"
      fi
    fi

    echo ""
    echo -e "${YELLOW}${BOLD}[Clash Meta / Mihomo / Stash]${NC} YAML 节点"
    echo "proxies:"
    build_clash_yaml_lines "$first_u" "$first_p"
  fi

  if [[ "${ENABLE_SUB:-false}" == "true" && -n "$first_u" ]]; then
    echo ""
    echo -e "${YELLOW}${BOLD}[官方订阅地址]${NC}"
    echo "https://${first_u}:${first_p}@${SNI_HOST}$([[ "$PORT" != "443" ]] && echo ":${PORT}")${SUB_PATH}"
  fi

  hr
  echo -e "云服务商安全组需放行: ${BOLD}${ports_tip}${NC}"
  echo -e "管理面板: ${GREEN}tt${NC}    测速排查: ${GREEN}tt speedtest${NC}"
}

# ------------------------------- 修改运行配置 ---------------------------------
edit_config_menu() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }

  while true; do
    title "修改配置  修改后自动重写配置并重启服务"
    echo " 1) 监听端口     ${PORT}"
    tip "   443 最像普通网站；被占用或被限速时可换端口"
    echo " 2) 传输协议     $(proto_label)"
    tip "   推荐极速 TCP (H1+H2)；高丢包下官方 H3 很慢"
    echo " 3) 连接地址     ${CONNECT_HOST}"
    tip "   客户端连接用的 IP 或域名，更换 IP 后需修改"
    echo " 4) TLS SNI      ${SNI_HOST}"
    tip "   握手时声明的域名；自签模式修改后会重签证书"
    echo " 5) 认证失败码   ${AUTH_CODE}"
    tip "   404 让探测者以为是普通网站；407 是标准代理返回码"
    echo " 6) IPv6 出站    ${IPV6_AVAILABLE}"
    tip "   仅在 VPS 有稳定 IPv6 时开启，否则部分网站会卡顿"
    echo " 7) 内置测速     ${SPEEDTEST_ENABLE}"
    tip "   供 tt speedtest 测量线路，路径随机，不影响隐蔽性"
    echo " 8) 官方订阅     ${ENABLE_SUB}"
    tip "   供 TrustTunnel 官方 App 自动拉取配置，Surge 不需要"
    echo " 9) 查看当前配置文件"
    echo " 0) 返回"
    hr
    local ch=""
    prompt_read "选择要修改的项目" "0" ch
    case "$ch" in
      1)
        local np=""
        prompt_read "新端口，填 random 随机选择" "$PORT" np
        [[ "$np" == "random" ]] && np="$(pick_random_port)"
        if ! validate_port "$np"; then
          warn "端口无效，范围 1-65535"
          continue
        fi
        if [[ "$np" != "$PORT" ]] && is_port_in_use "$np" all; then
          warn "端口 ${np} 已被其他程序占用"
          continue
        fi
        PORT="$np"
        apply_runtime_changes && success "端口已改为 ${PORT}，记得在云安全组放行" && print_surge_summary
        ;;
      2)
        echo "  1) 极速 TCP (H1+H2)  推荐，输出 Fast 与 H2 独立流节点"
        echo "  2) 全协议 (H1+H2+H3) 额外启用 QUIC H3，丢包链路建议配合 BBR2 编译"
        echo "  3) 仅 QUIC (H3)      仅启用 UDP QUIC"
        local pc=""
        prompt_read "选择协议" "1" pc
        case "$pc" in
          1|fast|h2) resolve_proto_flags "fast" ;;
          2|dual)    resolve_proto_flags "dual" ;;
          3|h3)      resolve_proto_flags "h3" ;;
          *) warn "无效选项"; continue ;;
        esac
        apply_runtime_changes && success "协议已改为 $(proto_label)" && print_surge_summary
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
          if prompt_confirm "需为 ${ns} 重新申请 Let's Encrypt 证书，继续" "y"; then
            issue_letsencrypt_cert "$ns" "" || continue
            SNI_HOST="$ns"
            CONNECT_HOST="$ns"
          else
            continue
          fi
        else
          SNI_HOST="$ns"
        fi
        apply_runtime_changes && success "SNI 已改为 ${SNI_HOST}，客户端需同步更新" && print_surge_summary
        ;;
      5)
        local ac=""
        prompt_read "认证失败状态码 404/407/403/405" "$AUTH_CODE" ac
        case "$ac" in
          404|407|403|405)
            AUTH_CODE="$ac"
            apply_runtime_changes && success "认证失败码已改为 ${AUTH_CODE}"
            ;;
          *) warn "仅支持 404、407、403、405" ;;
        esac
        ;;
      6)
        if [[ "$IPV6_AVAILABLE" == "true" ]]; then
          IPV6_AVAILABLE="false"
        else
          info "测试 VPS 的 IPv6 出站连通性..."
          if ipv6_outbound_ok; then
            IPV6_AVAILABLE="true"
          else
            warn "IPv6 出站不可用，保持关闭"
            continue
          fi
        fi
        apply_runtime_changes && success "IPv6 出站已设为 ${IPV6_AVAILABLE}"
        ;;
      7)
        if [[ "$SPEEDTEST_ENABLE" == "true" ]]; then
          SPEEDTEST_ENABLE="false"
        else
          SPEEDTEST_ENABLE="true"
        fi
        apply_runtime_changes && success "内置测速已设为 ${SPEEDTEST_ENABLE}"
        ;;
      8)
        if [[ "$CERT_MODE" == "self-signed" ]]; then
          warn "官方订阅要求可信证书，自签模式不支持"
          continue
        fi
        if [[ "$ENABLE_SUB" == "true" ]]; then
          ENABLE_SUB="false"
        else
          ENABLE_SUB="true"
          local sp=""
          prompt_read "订阅路径" "/sub-$(gen_random_str 8)" sp
          [[ "$sp" != /* ]] && sp="/${sp}"
          SUB_PATH="$sp"
        fi
        apply_runtime_changes && success "官方订阅已设为 ${ENABLE_SUB}"
        ;;
      9)
        echo "--- ${VPN_TOML}"
        cat "$VPN_TOML" 2>/dev/null || warn "文件不存在"
        echo "--- ${HOSTS_TOML}"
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
  title "性能调优  应用 v${SCRIPT_VERSION} 内核与服务端调优，账号与证书保持不变"

  if [[ "$CERT_MODE" == "self-signed" && -f "$CERT_CHAIN" ]]; then
    local days
    days="$(get_cert_validity_days "$CERT_CHAIN" || echo 0)"
    if [[ "$days" -gt 398 ]]; then
      info "旧版证书有效期 ${days} 天，按 390 天规范重签"
      [[ "$SNI_HOST" == "www.bing.com" ]] && SNI_HOST="$DEFAULT_SELFSIGNED_SNI"
      issue_self_signed_cert "$SNI_HOST" "$CONNECT_HOST"
      warn "证书指纹已变化，请把下方新节点配置更新到客户端"
    fi
  fi

  if [[ "$IPV6_AVAILABLE" == "true" ]] && ! ipv6_outbound_ok; then
    warn "IPv6 出站不可用，已自动关闭"
    IPV6_AVAILABLE="false"
  fi

  # 若原为双栈但未编译 BBR2，保持协议不变但在输出中主推 Fast 与 H2(max-streams=1)
  apply_network_tuning false
  apply_runtime_changes || return 1
  install_self_shortcut
  run_doctor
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
      [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { fail_or_return "证书或私钥文件不存在"; return 1; }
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

resolve_ipv6_choice() {
  case "${ARG_IPV6:-}" in
    true)
      if ipv6_outbound_ok; then
        IPV6_AVAILABLE="true"
      else
        warn "IPv6 出站不可用，保持关闭"
        IPV6_AVAILABLE="false"
      fi
      ;;
    *) IPV6_AVAILABLE="false" ;;
  esac
}

run_quick_deploy() {
  local prev_ni="$NON_INTERACTIVE"
  NON_INTERACTIVE=1
  title "一键部署  全自动安装极速 TCP 模式 (Fast + H2 独立流)，结束后直接输出配置"

  local pub_ip
  pub_ip="${ARG_IP:-$(detect_public_ipv4)}"
  if [[ -z "$pub_ip" ]]; then
    NON_INTERACTIVE="$prev_ni"
    fail_or_return "无法探测公网 IP，请用 --ip 参数指定"
    return 1
  fi
  resolve_ipv6_choice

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
      [[ -n "$ARG_DOMAIN" ]] || { NON_INTERACTIVE="$prev_ni"; fail_or_return "Let's Encrypt 模式需要 --domain"; return 1; }
      SNI_HOST="$ARG_DOMAIN"; CONNECT_HOST="$ARG_DOMAIN"
      ;;
    self-signed)
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-$DEFAULT_SELFSIGNED_SNI}}"
      CONNECT_HOST="$pub_ip"
      ;;
    provided)
      [[ -n "$ARG_CERT_CHAIN" && -n "$ARG_CERT_KEY" ]] || { NON_INTERACTIVE="$prev_ni"; fail_or_return "需要同时提供 --cert-chain 与 --cert-key"; return 1; }
      CERT_CHAIN="$ARG_CERT_CHAIN"; CERT_KEY="$ARG_CERT_KEY"
      SNI_HOST="${ARG_SNI:-${ARG_DOMAIN:-$pub_ip}}"
      CONNECT_HOST="${ARG_DOMAIN:-$pub_ip}"
      ;;
    *) NON_INTERACTIVE="$prev_ni"; fail_or_return "无效 --cert-mode: $CERT_MODE"; return 1 ;;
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
    if is_port_in_use 443 all; then
      PORT="$(pick_random_port)"
      warn "443 已被占用，改用随机端口 ${PORT}"
    else
      PORT="443"
    fi
  fi

  if [[ -n "$ARG_PROTO" ]]; then
    resolve_proto_flags "$ARG_PROTO" || { NON_INTERACTIVE="$prev_ni"; return 1; }
  elif [[ "$ARG_H3" == "true" ]]; then
    resolve_proto_flags "dual"
  else
    resolve_proto_flags "fast"
  fi

  AUTH_CODE="${ARG_AUTH_CODE:-404}"
  ENABLE_SUB="${ARG_SUBSCRIPTION:-false}"
  SUB_PATH="${ARG_SUB_PATH:-/subscription}"
  SPEEDTEST_ENABLE="true"
  SPEEDTEST_PATH=""
  local do_bbr="${ARG_BBR:-true}"
  local user="${ARG_USER:-surge}"
  local pass="${ARG_PASS:-$(gen_random_str 20)}"

  info "参数: ${CONNECT_HOST}:${PORT}，证书 ${CERT_MODE}，协议 $(proto_label)，IPv6 出站 ${IPV6_AVAILABLE}"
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
  title "分步部署  共 6 步，直接回车即使用推荐值"
  echo "检测到公网 IPv4: ${pub_ip:-未知}"

  # 1. 证书
  echo ""
  echo -e "${BOLD}[1/6] 证书类型${NC}"
  echo "  1) Let's Encrypt  需要已解析到本机的域名；最像正规网站，客户端无需指纹"
  echo "  2) 自签证书       无需域名；客户端通过 SHA-256 指纹校验服务器"
  echo "  3) 已有证书       使用自备的 fullchain.pem 与 privkey.pem"
  local cert_choice="2"
  [[ -n "$ARG_DOMAIN" ]] && cert_choice="1"
  prompt_read "选择" "$cert_choice" cert_choice
  case "$cert_choice" in
    1) CERT_MODE="letsencrypt" ;;
    2) CERT_MODE="self-signed" ;;
    3) CERT_MODE="provided" ;;
    *) warn "无效选项"; return 1 ;;
  esac

  # 2. 地址与 SNI
  echo ""
  echo -e "${BOLD}[2/6] 地址与 SNI${NC}"
  if [[ "$CERT_MODE" == "letsencrypt" ]]; then
    tip "域名需提前添加 A 记录指向本机，并在云安全组放行 TCP 80"
    local dom="${ARG_DOMAIN:-}"
    while [[ -z "$dom" ]]; do
      prompt_read "绑定域名" "" dom
    done
    SNI_HOST="$dom"; CONNECT_HOST="$dom"
    local resolved
    resolved="$(resolve_domain_ips "$dom" || true)"
    if [[ -n "$pub_ip" && -n "$resolved" ]] && ! echo "$resolved" | grep -qx "$pub_ip"; then
      warn "域名当前解析到 $(echo "$resolved" | tr '\n' ' ')，与本机 IP 不一致"
      prompt_confirm "仍继续" "n" || return 1
    fi
    prompt_read "证书通知邮箱，可留空" "${ARG_EMAIL:-}" ARG_EMAIL
  elif [[ "$CERT_MODE" == "self-signed" ]]; then
    tip "连接地址是客户端连接用的 IP；SNI 是握手时声明的域名，可任意填写"
    prompt_read "连接地址" "${pub_ip}" CONNECT_HOST
    [[ -n "$CONNECT_HOST" ]] || { warn "地址不能为空"; return 1; }
    prompt_read "TLS SNI" "${ARG_SNI:-$DEFAULT_SELFSIGNED_SNI}" SNI_HOST
  else
    prompt_read "证书链文件路径" "${ARG_CERT_CHAIN:-}" CERT_CHAIN
    prompt_read "私钥文件路径" "${ARG_CERT_KEY:-}" CERT_KEY
    [[ -f "$CERT_CHAIN" && -f "$CERT_KEY" ]] || { warn "文件不存在"; return 1; }
    local cert_cn
    cert_cn="$(openssl x509 -in "$CERT_CHAIN" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' || true)"
    prompt_read "证书对应的域名 SNI" "${ARG_SNI:-${cert_cn:-$pub_ip}}" SNI_HOST
    prompt_read "客户端连接地址" "${ARG_DOMAIN:-${SNI_HOST}}" CONNECT_HOST
  fi

  # 3. 端口
  echo ""
  echo -e "${BOLD}[3/6] 监听端口${NC}"
  tip "443 最像普通 HTTPS 网站；若被占用或被限速，可换其他端口或填 random"
  local default_port="${ARG_PORT:-443}"
  if [[ "$default_port" == "443" ]] && is_port_in_use 443 all; then
    default_port="$(pick_random_port)"
    warn "443 已被占用，推荐使用 ${default_port}"
  fi
  local input_port=""
  while true; do
    prompt_read "端口" "$default_port" input_port
    if [[ "$input_port" == "random" ]]; then
      PORT="$(pick_random_port)"; break
    elif validate_port "$input_port"; then
      if is_port_in_use "$input_port" all; then
        warn "端口 ${input_port} 已被占用"; continue
      fi
      PORT="$input_port"; break
    else
      warn "端口无效，范围 1-65535"
    fi
  done

  # 4. 协议与出站
  echo ""
  echo -e "${BOLD}[4/6] 传输协议${NC}"
  echo "  1) 极速 TCP (H1+H2)  推荐！输出 Fast 与 H2 独立流节点，跨境速度最快"
  echo "  2) 全协议 (H1+H2+H3) 额外启用 QUIC H3，丢包链路官方 CUBIC 较慢"
  echo "  3) 仅 QUIC (H3)      仅启用 UDP QUIC"
  local pc="1"
  prompt_read "选择" "$pc" pc
  case "$pc" in
    2|dual) resolve_proto_flags "dual" ;;
    3|h3)   resolve_proto_flags "h3" ;;
    *)      resolve_proto_flags "fast" ;;
  esac
  echo ""
  tip "认证失败码: 404 让未授权访问看起来像普通网站；407 是标准代理返回码"
  local ac="${ARG_AUTH_CODE:-404}"
  prompt_read "认证失败码" "$ac" ac
  case "$ac" in
    404|407|403|405) AUTH_CODE="$ac" ;;
    *) AUTH_CODE="404" ;;
  esac
  echo ""
  tip "IPv6 出站: 服务端只尝试第一个解析地址，IPv6 不稳定时会导致网站卡顿"
  IPV6_AVAILABLE="false"
  if prompt_confirm "开启 IPv6 出站" "n"; then
    if ipv6_outbound_ok; then
      IPV6_AVAILABLE="true"
    else
      warn "IPv6 出站测试失败，保持关闭"
    fi
  fi

  # 5. 账号
  echo ""
  echo -e "${BOLD}[5/6] 客户端账号${NC}"
  tip "用户名只能包含字母、数字和 . _ -；密码默认随机生成 20 位"
  local user="" pass=""
  while true; do
    prompt_read "用户名" "${ARG_USER:-surge}" user
    validate_username "$user" && break
    warn "用户名格式不正确"
  done
  prompt_read "密码" "${ARG_PASS:-$(gen_random_str 20)}" pass
  [[ -n "$pass" ]] || { warn "密码不能为空"; return 1; }

  # 6. 附加功能
  echo ""
  echo -e "${BOLD}[6/6] 附加功能${NC}"
  ENABLE_SUB="false"
  SUB_PATH="/subscription"
  SPEEDTEST_ENABLE="true"
  SPEEDTEST_PATH=""
  if [[ "$CERT_MODE" != "self-signed" ]]; then
    tip "官方订阅供 TrustTunnel 官方 App 自动更新配置，Surge 用户不需要"
    if prompt_confirm "开启官方订阅" "n"; then
      ENABLE_SUB="true"
      prompt_read "订阅路径" "/sub-$(gen_random_str 8)" SUB_PATH
      [[ "$SUB_PATH" != /* ]] && SUB_PATH="/${SUB_PATH}"
    fi
  fi
  tip "内核调优开启 BBR + fq + SACK + 大缓冲区，显著提升跨境传输速度"
  local do_bbr="false"
  prompt_confirm "开启内核调优" "y" && do_bbr="true"

  hr
  echo "地址 ${CONNECT_HOST}:${PORT}  SNI ${SNI_HOST}  证书 ${CERT_MODE}"
  echo "协议 $(proto_label)  IPv6 出站 ${IPV6_AVAILABLE}  用户 ${user}"
  prompt_confirm "确认以上信息并开始部署" "y" || return 0
  deploy_core "$user" "$pass" "$do_bbr"
}

# ------------------------------- 日常管理模块 ---------------------------------
show_status() {
  title "运行状态"
  if [[ ! -x "$BIN_PATH" ]]; then
    warn "尚未安装 TrustTunnel"
    return 0
  fi

  local ver state
  ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    state="${GREEN}运行中${NC}"
  else
    state="${RED}已停止${NC}"
  fi
  echo -e "服务: ${state}    核心版本: ${ver}$([[ "$BBR2_BUILD" == "true" ]] && echo " (BBR2)")"
  if load_meta; then
    echo "地址: ${CONNECT_HOST}:${PORT}    协议: $(proto_label)"
    echo "证书: ${CERT_MODE}    SNI: ${SNI_HOST}    到期: $(get_cert_expiry "$CERT_CHAIN" 2>/dev/null || echo 未知)"
  fi
  local cc wmem_def ucnt
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  wmem_def="$(sysctl -n net.core.wmem_default 2>/dev/null || echo 0)"
  ucnt="$(list_credentials | wc -l | tr -d ' ')"
  echo "拥塞控制: ${cc}    默认缓冲: $((wmem_def / 1024))KB    用户数: ${ucnt}"
  hr
  echo "监听端口:"
  ss -tulnp 2>/dev/null | grep -E "trusttunnel_end" || echo "  未检测到监听"
}

manage_users_menu() {
  load_meta || { fail_or_return "尚未部署 TrustTunnel"; return 1; }
  while true; do
    title "用户管理  每个用户拥有独立账号，可分给不同设备或他人"
    local idx=0
    while IFS=$'\t' read -r u p; do
      [[ -z "$u" ]] && continue
      idx=$((idx + 1))
      echo -e "  ${idx}. ${CYAN}${u}${NC}  密码 ${DIM}${p}${NC}"
    done < <(list_credentials)
    hr
    echo " 1) 添加用户     创建新账号并输出其节点配置"
    echo " 2) 删除用户     立即失效，至少保留 1 个"
    echo " 3) 重置密码     旧密码立即失效"
    echo " 4) 导出全部     输出所有用户的节点配置"
    echo " 0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    case "$ch" in
      1)
        local nu="" np=""
        prompt_read "用户名" "user$((idx + 1))" nu
        validate_username "$nu" || { warn "用户名只能包含字母、数字和 . _ -"; continue; }
        if list_credentials | awk -F'\t' -v u="$nu" '$1==u {found=1} END {exit !found}'; then
          warn "用户已存在"; continue
        fi
        prompt_read "密码" "$(gen_random_str 20)" np
        [[ -z "$np" ]] && { warn "密码不能为空"; continue; }
        { list_credentials; printf "%s\t%s\n" "$nu" "$np"; } | write_credentials_from_pairs
        generate_full_surge_conf_file
        if systemctl restart "$SERVICE_NAME"; then
          success "已添加用户 ${nu}"
          print_surge_summary "$nu"
        else
          err "服务重启失败"
        fi
        ;;
      2)
        [[ "$idx" -le 1 ]] && { warn "至少需要保留 1 个用户"; continue; }
        local du=""
        prompt_read "要删除的用户名" "" du
        [[ -z "$du" ]] && continue
        if ! list_credentials | awk -F'\t' -v u="$du" '$1==u {found=1} END {exit !found}'; then
          warn "用户不存在"; continue
        fi
        list_credentials | awk -F'\t' -v u="$du" '$1!=u {print}' | write_credentials_from_pairs
        generate_full_surge_conf_file
        if systemctl restart "$SERVICE_NAME"; then
          success "已删除用户 ${du}"
        else
          err "服务重启失败"
        fi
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
          success "已重置 ${ru} 的密码"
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
    title "证书管理"
    echo "类型: ${CERT_MODE}    SNI: ${SNI_HOST}"
    echo "到期: $(get_cert_expiry "$CERT_CHAIN" 2>/dev/null || echo 未知)"
    echo "指纹: $(get_cert_sha256 "$CERT_CHAIN" 2>/dev/null || echo 未知)"
    hr
    echo " 1) 立即续签 Let's Encrypt   通常无需手动，系统会自动续签"
    echo " 2) 重签自签证书             指纹会变化，客户端需同步更新"
    echo " 3) 切换为 Let's Encrypt     需要已解析到本机的域名"
    echo " 4) 切换为已有证书文件       使用自备证书"
    echo " 0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    case "$ch" in
      1)
        if [[ "$CERT_MODE" != "letsencrypt" ]]; then
          warn "当前不是 Let's Encrypt 证书"; continue
        fi
        command -v certbot >/dev/null 2>&1 || { warn "未安装 certbot"; continue; }
        if certbot renew; then
          systemctl reload "$SERVICE_NAME" 2>/dev/null || systemctl restart "$SERVICE_NAME" || true
          CERT_FINGERPRINT="$(get_cert_sha256 "$CERT_CHAIN" || true)"
          save_meta
          success "续签完成，服务已重载"
        else
          err "续签失败，请检查 TCP 80 是否放行"
        fi
        ;;
      2)
        local ns=""
        prompt_read "自签证书 SNI" "$SNI_HOST" ns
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
        prompt_read "通知邮箱，可留空" "" ne
        if issue_letsencrypt_cert "$nd" "$ne"; then
          CERT_MODE="letsencrypt"
          SNI_HOST="$nd"
          CONNECT_HOST="$nd"
          apply_runtime_changes && print_surge_summary
        fi
        ;;
      4)
        local nc="" nk="" ns=""
        prompt_read "证书链文件路径" "" nc
        prompt_read "私钥文件路径" "" nk
        [[ -f "$nc" && -f "$nk" ]] || { warn "文件不存在"; continue; }
        openssl x509 -in "$nc" -noout >/dev/null 2>&1 || { warn "证书格式无效"; continue; }
        prompt_read "证书对应的域名 SNI" "$SNI_HOST" ns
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
    title "服务管理"
    echo " 1) 查看状态   服务、端口与内核参数"
    echo " 2) 启动服务"
    echo " 3) 停止服务   所有客户端将断开"
    echo " 4) 重启服务   客户端会短暂断开后自动重连"
    echo " 5) 热重载     重新加载证书，不中断连接"
    echo " 6) 实时日志   按 Ctrl+C 退出"
    echo " 0) 返回"
    local ch=""
    prompt_read "选择" "0" ch
    if [[ "$ch" =~ ^[2-6]$ && ! -f "$SERVICE_FILE" ]]; then
      warn "服务尚未安装"
      continue
    fi
    case "$ch" in
      1) show_status ;;
      2) systemctl start "$SERVICE_NAME" && success "已启动" || err "启动失败" ;;
      3) systemctl stop "$SERVICE_NAME" && success "已停止" || err "停止失败" ;;
      4) systemctl restart "$SERVICE_NAME" && success "已重启" || err "重启失败" ;;
      5) systemctl reload "$SERVICE_NAME" && success "已热重载" || err "热重载失败" ;;
      6) journalctl -u "$SERVICE_NAME" -n 50 -f || true ;;
      0) return 0 ;;
      *) warn "无效选项" ;;
    esac
  done
}

update_trusttunnel() {
  [[ -x "$BIN_PATH" ]] || { fail_or_return "尚未安装 TrustTunnel"; return 1; }
  title "更新核心  升级 TrustTunnel 官方核心与本管理脚本"
  local cur_ver new_ver
  cur_ver="$("$BIN_PATH" --version 2>/dev/null || echo unknown)"
  new_ver="$(fetch_latest_tt_version)"
  info "当前 ${cur_ver}，目标 ${new_ver}"

  install_tt_binary "$new_ver" || return 1
  if load_meta; then
    TT_VERSION="$new_ver"
    save_meta
  fi
  install_self_shortcut true
  if systemctl start "$SERVICE_NAME"; then
    sleep 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then
      success "已更新至 ${new_ver}，管理脚本同步更新"
    else
      err "服务启动异常，请查看日志"
    fi
  else
    err "服务启动失败，请查看日志"
  fi
}

uninstall_trusttunnel() {
  title "彻底卸载"
  warn "将删除服务、核心、配置与自签证书；Let's Encrypt 证书保留"
  prompt_confirm "确认卸载" "n" || return 0
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" 2>/dev/null || true
  rm -f "$SERVICE_FILE" "$CERTBOT_HOOK" "$SYSCTL_FILE" /usr/local/bin/tt /usr/local/bin/trusttunnel-ctl
  systemctl daemon-reload 2>/dev/null || true
  rm -rf "$INSTALL_DIR"
  success "卸载完成"
  [[ "$IN_MENU" -eq 1 ]] && exit 0
  return 0
}

# ------------------------------- 交互主菜单 -----------------------------------
show_main_menu() {
  IN_MENU=1
  while true; do
    local status_line="${DIM}未安装${NC}"
    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      local extra=""
      extra="$(load_meta 2>/dev/null && echo "${CONNECT_HOST}:${PORT}  $(proto_label)" || true)"
      status_line="${GREEN}运行中${NC}  ${extra}"
    elif [[ -x "$BIN_PATH" ]]; then
      status_line="${YELLOW}已停止${NC}"
    fi

    echo ""
    echo -e "${CYAN}${BOLD}TrustTunnel 管理面板 v${SCRIPT_VERSION}${NC}"
    echo -e "状态: ${status_line}"
    hr
    echo -e " ${BOLD}部署${NC}"
    echo "  1) 一键部署     全自动安装极速模式，适合新手"
    echo "  2) 分步部署     逐项选择证书、端口、协议"
    echo -e " ${BOLD}配置${NC}"
    echo "  3) 修改配置     端口、协议、SNI、IPv6 等，自动生效"
    echo "  4) 查看节点     输出 Surge 极速节点、小火箭、Clash 配置"
    echo "  5) 用户管理     添加、删除用户或重置密码"
    echo "  6) 证书管理     续签、重签或切换证书类型"
    echo -e " ${BOLD}维护与性能${NC}"
    echo "  7) 服务管理     启动、停止、重启、查看日志"
    echo "  8) 性能调优     应用最新内核与配置优化，账号不变"
    echo "  9) 环境体检     检查端口、握手、证书、内核"
    echo " 10) 测速诊断     定位慢在 VPS、服务端还是线路"
    echo " 11) 编译 BBR2  进阶：源码编译 H3 BBR2 抗丢包版核心"
    echo " 12) 更新核心     升级 TrustTunnel 官方核心与本脚本"
    echo " 13) 彻底卸载"
    echo "  0) 退出"
    hr

    local choice=""
    prompt_read "输入编号" "4" choice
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
      10) run_speedtest || true ;;
      11) build_bbr2_binary || true ;;
      12) update_trusttunnel || true ;;
      13) uninstall_trusttunnel || true ;;
      0)  exit 0 ;;
      *)  warn "无效选项" ;;
    esac

    if [[ -r /dev/tty ]]; then
      printf "\n%b按回车返回主菜单...%b" "$DIM" "$NC" >&2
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
  menu        打开交互菜单，默认
  quick       一键部署，全自动极速 TCP 模式 (Fast + H2 独立流)
  install     分步部署，逐项选择
  edit        修改端口、协议、SNI、IPv6 等运行参数
  surge       输出 Surge、小火箭、Clash 节点配置
  users       用户管理
  cert        证书管理
  service     服务启停与日志
  tune        应用最新性能优化，账号与证书不变
  doctor      环境体检
  speedtest   测速诊断，定位慢速原因
  build-bbr2  源码编译 BBR2 增强版核心，解决高丢包链路 H3 降速
  status      运行状态
  bbr         仅重新应用内核调优并重启服务
  update      更新官方核心与本脚本
  uninstall   彻底卸载

部署选项:
  --domain <域名>        绑定域名，自动申请 Let's Encrypt 证书
  --sni <SNI>            自签模式的 TLS SNI
  --ip <IP>              指定公网 IP，默认自动探测
  --port <端口|random>   监听端口，默认 443
  --proto <fast|dual|h3> 传输协议，默认 fast (H1+H2 极速)；dual 含 H3
  --cert-mode <模式>     auto | letsencrypt | self-signed | provided
  --cert-chain <路径>    已有证书的证书链文件
  --cert-key <路径>      已有证书的私钥文件
  --email <邮箱>         Let's Encrypt 通知邮箱
  --user <用户名>        初始用户名，默认 surge
  --pass <密码>          初始密码，默认随机
  --auth-code <码>       认证失败返回码 404 | 407 | 403 | 405
  --ipv6                 开启 IPv6 出站，需 VPS 有稳定 IPv6
  --subscription         开启官方订阅
  --bbr / --no-bbr       是否应用内核调优，默认开启
  --version <vX.Y.Z>     指定核心版本
  --yes, -y              非交互执行

示例:
  bash install.sh quick
  bash install.sh quick --domain vpn.example.com --email me@example.com
  bash install.sh tune
EOF
}

parse_args() {
  if [[ $# -gt 0 ]]; then
    case "$1" in
      menu|quick|install|edit|surge|status|users|user|cert|service|tune|doctor|speedtest|build-bbr2|bbr|update|uninstall)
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
      --ipv6)         ARG_IPV6="true"; shift ;;
      --subscription) ARG_SUBSCRIPTION="true"; shift ;;
      --bbr)          ARG_BBR="true"; shift ;;
      --no-bbr)       ARG_BBR="false"; shift ;;
      -h|--help)      usage; exit 0 ;;
      --domain|--sni|--ip|--port|--proto|--cert-mode|--cert-chain|--cert-key|--email|--user|--pass|--auth-code|--sub-path|--version)
        [[ $# -ge 2 ]] || die "参数 $1 缺少取值"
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
      *) die "未知参数: $1，使用 --help 查看用法" ;;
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
    speedtest)  run_speedtest ;;
    build-bbr2) build_bbr2_binary ;;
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
