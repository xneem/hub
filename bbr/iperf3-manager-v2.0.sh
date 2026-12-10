#!/usr/bin/env bash
# ==============================================================================
# Debian 12 iperf3 Manager V2.0
# Server management (systemd), TCP/UDP client tests, logs and UFW integration.
# Requires: bash, iperf3, systemd, iproute2; flock from util-linux.
# ==============================================================================

set -uo pipefail
umask 077

readonly SERVICE_NAME="iperf3-mgr"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
readonly CONFIG_FILE="/etc/iperf3-mgr.conf"
readonly STATE_FILE="/var/lib/iperf3-mgr/ufw-managed-ports"
readonly LOG_DIR="/var/log/iperf3-mgr"
readonly LOCK_FILE="/run/lock/iperf3-mgr.lock"
readonly DEFAULT_PORT=5201
readonly MAX_DURATION=3600
readonly MAX_PARALLEL=128

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

SERVER_PORT="$DEFAULT_PORT"
BIND_ADDR=""
LOCK_HELD=0

msg()  { printf '%b\n' "$*"; }
info() { msg "${CYAN}[信息]${NC} $*"; }
ok()   { msg "${GREEN}[成功]${NC} $*"; }
warn() { msg "${YELLOW}[提示]${NC} $*"; }
err()  { msg "${RED}[错误]${NC} $*" >&2; }

check_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        err "请使用 root 权限运行：sudo bash $0"
        exit 1
    fi
}

check_os() {
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        if [[ "${ID:-}" != "debian" ]]; then
            warn "当前系统为 ${PRETTY_NAME:-未知}；本脚本主要针对 Debian 12。"
        elif [[ "${VERSION_ID:-}" != "12" ]]; then
            warn "当前 Debian 版本为 ${VERSION_ID:-未知}；脚本按 Debian 12 环境设计。"
        fi
    fi
    install -d -m 0750 "$LOG_DIR"
}

lock_begin() {
    install -d -m 0755 /run/lock
    if ! command -v flock >/dev/null 2>&1; then
        err "缺少 flock（util-linux），无法保证管理操作互斥。"
        return 1
    fi
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        err "另一个实例正在执行服务端或系统维护操作，请稍后重试。"
        exec 9>&-
        return 1
    fi
    LOCK_HELD=1
}

lock_end() {
    if (( LOCK_HELD )); then
        flock -u 9 2>/dev/null || true
        exec 9>&-
        LOCK_HELD=0
    fi
}

validate_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$p >= 1 && 10#$p <= 65535 ))
}

