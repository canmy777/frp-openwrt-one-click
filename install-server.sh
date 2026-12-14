#!/bin/sh
set -eu

# FRP server (VPS) one-click installer
# Installs frps only with systemd service.

SCRIPT_VERSION="2.0.0"
FRP_VERSION="${FRP_VERSION:-latest}"

# 镜像列表（按实测速度排序，可用环境变量 MIRRORS 覆盖）
MIRRORS="${MIRRORS:-https://gh-proxy.org/ https://gh-proxy.com/ https://ghproxy.net/}"
TMP_ROOT="/tmp/frp-openwrt-download"
FRP_DIR="/etc/frp"
FRPS_BIN="/usr/bin/frps"
FRPS_CONFIG="${FRP_DIR}/frps.toml"
SERVICE_FILE="/etc/systemd/system/frps.service"

FRPS_BIND_ADDR="${FRPS_BIND_ADDR:-0.0.0.0}"
FRPS_BIND_PORT="${FRPS_BIND_PORT:-7000}"
FRPS_DASHBOARD_ADDR="${FRPS_DASHBOARD_ADDR:-0.0.0.0}"
FRPS_DASHBOARD_PORT="${FRPS_DASHBOARD_PORT:-7500}"
FRPS_DASHBOARD_USER="${FRPS_DASHBOARD_USER:-}"
FRPS_DASHBOARD_PASSWORD="${FRPS_DASHBOARD_PASSWORD:-}"
FRP_TOKEN="${FRP_TOKEN:-}"
ALLOW_PORT_START="${ALLOW_PORT_START:-60000}"
ALLOW_PORT_END="${ALLOW_PORT_END:-60999}"

log() { printf '%s\n' "==> $*"; }
warn() { printf '%s\n' "[WARN] $*" >&2; }
die() { printf '%s\n' "[ERROR] $*" >&2; exit 1; }

usage() {
    cat <<EOF_USAGE
FRP 服务器一键安装脚本 v${SCRIPT_VERSION}

用法:
  sh install-server.sh [选项]

选项:
  --version VER   指定 FRP 版本（默认: 最新版；也可填 latest 或具体版本号，如 0.68.1）
  --arch ARCH     手动指定 FRP 架构
  -h, --help      显示帮助

说明:
  在 VPS/云服务器上安装 frps 服务端，使用 systemd 管理。
  安装时可自定义面板端口、用户名、密码，默认随机生成。
EOF_USAGE
}

require_root() {
    [ "$(id -u)" = "0" ] || die "请使用 root 用户运行"
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

random_hex() {
    local len="$1"
    local value=""
    if [ -r /dev/urandom ] && command -v hexdump >/dev/null 2>&1; then
        value="$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | hexdump -ve '/1 "%02x"' | cut -c "1-${len}" || true)"
    fi
    [ -n "$value" ] || value="$(date +%s 2>/dev/null || echo 2026)$$"
    printf '%s\n' "$value"
}

validate_port() {
    local port="$1"
    case "$port" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$port" -ge 1 ] 2>/dev/null && [ "$port" -le 65535 ] 2>/dev/null
}

prompt_value() {
    local prompt_text="$1"
    local default_value="$2"
    local value=""
    printf '%s [默认: %s]: ' "$prompt_text" "$default_value" >&2
    read -r value || true
    printf '%s\n' "${value:-$default_value}"
}

prompt_port() {
    local prompt_text="$1"
    local default_value="$2"
    local value=""
    while :; do
        printf '%s [默认: %s]: ' "$prompt_text" "$default_value" >&2
        read -r value || true
        value="${value:-$default_value}"
        if validate_port "$value"; then
            printf '%s\n' "$value"
            return 0
        fi
        warn "端口无效：${value}，请输入 1-65535 之间的数字"
    done
}

detect_arch() {
    local manual_arch="${1:-}"
    [ -n "$manual_arch" ] && { printf '%s\n' "$manual_arch"; return 0; }
    case "$(uname -m)" in
        x86_64|amd64) printf '%s\n' "amd64" ;;
        aarch64|arm64) printf '%s\n' "arm64" ;;
        armv7l|armv7*) printf '%s\n' "arm" ;;
        i386|i686) printf '%s\n' "386" ;;
        riscv64) printf '%s\n' "riscv64" ;;
        *) die "暂不识别当前 CPU 架构: $(uname -m)。请用 --arch 手动指定" ;;
    esac
}

get_public_ip() {
    local ip=""
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        if command -v curl >/dev/null 2>&1; then
            ip="$(curl -fsSL --connect-timeout 5 --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        elif command -v wget >/dev/null 2>&1; then
            ip="$(wget -qO- --timeout=5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        fi
        case "$ip" in *.*.*.*) printf '%s\n' "$ip"; return 0 ;; esac
    done
    printf '%s\n' "未知"
}

