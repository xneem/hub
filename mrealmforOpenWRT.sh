#!/usr/bin/env bash
#
# Realm 管理脚本 OpenWrt 版 V1.2（参照 GOST V3 OpenWrt 版架构设计）
# 目标平台：arm64 (aarch64) + OpenWrt 24.10 及以上（musl + procd / /etc/init.d）
#   - 普通 TCP / UDP / TCP+UDP 本地端口转发
#   - 隧道服务端（listen_transport：TLS / WS / WSS，支持自定义证书或自签 servername）
#   - 隧道客户端（remote_transport：TLS / WS / WSS，支持 SNI、证书校验/insecure、WS Host/Path）
#   - 原子生成 + 静态校验 + Realm 二进制临时端口原生探针校验 + 失败自动回滚
#   - 扫描校验 config.toml 与 .registry.db 并导入（菜单 12）
#   - 从 GOST V3 config.yaml 一键迁移至 Realm config.toml（菜单 13）
#
# 前置依赖（OpenWrt 默认没有 bash/curl，需先装）：
#   opkg update && opkg install bash curl ca-bundle tar flock
#   # ss 可选：opkg install iproute2-ss；不装可用 busybox netstat / /proc/net 兜底
#   # wget 是 busybox 自带的，可替代 curl；jq 可选，不装走 grep/sed 解析
#
# Realm 核心：    /etc/realm/realm
# Realm 配置文件：/etc/realm/config.toml
# 任务数据库：    /etc/realm/.registry.db
# 开机启动：      /etc/init.d/realm（procd）
#
# registry (13 列，以 | 分隔):
# name|type|listen_addr|listen_port|target_host|target_port|transport|secure|sni|ws_path|ws_host|cert|key
#   type: tcp | udp | tcp_udp | tunnel_server | tunnel_client
#
set -u
set -o pipefail
umask 022

CONFIG_DIR="/etc/realm"
CONFIG_FILE="$CONFIG_DIR/config.toml"
TMP_CONFIG="$CONFIG_DIR/config.tmp.toml"
BACKUP_CONFIG="$CONFIG_DIR/config.toml.bak"
DB_FILE="$CONFIG_DIR/.registry.db"
BINARY_PATH="/etc/realm/realm"
INITD_FILE="/etc/init.d/realm"
GITHUB_API="https://api.github.com/repos/zhboner/realm/releases/latest"
GH_PROXY="https://gh-proxy.com"
USE_GH_PROXY=0
PROXY_ASKED=0

# GOST 默认路径（用于菜单 13 迁移）
GOST_CONFIG_DEFAULT="/etc/gost/config.yaml"
GOST_BINARY_DEFAULT="/etc/gost/gost"
GOST_INITD_DEFAULT="/etc/init.d/gost"

die() { echo "❌ $*" >&2; exit 1; }

confirm() {
    local ans
    read -r -p "$1 (y/n): " ans || return 1
    case "${ans,,}" in y|yes) return 0;; *) return 1;; esac
}
is_yes() { case "${1,,}" in y|yes) return 0;; *) return 1;; esac; }
valid_transport() { case "$1" in tls|ws|wss) return 0;; *) return 1;; esac; }
valid_task_type() { case "$1" in tcp|udp|tcp_udp|tunnel_server|tunnel_client) return 0;; *) return 1;; esac; }

# ---------------- 并发锁（flock -> mkdir 兜底） ----------------
LOCK_FILE="/var/lock/realm-manager.lock"
LOCK_DIR="/var/lock/realm-manager.lock.dir"
USE_MKDIR_LOCK=0
acquire_lock() {
    mkdir -p /var/lock || return 1
    if command_exists flock; then
        exec 9>"$LOCK_FILE" || return 1
        if ! flock -n 9; then
            echo "❌ 另一个管理脚本实例正在运行（锁：$LOCK_FILE），请稍后再试。"
            exec 9>&- 2>/dev/null || true
            return 1
        fi
    else
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            echo "❌ 另一个管理脚本实例正在运行（锁：$LOCK_DIR），请稍后再试。"
            return 1
        fi
        USE_MKDIR_LOCK=1
    fi
}
TEMP_DIRS=()
track_temp_dir() { [ -n "${1:-}" ] && TEMP_DIRS+=("$1"); }
cleanup_temp_dirs() {
    local d
    for d in "${TEMP_DIRS[@]}"; do [ -n "$d" ] && rm -rf -- "$d" 2>/dev/null || true; done
    TEMP_DIRS=()
}

release_lock() {
    if [ "$USE_MKDIR_LOCK" = 1 ]; then
        rmdir "$LOCK_DIR" 2>/dev/null || true
        USE_MKDIR_LOCK=0
    else
        flock -u 9 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
    fi
}

need_root() { [ "${EUID:-$(id -u)}" -eq 0 ] || { echo "❌ 请使用 root 运行。"; exit 1; }; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

ensure_tools() {
    local x missing=()
    for x in tar awk sed grep mktemp find sha256sum; do
        command_exists "$x" || missing+=("$x")
    done
    if ! command_exists curl && ! command_exists wget; then
        missing+=("curl或wget")
    fi
    [ "${#missing[@]}" -eq 0 ] || {
        echo "❌ 缺少：${missing[*]}"
        echo "OpenWrt 可执行：opkg update && opkg install bash curl ca-bundle tar flock"
        echo "（bash 是运行本脚本的前提；curl 不在时可用 busybox 自带的 wget 代替下载）"
        return 1
    }
    command_exists flock || echo "⚠️ 未找到 flock，并发锁将用 mkdir 兜底（可 opkg install flock）。"
    if ! command_exists ss && ! command_exists netstat; then
        echo "⚠️ 未找到 ss/netstat，端口占用检测将走 /proc/net 兜底（可 opkg install iproute2-ss）。"
    fi
    command_exists logread || echo "⚠️ 未找到 logread，查看日志（菜单 11）将受限。"
}

init_dirs() {
    mkdir -p "$CONFIG_DIR" || { echo "❌ 无法创建配置目录：$CONFIG_DIR" >&2; return 1; }
    touch "$DB_FILE" || { echo "❌ 无法创建任务数据库：$DB_FILE" >&2; return 1; }
    chmod 700 "$CONFIG_DIR" || return 1
    chmod 600 "$DB_FILE" || return 1
}

# ---------------- 基础校验与地址工具 ----------------
valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]; }
valid_db_value() {
    [[ "$1" != *'|'* && "$1" != *$'\n'* && "$1" != *$'\r'* ]]
}
# kaminari 传输参数以 ; 分隔，不可包含 ; | 换行
valid_transport_val() {
    [[ "$1" != *'|'* && "$1" != *';'* && "$1" != *$'\n'* && "$1" != *$'\r'* ]]
}
valid_listen_addr() {
    local a="${1#[}"; a="${a%]}"
    [ -n "$a" ] || return 1
    valid_db_value "$a" || return 1
    [[ "$a" =~ ^[0-9A-Fa-f.:]+$ ]]
}
normalize_listen_addr() {
    local a="${1#[}"; a="${a%]}"
    [ -n "$a" ] || a="0.0.0.0"
    printf '%s' "$a"
}

format_host_port() {
    local h="$1" p="$2"
    h="${h#[}"; h="${h%]}"
    if [[ "$h" == *:* ]]; then printf '[%s]:%s' "$h" "$p"
    else printf '%s:%s' "$h" "$p"; fi
}

# 解析 host:port 或 [ipv6]:port -> 输出 "host|port"
parse_host_port() {
    local raw="$1" host="" port=""
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    if [[ "$raw" == \[*\]*:* ]]; then
        host="${raw#\[}"; host="${host%%\]*}"
        port="${raw##*:}"
    elif [[ "$raw" == *:* ]]; then
        host="${raw%:*}"; port="${raw##*:}"
    else
        return 1
    fi
    [ -n "$host" ] && valid_port "$port" || return 1
    printf '%s|%s' "$host" "$port"
}

# 协议族映射：tcp / udp / both
type_proto() {
    case "$1" in
        udp) echo "udp";;
        tcp_udp) echo "both";;
        *) echo "tcp";;
    esac
}
proto_overlaps() {
    local a="$1" b="$2"
    [ "$a" = "both" ] || [ "$b" = "both" ] || [ "$a" = "$b" ]
}

name_exists() { awk -F'|' -v n="$1" '$1==n{f=1}END{exit !f}' "$DB_FILE"; }

# 协议感知的数据库端口冲突检测：$1=端口，$2=任务类型或协议，$3=排除任务名
port_conflict() {
    local p="$1" want_proto exclude="${3:-}"
    case "${2:-both}" in
        tcp|udp|both) want_proto="$2";;
        *) want_proto="$(type_proto "$2")";;
    esac
    awk -F'|' -v p="$p" -v wp="$want_proto" -v ex="$exclude" '
        function tp(t) { return (t=="udp") ? "udp" : ((t=="tcp_udp") ? "both" : "tcp") }
        $1 != "" && $1 != ex && $4 == p {
            ep = tp($2)
            if (wp == "both" || ep == "both" || wp == ep) { f = 1; exit }
        }
        END { exit !f }
    ' "$DB_FILE"
}

# 协议感知的系统监听端口占用检测：ss -> netstat -> /proc/net
# $1=端口，$2=协议（tcp|udp|both，默认 both）
port_in_use() {
    local p="$1" proto="${2:-both}" hex flag
    if command_exists ss; then
        case "$proto" in
            tcp) flag="-H -lnt";;
            udp) flag="-H -lnu";;
            *)   flag="-H -lntu";;
        esac
        # shellcheck disable=SC2086
        ss $flag 2>/dev/null |
            awk -v p="$p" '{a=$5; sub(/^.*:/,"",a); if (a==p) found=1} END{exit !found}'
        return $?
    fi
    if command_exists netstat; then
        case "$proto" in
            tcp) flag="-lnt";;
            udp) flag="-lnu";;
            *)   flag="-lntu";;
        esac
        # shellcheck disable=SC2086
        netstat $flag 2>/dev/null |
            awk -v p="$p" '{a=$4; sub(/^.*:/,"",a); if (a==p) found=1} END{exit !found}'
        return $?
    fi
    hex="$(printf '%04X' "$p" 2>/dev/null || echo "")"
    [ -n "$hex" ] || return 1
    if [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; then
        if awk -v h=":$hex" '$2 ~ h"$" && $4=="0A" {found=1} END{exit !found}' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            return 0
        fi
    fi
    if [ "$proto" = "udp" ] || [ "$proto" = "both" ]; then
        if awk -v h=":$hex" '$2 ~ h"$" && $4=="07" {found=1} END{exit !found}' /proc/net/udp /proc/net/udp6 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

# $1=端口，$2=协议(tcp|udp|both)，$3=排除任务名，$4=原端口，$5=原协议
port_available() {
    local p="$1" proto="${2:-both}" exclude_name="${3:-}" original_port="${4:-}" original_proto="${5:-}"
    port_conflict "$p" "$proto" "$exclude_name" && return 1
    if [ -n "$original_port" ] && [ "$p" = "$original_port" ]; then
        # 编辑同任务且未增加新的未占用协议时放行
        if [ -z "$original_proto" ] || [ "$original_proto" = "$proto" ] || [ "$original_proto" = "both" ]; then
            return 0
        fi
    fi
    ! port_in_use "$p" "$proto"
}

suggest_listen_port() {
    local proto="${1:-both}" p=18080
    while [ "$p" -le 65535 ]; do
        if port_available "$p" "$proto"; then
            printf '%s' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    return 1
}

choose_listen_port() {
    local prompt="$1" proto="${2:-both}" exclude_name="${3:-}" original_port="${4:-}" original_proto="${5:-}"
    local suggested entered
    if [ -n "$original_port" ] && port_available "$original_port" "$proto" "$exclude_name" "$original_port" "$original_proto"; then
        suggested="$original_port"
    else
        suggested="$(suggest_listen_port "$proto")" || {
            echo "❌ 从 18080 到 65535 已找不到可用端口。"
            return 1
        }
    fi
    while true; do
        read -r -p "${prompt} [${suggested}]: " entered
        entered="${entered:-$suggested}"
        if ! valid_port "$entered"; then
            echo "❌ 端口无效，必须为 1-65535 的整数。"
            continue
        fi
        if ! port_available "$entered" "$proto" "$exclude_name" "$original_port" "$original_proto"; then
            echo "❌ 端口 $entered（协议：$proto）已被现有任务或系统监听占用，请重新输入。"
            continue
        fi
        SELECTED_PORT="$entered"
        return 0
    done
}

# ---------------- GitHub 代理 / 下载 / 安装 ----------------
proxy_url() {
    if [ "$USE_GH_PROXY" = 1 ]; then printf '%s/%s' "$GH_PROXY" "$1"
    else printf '%s' "$1"; fi
}
ask_gh_proxy() {
    [ "$PROXY_ASKED" = 1 ] && return 0
    PROXY_ASKED=1
    echo "🌐 GitHub 在国内直连常超时/很慢，可经 https://gh-proxy.com 代理加速下载。"
    echo "   代理只用于本次的 GitHub API + 发布包 + 校验文件，不改其他功能。"
    if confirm "是否使用 gh-proxy.com 代理下载 Realm？"; then
        USE_GH_PROXY=1
        echo "✅ 本次下载将走 gh-proxy.com 代理。"
    else
        USE_GH_PROXY=0
        echo "ℹ️ 本次下载直连 GitHub。"
    fi
}
http_get() {
    local url="$1" out="${2:-}"
    if command_exists curl; then
        if [ -n "$out" ] && [ "$out" != "-" ]; then
            curl -fsSL --retry 3 --connect-timeout 10 --max-time 300 "$url" -o "$out"
        else
            curl -fsSL --retry 3 --connect-timeout 10 --max-time 300 "$url"
        fi
    elif command_exists wget; then
        if [ -n "$out" ] && [ "$out" != "-" ]; then
            wget -q -T 300 -t 3 -O "$out" "$url"
        else
            wget -q -T 300 -t 3 -O - "$url"
        fi
    else
        echo "❌ 需要 curl 或 wget 才能下载。" >&2
        return 1
    fi
}

arch_target() {
    # OpenWrt 24.10 使用 musl libc，且本脚本限定 arm64 (aarch64)
    case "$(uname -m)" in
        aarch64|arm64) echo "aarch64-unknown-linux-musl";;
        *) echo "❌ 本版本仅支持 arm64 (aarch64)，当前架构：$(uname -m)" >&2; return 1;;
    esac
}

release_tag() {
    local j tag
    j="$(cat)"
    if command_exists jq; then
        tag="$(printf '%s' "$j" | jq -r '.tag_name // empty')"
    else
        tag="$(printf '%s' "$j" | grep -m1 '"tag_name":' |
            sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
    fi
    [ -n "$tag" ] && printf '%s' "${tag#v}"
}