validate_uint_range() {
    local value="${1:-}" min="$2" max="$3"
    [[ "$value" =~ ^[0-9]{1,6}$ ]] || return 1
    (( 10#$value >= min && 10#$value <= max ))
}

validate_ip_address() {
    local address="${1:-}"
    [[ -n "$address" ]] || return 0
    # Python's standard-library ipaddress parser avoids fragile IPv6 regexes.
    command -v python3 >/dev/null 2>&1 || {
        err "验证监听 IP 需要 python3（Debian 12 通常默认提供）。"
        return 1
    }
    python3 - "$address" <<'PY'
import ipaddress
import sys
try:
    ipaddress.ip_address(sys.argv[1])
except ValueError:
    raise SystemExit(1)
PY
}

load_config() {
    SERVER_PORT="$DEFAULT_PORT"
    BIND_ADDR=""
    [[ -f "$CONFIG_FILE" ]] || return 0

    local key value line
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        key="${key//[[:space:]]/}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ "$value" == \"*\" && "$value" == *\" ]]; then
            value="${value:1:${#value}-2}"
        elif [[ "$value" == \'*\' && "$value" == *\' ]]; then
            value="${value:1:${#value}-2}"
        fi
        case "$key" in
            SERVER_PORT) SERVER_PORT="$value" ;;
            BIND_ADDR) BIND_ADDR="$value" ;;
        esac
    done < "$CONFIG_FILE"

    if ! validate_port "$SERVER_PORT"; then
        warn "配置文件中的端口无效，已恢复默认端口 ${DEFAULT_PORT}。"
        SERVER_PORT="$DEFAULT_PORT"
    fi
    if ! validate_ip_address "$BIND_ADDR"; then
        warn "配置文件中的监听 IP 无效，已恢复为监听所有地址。"
        BIND_ADDR=""
    fi
}

save_config() {
    local tmp
    install -d -m 0755 "$(dirname "$CONFIG_FILE")"
    tmp="$(mktemp "${CONFIG_FILE}.XXXXXX")" || {
        err "无法创建临时配置文件。"
        return 1
    }
    {
        printf 'SERVER_PORT="%s"\n' "$SERVER_PORT"
        printf 'BIND_ADDR="%s"\n' "$BIND_ADDR"
    } > "$tmp" || {
        rm -f "$tmp"
        return 1
    }
    chmod 0600 "$tmp"
    chown root:root "$tmp"
    if ! mv -f "$tmp" "$CONFIG_FILE"; then
        rm -f "$tmp"
        err "写入配置文件失败。"
        return 1
    fi
}

is_installed() { command -v iperf3 >/dev/null 2>&1; }

disable_debian_default_service() {
    if systemctl list-unit-files --no-legend 2>/dev/null |
        awk '$1 == "iperf3.service" { found=1 } END { exit !found }'; then
        systemctl disable --now iperf3.service >/dev/null 2>&1 || true
    fi
}

install_iperf3() {
    lock_begin || return 1
    info "正在更新软件源..."
    if ! apt-get update; then
        err "apt-get update 失败；未继续安装。"
        lock_end
        return 1
    fi
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y iperf3; then
        err "iperf3 安装失败，请检查软件源和网络。"
        lock_end
        return 1
    fi
    disable_debian_default_service
    if is_installed; then
        ok "iperf3 安装完成：$(iperf3 --version 2>/dev/null | head -n 1)"
        lock_end
        return 0
    fi
    err "安装命令结束，但没有检测到 iperf3 可执行文件。"
    lock_end
    return 1
}

ensure_installed() {
    if ! is_installed; then
        warn "尚未安装 iperf3，开始自动安装。"
        install_iperf3 || return 1
    fi
}

ufw_is_active() {
    command -v ufw >/dev/null 2>&1 &&
        ufw status 2>/dev/null | grep -q '^Status: active'
}

ufw_rule_exists() {
    local port="$1" proto="$2"
    ufw status 2>/dev/null |
        awk -v p="${port}/${proto}" '
            $1 == p && $2 == "ALLOW" { found=1 }
            END { exit !found }
        '
}

ufw_allow_managed() {
    local port="$1" proto
    ufw_is_active || {
        warn "UFW 未启用；请自行检查 nftables/iptables 和云厂商安全组。"
        return 0
    }

    install -d -m 0755 "$(dirname "$STATE_FILE")"
    touch "$STATE_FILE"
    chmod 0600 "$STATE_FILE"

    for proto in tcp udp; do
        if ufw_rule_exists "$port" "$proto"; then
            info "UFW 已存在 ${port}/${proto} 放行规则，不接管该规则。"
            continue
        fi
        if ufw allow "${port}/${proto}" comment "iperf3-mgr" >/dev/null; then
            printf '%s/%s\n' "$port" "$proto" >> "$STATE_FILE"
            ok "已添加 UFW ${port}/${proto} 规则。"
        else
            warn "添加 UFW ${port}/${proto} 规则失败，请手动检查。"
        fi
    done
}

ufw_remove_managed() {
    local -a nums=()
    local n
    ufw_is_active || return 0
    [[ -f "$STATE_FILE" ]] || return 0

    # Only delete rules carrying our explicit comment marker; highest rule
    # number first because UFW renumbers the list after each deletion.
    mapfile -t nums < <(
        ufw status numbered 2>/dev/null |
            sed -n '/iperf3-mgr/ s/^[[:space:]]*\[\([0-9][0-9]*\)\].*/\1/p' |
            sort -rn
    )
    for n in "${nums[@]}"; do
        ufw --force delete "$n" >/dev/null 2>&1 || true
    done
    rm -f "$STATE_FILE"
}

handle_firewall() {
    local port="$1"
    local answer
    if ! ufw_is_active; then
        warn "未检测到启用中的 UFW；请确认系统防火墙及云安全组已放行 ${port}/tcp 和 ${port}/udp。"
        return 0
    fi
    read -rp "检测到 UFW 已启用，是否放行 ${port}/tcp 与 ${port}/udp？[Y/n]: " answer
    answer="${answer:-Y}"
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        ufw_allow_managed "$port"
    else
        info "未修改 UFW 规则。"
    fi
}

write_service_file() {
    local port="$1" bind="$2" exec_line
    exec_line="/usr/bin/iperf3 -s -p ${port} --forceflush"
    [[ -n "$bind" ]] && exec_line+=" -B ${bind}"

    local tmp
    tmp="$(mktemp "${SERVICE_FILE}.XXXXXX")" || return 1
    cat > "$tmp" <<EOF
[Unit]
Description=iperf3 Network Performance Server (Managed)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=${exec_line}
Restart=on-failure
RestartSec=3
TimeoutStopSec=10
KillSignal=SIGINT
DynamicUser=yes
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$tmp"
    chown root:root "$tmp"
    if ! mv -f "$tmp" "$SERVICE_FILE"; then
        rm -f "$tmp"
        return 1
    fi
}

start_or_config_server() {
    ensure_installed || return 1
    lock_begin || return 1
    load_config

    msg "\n${BOLD}--- 配置并启动 iperf3 服务端 ---${NC}"
    local input_port input_bind
    read -rp "监听端口 [默认: ${SERVER_PORT}]: " input_port || {
        lock_end
        return 1
    }
    input_port="${input_port:-$SERVER_PORT}"
    if ! validate_port "$input_port"; then
        err "端口必须是 1–65535 的整数。"
        lock_end
        return 1
    fi

    read -rp "绑定监听 IP（留空=所有地址；输入 all 也可清空）[当前: ${BIND_ADDR:-全部}]: " input_bind || {
        lock_end
        return 1
    }
    if [[ "$input_bind" == "all" || "$input_bind" == "ALL" ]]; then
        BIND_ADDR=""
    elif [[ -n "$input_bind" ]]; then
        BIND_ADDR="$input_bind"
    fi
    if ! validate_ip_address "$BIND_ADDR"; then
        err "监听地址不是有效的 IPv4 或 IPv6 地址。"
        lock_end
        return 1
    fi

    SERVER_PORT="$((10#$input_port))"
    save_config || {
        lock_end
        return 1
    }
    write_service_file "$SERVER_PORT" "$BIND_ADDR" || {
        err "生成 systemd 服务文件失败。"
        lock_end
        return 1
    }

    # The Debian package unit may otherwise compete for the default port.
    disable_debian_default_service
    systemctl daemon-reload || {
        err "systemd daemon-reload 失败。"
        lock_end
        return 1
    }
    if ! systemctl enable --now "${SERVICE_NAME}.service"; then
        err "服务启动失败，最近日志如下："
        journalctl -u "${SERVICE_NAME}.service" -n 30 --no-pager
        lock_end
        return 1
    fi

    sleep 1
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "服务端运行中；端口 ${SERVER_PORT}，绑定地址 ${BIND_ADDR:-全部}。"
        handle_firewall "$SERVER_PORT"
    else
        err "服务端未能保持运行："
        journalctl -u "${SERVICE_NAME}.service" -n 30 --no-pager
        lock_end
        return 1
    fi
    lock_end
}

stop_server() {
    lock_begin || return 1
    systemctl disable --now "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        err "服务停止失败。"
        lock_end
        return 1
    fi
    ok "托管服务已停止，并已取消开机自启。"
    lock_end
}

server_status() {
    load_config
    msg "\n${BOLD}--- 服务端状态 ---${NC}"
    if [[ -f "$SERVICE_FILE" ]]; then
        systemctl status "${SERVICE_NAME}.service" --no-pager -l 2>&1 | head -n 18 || true
    else
        warn "尚未创建托管服务。"
    fi
    msg "\n${BOLD}--- iperf3 监听端口 ---${NC}"
    if command -v ss >/dev/null 2>&1; then
        ss -tulnp 2>/dev/null | grep -E 'Netid|iperf3' || echo "未检测到 iperf3 监听端口。"
    else
        warn "缺少 ss 命令（iproute2）。"
    fi
    msg "\n${BOLD}--- 本机全局 IP ---${NC}"
    ip -brief addr show scope global 2>/dev/null | awk '{print $1, $3}' || true
}

view_server_logs() {
    if [[ ! -f "$SERVICE_FILE" ]]; then
        warn "尚未配置托管服务端。"
        return
    fi
    info "正在跟踪服务端日志，按 Ctrl+C 返回。"
    journalctl -u "${SERVICE_NAME}.service" -n 30 -f || true
}

valid_target_host() {
    local h="${1:-}"
    [[ -n "$h" && ${#h} -le 253 && "$h" =~ ^[A-Za-z0-9._:%-]+$ && "$h" != -* ]]
}

valid_bandwidth() {
    local b="${1:-}"
    [[ "$b" =~ ^([0-9]+([KkMmGg])?|[0-9]+[.]?[0-9]*[KkMmGg])$ ]]
}

run_client_test() {
    ensure_installed || return 1
    msg "\n${BOLD}--- iperf3 客户端测速 ---${NC}"

    local target_host target_port mode duration parallel omit_sec default_parallel
    read -rp "目标服务端 IP 或域名: " target_host || return 1
    if ! valid_target_host "$target_host"; then
        err "目标地址为空或包含不支持的字符。"
        return 1
    fi

    read -rp "目标端口 [默认: 5201]: " target_port || return 1
    target_port="${target_port:-5201}"
    if ! validate_port "$target_port"; then
        err "无效端口；请输入 1–65535 的整数。"
        return 1
    fi
    target_port="$((10#$target_port))"

    msg "\n请选择测试模式："
    printf '  1) TCP 上传\n  2) TCP 下载（反向）\n  3) TCP 双向并发\n  4) UDP 上传\n  5) UDP 下载（反向）\n'
    read -rp "选择 [1-5，默认 1]: " mode || return 1
    mode="${mode:-1}"
    [[ "$mode" =~ ^[1-5]$ ]] || {
        err "无效的测试模式。"
        return 1
    }

    read -rp "测试时长（秒，1-${MAX_DURATION}）[默认 10]: " duration || return 1
    duration="${duration:-10}"
    if ! validate_uint_range "$duration" 1 "$MAX_DURATION"; then
        err "测试时长必须为 1–${MAX_DURATION} 的整数。"
        return 1
    fi
    duration="$((10#$duration))"

    default_parallel=4
    [[ "$mode" == 4 || "$mode" == 5 ]] && default_parallel=1
    read -rp "并发流数量（-P，1-${MAX_PARALLEL}）[默认 ${default_parallel}]: " parallel || return 1
    parallel="${parallel:-$default_parallel}"
    if ! validate_uint_range "$parallel" 1 "$MAX_PARALLEL"; then
        err "并发数必须为 1–${MAX_PARALLEL} 的整数。"
        return 1
    fi
    parallel="$((10#$parallel))"

    read -rp "忽略慢启动秒数（-O，0-$((duration - 1))）[默认 2]: " omit_sec || return 1
    omit_sec="${omit_sec:-2}"
    if ! validate_uint_range "$omit_sec" 0 "$((duration - 1))"; then
        err "忽略秒数必须为 0 至 $((duration - 1)) 的整数。"
        return 1
    fi
    omit_sec="$((10#$omit_sec))"

    local -a cmd=(iperf3 -c "$target_host" -p "$target_port" -t "$duration" -P "$parallel" -O "$omit_sec")
    local mode_tag udp_bw
    case "$mode" in
        1) mode_tag="tcp_up" ;;
        2) cmd+=(-R); mode_tag="tcp_down" ;;
        3) cmd+=(--bidir); mode_tag="tcp_bidir" ;;
        4|5)
            read -rp "UDP 目标带宽（例如 100M、1G、0）[默认 100M]: " udp_bw || return 1
            udp_bw="${udp_bw:-100M}"
            if ! valid_bandwidth "$udp_bw"; then
                err "带宽格式无效；示例：100M、1G、500K、0。"
                return 1
            fi
            cmd+=(-u -b "$udp_bw")
            if [[ "$mode" == 5 ]]; then
                cmd+=(-R)
                mode_tag="udp_down"
            else
                mode_tag="udp_up"
            fi
            ;;
    esac

    local timestamp safe_host log_file rc
    timestamp="$(date +%Y%m%d_%H%M%S_%N)"
    safe_host="${target_host//[^a-zA-Z0-9._-]/_}"
    log_file="$(mktemp "${LOG_DIR}/test_${timestamp}_${safe_host}_${mode_tag}_XXXXXX.log")" || {
        err "无法创建测速日志。"
        return 1
    }

    msg "\n${CYAN}[执行命令]${NC} $(printf '%q ' "${cmd[@]}")"
    msg "${CYAN}[日志文件]${NC} ${log_file}"
    {
        echo "============================================================"
        echo "开始时间: $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "iperf3 版本: $(iperf3 --version 2>/dev/null | head -n 1)"
        echo "目标: ${target_host}:${target_port}"
        echo "模式: ${mode_tag}"
        echo "测试时长: ${duration}s；并发流: ${parallel}；忽略: ${omit_sec}s"
        echo "TCP 拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)"
        printf '命令:'
        printf ' %q' "${cmd[@]}"
        printf '\n============================================================\n'
    } > "$log_file"

    if "${cmd[@]}" 2>&1 | tee -a "$log_file"; then
        rc=0
        ok "测试完成。"
    else
        rc=$?
        err "测速失败，iperf3/tee 返回状态：${rc}。"
    fi
    {
        echo
        echo "结束时间: $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "退出状态: ${rc}"
    } >> "$log_file"
    msg "报告已保存：${log_file}"
    return "$rc"
}

manage_logs() {
    local -a logs=()
    local choice f i=1
    mapfile -t logs < <(
        find "$LOG_DIR" -maxdepth 1 -type f -name 'test_*.log' -printf '%T@ %p\n' 2>/dev/null |
            sort -rn | head -n 15 | cut -d' ' -f2-
    )
    msg "\n${BOLD}--- 最近测速报告（最多显示 15 条）---${NC}"
    if (( ${#logs[@]} == 0 )); then
        warn "暂无历史测速日志。"
        return
    fi
    for f in "${logs[@]}"; do
        printf '  %2d) %s (%s)\n' "$i" "$(basename "$f")" "$(du -h "$f" 2>/dev/null | awk '{print $1}')"
        ((i += 1))
    done
    printf '   c) 清空本工具全部测速日志\n   0) 返回\n'
    read -rp "选择日志编号: " choice || return
    case "$choice" in
        0|"") return ;;
        c|C)
            read -rp "确认删除 ${LOG_DIR} 中所有 test_*.log？[y/N]: " choice || return
            if [[ "$choice" =~ ^[Yy]$ ]]; then
                find "$LOG_DIR" -maxdepth 1 -type f -name 'test_*.log' -delete
                ok "测速日志已清理。"
            else
                info "已取消。"
            fi
            ;;
        *)
            if [[ "$choice" =~ ^[0-9]{1,2}$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#logs[@]} )); then
                f="${logs[$((10#$choice - 1))]}"
                msg "\n${CYAN}--- $(basename "$f") ---${NC}"
                cat -- "$f"
            else
                err "无效选项。"
            fi
            ;;
    esac
}

uninstall_all() {
    local confirm rm_pkg rm_log
    msg "\n${RED}${BOLD}警告：将移除本工具创建的 systemd 服务和配置。${NC}"
    read -rp "确认继续？[y/N]: " confirm || return
    [[ "$confirm" =~ ^[Yy]$ ]] || {
        info "已取消。"
        return
    }

    lock_begin || return 1
    load_config
    systemctl disable --now "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
    rm -f "$SERVICE_FILE" "$CONFIG_FILE"
    systemctl daemon-reload || warn "systemd daemon-reload 执行失败。"
    ufw_remove_managed
    lock_end

    read -rp "是否同时卸载系统 iperf3 软件包？[y/N]: " rm_pkg || rm_pkg=N
    if [[ "$rm_pkg" =~ ^[Yy]$ ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get remove --purge -y iperf3
        apt-get autoremove -y
    fi
    read -rp "是否删除测速日志目录 ${LOG_DIR}？[y/N]: " rm_log || rm_log=N
    if [[ "$rm_log" =~ ^[Yy]$ ]]; then
        rm -rf -- "$LOG_DIR"
    fi
    ok "托管服务和配置清理完成。"
}

show_banner() {
    clear 2>/dev/null || true
    load_config
    local pkg_status srv_status tcp_cc ver
    pkg_status="${RED}未安装${NC}"
    if is_installed; then
        ver="$(iperf3 --version 2>/dev/null | head -n 1 | awk '{print $2}')"
        pkg_status="${GREEN}已安装 (v${ver:-未知})${NC}"
    fi
    srv_status="${YELLOW}未运行${NC}"
    if systemctl is-active --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
        srv_status="${GREEN}运行中（端口 ${SERVER_PORT}）${NC}"
    fi
    tcp_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)"
    msg "${CYAN}========================================================${NC}"
    msg "${BOLD}       Debian 12 iperf3 测速与服务端管理工具 V2.0${NC}"
    msg "${CYAN}========================================================${NC}"
    msg "  组件状态：${pkg_status}    TCP 拥塞控制：${BOLD}${tcp_cc}${NC}"
    msg "  服务端状态：${srv_status}"
    msg "${CYAN}--------------------------------------------------------${NC}"
}

main_menu() {
    local opt
    while true; do
        show_banner
        msg "  ${BOLD}[服务端管理]${NC}"
        printf '    1. 安装 / 更新 iperf3\n    2. 启动 / 重新配置服务端\n    3. 停止服务端\n    4. 查看服务端状态与本机 IP\n    5. 实时查看服务端日志\n\n'
        msg "  ${BOLD}[客户端测速与日志]${NC}"
        printf '    6. 启动客户端网络测速\n    7. 查看 / 清理历史测速报告\n\n'
        msg "  ${BOLD}[系统维护]${NC}"
        printf '    8. 卸载托管服务与清理\n    0. 退出脚本\n'
        msg "${CYAN}--------------------------------------------------------${NC}"
        read -rp "请输入操作编号 [0-8]: " opt || {
            printf '\n'
            break
        }
        case "$opt" in
            1) install_iperf3 ;;
            2) start_or_config_server ;;
            3) stop_server ;;
            4) server_status ;;
            5) view_server_logs ;;
            6) run_client_test ;;
            7) manage_logs ;;
            8) uninstall_all ;;
            0) ok "已退出。"; break ;;
            *) err "请输入 0–8 之间的有效数字。" ;;
        esac
        printf '\n'
        read -rp "按回车键返回主菜单..." _ || break
    done
}

check_root
check_os
main_menu
