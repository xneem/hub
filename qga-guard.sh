#!/usr/bin/env bash
# qga-guard v2.0 —— VPS 内 qemu-guest-agent 审计与加固工具
#
# 交互模式:  sudo bash 当前文件名
# 命令行模式: sudo bash 当前文件名 --help
#
# 说明：
#  * 本工具只能管住 qemu-ga 这一条通道。宿主机掌控虚拟硬件，可直接读写
#    磁盘/内存，无法防御恶意宿主；它的价值是收窄 agent 暴露的高危能力并留痕。
#  * qemu-ga 默认几乎不记录 RPC 请求，需开启 verbose 后才有审计意义。

set -u

# ----------------------------- 基础定义 -----------------------------
if [[ -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'
    CYAN=$'\033[0;36m'; PLAIN=$'\033[0m'; USE_COLOR=1
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; PLAIN=''; USE_COLOR=0
fi

SERVICE_NAME=""
QGA_BIN=""
QGA_CONF="${QGA_CONF:-/etc/qemu/qemu-ga.conf}"
VIRTIO_DIR="/dev/virtio-ports"
AUDIT_RULES="/etc/audit/rules.d/qga-guard.rules"
MARK_BEGIN="# >>> qga-guard (managed) >>>"
MARK_END="# <<< qga-guard (managed) <<<"
YES=0
TMP_FILES=()
NEW_SCRIPT_PATH=""

# 推荐屏蔽的高危 RPC（远程执行 / 读写文件 / 改密码 / 注入 SSH 公钥）
RECOMMENDED_BLOCK=(
    guest-exec guest-exec-status
    guest-file-open guest-file-close guest-file-read guest-file-write
    guest-file-seek guest-file-flush
    guest-set-user-password
    guest-ssh-add-authorized-keys guest-ssh-remove-authorized-keys
)

# 日志里需要重点关注的关键字
HIGH_RE='guest-(exec|file-|set-user-password|ssh-|shutdown|fsfreeze-(freeze|thaw)|set-)'

# journalctl 中 -u 与 "+" 不能混用，改用位置匹配项：
# 服务自身日志 + systemd 对该单元的启停记录 + 进程名为 qemu-ga 的日志
qga_journal() {
    journalctl "$@" _SYSTEMD_UNIT="${SERVICE_NAME}.service" + UNIT="${SERVICE_NAME}.service" + _COMM=qemu-ga
}

info()  { printf '%s\n' "${CYAN}$*${PLAIN}"; }
ok()    { printf '%s\n' "${GREEN}[成功] $*${PLAIN}"; }
warn()  { printf '%s\n' "${YELLOW}[提示] $*${PLAIN}"; }
err()   { printf '%s\n' "${RED}[错误] $*${PLAIN}" >&2; }

cleanup() {
    local f
    for f in "${TMP_FILES[@]+"${TMP_FILES[@]}"}"; do rm -f "$f"; done
    if [[ -n "$NEW_SCRIPT_PATH" && -f "$NEW_SCRIPT_PATH" ]]; then
        printf '\n%s\n' "${GREEN}[文件轮换] 下次请执行: bash ${NEW_SCRIPT_PATH}${PLAIN}"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# 纯随机名（不含固定前后缀，避免被按特征名检索）
rand_name() {
    local r
    r=$(head -c 64 /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \n' | head -c 10)
    printf '%s' "${r:-$(date +%s%N | tail -c 11)}"
}

# 文件轮换：启动时把脚本原地改名为随机文件名（原名立即消失）。
# 用 mv 而非“拷贝 + 退出时删除”：任何时刻磁盘上只有一份，
# 即使被 kill -9 / 断电，也不会残留旧名字的副本。
# 已运行中的 bash 持有原 inode，改名不影响继续执行。
rotate_self() {
    local src dir new
    src=$(readlink -f -- "$0" 2>/dev/null) || return 0
    if [[ ! -f "$src" || "$src" == /dev/* || "$src" == /proc/* ]]; then
        warn "脚本不是本地常规文件（管道/进程替换运行），跳过文件轮换。"
        return 0
    fi
    dir=$(dirname -- "$src")
    new="${dir}/$(rand_name)"
    while [[ -e "$new" ]]; do new="${dir}/$(rand_name)"; done
    if mv -- "$src" "$new" 2>/dev/null; then
        chmod 700 "$new" 2>/dev/null
        NEW_SCRIPT_PATH="$new"
        printf '%s\n' "${YELLOW}[文件轮换] 原文件名已清除，当前脚本: ${new}${PLAIN}"
    else
        warn "文件改名失败（目录无写权限？），保留原文件。"
    fi
}

mktmp() { local f; f=$(mktemp) || return 1; TMP_FILES+=("$f"); printf '%s' "$f"; }

confirm() { # $1 提示语；--yes 时直接通过；无交互终端且无 --yes 时拒绝
    [[ $YES -eq 1 ]] && return 0
    [[ -t 0 ]] || { err "需要确认但当前非交互环境，请加 --yes"; return 1; }
    local a; read -rp "$1 [y/N]: " a || return 1
    [[ "$a" =~ ^[yY]$ ]]
}

# ----------------------------- 环境检查 -----------------------------
check_env() {
    if [[ $EUID -ne 0 ]]; then
        err "请使用 root 运行（例如: sudo bash ${0##*/}）"; exit 1
    fi
    if ! command -v systemctl >/dev/null 2>&1 || ! command -v journalctl >/dev/null 2>&1; then
        err "未检测到 systemd (systemctl/journalctl)。Alpine/OpenRC 等系统暂不支持。"; exit 1
    fi
    local c
    for c in qemu-guest-agent qemu-ga; do
        if systemctl cat "$c.service" >/dev/null 2>&1; then SERVICE_NAME="$c"; break; fi
    done
    if [[ -z "$SERVICE_NAME" ]]; then
        err "未找到 qemu-guest-agent / qemu-ga 服务，可能未安装。"; exit 1
    fi
    QGA_BIN=$(command -v qemu-ga 2>/dev/null || true)
    [[ -z "$QGA_BIN" && -x /usr/sbin/qemu-ga ]] && QGA_BIN=/usr/sbin/qemu-ga
    return 0
}

svc_state() { # $1: is-active / is-enabled，修复 "inactive\nunknown" 双行问题
    local out
    out=$(systemctl "$1" "$SERVICE_NAME" 2>/dev/null) || true
    printf '%s' "${out:-unknown}" | head -n 1
}

effective_cmdline() { # 优先取运行中进程，其次取 unit 定义
    local pid
    pid=$(pgrep -x qemu-ga 2>/dev/null | head -n 1)
    if [[ -n "$pid" && -r "/proc/$pid/cmdline" ]]; then
        tr '\0' ' ' < "/proc/$pid/cmdline"
    else
        systemctl show -p ExecStart --value "$SERVICE_NAME" 2>/dev/null | head -n 1
    fi
}

# ----------------------------- 日志查询 -----------------------------
read -r -d '' AWK_PROG <<'EOF'
/^-- / { next }
NF < 4 { next }
{
    split($1, dt, "T"); d = dt[1]; t = substr(dt[2], 1, 8)
    proc = $3
    msg = $4
    for (i = 5; i <= NF; i++) msg = msg " " $i
    gsub(/\t/, " ", msg)
    low = tolower(msg)

    type = "OTHER"; risk = "INFO"
    if (msg ~ /guest-fsfreeze-status/)                       { type = "QUERY";    risk = "LOW" }
    else if (msg ~ /guest-exec/)                             { type = "EXEC";     risk = "HIGH" }
    else if (msg ~ /guest-file-/)                            { type = "FILE";     risk = "HIGH" }
    else if (msg ~ /guest-set-user-password/)                { type = "PASSWD";   risk = "HIGH" }
    else if (msg ~ /guest-ssh-/)                             { type = "SSHKEY";   risk = "HIGH" }
    else if (msg ~ /guest-shutdown/)                         { type = "SHUTDOWN"; risk = "MED" }
    else if (msg ~ /guest-fsfreeze-(freeze|thaw)/)           { type = "FREEZE";   risk = "MED" }
    else if (msg ~ /guest-set-/)                             { type = "SETCFG";   risk = "MED" }
    else if (msg ~ /guest-(ping|sync|info|get-|network-get)/){ type = "QUERY";    risk = "LOW" }
    else if (proc ~ /^systemd/)                              { type = "SERVICE";  risk = "INFO" }
    else if (low ~ /(error|fail|warn|denied|blocked)/)       { type = "WARN";     risk = "MED" }

    if (mode == "normal" && risk == "LOW") next
    if (mode == "high" && risk != "HIGH" && risk != "MED") next

    printf "%s\t%s\t%s\t%s\t%s\n", d, t, risk, type, substr(msg, 1, 180)
}
EOF

# 全局：J_ARGS(journalctl 范围参数) RANGE_DESC LOG_MODE
J_ARGS=(); RANGE_DESC="最近100条"; LOG_MODE="normal"

norm_since() { # 24h -> "24 hours ago"
    local s="$1" n u
    if [[ "$s" =~ ^([0-9]+)([smhdw])$ ]]; then
        n="${BASH_REMATCH[1]}"; u="${BASH_REMATCH[2]}"
        case "$u" in
            s) u=seconds;; m) u=minutes;; h) u=hours;; d) u=days;; w) u=weeks;;
        esac
        printf '%s %s ago' "$n" "$u"
    else
        printf '%s' "$s"
    fi
}