release_asset_url() {
    local target="$1" j u
    j="$(cat)"
    if command_exists jq; then
        u="$(printf '%s' "$j" | jq -r --arg t "$target" '
          .assets[] | select(.name == ("realm-" + $t + ".tar.gz")) |
          .browser_download_url' | head -n1)"
    else
        u="$(printf '%s' "$j" | grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+realm-[^"]+\.tar\.gz"' |
          sed -E 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' |
          grep "realm-${target}\\.tar\\.gz$" | head -n1)"
    fi
    [ -n "$u" ] && [ "$u" != "null" ] && printf '%s' "$u"
}

# 优先读取 GitHub Release API 自带的 asset.digest (sha256:xxxx)
# BusyBox awk 不一定支持 {64} 区间表达式，因此备用解析使用 + 并单独检查长度。
release_asset_digest() {
    local target="$1" j d=""
    j="$(cat)"

    if command_exists jq; then
        d="$(printf '%s' "$j" | jq -r --arg t "$target" '
          .assets[] | select(.name == ("realm-" + $t + ".tar.gz")) |
          .digest // empty' 2>/dev/null | head -n1)"
    fi

    # jq 不存在、版本不兼容或 API 未返回可解析值时，使用 BusyBox awk 兜底。
    if [ -z "$d" ]; then
        d="$(printf '%s\n' "$j" | awk -v fname="realm-${target}.tar.gz" '
            # GitHub JSON 的 asset 对象内含 uploader 子对象；不能在遇到任意 } 时
            # 结束匹配，否则会在 uploader 结束处提前退出，错过后面的 digest。
            # 仅在遇到下一个 release asset 的 url 字段时结束当前 asset。
            index($0, "\"url\"") && index($0, "/releases/assets/") {
                in_asset = 0
            }
            index($0, "\"name\"") && index($0, "\"" fname "\"") {
                in_asset = 1
                next
            }
            in_asset && index($0, "\"digest\"") {
                if (match($0, /sha256:[0-9a-fA-F]+/)) {
                    candidate = substr($0, RSTART + 7, RLENGTH - 7)
                    if (length(candidate) == 64) {
                        print "sha256:" tolower(candidate)
                        exit
                    }
                }
            }
        ' 2>/dev/null)"
    fi

    d="${d#sha256:}"
    [[ "$d" =~ ^[0-9a-fA-F]{64}$ ]] && printf '%s' "${d,,}"
}

# 备用：查找独立的 .sha256 或 checksums.txt 校验文件
release_checksum_url() {
    local target="$1" j u
    j="$(cat)"
    if command_exists jq; then
        u="$(printf '%s' "$j" | jq -r --arg t "$target" '
          .assets[] | select(.name == ("realm-" + $t + ".tar.gz.sha256") or .name == "checksums.txt") |
          .browser_download_url' | head -n1)"
    else
        u="$(printf '%s' "$j" | grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]+(realm-'"${target}"'\.tar\.gz\.sha256|checksums\.txt)"' |
          sed -E 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' | head -n1)"
    fi
    [ -n "$u" ] && [ "$u" != "null" ] && printf '%s' "$u"
}

latest_version() {
    http_get "$(proxy_url "$GITHUB_API")" | release_tag
}

installed_version() {
    [ -x "$BINARY_PATH" ] || return 1
    "$BINARY_PATH" -v 2>&1 |
      sed -nE 's/.*realm[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
}

install_realm() {
    ensure_tools || return 1
    init_dirs || return 1
    local v t u cu digest d archive bin was_active=0 old_bin="" rel_json
    ask_gh_proxy

    t="$(arch_target)" || return 1
    rel_json="$(http_get "$(proxy_url "$GITHUB_API")")" || { echo "❌ 无法获取 Realm 最新版本。"; return 1; }
    v="$(printf '%s' "$rel_json" | release_tag)" || { echo "❌ 无法解析 Realm 最新版本号。"; return 1; }
    [ -n "$v" ] || { echo "❌ 无法解析 Realm 最新版本号。"; return 1; }
    u="$(printf '%s' "$rel_json" | release_asset_url "$t")" || { echo "❌ 找不到 realm-${t}.tar.gz 发布包。"; return 1; }
    [ -n "$u" ] || { echo "❌ 找不到 realm-${t}.tar.gz 发布包。"; return 1; }
    digest="$(printf '%s' "$rel_json" | release_asset_digest "$t" || true)"
    cu="$(printf '%s' "$rel_json" | release_checksum_url "$t" || true)"

    echo "⬇️ Realm $v / $t"
    d="$(mktemp -d /tmp/realm-openwrt.XXXXXX)" || return 1
    track_temp_dir "$d"
    archive="$d/realm.tar.gz"

    http_get "$(proxy_url "$u")" "$archive" || {
        rm -rf "$d"; echo "❌ 下载失败。"; return 1;
    }

    # SHA256 强制校验：优先 API digest，其次发布校验文件；缺失或不可验证时拒绝安装。
    command_exists sha256sum || { echo "❌ 缺少 sha256sum，无法安全校验下载包，已中止安装。"; return 1; }
    local expected="" actual="" checksum_file asset_name
    asset_name="${u##*/}"
    if [ -n "$digest" ]; then
        expected="$digest"
    elif [ -n "$cu" ]; then
        checksum_file="$d/checksum.txt"
        if http_get "$(proxy_url "$cu")" "$checksum_file"; then
            expected="$(awk -v f="$asset_name" '
                $2==f || $2=="*"f {print tolower($1); exit}
                # A one-field digest is accepted only for an asset-specific .sha256 file.
                NF==1 && $1 ~ /^[0-9a-fA-F]{64}$/ && FILENAME ~ /\.tar\.gz\.sha256$/ {print tolower($1); exit}
            ' "$checksum_file")"
        fi
    fi
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || {
        echo "❌ 发布源未提供可用的 SHA256 校验值，拒绝安装；旧版本保持不变。"
        return 1
    }
    actual="$(sha256sum "$archive" | awk '{print tolower($1)}')" || {
        echo "❌ 无法计算下载包 SHA256，已中止安装。"; return 1;
    }
    if [ "$actual" != "${expected,,}" ]; then
        echo "❌ 下载包 SHA256 校验失败（期望 $expected，实际 $actual），已放弃安装，旧版本未动。"
        return 1
    fi
    echo "✅ 下载包 SHA256 校验通过。"

    mkdir -p "$d/x"
    tar -xzf "$archive" -C "$d/x" || {
        rm -rf "$d"; echo "❌ 解压失败。"; return 1;
    }
    bin="$(find "$d/x" -type f -name realm | head -n1)"
    [ -n "$bin" ] || { rm -rf "$d"; echo "❌ 压缩包中未找到 realm 二进制。"; return 1; }
    chmod 755 "$bin"
    "$bin" -v >/dev/null 2>&1 || { rm -rf "$d"; echo "❌ 新二进制无法运行（$bin -v 失败），已放弃安装。"; return 1; }

    service_is_active && was_active=1
    if [ -x "$BINARY_PATH" ]; then
        old_bin="$d/realm.old"
        cp -a "$BINARY_PATH" "$old_bin" || { rm -rf "$d"; echo "❌ 备份旧二进制失败。"; return 1; }
    fi

    local new_bin="${BINARY_PATH}.new.$$"
    [ -x "$INITD_FILE" ] && "$INITD_FILE" stop 2>/dev/null || true
    if ! cp "$bin" "$new_bin" || ! chmod 755 "$new_bin" || ! "$new_bin" -v >/dev/null 2>&1; then
        rm -f "$new_bin"
        echo "❌ 新二进制暂存或验证失败，旧版本未被替换。"
        [ "$was_active" -eq 1 ] && [ -x "$INITD_FILE" ] && "$INITD_FILE" start 2>/dev/null || true
        return 1
    fi
    if ! mv -f "$new_bin" "$BINARY_PATH"; then
        rm -f "$new_bin"
        echo "❌ 原子替换 Realm 二进制失败，旧版本保持不变。"
        [ "$was_active" -eq 1 ] && [ -x "$INITD_FILE" ] && "$INITD_FILE" start 2>/dev/null || true
        return 1
    fi
    if ! "$BINARY_PATH" -v >/dev/null 2>&1; then
        echo "❌ 替换后的二进制验证失败，正在恢复旧版本..."
        if [ -n "$old_bin" ] && [ -f "$old_bin" ]; then
            local restore_bin="${BINARY_PATH}.restore.$$"
            if cp "$old_bin" "$restore_bin" && chmod 755 "$restore_bin" && mv -f "$restore_bin" "$BINARY_PATH"; then
                echo "✅ 已恢复旧二进制。"
            else
                rm -f "$restore_bin"
                echo "❌ 严重：旧二进制恢复失败，请手动检查 $BINARY_PATH。"
            fi
        else
            rm -f "$BINARY_PATH"
        fi
        [ "$was_active" -eq 1 ] && [ -x "$INITD_FILE" ] && "$INITD_FILE" start 2>/dev/null || true
        return 1
    fi

    echo "✅ Realm $v 安装完成。"
    write_initd
    if [ -f "$CONFIG_FILE" ] && [ "$(count_toml_endpoints "$CONFIG_FILE")" -gt 0 ]; then
        restart_realm || echo "⚠️ Realm 已安装完成，但服务启动失败，请用菜单 7 重启查看日志。"
    fi
}

update_realm() {
    local cur new
    ask_gh_proxy
    cur="$(installed_version 2>/dev/null || true)"
    new="$(latest_version 2>/dev/null || true)"
    [ -n "$new" ] || { echo "❌ 无法获取最新版本。"; return 1; }
    echo "当前：${cur:-未安装}"
    echo "最新：$new"
    [ "$cur" = "$new" ] && { echo "✨ 已是最新。"; return 0; }
    install_realm
}

# ---------------- OpenWrt procd / init.d ----------------
write_initd() {
    cat > "$INITD_FILE" <<EOF
#!/bin/sh /etc/rc.common
# Realm - OpenWrt procd service (generated by realm manager OpenWrt V1.1)
START=99
STOP=10
USE_PROCD=1

start_service() {
    [ -x $BINARY_PATH ] || return 1
    [ -f $CONFIG_FILE ] || return 1
    procd_open_instance
    procd_set_param command $BINARY_PATH -c $CONFIG_FILE
    procd_set_param file $CONFIG_FILE
    procd_set_param respawn 3600 5 5
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param limits nofile=1048576
    procd_close_instance
}

service_triggers() {
    procd_add_reload_trigger realm
}
EOF
    chmod 755 "$INITD_FILE"
    "$INITD_FILE" enable >/dev/null 2>&1 || true
}

service_is_active() {
    if [ -x "$INITD_FILE" ]; then
        "$INITD_FILE" running >/dev/null 2>&1 && return 0
    fi
    if command_exists pgrep; then
        pgrep -f "$BINARY_PATH -c $CONFIG_FILE" >/dev/null 2>&1 && return 0
    fi
    local p
    for p in /proc/[0-9]*/cmdline; do
        [ -r "$p" ] || continue
        if tr '\0' ' ' < "$p" 2>/dev/null | grep -Fq "$BINARY_PATH -c $CONFIG_FILE"; then
            return 0
        fi
    done
    return 1
}

service_is_enabled() {
    [ -x "$INITD_FILE" ] && "$INITD_FILE" enabled >/dev/null 2>&1
}

count_toml_endpoints() {
    local f="$1"
    [ -f "$f" ] || { echo 0; return 0; }
    awk '/^[[:space:]]*\[\[endpoints\]\][[:space:]]*(#.*)?$/ {c++} END{print c+0}' "$f"
}

# 静态校验 + Realm 二进制临时端口原生探针校验
# 探针将所有 listen 改写为 127.0.0.1:0（系统分配空闲端口），避免与运行中的服务冲突，
# 同时由 Realm 自身真实解析 TOML、kaminari 传输参数及 TLS 证书/私钥文件。
validate_config_file() {
    local f="$1" verbose="${2:-0}" ep_count
    [ -f "$f" ] || { [ "$verbose" = 1 ] && echo "❌ 配置文件不存在：$f"; return 1; }
    case "$f" in
        *.toml|*.json) ;;
        *) echo "❌ 配置文件扩展名错误：$f"; return 1;;
    esac

    # 1. 静态检查：每个 [[endpoints]] 必须有 listen 与 remote
    local static_err
    static_err="$(awk '
        BEGIN { idx = 0; has_l = 0; has_r = 0; err = "" }
        function check_prev() {
            if (idx > 0) {
                if (!has_l) err = err "第 " idx " 个 endpoint 缺少 listen\n"
                if (!has_r) err = err "第 " idx " 个 endpoint 缺少 remote\n"
            }
        }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        /^[[:space:]]*\[\[endpoints\]\]/ { check_prev(); idx++; has_l = 0; has_r = 0; next }
        idx > 0 && /^[[:space:]]*listen[[:space:]]*=/ { has_l = 1; next }
        idx > 0 && /^[[:space:]]*remote[[:space:]]*=/ { has_r = 1; next }
        END { check_prev(); printf "%s", err }
    ' "$f")"
    if [ -n "$static_err" ]; then
        [ "$verbose" = 1 ] && printf '❌ 静态检查失败：\n%s' "$static_err"
        return 1
    fi

    ep_count="$(count_toml_endpoints "$f")"
    # 0 条转发任务时跳过二进制绑定探测
    [ "$ep_count" -eq 0 ] && return 0

    # 2. Realm 二进制原生预检（如已安装）
    [ -x "$BINARY_PATH" ] || return 0

    local probe_dir probe_cfg probe_log pid rc=0
    probe_dir="$(mktemp -d /tmp/realm-check.XXXXXX)" || return 1
    track_temp_dir "$probe_dir"
    probe_cfg="$probe_dir/probe.toml"
    probe_log="$probe_dir/probe.log"

    # 仅改写 listen 为 127.0.0.1:0、log.output 为 stdout，其余字段原样交由 Realm 解析
    sed -E \
        -e 's/^([[:space:]]*listen[[:space:]]*=[[:space:]]*)"[^"]*"/\1"127.0.0.1:0"/' \
        -e 's/^([[:space:]]*output[[:space:]]*=[[:space:]]*)"[^"]*"/\1"stdout"/' \
        "$f" > "$probe_cfg"

    "$BINARY_PATH" -c "$probe_cfg" >"$probe_log" 2>&1 &
    pid=$!
    sleep 1

    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        # 检查是否存在解析/初始化级错误（即使进程未立即退出）
        if grep -qiE 'failed to parse|invalid.*transport|error.*config|no such file|permission denied' "$probe_log" 2>/dev/null; then
            rc=1
        fi
    else
        wait "$pid" 2>/dev/null || rc=$?
        [ "$rc" -eq 0 ] && rc=1
    fi

    if [ "$rc" -ne 0 ]; then
        if [ "$verbose" = 1 ]; then
            echo "---- Realm 原生校验输出 ----"
            cat "$probe_log" 2>/dev/null || true
            echo "---------------------------"
        fi
        rm -rf "$probe_dir"
        return 1
    fi

    rm -rf "$probe_dir"
    return 0
}