get_latest_version() {
    local tag=""
    local api_url="https://api.github.com/repos/fatedier/frp/releases/latest"

    # 方法1: GitHub API（取 tag_name，如 v0.72.0）
    if command -v curl >/dev/null 2>&1; then
        tag="$(curl -fsSL --connect-timeout 5 --max-time 10 "$api_url" 2>/dev/null | grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/[^0-9]*\([0-9][0-9.]*\).*/\1/' || true)"
    elif command -v wget >/dev/null 2>&1; then
        tag="$(wget -qO- --timeout=10 "$api_url" 2>/dev/null | grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/[^0-9]*\([0-9][0-9.]*\).*/\1/' || true)"
    fi

    # 方法2: 跟随 https://github.com/fatedier/frp/releases/latest 的跳转
    if [ -z "$tag" ] && command -v curl >/dev/null 2>&1; then
        tag="$(curl -fsSL -o /dev/null -w '%{url_effective}' --connect-timeout 5 --max-time 10 https://github.com/fatedier/frp/releases/latest 2>/dev/null | sed 's/.*\/v//' || true)"
    fi

    # 兜底：两个方法都失败时用已知版本
    if [ -z "$tag" ]; then
        warn "无法获取最新版本号，改用默认版本 0.72.1"
        tag="0.72.1"
    fi

    printf '%s\n' "$tag"
}

# 依次尝试各镜像下载，成功返回 0，全部失败返回 1
# 会校验文件是否为有效 gzip（防镜像返回错误页），无效则换下一个
download_via_mirrors() {
    local pkg="$1"
    local base="$2"
    local mirror url valid
    for mirror in $MIRRORS; do
        url="${mirror}${base}"
        log "尝试镜像下载: ${mirror}"
        rm -f "$pkg"
        if command -v wget >/dev/null 2>&1; then
            wget -O "$pkg" "$url" 2>/dev/null || continue
        else
            curl -fL -o "$pkg" "$url" 2>/dev/null || continue
        fi
        valid=0
        if [ -s "$pkg" ]; then
            if command -v gzip >/dev/null 2>&1; then
                gzip -t "$pkg" 2>/dev/null && valid=1
            else
                [ "$(wc -c < "$pkg" 2>/dev/null || echo 0)" -gt 1000000 ] && valid=1
            fi
        fi
        if [ "$valid" = "1" ]; then
            log "镜像 ${mirror} 下载成功"
            return 0
        fi
        warn "镜像 ${mirror} 返回的文件无效，尝试下一个"
    done
    return 1
}

download_frp() {
    local arch="$1"
    local pkg="frp_${FRP_VERSION}_linux_${arch}.tar.gz"
    local base="https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/${pkg}"

    rm -rf "$TMP_ROOT"
    mkdir -p "$TMP_ROOT"
    cd "$TMP_ROOT"

    # If user explicitly set a mirror, use it directly
    if [ -n "${DOWNLOAD_MIRROR:-}" ]; then
        url="${DOWNLOAD_MIRROR}${base}"
        log "使用镜像下载 FRP ${FRP_VERSION} (${arch})"
        if command -v wget >/dev/null 2>&1; then wget -O "$pkg" "$url"; else curl -fL -o "$pkg" "$url"; fi
    else
        log "下载 FRP ${FRP_VERSION} (${arch})，正在测速..."
        # Start direct download
        if command -v wget >/dev/null 2>&1; then
            wget -O "$pkg" "$base" &
            dl_pid=$!
        else
            curl -fL -o "$pkg" "$base" &
            dl_pid=$!
        fi
        # Wait 4 seconds then check speed
        sleep 4
        if kill -0 "$dl_pid" 2>/dev/null; then
            size=0
            [ -f "$pkg" ] && size=$(wc -c < "$pkg" 2>/dev/null || echo 0)
            if [ "$size" -lt 512000 ]; then
                kill "$dl_pid" 2>/dev/null || true
                wait "$dl_pid" 2>/dev/null || true
                rm -f "$pkg"
                log "GitHub 直连较慢，切换到镜像下载"
                download_via_mirrors "$pkg" "$base" || die "所有镜像下载均失败"
            else
                # First check passed, wait and re-check
                sleep 4
                if kill -0 "$dl_pid" 2>/dev/null; then
                    size2=0
                    [ -f "$pkg" ] && size2=$(wc -c < "$pkg" 2>/dev/null || echo 0)
                    progress=$((size2 - size))
                    if [ "$progress" -lt 512000 ]; then
                        kill "$dl_pid" 2>/dev/null || true
                        wait "$dl_pid" 2>/dev/null || true
                        rm -f "$pkg"
                        log "下载速度下降，切换到镜像下载"
                        download_via_mirrors "$pkg" "$base" || die "所有镜像下载均失败"
                    else
                        log "直连速度正常，继续下载..."
                        wait "$dl_pid" || true
                    fi
                else
                    wait "$dl_pid" 2>/dev/null || true
                fi
            fi
        else
            # Already finished while we slept
            wait "$dl_pid" 2>/dev/null || true
        fi
    fi

    log "解压 ${pkg}"
    tar -zxf "$pkg"
    FRP_EXTRACT_DIR="${TMP_ROOT}/frp_${FRP_VERSION}_linux_${arch}"
    [ -d "$FRP_EXTRACT_DIR" ] || die "解压目录不存在: $FRP_EXTRACT_DIR"
}