valid_since() { journalctl --since "$1" -n 0 -q >/dev/null 2>&1; }

# 生成纯文本表格到 $1 文件，返回行数于全局 ROW_COUNT
build_table() {
    local out="$1" rows errf
    rows=$(mktmp); errf=$(mktmp)
    qga_journal -o short-iso --no-pager ${J_ARGS[@]+"${J_ARGS[@]}"} 2>"$errf" \
        | awk -v mode="$LOG_MODE" "$AWK_PROG" > "$rows"
    ROW_COUNT=$(wc -l < "$rows" | tr -d ' ')
    if [[ "$ROW_COUNT" -eq 0 ]]; then
        [[ -s "$errf" ]] && { err "journalctl 报错:"; cat "$errf" >&2; }
        : > "$out"; return 0
    fi
    {
        printf 'DATE\tTIME\tRISK\tTYPE\tMESSAGE\n'
        cat "$rows"
    } | { command -v column >/dev/null 2>&1 && column -t -s $'\t' || cat; } > "$out"
}

colorize() {
    if [[ $USE_COLOR -eq 1 ]]; then
        sed -e "s/ HIGH / ${RED}HIGH${PLAIN} /" -e "s/ MED  / ${YELLOW}MED${PLAIN}  /"
    else
        cat
    fi
}