restart_realm() {
    [ -x "$BINARY_PATH" ] || { echo "❌ Realm 未安装。"; return 1; }
    [ -f "$CONFIG_FILE" ] || { echo "❌ 配置不存在。"; return 1; }

    local ep_count
    ep_count="$(count_toml_endpoints "$CONFIG_FILE")"
    if [ "$ep_count" -eq 0 ]; then
        echo "ℹ️ 当前配置没有任何转发任务，停止 Realm 服务。"
        [ -x "$INITD_FILE" ] && "$INITD_FILE" stop 2>/dev/null || true
        return 0
    fi

    echo "🔍 检查正式配置..."
    if ! validate_config_file "$CONFIG_FILE" 1; then
        echo "❌ 正式配置无法通过 Realm 原生校验。"
        return 1
    fi

    [ -x "$INITD_FILE" ] || write_initd
    "$INITD_FILE" restart 2>/dev/null || {
        "$INITD_FILE" stop 2>/dev/null || true
        "$INITD_FILE" start 2>/dev/null || true
    }
    sleep 2
    if service_is_active; then
        echo "🟢 Realm Running"
        return 0
    fi

    echo "❌ Realm 启动失败："
    if command_exists logread; then
        logread 2>/dev/null | grep -i realm | tail -n 40 || true
    fi
    "$INITD_FILE" status 2>/dev/null || true
    return 1
}

# ---------------- TOML 生成 ----------------
toml_q() {
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '"%s"' "$v"
}