install_frps_bin() {
    # 先写临时文件再 mv 替换：直接 cp 覆盖运行中的二进制会报 Text file busy
    cp "${FRP_EXTRACT_DIR}/frps" "${FRPS_BIN}.new"
    chmod +x "${FRPS_BIN}.new"
    mv -f "${FRPS_BIN}.new" "$FRPS_BIN"
    log "frps 版本: $($FRPS_BIN -v)"
}

write_frps_config() {
    mkdir -p "$FRP_DIR"
    cat > "$FRPS_CONFIG" <<EOF_FRPS
bindAddr = "${FRPS_BIND_ADDR}"
bindPort = ${FRPS_BIND_PORT}

auth.method = "token"
auth.token = "${FRP_TOKEN}"

webServer.addr = "${FRPS_DASHBOARD_ADDR}"
webServer.port = ${FRPS_DASHBOARD_PORT}
webServer.user = "${FRPS_DASHBOARD_USER}"
webServer.password = "${FRPS_DASHBOARD_PASSWORD}"

allowPorts = [
  { start = ${ALLOW_PORT_START}, end = ${ALLOW_PORT_END} }
]
EOF_FRPS
}

write_systemd_service() {
    cat > "$SERVICE_FILE" <<EOF_SERVICE
[Unit]
Description=frps server
After=network.target

[Service]
Type=simple
ExecStart=${FRPS_BIN} -c ${FRPS_CONFIG}
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF_SERVICE
    systemctl daemon-reload
    systemctl enable frps
    systemctl restart frps
    log "frps systemd 服务已设置开机自启"
}

print_summary() {
    local public_ip="$1"
    echo
    log "安装完成"
    echo "公网 IP: ${public_ip}"
    echo
    echo "================ 可复制访问信息 ================"
    echo "frps Dashboard: http://${public_ip}:${FRPS_DASHBOARD_PORT}"
    echo "frps 用户名: ${FRPS_DASHBOARD_USER}"
    echo "frps 密码: ${FRPS_DASHBOARD_PASSWORD}"
    echo "frps 客户端连接端口: ${FRPS_BIND_PORT}"
    echo "frps token: ${FRP_TOKEN}"
    echo "================================================="
    echo
    echo "常用命令："
    echo "  systemctl start|stop|restart|status frps"
    echo "  journalctl -u frps -f"
}

parse_args() {
    local manual_arch=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --version) shift; [ "$#" -gt 0 ] || die "--version 需要版本号"; FRP_VERSION="$1" ;;
            --arch) shift; [ "$#" -gt 0 ] || die "--arch 需要架构名"; manual_arch="$1" ;;
            --mirror) DOWNLOAD_MIRROR="${DOWNLOAD_MIRROR:-https://gh-proxy.com/}" ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数: $1" ;;
        esac
        shift
    done
    printf '%s\n' "${manual_arch:-}"
}

configure_dashboard() {
    echo
    log "配置 frps Web Dashboard"
    FRP_TOKEN="${FRP_TOKEN:-frp_$(random_hex 24)}"
    FRPS_DASHBOARD_USER="${FRPS_DASHBOARD_USER:-admin_$(random_hex 4)}"
    FRPS_DASHBOARD_PASSWORD="${FRPS_DASHBOARD_PASSWORD:-frps_$(random_hex 12)}"
    FRPS_DASHBOARD_PORT="$(prompt_port 'frps Dashboard 端口' "$FRPS_DASHBOARD_PORT")"
    FRPS_DASHBOARD_USER="$(prompt_value 'frps Dashboard 用户名' "$FRPS_DASHBOARD_USER")"
    FRPS_DASHBOARD_PASSWORD="$(prompt_value 'frps Dashboard 密码' "$FRPS_DASHBOARD_PASSWORD")"
}

main() {
    local manual_arch
    manual_arch="$(parse_args "$@")"
    require_root
    need_cmd uname
    need_cmd tar

    local arch public_ip
    arch="$(detect_arch "$manual_arch")"

    if [ "$FRP_VERSION" = "latest" ]; then
        FRP_VERSION="$(get_latest_version)"
        log "将安装最新版 FRP: ${FRP_VERSION}"
    fi

    configure_dashboard
    public_ip="$(get_public_ip)"

    download_frp "$arch"
    install_frps_bin
    write_frps_config
    write_systemd_service

    print_summary "$public_ip"
}

main "$@"