show_logs() { # 使用全局 J_ARGS / LOG_MODE / RANGE_DESC
    local table
    table=$(mktmp)
    info "正在提取日志（范围：${RANGE_DESC}；视图：${LOG_MODE}）..."
    build_table "$table"
    if [[ "$ROW_COUNT" -eq 0 ]]; then
        warn "该范围内没有符合条件的记录。"
        if ! verbose_enabled; then
            warn "当前未开启 verbose，qemu-ga 不会记录宿主机 RPC 调用，请先在菜单中开启详细日志。"
        fi
        return 1
    fi
    if [[ -t 1 && "$ROW_COUNT" -gt 50 ]]; then
        colorize < "$table" | less -R
    else
        colorize < "$table"
    fi
    printf '\n共 %s 条。RISK: HIGH=高危操作 MED=中危 LOW=只读查询(默认隐藏) INFO=普通\n' "$ROW_COUNT"
    LAST_TABLE="$table"
    return 0
}

export_logs() { # $1 目标路径
    local path="$1" table="${LAST_TABLE:-}"
    [[ -n "$table" && -f "$table" ]] || { err "没有可导出的结果"; return 1; }
    if ( umask 077
         {
             echo "=== QEMU Guest Agent 审计日志 ==="
             echo "导出时间: $(date '+%Y-%m-%d %H:%M:%S')"
             echo "查询范围: ${RANGE_DESC}  视图: ${LOG_MODE}"
             echo
             cat "$table"
         } > "$path" ) 2>/dev/null; then
        ok "已导出至 ${path}（权限 600，日志可能含敏感参数，请妥善保管）"
    else
        err "导出失败，请检查路径权限"; return 1
    fi
}

select_range() {
    echo; info "--- 选择日志范围 ---"
    echo "1. 最近 100 条（默认）"
    echo "2. 自定义最近条数"
    echo "3. 按时间范围（24h / 7d / 30d / 自定义）"
    echo "4. 全部历史"
    local opt n s t
    read -rp "请选择 [1-4，默认 1]: " opt || return 1
    J_ARGS=(); RANGE_DESC="最近100条"
    case "${opt:-1}" in
        2)  read -rp "条数: " n
            if [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]]; then J_ARGS=(-n "$n"); RANGE_DESC="最近${n}条"
            else warn "输入无效，使用默认 100 条"; J_ARGS=(-n 100); fi ;;
        3)  echo "  a) 24 小时  b) 7 天  c) 30 天  d) 自定义起始时间（如 2026-12-01 00:00:00）"
            read -rp "请选择 [a-d]: " t
            case "$t" in
                a|A) J_ARGS=(--since "24 hours ago"); RANGE_DESC="最近24小时" ;;
                b|B) J_ARGS=(--since "7 days ago");   RANGE_DESC="最近7天" ;;
                c|C) J_ARGS=(--since "30 days ago");  RANGE_DESC="最近30天" ;;
                d|D) read -rp "起始时间: " s; s=$(norm_since "$s")
                     if valid_since "$s"; then J_ARGS=(--since "$s"); RANGE_DESC="自${s}起"
                     else err "时间格式无法识别，已回退到最近 24 小时"; J_ARGS=(--since "24 hours ago"); RANGE_DESC="最近24小时"; fi ;;
                *)   warn "输入无效，使用最近 24 小时"; J_ARGS=(--since "24 hours ago"); RANGE_DESC="最近24小时" ;;
            esac ;;
        4)  RANGE_DESC="全部历史" ;;
        *)  J_ARGS=(-n 100) ;;
    esac
    echo; echo "视图: 1) 常规(隐藏只读查询,默认)  2) 全部  3) 仅高危/中危"
    read -rp "请选择 [1-3]: " t
    case "${t:-1}" in 2) LOG_MODE=all ;; 3) LOG_MODE=high ;; *) LOG_MODE=normal ;; esac
}

