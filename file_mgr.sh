#!/usr/bin/env bash
# ==============================================================================
# file_mgr v1.5 — 递归文件批量删除（隔离区/永久）与重命名工具
# 用法: ./file_mgr.sh [-h] [--version] [--check] [目标目录路径]
#       ./file_mgr.sh --dry-run --delete-keyword 关键词 [--export 清单] [目录]
#       ./file_mgr.sh --dry-run --rename-strip 起始 结束 [目录]
#       ./file_mgr.sh --dry-run --rename-replace 旧文本 新文本 [目录]
#
# 菜单: 1 删除  2 重命名  3 切换目录  4 撤销中心  5 清理  6 过滤设置
#       7 历史统计  8 重复文件  9 预设  0 退出（1-4 与原版编号一致）
#
# 环境变量（均可选，布尔值只认 1）:
#   FILE_MGR_LOG             操作日志路径（默认 ~/.file_mgr.log，600 权限，自动轮转）
#   FILE_MGR_PREVIEW_MAX     预览最多显示条数（默认 50，0 表示全部）
#   FILE_MGR_UNDO_DIR        撤销记录目录（默认 ~/.file_mgr_undo）
#   FILE_MGR_UNDO_KEEP       最多保留的重命名撤销记录数（默认 20）
#   FILE_MGR_TRASH_DIR       隔离区根目录（默认 <目标目录>/.file_mgr_trash，同文件系统）
#   FILE_MGR_TRASH_KEEP_DAYS 隔离区批次保留天数，超期仅提示不自动删（默认 30）
#   FILE_MGR_INCLUDE_VCS=1   不再跳过 .git/.svn/.hg
#   FILE_MGR_CROSS_MOUNT=1   允许跨挂载点扫描（默认不跨）
#   FILE_MGR_CASE_INSENSITIVE=1 / FILE_MGR_INCLUDE_SYMLINKS=1 / FILE_MGR_AUTO_NUMBER=1
#   FILE_MGR_MAX_DEPTH / FILE_MGR_EXT / FILE_MGR_EXCLUDE（子串）
#   FILE_MGR_LARGE_COUNT     可执行数超过此值需输入具体数字确认（默认 1000）
#   FILE_MGR_TRASH_MAX_MB    隔离区容量上限 MB，超限在主菜单提醒（默认 0=不限）
#   FILE_MGR_PRESET_FILE     预设文件路径（默认 ~/.file_mgr_presets）
#
# 兼容性: bash 3.2+（Bash 4+ 自动启用零 fork 大小写转换与哈希表加速）；
#         依赖 find/sort/xargs 的 NUL 选项与 mv -n，启动时实测探针。
#         主支持 Debian 12（GNU 工具链），macOS/BSD 走 stat 格式探针。
# ==============================================================================

set -u

VERSION="1.5"

