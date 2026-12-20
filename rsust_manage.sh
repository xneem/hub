#!/usr/bin/env bash

set -uo pipefail

# 如为全新部署，也可改为 /opt/shadowsocks-rust
INSTALL_DIR="/usr/bin/shadowsocks-rust"
BIN_PATH="${INSTALL_DIR}/ssserver"
CONFIG_DIR="/etc/shadowsocks-rust"
CONFIG_FILE="${CONFIG_DIR}/config.json"
SERVICE_NAME="shadowsocks-rust"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
COMMAND_PATH="/usr/local/bin/rsust"
DEFAULT_METHOD="chacha20-ietf-poly1305"
GITHUB_REPO="shadowsocks/shadowsocks-rust"

# ========== 基础工具函数 ==========
require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo "错误：请使用 root 权限运行此脚本。" >&2
        exit 1
    fi
}

confirm_yes() {
    local prompt="$1"
    local default="${2:-N}"
    local ans
    if [[ "$default" == "Y" ]]; then
        read -rp "${prompt} [Y/n]: " ans
        [[ -z "$ans" || "$ans" =~ ^[Yy]$ ]]
    else
        read -rp "${prompt} [y/N]: " ans
        [[ "$ans" =~ ^[Yy]$ ]]
    fi
}

ensure_dependencies() {
    local missing=()
    command -v curl >/dev/null 2>&1      || missing+=(curl)
    command -v jq >/dev/null 2>&1        || missing+=(jq)
    command -v tar >/dev/null 2>&1       || missing+=(tar)
    command -v xz >/dev/null 2>&1        || missing+=(xz-utils)
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)

    if (( ${#missing[@]} == 0 )); then
        return 0
    fi

    if ! command -v apt-get >/dev/null 2>&1; then
        echo "错误：缺少依赖 ${missing[*]}，且未检测到 apt-get，请手动安装。" >&2
        return 1
    fi

    echo "正在安装缺失依赖：${missing[*]} ..."
    if ! DEBIAN_FRONTEND=noninteractive apt-get update; then
        echo "错误：apt-get update 失败。" >&2
        return 1
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates "${missing[@]}"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   echo "x86_64-unknown-linux-musl" ;;
        aarch64|arm64)  echo "aarch64-unknown-linux-musl" ;;
        armv7l)         echo "armv7-unknown-linux-musleabihf" ;;
        *)
            echo "错误：暂不支持的 CPU 架构：$(uname -m)" >&2
            return 1
            ;;
    esac
}