query_logs_interactive() {
    select_range || return
    if show_logs; then
        local e p def
        read -rp "是否导出结果到文件？[y/N]: " e || return
        if [[ "$e" =~ ^[yY]$ ]]; then
            def="/root/$(rand_name)"
            read -rp "导出路径（回车默认 ${def}）: " p
            export_logs "${p:-$def}"
        fi
    fi
}

# ----------------------------- 配置管理 -----------------------------
conf_has_verbose() {
    [[ -f "$QGA_CONF" ]] && grep -Eq '^[[:space:]]*verbose[[:space:]]*=[[:space:]]*(true|1|yes)' "$QGA_CONF"
}

verbose_enabled() {
    conf_has_verbose && return 0
    [[ " $(effective_cmdline) " =~ [[:space:]](-v|--verbose)[[:space:]] ]]
}

block_key() { # 新版 block-rpcs，旧版 blacklist
    if [[ -n "$QGA_BIN" ]] && "$QGA_BIN" --help 2>&1 | grep -q -- '--block-rpcs'; then
        echo block-rpcs
    else
        echo blacklist
    fi
}

managed_val() { # $1 key，从受管区块读取
    [[ -f "$QGA_CONF" ]] || return 0
    awk -v b="$MARK_BEGIN" -v e="$MARK_END" -v k="$1" '
        $0==b {in_=1; next} $0==e {in_=0; next}
        in_ { split($0, kv, "="); if (kv[1]==k || (k=="block" && (kv[1]=="block-rpcs"||kv[1]=="blacklist"))) { sub(/^[^=]*=/, ""); print; exit } }
    ' "$QGA_CONF"
}

supported_rpcs() {
    [[ -n "$QGA_BIN" ]] || return 0
    "$QGA_BIN" -b '?' 2>&1 | grep -oE 'guest-[a-z0-9-]+' | sort -u
}

# $1 屏蔽列表(逗号分隔,空=不屏蔽)  $2 verbose(true/false/空)
write_guard_conf() {
    local blk="$1" vb="$2" tmp key restore=0
    key=$(block_key)
    [[ -z "$blk" && -z "$vb" ]] && restore=1
    tmp=$(mktmp)
    mkdir -p "$(dirname "$QGA_CONF")"
    if [[ -f "$QGA_CONF" ]]; then
        cp -p "$QGA_CONF" "${QGA_CONF}.bak.$(date +%Y%m%d%H%M%S)" || { err "备份配置失败"; return 1; }
    fi
    awk -v b="$MARK_BEGIN" -v e="$MARK_END" -v key="$key" -v blk="$blk" -v vb="$vb" -v restore="$restore" '
        function emit() {
            if (blk != "" || vb != "") {
                print b
                if (blk != "") print key "=" blk
                if (vb != "")  print "verbose=" vb
                print e
            }
            done = 1
        }
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        skip { next }
        /^#qga-guard-disabled# / { if (restore) { sub(/^#qga-guard-disabled# /, ""); print; next } else { print; next } }
        /^[ \t]*(block-rpcs|blacklist|verbose)[ \t]*=/ { if (!restore) { print "#qga-guard-disabled# " $0; next } }
        { print }
        /^\[general\][ \t]*$/ && !done { emit() }
        END { if (!done && (blk != "" || vb != "")) { print "[general]"; emit() } }
    ' "${QGA_CONF}" > "$tmp" 2>/dev/null
    # 配置文件不存在时，直接生成新文件
    if [[ ! -f "$QGA_CONF" ]]; then
        {
            echo "[general]"
            if [[ -n "$blk" || -n "$vb" ]]; then
                echo "$MARK_BEGIN"
                [[ -n "$blk" ]] && echo "${key}=${blk}"
                [[ -n "$vb" ]] && echo "verbose=${vb}"
                echo "$MARK_END"
            fi
        } > "$tmp"
    fi
    cat "$tmp" > "$QGA_CONF" && chmod 644 "$QGA_CONF"
}

apply_and_restart() {
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        systemctl restart "$SERVICE_NAME" && ok "配置已写入并重启 ${SERVICE_NAME}" || err "重启失败，请查看 journalctl -u ${SERVICE_NAME}"
    else
        warn "配置已写入；服务当前未运行，下次启动时生效"
    fi
    local cl; cl=$(effective_cmdline)
    if [[ "$cl" =~ (-b|--block-rpcs|--blacklist) ]]; then
        warn "检测到启动参数中本身带有 -b/--block-rpcs，可能与配置文件冲突或覆盖，请核对: ${cl}"
    fi
}

