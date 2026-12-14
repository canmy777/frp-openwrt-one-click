#!/bin/sh
set -eu

# Download FRP OpenWrt one-click project scripts once, then launch menu.sh.

REPO_RAW="${REPO_RAW:-https://github.com/canmy777/frp-openwrt-one-click/raw/master}"
# GitHub 加速镜像（国内用户直连较慢时自动切换，可用环境变量 MIRRORS 覆盖）
MIRRORS="${MIRRORS:-https://gh-proxy.org/ https://gh-proxy.com/ https://ghproxy.net/}"

# 旧版本留下的 Gitee 标记已废弃，清理掉
rm -f /usr/lib/frp-openwrt-one-click/.gitee 2>/dev/null || true
WORKDIR="${WORKDIR:-/usr/lib/frp-openwrt-one-click}"
FRP_FORCE_UPDATE="${FRP_FORCE_UPDATE:-0}"
SCRIPT_BUNDLE_VERSION="2.4.1"
VERSION_FILE=".bundle-version"
CACHE_BUST="${CACHE_BUST:-$(date +%s 2>/dev/null || echo fresh)}"
PRINTED=""

log() { printf '%s\n' "==> $*"; }
die() { printf '%s\n' "[ERROR] $*" >&2; exit 1; }

download() {
    url="$1"
    dest="$2"
    # 先直连 GitHub，失败或超时再依次尝试加速镜像
    for prefix in "" $MIRRORS; do
        if [ -n "$prefix" ] && [ -z "${MIRROR_PRINTED:-}" ]; then
            MIRROR_PRINTED=1
            log "GitHub 直连较慢，切换至加速镜像"
        fi
        if command -v wget >/dev/null 2>&1; then
            wget -q --timeout=5 --tries=1 -O "$dest" "${prefix}${url}" 2>/dev/null && [ -s "$dest" ] && return 0
        elif command -v curl >/dev/null 2>&1; then
            curl -fsSL --max-time 10 -o "$dest" "${prefix}${url}" 2>/dev/null && [ -s "$dest" ] && return 0
        else
            die "缺少下载工具：请先安装 wget 或 curl"
        fi
    done
    return 1
}

printf '%s\n' "==> 启动 FRP 管理菜单"

# Self-install / self-update as /usr/bin/frp for future use.
# Download to a temp file and mv over the old one, so an existing
# launcher is refreshed instead of staying stale forever.
download "${REPO_RAW}/bootstrap.sh?v=${CACHE_BUST}" /usr/bin/frp.new || true
if [ -s /usr/bin/frp.new ]; then
    chmod +x /usr/bin/frp.new
    mv -f /usr/bin/frp.new /usr/bin/frp
else
    rm -f /usr/bin/frp.new
fi

mkdir -p "$WORKDIR"
cd "$WORKDIR"

LOCAL_BUNDLE_VERSION=""
[ -f "$VERSION_FILE" ] && LOCAL_BUNDLE_VERSION="$(cat "$VERSION_FILE" 2>/dev/null || true)"
if [ "$LOCAL_BUNDLE_VERSION" != "$SCRIPT_BUNDLE_VERSION" ]; then
    FRP_FORCE_UPDATE="1"
fi

for file in install-openwrt.sh install-server.sh update.sh uninstall-openwrt.sh uninstall-server.sh firewall-openwrt.sh firewall-server.sh info.sh config.sh menu-openwrt.sh menu-server.sh menu.sh; do
    if [ -s "$file" ] && [ "$FRP_FORCE_UPDATE" != "1" ]; then
        :
    else
        [ "$PRINTED" = "1" ] || { log "正在更新脚本..."; PRINTED="1"; }
        download "${REPO_RAW}/${file}?v=${CACHE_BUST}" "$file" || die "脚本下载失败: $file"
        chmod +x "$file"
    fi
done

[ "${PRINTED:-0}" = "1" ] && log "更新完成"

printf '%s\n' "$SCRIPT_BUNDLE_VERSION" > "$VERSION_FILE"

# If launched from a pipe, stdin may not be the keyboard. Reconnect all stdio
# to the real terminal when available, then launch the interactive menu.
if [ -r /dev/tty ] && [ -w /dev/tty ]; then
    exec < /dev/tty > /dev/tty 2>&1
fi

exec sh ./menu.sh