get_latest_release_version() {
    local tag
    tag="$(curl -fsSL --connect-timeout 10 --max-time 20 \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" \
        | jq -r '.tag_name // empty' 2>/dev/null)" || return 1

    tag="${tag#v}"
    if [[ ! "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
        echo "错误：获取版本号异常（得到：${tag:-空}），可能触发了 GitHub API 限流或网络故障。" >&2
        return 1
    fi
    echo "$tag"
}

generate_password() {
    local pw="" chunk
    while (( ${#pw} < 16 )); do
        chunk="$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9!@#%^&*()_+=')"
        pw+="$chunk"
    done
    printf '%s' "${pw:0:16}"
}

download_ssserver() {
    local version="$1"
    local arch="$2"
    local dest="$3"
    local tmp_dir

    tmp_dir="$(mktemp -d)" || return 1
    (
        trap 'rm -rf "$tmp_dir"' EXIT
        local filename="shadowsocks-v${version}.${arch}.tar.xz"
        local base_url="https://github.com/${GITHUB_REPO}/releases/download/v${version}"

        echo "正在下载 ${filename} ..."
        if ! curl -fSL --connect-timeout 10 --max-time 120 -o "${tmp_dir}/${filename}" "${base_url}/${filename}"; then
            echo "错误：下载失败，请检查网络或确认该版本包含 ${arch} 构建。" >&2
            exit 1
        fi

        if curl -fsSL --connect-timeout 10 --max-time 30 -o "${tmp_dir}/${filename}.sha256" "${base_url}/${filename}.sha256" 2>/dev/null; then
            local expected actual
            expected="$(awk '{print $1; exit}' "${tmp_dir}/${filename}.sha256")"
            actual="$(sha256sum "${tmp_dir}/${filename}" | awk '{print $1}')"
            if [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]]; then
                if [[ "${expected,,}" != "${actual,,}" ]]; then
                    echo "错误：SHA256 校验失败（期望 ${expected}，实际 ${actual}）。" >&2
                    exit 1
                fi
                echo "SHA256 校验通过。"
            else
                echo "警告：未识别的 .sha256 文件格式，已跳过哈希校验。"
            fi
        else
            echo "提示：未获取到 .sha256 文件，已跳过哈希校验。"
        fi

        if ! tar -xJf "${tmp_dir}/${filename}" -C "$tmp_dir"; then
            echo "错误：解压失败。" >&2
            exit 1
        fi

        if [[ ! -f "${tmp_dir}/ssserver" ]]; then
            echo "错误：压缩包中未找到 ssserver 可执行文件。" >&2
            exit 1
        fi

        chmod 0755 "${tmp_dir}/ssserver"
        if ! "${tmp_dir}/ssserver" -V >/dev/null 2>&1; then
            echo "错误：下载的 ssserver 无法在当前环境运行。" >&2
            exit 1
        fi

        cp "${tmp_dir}/ssserver" "$dest"
    )
}

write_service_file() {
    local service_group="$1"
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Shadowsocks-Rust Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=${service_group}
ExecStart=${BIN_PATH} -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
}

is_port_in_use() {
    local port="$1"
    command -v ss >/dev/null 2>&1 || return 1
    ss -tuln 2>/dev/null | awk '{print $5}' | grep -Eq ":${port}$"
}

register_command() {
    local script_path
    script_path="$(readlink -f "$0" 2>/dev/null)" || return 0
    if [[ "$script_path" == "$COMMAND_PATH" || -e "$COMMAND_PATH" ]]; then
        return 0
    fi
    {
        echo '#!/usr/bin/env bash'
        printf 'exec bash %q "$@"\n' "$script_path"
    } > "$COMMAND_PATH"
    chmod 0755 "$COMMAND_PATH"
    echo "已创建全局命令：rsust -> ${script_path}"
}

# ========== 安装 ==========
install_shadowsocks() {
    if [[ -f "$CONFIG_FILE" ]]; then
        echo "检测到已有配置文件：${CONFIG_FILE}"
        if ! confirm_yes "继续安装将覆盖现有配置并重启服务，是否继续？" "N"; then
            echo "已取消安装。"
            return 0
        fi
    fi

    ensure_dependencies || return 1

    local arch latest_version
    arch="$(detect_arch)" || return 1
    latest_version="$(get_latest_release_version)" || return 1

    echo "检测到最新版为 v${latest_version}（架构：${arch}）"
    if ! confirm_yes "是否继续安装？" "Y"; then
        echo "已取消安装。"
        return 0
    fi

    local server_port password
    while true; do
        read -rp "请输入端口（1-65535，留空则在 20000-39999 随机）： " server_port
        if [[ -z "$server_port" ]]; then
            server_port=$(( RANDOM % 20000 + 20000 ))
        fi
        if [[ ! "$server_port" =~ ^[0-9]+$ ]]; then
            echo "错误：端口必须是纯数字。"
            continue
        fi
        server_port=$((10#$server_port))
        if (( server_port < 1 || server_port > 65535 )); then
            echo "错误：端口范围须为 1-65535。"
            continue
        fi
        if is_port_in_use "$server_port"; then
            echo "警告：检测到端口 ${server_port} 可能已被占用。"
            confirm_yes "仍要使用此端口吗？" "N" || continue
        fi
        break
    done

    read -rp "请输入密码（留空随机生成 16 位强密码）： " password
    if [[ -z "$password" ]]; then
        password="$(generate_password)"
    fi

    local staged_bin
    staged_bin="$(mktemp)" || return 1
    if ! download_ssserver "$latest_version" "$arch" "$staged_bin"; then
        rm -f "$staged_bin"
        return 1
    fi

    mkdir -p "$INSTALL_DIR" "$CONFIG_DIR"
    if systemctl list-unit-files "${SERVICE_NAME}.service" >/dev/null 2>&1; then
        systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    fi

    if ! install -m 0755 "$staged_bin" "$BIN_PATH"; then
        rm -f "$staged_bin"
        echo "错误：安装二进制文件失败。" >&2
        return 1
    fi
    rm -f "$staged_bin"

    local listen_addr="::"
    if [[ ! -f /proc/net/if_inet6 ]]; then
        listen_addr="0.0.0.0"
        echo "提示：未检测到 IPv6 支持，监听地址已设为 0.0.0.0。"
    elif [[ -r /proc/sys/net/ipv6/bindv6only && "$(cat /proc/sys/net/ipv6/bindv6only)" == "1" ]]; then
        echo "提示：检测到 net.ipv6.bindv6only=1，仅绑定 :: 可能无法同时接收 IPv4 连接。"
    fi

    local service_group
    service_group="$(id -gn nobody 2>/dev/null || echo nogroup)"

    local tmp_cfg="${CONFIG_FILE}.tmp"
    if ! jq -n \
        --arg server "$listen_addr" \
        --argjson server_port "$server_port" \
        --arg password "$password" \
        --arg method "$DEFAULT_METHOD" \
        '{
            server: $server,
            server_port: $server_port,
            password: $password,
            timeout: 600,
            method: $method,
            mode: "tcp_and_udp",
            fast_open: false
        }' > "$tmp_cfg"; then
        rm -f "$tmp_cfg"
        echo "错误：生成配置文件失败。" >&2
        return 1
    fi

    chown "root:${service_group}" "$CONFIG_DIR" "$tmp_cfg"
    chmod 0750 "$CONFIG_DIR"
    chmod 0640 "$tmp_cfg"
    mv "$tmp_cfg" "$CONFIG_FILE"

    write_service_file "$service_group"

    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
    if systemctl restart "$SERVICE_NAME"; then
        sleep 1
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            echo "安装完成（v${latest_version}，端口：${server_port}）。"
            echo "提示：如启用了防火墙或云安全组，请放行端口 ${server_port} 的 TCP 和 UDP。"
            show_ss_link
            return 0
        fi
    fi

    echo "错误：服务启动失败，请执行 journalctl -u ${SERVICE_NAME} -n 50 --no-pager 排查。" >&2
    return 1
}

# ========== 升级 ==========
upgrade_shadowsocks() {
    if [[ ! -x "$BIN_PATH" ]]; then
        echo "未检测到已安装的 ssserver（${BIN_PATH}），请先执行安装。"
        return 1
    fi

    ensure_dependencies || return 1

    local arch latest_version current_version
    arch="$(detect_arch)" || return 1
    latest_version="$(get_latest_release_version)" || return 1
    current_version="$("$BIN_PATH" -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?' | head -n1)"

    if [[ -z "$current_version" ]]; then
        echo "警告：无法解析当前版本号，将尝试按目标版本覆盖升级。"
    elif [[ "$current_version" == "$latest_version" ]]; then
        echo "当前已是最新版 v${current_version}，无需升级。"
        return 0
    elif [[ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort -V | tail -n1)" == "$current_version" ]]; then
        echo "提示：当前版本 v${current_version} 不低于最新稳定版 v${latest_version}，已跳过升级。"
        return 0
    fi

    echo "检测到最新版：v${latest_version}（当前：v${current_version:-未知}，架构：${arch}）"
    if ! confirm_yes "是否继续升级？" "Y"; then
        echo "已取消升级。"
        return 0
    fi

    local staged_bin backup_bin
    staged_bin="$(mktemp)" || return 1
    if ! download_ssserver "$latest_version" "$arch" "$staged_bin"; then
        rm -f "$staged_bin"
        return 1
    fi

    backup_bin="${BIN_PATH}.bak"
    if ! cp -p "$BIN_PATH" "$backup_bin"; then
        rm -f "$staged_bin"
        echo "错误：备份旧版本失败。" >&2
        return 1
    fi

    if ! systemctl stop "$SERVICE_NAME"; then
        echo "错误：停止旧服务失败，已取消替换。" >&2
        rm -f "$staged_bin" "$backup_bin"
        return 1
    fi

    if ! install -m 0755 "$staged_bin" "$BIN_PATH"; then
        echo "错误：替换二进制文件失败，正在恢复旧服务..." >&2
        systemctl start "$SERVICE_NAME" || true
        rm -f "$staged_bin" "$backup_bin"
        return 1
    fi
    rm -f "$staged_bin"

    if systemctl start "$SERVICE_NAME"; then
        sleep 1
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            rm -f "$backup_bin"
            echo "升级完成：v${latest_version}"
            return 0
        fi
    fi

    echo "错误：新版本启动异常，正在回滚至旧版本 v${current_version:-未知} ..." >&2
    install -m 0755 "$backup_bin" "$BIN_PATH"
    if systemctl start "$SERVICE_NAME"; then
        echo "已成功回滚至旧版本，请查看 journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
    else
        echo "严重警告：回滚后服务仍未启动，请手动排查日志。" >&2
    fi
    rm -f "$backup_bin"
    return 1
}

# ========== 卸载 ==========
uninstall_shadowsocks() {
    if ! confirm_yes "确认彻底卸载 Shadowsocks-Rust 并删除配置文件？" "N"; then
        echo "已取消卸载。"
        return 0
    fi

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$BIN_PATH" "${BIN_PATH}.bak" "$SERVICE_FILE"
    rmdir "$INSTALL_DIR" 2>/dev/null || true
    rm -rf "$CONFIG_DIR"
    systemctl daemon-reload

    if [[ -f "$COMMAND_PATH" ]] && confirm_yes "是否同时移除快捷命令 ${COMMAND_PATH}？" "Y"; then
        rm -f "$COMMAND_PATH"
    fi

    echo "已卸载 Shadowsocks-Rust。"
}

# ========== 状态控制 ==========
start_service() {
    systemctl start "$SERVICE_NAME" && echo "服务已启动。" || echo "服务启动失败。"
}
stop_service() {
    systemctl stop "$SERVICE_NAME" && echo "服务已停止。" || echo "服务停止失败。"
}
restart_service() {
    systemctl restart "$SERVICE_NAME" && echo "服务已重启。" || echo "服务重启失败。"
}
show_status() {
    systemctl --no-pager status "$SERVICE_NAME" || true
}

# ========== ss:// 输出 ==========
show_ss_link() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo "配置文件不存在，请先安装。"
        return 1
    fi
    ensure_dependencies || return 1

    local port pass method userinfo ipv4 ipv6
    port="$(jq -r '.server_port // empty' "$CONFIG_FILE")"
    pass="$(jq -r '.password // empty' "$CONFIG_FILE")"
    method="$(jq -r '.method // empty' "$CONFIG_FILE")"

    if [[ -z "$port" || -z "$pass" || -z "$method" ]]; then
        echo "错误：配置文件缺少 server_port、password 或 method 字段。" >&2
        return 1
    fi

    # 符合 SIP002（无换行、base64url、去填充）；如旧客户端不兼容，可去掉 tr '+/' '-_'
    userinfo="$(printf '%s:%s' "$method" "$pass" | base64 | tr -d '\r\n=' | tr '+/' '-_')"

    ipv4="$(curl -4fsS --connect-timeout 3 --max-time 5 https://api4.ipify.org 2>/dev/null | tr -d '[:space:]')"
    ipv6="$(curl -6fsS --connect-timeout 3 --max-time 5 https://api6.ipify.org 2>/dev/null | tr -d '[:space:]')"

    echo "———— Shadowsocks 链接信息 ————"
    echo "加密方式：${method}"
    echo "端口：${port}"

    local printed=0
    if [[ "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "IPv4:"
        echo "ss://${userinfo}@${ipv4}:${port}"
        printed=1
    fi
    if [[ "$ipv6" =~ ^[0-9a-fA-F:]+$ && "$ipv6" == *:* ]]; then
        echo "IPv6:"
        echo "ss://${userinfo}@[${ipv6}]:${port}"
        printed=1
    fi
    if (( printed == 0 )); then
        echo "未能自动获取公网地址，请将 <SERVER_IP> 替换为服务器公网 IP 或域名："
        echo "ss://${userinfo}@<SERVER_IP>:${port}"
    fi
}

# ========== 主菜单 ==========
main_menu() {
    echo -e "\nShadowsocks-Rust 管理脚本"
    echo "1. 安装"
    echo "2. 升级"
    echo "3. 卸载"
    echo "4. 启动服务"
    echo "5. 停止服务"
    echo "6. 重启服务"
    echo "7. 查看服务状态"
    echo "8. 显示 ss:// 链接"
    echo "0. 退出"

    read -rp "请输入选项 [0-8]: " choice
    case "$choice" in
        1) install_shadowsocks ;;
        2) upgrade_shadowsocks ;;
        3) uninstall_shadowsocks ;;
        4) start_service ;;
        5) stop_service ;;
        6) restart_service ;;
        7) show_status ;;
        8) show_ss_link ;;
        0) exit 0 ;;
        *) echo "无效选项，请输入 0-8。" ;;
    esac
}

require_root
register_command

while true; do
    main_menu
done