block_menu() {
    echo; info "--- RPC 黑名单管理 ---"
    echo "当前受管黑名单: $(managed_val block | sed 's/^$/（无）/')"
    echo "1. 应用推荐黑名单（屏蔽 远程执行/文件读写/改密码/注入SSH公钥）"
    echo "2. 自定义黑名单（逗号分隔，可先用 qemu-ga -b '?' 查看可屏蔽项）"
    echo "3. 移除本工具写入的黑名单"
    echo "0. 返回"
    local opt list sup r csv=() custom
    read -rp "请选择 [0-3]: " opt || return
    case "$opt" in
        1)  sup=$(supported_rpcs)
            if [[ -n "$sup" ]]; then
                for r in "${RECOMMENDED_BLOCK[@]}"; do grep -qx "$r" <<<"$sup" && csv+=("$r"); done
            else
                warn "无法获取本机支持的 RPC 列表，将使用完整推荐列表"; csv=("${RECOMMENDED_BLOCK[@]}")
            fi
            [[ ${#csv[@]} -gt 0 ]] || { warn "本机版本没有可屏蔽的推荐项"; return; }
            list=$(IFS=,; echo "${csv[*]}")
            echo "将屏蔽: $list"
            echo "屏蔽后：面板「重置密码 / 注入密钥 / 远程执行 / 文件传输」会失效；快照一致性、IP 显示、优雅关机不受影响。"
            confirm "确认应用？" || return
            write_guard_conf "$list" "$(managed_val verbose)" && apply_and_restart ;;
        2)  read -rp "RPC 列表: " custom
            custom=$(tr -d ' ' <<<"$custom")
            [[ "$custom" =~ ^[a-z0-9,-]+$ && -n "$custom" ]] || { err "格式无效"; return; }
            case ",$custom," in *,guest-sync,*|*,guest-ping,*|*,guest-sync-delimited,*)
                warn "屏蔽 guest-ping/guest-sync 会让面板认为 agent 离线" ;; esac
            confirm "确认应用？" || return
            write_guard_conf "$custom" "$(managed_val verbose)" && apply_and_restart ;;
        3)  confirm "确认移除黑名单？" || return
            write_guard_conf "" "$(managed_val verbose)" && apply_and_restart ;;
    esac
}

set_verbose() { # $1 on/off
    local v=false
    [[ "$1" == on ]] && v=true
    if [[ "$v" == true ]]; then
        warn "开启后日志可能包含 guest-set-user-password 的密码(base64)与 guest-exec 参数，journal 默认仅 root 可读，导出文件请妥善保管。"
    fi
    confirm "确认${1/on/开启}${1/off/关闭} verbose 日志？" || return
    write_guard_conf "$(managed_val block)" "$v" && apply_and_restart
}

# ----------------------------- journal 持久化 -----------------------------
journal_persistent() { [[ -d /var/log/journal ]]; }

enable_persistent_journal() {
    if journal_persistent; then ok "journal 已是持久化模式"; return; fi
    confirm "创建 /var/log/journal 并重启 journald，使日志重启后不丢失？" || return
    mkdir -p /var/log/journal && systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1
    systemctl restart systemd-journald && ok "已启用持久化日志"
}

# ----------------------------- auditd 兜底 -----------------------------
audit_menu() {
    echo; info "--- auditd 兜底监控 ---"
    echo "监控 /etc/shadow、passwd、sudoers、root SSH 目录、/etc/qemu 的变更，不依赖 qemu-ga 日志级别。"
    echo "注意：只能发现“文件被改了”，无法区分是你自己还是宿主机改的。"
    echo "1. 安装规则  2. 移除规则  3. 查询触发记录  0. 返回"
    local opt
    read -rp "请选择 [0-3]: " opt || return
    case "$opt" in
        1)  command -v auditctl >/dev/null 2>&1 || { err "未安装 auditd（Debian/Ubuntu: apt install auditd；RHEL: dnf install audit）"; return; }
            cat > "$AUDIT_RULES" <<'EOF'