# 生成 kaminari listen_transport / remote_transport 字符串
# $1=direction(server|client) $2=transport(tls|ws|wss) $3=secure $4=sni $5=ws_path $6=ws_host $7=cert $8=key $9=fallback_host
build_transport_str() {
    local dir="$1" tr="$2" secure="$3" sni="$4" ws_path="$5" ws_host="$6" cert="$7" key="$8" fb_host="$9"
    local ws_part="" tls_part="" eff_host eff_sni eff_path

    eff_path="${ws_path:-/ws}"
    [[ "$eff_path" == /* ]] || eff_path="/$eff_path"

    if [ "$tr" = "ws" ] || [ "$tr" = "wss" ]; then
        eff_host="${ws_host:-${sni:-${fb_host:-localhost}}}"
        ws_part="ws;host=${eff_host};path=${eff_path}"
    fi

    if [ "$tr" = "tls" ] || [ "$tr" = "wss" ]; then
        if [ "$dir" = "server" ]; then
            if [ -n "$cert" ] && [ -n "$key" ]; then
                tls_part="tls;cert=${cert};key=${key}"
            else
                eff_sni="${sni:-${ws_host:-localhost}}"
                tls_part="tls;servername=${eff_sni}"
            fi
        else
            eff_sni="${sni:-${ws_host:-${fb_host:-localhost}}}"
            tls_part="tls;sni=${eff_sni}"
            [ "$secure" = "true" ] || tls_part="${tls_part};insecure"
        fi
    fi

    case "$tr" in
        ws)  printf '%s' "$ws_part";;
        tls) printf '%s' "$tls_part";;
        wss) printf '%s;%s' "$ws_part" "$tls_part";;
    esac
}

generate_toml() {
    init_dirs
    cat > "$TMP_CONFIG" <<'EOF'
# Realm configuration generated by realm.sh OpenWrt V1.1
# DO NOT EDIT MANUALLY.

[log]
level = "warn"
output = "stdout"

[network]
no_tcp = false
use_udp = false
tcp_timeout = 5
udp_timeout = 30
tcp_keepalive = 15
tcp_keepalive_probe = 3
EOF

    local name type laddr lport host tport transport secure sni ws_path ws_host cert key
    local listen_str remote_str tr_str

    while IFS='|' read -r name type laddr lport host tport transport secure sni ws_path ws_host cert key || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        valid_task_type "$type" || { echo "❌ 任务 $name 的类型无效：$type"; return 1; }
        laddr="$(normalize_listen_addr "$laddr")"
        valid_listen_addr "$laddr" || { echo "❌ 任务 $name 的监听地址无效：$laddr"; return 1; }
        valid_port "$lport" || { echo "❌ 任务 $name 的监听端口无效：${lport:-空}"; return 1; }
        [ -n "$host" ] && valid_db_value "$host" || { echo "❌ 任务 $name 的目标地址无效：${host:-空}"; return 1; }
        valid_port "$tport" || { echo "❌ 任务 $name 的目标端口无效：${tport:-空}"; return 1; }

        listen_str="$(format_host_port "$laddr" "$lport")"
        remote_str="$(format_host_port "$host" "$tport")"

        case "$type" in
            tcp)
                cat >> "$TMP_CONFIG" <<EOF

# task: ${name} | type: tcp
[[endpoints]]
listen = $(toml_q "$listen_str")
remote = $(toml_q "$remote_str")
network = { no_tcp = false, use_udp = false }
EOF
                ;;
            udp)
                cat >> "$TMP_CONFIG" <<EOF

# task: ${name} | type: udp
[[endpoints]]
listen = $(toml_q "$listen_str")
remote = $(toml_q "$remote_str")
network = { no_tcp = true, use_udp = true }
EOF
                ;;
            tcp_udp)
                cat >> "$TMP_CONFIG" <<EOF

# task: ${name} | type: tcp_udp
[[endpoints]]
listen = $(toml_q "$listen_str")
remote = $(toml_q "$remote_str")
network = { no_tcp = false, use_udp = true }
EOF
                ;;
            tunnel_server)
                valid_transport "$transport" || { echo "❌ 任务 $name 的传输方式无效：${transport:-空}"; return 1; }
                if { [ -n "$cert" ] && [ -z "$key" ]; } || { [ -z "$cert" ] && [ -n "$key" ]; }; then
                    echo "❌ 任务 $name 的证书和私钥必须同时提供，或同时留空（使用自签 servername）。"
                    return 1
                fi
                tr_str="$(build_transport_str server "$transport" "$secure" "$sni" "$ws_path" "$ws_host" "$cert" "$key" "$host")"
                cat >> "$TMP_CONFIG" <<EOF

# task: ${name} | type: tunnel_server
[[endpoints]]
listen = $(toml_q "$listen_str")
remote = $(toml_q "$remote_str")
listen_transport = $(toml_q "$tr_str")
network = { no_tcp = false, use_udp = false }
EOF
                ;;
            tunnel_client)
                valid_transport "$transport" || { echo "❌ 任务 $name 的传输方式无效：${transport:-空}"; return 1; }
                tr_str="$(build_transport_str client "$transport" "$secure" "$sni" "$ws_path" "$ws_host" "$cert" "$key" "$host")"
                cat >> "$TMP_CONFIG" <<EOF

# task: ${name} | type: tunnel_client
[[endpoints]]
listen = $(toml_q "$listen_str")
remote = $(toml_q "$remote_str")
remote_transport = $(toml_q "$tr_str")
network = { no_tcp = false, use_udp = false }
EOF
                ;;
        esac
    done < "$DB_FILE"

    chmod 600 "$TMP_CONFIG"
}

DB_SNAPSHOT=""
snapshot_db() {
    [ -f "$DB_FILE" ] || { echo "❌ 任务数据库不存在，无法创建快照。"; return 1; }
    DB_SNAPSHOT="$(mktemp "$CONFIG_DIR/registry.bak.XXXXXX")" || return 1
    if ! cp -p "$DB_FILE" "$DB_SNAPSHOT" || ! chmod 600 "$DB_SNAPSHOT"; then
        rm -f "$DB_SNAPSHOT"; DB_SNAPSHOT=""
        echo "❌ 任务数据库快照失败。"
        return 1
    fi
}
restore_db_snapshot() {
    [ -n "$DB_SNAPSHOT" ] && [ -f "$DB_SNAPSHOT" ] || return 1
    local restore_tmp
    restore_tmp="$(mktemp "$CONFIG_DIR/registry.restore.XXXXXX")" || return 1
    if ! cp "$DB_SNAPSHOT" "$restore_tmp" || ! chmod 600 "$restore_tmp" || ! mv -f "$restore_tmp" "$DB_FILE"; then
        rm -f "$restore_tmp"
        echo "❌ 严重：任务数据库快照恢复失败，请检查 $DB_FILE。" >&2
        return 1
    fi
}
discard_db_snapshot() {
    [ -n "$DB_SNAPSHOT" ] && rm -f "$DB_SNAPSHOT"
    DB_SNAPSHOT=""
}
atomic_replace_file() {
    # $1=source $2=destination $3=mode
    local src="$1" dst="$2" mode="${3:-600}" tmp
    [ -f "$src" ] || return 1
    tmp="$(mktemp "${dst}.new.XXXXXX")" || return 1
    if ! cp "$src" "$tmp" || ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$dst"; then
        rm -f "$tmp"
        return 1
    fi
}

apply_toml() {
    local had_config=0 config_stage="" rollback_ok=1
    if ! generate_toml; then
        echo "❌ 生成新配置失败，正在恢复任务数据库。"
        restore_db_snapshot || rollback_ok=0
        discard_db_snapshot
        rm -f "$TMP_CONFIG"
        [ "$rollback_ok" -eq 1 ] || echo "❌ 数据库回滚未完成，请立即检查。"
        return 1
    fi

    echo "🔍 使用校验器检查新配置..."
    if ! validate_config_file "$TMP_CONFIG" 1; then
        echo "❌ 新配置未通过校验。"
        restore_db_snapshot || rollback_ok=0
        discard_db_snapshot
        rm -f "$TMP_CONFIG"
        [ "$rollback_ok" -eq 1 ] && echo "↩️ 任务数据库已回滚到修改前，配置文件未被覆盖。" || echo "❌ 数据库回滚失败，请手动检查。"
        return 1
    fi

    [ -f "$CONFIG_FILE" ] && had_config=1
    if [ "$had_config" -eq 1 ]; then
        config_stage="$(mktemp "$CONFIG_DIR/config.backup.XXXXXX")" || {
            echo "❌ 无法创建旧配置备份临时文件，未应用新配置。"
            restore_db_snapshot || true; discard_db_snapshot; rm -f "$TMP_CONFIG"; return 1;
        }
        if ! cp -p "$CONFIG_FILE" "$config_stage" || ! chmod 600 "$config_stage" || ! mv -f "$config_stage" "$BACKUP_CONFIG"; then
            rm -f "$config_stage"
            echo "❌ 旧配置备份失败，未应用新配置。"
            restore_db_snapshot || true; discard_db_snapshot; rm -f "$TMP_CONFIG"; return 1
        fi
    fi

    if ! chmod 600 "$TMP_CONFIG" || ! mv -f "$TMP_CONFIG" "$CONFIG_FILE"; then
        echo "❌ 新配置原子替换失败，正在恢复数据库。"
        restore_db_snapshot || rollback_ok=0
        discard_db_snapshot
        rm -f "$TMP_CONFIG"
        [ "$rollback_ok" -eq 1 ] || echo "❌ 数据库回滚失败，请手动检查。"
        return 1
    fi

    echo "✅ 新配置校验通过，已原子替换 $CONFIG_FILE"

    if [ -x "$BINARY_PATH" ]; then
        write_initd
        if restart_realm; then
            discard_db_snapshot
            return 0
        fi
        echo "❌ 新配置导致 Realm 无法启动，正在回滚到旧配置..."
        rollback_ok=1
        if [ "$had_config" -eq 1 ] && [ -f "$BACKUP_CONFIG" ]; then
            if ! atomic_replace_file "$BACKUP_CONFIG" "$CONFIG_FILE" 600; then
                echo "❌ 旧配置恢复失败。"
                rollback_ok=0
            fi
        else
            rm -f "$CONFIG_FILE" || rollback_ok=0
        fi
        restore_db_snapshot || rollback_ok=0
        discard_db_snapshot
        if [ "$rollback_ok" -eq 1 ]; then
            echo "↩️ 已恢复旧配置和任务数据库，正在用旧配置重新启动..."
            [ "$had_config" -eq 1 ] && restart_realm || true
            echo "↩️ 已回滚到修改前的配置和任务数据库。"
        else
            echo "❌ 回滚过程未能完整完成，请检查 $CONFIG_FILE、$DB_FILE 和 $BACKUP_CONFIG。"
        fi
        return 1
    fi
    discard_db_snapshot
    return 0
}

# ---------------- Registry / 任务管理 ----------------
format_task_line() {
    local idx="$1" name="$2" type="$3" laddr="$4" lport="$5" host="$6" tport="$7" tr="$8" sni="$9" ws_path="${10}"
    local lstr rstr
    lstr="$(format_host_port "$laddr" "$lport")"
    rstr="$(format_host_port "$host" "$tport")"
    case "$type" in
        tcp)           printf '%s. [TCP]        %s  %s -> %s\n' "$idx" "$name" "$lstr" "$rstr";;
        udp)           printf '%s. [UDP]        %s  %s -> %s\n' "$idx" "$name" "$lstr" "$rstr";;
        tcp_udp)       printf '%s. [TCP+UDP]    %s  %s -> %s\n' "$idx" "$name" "$lstr" "$rstr";;
        tunnel_server) printf '%s. [隧道服务端] %s  %s (%s%s) -> %s\n' "$idx" "$name" "$lstr" "$tr" "${ws_path:+ $ws_path}" "$rstr";;
        tunnel_client) printf '%s. [隧道客户端] %s  %s -> %s (%s%s)\n' "$idx" "$name" "$lstr" "$rstr" "$tr" "${sni:+ sni=$sni}";;
    esac
}

list_tasks() {
    local i=1 name type laddr lport host tport transport secure sni ws_path ws_host cert key
    [ -s "$DB_FILE" ] || { echo "📭 没有任务。"; return 1; }

    while IFS='|' read -r name type laddr lport host tport transport secure sni ws_path ws_host cert key || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        format_task_line "$i" "$name" "$type" "$laddr" "$lport" "$host" "$tport" "$transport" "$sni" "$ws_path"
        i=$((i+1))
    done < "$DB_FILE"
}

name_by_index() {
    local want="$1" i=1 name
    [[ "$want" =~ ^[0-9]+$ ]] || return 1
    while IFS='|' read -r name _ || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        [ "$i" -eq "$want" ] && { printf '%s' "$name"; return 0; }
        i=$((i+1))
    done < "$DB_FILE"
    return 1
}

read_transport() {
    local x
    echo "1. TLS" >&2
    echo "2. WebSocket (WS)" >&2
    echo "3. WebSocket over TLS (WSS)" >&2
    read -r -p "选择传输方式: " x
    case "$x" in
        1) echo tls;;
        2) echo ws;;
        3) echo wss;;
        *) return 1;;
    esac
}

choose_transport() {
    local current="$1" x
    echo "当前传输方式：${current:-未设置}" >&2
    echo "1. TLS" >&2
    echo "2. WebSocket (WS)" >&2
    echo "3. WebSocket over TLS (WSS)" >&2
    read -r -p "选择传输方式 [保持 ${current}]: " x
    case "$x" in
        "") SELECTED_TRANSPORT="$current";;
        1) SELECTED_TRANSPORT=tls;;
        2) SELECTED_TRANSPORT=ws;;
        3) SELECTED_TRANSPORT=wss;;
        *) return 1;;
    esac
}

create_task() {
    init_dirs
    echo "========== 新建任务 =========="
    echo "1. TCP 本地转发"
    echo "2. UDP 本地转发"
    echo "3. TCP+UDP 双协议本地转发"
    echo "4. 隧道服务端（TLS / WS / WSS 解密入口）"
    echo "5. 隧道客户端（TLS / WS / WSS 加密出口）"

    local choice name type proto laddr lport host tport transport secure sni ws_path ws_host cert key x
    read -r -p "选择 (1-5): " choice
    case "$choice" in
        1) type="tcp";;
        2) type="udp";;
        3) type="tcp_udp";;
        4) type="tunnel_server";;
        5) type="tunnel_client";;
        *) echo "❌ 无效选择。"; return 1;;
    esac

    read -r -p "任务名称: " name
    valid_name "$name" || { echo "❌ 名称只能使用字母、数字、_、-"; return 1; }
    valid_db_value "$name" || { echo "❌ 名称包含不允许的字符。"; return 1; }
    name_exists "$name" && { echo "❌ 名称已存在。"; return 1; }

    read -r -p "本机监听地址（0.0.0.0 或 ::）[0.0.0.0]: " laddr
    laddr="$(normalize_listen_addr "${laddr:-0.0.0.0}")"
    valid_listen_addr "$laddr" || { echo "❌ 监听地址无效。"; return 1; }

    proto="$(type_proto "$type")"
    choose_listen_port "本机监听端口" "$proto" || return 1
    lport="$SELECTED_PORT"

    transport=""; secure="false"; sni=""; ws_path=""; ws_host=""; cert=""; key=""

    case "$type" in
        tcp|udp|tcp_udp)
            read -r -p "目标地址（IP 或域名）: " host
            read -r -p "目标端口: " tport
            valid_db_value "$host" && [ -n "$host" ] || { echo "❌ 目标地址不能为空且不能含 | 或换行符。"; return 1; }
            valid_port "$tport" || { echo "❌ 目标端口无效。"; return 1; }
            ;;
        tunnel_server)
            read -r -p "解密后转发的后端目标地址 [127.0.0.1]: " host
            host="${host:-127.0.0.1}"
            read -r -p "解密后转发的后端目标端口: " tport
            valid_db_value "$host" && [ -n "$host" ] || { echo "❌ 目标地址无效。"; return 1; }
            valid_port "$tport" || { echo "❌ 目标端口无效。"; return 1; }

            transport="$(read_transport)" || { echo "❌ 传输方式选择无效。"; return 1; }
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                read -r -p "WS Path [/ws]: " ws_path
                ws_path="${ws_path:-/ws}"
                [[ "$ws_path" == /* ]] || ws_path="/$ws_path"
                valid_transport_val "$ws_path" || { echo "❌ WS Path 不能包含 ; 或 |"; return 1; }
                read -r -p "WS Host [localhost]: " ws_host
                ws_host="${ws_host:-localhost}"
                valid_transport_val "$ws_host" || { echo "❌ WS Host 不能包含 ; 或 |"; return 1; }
            fi
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                echo "ℹ️ 提示：提供证书+私钥则使用正式证书；两者都留空则由 Realm 按 ServerName 自动签发自签证书。"
                read -r -p "证书文件路径（可留空）: " cert
                read -r -p "私钥文件路径（可留空）: " key
                valid_transport_val "$cert" && valid_transport_val "$key" || { echo "❌ 证书/私钥路径不能包含 ; 或 |"; return 1; }
                if { [ -n "$cert" ] && [ -z "$key" ]; } || { [ -z "$cert" ] && [ -n "$key" ]; }; then
                    echo "❌ 证书和私钥必须同时提供，或同时留空。"
                    return 1
                fi
                if [ -z "$cert" ]; then
                    read -r -p "自签证书 ServerName [${ws_host:-localhost}]: " sni
                    sni="${sni:-${ws_host:-localhost}}"
                    valid_transport_val "$sni" || { echo "❌ ServerName 不能包含 ; 或 |"; return 1; }
                fi
            fi
            ;;
        tunnel_client)
            read -r -p "远端隧道服务端地址（IP 或域名）: " host
            read -r -p "远端隧道服务端端口: " tport
            valid_db_value "$host" && [ -n "$host" ] || { echo "❌ 远端地址不能为空且不能含 | 或换行符。"; return 1; }
            valid_port "$tport" || { echo "❌ 远端端口无效。"; return 1; }

            transport="$(read_transport)" || { echo "❌ 传输方式选择无效。"; return 1; }
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                read -r -p "WS Path [/ws]: " ws_path
                ws_path="${ws_path:-/ws}"
                [[ "$ws_path" == /* ]] || ws_path="/$ws_path"
                valid_transport_val "$ws_path" || { echo "❌ WS Path 不能包含 ; 或 |"; return 1; }
                read -r -p "WS Host [${host}]: " ws_host
                ws_host="${ws_host:-$host}"
                valid_transport_val "$ws_host" || { echo "❌ WS Host 不能包含 ; 或 |"; return 1; }
            fi
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                read -r -p "验证服务器证书？(y/n，默认 n，即开启 insecure): " x
                is_yes "$x" && secure="true" || secure="false"
                read -r -p "TLS SNI [${ws_host:-$host}]: " sni
                sni="${sni:-${ws_host:-$host}}"
                valid_transport_val "$sni" || { echo "❌ SNI 不能包含 ; 或 |"; return 1; }
            fi
            ;;
    esac

    local db_tmp
    db_tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    if ! cat "$DB_FILE" > "$db_tmp" || ! printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$name" "$type" "$laddr" "$lport" "$host" "$tport" "$transport" "$secure" "$sni" "$ws_path" "$ws_host" "$cert" "$key" >> "$db_tmp" || ! chmod 600 "$db_tmp"; then
        rm -f "$db_tmp"; echo "❌ 写入任务数据库临时文件失败，原数据库未改变。"; return 1
    fi
    snapshot_db || { rm -f "$db_tmp"; return 1; }
    if ! mv -f "$db_tmp" "$DB_FILE"; then
        rm -f "$db_tmp"; restore_db_snapshot || true; discard_db_snapshot
        echo "❌ 数据库原子替换失败。"; return 1
    fi
    apply_toml
}

edit_task() {
    list_tasks || return 0

    local n name line tmp x
    local old_name type old_laddr old_lport host tport transport secure sni ws_path ws_host cert key
    local new_name new_type new_laddr new_lport new_host new_tport
    local new_transport new_secure new_sni new_ws_path new_ws_host new_cert new_key
    local cur_name cur_type cur_laddr cur_lport cur_host cur_tport cur_tr cur_sec cur_sni cur_path cur_wsh cur_cert cur_key
    local db_write_failed=0

    read -r -p "选择要编辑的任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效的任务编号。"; return 1; }

    line="$(awk -F'|' -v n="$name" '$1==n{print; exit}' "$DB_FILE")"
    [ -n "$line" ] || { echo "❌ 找不到任务记录。"; return 1; }

    IFS='|' read -r old_name type old_laddr old_lport host tport transport secure sni ws_path ws_host cert key <<< "$line"

    new_type="$type"
    new_transport="$transport"; new_secure="$secure"; new_sni="$sni"
    new_ws_path="$ws_path"; new_ws_host="$ws_host"; new_cert="$cert"; new_key="$key"

    echo
    echo "========== 编辑任务：$old_name（类型：$type） =========="
    read -r -p "任务名称 [${old_name}]: " new_name
    new_name="${new_name:-$old_name}"
    valid_name "$new_name" || { echo "❌ 名称只能使用字母、数字、_、-"; return 1; }
    valid_db_value "$new_name" || { echo "❌ 名称包含不允许的字符。"; return 1; }
    if [ "$new_name" != "$old_name" ] && name_exists "$new_name"; then
        echo "❌ 新名称已被其他任务使用。"
        return 1
    fi

    # 普通转发允许在 tcp / udp / tcp_udp 间切换
    if [ "$type" = "tcp" ] || [ "$type" = "udp" ] || [ "$type" = "tcp_udp" ]; then
        read -r -p "转发协议 (tcp/udp/tcp_udp) [${type}]: " x
        if [ -n "$x" ]; then
            case "$x" in
                tcp|udp|tcp_udp) new_type="$x";;
                *) echo "❌ 无效协议，只能为 tcp / udp / tcp_udp。"; return 1;;
            esac
        fi
    fi

    read -r -p "本机监听地址 [${old_laddr}]: " new_laddr
    new_laddr="$(normalize_listen_addr "${new_laddr:-$old_laddr}")"
    valid_listen_addr "$new_laddr" || { echo "❌ 监听地址无效。"; return 1; }

    choose_listen_port "本机监听端口" "$(type_proto "$new_type")" "$old_name" "$old_lport" "$(type_proto "$type")" || return 1
    new_lport="$SELECTED_PORT"

    read -r -p "目标地址 [${host}]: " new_host
    new_host="${new_host:-$host}"
    valid_db_value "$new_host" && [ -n "$new_host" ] || { echo "❌ 目标地址无效。"; return 1; }

    read -r -p "目标端口 [${tport}]: " new_tport
    new_tport="${new_tport:-$tport}"
    valid_port "$new_tport" || { echo "❌ 目标端口无效。"; return 1; }

    case "$new_type" in
        tunnel_server)
            choose_transport "$transport" || { echo "❌ 选择无效。"; return 1; }
            new_transport="$SELECTED_TRANSPORT"
            if [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "WS Path [${ws_path:-/ws}]: " new_ws_path
                new_ws_path="${new_ws_path:-${ws_path:-/ws}}"
                [[ "$new_ws_path" == /* ]] || new_ws_path="/$new_ws_path"
                valid_transport_val "$new_ws_path" || { echo "❌ WS Path 不能包含 ; 或 |"; return 1; }
                read -r -p "WS Host [${ws_host:-localhost}]: " new_ws_host
                new_ws_host="${new_ws_host:-${ws_host:-localhost}}"
                valid_transport_val "$new_ws_host" || { echo "❌ WS Host 不能包含 ; 或 |"; return 1; }
            else
                new_ws_path=""; new_ws_host=""
            fi
            if [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; then
                echo "ℹ️ 留空保持原值；输入 '-' 可清空证书改用自签 ServerName。"
                read -r -p "证书文件路径 [${cert:-无}]: " x
                if [ "$x" = "-" ]; then new_cert=""
                elif [ -n "$x" ]; then new_cert="$x"; fi
                read -r -p "私钥文件路径 [${key:-无}]: " x
                if [ "$x" = "-" ]; then new_key=""
                elif [ -n "$x" ]; then new_key="$x"; fi
                valid_transport_val "$new_cert" && valid_transport_val "$new_key" || { echo "❌ 路径不能包含 ; 或 |"; return 1; }
                if { [ -n "$new_cert" ] && [ -z "$new_key" ]; } || { [ -z "$new_cert" ] && [ -n "$new_key" ]; }; then
                    echo "❌ 证书和私钥必须同时提供或同时留空。"
                    return 1
                fi
                if [ -z "$new_cert" ]; then
                    read -r -p "自签证书 ServerName [${sni:-${new_ws_host:-localhost}}]: " new_sni
                    new_sni="${new_sni:-${sni:-${new_ws_host:-localhost}}}"
                    valid_transport_val "$new_sni" || { echo "❌ ServerName 不能包含 ; 或 |"; return 1; }
                else
                    new_sni=""
                fi
            else
                new_cert=""; new_key=""; new_sni=""
            fi
            ;;
        tunnel_client)
            choose_transport "$transport" || { echo "❌ 选择无效。"; return 1; }
            new_transport="$SELECTED_TRANSPORT"
            if [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "WS Path [${ws_path:-/ws}]: " new_ws_path
                new_ws_path="${new_ws_path:-${ws_path:-/ws}}"
                [[ "$new_ws_path" == /* ]] || new_ws_path="/$new_ws_path"
                valid_transport_val "$new_ws_path" || { echo "❌ WS Path 不能包含 ; 或 |"; return 1; }
                read -r -p "WS Host [${ws_host:-$new_host}]: " new_ws_host
                new_ws_host="${new_ws_host:-${ws_host:-$new_host}}"
                valid_transport_val "$new_ws_host" || { echo "❌ WS Host 不能包含 ; 或 |"; return 1; }
            else
                new_ws_path=""; new_ws_host=""
            fi
            if [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "验证服务器证书？(y/n，当前 ${secure:-false}): " x
                if [ -n "$x" ]; then
                    is_yes "$x" && new_secure="true" || new_secure="false"
                fi
                read -r -p "TLS SNI [${sni:-${new_ws_host:-$new_host}}]: " new_sni
                new_sni="${new_sni:-${sni:-${new_ws_host:-$new_host}}}"
                valid_transport_val "$new_sni" || { echo "❌ SNI 不能包含 ; 或 |"; return 1; }
            else
                new_secure="false"; new_sni=""
            fi
            ;;
    esac

    echo
    echo "========== 修改预览 =========="
    echo "名称：$old_name -> $new_name"
    echo "类型：$type -> $new_type"
    echo "监听：$(format_host_port "$old_laddr" "$old_lport") -> $(format_host_port "$new_laddr" "$new_lport")"
    echo "目标：$(format_host_port "$host" "$tport") -> $(format_host_port "$new_host" "$new_tport")"
    if [ "$new_type" = "tunnel_server" ] || [ "$new_type" = "tunnel_client" ]; then
        echo "传输：$transport -> $new_transport"
        [ "$new_type" = "tunnel_client" ] && { [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; } && \
            echo "证书校验：${secure:-false} -> $new_secure，SNI：${sni:-无} -> ${new_sni:-无}"
        [ "$new_type" = "tunnel_server" ] && { [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; } && \
            echo "证书：${cert:-自签(${sni:-无})} -> ${new_cert:-自签(${new_sni:-无})}"
        { [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ]; } && \
            echo "WS：host=${new_ws_host} path=${new_ws_path}"
    fi
    confirm "确认保存并应用？" || { echo "已取消，未修改任务。"; return 0; }

    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        IFS='|' read -r cur_name cur_type cur_laddr cur_lport cur_host cur_tport cur_tr cur_sec cur_sni cur_path cur_wsh cur_cert cur_key <<< "$line"
        if [ "$cur_name" = "$old_name" ]; then
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$new_name" "$new_type" "$new_laddr" "$new_lport" "$new_host" "$new_tport" \
                "$new_transport" "$new_secure" "$new_sni" "$new_ws_path" "$new_ws_host" "$new_cert" "$new_key" >> "$tmp" || { db_write_failed=1; break; }
        else
            printf '%s\n' "$line" >> "$tmp" || { db_write_failed=1; break; }
        fi
    done < "$DB_FILE"

    if [ "$db_write_failed" -eq 1 ] || ! chmod 600 "$tmp"; then
        rm -f "$tmp"; echo "❌ 写入临时任务数据库失败，原数据库未改变。"; return 1
    fi
    snapshot_db || { rm -f "$tmp"; return 1; }
    if ! mv -f "$tmp" "$DB_FILE"; then
        rm -f "$tmp"; restore_db_snapshot || true; discard_db_snapshot
        echo "❌ 数据库原子替换失败。"; return 1
    fi
    apply_toml
}

delete_task() {
    list_tasks || return 0
    local n name tmp
    read -r -p "删除任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效的任务编号。"; return 1; }
    confirm "确认删除 [$name]？" || return 0
    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    if ! awk -F'|' -v n="$name" '$1!=n{print}' "$DB_FILE" > "$tmp"; then
        rm -f "$tmp"; echo "❌ 生成删除后的数据库失败，原数据库未改变。"; return 1
    fi
    if ! chmod 600 "$tmp"; then rm -f "$tmp"; return 1; fi
    snapshot_db || { rm -f "$tmp"; return 1; }
    if ! mv -f "$tmp" "$DB_FILE"; then
        rm -f "$tmp"; restore_db_snapshot || true; discard_db_snapshot
        echo "❌ 数据库原子替换失败。"; return 1
    fi
    apply_toml
}

# ---------------- 节点查找（基于 config.toml） ----------------
search_nodes() {
    local keyword matched_file count=0
    local name type laddr lport host tport transport secure sni ws_path ws_host cert key

    [ -f "$CONFIG_FILE" ] || { echo "❌ Realm 配置文件不存在：$CONFIG_FILE"; return 1; }
    read -r -p "请输入查询关键字（任务名 / IP / 域名 / 端口 / 传输参数）: " keyword
    [ -n "$keyword" ] || { echo "❌ 查询关键字不能为空。"; return 1; }

    matched_file="$(mktemp "$CONFIG_DIR/node-search.XXXXXX")" || return 1

    # 按 [[endpoints]] 分块扫描，任一字段（含 # task: 注释）命中即记录任务名或监听地址
    awk -v query="$keyword" '
        BEGIN { q = tolower(query); pending_task = ""; task = ""; listen = ""; matched = 0; in_ep = 0 }
        function flush_ep() {
            if (!in_ep) return
            if (matched) {
                if (task != "") print "NAME|" task
                else if (listen != "") print "LISTEN|" listen
            }
            task = ""; listen = ""; matched = 0; in_ep = 0
        }
        /^[[:space:]]*#[[:space:]]*task:[[:space:]]*/ {
            line = $0
            sub(/^[[:space:]]*#[[:space:]]*task:[[:space:]]*/, "", line)
            sub(/[[:space:]]*\|.*$/, "", line)
            sub(/[[:space:]]*$/, "", line)
            pending_task = line
            next
        }
        /^[[:space:]]*\[\[endpoints\]\]/ {
            flush_ep()
            in_ep = 1
            task = pending_task
            pending_task = ""
            if (task != "" && index(tolower(task), q) > 0) matched = 1
            next
        }
        /^[[:space:]]*\[[^[]/ && !/^[[:space:]]*\[endpoints\.network\]/ {
            flush_ep()
            pending_task = ""
            next
        }
        in_ep {
            if (index(tolower($0), q) > 0) matched = 1
            if ($0 ~ /^[[:space:]]*listen[[:space:]]*=/) {
                v = $0
                sub(/^[^=]*=[[:space:]]*/, "", v)
                gsub(/"/, "", v)
                sub(/[[:space:]]*(#.*)?$/, "", v)
                listen = v
            }
        }
        END { flush_ep() }
    ' "$CONFIG_FILE" > "$matched_file"

    if [ ! -s "$matched_file" ]; then
        rm -f "$matched_file"
        echo "📭 没有找到包含关键字 [$keyword] 的配置节点。"
        return 0
    fi

    echo
    echo "========== 查找结果 =========="
    while IFS='|' read -r name type laddr lport host tport transport secure sni ws_path ws_host cert key || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        local lstr
        lstr="$(format_host_port "$laddr" "$lport")"
        if grep -Fxq -- "NAME|$name" "$matched_file" || grep -Fxq -- "LISTEN|$lstr" "$matched_file"; then
            count=$((count + 1))
            format_task_line "$count" "$name" "$type" "$laddr" "$lport" "$host" "$tport" "$transport" "$sni" "$ws_path"
        fi
    done < "$DB_FILE"

    rm -f "$matched_file"
    if [ "$count" -eq 0 ]; then
        echo "📭 配置中存在匹配节点，但任务数据库中没有对应任务记录（可运行菜单 12 同步导入）。"
    else
        echo
        echo "共找到 $count 个匹配节点。"
    fi
}

# ---------------- 备份工具 ----------------
backup_file() {
    local f="$1" ts bak
    [ -f "$f" ] || return 0
    ts="$(date +%Y%m%d%H%M%S 2>/dev/null || echo unknown)"
    bak="${f}.bak.${ts}"
    cp -a "$f" "$bak" || return 1
    chmod 600 "$bak" || { rm -f "$bak"; return 1; }
    printf '%s' "$bak"
}

# ---------------- Realm TOML 解析（菜单 12 扫描校验导入） ----------------
# 输出中间格式：task_hint|listen|remote|listen_tr|remote_tr|no_tcp|use_udp|extra_remotes_flag
parse_config_toml() {
    local cfg="$1" out="$2"
    [ -f "$cfg" ] || return 1
    awk '
        function trim(v) {
            sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
            return v
        }
        function unquote(v) {
            v = trim(v)
            # 去掉行尾注释（简单处理不在引号内的 #）
            if (substr(v, 1, 1) == "\"") {
                v = substr(v, 2)
                sub(/"[ \t]*(#.*)?$/, "", v)
            } else {
                sub(/[ \t]*#.*$/, "", v)
                v = trim(v)
            }
            gsub(/\\"/, "\"", v)
            gsub(/\\\\/, "\\", v)
            return v
        }
        function reset_ep() {
            ep_task = ""; ep_listen = ""; ep_remote = ""
            ep_ltr = ""; ep_rtr = ""
            ep_notcp = ""; ep_udp = ""; ep_extra = 0
            in_ep = 0; in_ep_net = 0
        }
        function flush_ep() {
            if (!in_ep) return
            nt = (ep_notcp != "" ? ep_notcp : g_notcp)
            uu = (ep_udp != "" ? ep_udp : g_udp)
            print ep_task "|" ep_listen "|" ep_remote "|" ep_ltr "|" ep_rtr "|" nt "|" uu "|" ep_extra
            reset_ep()
        }
        BEGIN {
            g_notcp = "false"; g_udp = "false"
            section = ""; pending_task = ""
            reset_ep()
        }
        /^[ \t]*#[ \t]*task:[ \t]*/ {
            t = $0
            sub(/^[ \t]*#[ \t]*task:[ \t]*/, "", t)
            sub(/[ \t]*\|.*$/, "", t)
            pending_task = trim(t)
            next
        }
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        /^[ \t]*\[\[endpoints\]\]/ {
            flush_ep()
            section = "endpoints"
            in_ep = 1; in_ep_net = 0
            ep_task = pending_task; pending_task = ""
            next
        }
        /^[ \t]*\[endpoints\.network\]/ {
            if (in_ep) in_ep_net = 1
            next
        }
        /^[ \t]*\[network\]/ {
            flush_ep()
            section = "network"; pending_task = ""
            next
        }
        /^[ \t]*\[/ {
            flush_ep()
            section = "other"; pending_task = ""
            next
        }
        {
            line = $0
            if (section == "network") {
                if (line ~ /^[ \t]*no_tcp[ \t]*=/) { sub(/^[^=]*=/, "", line); g_notcp = tolower(unquote(line)) }
                else if (line ~ /^[ \t]*use_udp[ \t]*=/) { sub(/^[^=]*=/, "", line); g_udp = tolower(unquote(line)) }
                next
            }
            if (!in_ep) next
            if (in_ep_net) {
                if (line ~ /^[ \t]*no_tcp[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_notcp = tolower(unquote(line)) }
                else if (line ~ /^[ \t]*use_udp[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_udp = tolower(unquote(line)) }
                next
            }
            if (line ~ /^[ \t]*listen[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_listen = unquote(line); next }
            if (line ~ /^[ \t]*remote[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_remote = unquote(line); next }
            if (line ~ /^[ \t]*listen_transport[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_ltr = unquote(line); next }
            if (line ~ /^[ \t]*remote_transport[ \t]*=/) { sub(/^[^=]*=/, "", line); ep_rtr = unquote(line); next }
            if (line ~ /^[ \t]*extra_remotes[ \t]*=/) { ep_extra = 1; next }
            if (line ~ /^[ \t]*network[ \t]*=[ \t]*\{/) {
                if (match(line, /no_tcp[ \t]*=[ \t]*(true|false)/)) {
                    s = substr(line, RSTART, RLENGTH); sub(/^[^=]*=[ \t]*/, "", s); ep_notcp = tolower(s)
                }
                if (match(line, /use_udp[ \t]*=[ \t]*(true|false)/)) {
                    s = substr(line, RSTART, RLENGTH); sub(/^[^=]*=[ \t]*/, "", s); ep_udp = tolower(s)
                }
                next
            }
        }
        END { flush_ep() }
    ' "$cfg" > "$out"
}

# 解析 kaminari transport 字符串
# 设置全局：P_TR P_SECURE P_SNI P_WS_PATH P_WS_HOST P_CERT P_KEY
parse_kaminari_transport() {
    local raw="$1" dir="$2"
    local has_ws=0 has_tls=0 has_insecure=0 tok k v
    P_TR=""; P_SECURE="true"; P_SNI=""; P_WS_PATH=""; P_WS_HOST=""; P_CERT=""; P_KEY=""

    local old_ifs="$IFS"
    IFS=';'
    for tok in $raw; do
        tok="${tok#"${tok%%[![:space:]]*}"}"
        tok="${tok%"${tok##*[![:space:]]}"}"
        [ -n "$tok" ] || continue
        case "$tok" in
            ws) has_ws=1;;
            tls) has_tls=1;;
            insecure) has_insecure=1;;
            *=*)
                k="${tok%%=*}"; v="${tok#*=}"
                case "$k" in
                    host) P_WS_HOST="$v";;
                    path) P_WS_PATH="$v";;
                    sni|servername) P_SNI="$v";;
                    cert) P_CERT="$v";;
                    key) P_KEY="$v";;
                esac
                ;;
        esac
    done
    IFS="$old_ifs"

    if [ "$has_ws" -eq 1 ] && [ "$has_tls" -eq 1 ]; then P_TR="wss"
    elif [ "$has_ws" -eq 1 ]; then P_TR="ws"
    elif [ "$has_tls" -eq 1 ]; then P_TR="tls"
    else return 1; fi

    if [ "$dir" = "client" ]; then
        [ "$has_insecure" -eq 1 ] && P_SECURE="false" || P_SECURE="true"
    else
        P_SECURE="false"
    fi
    return 0
}

build_realm_import_db() {
    local parsed="$1" out="$2" issues="$3"
    local task_hint listen_raw remote_raw ltr rtr no_tcp use_udp extra_flag
    local l_parsed r_parsed laddr lport rhost rport task type proto tr_dir tr_raw
    : > "$out"; : > "$issues"
    IMPORT_VALID=0; IMPORT_INVALID=0; IMPORT_WARNINGS=0

    declare -A seen_name=() seen_tcp_port=() seen_udp_port=()
    local seq=0

    while IFS='|' read -r task_hint listen_raw remote_raw ltr rtr no_tcp use_udp extra_flag || [ -n "$listen_raw$remote_raw$task_hint" ]; do
        seq=$((seq + 1))
        [ -n "$listen_raw" ] || { echo "❌ 第 $seq 条 endpoint：缺少 listen，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue; }
        [ -n "$remote_raw" ] || { echo "❌ 第 $seq 条 endpoint（listen=$listen_raw）：缺少 remote，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue; }

        l_parsed="$(parse_host_port "$listen_raw")" || {
            echo "❌ 第 $seq 条 endpoint：listen [$listen_raw] 格式无效，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        }
        laddr="$(normalize_listen_addr "${l_parsed%%|*}")"
        lport="${l_parsed##*|}"

        r_parsed="$(parse_host_port "$remote_raw")" || {
            echo "❌ 第 $seq 条 endpoint（listen=$listen_raw）：remote [$remote_raw] 格式无效，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        }
        rhost="${r_parsed%%|*}"; rport="${r_parsed##*|}"

        # 确定任务名
        task="$task_hint"
        if [ -z "$task" ] || ! valid_name "$task"; then
            if [ -n "$task_hint" ]; then
                echo "⚠️ 第 $seq 条 endpoint：原名称 [$task_hint] 不合法，将自动重命名。" >> "$issues"
                IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
            fi
            task="ep_${lport}"
        fi
        local base_task="$task" suffix=2
        while [ -n "${seen_name[$task]:-}" ]; do
            task="${base_task}_${suffix}"
            suffix=$((suffix + 1))
        done
        if [ -n "$task_hint" ] && [ "$task" != "$task_hint" ]; then
            echo "⚠️ 任务重名，已将第 $seq 条规范命名为 [$task]。" >> "$issues"
            IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
        fi

        if [ "$extra_flag" = "1" ]; then
            echo "⚠️ 任务 [$task]：包含 extra_remotes 负载均衡字段，本脚本仅保留主 remote，重新生成后将丢弃。" >> "$issues"
            IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
        fi

        # 判定类型与传输
        if [ -n "$ltr" ] && [ -n "$rtr" ]; then
            echo "❌ 任务 [$task]：同时设置了 listen_transport 和 remote_transport，本脚本不支持单条双向隧道，跳过。" >> "$issues"
            IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        elif [ -n "$ltr" ]; then
            type="tunnel_server"; tr_dir="server"; tr_raw="$ltr"
        elif [ -n "$rtr" ]; then
            type="tunnel_client"; tr_dir="client"; tr_raw="$rtr"
        else
            if [ "$no_tcp" = "true" ] && [ "$use_udp" = "true" ]; then type="udp"
            elif [ "$use_udp" = "true" ]; then type="tcp_udp"
            else type="tcp"; fi
            tr_dir=""; tr_raw=""
        fi

        proto="$(type_proto "$type")"
        if { [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; } && [ -n "${seen_tcp_port[$lport]:-}" ]; then
            echo "❌ 任务 [$task]：TCP 监听端口 $lport 与 [${seen_tcp_port[$lport]}] 冲突，跳过。" >> "$issues"
            IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi
        if { [ "$proto" = "udp" ] || [ "$proto" = "both" ]; } && [ -n "${seen_udp_port[$lport]:-}" ]; then
            echo "❌ 任务 [$task]：UDP 监听端口 $lport 与 [${seen_udp_port[$lport]}] 冲突，跳过。" >> "$issues"
            IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi

        P_TR=""; P_SECURE="false"; P_SNI=""; P_WS_PATH=""; P_WS_HOST=""; P_CERT=""; P_KEY=""
        if [ -n "$tr_raw" ]; then
            if ! parse_kaminari_transport "$tr_raw" "$tr_dir"; then
                echo "❌ 任务 [$task]：传输参数 [$tr_raw] 无法解析（仅支持 tls/ws/wss），跳过。" >> "$issues"
                IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
            fi
        fi

        seen_name["$task"]=1
        { [ "$proto" = "tcp" ] || [ "$proto" = "both" ]; } && seen_tcp_port["$lport"]="$task"
        { [ "$proto" = "udp" ] || [ "$proto" = "both" ]; } && seen_udp_port["$lport"]="$task"

        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$task" "$type" "$laddr" "$lport" "$rhost" "$rport" "$P_TR" "$P_SECURE" "$P_SNI" "$P_WS_PATH" "$P_WS_HOST" "$P_CERT" "$P_KEY" >> "$out"
        IMPORT_VALID=$((IMPORT_VALID+1))
    done < "$parsed"
}

scan_validate_import() {
    init_dirs
    local db_count=0 config_exists=0
    [ -f "$CONFIG_FILE" ] && config_exists=1
    if [ -s "$DB_FILE" ]; then
        db_count="$(awk -F'|' 'NF>0 && $1!="" {c++} END{print c+0}' "$DB_FILE")"
    fi

    echo "========== 扫描校验并导入配置 =========="
    echo "配置文件：$CONFIG_FILE $([ "$config_exists" -eq 1 ] && echo "（存在）" || echo "（不存在）")"
    echo "任务数据库：$DB_FILE（$db_count 条任务）"
    echo

    # 情况 1：两者都空
    if [ "$config_exists" -eq 0 ] && [ "$db_count" -eq 0 ]; then
        echo "📭 配置文件和任务数据库都为空，没有可导入的内容。"
        if confirm "现在新建任务？"; then
            create_task
        else
            echo "已取消，可稍后用菜单 4 新建任务。"
        fi
        return 0
    fi

    # 情况 3：只有 .registry.db、没有 config.toml —— 不做任何操作
    if [ "$config_exists" -eq 0 ] && [ "$db_count" -gt 0 ]; then
        echo "⚠️ 只有任务数据库、没有配置文件，按规则不执行任何操作。"
        echo "   数据库中有 $db_count 条任务，但没有 config.toml 可作校验基准。"
        echo "   请先清空任务数据库再新建任务："
        echo "   1) 确认不需要后执行：rm -f $DB_FILE"
        echo "   2) 再用菜单 4 新建任务（或用菜单 13 从 GOST 迁移）。"
        list_tasks || true
        return 0
    fi

    # 情况 2 / 情况 4：config.toml 存在
    local workdir parsed_file import_file issues_file parsed_eps=0
    workdir="$(mktemp -d /tmp/realm-scan.XXXXXX)" || return 1
    track_temp_dir "$workdir"
    parsed_file="$workdir/parsed.tsv"
    import_file="$workdir/import.db"
    issues_file="$workdir/issues.txt"

    echo "🔍 正在校验 config.toml..."
    if ! validate_config_file "$CONFIG_FILE" 1; then
        echo "❌ config.toml 未通过校验，无法安全导入，已停止，未做任何修改。"
        rm -rf "$workdir"
        return 1
    fi
    echo "✅ config.toml 校验通过。"

    parse_config_toml "$CONFIG_FILE" "$parsed_file"
    parsed_eps="$(awk 'NF>0{c++} END{print c+0}' "$parsed_file")"
    if [ "$parsed_eps" -eq 0 ]; then
        echo "📭 config.toml 中没有可解析的 [[endpoints]]，未做任何修改。"
        rm -rf "$workdir"
        [ "$db_count" -eq 0 ] && confirm "现在新建任务？" && create_task
        return 0
    fi

    build_realm_import_db "$parsed_file" "$import_file" "$issues_file"
    local valid="$IMPORT_VALID" invalid="$IMPORT_INVALID" warnings="$IMPORT_WARNINGS"

    echo
    echo "========== 扫描结果 =========="
    echo "配置中解析到转发项：$parsed_eps 个"
    echo "可导入：$valid 个；跳过（不可修复）：$invalid 个；警告（可自动规范）：$warnings 个"
    if [ -s "$issues_file" ]; then
        echo "---- 问题清单 ----"
        cat "$issues_file"
        echo "------------------"
    else
        echo "✅ 未发现不规范项。"
    fi
    if [ "$db_count" -gt 0 ]; then
        echo "⚠️ 注意：导入将覆盖任务数据库，现有 $db_count 条任务内容不留存。"
        echo "   现有任务："
        list_tasks || true
    fi
    if [ "$valid" -eq 0 ]; then
        echo "❌ 没有可导入的任务，未做任何修改。"
        rm -rf "$workdir"
        return 1
    fi

    if ! confirm "确认按上述结果规范配置并导入任务数据库？"; then
        echo "已取消，未做任何修改。"
        rm -rf "$workdir"
        return 0
    fi

    local bak_cfg="" bak_db=""
    bak_cfg="$(backup_file "$CONFIG_FILE")" || { echo "❌ 备份配置文件失败。"; rm -rf "$workdir"; return 1; }
    [ "$db_count" -gt 0 ] && { bak_db="$(backup_file "$DB_FILE")" || { echo "❌ 备份数据库失败。"; rm -rf "$workdir"; return 1; }; }
    echo "💾 已备份："
    [ -n "$bak_cfg" ] && echo "   配置：$bak_cfg"
    [ -n "$bak_db" ] && echo "   数据库：$bak_db"

    snapshot_db || { echo "❌ 快照数据库失败。"; rm -rf "$workdir"; return 1; }
    if ! atomic_replace_file "$import_file" "$DB_FILE" 600; then
        restore_db_snapshot || true; discard_db_snapshot
        echo "❌ 导入数据库原子替换失败，原数据库保持不变。"
        rm -rf "$workdir"; return 1
    fi

    if ! apply_toml; then
        echo "❌ 导入后校验/启动失败，已回滚恢复旧配置和旧数据库。"
        echo "   手动备份仍在：$bak_cfg${bak_db:+，$bak_db}"
        rm -rf "$workdir"
        return 1
    fi
    rm -rf "$workdir"

    echo
    echo "========== 导入后校验 =========="
    local after_count=0
    [ -s "$DB_FILE" ] && after_count="$(awk -F'|' 'NF>0 && $1!="" {c++} END{print c+0}' "$DB_FILE")"
    if [ "$after_count" -ne "$valid" ]; then
        echo "❌ 导入后数据库条数 ($after_count) 与预期 ($valid) 不一致，请检查备份。"
        return 1
    fi
    if ! validate_config_file "$CONFIG_FILE" 0; then
        echo "❌ 导入后 config.toml 未通过校验，请用备份手动恢复。"
        return 1
    fi
    if service_is_active; then
        echo "✅ 导入后校验通过：数据库 $after_count 条，配置校验通过，Realm 🟢 Running"
    else
        echo "✅ 导入后校验通过：数据库 $after_count 条，配置校验通过，Realm 服务未运行（请用菜单 7 启动）"
    fi
    list_tasks || true
}

# ---------------- 从 GOST V3 配置迁移至 Realm（菜单 13） ----------------
# 缩进无关的 GOST V3 YAML 解析器（兼容手写 YAML 与 gost.sh 生成的配置）
# 输出：kind|raw_name|task|addr_raw|handler_type|handler_chain|listener_type|node_name|node_addr|node_count|path|ws_host|cert|key|ca|secure|sni|dialer_type
parse_gost_yaml() {
    local cfg="$1" out="$2"
    [ -f "$cfg" ] || return 1
    awk '
        function trim(v) {
            sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
            if (substr(v, 1, 1) == "\"") v = substr(v, 2)
            if (length(v) > 0 && substr(v, length(v), 1) == "\"") v = substr(v, 1, length(v) - 1)
            sq = sprintf("%c", 39)
            if (substr(v, 1, 1) == sq) v = substr(v, 2)
            if (length(v) > 0 && substr(v, length(v), 1) == sq) v = substr(v, 1, length(v) - 1)
            sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
            return v
        }
        function strip_prefix(n) {
            sub(/^tcp-/, "", n); sub(/^udp-/, "", n)
            sub(/^relay-server-/, "", n); sub(/^relay-client-/, "", n)
            sub(/^chain-/, "", n)
            return n
        }
        function reset_svc() {
            svc_raw = ""; svc_task = ""; svc_addr = ""
            handler_type = ""; handler_chain = ""; listener_type = ""
            node_name = ""; node_addr = ""; node_count = 0
            ws_path = ""; ws_host = ""; cert = ""; key = ""; ca = ""
            secure = ""; sni = ""; dialer_type = ""
            in_nodes = 0; in_handler = 0; in_listener = 0
            in_metadata = 0; in_tls = 0; in_dialer = 0
            svc_ind = -1; in_hops = 0
        }
        function reset_chain() {
            ch_raw = ""; ch_task = ""
            node_name = ""; node_addr = ""; node_count = 0
            ws_path = ""; ws_host = ""; cert = ""; key = ""; ca = ""
            secure = ""; sni = ""; dialer_type = ""
            in_nodes = 0; in_hops = 0; in_metadata = 0; in_tls = 0; in_dialer = 0
            ch_ind = -1
        }
        function flush_svc() {
            if (svc_raw == "") return
            print "service|" svc_raw "|" svc_task "|" svc_addr "|" handler_type "|" handler_chain "|" listener_type "|" node_name "|" node_addr "|" node_count "|" ws_path "|" ws_host "|" cert "|" key "|" ca "|" secure "|" sni "|" dialer_type
            reset_svc()
        }
        function flush_chain() {
            if (ch_raw == "") return
            print "chain|" ch_raw "|" ch_task "|" "" "|" "" "|" "" "|" "" "|" node_name "|" node_addr "|" node_count "|" ws_path "|" ws_host "|" cert "|" key "|" ca "|" secure "|" sni "|" dialer_type
            reset_chain()
        }
        BEGIN { section = ""; reset_svc(); reset_chain(); in_hops = 0 }
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        /^[^ \t-]/ {
            flush_svc(); flush_chain()
            if ($0 ~ /^services:/) section = "services"
            else if ($0 ~ /^chains:/) section = "chains"
            else section = ""
            next
        }
        {
            match($0, /^ */); ind = RLENGTH
            line = $0
            item_ind = (section == "services" ? svc_ind : (section == "chains" ? ch_ind : -1))
            if (section == "services" && (svc_ind == -1 || ind <= svc_ind) && line ~ /^[ \t]*-[ \t]+name:/) {
                flush_svc()
                sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", line)
                svc_raw = trim(line); svc_task = strip_prefix(svc_raw); svc_ind = ind
                next
            }
            if (section == "chains" && (ch_ind == -1 || ind <= ch_ind) && line ~ /^[ \t]*-[ \t]+name:/) {
                flush_chain()
                sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", line)
                ch_raw = trim(line); ch_task = strip_prefix(ch_raw); ch_ind = ind
                next
            }
            if (in_hops && !in_nodes && line ~ /^[ \t]*-[ \t]+name:/) next
            if (in_nodes && ind > item_ind && line ~ /^[ \t]*-[ \t]+name:/) {
                node_count++
                if (node_count == 1) {
                    sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", line)
                    node_name = trim(line)
                    sub(/^target-/, "", node_name); sub(/^node-/, "", node_name)
                }
                next
            }
            if (line ~ /^[ \t]*nodes:[ \t]*$/) { in_nodes = 1; in_handler = 0; in_listener = 0; in_metadata = 0; in_tls = 0; next }
            if (line ~ /^[ \t]*hops:[ \t]*$/) { in_hops = 1; next }
            if (line ~ /^[ \t]*handler:[ \t]*$/) { in_handler = 1; in_listener = 0; in_dialer = 0; in_metadata = 0; in_tls = 0; next }
            if (line ~ /^[ \t]*listener:[ \t]*$/) { in_listener = 1; in_handler = 0; in_metadata = 0; in_tls = 0; next }
            if (line ~ /^[ \t]*forwarder:[ \t]*$/) { in_handler = 0; in_listener = 0; next }
            if (line ~ /^[ \t]*dialer:[ \t]*$/) { in_dialer = 1; in_metadata = 0; in_tls = 0; next }
            if (line ~ /^[ \t]*metadata:[ \t]*$/) { in_metadata = 1; in_tls = 0; next }
            if (line ~ /^[ \t]*tls:[ \t]*$/) { in_tls = 1; in_metadata = 0; next }
            if (line ~ /^[ \t]*type:[ \t]*/) {
                sub(/^[ \t]*type:[ \t]*/, "", line); v = tolower(trim(line))
                if (in_dialer) dialer_type = v
                else if (in_listener) listener_type = v
                else if (in_handler) handler_type = v
                next
            }
            if (line ~ /^[ \t]*addr:[ \t]*/) {
                sub(/^[ \t]*addr:[ \t]*/, "", line); v = trim(line)
                if (in_nodes) { if (node_count == 1) node_addr = v }
                else if (section == "services" && svc_raw != "") svc_addr = v
                next
            }
            if (line ~ /^[ \t]*chain:[ \t]*/) { sub(/^[ \t]*chain:[ \t]*/, "", line); if (in_handler) handler_chain = trim(line); next }
            if (line ~ /^[ \t]*path:[ \t]*/) { sub(/^[ \t]*path:[ \t]*/, "", line); if (in_metadata) ws_path = trim(line); next }
            if (line ~ /^[ \t]*host:[ \t]*/) { sub(/^[ \t]*host:[ \t]*/, "", line); if (in_metadata) ws_host = trim(line); next }
            if (line ~ /^[ \t]*certFile:[ \t]*/) { sub(/^[ \t]*certFile:[ \t]*/, "", line); if (in_tls) cert = trim(line); next }
            if (line ~ /^[ \t]*keyFile:[ \t]*/) { sub(/^[ \t]*keyFile:[ \t]*/, "", line); if (in_tls) key = trim(line); next }
            if (line ~ /^[ \t]*caFile:[ \t]*/) { sub(/^[ \t]*caFile:[ \t]*/, "", line); if (in_tls) ca = trim(line); next }
            if (line ~ /^[ \t]*secure:[ \t]*/) { sub(/^[ \t]*secure:[ \t]*/, "", line); if (in_tls) secure = tolower(trim(line)); next }
            if (line ~ /^[ \t]*serverName:[ \t]*/) { sub(/^[ \t]*serverName:[ \t]*/, "", line); if (in_tls) sni = trim(line); next }
        }
        END { flush_svc(); flush_chain() }
    ' "$cfg" > "$out"
}

restore_gost_state() {
    local was_active="$1" was_enabled="$2" stopped_by_us="$3" disabled_by_us="$4"
    [ -x "$GOST_INITD_DEFAULT" ] || return 0
    if [ "$stopped_by_us" -eq 1 ] && [ "$was_active" -eq 1 ]; then
        "$GOST_INITD_DEFAULT" start >/dev/null 2>&1 || echo "❌ GOST 原运行状态恢复失败，请手动启动 GOST。"
    fi
    if [ "$disabled_by_us" -eq 1 ] && [ "$was_enabled" -eq 1 ]; then
        "$GOST_INITD_DEFAULT" enable >/dev/null 2>&1 || echo "❌ GOST 原开机自启状态恢复失败，请手动 enable。"
    fi
}

gost_service_is_active() {
    if [ -x "$GOST_INITD_DEFAULT" ]; then
        "$GOST_INITD_DEFAULT" running >/dev/null 2>&1 && return 0
    fi
    if command_exists pgrep; then
        pgrep -f "/gost -C " >/dev/null 2>&1 && return 0
    fi
    return 1
}

migrate_from_gost() {
    init_dirs
    echo "========== 从 GOST 配置迁移至 Realm =========="
    local gost_cfg workdir parsed_file raw_realm_db final_db issues_file
    local gost_was_active=0 gost_was_enabled=0 gost_stopped_by_us=0 gost_disabled_by_us=0
    read -r -p "GOST 配置文件路径 [${GOST_CONFIG_DEFAULT}]: " gost_cfg
    gost_cfg="${gost_cfg:-$GOST_CONFIG_DEFAULT}"
    [ -f "$gost_cfg" ] || { echo "❌ GOST 配置文件不存在：$gost_cfg"; return 1; }

    workdir="$(mktemp -d /tmp/realm-migrate.XXXXXX)" || return 1
    track_temp_dir "$workdir"
    parsed_file="$workdir/gost_parsed.tsv"
    raw_realm_db="$workdir/realm_raw.db"
    final_db="$workdir/realm_final.db"
    issues_file="$workdir/issues.txt"
    : > "$raw_realm_db"; : > "$final_db"; : > "$issues_file"

    parse_gost_yaml "$gost_cfg" "$parsed_file"
    local parsed_services=0
    parsed_services="$(awk -F'|' '$1=="service"{c++} END{print c+0}' "$parsed_file")"
    if [ "$parsed_services" -eq 0 ] && [ -x "$GOST_BINARY_DEFAULT" ]; then
        echo "⚠️ 直接解析到 0 个 GOST 服务，尝试通过 GOST 规范输出（-O yaml）二次解析..."
        if "$GOST_BINARY_DEFAULT" -C "$gost_cfg" -O yaml > "$workdir/canonical.yaml" 2>/dev/null && [ -s "$workdir/canonical.yaml" ]; then
            parse_gost_yaml "$workdir/canonical.yaml" "$parsed_file"
            parsed_services="$(awk -F'|' '$1=="service"{c++} END{print c+0}' "$parsed_file")"
        fi
    fi

    if [ "$parsed_services" -eq 0 ]; then
        echo "📭 在 $gost_cfg 中未解析到任何可迁移的服务。"
        rm -rf "$workdir"
        return 1
    fi

    # 读取所有 chain
    declare -A chain_by_task=() chain_by_raw=()
    local kind raw task addr_raw htype hchain ltype node_name node_addr node_count
    local ws_path ws_host cert key ca secure sni dtype
    while IFS='|' read -r kind raw task addr_raw htype hchain ltype node_name node_addr node_count ws_path ws_host cert key ca secure sni dtype || [ -n "$kind" ]; do
        [ "$kind" = "chain" ] || continue
        chain_by_task["$task"]="$node_addr|$dtype|$secure|$sni|$ws_path|$ws_host|$cert|$key|$ca|$node_count"
        chain_by_raw["$raw"]="$task"
    done < "$parsed_file"

    # 阶段 1：逐条映射 GOST 服务到候选 Realm 记录
    # 先缓存在数组，便于自动合并同端口同目标的 TCP + UDP
    local -a cand_lines=()
    local -A tcp_idx_by_key=() udp_idx_by_key=()
    local mig_invalid=0 mig_warn=0 mig_merged=0 has_tunnel=0

    while IFS='|' read -r kind raw task addr_raw htype hchain ltype node_name node_addr node_count ws_path ws_host cert key ca secure sni dtype || [ -n "$kind" ]; do
        [ "$kind" = "service" ] || continue

        # 提取并清理名称
        if [ -z "$task" ] || ! valid_name "$task"; then
            local clean_t
            clean_t="$(printf '%s' "${task:-$raw}" | sed -E 's/[^A-Za-z0-9_-]+/_/g; s/^_+//; s/_+$//')"
            [ -n "$clean_t" ] || clean_t="gost_svc"
            echo "⚠️ GOST 服务 [$raw] 名称不规范，已清理为 [$clean_t]。" >> "$issues_file"
            mig_warn=$((mig_warn + 1))
            task="$clean_t"
        fi

        # 推断 GOST 服务类型
        local svc_type=""
        case "$raw" in
            tcp-*) svc_type="tcp";;
            udp-*) svc_type="udp";;
            relay-server-*) svc_type="relay_server";;
            relay-client-*) svc_type="relay_client";;
        esac
        if [ -z "$svc_type" ]; then
            if [ "$htype" = "relay" ]; then svc_type="relay_server"
            elif [ -n "$hchain" ]; then svc_type="relay_client"
            elif [ "$htype" = "tcp" ] && [ "$ltype" = "tcp" ] && [ -n "$node_addr" ]; then svc_type="tcp"
            elif [ "$htype" = "udp" ] && [ "$ltype" = "udp" ] && [ -n "$node_addr" ]; then svc_type="udp"
            else
                echo "❌ GOST 服务 [$raw]：无法识别类型（handler=$htype, listener=$ltype），跳过。" >> "$issues_file"
                mig_invalid=$((mig_invalid + 1)); continue
            fi
        fi

        # 解析 GOST 监听地址与端口（如 :18080、0.0.0.0:18080、[::]:18080）
        local laddr="0.0.0.0" lport=""
        if [[ "$addr_raw" == :* ]]; then
            lport="${addr_raw#:}"
        elif [[ "$addr_raw" == \[*\]*:* ]]; then
            laddr="${addr_raw#\[}"; laddr="${laddr%%\]*}"
            lport="${addr_raw##*:}"
        elif [[ "$addr_raw" == *:* ]]; then
            laddr="${addr_raw%:*}"; lport="${addr_raw##*:}"
        else
            lport="$addr_raw"
        fi
        laddr="$(normalize_listen_addr "$laddr")"
        lport="${lport//[[:space:]]/}"
        if ! valid_port "$lport" || ! valid_listen_addr "$laddr"; then
            echo "❌ GOST 服务 [$raw]：监听地址 [$addr_raw] 无效，跳过。" >> "$issues_file"
            mig_invalid=$((mig_invalid + 1)); continue
        fi

        case "$svc_type" in
            tcp|udp)
                if [ "${node_count:-0}" -eq 0 ] || [ -z "$node_addr" ]; then
                    echo "❌ GOST 服务 [$raw]：缺少转发目标节点，跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                fi
                if [ "${node_count:-0}" -gt 1 ]; then
                    echo "⚠️ GOST 服务 [$raw]：包含 $node_count 个目标节点，仅迁移第一个。" >> "$issues_file"
                    mig_warn=$((mig_warn + 1))
                fi
                local target_out rhost rport merge_key prev_idx
                target_out="$(parse_host_port "$node_addr")" || {
                    echo "❌ GOST 服务 [$raw]：目标地址 [$node_addr] 无效，跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                }
                rhost="${target_out%%|*}"; rport="${target_out##*|}"
                merge_key="${laddr}|${lport}|${rhost}|${rport}"

                # 自动合并同监听地址+端口+目标的 TCP 与 UDP 为 Realm tcp_udp
                if [ "$svc_type" = "udp" ] && [ -n "${tcp_idx_by_key[$merge_key]:-}" ]; then
                    prev_idx="${tcp_idx_by_key[$merge_key]}"
                    local p_name="${cand_lines[$prev_idx]%%|*}"
                    cand_lines[$prev_idx]="${p_name}|tcp_udp|${laddr}|${lport}|${rhost}|${rport}|||||||"
                    echo "ℹ️ 自动合并：GOST 的 TCP [$p_name] 与 UDP [$task] 同端口同目标（${lport} -> ${rhost}:${rport}），已合并为 Realm [TCP+UDP] 任务 [$p_name]。" >> "$issues_file"
                    mig_merged=$((mig_merged + 1))
                    continue
                elif [ "$svc_type" = "tcp" ] && [ -n "${udp_idx_by_key[$merge_key]:-}" ]; then
                    prev_idx="${udp_idx_by_key[$merge_key]}"
                    local p_name="${cand_lines[$prev_idx]%%|*}"
                    cand_lines[$prev_idx]="${p_name}|tcp_udp|${laddr}|${lport}|${rhost}|${rport}|||||||"
                    echo "ℹ️ 自动合并：GOST 的 UDP [$p_name] 与 TCP [$task] 同端口同目标（${lport} -> ${rhost}:${rport}），已合并为 Realm [TCP+UDP] 任务 [$p_name]。" >> "$issues_file"
                    mig_merged=$((mig_merged + 1))
                    continue
                fi

                local idx="${#cand_lines[@]}"
                cand_lines+=("${task}|${svc_type}|${laddr}|${lport}|${rhost}|${rport}|||||||")
                [ "$svc_type" = "tcp" ] && tcp_idx_by_key["$merge_key"]="$idx"
                [ "$svc_type" = "udp" ] && udp_idx_by_key["$merge_key"]="$idx"
                ;;
            relay_client)
                has_tunnel=1
                local chain_info="${chain_by_task[$task]:-}"
                if [ -z "$chain_info" ] && [ -n "$hchain" ]; then
                    local ct="${chain_by_raw[$hchain]:-}"
                    [ -n "$ct" ] && chain_info="${chain_by_task[$ct]:-}"
                fi
                if [ -z "$chain_info" ]; then
                    echo "❌ GOST Relay 客户端 [$raw]：找不到对应 chain（${hchain:-空}），跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                fi
                local c_addr="${chain_info%%|*}"; local rest="${chain_info#*|}"
                local c_dtype="${rest%%|*}"; rest="${rest#*|}"
                local c_secure="${rest%%|*}"; rest="${rest#*|}"
                local c_sni="${rest%%|*}"; rest="${rest#*|}"
                local c_path="${rest%%|*}"; rest="${rest#*|}"
                local c_wshost="${rest%%|*}"; rest="${rest#*|}"
                local c_cert="${rest%%|*}"; rest="${rest#*|}"
                local c_key="${rest%%|*}"; rest="${rest#*|}"
                local c_ca="${rest%%|*}"; rest="${rest#*|}"
                local c_ncnt="${rest%%|*}"

                if ! valid_transport "$c_dtype"; then
                    echo "❌ GOST Relay 客户端 [$raw]：不支持的传输类型 [$c_dtype]（Realm 仅支持 tls/ws/wss），跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                fi
                local target_out rhost rport
                target_out="$(parse_host_port "$c_addr")" || {
                    echo "❌ GOST Relay 客户端 [$raw]：远端地址 [$c_addr] 无效，跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                }
                rhost="${target_out%%|*}"; rport="${target_out##*|}"
                [ "$c_secure" = "true" ] || c_secure="false"

                if [ -n "$c_ca" ]; then
                    echo "⚠️ GOST Relay 客户端 [$task]：Realm 不支持自定义 CA 证书锁定（caFile=$c_ca），已忽略该参数。" >> "$issues_file"
                    mig_warn=$((mig_warn + 1))
                fi
                if [ -n "$c_cert" ] || [ -n "$c_key" ]; then
                    echo "⚠️ GOST Relay 客户端 [$task]：Realm 客户端不支持 mTLS 双向证书，已忽略 certFile/keyFile。" >> "$issues_file"
                    mig_warn=$((mig_warn + 1))
                fi
                if [ "$c_dtype" = "ws" ] || [ "$c_dtype" = "wss" ]; then
                    c_path="${c_path:-/ws}"
                    [[ "$c_path" == /* ]] || c_path="/$c_path"
                    if [ -z "$c_wshost" ]; then
                        c_wshost="${c_sni:-$rhost}"
                        echo "⚠️ GOST Relay 客户端 [$task]：WS Host 为空，已自动补全为 [$c_wshost]。" >> "$issues_file"
                        mig_warn=$((mig_warn + 1))
                    fi
                else
                    c_path=""; c_wshost=""
                fi
                if [ "$c_dtype" = "tls" ] || [ "$c_dtype" = "wss" ]; then
                    if [ -z "$c_sni" ]; then
                        c_sni="${c_wshost:-$rhost}"
                        echo "⚠️ GOST Relay 客户端 [$task]：TLS SNI 为空，已自动补全为 [$c_sni]。" >> "$issues_file"
                        mig_warn=$((mig_warn + 1))
                    fi
                else
                    c_sni=""; c_secure="false"
                fi
                cand_lines+=("${task}|tunnel_client|${laddr}|${lport}|${rhost}|${rport}|${c_dtype}|${c_secure}|${c_sni}|${c_path}|${c_wshost}||")
                ;;
            relay_server)
                has_tunnel=1
                if ! valid_transport "$ltype"; then
                    echo "❌ GOST Relay 服务端 [$raw]：不支持的 listener 类型 [$ltype]，跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                fi
                echo
                echo "🔧 检测到 GOST Relay 服务端：[$task]（监听 ${laddr}:${lport}，传输：${ltype}）"
                echo "   GOST Relay 服务端无固定后端目标，而 Realm 隧道服务端必须指定解密后转发的目标地址。"
                local rs_target rs_out rs_host rs_port rs_sni=""
                read -r -p "   请输入该任务解密后的后端目标 host:port（如 127.0.0.1:8080，直接回车跳过此项）: " rs_target </dev/tty
                if [ -z "$rs_target" ]; then
                    echo "⚠️ GOST Relay 服务端 [$task]：用户选择跳过迁移。" >> "$issues_file"
                    mig_warn=$((mig_warn + 1))
                    continue
                fi
                rs_out="$(parse_host_port "$rs_target")" || {
                    echo "❌ GOST Relay 服务端 [$task]：输入的后端地址 [$rs_target] 无效，已跳过。" >> "$issues_file"
                    mig_invalid=$((mig_invalid + 1)); continue
                }
                rs_host="${rs_out%%|*}"; rs_port="${rs_out##*|}"

                if [ "$ltype" = "ws" ] || [ "$ltype" = "wss" ]; then
                    ws_path="${ws_path:-/ws}"
                    [[ "$ws_path" == /* ]] || ws_path="/$ws_path"
                    ws_host="${ws_host:-localhost}"
                else
                    ws_path=""; ws_host=""
                fi
                if [ "$ltype" = "tls" ] || [ "$ltype" = "wss" ]; then
                    if [ -z "$cert" ] || [ -z "$key" ]; then
                        cert=""; key=""
                        read -r -p "   该任务未指定证书/私钥，请输入自签 ServerName [${ws_host:-localhost}]: " rs_sni </dev/tty
                        rs_sni="${rs_sni:-${ws_host:-localhost}}"
                        echo "⚠️ GOST Relay 服务端 [$task]：未提供证书/私钥，将使用 Realm 自签 servername=$rs_sni。" >> "$issues_file"
                        mig_warn=$((mig_warn + 1))
                    fi
                else
                    cert=""; key=""
                fi
                [ -n "$ca" ] && {
                    echo "⚠️ GOST Relay 服务端 [$task]：Realm 不支持服务端自定义 CA 客户端校验，已忽略 caFile。" >> "$issues_file"
                    mig_warn=$((mig_warn + 1))
                }
                cand_lines+=("${task}|tunnel_server|${laddr}|${lport}|${rs_host}|${rs_port}|${ltype}|false|${rs_sni}|${ws_path}|${ws_host}|${cert}|${key}")
                ;;
        esac
    done < "$parsed_file"

    if [ "${#cand_lines[@]}" -eq 0 ]; then
        echo
        echo "❌ 没有可迁移的有效任务。"
        [ -s "$issues_file" ] && cat "$issues_file"
        rm -rf "$workdir"
        return 1
    fi

    # 选择覆盖或合并（当 Realm 已有任务时）
    local existing_count=0 merge_mode="replace"
    [ -s "$DB_FILE" ] && existing_count="$(awk -F'|' 'NF>0 && $1!="" {c++} END{print c+0}' "$DB_FILE")"
    if [ "$existing_count" -gt 0 ]; then
        echo
        echo "ℹ️ 当前 Realm 任务数据库已有 $existing_count 条任务："
        list_tasks || true
        echo
        echo "请选择迁移写入模式："
        echo "1. 合并追加（保留现有 Realm 任务，自动跳过冲突端口）"
        echo "2. 覆盖替换（清空现有 Realm 任务，完全以本次 GOST 迁移结果为准）"
        local m_choice
        read -r -p "请选择 (1-2) [1]: " m_choice
        case "${m_choice:-1}" in
            1) merge_mode="append";;
            2) merge_mode="replace";;
            *) echo "❌ 无效选择，已取消。"; rm -rf "$workdir"; return 1;;
        esac
    fi

    # 阶段 2：去重名称 & 协议感知端口冲突检查，生成最终 DB
    declare -A seen_name=() seen_tcp_port=() seen_udp_port=()
    local c_name c_type c_laddr c_lport c_host c_tport c_tr c_sec c_sni c_path c_wsh c_cert c_key c_proto

    if [ "$merge_mode" = "append" ] && [ -s "$DB_FILE" ]; then
        while IFS='|' read -r c_name c_type c_laddr c_lport c_host c_tport c_tr c_sec c_sni c_path c_wsh c_cert c_key || [ -n "$c_name" ]; do
            [ -n "$c_name" ] || continue
            seen_name["$c_name"]=1
            c_proto="$(type_proto "$c_type")"
            { [ "$c_proto" = "tcp" ] || [ "$c_proto" = "both" ]; } && seen_tcp_port["$c_lport"]="$c_name"
            { [ "$c_proto" = "udp" ] || [ "$c_proto" = "both" ]; } && seen_udp_port["$c_lport"]="$c_name"
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$c_name" "$c_type" "$c_laddr" "$c_lport" "$c_host" "$c_tport" "$c_tr" "$c_sec" "$c_sni" "$c_path" "$c_wsh" "$c_cert" "$c_key" >> "$final_db"
        done < "$DB_FILE"
    fi

    local mig_ok=0 line
    for line in "${cand_lines[@]}"; do
        IFS='|' read -r c_name c_type c_laddr c_lport c_host c_tport c_tr c_sec c_sni c_path c_wsh c_cert c_key <<< "$line"
        c_proto="$(type_proto "$c_type")"

        if { [ "$c_proto" = "tcp" ] || [ "$c_proto" = "both" ]; } && [ -n "${seen_tcp_port[$c_lport]:-}" ]; then
            echo "❌ 任务 [$c_name]：TCP 端口 $c_lport 与 [${seen_tcp_port[$c_lport]}] 冲突，跳过。" >> "$issues_file"
            mig_invalid=$((mig_invalid + 1)); continue
        fi
        if { [ "$c_proto" = "udp" ] || [ "$c_proto" = "both" ]; } && [ -n "${seen_udp_port[$c_lport]:-}" ]; then
            echo "❌ 任务 [$c_name]：UDP 端口 $c_lport 与 [${seen_udp_port[$c_lport]}] 冲突，跳过。" >> "$issues_file"
            mig_invalid=$((mig_invalid + 1)); continue
        fi

        local orig_name="$c_name" suf=2
        while [ -n "${seen_name[$c_name]:-}" ]; do
            c_name="${orig_name}_${suf}"
            suf=$((suf + 1))
        done
        if [ "$c_name" != "$orig_name" ]; then
            echo "⚠️ 任务名 [$orig_name] 重复，已自动重命名为 [$c_name]。" >> "$issues_file"
            mig_warn=$((mig_warn + 1))
        fi

        seen_name["$c_name"]=1
        { [ "$c_proto" = "tcp" ] || [ "$c_proto" = "both" ]; } && seen_tcp_port["$c_lport"]="$c_name"
        { [ "$c_proto" = "udp" ] || [ "$c_proto" = "both" ]; } && seen_udp_port["$c_lport"]="$c_name"

        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$c_name" "$c_type" "$c_laddr" "$c_lport" "$c_host" "$c_tport" "$c_tr" "$c_sec" "$c_sni" "$c_path" "$c_wsh" "$c_cert" "$c_key" >> "$final_db"
        mig_ok=$((mig_ok + 1))
    done

    echo
    echo "========== GOST -> Realm 迁移报告 =========="
    echo "GOST 源配置：$gost_cfg（解析到 $parsed_services 个服务）"
    echo "写入模式：$([ "$merge_mode" = "append" ] && echo "合并追加（保留原 $existing_count 条）" || echo "覆盖替换")"
    echo "本次可迁移：$mig_ok 条；自动合并 TCP+UDP：$mig_merged 组；跳过：$mig_invalid 条；警告：$mig_warn 条"
    if [ -s "$issues_file" ]; then
        echo "---- 迁移详情与警告 ----"
        cat "$issues_file"
        echo "------------------------"
    fi
    if [ "$has_tunnel" -eq 1 ]; then
        echo "⚠️ 协议兼容性重要提示："
        echo "   GOST 的 relay 是私有封装协议，而 Realm 隧道使用裸流 TLS/WS/WSS（kaminari）；"
        echo "   普通 TCP/UDP 转发可直接无缝替换，但 TLS/WS/WSS 隧道需确保对端同样切换为 Realm 才能互通。"
    fi
    echo
    echo "迁移后的 Realm 任务预览："
    local idx=1
    while IFS='|' read -r c_name c_type c_laddr c_lport c_host c_tport c_tr c_sec c_sni c_path c_wsh c_cert c_key || [ -n "$c_name" ]; do
        [ -n "$c_name" ] || continue
        format_task_line "$idx" "$c_name" "$c_type" "$c_laddr" "$c_lport" "$c_host" "$c_tport" "$c_tr" "$c_sni" "$c_path"
        idx=$((idx + 1))
    done < "$final_db"

    if [ "$mig_ok" -eq 0 ]; then
        echo "❌ 本次没有可写入的新迁移任务，未做任何修改。"
        rm -rf "$workdir"
        return 1
    fi

    echo
    confirm "确认执行迁移并生成 Realm 配置文件？" || { echo "已取消，未做任何修改。"; rm -rf "$workdir"; return 0; }

    # 若 GOST 服务正在运行，先提示停止以避免同端口抢占导致 Realm 启动失败
    if gost_service_is_active; then
        gost_was_active=1
        [ -x "$GOST_INITD_DEFAULT" ] && "$GOST_INITD_DEFAULT" enabled >/dev/null 2>&1 && gost_was_enabled=1
        echo
        echo "⚠️ 检测到 GOST 服务当前正在运行，迁移后的 Realm 任务将使用相同监听端口。"
        echo "   如不先停止 GOST，Realm 启动时将因端口被占用而失败并回滚。"
        if confirm "现在停止 GOST 服务以便 Realm 接管端口？"; then
            if [ -x "$GOST_INITD_DEFAULT" ]; then
                gost_stopped_by_us=1
                if ! "$GOST_INITD_DEFAULT" stop; then
                    echo "❌ 停止 GOST 失败，尝试恢复其原状态并取消迁移。"
                    restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
                    rm -rf "$workdir"; return 1
                fi
            else
                echo "⚠️ 未找到 GOST init.d 服务脚本，无法确认已停止；请手动检查端口占用。"
            fi
            sleep 1
            if confirm "是否同时取消 GOST 开机自启（防止路由器重启后与 Realm 抢端口）？"; then
                if [ -x "$GOST_INITD_DEFAULT" ]; then
                    gost_disabled_by_us=1
                    if ! "$GOST_INITD_DEFAULT" disable; then
                        echo "❌ 禁用 GOST 开机自启失败，恢复其原始状态并取消迁移。"
                        restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
                        rm -rf "$workdir"; return 1
                    fi
                fi
                echo "✅ 已停止并禁用 GOST 开机自启。"
            else
                echo "✅ 已临时停止 GOST（保留其开机自启）。"
            fi
        fi
    fi

    # 备份现有 Realm 文件
    local bak_cfg="" bak_db=""
    if [ -f "$CONFIG_FILE" ]; then
        bak_cfg="$(backup_file "$CONFIG_FILE")" || {
            echo "❌ 备份 Realm 配置失败，取消迁移。"
            restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
            rm -rf "$workdir"; return 1
        }
    fi
    if [ "$existing_count" -gt 0 ]; then
        bak_db="$(backup_file "$DB_FILE")" || {
            echo "❌ 备份 Realm 数据库失败，取消迁移。"
            restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
            rm -rf "$workdir"; return 1
        }
    fi
    if [ -n "$bak_cfg" ] || [ -n "$bak_db" ]; then
        echo "💾 已备份原 Realm 数据："
        [ -n "$bak_cfg" ] && echo "   配置：$bak_cfg"
        [ -n "$bak_db" ] && echo "   数据库：$bak_db"
    fi

    if ! snapshot_db; then
        echo "❌ 快照数据库失败，取消迁移。"
        restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
        rm -rf "$workdir"; return 1
    fi
    if ! atomic_replace_file "$final_db" "$DB_FILE" 600; then
        restore_db_snapshot || true; discard_db_snapshot
        echo "❌ 写入迁移数据库失败，已取消迁移。"
        restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
        rm -rf "$workdir"; return 1
    fi

    if ! apply_toml; then
        echo "❌ 迁移后校验或启动失败，Realm 配置和数据库已尝试回滚。"
        # 仅恢复本次迁移实际改变过的 GOST 状态；不擅自启动原本未运行的服务。
        restore_gost_state "$gost_was_active" "$gost_was_enabled" "$gost_stopped_by_us" "$gost_disabled_by_us"
        rm -rf "$workdir"
        return 1
    fi
    rm -rf "$workdir"

    echo
    echo "========== 迁移后校验 =========="
    if [ -x "$BINARY_PATH" ]; then
        if service_is_active; then
            echo "✅ 迁移完成！Realm 配置已生成并生效，服务状态：🟢 Running"
        else
            echo "⚠️ 配置已迁移生成，但 Realm 服务未运行，请用菜单 7 重启或菜单 11 查看日志。"
        fi
    else
        echo "✅ 配置已迁移生成至 $CONFIG_FILE（检测到 Realm 尚未安装，请使用菜单 1 安装后自动启动）。"
    fi
}

# ---------------- 状态 / 查看 / 日志 / 卸载 ----------------
show_status() {
    echo "========== Realm OpenWrt V1.2 =========="
    echo "版本：$(installed_version 2>/dev/null || echo 未安装)"
    echo "架构：$(uname -m)（本版本仅支持 arm64 musl）"
    if service_is_active; then
        echo "服务：🟢 Running"
    else
        echo "服务：🔴 Stopped/Failed"
    fi
    if service_is_enabled; then
        echo "开机自启：✅ 已启用（$INITD_FILE）"
    else
        echo "开机自启：❌ 未启用（$INITD_FILE）"
    fi
    echo "核心：$BINARY_PATH"
    echo "配置：$CONFIG_FILE"
    echo
    list_tasks || true
}

show_config() { [ -f "$CONFIG_FILE" ] && cat "$CONFIG_FILE" || echo "❌ 配置不存在。"; }

show_logs() {
    if command_exists logread; then
        logread 2>/dev/null | grep -i realm | tail -n 80
    else
        echo "❌ 未找到 logread，无法查看日志。"
    fi
}

uninstall_realm() {
    confirm "彻底删除 Realm、配置和任务？" || return 0
    [ -x "$INITD_FILE" ] && "$INITD_FILE" stop 2>/dev/null || true
    [ -x "$INITD_FILE" ] && "$INITD_FILE" disable 2>/dev/null || true
    rm -f "$INITD_FILE" "$BINARY_PATH"
    rm -rf "$CONFIG_DIR"
    echo "✅ 已卸载。"
}

# ---------------- 主菜单 ----------------
menu() {
    while true; do
        echo
        echo "================================================"
        echo "        Realm 管理脚本 OpenWrt V1.2"
        echo "================================================"
        echo "1. 安装 / 重装 Realm（arm64 musl，询问 gh-proxy 代理）"
        echo "2. 检测并升级 Realm（询问 gh-proxy 代理）"
        echo "3. 卸载 Realm"
        echo "4. 新建 TCP/UDP/隧道 转发任务"
        echo "5. 编辑已有转发任务"
        echo "6. 删除任务"
        echo "7. 重启 Realm"
        echo "8. 查看状态"
        echo "9. 查看 TOML 配置"
        echo "10. 查找配置节点"
        echo "11. 查看日志"
        echo "12. 扫描校验并导入配置"
        echo "13. 从 GOST 配置迁移至 Realm"
        echo "0. 退出"
        echo "================================================"
        local x
        read -r -p "请选择: " x
        case "$x" in
            1) install_realm;;
            2) update_realm;;
            3) uninstall_realm;;
            4) create_task;;
            5) edit_task;;
            6) delete_task;;
            7) restart_realm;;
            8) show_status;;
            9) show_config;;
            10) search_nodes;;
            11) show_logs;;
            12) scan_validate_import;;
            13) migrate_from_gost;;
            0) exit 0;;
            *) echo "❌ 无效选择。";;
        esac
    done
}

main() {
    need_root
    ensure_tools || exit 1
    init_dirs
    acquire_lock || exit 1
    trap 'cleanup_temp_dirs; release_lock' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    menu
}

main "$@"