if [[ -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    CYAN=$'\033[0;36m'; NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' NC=''
fi

# ------------------------------------------------------------------------------
# 全局状态
# ------------------------------------------------------------------------------
TARGET_DIR=""; TARGET_LEVEL=0; TARGET_WARN=""; TARGET_DEV=""; TARGET_OWNER=""
ITEM_MODE=""; CONFIRM_RESULT=""; DRY_RUN=0; CHECK_ONLY=0
OLD_PATHS=(); NEW_PATHS=(); FLAGS=(); NOTES=(); TYPES=(); IDS=(); SIZES=(); SELECTED=()
# FLAGS: 0=可执行 1=无权限/sticky 2=新名称无效 3=目标已存在 4=可执行但有提示 5=批内重名
RUNNABLE=0; TOTAL_SIZE=0; SCAN_TOTAL=0; SCAN_NOW=0
STRIPPED=""; GLOB_ESC=""; SAFE=""; REPLY=""; LOG_TS=""; SELF=""; SELF_ID=""
HOME_REAL=""; TMP_DIR=""; ERR_FILE=""; SCAN_FILE=""; SORTED_FILE=""; MV_ERR_FILE=""
USER_NAME=$(id -un 2>/dev/null || echo "unknown")
EUID_NUM=${EUID:-$(id -u 2>/dev/null || echo 0)}
JOURNAL=""; JOURNAL_FD_OPEN=0; LOCK_DIR=""; LOCK_OWNED=0; LOG_OK=1; EXECUTING=0
STAT_STYLE=""; ST_DEV=""; ST_INODE=""; ST_SIZE=0; ST_MTIME=0; ST_UID=""
PARSED=0; HUMAN=""; LOWER=""; STEM=""; EXT=""

# 过滤设置（菜单 6 可改，仅本会话；环境变量给默认值）
MAX_DEPTH=0; EXT_FILTER="${FILE_MGR_EXT:-}"; EXCLUDE_SUBSTR="${FILE_MGR_EXCLUDE:-}"
MIN_SIZE_MB=0; MAX_SIZE_MB=0; OLDER_DAYS=0; NEWER_DAYS=0
CASE_INSENSITIVE=0; INCLUDE_SYMLINKS=0; INCLUDE_HIDDEN=1; CROSS_MOUNT=0
INCLUDE_VCS=0; PROTECTED=1; AUTO_NUMBER=0
[[ ${FILE_MGR_CASE_INSENSITIVE:-} == 1 ]] && CASE_INSENSITIVE=1
[[ ${FILE_MGR_INCLUDE_SYMLINKS:-} == 1 ]] && INCLUDE_SYMLINKS=1
[[ ${FILE_MGR_CROSS_MOUNT:-} == 1 ]] && CROSS_MOUNT=1
[[ ${FILE_MGR_INCLUDE_VCS:-} == 1 ]] && INCLUDE_VCS=1
[[ ${FILE_MGR_AUTO_NUMBER:-} == 1 ]] && AUTO_NUMBER=1
[[ ${FILE_MGR_PROTECTED:-} == 0 ]] && PROTECTED=0

# 数字解析：统一十进制（10# 防八进制误读），非法或超上限回退默认值，结果入 PARSED
parse_uint() { # $1=值 $2=默认 $3=上限
    local v=$1
    if [[ $v =~ ^[0-9]+$ ]] && (( ${#v} <= 9 )); then
        PARSED=$((10#$v))
        (( PARSED > $3 )) && PARSED=$2
    else
        PARSED=$2
    fi
}
parse_uint "${FILE_MGR_PREVIEW_MAX:-50}" 50 100000; PREVIEW_MAX=$PARSED
parse_uint "${FILE_MGR_UNDO_KEEP:-20}" 20 10000; UNDO_KEEP=$PARSED
(( UNDO_KEEP > 0 )) || UNDO_KEEP=20
parse_uint "${FILE_MGR_TRASH_KEEP_DAYS:-30}" 30 3650; TRASH_KEEP_DAYS=$PARSED
parse_uint "${FILE_MGR_LARGE_COUNT:-1000}" 1000 10000000; LARGE_COUNT=$PARSED
parse_uint "${FILE_MGR_TRASH_MAX_MB:-0}" 0 1048576; TRASH_MAX_MB=$PARSED
parse_uint "${FILE_MGR_MAX_DEPTH:-0}" 0 1000; MAX_DEPTH=$PARSED

LOG_FILE="${FILE_MGR_LOG:-${HOME:-/tmp}/.file_mgr.log}"
UNDO_DIR="${FILE_MGR_UNDO_DIR:-${HOME:-/tmp}/.file_mgr_undo}"
TRASH_BASE="${FILE_MGR_TRASH_DIR:-}"
PRESET_FILE="${FILE_MGR_PRESET_FILE:-${HOME:-/tmp}/.file_mgr_presets}"

# 展开 ~ 并转绝对路径（词法层面；存在时再规范化）
absolutize() { # $1=路径，结果入 SAFE
    local p=$1
    if [[ $p == "~" || $p == "~/"* ]]; then p="${HOME:-}${p:1}"; fi
    case $p in
        /*) ;;
        *) p="$(pwd)/$p" ;;
    esac
    SAFE=$p
}
absolutize "$LOG_FILE"; LOG_FILE=$SAFE
absolutize "$UNDO_DIR"; UNDO_DIR=$SAFE
absolutize "$PRESET_FILE"; PRESET_FILE=$SAFE
if [[ -n $TRASH_BASE ]]; then absolutize "$TRASH_BASE"; TRASH_BASE=$SAFE; fi

# ------------------------------------------------------------------------------
# 清理与信号
# ------------------------------------------------------------------------------
cleanup() {
    if (( JOURNAL_FD_OPEN )); then exec 9>&-; JOURNAL_FD_OPEN=0; fi
    if [[ -n $TMP_DIR && -d $TMP_DIR ]]; then
        rm -rf -- "$TMP_DIR" 2>/dev/null
    fi
    if (( LOCK_OWNED )) && [[ -n $LOCK_DIR ]]; then
        rm -f -- "$LOCK_DIR/pid" 2>/dev/null
        rmdir -- "$LOCK_DIR" 2>/dev/null
    fi
}
on_signal() { # $1=退出码 $2=动作词
    echo
    if (( EXECUTING )); then
        echo "${YELLOW}已${2}（退出码 $1）。批处理中途停止，已完成项均已记入日志/撤销记录，可进菜单 4 核对或恢复。${NC}"
    else
        echo "已${2}（退出码 $1）。"
    fi
    exit "$1"
}
trap cleanup EXIT
trap 'on_signal 130 中断' INT
trap 'on_signal 143 终止' TERM

init_temp_files() {
    TMP_DIR=$(umask 077 && mktemp -d 2>/dev/null) || {
        echo "${RED}错误：无法创建临时目录，请检查 /tmp 权限或磁盘空间。${NC}" >&2
        exit 1
    }
    ERR_FILE="$TMP_DIR/err"
    SCAN_FILE="$TMP_DIR/scan"
    SORTED_FILE="$TMP_DIR/sorted"
    MV_ERR_FILE="$TMP_DIR/mv_err"
}

# ------------------------------------------------------------------------------
# 基础工具
# ------------------------------------------------------------------------------
read_line() {
    if ! IFS= read -e -r -p "$1" REPLY; then
        echo; echo "输入已结束，退出。"; exit 0
    fi
}

# 显示清洗：控制字符与 Unicode 双向控制字符一律替换为 ?，防终端转义/视觉欺骗
sanitize() {
    local s=$1
    s=${s//[[:cntrl:]]/?}
    s=${s//$'\xe2\x80\xaa'/?}; s=${s//$'\xe2\x80\xab'/?}
    s=${s//$'\xe2\x80\xac'/?}; s=${s//$'\xe2\x80\xad'/?}
    s=${s//$'\xe2\x80\xae'/?}; s=${s//$'\xe2\x80\x8e'/?}
    s=${s//$'\xe2\x80\x8f'/?}; s=${s//$'\xe2\x81\xa6'/?}
    s=${s//$'\xe2\x81\xa7'/?}; s=${s//$'\xe2\x81\xa8'/?}
    s=${s//$'\xe2\x81\xa9'/?}
    SAFE=$s
}
print_safe() { sanitize "$1"; printf '%s' "$SAFE"; }

glob_escape() {
    local s=$1 out="" c i
    for (( i=0; i<${#s}; i++ )); do
        c=${s:i:1}
        case $c in
            '*'|'?'|'['|']'|'\') out+="\\$c" ;;
            *) out+=$c ;;
        esac
    done
    GLOB_ESC=$out
}

# Bash 4+ 零 fork 大小写转换，Bash 3.2 自动降级 tr
to_lower() {
    if (( BASH_VERSINFO[0] >= 4 )); then
        LOWER=${1,,}
    else
        LOWER=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    fi
}

# 纯 Bash 字节格式化（零 fork）
human_size() { # $1=字节，结果入 HUMAN
    local b=${1:-0} u=0
    local -a units=(B KB MB GB TB)
    [[ $b =~ ^[0-9]+$ ]] || b=0
    if (( b < 1024 )); then
        HUMAN="${b} B"
        return
    fi
    local scaled=$(( b * 10 ))
    while (( scaled >= 10240 && u < 4 )); do
        scaled=$(( scaled / 1024 ))
        u=$(( u + 1 ))
    done
    HUMAN="$(( scaled / 10 )).$(( scaled % 10 )) ${units[$u]}"
}

# stat 探针：GNU 与 BSD 格式不同，启动时实测一次
probe_stat() {
    local probe_target=${HOME_REAL:-/}
    if stat -c '%d:%i:%s:%Y:%u' -- "$probe_target" >/dev/null 2>&1; then
        STAT_STYLE=gnu
    elif stat -f '%d:%i:%s:%m:%u' "$probe_target" >/dev/null 2>&1; then
        STAT_STYLE=bsd
    else
        STAT_STYLE=""
    fi
}
stat_path() { # $1=路径；成功填 ST_* 并返回 0
    local out
    if [[ $STAT_STYLE == gnu ]]; then
        out=$(stat -c '%d:%i:%s:%Y:%u' -- "$1" 2>/dev/null) || return 1
    elif [[ $STAT_STYLE == bsd ]]; then
        out=$(stat -f '%d:%i:%s:%m:%u' "$1" 2>/dev/null) || return 1
    else
        return 1
    fi
    ST_DEV=${out%%:*}; out=${out#*:}
    ST_INODE=${out%%:*}; out=${out#*:}
    ST_SIZE=${out%%:*}; out=${out#*:}
    ST_MTIME=${out%%:*}; ST_UID=${out#*:}
    [[ $ST_SIZE =~ ^[0-9]+$ ]] || ST_SIZE=0
    [[ $ST_MTIME =~ ^[0-9]+$ ]] || ST_MTIME=0
    return 0
}
path_id() { # 设备:inode，结果入 SAFE；失败为空
    if stat_path "$1"; then SAFE="$ST_DEV:$ST_INODE"; else SAFE=""; fi
}
type_label() { # 结果入 SAFE
    if [[ -L $1 ]]; then SAFE="链接"
    elif [[ -d $1 ]]; then SAFE="目录"
    elif [[ -f $1 ]]; then SAFE="文件"
    else SAFE="其他"; fi
}

# 依赖预检：实测 NUL 选项与 mv -n，失败明确报错（不再误报“没找到”）
preflight() {
    local missing="" c tmp
    for c in find sort xargs mv rm mkdir date mktemp stat df awk tr head sed wc; do
        command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
    done
    if [[ -n $missing ]]; then
        echo "${RED}错误：缺少必需命令:${missing}${NC}"; return 1
    fi
    tmp=$(mktemp -d 2>/dev/null) || { echo "${RED}错误：无法创建临时目录。${NC}"; return 1; }
    : > "$tmp/a b"; : > "$tmp/c"
    if ! find "$tmp" -type f -print0 2>/dev/null | sort -z >/dev/null 2>&1; then
        echo "${RED}错误：find -print0 或 sort -z 不可用（需要 GNU/BSD 现代工具链）。${NC}"
        rm -rf -- "$tmp"; return 1
    fi
    if ! printf '%s\0' "$tmp/c" | xargs -0 ls >/dev/null 2>&1; then
        echo "${RED}错误：xargs -0 不可用。${NC}"; rm -rf -- "$tmp"; return 1
    fi
    if ! mv -n -- "$tmp/c" "$tmp/c2" 2>/dev/null; then
        echo "${RED}错误：mv -n 不可用。${NC}"; rm -rf -- "$tmp"; return 1
    fi
    probe_stat
    if [[ -z $STAT_STYLE ]]; then
        echo "${RED}错误：stat 格式探针失败（GNU/BSD 均不匹配）。${NC}"
        rm -rf -- "$tmp"; return 1
    fi
    rm -rf -- "$tmp"
    return 0
}

# 日志：拒绝符号链接、600 权限、超 5MB 轮转、写失败置 LOG_OK=0 并明示
init_log() {
    LOG_OK=1
    if [[ -L $LOG_FILE ]]; then
        echo "${YELLOW}警告：日志路径是符号链接，拒绝写入：$(print_safe "$LOG_FILE")${NC}"
        LOG_OK=0; return 1
    fi
    local dir=${LOG_FILE%/*}; [[ -z $dir ]] && dir=/
    if [[ ! -d $dir ]]; then
        mkdir -p -- "$dir" 2>/dev/null || { LOG_OK=0; return 1; }
    fi
    if [[ -f $LOG_FILE ]]; then
        local sz=0
        stat_path "$LOG_FILE" && sz=$ST_SIZE
        if (( sz > 5242880 )); then
            mv -f -- "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null
        fi
    fi
    ( umask 077; : >> "$LOG_FILE" ) 2>/dev/null || { LOG_OK=0; return 1; }
    chmod 600 -- "$LOG_FILE" 2>/dev/null
    return 0
}
log_op() { # $1=动作 $2=原路径 $3=新路径
    (( LOG_OK )) || return 1
    if ! { printf '%s\t%s\t%q\t%q\n' "$LOG_TS" "$1" "$2" "${3:-}" >> "$LOG_FILE"; } 2>/dev/null; then
        LOG_OK=0
        echo "${YELLOW}警告：操作日志写入失败，后续操作将无日志：$(print_safe "$LOG_FILE")${NC}"
        return 1
    fi
    return 0
}
log_note() {
    if (( LOG_OK )); then echo "操作日志: $(print_safe "$LOG_FILE")"
    else echo "${YELLOW}注意：本次操作日志未能写入。${NC}"; fi
}

# 状态目录（撤销记录）校验：拒绝符号链接与他人属主，权限收紧到 700
ensure_undo_dir() {
    if [[ -L $UNDO_DIR ]]; then
        echo "${RED}错误：撤销记录目录是符号链接，拒绝使用：$(print_safe "$UNDO_DIR")${NC}"
        return 1
    fi
    if [[ ! -d $UNDO_DIR ]]; then
        ( umask 077; mkdir -p -- "$UNDO_DIR" ) 2>/dev/null || return 1
    fi
    if stat_path "$UNDO_DIR" && [[ $ST_UID != "$EUID_NUM" && $EUID_NUM != 0 ]]; then
        echo "${RED}错误：撤销记录目录属主不是当前用户，拒绝使用：$(print_safe "$UNDO_DIR")${NC}"
        return 1
    fi
    chmod 700 -- "$UNDO_DIR" 2>/dev/null
    return 0
}

# 会话锁：mkdir 原子锁 + pid 存活检查 + 短竞态窗口防护
acquire_lock() {
    ensure_undo_dir || return 1
    LOCK_DIR="$UNDO_DIR/.lock"
    if mkdir -- "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
        LOCK_OWNED=1; return 0
    fi
    local pid=""
    [[ -f $LOCK_DIR/pid ]] && pid=$(head -n 1 "$LOCK_DIR/pid" 2>/dev/null)
    if [[ -z $pid ]]; then
        # 防护：对方可能刚 mkdir 尚未写完 pid，短暂等待后再读
        sleep 0.2 2>/dev/null || sleep 1
        [[ -f $LOCK_DIR/pid ]] && pid=$(head -n 1 "$LOCK_DIR/pid" 2>/dev/null)
    fi
    if [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
        echo "${RED}错误：已有另一个 file_mgr 实例在运行（PID ${pid}），请先退出它。${NC}"
        return 1
    fi
    if [[ -z $pid ]] && stat_path "$LOCK_DIR"; then
        local now; now=$(date +%s)
        if (( now - ST_MTIME < 2 )); then
            echo "${RED}错误：检测到另一个 file_mgr 实例正在启动，请稍后重试。${NC}"
            return 1
        fi
    fi
    # 残留锁：清掉重试一次
    rm -f -- "$LOCK_DIR/pid" 2>/dev/null; rmdir -- "$LOCK_DIR" 2>/dev/null
    if mkdir -- "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
        LOCK_OWNED=1; return 0
    fi
    echo "${YELLOW}警告：无法取得会话锁，将继续但请勿同时运行第二个实例。${NC}"
    return 0
}

# ------------------------------------------------------------------------------
# 目标目录与敏感分级
# LEVEL 2 = 必须输入大写 YES；LEVEL 1 = 醒目警告；LEVEL 0 = 普通
# ------------------------------------------------------------------------------
dir_level() { # $1=规范绝对路径，结果入 TARGET_LEVEL/TARGET_WARN
    local d=$1
    TARGET_LEVEL=0; TARGET_WARN=""
    case $d in
        /|/home|/Users|/root|/root/*|/var|/var/*|/run|/run/*|/private/var|/private/var/*|\
        /bin|/bin/*|/boot|/boot/*|/dev|/dev/*|/etc|/etc/*|/lib|/lib/*|/lib32|/lib32/*|\
        /lib64|/lib64/*|/proc|/proc/*|/sbin|/sbin/*|/sys|/sys/*|/usr|/usr/*|\
        /System|/System/*|/Library|/Library/*|/snap|/snap/*|/efi|/efi/*)
            TARGET_LEVEL=2; TARGET_WARN="系统目录" ;;
        /opt|/opt/*|/srv|/srv/*|/mnt|/mnt/*|/media|/media/*|/Volumes|/Volumes/*|\
        /tmp|/tmp/*|/data|/data/*|/www|/www/*|/wwwroot|/wwwroot/*|/backup|/backup/*)
            TARGET_LEVEL=1; TARGET_WARN="服务/挂载/数据目录" ;;
    esac
    if [[ -n $HOME_REAL && $d == "$HOME_REAL" ]]; then
        TARGET_LEVEL=2; TARGET_WARN="家目录本体"
    fi
    # 他人家目录
    case $d in
        /home/*|/Users/*)
            if [[ -z $HOME_REAL || ( $d != "$HOME_REAL" && $d != "$HOME_REAL"/* ) ]]; then
                if (( TARGET_LEVEL < 2 )); then TARGET_LEVEL=2; TARGET_WARN="他人家目录"; fi
            fi ;;
    esac
}

set_target_dir() {
    local input_dir=${1:-}
    if [[ $input_dir == "~" || $input_dir == "~/"* ]]; then
        input_dir="${HOME:-}${input_dir:1}"
    fi
    if [[ -z $input_dir ]]; then
        echo "${RED}错误：目录路径不能为空。${NC}"; return 1
    fi
    if [[ ! -e $input_dir ]]; then
        echo "${RED}错误：路径不存在 -> $(print_safe "$input_dir")${NC}"; return 1
    fi
    if [[ ! -d $input_dir ]]; then
        echo "${RED}错误：指定路径不是文件夹 -> $(print_safe "$input_dir")${NC}"; return 1
    fi
    if [[ ! -r $input_dir || ! -x $input_dir ]]; then
        echo "${RED}错误：当前用户 (${USER_NAME}) 无权访问该目录 -> $(print_safe "$input_dir")${NC}"
        return 1
    fi
    local resolved_dir
    if ! resolved_dir=$(cd -P -- "$input_dir" 2>/dev/null && pwd -P); then
        echo "${RED}错误：无法解析目录绝对路径。${NC}"; return 1
    fi
    TARGET_DIR=$resolved_dir
    dir_level "$TARGET_DIR"
    TARGET_DEV=""; TARGET_OWNER=""
    if stat_path "$TARGET_DIR"; then
        TARGET_DEV=$ST_DEV; TARGET_OWNER=$ST_UID
    fi
    # 挂载点 / root 属主 / root 运行：至少 LEVEL 1
    local parent=${TARGET_DIR%/*}; [[ -z $parent ]] && parent=/
    if [[ $TARGET_DIR == / ]] || { stat_path "$parent" && [[ -n $TARGET_DEV && $ST_DEV != "$TARGET_DEV" ]]; }; then
        if (( TARGET_LEVEL < 1 )); then TARGET_LEVEL=1; fi
        TARGET_WARN="${TARGET_WARN:+$TARGET_WARN、}挂载点"
    fi
    if [[ $TARGET_OWNER == 0 && $EUID_NUM != 0 ]]; then
        if (( TARGET_LEVEL < 1 )); then TARGET_LEVEL=1; fi
        TARGET_WARN="${TARGET_WARN:+$TARGET_WARN、}属主为 root"
    fi
    if [[ $EUID_NUM == 0 ]]; then
        if (( TARGET_LEVEL < 1 )); then TARGET_LEVEL=1; fi
        TARGET_WARN="${TARGET_WARN:+$TARGET_WARN、}当前以 root 运行"
    fi
    if (( TARGET_LEVEL == 2 )); then
        echo "${YELLOW}警告：目标为${TARGET_WARN} ($(print_safe "$TARGET_DIR"))，删除/重命名前需输入大写 YES，请务必谨慎！${NC}"
    elif (( TARGET_LEVEL == 1 )); then
        echo "${YELLOW}提示：目标为${TARGET_WARN} ($(print_safe "$TARGET_DIR"))，请确认无误。${NC}"
    fi
    return 0
}

target_banner() {
    local mount=""
    mount=$(df -P -- "$TARGET_DIR" 2>/dev/null | awk 'NR==2{print $NF}')
    printf '当前目标目录: %s%s%s' "$YELLOW" "$(print_safe "$TARGET_DIR")" "$NC"
    [[ -n $mount ]] && printf '  挂载点: %s' "$(print_safe "$mount")"
    [[ -n $TARGET_OWNER ]] && printf '  属主UID: %s' "$TARGET_OWNER"
    [[ $EUID_NUM == 0 ]] && printf '  %s[root 运行]%s' "$RED" "$NC"
    (( CROSS_MOUNT )) || printf '  [不跨挂载点]'
    echo
}

# 路径是否位于 base 之下（含 base 本身）
path_under() { # $1=路径 $2=base
    if [[ $2 == / ]]; then [[ $1 == /* ]]; return; fi
    [[ $1 == "$2" || $1 == "$2"/* ]]
}

# 排除判断：脚本自身（路径+inode）、日志、预设、撤销/隔离区、临时目录、VCS、受保护目录、隐藏、自定义排除
is_excluded() {
    local p=$1 rel base=${1##*/}
    if [[ -n $SELF && $p == "$SELF" ]]; then return 0; fi
    if [[ -n $SELF_ID && $base == "${SELF##*/}" ]]; then
        path_id "$p"; [[ $SAFE == "$SELF_ID" ]] && return 0
    fi
    [[ $p == "$LOG_FILE" || $p == "$LOG_FILE.1" || $p == "$PRESET_FILE" ]] && return 0
    path_under "$p" "$UNDO_DIR" && return 0
    if [[ -n $TMP_DIR ]]; then path_under "$p" "$TMP_DIR" && return 0; fi
    if [[ -n $TRASH_BASE ]]; then path_under "$p" "$TRASH_BASE" && return 0; fi
    case $p in */.file_mgr_trash|*/.file_mgr_trash/*) return 0 ;; esac
    rel=${p#"$TARGET_DIR"}; [[ $TARGET_DIR == / ]] && rel=$p
    if (( ! INCLUDE_VCS )); then
        case $rel in */.git|*/.git/*|*/.svn|*/.svn/*|*/.hg|*/.hg/*) return 0 ;; esac
    fi
    if (( PROTECTED )); then
        case $rel in
            */.ssh|*/.ssh/*|*/.gnupg|*/.gnupg/*|*/.aws|*/.aws/*|\
            */.config/gcloud|*/.config/gcloud/*) return 0 ;;
        esac
        case $base in
            id_rsa|id_rsa.pub|id_ed25519|id_ed25519.pub|id_ecdsa|id_ecdsa.pub) return 0 ;;
        esac
    fi
    if (( ! INCLUDE_HIDDEN )); then
        case $rel in */.*) return 0 ;; esac
    fi
    if [[ -n $EXCLUDE_SUBSTR && $p == *"$EXCLUDE_SUBSTR"* ]]; then return 0; fi
    return 1
}

# 过滤：扩展名/大小/时间（ST_* 须已由 stat_path 填充，SCAN_NOW 须在扫描前刷新）
passes_filters() { # $1=路径
    local base=${1##*/}
    if [[ -n $EXT_FILTER ]]; then
        local ext=${EXT_FILTER#.}
        to_lower "$base"; local lb=$LOWER
        to_lower "$ext"; local le=$LOWER
        [[ $lb == *."$le" ]] || return 1
    fi
    if (( MIN_SIZE_MB > 0 && ST_SIZE < MIN_SIZE_MB * 1048576 )); then return 1; fi
    if (( MAX_SIZE_MB > 0 && ST_SIZE > MAX_SIZE_MB * 1048576 )); then return 1; fi
    if (( OLDER_DAYS > 0 || NEWER_DAYS > 0 )); then
        local now=${SCAN_NOW:-0}
        (( now > 0 )) || now=$(date +%s)
        if (( OLDER_DAYS > 0 && ST_MTIME > now - OLDER_DAYS * 86400 )); then return 1; fi
        if (( NEWER_DAYS > 0 && ST_MTIME < now - NEWER_DAYS * 86400 )); then return 1; fi
    fi
    return 0
}

# 权限预判：父目录 w+x，且 sticky 目录下非属主文件不可删/改
parent_writable() { # $1=文件路径
    local parent=${1%/*}; [[ -z $parent ]] && parent=/
    [[ -w $parent && -x $parent ]] || return 1
    if [[ -k $parent && $EUID_NUM != 0 ]]; then
        local fuid="" puid=""
        stat_path "$1" && fuid=$ST_UID
        stat_path "$parent" && puid=$ST_UID
        if [[ -n $fuid && $fuid != "$EUID_NUM" && $puid != "$EUID_NUM" ]]; then
            return 1
        fi
    fi
    return 0
}

# 运行 find 到临时文件并排序；find 权限错误可继续，工具链错误明确失败
# 用法: run_find <排序:0/1> <find 参数...>
run_find() {
    local do_sort=$1; shift
    SCAN_NOW=$(date +%s)
    : > "$ERR_FILE"; : > "$SCAN_FILE"
    find "$@" -print0 > "$SCAN_FILE" 2> "$ERR_FILE"
    local rc=$?
    if (( rc != 0 )) && [[ ! -s $SCAN_FILE ]]; then
        if grep -qiE 'unknown|invalid|usage|unrecognized|illegal' "$ERR_FILE" 2>/dev/null; then
            echo "${RED}错误：find 参数不被当前工具链支持，扫描中止。${NC}"
            head -n 3 "$ERR_FILE" | while IFS= read -r line; do
                printf '    %s\n' "$(print_safe "$line")"
            done
            return 1
        fi
    fi
    if (( do_sort )); then
        if ! LC_ALL=C sort -z -- "$SCAN_FILE" > "$SORTED_FILE" 2>/dev/null; then
            echo "${RED}错误：sort -z 执行失败，扫描中止（不是“没找到”）。${NC}"
            return 1
        fi
    else
        cp -- "$SCAN_FILE" "$SORTED_FILE" 2>/dev/null || return 1
    fi
    return 0
}

report_scan_errors() {
    [[ -s $ERR_FILE ]] || return 0
    local n line shown=0
    n=$(wc -l < "$ERR_FILE" | tr -d '[:space:]')
    echo "${YELLOW}提示：扫描时有 ${n} 条访问错误（多为无权限的子目录），这些位置未被扫描，示例：${NC}"
    while IFS= read -r line && (( shown < 3 )); do
        printf '    %s\n' "$(print_safe "$line")"
        shown=$((shown + 1))
    done < "$ERR_FILE"
}

# find 全局参数（跨挂载/深度），结果入全局数组 FIND_GLOBALS
build_find_globals() {
    FIND_GLOBALS=()
    (( CROSS_MOUNT )) || FIND_GLOBALS+=(-xdev)
    if (( MAX_DEPTH > 0 )); then FIND_GLOBALS+=(-maxdepth "$MAX_DEPTH"); fi
}

reset_items() {
    OLD_PATHS=(); NEW_PATHS=(); FLAGS=(); NOTES=(); TYPES=()
    IDS=(); SIZES=(); SELECTED=(); RUNNABLE=0; TOTAL_SIZE=0; SCAN_TOTAL=0
}

# 登记一条候选（若 ST_* 已就绪且已过过滤，可调 add_item_ready 避免重复 stat）
add_item_ready() { # $1=旧路径 $2=新路径(可空) $3=flag $4=note $5=dev:inode $6=size
    OLD_PATHS+=("$1"); NEW_PATHS+=("$2"); FLAGS+=("$3"); NOTES+=("$4")
    type_label "$1"; TYPES+=("$SAFE")
    IDS+=("$5"); SIZES+=("$6"); SELECTED+=(1)
}
add_item() { # $1=旧路径 $2=新路径(可空) $3=flag $4=note
    stat_path "$1" || return 1
    passes_filters "$1" || return 1
    add_item_ready "$1" "$2" "$3" "$4" "$ST_DEV:$ST_INODE" "$ST_SIZE"
    return 0
}

count_runnable() {
    local i n=${#FLAGS[@]}
    RUNNABLE=0; TOTAL_SIZE=0
    for (( i=0; i<n; i++ )); do
        if (( SELECTED[i] == 1 && (FLAGS[i] == 0 || FLAGS[i] == 4) )); then
            RUNNABLE=$((RUNNABLE + 1))
            TOTAL_SIZE=$((TOTAL_SIZE + SIZES[i]))
        fi
    done
}

# 按深度降序重排（先子后父），同深度保持路径序
reorder_by_depth() {
    local n=${#OLD_PATHS[@]} i d maxd=0 depth
    (( n > 1 )) || return 0
    local -a depths=()
    for (( i=0; i<n; i++ )); do
        depth=${OLD_PATHS[$i]//[^\/]/}; depth=${#depth}
        depths+=("$depth")
        (( depth > maxd )) && maxd=$depth
    done
    local -a o=() nw=() fl=() nt=() ty=() id=() sz=() se=()
    for (( d=maxd; d>=0; d-- )); do
        for (( i=0; i<n; i++ )); do
            if (( depths[i] == d )); then
                o+=("${OLD_PATHS[$i]}"); nw+=("${NEW_PATHS[$i]}"); fl+=("${FLAGS[$i]}")
                nt+=("${NOTES[$i]}"); ty+=("${TYPES[$i]}"); id+=("${IDS[$i]}")
                sz+=("${SIZES[$i]}"); se+=("${SELECTED[$i]}")
            fi
        done
    done
    OLD_PATHS=("${o[@]}"); NEW_PATHS=("${nw[@]}"); FLAGS=("${fl[@]}"); NOTES=("${nt[@]}")
    TYPES=("${ty[@]}"); IDS=("${id[@]}"); SIZES=("${sz[@]}"); SELECTED=("${se[@]}")
}

# ------------------------------------------------------------------------------
# 文件名变换（结果入 STRIPPED，纯字面量匹配，不用正则）
# ------------------------------------------------------------------------------
strip_range() { # $1=name $2=start $3=end；支持 CASE_INSENSITIVE，可重复多段
    local name=$1 start=$2 end=$3
    if (( CASE_INSENSITIVE )); then
        local lname lstart lend p1 p2 rest lrest
        to_lower "$start"; lstart=$LOWER
        to_lower "$end"; lend=$LOWER
        while true; do
            to_lower "$name"; lname=$LOWER
            [[ $lname == *"$lstart"* ]] || break
            p1=${lname%%"$lstart"*}; p1=${#p1}
            rest=${name:p1+${#start}}
            lrest=${lname:p1+${#lstart}}
            [[ $lrest == *"$lend"* ]] || break
            p2=${lrest%%"$lend"*}; p2=${#p2}
            name="${name:0:p1}${rest:p2+${#end}}"
        done
        STRIPPED=$name
        return
    fi
    local prefix rest
    while [[ $name == *"$start"* ]]; do
        prefix=${name%%"$start"*}
        rest=${name#*"$start"}
        [[ $rest == *"$end"* ]] || break
        name=${prefix}${rest#*"$end"}
    done
    STRIPPED=$name
}

replace_all() { # $1=name $2=old $3=new；new 不参与再匹配
    local rest=$1 old=$2 new=$3 out=""
    while [[ $rest == *"$old"* ]]; do
        out+=${rest%%"$old"*}$new
        rest=${rest#*"$old"}
    done
    STRIPPED=${out}${rest}
}

split_ext() { # $1=name；结果入 STEM/EXT（含点，无扩展名时 EXT 为空）
    local name=$1
    if [[ $name == *.* && ${name:0:1} != "." ]]; then
        STEM=${name%.*}; EXT=.${name##*.}
        [[ -z $STEM ]] && { STEM=$name; EXT=""; }
    else
        STEM=$name; EXT=""
    fi
}

compress_name() { # 压缩多余空格/下划线/连字符，修 "name .txt"
    local name=$1
    while [[ $name == *"  "* ]]; do replace_all "$name" "  " " "; name=$STRIPPED; done
    while [[ $name == *"__"* ]]; do replace_all "$name" "__" "_"; name=$STRIPPED; done
    while [[ $name == *"--"* ]]; do replace_all "$name" "--" "-"; name=$STRIPPED; done
    replace_all "$name" " ." "."; name=$STRIPPED
    name=${name# }; name=${name% }
    STRIPPED=$name
}

# 新名称提示：隐藏/只剩扩展名/连字符开头/尾随空格或点
name_warnings() { # $1=旧名 $2=新名，结果入 SAFE（可空）
    local warn=""
    if [[ ${2:0:1} == "." && ${1:0:1} != "." ]]; then warn="将变为隐藏文件"; fi
    if [[ $2 == .* && $2 != *.*.* ]]; then warn="${warn:+$warn；}只剩扩展名"; fi
    if [[ ${2:0:1} == "-" ]]; then warn="${warn:+$warn；}以 - 开头"; fi
    case $2 in *" "|*.) warn="${warn:+$warn；}尾随空格/点（SMB 兼容差）" ;; esac
    SAFE=$warn
}

# ------------------------------------------------------------------------------
# 预览 / 子集选择 / 导出 / 确认
# ------------------------------------------------------------------------------
flag_note() { # $1=index，结果入 SAFE
    local st=${FLAGS[$1]}
    case $st in
        0) SAFE="" ;;
        1) SAFE="[无权限或 sticky 限制，将跳过]" ;;
        2) SAFE="[新名称为空或无效，将跳过]" ;;
        3) SAFE="[目标名称已存在，将跳过]" ;;
        4) SAFE="[注意：${NOTES[$1]}]" ;;
        5) SAFE="[批内重名，将跳过]" ;;
    esac
    if (( SELECTED[$1] == 0 )); then SAFE="${SAFE:+$SAFE }[已取消选择]"; fi
}

print_items() { # $1=上限，0=全部
    local limit=$1 n=${#OLD_PATHS[@]} i shown=0
    for (( i=0; i<n; i++ )); do
        if (( limit > 0 && shown >= limit )); then
            echo "  ... 另有 $((n - shown)) 项未显示（确认时按 v 查看全部）"
            break
        fi
        shown=$((shown + 1))
        flag_note "$i"; local note=$SAFE
        human_size "${SIZES[$i]}"
        if [[ $ITEM_MODE == rename ]]; then
            printf '  %d. [%s] %s\n' "$((i + 1))" "${TYPES[$i]}" "$(print_safe "${OLD_PATHS[$i]}")"
            if [[ -n ${NEW_PATHS[$i]} ]]; then
                printf '      %s-->%s %s' "$CYAN" "$NC" "$(print_safe "${NEW_PATHS[$i]}")"
            else
                printf '      -->'
            fi
            [[ -n $note ]] && printf '  %s%s%s' "$YELLOW" "$note" "$NC"
            echo
        else
            printf '  %d. [%s %s] %s' "$((i + 1))" "${TYPES[$i]}" "$HUMAN" "$(print_safe "${OLD_PATHS[$i]}")"
            [[ -n $note ]] && printf '  %s%s%s' "$YELLOW" "$note" "$NC"
            echo
        fi
    done
}

view_all() {
    if [[ -t 1 ]] && command -v less >/dev/null 2>&1; then
        trap ':' INT
        print_items 0 | less -R
        trap 'on_signal 130 中断' INT
    else
        print_items 0
    fi
}

export_manifest() { # $1=导出路径；拒绝符号链接与已存在文件
    local dest=$1
    absolutize "$dest"; dest=$SAFE
    if [[ -L $dest ]]; then
        echo "${RED}错误：导出路径是符号链接，拒绝写入。${NC}"; return 1
    fi
    if [[ -e $dest ]]; then
        echo "${RED}错误：导出文件已存在，不覆盖：$(print_safe "$dest")${NC}"; return 1
    fi
    local dir=${dest%/*}; [[ -z $dir ]] && dir=/
    [[ -d $dir && -w $dir ]] || { echo "${RED}错误：导出目录不可写。${NC}"; return 1; }
    local tmp i
    tmp=$(mktemp "$dir/.file_mgr_export.XXXXXX" 2>/dev/null) || return 1
    {
        printf '# file_mgr %s 干跑清单  模式=%s  目标=%q  时间=%s\n' \
            "$VERSION" "$ITEM_MODE" "$TARGET_DIR" "$(date '+%F %T')"
        printf '# 编号\t类型\t大小\t状态\t选中\t原路径\t新路径\t提示\n'
        for (( i=0; i<${#OLD_PATHS[@]}; i++ )); do
            flag_note "$i"
            printf '%d\t%s\t%s\t%s\t%s\t%q\t%q\t%s\n' "$((i + 1))" "${TYPES[$i]}" \
                "${SIZES[$i]}" "${FLAGS[$i]}" "${SELECTED[$i]}" \
                "${OLD_PATHS[$i]}" "${NEW_PATHS[$i]}" "$SAFE"
        done
    } > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    chmod 600 -- "$tmp" 2>/dev/null
    if mv -n -- "$tmp" "$dest" 2>/dev/null && [[ -f $dest ]]; then
        echo "${GREEN}清单已导出：$(print_safe "$dest")${NC}"
        return 0
    fi
    rm -f -- "$tmp"
    echo "${RED}错误：导出失败。${NC}"; return 1
}

# 子集选择：1-3,5,8- 表示只执行这些；!1-3 表示排除；all 全选
apply_selection() { # $1=输入
    local input=$1 n=${#OLD_PATHS[@]} i invert=0
    input=${input//[[:space:]]/}
    if [[ $input == all || $input == ALL ]]; then
        for (( i=0; i<n; i++ )); do SELECTED[$i]=1; done
        return 0
    fi
    if [[ $input == '!'* ]]; then invert=1; input=${input:1}; fi
    if [[ ! $input =~ ^[0-9]+(-[0-9]*)?(,[0-9]+(-[0-9]*)?)*$ ]]; then
        echo "${RED}选择格式无效，示例：1-3,5 或 !2,4 或 all${NC}"; return 1
    fi
    local -a mark=()
    for (( i=0; i<n; i++ )); do mark+=(0); done
    local part a b old_ifs=$IFS
    IFS=,
    for part in $input; do
        IFS=$old_ifs
        if [[ $part == *-* ]]; then
            a=${part%%-*}; b=${part#*-}
            [[ -z $b ]] && b=$n
        else
            a=$part; b=$part
        fi
        parse_uint "$a" 0 10000000; a=$PARSED
        parse_uint "$b" 0 10000000; b=$PARSED
        (( a < 1 )) && a=1
        (( b > n )) && b=$n
        for (( i=a; i<=b; i++ )); do mark[$((i - 1))]=1; done
        IFS=,
    done
    IFS=$old_ifs
    for (( i=0; i<n; i++ )); do
        if (( invert )); then SELECTED[$i]=$((1 - mark[i])); else SELECTED[$i]=${mark[$i]}; fi
    done
    return 0
}

summary_line() { # $1=动作描述
    count_runnable
    human_size "$TOTAL_SIZE"
    echo "${GREEN}$1：共 ${#OLD_PATHS[@]} 项匹配，其中 ${RUNNABLE} 项可执行（合计 ${HUMAN}）。${NC}"
    if (( SCAN_TOTAL > 0 )); then
        local pct=$(( RUNNABLE * 100 / SCAN_TOTAL ))
        (( pct > 100 )) && pct=100
        echo "（扫描范围内共 ${SCAN_TOTAL} 项，可执行占 ${pct}%）"
    fi
}

# 统一预览确认循环。结果入 CONFIRM_RESULT: execute|permanent|cancel
# $1=是否允许永久删除选项（删除/清理为 1，重命名为 0）
preview_confirm() {
    local allow_permanent=$1
    CONFIRM_RESULT=cancel
    while true; do
        summary_line "预览汇总"
        echo "------------------------------------------------------------"
        print_items "$PREVIEW_MAX"
        echo "------------------------------------------------------------"
        count_runnable
        if (( RUNNABLE == 0 )); then
            echo "${YELLOW}没有可执行的项目。${NC}"
            return 1
        fi
        local prompt
        if (( allow_permanent )); then
            prompt="y=移入隔离区(可恢复)  p=永久删除  v=看全部  s=选择子集  e=导出清单  其他=取消: "
        else
            prompt="y=执行  v=看全部  s=选择子集  e=导出清单  其他=取消: "
        fi
        read_line "$prompt"
        case $REPLY in
            v|V) view_all; continue ;;
            s|S)
                read_line "输入编号范围（如 1-3,5；!2,4 表示排除；all 全选）: "
                apply_selection "$REPLY" || continue
                continue ;;
            e|E)
                read_line "导出清单路径: "
                [[ -n $REPLY ]] && export_manifest "$REPLY"
                continue ;;
            p|P)
                (( allow_permanent )) || { echo "${YELLOW}已取消。${NC}"; return 1; }
                echo "${RED}警告：永久删除不可恢复！目标 $(print_safe "$TARGET_DIR")，共 ${RUNNABLE} 项。${NC}"
                read_line "确认永久删除请输入大写 YES，其他任意键取消: "
                if [[ $REPLY == YES ]]; then
                    CONFIRM_RESULT=permanent; return 0
                fi
                echo "${YELLOW}已取消永久删除。${NC}"; return 1 ;;
            y|Y|[yY][eE][sS])
                if (( TARGET_LEVEL == 2 )); then
                    read_line "目标为${TARGET_WARN}，确认请输入大写 YES，其他任意键取消: "
                    [[ $REPLY == YES ]] || { echo "${YELLOW}已取消。${NC}"; return 1; }
                fi
                count_runnable
                if (( RUNNABLE > LARGE_COUNT )); then
                    read_line "可执行数 ${RUNNABLE} 超过阈值 ${LARGE_COUNT}，请输入具体数字 ${RUNNABLE} 确认: "
                    [[ $REPLY == "$RUNNABLE" ]] || { echo "${YELLOW}数字不符，已取消。${NC}"; return 1; }
                fi
                CONFIRM_RESULT=execute; return 0 ;;
            *)
                echo "${YELLOW}已取消。${NC}"; return 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 撤销记录（journal v2，两段式：意图 I + 提交 C，撤销只认已提交项）
# 格式：NUL 分隔字段。头：MAGIC 类型 目标目录 隔离批次目录 创建时间 保留
#       记录：I|C 原路径 当前路径 inode标识（每 4 字段一条）
# 兼容旧版 rename_*.journal（首字段目标目录，其后原/新路径成对）
# ------------------------------------------------------------------------------
J_TYPE=""; J_TARGET=""; J_TRASH=""; J_LEGACY=0
J_ORIG=(); J_CUR=(); J_ID=()

journal_create() { # $1=类型 rename|quarantine $2=隔离批次目录(可空)
    JOURNAL=""
    ensure_undo_dir || return 1
    local ts; ts=$(date '+%Y%m%d_%H%M%S')
    local f
    f=$(mktemp "$UNDO_DIR/batch_${ts}_XXXXXX" 2>/dev/null) || return 1
    chmod 600 -- "$f" 2>/dev/null
    if ! printf '%s\0%s\0%s\0%s\0%s\0%s\0' "FILE_MGR_JOURNAL_V2" "$1" \
            "$TARGET_DIR" "${2:-}" "$(date '+%F %T')" "" > "$f" 2>/dev/null; then
        rm -f -- "$f"; return 1
    fi
    JOURNAL=$f
    exec 9>>"$JOURNAL" || { JOURNAL=""; return 1; }
    JOURNAL_FD_OPEN=1
    return 0
}
journal_record() { # $1=I|C $2=原路径 $3=当前路径 $4=inode标识
    (( JOURNAL_FD_OPEN )) || return 1
    printf '%s\0%s\0%s\0%s\0' "$1" "$2" "$3" "${4:-}" >&9 2>/dev/null
}
journal_close() {
    if (( JOURNAL_FD_OPEN )); then exec 9>&-; JOURNAL_FD_OPEN=0; fi
    JOURNAL=""
}
# 批次结束：无已提交项则删记录；否则修剪旧重命名记录
journal_finish() { # $1=已提交数
    local f=$JOURNAL
    journal_close
    if [[ -n $f && -f $f ]]; then
        if (( $1 == 0 )); then rm -f -- "$f"; else prune_journals; fi
    fi
}

journal_parse() { # $1=文件；填充 J_*（仅已提交项），格式非法返回 1
    local file=$1
    J_TYPE=""; J_TARGET=""; J_TRASH=""; J_LEGACY=0
    J_ORIG=(); J_CUR=(); J_ID=()
    [[ -f $file && ! -L $file ]] || return 1
    if stat_path "$file" && [[ $ST_UID != "$EUID_NUM" && $EUID_NUM != 0 ]]; then
        return 1
    fi
    local -a fields=()
    local field
    while IFS= read -r -d '' field; do fields+=("$field"); done < "$file"
    local n=${#fields[@]}
    (( n >= 1 )) || return 1
    if [[ ${fields[0]} == FILE_MGR_JOURNAL_V2 ]]; then
        (( n >= 6 && (n - 6) % 4 == 0 )) || return 1
        J_TYPE=${fields[1]}; J_TARGET=${fields[2]}; J_TRASH=${fields[3]}
        case $J_TYPE in rename|quarantine) ;; *) return 1 ;; esac
        [[ $J_TARGET == /* ]] || return 1
        local i tag orig cur id j dup
        for (( i=6; i<n; i+=4 )); do
            tag=${fields[$i]}; orig=${fields[$((i + 1))]}
            cur=${fields[$((i + 2))]}; id=${fields[$((i + 3))]}
            [[ $tag == C ]] || continue
            [[ $orig == /* && $cur == /* ]] || return 1
            dup=0
            for (( j=0; j<${#J_ORIG[@]}; j++ )); do
                if [[ ${J_ORIG[$j]} == "$orig" && ${J_CUR[$j]} == "$cur" ]]; then dup=1; break; fi
            done
            (( dup )) && continue
            J_ORIG+=("$orig"); J_CUR+=("$cur"); J_ID+=("$id")
        done
    else
        # 旧版格式
        J_LEGACY=1; J_TYPE=rename; J_TARGET=${fields[0]}; J_TRASH=""
        [[ $J_TARGET == /* ]] || return 1
        (( (n - 1) % 2 == 0 )) || return 1
        local i
        for (( i=1; i<n; i+=2 )); do
            [[ ${fields[$i]} == /* && ${fields[$((i + 1))]} == /* ]] || return 1
            J_ORIG+=("${fields[$i]}"); J_CUR+=("${fields[$((i + 1))]}"); J_ID+=("")
        done
    fi
    return 0
}

# 只修剪重命名类记录（隔离区记录保留到恢复/清除为止，避免隔离文件成孤儿）
prune_journals() {
    local -a all=()
    local f
    for f in "$UNDO_DIR"/batch_* "$UNDO_DIR"/rename_*.journal \
             "$UNDO_DIR"/batch_*.undone "$UNDO_DIR"/rename_*.undone; do
        [[ -f $f && ! -L $f ]] || continue
        case $f in
            *.undone) all+=("$f") ;;
            *)
                if journal_parse "$f" && [[ $J_TYPE == rename ]]; then
                    all+=("$f")
                fi ;;
        esac
    done
    (( ${#all[@]} > UNDO_KEEP )) || return 0
    # NUL 安全排序（时间戳前缀），删最旧的
    printf '%s\0' "${all[@]}" | LC_ALL=C sort -z > "$SORTED_FILE" 2>/dev/null || return 0
    local i=0 excess=$(( ${#all[@]} - UNDO_KEEP ))
    while IFS= read -r -d '' f; do
        i=$((i + 1))
        if (( i <= excess )); then
            if stat_path "$f" && [[ $ST_UID == "$EUID_NUM" || $EUID_NUM == 0 ]]; then
                rm -f -- "$f"
            fi
        fi
    done < "$SORTED_FILE"
}

# 执行前复核：仍存在、inode 未变、父目录规范化后仍在目标内
recheck_item() { # $1=index
    local p=${OLD_PATHS[$1]}
    [[ -e $p || -L $p ]] || return 1
    if [[ -n ${IDS[$1]} ]]; then
        path_id "$p"
        [[ $SAFE == "${IDS[$1]}" ]] || return 1
    fi
    local parent=${p%/*}; [[ -z $parent ]] && parent=/
    local canon
    canon=$(cd -P -- "$parent" 2>/dev/null && pwd -P) || return 1
    path_under "$canon" "$TARGET_DIR" || [[ $canon == "$TARGET_DIR" ]] || return 1
    return 0
}

# 在安全根目录 $1 下按相对路径 $2 逐级建父目录：纯字符串切片防 glob 注入，逐级拒绝符号链接
safe_mkdir_parent() { # $1=已校验的安全根目录 $2=相对路径（含文件名）
    local cur=${1%/} rel=$2 dir part
    [[ $rel == */* ]] || return 0
    dir=${rel%/*}
    while [[ -n $dir ]]; do
        if [[ $dir == */* ]]; then
            part=${dir%%/*}; dir=${dir#*/}
        else
            part=$dir; dir=""
        fi
        [[ -z $part || $part == "." ]] && continue
        [[ $part == ".." ]] && return 1
        cur="${cur}/${part}"
        [[ -L $cur ]] && return 1
        if [[ ! -d $cur ]]; then
            mkdir -- "$cur" 2>/dev/null || return 1
        fi
    done
    return 0
}

# 安全删除单项：普通文件/符号链接用 rm -f；目录仅在二次确认不含非目录文件时整棵清理空目录
safe_remove_item() { # $1=路径 $2=错误日志文件
    local p=$1 err=$2
    if [[ -d $p && ! -L $p ]]; then
        local has_file
        has_file=$(find "$p" -mindepth 1 ! -type d -print0 2>/dev/null | head -c 1 | wc -c | tr -d '[:space:]')
        if [[ $has_file != 0 ]]; then
            printf '目录非空（含文件），拒绝删除: %s\n' "$p" >> "$err"
            return 1
        fi
        find "$p" -depth -type d -empty -delete 2>>"$err" && [[ ! -e $p ]]
    else
        rm -f -- "$p" 2>>"$err" && [[ ! -e $p && ! -L $p ]]
    fi
}

# 通用执行：隔离区移动（可恢复）或永久删除。$1=动作标签 DELETE|CLEANUP
execute_delete() {
    local label=$1 mode=$CONFIRM_RESULT
    local i p done_n=0 failed=0 skipped=0
    LOG_TS=$(date '+%F %T')
    EXECUTING=1

    if [[ $mode == permanent ]]; then
        # 先写批次清单，中断后可查
        local manifest=""
        if ensure_undo_dir; then
            manifest=$(mktemp "$UNDO_DIR/permanent_$(date '+%Y%m%d_%H%M%S')_XXXXXX" 2>/dev/null)
            if [[ -n $manifest ]]; then
                chmod 600 -- "$manifest" 2>/dev/null
                printf '%s\0' "$TARGET_DIR" > "$manifest"
                for (( i=0; i<${#OLD_PATHS[@]}; i++ )); do
                    if (( SELECTED[i] == 1 && (FLAGS[i] == 0 || FLAGS[i] == 4) )); then
                        printf '%s\0' "${OLD_PATHS[$i]}" >> "$manifest"
                    fi
                done
                echo "永久删除清单（中断后可据此核对）: $(print_safe "$manifest")"
            fi
        fi
        : > "$MV_ERR_FILE"
        for (( i=0; i<${#OLD_PATHS[@]}; i++ )); do
            if (( SELECTED[i] == 0 || (FLAGS[i] != 0 && FLAGS[i] != 4) )); then
                skipped=$((skipped + 1)); continue
            fi
            p=${OLD_PATHS[$i]}
            if ! recheck_item "$i"; then
                echo "${YELLOW}跳过（文件已变化或不存在）: $(print_safe "$p")${NC}"
                skipped=$((skipped + 1)); continue
            fi
            if safe_remove_item "$p" "$MV_ERR_FILE"; then
                done_n=$((done_n + 1)); log_op "$label" "$p"
            else
                failed=$((failed + 1))
                echo "${RED}删除失败: $(print_safe "$p")${NC}"
            fi
        done
        if [[ -s $MV_ERR_FILE ]]; then
            echo "失败原因示例："
            head -n 3 "$MV_ERR_FILE" | while IFS= read -r line; do
                printf '    %s\n' "$(print_safe "$line")"
            done
        fi
        [[ -n $manifest && -f $manifest ]] && mv -f -- "$manifest" "$manifest.done" 2>/dev/null
        echo "${GREEN}处理完成：永久删除 ${done_n} 项，跳过 ${skipped} 项，失败 ${failed} 项。${NC}"
    else
        # 隔离区
        local base=${TRASH_BASE:-$TARGET_DIR/.file_mgr_trash}
        if [[ $TARGET_DIR == / && -z $TRASH_BASE ]]; then base=/.file_mgr_trash; fi
        if [[ -L $base ]]; then
            echo "${RED}错误：隔离区根目录是符号链接，拒绝使用。${NC}"
            EXECUTING=0; return 1
        fi
        if ! ( umask 077; mkdir -p -- "$base" ) 2>/dev/null; then
            echo "${RED}错误：无法创建隔离区 $(print_safe "$base")，已取消（未删除任何文件）。${NC}"
            EXECUTING=0; return 1
        fi
        chmod 700 -- "$base" 2>/dev/null
        local batch
        batch=$(mktemp -d "$base/batch_$(date '+%Y%m%d_%H%M%S')_XXXXXX" 2>/dev/null) || {
            echo "${RED}错误：无法创建隔离批次目录，已取消。${NC}"; EXECUTING=0; return 1; }
        mkdir -- "$batch/files" 2>/dev/null
        if ! journal_create quarantine "$batch"; then
            echo "${RED}错误：无法创建撤销记录，已取消（未删除任何文件）。${NC}"
            rmdir -- "$batch/files" "$batch" 2>/dev/null
            EXECUTING=0; return 1
        fi
        local rel dest new_id jfail=0
        for (( i=0; i<${#OLD_PATHS[@]}; i++ )); do
            if (( SELECTED[i] == 0 || (FLAGS[i] != 0 && FLAGS[i] != 4) )); then
                skipped=$((skipped + 1)); continue
            fi
            p=${OLD_PATHS[$i]}
            if ! recheck_item "$i"; then
                echo "${YELLOW}跳过（文件已变化或不存在）: $(print_safe "$p")${NC}"
                skipped=$((skipped + 1)); continue
            fi
            if [[ $TARGET_DIR == / ]]; then rel=${p#/}; else rel=${p#"$TARGET_DIR"/}; fi
            if [[ $rel == "$p" || -z $rel ]]; then
                echo "${YELLOW}跳过（不在目标目录内）: $(print_safe "$p")${NC}"
                skipped=$((skipped + 1)); continue
            fi
            dest="$batch/files/$rel"
            if ! safe_mkdir_parent "$batch/files" "$rel"; then
                echo "${RED}隔离失败（无法建目录或路径含符号链接）: $(print_safe "$p")${NC}"
                failed=$((failed + 1)); continue
            fi
            journal_record I "$p" "$dest" "${IDS[$i]}" || jfail=$((jfail + 1))
            : > "$MV_ERR_FILE"
            if mv -n -- "$p" "$dest" 2>"$MV_ERR_FILE" && \
               [[ ! -e $p && ! -L $p && ( -e $dest || -L $dest ) ]]; then
                # 跨文件系统 mv 后 dev:inode 会变化，记录目标端实际标识以保证可恢复
                new_id=${IDS[$i]}
                path_id "$dest" && [[ -n $SAFE ]] && new_id=$SAFE
                journal_record C "$p" "$dest" "$new_id" || jfail=$((jfail + 1))
                done_n=$((done_n + 1)); log_op QUARANTINE "$p" "$dest"
            else
                failed=$((failed + 1))
                echo "${RED}隔离失败: $(print_safe "$p")${NC}"
                [[ -s $MV_ERR_FILE ]] && printf '    %s\n' "$(print_safe "$(head -n 1 "$MV_ERR_FILE")")"
            fi
        done
        journal_finish "$done_n"
        if (( done_n == 0 )); then
            find "$batch" -depth -type d -empty -delete 2>/dev/null
        fi
        (( jfail > 0 )) && echo "${YELLOW}警告：${jfail} 条撤销记录写入失败，这些项可能无法自动恢复（文件在隔离区 $(print_safe "$batch")）。${NC}"
        echo "${GREEN}处理完成：已隔离 ${done_n} 项（菜单 4 可恢复），跳过 ${skipped} 项，失败 ${failed} 项。${NC}"
        echo "隔离批次目录: $(print_safe "$batch")"
    fi
    EXECUTING=0
    log_note
    return 0
}

# ------------------------------------------------------------------------------
# 功能 1：批量删除包含特定字符的文件（默认隔离区，可选永久）
# ------------------------------------------------------------------------------
scan_delete() { # $1=keyword
    local keyword=$1 file base
    reset_items
    glob_escape "$keyword"
    build_find_globals
    local -a args=("$TARGET_DIR")
    (( ${#FIND_GLOBALS[@]} > 0 )) && args+=("${FIND_GLOBALS[@]}")
    if (( INCLUDE_SYMLINKS )); then
        args+=(\( -type f -o -type l \))
    else
        args+=(-type f)
    fi
    if (( CASE_INSENSITIVE )); then
        args+=(-iname "*${GLOB_ESC}*")
    else
        args+=(-name "*${GLOB_ESC}*")
    fi
    run_find 1 "${args[@]}" || return 1
    report_scan_errors
    # 扫描总量（同类型范围）用于占比提示
    local -a cargs=("$TARGET_DIR")
    (( ${#FIND_GLOBALS[@]} > 0 )) && cargs+=("${FIND_GLOBALS[@]}")
    if (( INCLUDE_SYMLINKS )); then
        cargs+=(\( -type f -o -type l \))
    else
        cargs+=(-type f)
    fi
    if find "${cargs[@]}" -print0 > "$SCAN_FILE" 2>/dev/null; then
        SCAN_TOTAL=$(tr -cd '\0' < "$SCAN_FILE" | wc -c | tr -d '[:space:]')
    fi
    local lk=""
    (( CASE_INSENSITIVE )) && { to_lower "$keyword"; lk=$LOWER; }
    while IFS= read -r -d '' file; do
        base=${file##*/}
        if (( CASE_INSENSITIVE )); then
            to_lower "$base"; [[ $LOWER == *"$lk"* ]] || continue
        else
            [[ $base == *"$keyword"* ]] || continue
        fi
        is_excluded "$file" && continue
        local flag=0
        parent_writable "$file" || flag=1
        add_item "$file" "" "$flag" "" || continue
    done < "$SORTED_FILE"
    return 0
}

batch_delete_files() {
    echo
    echo "${CYAN}--- [功能 1] 批量删除包含特定字符的文件 ---${NC}"
    target_banner
    echo "默认移入隔离区可恢复；永久删除需在确认时选 p 并输入 YES。"
    read_line "请输入要匹配的特定字符（直接回车取消）: "
    local keyword=$REPLY
    if [[ -z $keyword ]]; then echo "${YELLOW}输入为空，已取消。${NC}"; return; fi
    if [[ $keyword == */* ]]; then
        echo "${RED}错误：文件名中不可能包含 '/'。${NC}"; return
    fi
    echo "正在扫描，请稍候..."
    ITEM_MODE=delete
    scan_delete "$keyword" || return
    if (( ${#OLD_PATHS[@]} == 0 )); then
        echo "${YELLOW}在 $(print_safe "$TARGET_DIR") 下未找到文件名包含 \"$(print_safe "$keyword")\" 的文件。${NC}"
        (( INCLUDE_SYMLINKS )) || echo "（符号链接与链接目录默认不计入，可在菜单 6 开启）"
        return
    fi
    preview_confirm 1 || return
    execute_delete DELETE
    echo "提示：如产生空目录，可用菜单 5 清理。"
}

# ------------------------------------------------------------------------------
# 功能 2：批量重命名（删区间/预设/替换/前后缀/压缩/序号）
# ------------------------------------------------------------------------------
RULE=""; RULE_A=""; RULE_B=""; RULE_SEQ_START=1; RULE_SEQ_DIGITS=3

compute_new_name() { # $1=旧名 $2=序号；结果入 STRIPPED
    local base=$1 seq=$2
    case $RULE in
        strip) strip_range "$base" "$RULE_A" "$RULE_B" ;;
        replace)
            if (( CASE_INSENSITIVE )); then
                local rest=$base out="" lrest la pos
                to_lower "$RULE_A"; la=$LOWER
                while true; do
                    to_lower "$rest"; lrest=$LOWER
                    [[ $lrest == *"$la"* ]] || break
                    pos=${lrest%%"$la"*}; pos=${#pos}
                    out+=${rest:0:pos}$RULE_B
                    rest=${rest:pos+${#RULE_A}}
                done
                STRIPPED=${out}${rest}
            else
                replace_all "$base" "$RULE_A" "$RULE_B"
            fi ;;
        rm_prefix)
            if (( CASE_INSENSITIVE )); then
                to_lower "$base"; local lb=$LOWER
                to_lower "$RULE_A"; local la=$LOWER
                if [[ $lb == "$la"* ]]; then STRIPPED=${base:${#RULE_A}}; else STRIPPED=$base; fi
            else
                STRIPPED=${base#"$RULE_A"}
            fi ;;
        rm_suffix)
            if (( CASE_INSENSITIVE )); then
                to_lower "$base"; local lb=$LOWER
                to_lower "$RULE_A"; local la=$LOWER
                if [[ $lb == *"$la" ]]; then STRIPPED=${base:0:${#base}-${#RULE_A}}; else STRIPPED=$base; fi
            else
                STRIPPED=${base%"$RULE_A"}
            fi ;;
        add_prefix) STRIPPED=${RULE_A}${base} ;;
        add_suffix)
            split_ext "$base"
            STRIPPED=${STEM}${RULE_A}${EXT} ;;
        compress) compress_name "$base" ;;
        sequence)
            split_ext "$base"
            local num
            num=$(printf "%0${RULE_SEQ_DIGITS}d" "$seq")
            if [[ -n $RULE_A ]]; then
                STRIPPED=${RULE_A}${num}${EXT}
            else
                STRIPPED=${STEM}-${num}${EXT}
            fi ;;
        *) STRIPPED=$base ;;
    esac
}

scan_rename() {
    reset_items
    build_find_globals
    local -a args=("$TARGET_DIR")
    (( ${#FIND_GLOBALS[@]} > 0 )) && args+=("${FIND_GLOBALS[@]}")
    args+=(-mindepth 1)
    # 名称预过滤（能过滤的规则才加，其余全量候选后 bash 判断）
    local ea eb
    case $RULE in
        strip)
            glob_escape "$RULE_A"; ea=$GLOB_ESC
            glob_escape "$RULE_B"; eb=$GLOB_ESC
            if (( CASE_INSENSITIVE )); then args+=(-iname "*${ea}*${eb}*")
            else args+=(-name "*${ea}*${eb}*"); fi ;;
        replace)
            glob_escape "$RULE_A"; ea=$GLOB_ESC
            if (( CASE_INSENSITIVE )); then args+=(-iname "*${ea}*")
            else args+=(-name "*${ea}*"); fi ;;
        rm_prefix)
            glob_escape "$RULE_A"
            if (( CASE_INSENSITIVE )); then args+=(-iname "${GLOB_ESC}*")
            else args+=(-name "${GLOB_ESC}*"); fi ;;
        rm_suffix)
            glob_escape "$RULE_A"
            if (( CASE_INSENSITIVE )); then args+=(-iname "*${GLOB_ESC}")
            else args+=(-name "*${GLOB_ESC}"); fi ;;
    esac
    run_find 1 "${args[@]}" || return 1
    report_scan_errors
    local item base dir nb flag note seq=$RULE_SEQ_START cur_id cur_sz
    while IFS= read -r -d '' item; do
        [[ $item == "$TARGET_DIR" ]] && continue
        base=${item##*/}
        is_excluded "$item" && continue
        stat_path "$item" || continue
        passes_filters "$item" || continue
        cur_id="$ST_DEV:$ST_INODE"; cur_sz=$ST_SIZE
        compute_new_name "$base" "$seq"
        nb=$STRIPPED
        [[ $nb != "$base" ]] || continue
        seq=$((seq + 1))
        dir=${item%/*}; [[ -z $dir ]] && dir=/
        note=""
        if [[ -z $nb || $nb == "." || $nb == ".." || $nb == */* ]]; then
            flag=2
        elif ! parent_writable "$item"; then
            flag=1
        elif [[ -e $dir/$nb || -L $dir/$nb ]]; then
            flag=3
        else
            name_warnings "$base" "$nb"; note=$SAFE
            if [[ -n $note ]]; then flag=4; else flag=0; fi
        fi
        add_item_ready "$item" "${dir%/}/$nb" "$flag" "$note" "$cur_id" "$cur_sz"
    done < "$SORTED_FILE"
    reorder_by_depth
    mark_duplicates_and_autonumber
    return 0
}

# 批内重名标记；AUTO_NUMBER 时自动加 (2)(3) 后缀消解冲突
# 优化：Bash 4+ 使用关联数组 O(N)，Bash 3.2 非自动编号用 sort -z O(N log N)
mark_duplicates_and_autonumber() {
    local n=${#OLD_PATHS[@]} i j
    (( n > 0 )) || return 0

    if (( AUTO_NUMBER )); then
        if (( BASH_VERSINFO[0] >= 4 )); then
            local -A taken=()
            for (( i=0; i<n; i++ )); do
                (( FLAGS[i] == 2 || FLAGS[i] == 1 )) && continue
                local dst=${NEW_PATHS[$i]} dir base stem ext cand k conflict
                dir=${dst%/*}; base=${dst##*/}
                split_ext "$base"; stem=$STEM; ext=$EXT
                cand=$dst; k=2
                while true; do
                    conflict=0
                    if [[ -e $cand || -L $cand ]]; then
                        [[ $cand != "${OLD_PATHS[$i]}" ]] && conflict=1
                    fi
                    if (( ! conflict )) && [[ -n ${taken[$cand]+x} ]]; then
                        conflict=1
                    fi
                    (( conflict )) || break
                    cand="${dir}/${stem} (${k})${ext}"
                    k=$((k + 1))
                    (( k > 1000 )) && break
                done
                taken[$cand]=1
                if [[ $cand != "$dst" ]]; then
                    NEW_PATHS[$i]=$cand
                    FLAGS[$i]=4
                    NOTES[$i]="${NOTES[$i]:+${NOTES[$i]}；}重名自动编号"
                elif (( FLAGS[i] == 3 )); then
                    FLAGS[$i]=0
                fi
            done
        else
            for (( i=0; i<n; i++ )); do
                (( FLAGS[i] == 2 || FLAGS[i] == 1 )) && continue
                local dst=${NEW_PATHS[$i]} dir base stem ext cand k conflict
                dir=${dst%/*}; base=${dst##*/}
                split_ext "$base"; stem=$STEM; ext=$EXT
                cand=$dst; k=2
                while true; do
                    conflict=0
                    if [[ -e $cand || -L $cand ]]; then
                        [[ $cand != "${OLD_PATHS[$i]}" ]] && conflict=1
                    fi
                    if (( ! conflict )); then
                        for (( j=0; j<i; j++ )); do
                            if [[ ${NEW_PATHS[$j]} == "$cand" ]] && \
                               (( FLAGS[j] == 0 || FLAGS[j] == 3 || FLAGS[j] == 4 || FLAGS[j] == 5 )); then
                                conflict=1; break
                            fi
                        done
                    fi
                    (( conflict )) || break
                    cand="${dir}/${stem} (${k})${ext}"
                    k=$((k + 1))
                    (( k > 1000 )) && break
                done
                if [[ $cand != "$dst" ]]; then
                    NEW_PATHS[$i]=$cand
                    FLAGS[$i]=4
                    NOTES[$i]="${NOTES[$i]:+${NOTES[$i]}；}重名自动编号"
                elif (( FLAGS[i] == 3 )); then
                    FLAGS[$i]=0
                fi
            done
        fi
        return 0
    fi

    if (( BASH_VERSINFO[0] >= 4 )); then
        local -A first_idx=()
        local dst
        for (( i=0; i<n; i++ )); do
            (( FLAGS[i] == 0 || FLAGS[i] == 4 )) || continue
            dst=${NEW_PATHS[$i]}
            if [[ -n ${first_idx[$dst]+x} ]]; then
                FLAGS[${first_idx[$dst]}]=5
                FLAGS[$i]=5
            else
                first_idx[$dst]=$i
            fi
        done
    else
        # Bash 3.2：用 NUL 排序在 O(N log N) 内找出相邻重复
        : > "$SCAN_FILE"
        for (( i=0; i<n; i++ )); do
            (( FLAGS[i] == 0 || FLAGS[i] == 4 )) || continue
            printf '%s\t%d\0' "${NEW_PATHS[$i]}" "$i" >> "$SCAN_FILE"
        done
        LC_ALL=C sort -z -- "$SCAN_FILE" > "$SORTED_FILE" 2>/dev/null || return 0
        local rec path idx prev_path="" prev_idx=-1
        while IFS= read -r -d '' rec; do
            idx=${rec##*$'\t'}
            path=${rec%$'\t'*}
            if (( prev_idx >= 0 )) && [[ $path == "$prev_path" ]]; then
                FLAGS[$prev_idx]=5
                FLAGS[$idx]=5
            fi
            prev_path=$path; prev_idx=$idx
        done < "$SORTED_FILE"
    fi
}

execute_rename() {
    local i src dst done_n=0 skipped=0 failed=0 jfail=0
    LOG_TS=$(date '+%F %T')
    EXECUTING=1
    if ! journal_create rename ""; then
        echo "${YELLOW}警告：无法创建撤销记录（$(print_safe "$UNDO_DIR")），继续将无法撤销。${NC}"
        read_line "仍要继续吗？输入 y 继续，其他任意键取消: "
        case $REPLY in
            y|Y|[yY][eE][sS]) ;;
            *) echo "${YELLOW}已取消重命名。${NC}"; EXECUTING=0; return ;;
        esac
    fi
    for (( i=0; i<${#OLD_PATHS[@]}; i++ )); do
        if (( SELECTED[i] == 0 || (FLAGS[i] != 0 && FLAGS[i] != 4) )); then
            skipped=$((skipped + 1)); continue
        fi
        src=${OLD_PATHS[$i]}; dst=${NEW_PATHS[$i]}
        if ! recheck_item "$i"; then
            echo "${YELLOW}跳过（源已变化或不存在）: $(print_safe "$src")${NC}"
            skipped=$((skipped + 1)); continue
        fi
        if [[ -e $dst || -L $dst ]]; then
            echo "${YELLOW}跳过（目标名称已存在，防止覆盖）: $(print_safe "$dst")${NC}"
            skipped=$((skipped + 1)); continue
        fi
        journal_record I "$src" "$dst" "${IDS[$i]}" || jfail=$((jfail + 1))
        : > "$MV_ERR_FILE"
        if mv -n -- "$src" "$dst" 2>"$MV_ERR_FILE" && \
           [[ ! -e $src && ! -L $src && ( -e $dst || -L $dst ) ]]; then
            journal_record C "$src" "$dst" "${IDS[$i]}" || jfail=$((jfail + 1))
            done_n=$((done_n + 1)); log_op RENAME "$src" "$dst"
        else
            failed=$((failed + 1))
            echo "${RED}重命名失败: $(print_safe "$src")${NC}"
            [[ -s $MV_ERR_FILE ]] && printf '    原因: %s\n' "$(print_safe "$(head -n 1 "$MV_ERR_FILE")")"
        fi
    done
    journal_finish "$done_n"
    EXECUTING=0
    echo "${GREEN}处理完成：成功重命名 ${done_n} 项，跳过 ${skipped} 项，失败 ${failed} 项。${NC}"
    (( jfail > 0 )) && echo "${YELLOW}警告：${jfail} 条撤销记录写入失败，撤销时这些项无法自动还原。${NC}"
    (( done_n > 0 )) && echo "如需还原，可在主菜单选择 4 进入撤销中心。"
    log_note
}

batch_rename_items() {
    echo
    echo "${CYAN}--- [功能 2] 批量重命名 ---${NC}"
    target_banner
    echo "  1. 删除字符区间（如 【广告】、[1080P]，含首尾符号）"
    echo "  2. 常用括号预设（【】 [] () 《》 「」）"
    echo "  3. 替换文本（旧 -> 新，新可为空）"
    echo "  4. 删除前缀 / 后缀"
    echo "  5. 添加前缀 / 后缀（后缀加在扩展名前）"
    echo "  6. 压缩多余空格与分隔符"
    echo "  7. 序号重命名（保留扩展名）"
    echo "  0. 返回"
    read_line "请选择规则 [0-7]: "
    local choice=${REPLY//[[:space:]]/}
    RULE=""; RULE_A=""; RULE_B=""
    case $choice in
        1)
            RULE=strip
            echo "提示：嵌套区间只剥到第一个结束符；多段区间会重复剥除。"
            read_line "请输入起始字符（如 【 或 [ ，直接回车取消）: "
            RULE_A=$REPLY; [[ -z $RULE_A ]] && { echo "${YELLOW}已取消。${NC}"; return; }
            read_line "请输入结束字符（如 】 或 ] ，直接回车取消）: "
            RULE_B=$REPLY; [[ -z $RULE_B ]] && { echo "${YELLOW}已取消。${NC}"; return; } ;;
        2)
            RULE=strip
            echo "  1. 【】  2. []  3. ()  4. 《》  5. 「」"
            read_line "请选择预设 [1-5]: "
            case ${REPLY//[[:space:]]/} in
                1) RULE_A=$'\xe3\x80\x90'; RULE_B=$'\xe3\x80\x91' ;;
                2) RULE_A="["; RULE_B="]" ;;
                3) RULE_A="("; RULE_B=")" ;;
                4) RULE_A="《"; RULE_B="》" ;;
                5) RULE_A="「"; RULE_B="」" ;;
                *) echo "${YELLOW}已取消。${NC}"; return ;;
            esac ;;
        3)
            RULE=replace
            read_line "请输入要替换的旧文本（直接回车取消）: "
            RULE_A=$REPLY; [[ -z $RULE_A ]] && { echo "${YELLOW}已取消。${NC}"; return; }
            read_line "请输入新文本（直接回车表示删除旧文本）: "
            RULE_B=$REPLY ;;
        4)
            read_line "删除前缀还是后缀？输入 p=前缀 s=后缀: "
            case $REPLY in
                p|P) RULE=rm_prefix ;;
                s|S) RULE=rm_suffix ;;
                *) echo "${YELLOW}已取消。${NC}"; return ;;
            esac
            read_line "请输入要删除的前缀/后缀（直接回车取消）: "
            RULE_A=$REPLY; [[ -z $RULE_A ]] && { echo "${YELLOW}已取消。${NC}"; return; } ;;
        5)
            read_line "添加前缀还是后缀？输入 p=前缀 s=后缀: "
            case $REPLY in
                p|P) RULE=add_prefix ;;
                s|S) RULE=add_suffix ;;
                *) echo "${YELLOW}已取消。${NC}"; return ;;
            esac
            read_line "请输入要添加的前缀/后缀（直接回车取消）: "
            RULE_A=$REPLY; [[ -z $RULE_A ]] && { echo "${YELLOW}已取消。${NC}"; return; } ;;
        6) RULE=compress ;;
        7)
            RULE=sequence
            read_line "序号前的前缀（直接回车表示保留原名加 -序号）: "
            RULE_A=$REPLY
            read_line "起始序号（默认 1）: "
            parse_uint "${REPLY:-1}" 1 1000000; RULE_SEQ_START=$PARSED
            read_line "序号位数（默认 3）: "
            parse_uint "${REPLY:-3}" 3 10; RULE_SEQ_DIGITS=$PARSED
            (( RULE_SEQ_DIGITS < 1 )) && RULE_SEQ_DIGITS=3
            echo "提示：序号按路径排序分配，文件与文件夹都会参与。" ;;
        0) return ;;
        *) echo "${RED}无效选项。${NC}"; return ;;
    esac
    if [[ $RULE_A == */* || $RULE_B == */* ]]; then
        echo "${RED}错误：文件名中不可能包含 '/'。${NC}"; return
    fi
    echo "正在扫描，请稍候..."
    ITEM_MODE=rename
    scan_rename || return
    if (( ${#OLD_PATHS[@]} == 0 )); then
        echo "${YELLOW}在 $(print_safe "$TARGET_DIR") 下未找到符合规则的可重命名项。${NC}"
        return
    fi
    preview_confirm 0 || return
    execute_rename
}

# ------------------------------------------------------------------------------
# 功能 4：撤销中心（列出批次，任选恢复/清除；含隔离区与旧版记录）
# ------------------------------------------------------------------------------
BATCH_FILES=(); BATCH_TYPES=(); BATCH_TARGETS=(); BATCH_COUNTS=(); BATCH_TIMES=(); BATCH_EXPIRED=()

list_batches() {
    BATCH_FILES=(); BATCH_TYPES=(); BATCH_TARGETS=()
    BATCH_COUNTS=(); BATCH_TIMES=(); BATCH_EXPIRED=()
    [[ -d $UNDO_DIR ]] || return 0
    local -a files=()
    local f base ts now mtime
    for f in "$UNDO_DIR"/batch_* "$UNDO_DIR"/rename_*.journal; do
        [[ -f $f && ! -L $f ]] || continue
        case $f in *.undone|*.done) continue ;; esac
        files+=("$f")
    done
    (( ${#files[@]} > 0 )) || return 0
    # 按文件名（时间戳前缀）倒序，NUL 安全
    printf '%s\0' "${files[@]}" | LC_ALL=C sort -zr > "$SCAN_FILE" 2>/dev/null || return 0
    now=$(date +%s)
    while IFS= read -r -d '' f; do
        journal_parse "$f" || continue
        base=${f##*/}
        ts=""
        if [[ $base =~ ([0-9]{8})_([0-9]{6}) ]]; then
            local d=${BASH_REMATCH[1]} t=${BASH_REMATCH[2]}
            ts="${d:0:4}-${d:4:2}-${d:6:2} ${t:0:2}:${t:2:2}:${t:4:2}"
        fi
        local expired=0
        if [[ $J_TYPE == quarantine ]] && stat_path "$f"; then
            mtime=$ST_MTIME
            if (( TRASH_KEEP_DAYS > 0 && mtime < now - TRASH_KEEP_DAYS * 86400 )); then
                expired=1
            fi
        fi
        BATCH_FILES+=("$f"); BATCH_TYPES+=("$J_TYPE"); BATCH_TARGETS+=("$J_TARGET")
        BATCH_COUNTS+=("${#J_ORIG[@]}"); BATCH_TIMES+=("$ts"); BATCH_EXPIRED+=("$expired")
    done < "$SCAN_FILE"
}

# 恢复一批：逐项校验路径归属与 inode，安全逐级建父目录（防符号链接逃逸），冲突保留待重试
restore_batch() { # $1=journal 文件
    local file=$1
    if ! journal_parse "$file"; then
        echo "${RED}错误：撤销记录格式非法或属主异常，拒绝执行：$(print_safe "$file")${NC}"
        return 1
    fi
    local n=${#J_ORIG[@]}
    if (( n == 0 )); then
        echo "${YELLOW}该批无已提交项，已标记完成。${NC}"
        mv -n -- "$file" "$file.undone" 2>/dev/null
        return 0
    fi
    local type_cn="重命名"; [[ $J_TYPE == quarantine ]] && type_cn="隔离删除"
    echo "批次类型: ${type_cn}    目标目录: $(print_safe "$J_TARGET")    共 ${n} 项"
    # 复用预览：OLD=当前路径 NEW=还原路径，按逆序排列
    reset_items; ITEM_MODE=rename
    local i
    for (( i=n - 1; i>=0; i-- )); do
        OLD_PATHS+=("${J_CUR[$i]}"); NEW_PATHS+=("${J_ORIG[$i]}")
        FLAGS+=(0); NOTES+=(""); type_label "${J_CUR[$i]}"; TYPES+=("$SAFE")
        IDS+=("${J_ID[$i]}"); SIZES+=(0); SELECTED+=(1)
    done
    echo "------------------------------------------------------------"
    print_items "$PREVIEW_MAX"
    echo "------------------------------------------------------------"
    # 敏感判定以记录目标为准，且逐项路径必须归属该目标/隔离批次
    local saved_target=$TARGET_DIR saved_level=$TARGET_LEVEL saved_warn=$TARGET_WARN
    dir_level "$J_TARGET"
    local level=$TARGET_LEVEL warn=$TARGET_WARN
    TARGET_DIR=$saved_target; TARGET_LEVEL=$saved_level; TARGET_WARN=$saved_warn
    if (( level == 2 )); then
        read_line "该批目标为${warn}，确认恢复请输入大写 YES，其他任意键取消: "
        [[ $REPLY == YES ]] || { echo "${YELLOW}已取消恢复。${NC}"; return 1; }
    else
        read_line "确认恢复请输入 y，其他任意键取消: "
        case $REPLY in y|Y|[yY][eE][sS]) ;; *) echo "${YELLOW}已取消恢复。${NC}"; return 1 ;; esac
    fi

    local canon_target=""
    if [[ -d $J_TARGET && ! -L $J_TARGET ]]; then
        canon_target=$(cd -P -- "$J_TARGET" 2>/dev/null && pwd -P)
    fi

    LOG_TS=$(date '+%F %T'); EXECUTING=1
    local cur orig parent rel_orig restored=0 dropped=0 failed=0
    local -a rem_orig=() rem_cur=() rem_id=()
    for (( i=0; i<n; i++ )); do
        cur=${OLD_PATHS[$i]}; orig=${NEW_PATHS[$i]}
        # 归属校验
        local ok=1
        path_under "$orig" "$J_TARGET" && [[ $orig != "$J_TARGET" ]] || ok=0
        if [[ $J_TYPE == quarantine ]]; then
            [[ -n $J_TRASH ]] && path_under "$cur" "$J_TRASH" || ok=0
        else
            path_under "$cur" "$J_TARGET" && [[ $cur != "$J_TARGET" ]] || ok=0
        fi
        if (( ! ok )); then
            echo "${RED}跳过（路径不属于记录目标，疑似篡改）: $(print_safe "$cur")${NC}"
            rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
            failed=$((failed + 1)); continue
        fi
        if [[ ! -e $cur && ! -L $cur ]]; then
            parent=${cur%/*}; [[ -z $parent ]] && parent=/
            if [[ -d $parent ]]; then
                echo "${YELLOW}跳过（当前文件已不存在，丢弃）: $(print_safe "$cur")${NC}"
                dropped=$((dropped + 1))
            else
                echo "${YELLOW}跳过（上级目录尚未还原，保留）: $(print_safe "$cur")${NC}"
                rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
                failed=$((failed + 1))
            fi
            continue
        fi
        if [[ -n ${IDS[$i]} ]]; then
            path_id "$cur"
            if [[ $SAFE != "${IDS[$i]}" ]]; then
                echo "${YELLOW}跳过（文件已被替换，inode 不符）: $(print_safe "$cur")${NC}"
                rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
                failed=$((failed + 1)); continue
            fi
        fi
        if [[ -e $orig || -L $orig ]]; then
            echo "${YELLOW}跳过（原名称已被占用）: $(print_safe "$orig")${NC}"
            rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
            failed=$((failed + 1)); continue
        fi
        # 安全逐级创建父目录（拒绝目标目录缺失或中间目录为符号链接）
        if [[ -z $canon_target ]]; then
            echo "${RED}跳过（目标目录已不存在或为符号链接）: $(print_safe "$J_TARGET")${NC}"
            rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
            failed=$((failed + 1)); continue
        fi
        if [[ $J_TARGET == / ]]; then rel_orig=${orig#/}; else rel_orig=${orig#"$J_TARGET"/}; fi
        if ! safe_mkdir_parent "$canon_target" "$rel_orig"; then
            echo "${RED}跳过（还原父目录创建失败或路径含符号链接）: $(print_safe "$orig")${NC}"
            rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
            failed=$((failed + 1)); continue
        fi
        : > "$MV_ERR_FILE"
        if mv -n -- "$cur" "$orig" 2>"$MV_ERR_FILE" && \
           [[ ! -e $cur && ! -L $cur && ( -e $orig || -L $orig ) ]]; then
            restored=$((restored + 1)); log_op UNDO "$cur" "$orig"
        else
            echo "${RED}还原失败: $(print_safe "$cur")${NC}"
            [[ -s $MV_ERR_FILE ]] && printf '    原因: %s\n' "$(print_safe "$(head -n 1 "$MV_ERR_FILE")")"
            rem_orig+=("$orig"); rem_cur+=("$cur"); rem_id+=("${IDS[$i]}")
            failed=$((failed + 1))
        fi
    done
    EXECUTING=0

    local rn=${#rem_cur[@]}
    if (( rn == 0 )); then
        mv -n -- "$file" "$file.undone" 2>/dev/null || mv -f -- "$file" "$file.undone.$$" 2>/dev/null
        if [[ $J_TYPE == quarantine && -n $J_TRASH && -d $J_TRASH ]]; then
            find "$J_TRASH" -depth -type d -empty -delete 2>/dev/null
        fi
    else
        # 只保留未还原项：mktemp 新文件（600）后替换，绝不跟随预置符号链接
        local tmp
        tmp=$(mktemp "$UNDO_DIR/.rewrite.XXXXXX" 2>/dev/null)
        if [[ -n $tmp ]]; then
            chmod 600 -- "$tmp" 2>/dev/null
            {
                printf '%s\0%s\0%s\0%s\0%s\0%s\0' "FILE_MGR_JOURNAL_V2" "$J_TYPE" \
                    "$J_TARGET" "$J_TRASH" "$(date '+%F %T')" ""
                for (( i=rn - 1; i>=0; i-- )); do
                    printf 'I\0%s\0%s\0%s\0C\0%s\0%s\0%s\0' \
                        "${rem_orig[$i]}" "${rem_cur[$i]}" "${rem_id[$i]}" \
                        "${rem_orig[$i]}" "${rem_cur[$i]}" "${rem_id[$i]}"
                done
            } > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$file" 2>/dev/null
            rm -f -- "$tmp" 2>/dev/null
        fi
    fi
    echo "${GREEN}处理完成：成功还原 ${restored} 项，丢弃 ${dropped} 项，未能还原 ${failed} 项。${NC}"
    (( rn > 0 )) && echo "${YELLOW}有 ${rn} 项保留在记录中，处理冲突后可再次恢复。${NC}"
    log_note
    return 0
}

# 彻底清除一批：隔离区删文件/空目录+记录；重命名仅删记录
purge_batch() { # $1=journal 文件 $2=是否已确认(1=跳过确认)
    local file=$1
    if ! journal_parse "$file"; then
        echo "${RED}错误：撤销记录格式非法，拒绝清除：$(print_safe "$file")${NC}"
        return 1
    fi
    if [[ ${2:-0} != 1 ]]; then
        local type_cn="重命名记录"; [[ $J_TYPE == quarantine ]] && type_cn="隔离区文件"
        echo "${RED}警告：将永久清除该批${type_cn}（${#J_ORIG[@]} 项），不可恢复！${NC}"
        read_line "确认请输入大写 YES，其他任意键取消: "
        [[ $REPLY == YES ]] || { echo "${YELLOW}已取消。${NC}"; return 1; }
    fi
    LOG_TS=$(date '+%F %T')
    if [[ $J_TYPE == quarantine ]]; then
        # 校验隔离批次目录形态，防止记录篡改指向任意目录
        case $J_TRASH in
            */.file_mgr_trash/batch_*|*/batch_*) ;;
            *) echo "${RED}错误：隔离批次路径形态异常，拒绝清除：$(print_safe "$J_TRASH")${NC}"; return 1 ;;
        esac
        if [[ -n $TRASH_BASE ]]; then
            path_under "$J_TRASH" "$TRASH_BASE" || {
                echo "${RED}错误：隔离批次不在配置的隔离根目录内，拒绝清除。${NC}"; return 1; }
        fi
        local i cur total_files=0
        if [[ -d $J_TRASH ]]; then
            total_files=$(find "$J_TRASH" \( -type f -o -type l \) -print0 2>/dev/null | tr -cd '\0' | wc -c | tr -d '[:space:]')
        fi
        if (( total_files > ${#J_CUR[@]} )); then
            echo "${RED}错误：隔离批次内文件数（${total_files}）多于记录（${#J_CUR[@]}），疑似混入其他文件，拒绝清除，请人工核查：$(print_safe "$J_TRASH")${NC}"
            return 1
        fi
        : > "$MV_ERR_FILE"
        for (( i=0; i<${#J_CUR[@]}; i++ )); do
            cur=${J_CUR[$i]}
            path_under "$cur" "$J_TRASH" || continue
            safe_remove_item "$cur" "$MV_ERR_FILE"
            log_op PURGE "$cur" "${J_ORIG[$i]}"
        done
        [[ -d $J_TRASH ]] && find "$J_TRASH" -depth -type d -empty -delete 2>/dev/null
    fi
    rm -f -- "$file" 2>/dev/null
    echo "${GREEN}该批已彻底清除。${NC}"
    log_note
    return 0
}

undo_center() {
    echo
    echo "${CYAN}--- [功能 4] 撤销中心 ---${NC}"
    list_batches
    local n=${#BATCH_FILES[@]}
    if (( n == 0 )); then
        echo "${YELLOW}没有可撤销/恢复的批次记录。${NC}"
        return
    fi
    local i type_cn
    for (( i=0; i<n; i++ )); do
        type_cn="重命名"; [[ ${BATCH_TYPES[$i]} == quarantine ]] && type_cn="隔离删除"
        printf '  %d. [%s] %s  %s 项  目标: %s' "$((i + 1))" "$type_cn" \
            "${BATCH_TIMES[$i]}" "${BATCH_COUNTS[$i]}" "$(print_safe "${BATCH_TARGETS[$i]}")"
        (( BATCH_EXPIRED[i] )) && printf '  %s[已超保留期 %s 天]%s' "$YELLOW" "$TRASH_KEEP_DAYS" "$NC"
        echo
    done
    echo "输入编号选择批次，s=隔离区单项搜索/恢复/清除，e=清除全部超期隔离批次，0=返回"
    read_line "请选择: "
    local choice=${REPLY//[[:space:]]/}
    if [[ $choice == 0 || -z $choice ]]; then return; fi
    if [[ $choice == s || $choice == S ]]; then trash_search; return; fi
    if [[ $choice == e || $choice == E ]]; then
        local expired_n=0
        for (( i=0; i<n; i++ )); do (( BATCH_EXPIRED[i] )) && expired_n=$((expired_n + 1)); done
        if (( expired_n == 0 )); then echo "${YELLOW}没有超期隔离批次。${NC}"; return; fi
        echo "${RED}将永久清除 ${expired_n} 个超期隔离批次，不可恢复！${NC}"
        read_line "确认请输入大写 YES，其他任意键取消: "
        [[ $REPLY == YES ]] || { echo "${YELLOW}已取消。${NC}"; return; }
        for (( i=0; i<n; i++ )); do
            (( BATCH_EXPIRED[i] )) && purge_batch "${BATCH_FILES[$i]}" 1
        done
        return
    fi
    parse_uint "$choice" 0 100000; local idx=$PARSED
    if (( idx < 1 || idx > n )); then echo "${RED}无效编号。${NC}"; return; fi
    local file=${BATCH_FILES[$((idx - 1))]}
    echo "  r=恢复该批  p=彻底清除该批  其他=取消"
    read_line "请选择操作: "
    case $REPLY in
        r|R) restore_batch "$file" ;;
        p|P) purge_batch "$file" 0 ;;
        *) echo "${YELLOW}已取消。${NC}" ;;
    esac
}

# ------------------------------------------------------------------------------
# 功能 5：清理空目录 / 失效符号链接（同样走隔离区/永久确认）
# ------------------------------------------------------------------------------
scan_cleanup() { # $1=empty|broken
    local kind=$1 item
    reset_items
    build_find_globals
    local -a args=("$TARGET_DIR")
    (( ${#FIND_GLOBALS[@]} > 0 )) && args+=("${FIND_GLOBALS[@]}")
    args+=(-mindepth 1)
    if [[ $kind == empty ]]; then
        args+=(-type d)
    else
        args+=(-type l)
    fi
    run_find 1 "${args[@]}" || return 1
    report_scan_errors
    if [[ $kind == broken ]]; then
        while IFS= read -r -d '' item; do
            [[ $item == "$TARGET_DIR" ]] && continue
            is_excluded "$item" && continue
            [[ -e $item ]] && continue
            local flag=0
            parent_writable "$item" || flag=1
            add_item "$item" "" "$flag" "" || continue
        done < "$SORTED_FILE"
        return 0
    fi
    # 空目录：先找“有效为空”（只含有效为空子目录），只隔离最顶层，
    # 这样嵌套空目录整棵移动，恢复时也不会父子冲突
    local -a dirs=() empty_dirs=()
    while IFS= read -r -d '' item; do
        [[ $item == "$TARGET_DIR" ]] && continue
        is_excluded "$item" && continue
        dirs+=("$item")
    done < "$SORTED_FILE"
    local n=${#dirs[@]} i j d maxd=0 depth child is_empty in_set parent
    local -a depths=()
    for (( i=0; i<n; i++ )); do
        depth=${dirs[$i]//[^\/]/}; depth=${#depth}
        depths+=("$depth")
        (( depth > maxd )) && maxd=$depth
    done
    for (( d=maxd; d>=0; d-- )); do
        for (( i=0; i<n; i++ )); do
            (( depths[i] == d )) || continue
            is_empty=1
            find "${dirs[$i]}" -mindepth 1 -maxdepth 1 -print0 > "$SCAN_FILE" 2>/dev/null
            while IFS= read -r -d '' child; do
                in_set=0
                for (( j=0; j<${#empty_dirs[@]}; j++ )); do
                    [[ ${empty_dirs[$j]} == "$child" ]] && { in_set=1; break; }
                done
                if (( ! in_set )); then is_empty=0; break; fi
            done < "$SCAN_FILE"
            (( is_empty )) && empty_dirs+=("${dirs[$i]}")
        done
    done
    for (( i=0; i<${#empty_dirs[@]}; i++ )); do
        parent=${empty_dirs[$i]%/*}; [[ -z $parent ]] && parent=/
        in_set=0
        for (( j=0; j<${#empty_dirs[@]}; j++ )); do
            [[ ${empty_dirs[$j]} == "$parent" ]] && { in_set=1; break; }
        done
        (( in_set )) && continue
        local flag=0
        parent_writable "${empty_dirs[$i]}" || flag=1
        add_item "${empty_dirs[$i]}" "" "$flag" "含嵌套空目录时整棵隔离" || continue
        if (( FLAGS[${#FLAGS[@]} - 1] == 0 )); then
            FLAGS[${#FLAGS[@]} - 1]=4
        fi
    done
    return 0
}

cleanup_menu() {
    echo
    echo "${CYAN}--- [功能 5] 清理 ---${NC}"
    target_banner
    echo "  1. 清理空目录（递归，含嵌套空目录）"
    echo "  2. 清理失效符号链接"
    echo "  0. 返回"
    read_line "请选择 [0-2]: "
    local kind=""
    case ${REPLY//[[:space:]]/} in
        1) kind=empty ;;
        2) kind=broken ;;
        0) return ;;
        *) echo "${RED}无效选项。${NC}"; return ;;
    esac
    echo "正在扫描，请稍候..."
    ITEM_MODE=delete
    scan_cleanup "$kind" || return
    if (( ${#OLD_PATHS[@]} == 0 )); then
        echo "${YELLOW}未找到可清理项。${NC}"; return
    fi
    preview_confirm 1 || return
    execute_delete CLEANUP
}

# ------------------------------------------------------------------------------
# 功能 6：过滤设置（本会话）
# ------------------------------------------------------------------------------
settings_menu() {
    while true; do
        echo
        echo "${CYAN}--- [功能 6] 过滤设置（本会话有效，环境变量可设默认值）---${NC}"
        printf '  1. 最大深度        %s（0=不限）\n' "$MAX_DEPTH"
        printf '  2. 扩展名过滤      %s（空=不限，如 mp4）\n' "${EXT_FILTER:-无}"
        printf '  3. 文件大小范围    %s-%s MB（0=不限）\n' "$MIN_SIZE_MB" "$MAX_SIZE_MB"
        printf '  4. 修改时间        早于%s天/晚于%s天（0=不限）\n' "$OLDER_DAYS" "$NEWER_DAYS"
        printf '  5. 大小写不敏感    %s\n' "$([[ $CASE_INSENSITIVE == 1 ]] && echo 开 || echo 关)"
        printf '  6. 删除含符号链接  %s\n' "$([[ $INCLUDE_SYMLINKS == 1 ]] && echo 开 || echo 关)"
        printf '  7. 包含隐藏文件    %s\n' "$([[ $INCLUDE_HIDDEN == 1 ]] && echo 开 || echo 关)"
        printf '  8. 跨挂载点扫描    %s\n' "$([[ $CROSS_MOUNT == 1 ]] && echo 开 || echo 关)"
        printf '  9. 包含 VCS 目录   %s（.git/.svn/.hg）\n' "$([[ $INCLUDE_VCS == 1 ]] && echo 开 || echo 关)"
        printf ' 10. 受保护目录      %s（.ssh/.gnupg/.aws 等）\n' "$([[ $PROTECTED == 1 ]] && echo 开 || echo 关)"
        printf ' 11. 排除子串        %s（路径含此子串则跳过）\n' "${EXCLUDE_SUBSTR:-无}"
        printf ' 12. 重名自动编号    %s\n' "$([[ $AUTO_NUMBER == 1 ]] && echo 开 || echo 关)"
        printf ' 13. 隔离区容量上限  %s MB（0=不限，超限主菜单提醒）\n' "$TRASH_MAX_MB"
        echo "  0. 返回"
        read_line "请选择要修改的项 [0-13]: "
        local c=${REPLY//[[:space:]]/}
        case $c in
            0) return ;;
            1) read_line "最大深度（0=不限）: "; parse_uint "${REPLY:-0}" 0 1000; MAX_DEPTH=$PARSED ;;
            2) read_line "扩展名（空=不限）: "; EXT_FILTER=${REPLY#.} ;;
            3)
                read_line "最小大小 MB（0=不限）: "; parse_uint "${REPLY:-0}" 0 1000000; MIN_SIZE_MB=$PARSED
                read_line "最大大小 MB（0=不限）: "; parse_uint "${REPLY:-0}" 0 1000000; MAX_SIZE_MB=$PARSED ;;
            4)
                read_line "只处理早于多少天修改的（0=不限）: "; parse_uint "${REPLY:-0}" 0 36500; OLDER_DAYS=$PARSED
                read_line "只处理晚于多少天内修改的（0=不限）: "; parse_uint "${REPLY:-0}" 0 36500; NEWER_DAYS=$PARSED ;;
            5) CASE_INSENSITIVE=$((1 - CASE_INSENSITIVE)) ;;
            6) INCLUDE_SYMLINKS=$((1 - INCLUDE_SYMLINKS)) ;;
            7) INCLUDE_HIDDEN=$((1 - INCLUDE_HIDDEN)) ;;
            8) CROSS_MOUNT=$((1 - CROSS_MOUNT)) ;;
            9) INCLUDE_VCS=$((1 - INCLUDE_VCS)) ;;
            10) PROTECTED=$((1 - PROTECTED)) ;;
            11) read_line "排除子串（空=清除）: "; EXCLUDE_SUBSTR=$REPLY ;;
            12) AUTO_NUMBER=$((1 - AUTO_NUMBER)) ;;
            13) read_line "隔离区容量上限 MB（0=不限）: "; parse_uint "${REPLY:-0}" 0 1048576; TRASH_MAX_MB=$PARSED ;;
            *) echo "${RED}无效选项。${NC}" ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 功能 7：历史统计
# ------------------------------------------------------------------------------
history_menu() {
    echo
    echo "${CYAN}--- [功能 7] 历史统计 ---${NC}"
    if [[ -f $LOG_FILE ]]; then
        echo "操作日志: $(print_safe "$LOG_FILE")"
        awk -F '\t' 'NF>=2{c[$2]++} END{
            for (k in c) printf "  %s: %d 条\n", k, c[k]
        }' "$LOG_FILE" 2>/dev/null | LC_ALL=C sort
        echo "最近 10 条："
        tail -n 10 "$LOG_FILE" 2>/dev/null | while IFS= read -r line; do
            printf '  %s\n' "$(print_safe "$line")"
        done
    else
        echo "${YELLOW}尚无操作日志。${NC}"
    fi
    list_batches
    local n=${#BATCH_FILES[@]} i q=0 expired=0
    for (( i=0; i<n; i++ )); do
        [[ ${BATCH_TYPES[$i]} == quarantine ]] && q=$((q + 1))
        (( BATCH_EXPIRED[i] )) && expired=$((expired + 1))
    done
    echo "撤销中心批次: ${n} 批（其中隔离删除 ${q} 批，超保留期 ${expired} 批）"
    local base=${TRASH_BASE:-$TARGET_DIR/.file_mgr_trash}
    if [[ -d $base ]]; then
        local sz
        sz=$(du -sk -- "$base" 2>/dev/null | awk '{print $1 * 1024}')
        human_size "${sz:-0}"
        echo "当前目标隔离区占用: ${HUMAN}（$(print_safe "$base")）"
        (( TRASH_MAX_MB > 0 )) && echo "隔离区容量上限: ${TRASH_MAX_MB} MB"
    fi
}

# ------------------------------------------------------------------------------
# 隔离区单项搜索 / 恢复 / 清除
# ------------------------------------------------------------------------------
S_FILES=(); S_TARGETS=(); S_TRASHES=(); S_TIMES=()
P_FILES=(); P_ORIG=(); P_CUR=()

# 把某 journal 中已处理项移除后重写；无剩余则标记 .undone 并清理空隔离目录
journal_remove_processed() { # $1=journal 文件
    local file=$1
    journal_parse "$file" || return 1
    local -a rem_orig=() rem_cur=() rem_id=()
    local i j processed
    for (( i=0; i<${#J_ORIG[@]}; i++ )); do
        processed=0
        for (( j=0; j<${#P_FILES[@]}; j++ )); do
            if [[ ${P_FILES[$j]} == "$file" && ${P_ORIG[$j]} == "${J_ORIG[$i]}" && ${P_CUR[$j]} == "${J_CUR[$i]}" ]]; then
                processed=1; break
            fi
        done
        if (( ! processed )); then
            rem_orig+=("${J_ORIG[$i]}"); rem_cur+=("${J_CUR[$i]}"); rem_id+=("${J_ID[$i]}")
        fi
    done
    if (( ${#rem_cur[@]} == 0 )); then
        mv -n -- "$file" "$file.undone" 2>/dev/null || mv -f -- "$file" "$file.undone.$$" 2>/dev/null
        if [[ $J_TYPE == quarantine && -n $J_TRASH && -d $J_TRASH ]]; then
            find "$J_TRASH" -depth -type d -empty -delete 2>/dev/null
        fi
        return 0
    fi
    local tmp
    tmp=$(mktemp "$UNDO_DIR/.rewrite.XXXXXX" 2>/dev/null) || return 1
    chmod 600 -- "$tmp" 2>/dev/null
    {
        printf '%s\0%s\0%s\0%s\0%s\0%s\0' "FILE_MGR_JOURNAL_V2" "$J_TYPE" \
            "$J_TARGET" "$J_TRASH" "$(date '+%F %T')" ""
        for (( i=0; i<${#rem_cur[@]}; i++ )); do
            printf 'I\0%s\0%s\0%s\0C\0%s\0%s\0%s\0' \
                "${rem_orig[$i]}" "${rem_cur[$i]}" "${rem_id[$i]}" \
                "${rem_orig[$i]}" "${rem_cur[$i]}" "${rem_id[$i]}"
        done
    } > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$file" 2>/dev/null
    rm -f -- "$tmp" 2>/dev/null
    return 0
}

trash_search() {
    echo
    echo "${CYAN}--- 隔离区单项搜索 ---${NC}"
    read_line "输入原路径关键词（直接回车列出全部隔离项）: "
    local keyword=$REPLY
    list_batches
    reset_items; ITEM_MODE=delete
    S_FILES=(); S_TARGETS=(); S_TRASHES=(); S_TIMES=()
    local bi i lk=""
    (( CASE_INSENSITIVE )) && { to_lower "$keyword"; lk=$LOWER; }
    for (( bi=0; bi<${#BATCH_FILES[@]}; bi++ )); do
        [[ ${BATCH_TYPES[$bi]} == quarantine ]] || continue
        journal_parse "${BATCH_FILES[$bi]}" || continue
        for (( i=0; i<${#J_ORIG[@]}; i++ )); do
            if [[ -n $keyword ]]; then
                if (( CASE_INSENSITIVE )); then
                    to_lower "${J_ORIG[$i]}"
                    [[ $LOWER == *"$lk"* ]] || continue
                else
                    [[ ${J_ORIG[$i]} == *"$keyword"* ]] || continue
                fi
            fi
            OLD_PATHS+=("${J_CUR[$i]}"); NEW_PATHS+=("${J_ORIG[$i]}")
            FLAGS+=(0); NOTES+=("批次 ${BATCH_TIMES[$bi]}")
            type_label "${J_CUR[$i]}"; TYPES+=("$SAFE")
            IDS+=("${J_ID[$i]}")
            if stat_path "${J_CUR[$i]}"; then SIZES+=("$ST_SIZE"); else SIZES+=(0); fi
            SELECTED+=(0)
            S_FILES+=("${BATCH_FILES[$bi]}"); S_TARGETS+=("$J_TARGET")
            S_TRASHES+=("$J_TRASH"); S_TIMES+=("${BATCH_TIMES[$bi]}")
        done
    done
    local n=${#OLD_PATHS[@]}
    if (( n == 0 )); then
        echo "${YELLOW}隔离区中没有匹配项。${NC}"; return
    fi
    echo "共 ${n} 项（显示原路径）："
    echo "------------------------------------------------------------"
    local shown=0
    for (( i=0; i<n; i++ )); do
        if (( PREVIEW_MAX > 0 && shown >= PREVIEW_MAX )); then
            echo "  ... 另有 $((n - shown)) 项未显示，可缩小关键词范围"
            break
        fi
        shown=$((shown + 1))
        human_size "${SIZES[$i]}"
        printf '  %d. [%s %s] %s\n' "$((i + 1))" "${S_TIMES[$i]}" "$HUMAN" "$(print_safe "${NEW_PATHS[$i]}")"
    done
    echo "------------------------------------------------------------"
    read_line "输入要处理的编号范围（如 1,3-5；all 全选；直接回车取消）: "
    [[ -z $REPLY ]] && { echo "${YELLOW}已取消。${NC}"; return; }
    for (( i=0; i<n; i++ )); do SELECTED[$i]=1; done
    apply_selection "$REPLY" || return
    local sel=0 need_yes=0
    local saved_level=$TARGET_LEVEL saved_warn=$TARGET_WARN
    for (( i=0; i<n; i++ )); do
        if (( SELECTED[i] )); then
            sel=$((sel + 1))
            dir_level "${S_TARGETS[$i]}"
            (( TARGET_LEVEL == 2 )) && need_yes=1
        fi
    done
    TARGET_LEVEL=$saved_level; TARGET_WARN=$saved_warn
    if (( sel == 0 )); then echo "${YELLOW}未选中任何项。${NC}"; return; fi
    echo "已选中 ${sel} 项。  r=恢复到原路径  p=彻底清除  其他=取消"
    read_line "请选择操作: "
    local action=""
    case $REPLY in
        r|R) action=restore ;;
        p|P) action=purge ;;
        *) echo "${YELLOW}已取消。${NC}"; return ;;
    esac
    if [[ $action == purge ]]; then
        echo "${RED}警告：将永久清除选中的 ${sel} 个隔离文件，不可恢复！${NC}"
        read_line "确认请输入大写 YES，其他任意键取消: "
        [[ $REPLY == YES ]] || { echo "${YELLOW}已取消。${NC}"; return; }
    elif (( need_yes )); then
        read_line "含敏感目录批次，确认恢复请输入大写 YES，其他任意键取消: "
        [[ $REPLY == YES ]] || { echo "${YELLOW}已取消。${NC}"; return; }
    else
        read_line "确认恢复选中的 ${sel} 项？输入 y 继续，其他任意键取消: "
        case $REPLY in y|Y|[yY][eE][sS]) ;; *) echo "${YELLOW}已取消。${NC}"; return ;; esac
    fi

    LOG_TS=$(date '+%F %T'); EXECUTING=1
    P_FILES=(); P_ORIG=(); P_CUR=()
    local cur orig tgt canon_tgt rel_orig done_n=0 dropped=0 retained=0
    local -a affected=()
    for (( i=0; i<n; i++ )); do
        (( SELECTED[i] )) || continue
        cur=${OLD_PATHS[$i]}; orig=${NEW_PATHS[$i]}; tgt=${S_TARGETS[$i]}
        # 归属校验
        if ! path_under "$cur" "${S_TRASHES[$i]}" || ! path_under "$orig" "$tgt" || [[ $orig == "$tgt" ]]; then
            echo "${RED}跳过（路径归属异常）: $(print_safe "$cur")${NC}"
            retained=$((retained + 1)); continue
        fi
        if [[ $action == purge ]]; then
            : > "$MV_ERR_FILE"
            if safe_remove_item "$cur" "$MV_ERR_FILE"; then
                done_n=$((done_n + 1)); log_op PURGE "$cur" "$orig"
                P_FILES+=("${S_FILES[$i]}"); P_ORIG+=("$orig"); P_CUR+=("$cur")
            else
                echo "${RED}清除失败: $(print_safe "$cur")${NC}"
                retained=$((retained + 1))
            fi
            continue
        fi
        if [[ ! -e $cur && ! -L $cur ]]; then
            echo "${YELLOW}跳过（隔离文件已不存在，丢弃记录）: $(print_safe "$orig")${NC}"
            dropped=$((dropped + 1))
            P_FILES+=("${S_FILES[$i]}"); P_ORIG+=("$orig"); P_CUR+=("$cur")
            continue
        fi
        if [[ -n ${IDS[$i]} ]]; then
            path_id "$cur"
            if [[ $SAFE != "${IDS[$i]}" ]]; then
                echo "${YELLOW}跳过（文件已被替换，inode 不符）: $(print_safe "$orig")${NC}"
                retained=$((retained + 1)); continue
            fi
        fi
        if [[ -e $orig || -L $orig ]]; then
            echo "${YELLOW}跳过（原路径已被占用）: $(print_safe "$orig")${NC}"
            retained=$((retained + 1)); continue
        fi
        canon_tgt=""
        if [[ -d $tgt && ! -L $tgt ]]; then
            canon_tgt=$(cd -P -- "$tgt" 2>/dev/null && pwd -P)
        fi
        if [[ -z $canon_tgt ]]; then
            echo "${RED}跳过（目标目录已不存在或为符号链接）: $(print_safe "$tgt")${NC}"
            retained=$((retained + 1)); continue
        fi
        if [[ $tgt == / ]]; then rel_orig=${orig#/}; else rel_orig=${orig#"$tgt"/}; fi
        if ! safe_mkdir_parent "$canon_tgt" "$rel_orig"; then
            echo "${RED}跳过（还原父目录创建失败或路径含符号链接）: $(print_safe "$orig")${NC}"
            retained=$((retained + 1)); continue
        fi
        : > "$MV_ERR_FILE"
        if mv -n -- "$cur" "$orig" 2>"$MV_ERR_FILE" && \
           [[ ! -e $cur && ! -L $cur && ( -e $orig || -L $orig ) ]]; then
            done_n=$((done_n + 1)); log_op UNDO "$cur" "$orig"
            P_FILES+=("${S_FILES[$i]}"); P_ORIG+=("$orig"); P_CUR+=("$cur")
        else
            echo "${RED}恢复失败: $(print_safe "$orig")${NC}"
            [[ -s $MV_ERR_FILE ]] && printf '    原因: %s\n' "$(print_safe "$(head -n 1 "$MV_ERR_FILE")")"
            retained=$((retained + 1))
        fi
    done
    # 同步更新受影响的批次记录
    local j f seen
    for (( i=0; i<${#P_FILES[@]}; i++ )); do
        f=${P_FILES[$i]}; seen=0
        for (( j=0; j<${#affected[@]}; j++ )); do
            [[ ${affected[$j]} == "$f" ]] && { seen=1; break; }
        done
        (( seen )) || affected+=("$f")
    done
    for (( i=0; i<${#affected[@]}; i++ )); do
        journal_remove_processed "${affected[$i]}"
    done
    EXECUTING=0
    if [[ $action == purge ]]; then
        echo "${GREEN}处理完成：已彻底清除 ${done_n} 项，保留 ${retained} 项。${NC}"
    else
        echo "${GREEN}处理完成：已恢复 ${done_n} 项，丢弃 ${dropped} 项，保留 ${retained} 项。${NC}"
    fi
    log_note
}

# ------------------------------------------------------------------------------
# 重复文件查找（大小分组 -> >128KB 头尾采样哈希 -> 全量哈希）
# ------------------------------------------------------------------------------
HASH_CMD=""; HASH_OUT=""
probe_hash() {
    HASH_CMD=""
    if command -v sha256sum >/dev/null 2>&1; then HASH_CMD=sha256sum
    elif command -v shasum >/dev/null 2>&1; then HASH_CMD=shasum
    elif command -v md5sum >/dev/null 2>&1; then HASH_CMD=md5sum
    elif command -v md5 >/dev/null 2>&1; then HASH_CMD=md5
    fi
    [[ -n $HASH_CMD ]]
}
hash_stdin() {
    case $HASH_CMD in
        sha256sum|md5sum) HASH_OUT=$("$HASH_CMD" 2>/dev/null | awk '{print $1}') ;;
        shasum) HASH_OUT=$(shasum -a 256 2>/dev/null | awk '{print $1}') ;;
        md5) HASH_OUT=$(md5 -q 2>/dev/null) ;;
    esac
    [[ -n $HASH_OUT ]]
}
hash_sample() { # $1=文件：头尾各 64KB
    { head -c 65536 "$1" 2>/dev/null; tail -c 65536 "$1" 2>/dev/null; } | hash_stdin
}
hash_full() { # $1=文件
    case $HASH_CMD in
        sha256sum|md5sum) HASH_OUT=$("$HASH_CMD" -- "$1" 2>/dev/null | awk '{print $1}') ;;
        shasum) HASH_OUT=$(shasum -a 256 -- "$1" 2>/dev/null | awk '{print $1}') ;;
        md5) HASH_OUT=$(md5 -q "$1" 2>/dev/null) ;;
    esac
    [[ -n $HASH_OUT ]]
}

duplicate_menu() {
    echo
    echo "${CYAN}--- [功能 8] 重复文件查找 ---${NC}"
    target_banner
    if ! probe_hash; then
        echo "${RED}错误：未找到 sha256sum/shasum/md5sum/md5，无法计算哈希。${NC}"
        return
    fi
    read_line "最小文件大小 KB（默认 1，0 表示含小文件；零字节文件始终跳过）: "
    parse_uint "${REPLY:-1}" 1 1048576
    local min_bytes=$((PARSED * 1024))
    echo "正在扫描，请稍候..."
    build_find_globals
    local -a args=("$TARGET_DIR")
    (( ${#FIND_GLOBALS[@]} > 0 )) && args+=("${FIND_GLOBALS[@]}")
    args+=(-type f)
    run_find 1 "${args[@]}" || return
    report_scan_errors
    local -a d_paths=() d_sizes=() d_ids=() d_mtimes=()
    local file
    while IFS= read -r -d '' file; do
        is_excluded "$file" && continue
        stat_path "$file" || continue
        passes_filters "$file" || continue
        (( ST_SIZE > 0 && ST_SIZE >= min_bytes )) || continue
        d_paths+=("$file"); d_sizes+=("$ST_SIZE")
        d_ids+=("$ST_DEV:$ST_INODE"); d_mtimes+=("$ST_MTIME")
    done < "$SORTED_FILE"
    local total=${#d_paths[@]}
    echo "扫描到 ${total} 个候选文件，按大小分组中..."
    if (( total == 0 )); then echo "${YELLOW}没有候选文件。${NC}"; return; fi
    # 按大小排序索引
    local i
    : > "$SCAN_FILE"
    for (( i=0; i<total; i++ )); do
        printf '%s\t%s\n' "${d_sizes[$i]}" "$i" >> "$SCAN_FILE"
    done
    LC_ALL=C sort -n -k1,1 -k2,2n -- "$SCAN_FILE" > "$SORTED_FILE" 2>/dev/null || {
        echo "${RED}错误：排序失败。${NC}"; return; }
    local -a group_members=() sorted_idx=() sorted_sz=()
    local sz idx
    while IFS="$(printf '\t')" read -r sz idx; do
        sorted_sz+=("$sz"); sorted_idx+=("$idx")
    done < "$SORTED_FILE"
    local n=${#sorted_idx[@]} start=0 end j k a b
    while (( start < n )); do
        end=$start
        while (( end + 1 < n )) && [[ ${sorted_sz[$((end + 1))]} == "${sorted_sz[$start]}" ]]; do
            end=$((end + 1))
        done
        if (( end > start )); then
            # 同大小组：先去掉硬链接重复（同 inode 只留一个代表）
            local -a reps=()
            for (( j=start; j<=end; j++ )); do
                idx=${sorted_idx[$j]}
                local dup_id=0
                for (( k=0; k<${#reps[@]}; k++ )); do
                    [[ ${d_ids[${reps[$k]}]} == "${d_ids[$idx]}" ]] && { dup_id=1; break; }
                done
                (( dup_id )) || reps+=("$idx")
            done
            if (( ${#reps[@]} > 1 )); then
                local grp_sz=${sorted_sz[$start]}
                if (( grp_sz <= 131072 )); then
                    # 小文件（<=128KB）直接一步全量哈希，避免重复读盘
                    local -a f_hash=() fused=()
                    for (( j=0; j<${#reps[@]}; j++ )); do
                        if hash_full "${d_paths[${reps[$j]}]}"; then
                            f_hash+=("$HASH_OUT")
                        else
                            f_hash+=("ERR$j")
                        fi
                        fused+=(0)
                    done
                    for (( a=0; a<${#reps[@]}; a++ )); do
                        (( fused[a] )) && continue
                        local member_str="${reps[$a]}" cnt=1
                        fused[$a]=1
                        for (( b=a + 1; b<${#reps[@]}; b++ )); do
                            if (( ! fused[b] )) && [[ ${f_hash[$b]} == "${f_hash[$a]}" ]]; then
                                member_str="${member_str},${reps[$b]}"
                                cnt=$((cnt + 1)); fused[$b]=1
                            fi
                        done
                        (( cnt > 1 )) && group_members+=("$member_str")
                    done
                else
                    # 大文件先头尾采样哈希再全量哈希
                    local -a s_hash=() used=()
                    for (( j=0; j<${#reps[@]}; j++ )); do
                        if hash_sample "${d_paths[${reps[$j]}]}"; then
                            s_hash+=("$HASH_OUT")
                        else
                            s_hash+=("ERR$j")
                        fi
                        used+=(0)
                    done
                    for (( j=0; j<${#reps[@]}; j++ )); do
                        (( used[j] )) && continue
                        local -a same=("$j")
                        used[$j]=1
                        for (( k=j + 1; k<${#reps[@]}; k++ )); do
                            if (( ! used[k] )) && [[ ${s_hash[$k]} == "${s_hash[$j]}" ]]; then
                                same+=("$k"); used[$k]=1
                            fi
                        done
                        (( ${#same[@]} > 1 )) || continue
                        local -a f_hash=() fused=()
                        for (( k=0; k<${#same[@]}; k++ )); do
                            if hash_full "${d_paths[${reps[${same[$k]}]}]}"; then
                                f_hash+=("$HASH_OUT")
                            else
                                f_hash+=("ERR$k")
                            fi
                            fused+=(0)
                        done
                        for (( a=0; a<${#same[@]}; a++ )); do
                            (( fused[a] )) && continue
                            local member_str="${reps[${same[$a]}]}" cnt=1
                            fused[$a]=1
                            for (( b=a + 1; b<${#same[@]}; b++ )); do
                                if (( ! fused[b] )) && [[ ${f_hash[$b]} == "${f_hash[$a]}" ]]; then
                                    member_str="${member_str},${reps[${same[$b]}]}"
                                    cnt=$((cnt + 1)); fused[$b]=1
                                fi
                            done
                            (( cnt > 1 )) && group_members+=("$member_str")
                        done
                    done
                fi
            fi
        fi
        start=$((end + 1))
    done
    local gcount=${#group_members[@]}
    if (( gcount == 0 )); then
        echo "${GREEN}未发现内容重复的文件。${NC}"; return
    fi
    echo "发现 ${gcount} 组重复文件。保留策略："
    echo "  1. 保留最新  2. 保留最旧  3. 保留路径最短  4. 保留排序第一"
    read_line "请选择保留策略 [1-4，默认 1]: "
    local strategy=${REPLY:-1}
    case $strategy in 1|2|3|4) ;; *) strategy=1 ;; esac
    reset_items; ITEM_MODE=delete
    local reclaim=0 g member keeper old_ifs
    for (( g=0; g<gcount; g++ )); do
        local -a mem=()
        old_ifs=$IFS; IFS=,
        for member in ${group_members[$g]}; do mem+=("$member"); done
        IFS=$old_ifs
        keeper=${mem[0]}
        for (( j=1; j<${#mem[@]}; j++ )); do
            idx=${mem[$j]}
            case $strategy in
                1) (( d_mtimes[idx] > d_mtimes[keeper] )) && keeper=$idx ;;
                2) (( d_mtimes[idx] < d_mtimes[keeper] )) && keeper=$idx ;;
                3) (( ${#d_paths[idx]} < ${#d_paths[keeper]} )) && keeper=$idx ;;
                4) [[ ${d_paths[$idx]} < ${d_paths[$keeper]} ]] && keeper=$idx ;;
            esac
        done
        human_size "${d_sizes[$keeper]}"
        echo "组 $((g + 1))（每份 ${HUMAN}，保留：$(print_safe "${d_paths[$keeper]}")）"
        for (( j=0; j<${#mem[@]}; j++ )); do
            idx=${mem[$j]}
            [[ $idx == "$keeper" ]] && continue
            echo "    重复：$(print_safe "${d_paths[$idx]}")"
            local flag=0
            parent_writable "${d_paths[$idx]}" || flag=1
            add_item "${d_paths[$idx]}" "" "$flag" "重复组 $((g + 1))" || continue
            reclaim=$((reclaim + d_sizes[idx]))
        done
    done
    human_size "$reclaim"
    echo "可回收空间约 ${HUMAN}（隔离后需清除批次才真正释放）。"
    if (( ${#OLD_PATHS[@]} == 0 )); then return; fi
    preview_confirm 1 || return
    execute_delete DELETE
}

# ------------------------------------------------------------------------------
# 预设配置（名称/动作/目标/参数/过滤快照，NUL 分隔，10 字段一条）
# ------------------------------------------------------------------------------
PR_NAMES=(); PR_ACTIONS=(); PR_TARGETS=(); PR_A=(); PR_B=()
PR_CROSS=(); PR_CASE=(); PR_EXT=(); PR_DEPTH=(); PR_EXCLUDE=()

preset_load() {
    PR_NAMES=(); PR_ACTIONS=(); PR_TARGETS=(); PR_A=(); PR_B=()
    PR_CROSS=(); PR_CASE=(); PR_EXT=(); PR_DEPTH=(); PR_EXCLUDE=()
    [[ -e $PRESET_FILE ]] || return 0
    if [[ -L $PRESET_FILE || ! -f $PRESET_FILE ]]; then
        echo "${RED}错误：预设文件是符号链接或非常规文件，拒绝读取。${NC}"
        return 1
    fi
    if stat_path "$PRESET_FILE" && [[ $ST_UID != "$EUID_NUM" && $EUID_NUM != 0 ]]; then
        echo "${RED}错误：预设文件属主不是当前用户，拒绝读取。${NC}"
        return 1
    fi
    local -a fields=()
    local field
    while IFS= read -r -d '' field; do fields+=("$field"); done < "$PRESET_FILE"
    local n=${#fields[@]}
    if (( n % 10 != 0 )); then
        echo "${RED}错误：预设文件格式损坏（字段数不是 10 的倍数）。${NC}"
        return 1
    fi
    local i
    for (( i=0; i<n; i+=10 )); do
        case ${fields[$((i + 1))]} in
            delete|strip|replace) ;;
            *) echo "${RED}错误：预设含未知动作，已忽略该条。${NC}"; continue ;;
        esac
        PR_NAMES+=("${fields[$i]}"); PR_ACTIONS+=("${fields[$((i + 1))]}")
        PR_TARGETS+=("${fields[$((i + 2))]}"); PR_A+=("${fields[$((i + 3))]}")
        PR_B+=("${fields[$((i + 4))]}"); PR_CROSS+=("${fields[$((i + 5))]}")
        PR_CASE+=("${fields[$((i + 6))]}"); PR_EXT+=("${fields[$((i + 7))]}")
        PR_DEPTH+=("${fields[$((i + 8))]}"); PR_EXCLUDE+=("${fields[$((i + 9))]}")
    done
    return 0
}

preset_save() {
    if [[ -L $PRESET_FILE ]]; then
        echo "${RED}错误：预设文件是符号链接，拒绝写入。${NC}"; return 1
    fi
    local dir=${PRESET_FILE%/*}; [[ -z $dir ]] && dir=/
    [[ -d $dir ]] || mkdir -p -- "$dir" 2>/dev/null || return 1
    local tmp i
    tmp=$(mktemp "$dir/.file_mgr_presets.XXXXXX" 2>/dev/null) || return 1
    chmod 600 -- "$tmp" 2>/dev/null
    {
        for (( i=0; i<${#PR_NAMES[@]}; i++ )); do
            printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0' \
                "${PR_NAMES[$i]}" "${PR_ACTIONS[$i]}" "${PR_TARGETS[$i]}" \
                "${PR_A[$i]}" "${PR_B[$i]}" "${PR_CROSS[$i]}" "${PR_CASE[$i]}" \
                "${PR_EXT[$i]}" "${PR_DEPTH[$i]}" "${PR_EXCLUDE[$i]}"
        done
    } > "$tmp" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    mv -f -- "$tmp" "$PRESET_FILE" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
    return 0
}

preset_run() { # $1=index
    local i=$1
    # 保存当前过滤，运行后恢复；目标目录切换到预设目标并保留
    local s_cross=$CROSS_MOUNT s_case=$CASE_INSENSITIVE s_ext=$EXT_FILTER
    local s_depth=$MAX_DEPTH s_exclude=$EXCLUDE_SUBSTR
    if ! set_target_dir "${PR_TARGETS[$i]}"; then
        echo "${RED}预设目标目录不可用，已取消。${NC}"; return
    fi
    CROSS_MOUNT=0; [[ ${PR_CROSS[$i]} == 1 ]] && CROSS_MOUNT=1
    CASE_INSENSITIVE=0; [[ ${PR_CASE[$i]} == 1 ]] && CASE_INSENSITIVE=1
    EXT_FILTER=${PR_EXT[$i]}; EXCLUDE_SUBSTR=${PR_EXCLUDE[$i]}
    parse_uint "${PR_DEPTH[$i]}" 0 1000; MAX_DEPTH=$PARSED
    echo "运行预设「$(print_safe "${PR_NAMES[$i]}")」，目标 $(print_safe "$TARGET_DIR")"
    case ${PR_ACTIONS[$i]} in
        delete)
            ITEM_MODE=delete
            echo "正在扫描，请稍候..."
            if scan_delete "${PR_A[$i]}"; then
                if (( ${#OLD_PATHS[@]} == 0 )); then
                    echo "${YELLOW}未找到匹配文件。${NC}"
                elif preview_confirm 1; then
                    execute_delete DELETE
                fi
            fi ;;
        strip|replace)
            ITEM_MODE=rename; RULE=${PR_ACTIONS[$i]}
            RULE_A=${PR_A[$i]}; RULE_B=${PR_B[$i]}
            echo "正在扫描，请稍候..."
            if scan_rename; then
                if (( ${#OLD_PATHS[@]} == 0 )); then
                    echo "${YELLOW}未找到可重命名项。${NC}"
                elif preview_confirm 0; then
                    execute_rename
                fi
            fi ;;
    esac
    CROSS_MOUNT=$s_cross; CASE_INSENSITIVE=$s_case; EXT_FILTER=$s_ext
    MAX_DEPTH=$s_depth; EXCLUDE_SUBSTR=$s_exclude
}

preset_menu() {
    while true; do
        echo
        echo "${CYAN}--- [功能 9] 预设 ---${NC}"
        preset_load || return
        local n=${#PR_NAMES[@]} i action_cn
        if (( n == 0 )); then
            echo "尚无预设。"
        else
            for (( i=0; i<n; i++ )); do
                case ${PR_ACTIONS[$i]} in
                    delete) action_cn="删除含「${PR_A[$i]}」" ;;
                    strip) action_cn="删区间 ${PR_A[$i]}...${PR_B[$i]}" ;;
                    replace) action_cn="替换 ${PR_A[$i]} -> ${PR_B[$i]}" ;;
                esac
                printf '  %d. %s  [%s]  目标: %s\n' "$((i + 1))" \
                    "$(print_safe "${PR_NAMES[$i]}")" "$(print_safe "$action_cn")" \
                    "$(print_safe "${PR_TARGETS[$i]}")"
            done
        fi
        echo "输入编号运行预设，a=新增，x=删除，0=返回"
        read_line "请选择: "
        local choice=${REPLY//[[:space:]]/}
        case $choice in
            0|"") return ;;
            a|A)
                read_line "预设名称: "
                local name=$REPLY
                [[ -z $name ]] && { echo "${YELLOW}已取消。${NC}"; continue; }
                echo "  1. 删除含关键词  2. 重命名删区间  3. 重命名替换文本"
                read_line "请选择动作 [1-3]: "
                local action="" a="" b=""
                case ${REPLY//[[:space:]]/} in
                    1) action=delete
                       read_line "关键词: "; a=$REPLY ;;
                    2) action=strip
                       read_line "起始字符: "; a=$REPLY
                       read_line "结束字符: "; b=$REPLY ;;
                    3) action=replace
                       read_line "旧文本: "; a=$REPLY
                       read_line "新文本（可空）: "; b=$REPLY ;;
                    *) echo "${YELLOW}已取消。${NC}"; continue ;;
                esac
                if [[ -z $a ]]; then echo "${YELLOW}参数为空，已取消。${NC}"; continue; fi
                if [[ $action == strip && -z $b ]]; then echo "${YELLOW}结束字符为空，已取消。${NC}"; continue; fi
                if [[ $a == */* || $b == */* ]]; then echo "${RED}错误：参数不能包含 '/'。${NC}"; continue; fi
                PR_NAMES+=("$name"); PR_ACTIONS+=("$action")
                PR_TARGETS+=("$TARGET_DIR"); PR_A+=("$a"); PR_B+=("$b")
                PR_CROSS+=("$CROSS_MOUNT"); PR_CASE+=("$CASE_INSENSITIVE")
                PR_EXT+=("$EXT_FILTER"); PR_DEPTH+=("$MAX_DEPTH")
                PR_EXCLUDE+=("$EXCLUDE_SUBSTR")
                if preset_save; then
                    echo "${GREEN}预设已保存（目标与当前过滤设置已快照）。${NC}"
                else
                    echo "${RED}预设保存失败。${NC}"
                fi ;;
            x|X)
                read_line "输入要删除的预设编号: "
                parse_uint "$REPLY" 0 100000
                local idx=$PARSED
                if (( idx < 1 || idx > n )); then echo "${RED}无效编号。${NC}"; continue; fi
                read_line "确认删除预设「$(print_safe "${PR_NAMES[$((idx - 1))]}")」？输入 y 确认: "
                case $REPLY in y|Y) ;; *) echo "${YELLOW}已取消。${NC}"; continue ;; esac
                local -a nn=() na=() nt=() pa=() pb=() pc=() pcs=() pe=() pd=() px=()
                for (( i=0; i<n; i++ )); do
                    (( i == idx - 1 )) && continue
                    nn+=("${PR_NAMES[$i]}"); na+=("${PR_ACTIONS[$i]}"); nt+=("${PR_TARGETS[$i]}")
                    pa+=("${PR_A[$i]}"); pb+=("${PR_B[$i]}"); pc+=("${PR_CROSS[$i]}")
                    pcs+=("${PR_CASE[$i]}"); pe+=("${PR_EXT[$i]}"); pd+=("${PR_DEPTH[$i]}")
                    px+=("${PR_EXCLUDE[$i]}")
                done
                if (( ${#nn[@]} == 0 )); then
                    PR_NAMES=(); PR_ACTIONS=(); PR_TARGETS=(); PR_A=(); PR_B=()
                    PR_CROSS=(); PR_CASE=(); PR_EXT=(); PR_DEPTH=(); PR_EXCLUDE=()
                else
                    PR_NAMES=("${nn[@]}"); PR_ACTIONS=("${na[@]}"); PR_TARGETS=("${nt[@]}")
                    PR_A=("${pa[@]}"); PR_B=("${pb[@]}"); PR_CROSS=("${pc[@]}")
                    PR_CASE=("${pcs[@]}"); PR_EXT=("${pe[@]}"); PR_DEPTH=("${pd[@]}")
                    PR_EXCLUDE=("${px[@]}")
                fi
                if preset_save; then echo "${GREEN}预设已删除。${NC}"
                else echo "${RED}预设保存失败。${NC}"; fi ;;
            *)
                parse_uint "$choice" 0 100000
                local idx=$PARSED
                if (( idx < 1 || idx > n )); then echo "${RED}无效选项。${NC}"; continue; fi
                preset_run $((idx - 1))
                return ;;
        esac
    done
}

# 隔离区容量提醒（TRASH_MAX_MB>0 时在主菜单显示）
trash_capacity_warn() {
    (( TRASH_MAX_MB > 0 )) || return 0
    local base=${TRASH_BASE:-$TARGET_DIR/.file_mgr_trash}
    [[ -d $base ]] || return 0
    local kb
    kb=$(du -sk -- "$base" 2>/dev/null | awk '{print $1}')
    [[ $kb =~ ^[0-9]+$ ]] || return 0
    if (( kb > TRASH_MAX_MB * 1024 )); then
        human_size $((kb * 1024))
        echo "${YELLOW}警告：隔离区占用 ${HUMAN}，已超过上限 ${TRASH_MAX_MB} MB。最占空间的批次：${NC}"
        du -sk -- "$base"/batch_* 2>/dev/null | LC_ALL=C sort -nr | head -n 3 | \
        while IFS="$(printf '\t')" read -r bkb bpath; do
            human_size $((bkb * 1024))
            printf '    %s  %s\n' "$HUMAN" "$(print_safe "$bpath")"
        done
        echo "可在菜单 4 撤销中心清除旧批次释放空间。"
    fi
}

change_target_dir() {
    echo
    echo "${CYAN}--- [功能 3] 切换目标操作目录 ---${NC}"
    target_banner
    read_line "请输入新的目录路径（绝对/相对/~/路径，直接回车取消）: "
    [[ -z $REPLY ]] && { echo "${YELLOW}已取消切换。${NC}"; return; }
    if set_target_dir "$REPLY"; then
        echo "${GREEN}目标操作目录已切换。${NC}"
        target_banner
    fi
}

# ------------------------------------------------------------------------------
# 初始化 / 用法 / CLI / 主菜单
# ------------------------------------------------------------------------------
resolve_self() {
    local src=${BASH_SOURCE[0]:-} d target
    SELF=""; SELF_ID=""
    [[ -n $src ]] || return 0
    if [[ $src != */* ]]; then
        target=$(command -v -- "$src" 2>/dev/null) && src=$target
    fi
    # 跟随符号链接链（可移植 readlink 循环）
    local hops=0 link
    while [[ -L $src ]] && (( hops < 20 )); do
        link=$(readlink -- "$src" 2>/dev/null) || break
        case $link in
            /*) src=$link ;;
            *) src=$(dirname -- "$src")/$link ;;
        esac
        hops=$((hops + 1))
    done
    if [[ -f $src ]] && d=$(cd -P -- "$(dirname -- "$src")" 2>/dev/null && pwd -P); then
        SELF="$d/${src##*/}"
        path_id "$SELF"; SELF_ID=$SAFE
    fi
}

usage() {
    cat <<EOF
file_mgr v${VERSION} — 递归文件批量删除（隔离区/永久）与重命名工具

用法:
  file_mgr.sh [目标目录路径]              交互菜单（不带参数用当前目录）
  file_mgr.sh --check [目录]              只读预检：依赖/目标画像/状态目录
  file_mgr.sh --dry-run --delete-keyword 关键词 [--export 清单] [目录]
  file_mgr.sh --dry-run --rename-strip 起始 结束 [--export 清单] [目录]
  file_mgr.sh --dry-run --rename-replace 旧文本 新文本 [--export 清单] [目录]
  file_mgr.sh -h | --help | --version

干跑选项: --max-depth N --ext 扩展名 --exclude 子串 --case-insensitive
          --cross-mount --include-vcs --include-symlinks --auto-number
干跑退出码: 0=有匹配 2=无匹配 1=错误 64=用法错误。干跑绝不修改文件。

菜单: 1 删除(默认隔离区可恢复) 2 重命名 3 切换目录 4 撤销中心(可单项搜索恢复)
      5 清理空目录/失效链接 6 过滤设置 7 历史统计 8 重复文件 9 预设 0 退出

环境变量: FILE_MGR_LOG FILE_MGR_PREVIEW_MAX FILE_MGR_UNDO_DIR FILE_MGR_UNDO_KEEP
          FILE_MGR_TRASH_DIR FILE_MGR_TRASH_KEEP_DAYS FILE_MGR_INCLUDE_VCS
          FILE_MGR_CROSS_MOUNT FILE_MGR_CASE_INSENSITIVE FILE_MGR_INCLUDE_SYMLINKS
          FILE_MGR_AUTO_NUMBER FILE_MGR_MAX_DEPTH FILE_MGR_EXT FILE_MGR_EXCLUDE
          FILE_MGR_LARGE_COUNT FILE_MGR_TRASH_MAX_MB FILE_MGR_PRESET_FILE（布尔值只认 1）
EOF
}

run_check() { # 只读预检，返回 FAIL 数
    local fails=0
    echo "file_mgr v${VERSION} 只读预检"
    if preflight; then echo "PASS 依赖探针（find/sort/xargs NUL、mv -n、stat 格式）"
    else echo "FAIL 依赖探针"; fails=$((fails + 1)); fi
    printf 'bash 版本: %s\n' "$BASH_VERSION"
    target_banner
    if (( TARGET_LEVEL == 2 )); then echo "WARN 目标为${TARGET_WARN}，操作需输入大写 YES"
    elif (( TARGET_LEVEL == 1 )); then echo "WARN 目标为${TARGET_WARN}"
    else echo "PASS 目标目录普通"; fi
    (( CROSS_MOUNT )) && echo "WARN 已开启跨挂载点扫描" || echo "PASS 默认不跨挂载点"
    if [[ -L $UNDO_DIR ]]; then echo "FAIL 撤销目录是符号链接: $(print_safe "$UNDO_DIR")"; fails=$((fails + 1))
    elif [[ -d $UNDO_DIR ]]; then echo "PASS 撤销目录存在: $(print_safe "$UNDO_DIR")"
    else echo "WARN 撤销目录尚不存在，首次操作时创建: $(print_safe "$UNDO_DIR")"; fi
    if [[ -L $LOG_FILE ]]; then echo "FAIL 日志路径是符号链接: $(print_safe "$LOG_FILE")"; fails=$((fails + 1))
    else echo "PASS 日志路径正常: $(print_safe "$LOG_FILE")"; fi
    local base=${TRASH_BASE:-$TARGET_DIR/.file_mgr_trash}
    if [[ -L $base ]]; then echo "FAIL 隔离区根目录是符号链接: $(print_safe "$base")"; fails=$((fails + 1))
    elif [[ -w $TARGET_DIR || -n $TRASH_BASE ]]; then echo "PASS 隔离区可建: $(print_safe "$base")"
    else echo "WARN 目标目录不可写，隔离区可能建不了: $(print_safe "$base")"; fi
    [[ $EUID_NUM == 0 ]] && echo "WARN 当前以 root 运行"
    list_batches
    echo "撤销中心现有批次: ${#BATCH_FILES[@]}"
    if (( fails > 0 )); then echo "预检结果: ${fails} 项 FAIL，请先处理再操作。"
    else echo "预检结果: 无 FAIL。"; fi
    return "$fails"
}

main() {
    local target_arg="" dry_action="" dry_a="" dry_b="" export_file=""
    local -a positional=()
    while (( $# > 0 )); do
        case $1 in
            -h|--help) usage; exit 0 ;;
            --version) echo "file_mgr v${VERSION}"; exit 0 ;;
            --check) CHECK_ONLY=1; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            --delete-keyword)
                (( $# >= 2 )) || { echo "${RED}错误：--delete-keyword 需要参数。${NC}"; exit 64; }
                dry_action=delete; dry_a=$2; shift 2 ;;
            --rename-strip)
                (( $# >= 3 )) || { echo "${RED}错误：--rename-strip 需要起始与结束两个参数。${NC}"; exit 64; }
                dry_action=strip; dry_a=$2; dry_b=$3; shift 3 ;;
            --rename-replace)
                (( $# >= 3 )) || { echo "${RED}错误：--rename-replace 需要旧文本与新文本两个参数。${NC}"; exit 64; }
                dry_action=replace; dry_a=$2; dry_b=$3; shift 3 ;;
            --export)
                (( $# >= 2 )) || { echo "${RED}错误：--export 需要文件路径。${NC}"; exit 64; }
                export_file=$2; shift 2 ;;
            --max-depth)
                (( $# >= 2 )) || { echo "${RED}错误：--max-depth 需要数字。${NC}"; exit 64; }
                parse_uint "$2" 0 1000; MAX_DEPTH=$PARSED; shift 2 ;;
            --ext)
                (( $# >= 2 )) || { echo "${RED}错误：--ext 需要扩展名。${NC}"; exit 64; }
                EXT_FILTER=${2#.}; shift 2 ;;
            --exclude)
                (( $# >= 2 )) || { echo "${RED}错误：--exclude 需要子串。${NC}"; exit 64; }
                EXCLUDE_SUBSTR=$2; shift 2 ;;
            --case-insensitive) CASE_INSENSITIVE=1; shift ;;
            --cross-mount) CROSS_MOUNT=1; shift ;;
            --include-vcs) INCLUDE_VCS=1; shift ;;
            --include-symlinks) INCLUDE_SYMLINKS=1; shift ;;
            --auto-number) AUTO_NUMBER=1; shift ;;
            --) shift; while (( $# > 0 )); do positional+=("$1"); shift; done ;;
            -*)
                echo "${RED}错误：未知选项 $1（路径以 - 开头请用 -- 分隔）。${NC}"
                exit 64 ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    if (( ${#positional[@]} > 1 )); then
        echo "${RED}错误：收到多个目录参数。路径含空格请用引号包起来。${NC}"
        exit 64
    fi
    (( ${#positional[@]} == 1 )) && target_arg=${positional[0]}

    # 正确顺序：先解析 HOME_REAL 与建临时目录 -> preflight(含 probe_stat) -> resolve_self(依赖 STAT_STYLE)
    HOME_REAL=$(cd -P -- "${HOME:-/}" 2>/dev/null && pwd -P) || HOME_REAL=""
    init_temp_files
    preflight || exit 1
    resolve_self

    if [[ -n $target_arg ]]; then
        set_target_dir "$target_arg" || exit 1
    else
        set_target_dir "$(pwd)" || exit 1
    fi

    if (( CHECK_ONLY )); then
        run_check
        (( $? > 0 )) && exit 1
        exit 0
    fi

    if (( DRY_RUN )); then
        if [[ -z $dry_action ]]; then
            echo "${RED}错误：--dry-run 需要配合 --delete-keyword / --rename-strip / --rename-replace。${NC}"
            exit 64
        fi
        if [[ -z $dry_a ]]; then
            echo "${RED}错误：干跑参数不能为空。${NC}"
            exit 64
        fi
        if [[ $dry_action == strip && -z $dry_b ]]; then
            echo "${RED}错误：--rename-strip 的结束字符不能为空。${NC}"
            exit 64
        fi
        if [[ $dry_a == */* || $dry_b == */* ]]; then
            echo "${RED}错误：文件名中不可能包含 '/'。${NC}"
            exit 64
        fi
        case $dry_action in
            delete)
                ITEM_MODE=delete
                scan_delete "$dry_a" || exit 1 ;;
            strip|replace)
                ITEM_MODE=rename; RULE=$dry_action; RULE_A=$dry_a; RULE_B=$dry_b
                scan_rename || exit 1 ;;
        esac
        summary_line "干跑结果（未修改任何文件）"
        echo "------------------------------------------------------------"
        print_items "$PREVIEW_MAX"
        echo "------------------------------------------------------------"
        if [[ -n $export_file ]]; then
            export_manifest "$export_file" || exit 1
        fi
        count_runnable
        if (( ${#OLD_PATHS[@]} == 0 )); then exit 2; fi
        exit 0
    fi
    if [[ -n $dry_action || -n $export_file ]]; then
        echo "${RED}错误：干跑相关选项需要配合 --dry-run 使用。${NC}"
        exit 64
    fi

    # 交互模式：建状态、取锁、初始化日志
    ensure_undo_dir || exit 1
    acquire_lock || exit 1
    init_log

    local choice
    while true; do
        echo
        echo "============================================================"
        echo "  ${CYAN}批量文件清理与重命名工具 v${VERSION}${NC}"
        printf '  '; target_banner
        echo "============================================================"
        trash_capacity_warn
        echo "  1. 递归删除包含 [特定字符] 的文件（默认隔离区可恢复）"
        echo "  2. 递归重命名（删区间/替换/前后缀/序号等）"
        echo "  3. 切换目标操作目录"
        echo "  4. 撤销中心（恢复/清除历史批次）"
        echo "  5. 清理空目录 / 失效符号链接"
        echo "  6. 过滤设置（深度/扩展名/大小/时间/开关）"
        echo "  7. 历史统计"
        echo "  8. 重复文件查找"
        echo "  9. 预设（保存/运行常用操作）"
        echo "  0. 退出脚本"
        echo "------------------------------------------------------------"
        read_line "请选择操作 [0-9]: "
        choice=${REPLY//[[:space:]]/}
        case $choice in
            1) batch_delete_files ;;
            2) batch_rename_items ;;
            3) change_target_dir ;;
            4) undo_center ;;
            5) cleanup_menu ;;
            6) settings_menu ;;
            7) history_menu ;;
            8) duplicate_menu ;;
            9) preset_menu ;;
            0) echo "已退出。"; exit 0 ;;
            *) echo "${RED}无效选项，请输入 0-9。${NC}" ;;
        esac
    done
}

main "$@"