-w /etc/shadow -p wa -k qga_guard
-w /etc/passwd -p wa -k qga_guard
-w /etc/group -p wa -k qga_guard
-w /etc/sudoers -p wa -k qga_guard
-w /etc/sudoers.d/ -p wa -k qga_guard
-w /root/.ssh/ -p wa -k qga_guard
-w /etc/qemu/ -p wa -k qga_guard
EOF
            if command -v augenrules >/dev/null 2>&1; then augenrules --load >/dev/null 2>&1; else auditctl -R "$AUDIT_RULES" >/dev/null 2>&1; fi
            ok "规则已写入 ${AUDIT_RULES}" ;;
        2)  rm -f "$AUDIT_RULES"; command -v augenrules >/dev/null 2>&1 && augenrules --load >/dev/null 2>&1; ok "规则已移除" ;;
        3)  command -v ausearch >/dev/null 2>&1 || { err "未安装 auditd"; return; }
            ausearch -k qga_guard -i 2>/dev/null | tail -n 60 || true ;;
    esac
}

# ----------------------------- 状态 -----------------------------
check_status() {
    echo; info "=== QEMU Guest Agent 状态 ==="
    local act en pid cl ver
    act=$(svc_state is-active); en=$(svc_state is-enabled)
    printf '服务名称   : %s\n' "$SERVICE_NAME"
    if [[ "$act" == active ]]; then printf '服务状态   : %s\n' "${GREEN}运行中 (active)${PLAIN}"
    else printf '服务状态   : %s\n' "${RED}未运行 (${act})${PLAIN}"; fi
    case "$en" in
        masked*) printf '开机/触发  : %s\n' "${YELLOW}已 mask（彻底禁用）${PLAIN}" ;;
        static)  printf '开机/触发  : static（由 udev 在 virtio 通道出现时拉起，需 mask 才能彻底关闭）\n' ;;
        *)       printf '开机/触发  : %s\n' "$en" ;;
    esac

    ver=$([[ -n "$QGA_BIN" ]] && "$QGA_BIN" --version 2>&1 | head -n 1)
    printf '程序版本   : %s\n' "${ver:-未知}"
    pid=$(pgrep -x qemu-ga 2>/dev/null | head -n 1)
    if [[ -n "$pid" ]]; then
        printf '进程 PID   : %s（启动于 %s）\n' "$pid" "$(ps -o lstart= -p "$pid" 2>/dev/null | xargs)"
    else
        printf '进程 PID   : %s\n' "${YELLOW}无运行中的 qemu-ga 进程${PLAIN}"
    fi
    cl=$(effective_cmdline)
    printf '启动参数   : %s\n' "${cl:-未知}"

    if verbose_enabled; then printf 'verbose日志: %s\n' "${GREEN}已开启（可审计 RPC 调用）${PLAIN}"
    else printf 'verbose日志: %s\n' "${RED}未开启 —— 宿主机的 RPC 调用不会被记录，审计结果不可信${PLAIN}"; fi

    local mb; mb=$(managed_val block)
    printf '受管黑名单 : %s\n' "${mb:-（无）}"
    if [[ "$cl" =~ (-b|--block-rpcs|--blacklist|--allow-rpcs) ]]; then
        printf '启动参数中的黑/白名单: %s\n' "$(grep -oE '(-b|--block-rpcs|--blacklist|--allow-rpcs)[= ][^ ]+' <<<"$cl" | tr '\n' ' ')"
    fi
    if [[ -z "$mb" && ! "$cl" =~ (-b|--block-rpcs|--blacklist|--allow-rpcs) ]]; then
        printf '%s\n' "${YELLOW}[风险] 未设置任何 RPC 黑名单：宿主机可远程执行命令、读写文件、改密码、注入 SSH 公钥${PLAIN}"
    fi

    echo "--- 通道 ---"
    if [[ -d "$VIRTIO_DIR" ]] && compgen -G "$VIRTIO_DIR/*" >/dev/null; then
        ls -l "$VIRTIO_DIR" | tail -n +2 | awk '{print "  " $9 " -> " $11}'
    else
        printf '  %s\n' "${YELLOW}未检测到 virtio-ports 通道${PLAIN}"
    fi
    [[ -e /dev/vport0p1 ]] && echo "  存在 /dev/vport*"
    command -v spice-vdagent >/dev/null 2>&1 && warn "检测到 spice-vdagent，也是一条宿主交互通道"

    echo "--- 日志 ---"
    if journal_persistent; then printf 'journal持久化: %s\n' "${GREEN}是${PLAIN}"
    else printf 'journal持久化: %s\n' "${YELLOW}否（重启后日志会丢失，可在菜单中启用）${PLAIN}"; fi

    local last_any last_rpc t
    last_any=$(qga_journal -n 1 -o short-iso --no-pager -q 2>/dev/null | head -n 1)
    last_rpc=$(qga_journal -o short-iso --no-pager -q 2>/dev/null \
               | grep -E "$HIGH_RE" | tail -n 1)
    if [[ -n "$last_any" ]]; then
        t=$(awk '{split($1,d,"T"); print d[1] " " substr(d[2],1,8)}' <<<"$last_any")
        printf '最后一条日志: %s\n' "$t"
    else
        printf '最后一条日志: %s\n' "${YELLOW}暂无${PLAIN}"
    fi
    if [[ -n "$last_rpc" ]]; then
        t=$(awk '{split($1,d,"T"); print d[1] " " substr(d[2],1,8)}' <<<"$last_rpc")
        printf '最后一次高危RPC: %s\n' "${YELLOW}${t}${PLAIN}"
    else
        printf '最后一次高危RPC: 无记录%s\n' "$(verbose_enabled || echo '（verbose 未开启，无记录不代表没发生）')"
    fi

    echo "--- fsfreeze 钩子（freeze/thaw 时以 root 执行）---"
    if [[ -d /etc/qemu/fsfreeze-hook.d ]]; then
        ls -l --time-style=long-iso /etc/qemu/fsfreeze-hook.d 2>/dev/null | tail -n +2 | awk '{print "  " $6 " " $7 " " $8}'
    fi
    local hook
    hook=$(grep -rhoE 'fsfreeze-hook[= ]+[^ ]+' "$QGA_CONF" /etc/sysconfig/qemu-ga /etc/default/qemu-guest-agent 2>/dev/null | head -n 1)
    [[ -n "$hook" ]] && echo "  配置: $hook"
    [[ -x /etc/qemu/fsfreeze-hook ]] && echo "  存在 /etc/qemu/fsfreeze-hook，请确认内容可信"
    return 0
}

# ----------------------------- 服务控制 -----------------------------
IMPACT_MSG="停止/禁用 agent 后，面板的「重置密码、注入密钥、优雅关机、一致性快照、IP 显示」可能失效，部分服务商的救援流程也依赖它。"

do_stop()    { confirm "$IMPACT_MSG 确认仅停止？(重启或 udev 事件后可能被拉起)" && systemctl stop "$SERVICE_NAME" && ok "已停止"; }
do_mask()    { confirm "$IMPACT_MSG 确认 mask 并停止（彻底关闭）？" && systemctl mask --now "$SERVICE_NAME" >/dev/null 2>&1 && ok "已 mask 并停止；恢复请选「取消 mask 并启动」"; }
do_unmask()  { systemctl unmask "$SERVICE_NAME" >/dev/null 2>&1; systemctl start "$SERVICE_NAME" && ok "已取消 mask 并启动" || err "启动失败"; }
do_restart() { systemctl restart "$SERVICE_NAME" && ok "已重启" || err "重启失败"; }

manage_service() {
    echo; info "--- 服务控制 ---"
    echo "1. 仅停止（重启或 udev 事件后可能被拉起）"
    echo "2. 彻底关闭（mask --now）"
    echo "3. 取消 mask 并启动（恢复）"
    echo "4. 重启"
    echo "0. 返回"
    local opt; read -rp "请选择 [0-4]: " opt || return
    case "$opt" in 1) do_stop ;; 2) do_mask ;; 3) do_unmask ;; 4) do_restart ;; esac
}

# ----------------------------- 实时监控 -----------------------------
watch_live() {
    verbose_enabled || warn "verbose 未开启，几乎不会有 RPC 日志可监控。"
    info "实时监控高危 RPC（Ctrl+C 退出）。可设置环境变量 QGA_WEBHOOK_URL 以 POST 方式推送告警。"
    qga_journal -f -n 0 -o cat --no-pager 2>/dev/null \
        | grep --line-buffered -E "$HIGH_RE" \
        | while IFS= read -r line; do
            local msg; msg="[$(hostname)] $(date '+%F %T') ${line:0:300}"
            printf '%s\n' "${RED}${msg}${PLAIN}"
            if [[ -n "${QGA_WEBHOOK_URL:-}" ]] && command -v curl >/dev/null 2>&1; then
                curl -fsS -m 10 -X POST --data-urlencode "text=${msg}" "$QGA_WEBHOOK_URL" >/dev/null 2>&1 || true
            fi
        done
}

# ----------------------------- 菜单 / CLI -----------------------------
usage() {
    cat <<EOF
用法: sudo bash ${0##*/} [选项]
无参数进入交互菜单。

  --status                      查看状态与风险提示
  --logs                        查询日志，可配合:
      --since 24h|7d|"2026-12-01 00:00:00"   起始时间
      --lines N                 最近 N 条（默认 100）
      --all                     全部历史
      --mode normal|all|high    视图（默认 normal，隐藏只读查询）
      --export FILE             导出（权限 600）
  --watch                       实时监控高危 RPC
  --block-recommended           应用推荐 RPC 黑名单并重启
  --unblock                     移除本工具写入的黑名单
  --verbose on|off              开启/关闭 verbose 日志
  --stop | --mask | --unmask | --restart
  --journal-persist             启用持久化 journal
  --yes                         跳过确认（用于脚本/cron）
  --rotate / --no-rotate        强制开启/关闭文件轮换（交互模式默认开启，命令行模式默认关闭）
  -h, --help
EOF
}

main_menu() {
    local choice
    while true; do
        echo
        info "========================================"
        info "     qga-guard  QEMU Guest Agent 审计与加固"
        info "========================================"
        echo "1. 查询操作记录（范围 / 视图 / 导出）"
        echo "2. 查看状态与风险检查"
        echo "3. RPC 黑名单管理（推荐）"
        echo "4. 开启 / 关闭 verbose 详细日志"
        echo "5. 实时监控高危操作"
        echo "6. 服务控制（停止 / mask / 恢复 / 重启）"
        echo "7. 启用持久化 journal"
        echo "8. auditd 兜底监控"
        echo "0. 退出"
        read -rp "请输入选项 [0-8]: " choice || break
        case "$choice" in
            1) query_logs_interactive ;;
            2) check_status ;;
            3) block_menu ;;
            4) local v; read -rp "开启(on) 还是 关闭(off)? " v
               [[ "$v" == on || "$v" == off ]] && set_verbose "$v" || warn "请输入 on 或 off" ;;
            5) watch_live ;;
            6) manage_service ;;
            7) enable_persistent_journal ;;
            8) audit_menu ;;
            0) break ;;
            *) err "无效输入" ;;
        esac
    done
}

cli() {
    local action="" since="" lines="" all=0 export_path="" vopt="" args=("$@")
    set -- "${args[@]}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --status) action=status ;;
            --logs) action=logs ;;
            --watch) action=watch ;;
            --block-recommended) action=block ;;
            --unblock) action=unblock ;;
            --verbose) action=verbose; vopt="${2:-}"; shift ;;
            --stop) action=stop ;;
            --mask) action=mask ;;
            --unmask) action=unmask ;;
            --restart) action=restart ;;
            --journal-persist) action=jp ;;
            --since) since="${2:-}"; shift ;;
            --lines) lines="${2:-}"; shift ;;
            --all) all=1 ;;
            --mode) LOG_MODE="${2:-normal}"; shift ;;
            --export) export_path="${2:-}"; shift ;;
            --yes|-y) YES=1 ;;
            -h|--help) usage; exit 0 ;;
            *) err "未知参数: $1"; usage; exit 2 ;;
        esac
        shift
    done
    case "$LOG_MODE" in normal|all|high) ;; *) err "--mode 只能是 normal|all|high"; exit 2 ;; esac

    case "$action" in
        status)  check_status ;;
        logs)
            if [[ $all -eq 1 ]]; then J_ARGS=(); RANGE_DESC="全部历史"
            elif [[ -n "$since" ]]; then
                since=$(norm_since "$since")
                valid_since "$since" || { err "无法识别的时间: $since"; exit 2; }
                J_ARGS=(--since "$since"); RANGE_DESC="自${since}起"
            elif [[ -n "$lines" && "$lines" =~ ^[0-9]+$ ]]; then J_ARGS=(-n "$lines"); RANGE_DESC="最近${lines}条"
            else J_ARGS=(-n 100); RANGE_DESC="最近100条"; fi
            if show_logs && [[ -n "$export_path" ]]; then export_logs "$export_path"; fi ;;
        watch)   watch_live ;;
        block)
            local sup csv=() r list
            sup=$(supported_rpcs)
            for r in "${RECOMMENDED_BLOCK[@]}"; do
                if [[ -z "$sup" ]] || grep -qx "$r" <<<"$sup"; then csv+=("$r"); fi
            done
            list=$(IFS=,; echo "${csv[*]}")
            confirm "应用黑名单: $list" && write_guard_conf "$list" "$(managed_val verbose)" && apply_and_restart ;;
        unblock) confirm "移除黑名单？" && write_guard_conf "" "$(managed_val verbose)" && apply_and_restart ;;
        verbose) [[ "$vopt" == on || "$vopt" == off ]] || { err "--verbose 需要 on 或 off"; exit 2; }; set_verbose "$vopt" ;;
        stop) do_stop ;; mask) do_mask ;; unmask) do_unmask ;; restart) do_restart ;;
        jp) enable_persistent_journal ;;
    esac
}

main() {
    local rotate="" rest=() a
    for a in "$@"; do
        case "$a" in
            -h|--help) usage; exit 0 ;;
            --rotate) rotate=1 ;;
            --no-rotate) rotate=0 ;;
            *) rest+=("$a") ;;
        esac
    done
    check_env
    if [[ ${#rest[@]} -gt 0 ]]; then
        [[ "$rotate" == 1 ]] && rotate_self
        cli "${rest[@]}"
    else
        [[ "$rotate" != 0 ]] && rotate_self
        main_menu
    fi
}

main "$@"
