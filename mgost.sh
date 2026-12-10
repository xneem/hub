#!/usr/bin/env bash
#
# GOST V3 管理脚本 V2.9
# 目标：
#   - 普通 TCP / UDP 本地端口转发
#   - Relay TCP 客户端
#   - Relay over TLS / WS / WSS 服务端
#   - Relay over TLS / WS / WSS 客户端
#   - TLS 服务端证书、CA、SNI
#   - WS/WSS Host、Path
#   - 原子生成 + GOST 原生解析 + 失败不覆盖旧配置
#   - 扫描校验 config.yaml 与 .registry.db 并导入（菜单 12，V2.6 新增；V2.7 修复手写 YAML 解析）
#   - V2.9：Relay 认证（DB 第 16/17 列）；TCP 与 UDP 可共用同一端口；重启后核对监听端口；
#           升级前用新二进制校验现有配置，重启失败自动回滚旧二进制
#   - V2.8：Relay 客户端新增「最终目标」字段（DB 第 14/15 列）；修复菜单 EOF 死循环、
#           导入/查找时任务名前缀被多剥、create_task 字段校验缺失、delete_task 非原子写等
#
# GOST 配置文件：/etc/gost/config.yaml
# 任务数据库：  /etc/gost/.registry.db
#
# registry:
# name|type|listen_port|target_host|target_port|transport|secure|sni|ws_path|ws_host|cert|key|ca|final_host|final_port|auth_user|auth_pass
#   relay_client：target_host/target_port = 远端 Relay 服务端；final_host/final_port = 最终要访问的目标。
#   relay_server：auth_user/auth_pass = 服务端要求的凭据；relay_client：连接服务端所用凭据。
#   旧版 13/15 列记录仍可读取（缺失字段视为空）。
#
set -u
set -o pipefail
umask 022

CONFIG_DIR="/etc/gost"
CONFIG_FILE="$CONFIG_DIR/config.yaml"
TMP_CONFIG="$CONFIG_DIR/config.tmp.yaml"
BACKUP_CONFIG="$CONFIG_DIR/config.yaml.bak"
DB_FILE="$CONFIG_DIR/.registry.db"
BINARY_PATH="/usr/local/bin/gost"
SYSTEMD_FILE="/etc/systemd/system/gost.service"
GITHUB_API="https://api.github.com/repos/go-gost/gost/releases/latest"

die() { echo "❌ $*" >&2; exit 1; }

# 统一确认：y / Y / yes / YES 都算确认，其余（含空、n、EOF）都算拒绝。
# 提示词不带 (y/n)，由本函数统一补上。
confirm() {
    local ans
    read -r -p "$1 (y/n): " ans || return 1
    case "${ans,,}" in y|yes) return 0;; *) return 1;; esac
}
is_yes() { case "${1,,}" in y|yes) return 0;; *) return 1;; esac; }
valid_transport() { case "$1" in tls|ws|wss) return 0;; *) return 1;; esac; }

# 并发锁：整个管理会话持锁，第二个实例直接退出，不排队等待。
# 只在 main() 里用；函数被 source 测试时不加锁。
LOCK_FILE="$CONFIG_DIR/.lock"
acquire_lock() {
    exec 9>"$LOCK_FILE" || return 1
    if ! flock -n 9; then
        echo "❌ 另一个管理脚本实例正在运行（锁：$LOCK_FILE），请稍后再试。"
        exec 9>&- 2>/dev/null || true
        return 1
    fi
}
release_lock() {
    flock -u 9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
}
need_root() { [ "${EUID:-$(id -u)}" -eq 0 ] || { echo "❌ 请使用 root 运行。"; exit 1; }; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

ensure_tools() {
    local x missing=()
    for x in curl tar awk sed grep systemctl install mktemp find ss flock sha256sum; do
        command_exists "$x" || missing+=("$x")
    done
    [ "${#missing[@]}" -eq 0 ] || {
        echo "❌ 缺少：${missing[*]}"
        echo "Debian 可执行：apt update && apt install -y curl tar gawk sed grep systemd coreutils findutils iproute2 util-linux"
        return 1
    }
}

init_dirs() {
    mkdir -p "$CONFIG_DIR"
    touch "$DB_FILE"
    chmod 700 "$CONFIG_DIR"
    chmod 600 "$DB_FILE"
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9_-]+$ ]]; }
name_exists() { awk -F'|' -v n="$1" '$1==n{f=1}END{exit !f}' "$DB_FILE"; }
# 监听协议：只有 udp 任务监听 UDP；tcp / relay_server / relay_client 都是 TCP。
# 第三个参数为协议（tcp|udp），留空表示不区分协议。
port_conflict() {
    awk -F'|' -v p="$1" -v n="${2:-}" -v pr="${3:-}" '
        { q = ($2 == "udp") ? "udp" : "tcp" }
        $3 == p && $1 != n && (pr == "" || pr == q) { f = 1 }
        END { exit !f }' "$DB_FILE"
}

# 检查系统当前是否已有指定协议的监听端口（协议留空 = TCP 或 UDP 任一）。
# ss 输出里本地地址是倒数第二列（最后一列是 Peer），取最后一个冒号后的端口，兼容 IPv4/IPv6。
port_in_use() {
    local p="$1" proto="${2:-}" flags="-lntu"
    case "$proto" in tcp) flags="-ltn";; udp) flags="-lun";; esac
    ss -H $flags 2>/dev/null |
        awk -v p="$p" '{a=$(NF-1); sub(/^.*:/,"",a); if (a==p) found=1} END{exit !found}'
}

# 第二个参数排除指定任务名；第三个参数允许当前任务继续使用原监听端口；第四个参数是协议。
port_available() {
    local p="$1" exclude_name="${2:-}" original_port="${3:-}" proto="${4:-tcp}"
    port_conflict "$p" "$exclude_name" "$proto" && return 1
    [ -n "$original_port" ] && [ "$p" = "$original_port" ] && return 0
    ! port_in_use "$p" "$proto"
}

# 从 18080 开始，寻找数据库和系统监听状态均未占用的端口（按协议判断）。
suggest_listen_port() {
    local proto="${1:-tcp}" p=18080
    while [ "$p" -le 65535 ]; do
        if port_available "$p" "" "" "$proto"; then
            printf '%s' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    return 1
}

# 交互选择本机入口端口。回车采用自动扫描结果。
# 参数：提示语、排除的任务名、原端口、协议（默认 tcp）。
# 结果保存在全局变量 SELECTED_PORT，避免命令替换导致 read 提示行为异常。
choose_listen_port() {
    local prompt="$1" suggested entered exclude_name="${2:-}" original_port="${3:-}" proto="${4:-tcp}"
    # 编辑任务时优先以该任务原端口作为默认值；新建任务才从 18080 扫描。
    if [ -n "$original_port" ] && port_available "$original_port" "$exclude_name" "$original_port" "$proto"; then
        suggested="$original_port"
    else
        suggested="$(suggest_listen_port "$proto")" || {
            echo "❌ 从 18080 到 65535 已找不到可用端口。"
            return 1
        }
    fi
    while true; do
        read -r -p "${prompt} [${suggested}]: " entered || { echo; echo "❌ 输入已结束。"; return 1; }
        entered="${entered:-$suggested}"
        if ! valid_port "$entered"; then
            echo "❌ 端口无效，必须为 1-65535 的整数。"
            continue
        fi
        if ! port_available "$entered" "$exclude_name" "$original_port" "$proto"; then
            echo "❌ ${proto^^} 端口 $entered 已被现有任务或系统监听占用，请重新输入。"
            continue
        fi
        SELECTED_PORT="$entered"
        return 0
    done
}

# 防止用户输入破坏以 | 分隔的任务数据库结构。
valid_db_value() {
    [[ "$1" != *'|'* && "$1" != *$'\n'* && "$1" != *$'\r'* ]]
}
# 批量校验：任一参数含 | 或换行就返回 1。
valid_db_values() {
    local v
    for v in "$@"; do valid_db_value "$v" || return 1; done
}
# 认证凭据：只允许这些字符，保证写进 YAML 双引号串、再被导入解析时不会走样。
valid_cred() {
    local re='^[A-Za-z0-9._~@%+=^*!-]{1,64}$'
    [[ "$1" =~ $re ]]
}
# 随机密码（24 位字母数字）。
gen_password() {
    local p
    p="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 24 || true)"
    printf '%s' "$p"
}
# 输出一行 17 列的 DB 记录；参数不足 17 个时用空字段补齐，避免手数竖线出错。
db_row() {
    local -a row=("$@")
    local IFS='|'
    while [ "${#row[@]}" -lt 17 ]; do row+=(""); done
    printf '%s\n' "${row[*]}"
}

target_addr() {
    local h="$1" p="$2"
    h="${h#[}"; h="${h%]}"
    if [[ "$h" == *:* ]]; then printf '[%s]:%s' "$h" "$p"
    else printf '%s:%s' "$h" "$p"; fi
}

# ---------------- GOST 版本 / 安装 ----------------

# Release JSON 解析助手：从 stdin 读 GitHub API 的 JSON。
# 这样 install_gost() 只调一次 API，再把同一份 JSON 分别喂给下面三个助手，
# 不再像原版那样 latest_version / download_url 各调一次。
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
    local arch="$1" j u
    j="$(cat)"
    if command_exists jq; then
        u="$(printf '%s' "$j" | jq -r --arg a "$arch" '
          .assets[] | select(.name | test("linux_" + $a + "\\.tar\\.gz$")) |
          .browser_download_url' | head -n1)"
    else
        u="$(printf '%s' "$j" | grep -oE '"browser_download_url":[[:space:]]*"[^"]+linux_[^"]+\.tar\.gz"' |
          sed -E 's/.*"browser_download_url":[[:space:]]*"([^"]+)".*/\1/' |
          grep "linux_${arch}\\.tar\\.gz" | head -n1)"
    fi
    [ -n "$u" ] && printf '%s' "$u"
}
# go-gost/gost 的 release 里有 checksums.txt（v3.3.3 已确认有）。
# 没有该资产时返回空，调用方按“无校验文件”处理，不直接失败。
release_checksum_url() {
    local j u
    j="$(cat)"
    if command_exists jq; then
        u="$(printf '%s' "$j" | jq -r '.assets[] | select(.name == "checksums.txt") | .browser_download_url' | head -n1)"
    else
        u="$(printf '%s' "$j" | grep -oE '"browser_download_url":[[:space:]]*"[^"]*checksums\.txt"' |
          sed -E 's/.*"browser_download_url":[[:space:]]*"([^"]+)".*/\1/' | head -n1)"
    fi
    [ -n "$u" ] && [ "$u" != "null" ] && printf '%s' "$u"
}
latest_version() {
    curl -fsSL --retry 3 --connect-timeout 10 "$GITHUB_API" | release_tag
}


arch_suffix() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64;;
        aarch64|arm64) echo arm64;;
        armv7|armv7l) echo armv7;;
        *) return 1;;
    esac
}

installed_version() {
    [ -x "$BINARY_PATH" ] || return 1
    "$BINARY_PATH" -V 2>&1 |
      sed -nE 's/.*gost[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
}

install_gost() {
    ensure_tools || return 1
    init_dirs
    local v a u cu d archive bin was_active=0 old_bin=""
    local rel_json
    # V2.5：只调一次 GitHub API，同一份 JSON 解析版本、下载地址和校验文件地址。
    rel_json="$(curl -fsSL --retry 3 --connect-timeout 10 "$GITHUB_API")" || { echo "❌ 无法获取 GOST 最新版本。"; return 1; }
    v="$(printf '%s' "$rel_json" | release_tag)" || { echo "❌ 无法获取 GOST 最新版本。"; return 1; }
    [ -n "$v" ] || { echo "❌ 无法获取 GOST 最新版本。"; return 1; }
    a="$(arch_suffix)" || { echo "❌ 不支持架构：$(uname -m)"; return 1; }
    u="$(printf '%s' "$rel_json" | release_asset_url "$a")" || { echo "❌ 找不到 linux_${a} 发布包。"; return 1; }
    [ -n "$u" ] || { echo "❌ 找不到 linux_${a} 发布包。"; return 1; }
    cu="$(printf '%s' "$rel_json" | release_checksum_url || true)"

    echo "⬇️ GOST $v / $a"
    d="$(mktemp -d /tmp/gost-install.XXXXXX)"
    archive="$d/gost.tar.gz"

    curl -fL --retry 3 --connect-timeout 10 "$u" -o "$archive" || {
        rm -rf "$d"; echo "❌ 下载失败。"; return 1;
    }

    # V2.5：有 checksums.txt 就校验 SHA256，不匹配直接失败，不装。
    # checksums.txt 里按原始文件名记录（如 gost_3.3.3_linux_amd64.tar.gz），
    # 所以按下载 URL 的文件名查，不按本地重命名后的 gost.tar.gz 查。
    if [ -n "$cu" ]; then
        if command_exists sha256sum; then
            local checksum_file="$d/checksums.txt" asset_name expected actual
            asset_name="${u##*/}"
            if curl -fsSL --retry 3 --connect-timeout 10 "$cu" -o "$checksum_file"; then
                expected="$(awk -v f="$asset_name" '$2==f || $2=="*"f {print $1; exit}' "$checksum_file")"
                if [ -n "$expected" ]; then
                    actual="$(sha256sum "$archive" | awk '{print $1}')"
                    if [ "$actual" != "$expected" ]; then
                        rm -rf "$d"
                        echo "❌ 下载包 SHA256 校验失败（期望 $expected，实际 $actual），已放弃安装，旧版本未动。"
                        return 1
                    fi
                    echo "✅ 下载包 SHA256 校验通过。"
                else
                    echo "⚠️ checksums.txt 中没有 $asset_name 的记录，跳过校验。"
                fi
            else
                echo "⚠️ 校验文件下载失败，跳过 SHA256 校验。"
            fi
        else
            echo "⚠️ 未找到 sha256sum，跳过校验。"
        fi
    else
        echo "⚠️ 该版本没有发布 checksums.txt，跳过 SHA256 校验。"
    fi

    mkdir -p "$d/x"
    tar -xzf "$archive" -C "$d/x" || {
        rm -rf "$d"; echo "❌ 解压失败。"; return 1;
    }
    bin="$(find "$d/x" -type f -name gost | head -n1)"
    [ -n "$bin" ] || { rm -rf "$d"; echo "❌ 未找到 gost。"; return 1; }
    # 先在不停止服务的情况下验一下新二进制能不能跑。
    "$bin" -V >/dev/null 2>&1 || { rm -rf "$d"; echo "❌ 新二进制无法运行（$bin -V 失败），已放弃安装。"; return 1; }

    # V2.9：停服务之前，先用新二进制解析现有配置；解析不了就别硬换。
    if [ -f "$CONFIG_FILE" ] && ! "$bin" -C "$CONFIG_FILE" -O yaml >/dev/null 2>&1; then
        echo "⚠️ 新版本无法解析现有配置 $CONFIG_FILE（可能是版本不兼容）。"
        confirm "仍然继续安装？（失败时会自动回滚到旧版本）" || { rm -rf "$d"; echo "已放弃安装，旧版本未动。"; return 1; }
    fi

    systemctl is-active --quiet gost.service 2>/dev/null && was_active=1
    if [ -x "$BINARY_PATH" ]; then
        old_bin="$d/gost.old"
        cp -a "$BINARY_PATH" "$old_bin" || { rm -rf "$d"; echo "❌ 备份旧二进制失败。"; return 1; }
    fi

    systemctl stop gost.service 2>/dev/null || true
    if ! install -m 0755 "$bin" "$BINARY_PATH"; then
        echo "❌ 安装新二进制失败，正在恢复旧版本..."
        [ -n "$old_bin" ] && [ -f "$old_bin" ] && install -m 0755 "$old_bin" "$BINARY_PATH"
        [ "$was_active" -eq 1 ] && systemctl start gost.service 2>/dev/null || true
        rm -rf "$d"
        return 1
    fi
    if ! "$BINARY_PATH" -V >/dev/null 2>&1; then
        echo "❌ 新二进制安装后无法运行，正在恢复旧版本..."
        [ -n "$old_bin" ] && [ -f "$old_bin" ] && install -m 0755 "$old_bin" "$BINARY_PATH"
        [ "$was_active" -eq 1 ] && systemctl start gost.service 2>/dev/null || true
        rm -rf "$d"
        return 1
    fi

    echo "✅ GOST $v 安装完成。"
    write_systemd
    if [ -f "$CONFIG_FILE" ] && ! restart_gost; then
        # V2.9：旧二进制保留到重启成功为止；新版本起不来就换回去。
        if [ -n "$old_bin" ] && [ -f "$old_bin" ]; then
            echo "❌ 新版本无法使用现有配置正常启动，正在回滚到旧二进制..."
            systemctl stop gost.service 2>/dev/null || true
            if install -m 0755 "$old_bin" "$BINARY_PATH"; then
                echo "↩️ 已恢复旧二进制：$("$BINARY_PATH" -V 2>/dev/null | head -n1)"
                if [ "$was_active" -eq 1 ]; then restart_gost || echo "⚠️ 旧版本重启也失败，请检查日志。"; fi
            else
                echo "❌ 恢复旧二进制失败！备份保留在 $old_bin"
                return 1
            fi
        fi
        rm -rf "$d"
        return 1
    fi
    rm -rf "$d"
}


update_gost() {
    local cur new
    cur="$(installed_version 2>/dev/null || true)"
    new="$(latest_version 2>/dev/null || true)"
    [ -n "$new" ] || { echo "❌ 无法获取最新版本。"; return 1; }
    echo "当前：${cur:-未安装}"
    echo "最新：$new"
    [ "$cur" = "$new" ] && { echo "✨ 已是最新。"; return 0; }
    install_gost
}

# ---------------- Systemd / 安全启动 ----------------

write_systemd() {
    cat > "$SYSTEMD_FILE" <<EOF
[Unit]
Description=GOST V3 Forwarding Service
Documentation=https://gost.run/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=$CONFIG_DIR
ExecStart=$BINARY_PATH -C $CONFIG_FILE
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
# V2.5 加固：整个文件系统只读，仅 $CONFIG_DIR 可写；/tmp 私有。
# 证书只读即可，放在 /etc/letsencrypt 等位置不受影响；若 GOST 需要
# 往别处写文件，把路径追加到 ReadWritePaths。不要再加 ProtectHome，
# 否则放在 /root 或 /home 下的证书会被挡住。
ProtectSystem=strict
ReadWritePaths=$CONFIG_DIR
PrivateTmp=true
ProtectKernelTunables=true
ProtectControlGroups=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$SYSTEMD_FILE"
    systemctl daemon-reload
    systemctl enable gost.service >/dev/null 2>&1
}

validate_config_file() {
    local f="$1"
    [ -f "$f" ] || return 1

    # GOST 根据扩展名识别配置类型，临时文件必须以 .yaml/.yml/.json 结尾。
    # 校验依赖 GOST v3 的 -C <file> -O yaml；换 GOST 大版本时先在测试机验证该命令。
    case "$f" in
        *.yaml|*.yml|*.json) ;;
        *) echo "❌ 临时配置扩展名错误：$f"; return 1;;
    esac

    "$BINARY_PATH" -C "$f" -O yaml >/dev/null 2>&1
}

# DB 里每个任务应该监听的 "协议:端口" 清单。
expected_listeners() {
    awk -F'|' 'NF > 0 && $1 != "" && $3 != "" { printf "%s:%s\n", ($2 == "udp") ? "udp" : "tcp", $3 }' "$DB_FILE"
}
# 系统当前监听的 "协议:端口" 清单。
listening_snapshot() {
    ss -H -ltn 2>/dev/null | awk '{a=$(NF-1); sub(/^.*:/,"",a); print "tcp:" a}'
    ss -H -lun 2>/dev/null | awk '{a=$(NF-1); sub(/^.*:/,"",a); print "udp:" a}'
}
# 最多等 5 秒，全部到位返回 0；否则把缺失的 "协议:端口" 逐行输出并返回 1。
check_listeners() {
    local want missing snap tries=0
    want="$(expected_listeners)"
    [ -n "$want" ] || return 0
    while :; do
        snap="$(listening_snapshot)"
        missing="$(printf '%s\n' "$want" | grep -vxFf <(printf '%s\n' "$snap") || true)"
        [ -z "$missing" ] && return 0
        tries=$((tries + 1))
        [ "$tries" -ge 10 ] && break
        sleep 0.5
    done
    printf '%s\n' "$missing"
    return 1
}

restart_gost() {
    [ -x "$BINARY_PATH" ] || { echo "❌ GOST 未安装。"; return 1; }
    [ -f "$CONFIG_FILE" ] || { echo "❌ 配置不存在。"; return 1; }

    echo "🔍 检查正式配置..."
    if ! validate_config_file "$CONFIG_FILE"; then
        echo "❌ 正式配置无法通过 GOST 原生解析。"
        "$BINARY_PATH" -C "$CONFIG_FILE" -O yaml 2>&1 || true
        return 1
    fi

    systemctl restart gost.service
    sleep 1
    if systemctl is-active --quiet gost.service; then
        # 进程在运行不代表每个任务都监听成功，逐个核对。
        local missing
        if missing="$(check_listeners)"; then
            echo "🟢 GOST Running"
            return 0
        fi
        echo "❌ GOST 进程在运行，但以下端口没有监听："
        printf '   %s\n' $missing
        journalctl -u gost.service -n 40 --no-pager
        return 1
    fi

    echo "❌ GOST 启动失败："
    journalctl -u gost.service -n 40 --no-pager
    return 1
}

# ---------------- YAML 生成 ----------------

# Properly quote a string for YAML double-quoted scalars.
yaml_q() { local v="$1"; v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; printf '"%s"' "$v"; }

generate_yaml() {
    init_dirs
    # 先以 0600 创建，避免 umask 022 下出现短暂的 0644 窗口。
    install -m 600 /dev/null "$TMP_CONFIG" || return 1
    cat > "$TMP_CONFIG" <<'EOF'
# GOST V3 configuration generated by gost.sh V2.9
# DO NOT EDIT MANUALLY.
services:
EOF

    local name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass
    local taddr
    local need_chains=0

    while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        # V2.5：数据库被手改/旧版写坏时不要静默丢任务——直接失败，
        # apply_yaml() 会回滚 DB，旧配置不受影响。
        valid_port "$port" || { echo "❌ 任务 $name 的监听端口无效：${port:-空}"; return 1; }
        case "$type" in
            tcp|udp)
                valid_port "$tport" || { echo "❌ 任务 $name 的目标端口无效：${tport:-空}"; return 1; }
                ;;
            relay_server|relay_client)
                valid_transport "$transport" || { echo "❌ 任务 $name 的传输方式无效：${transport:-空}（只允许 tls/ws/wss）"; return 1; }
                [ "$type" = "relay_client" ] && { valid_port "$tport" || { echo "❌ 任务 $name 的目标端口无效：${tport:-空}"; return 1; }; }
                if [ "$type" = "relay_client" ] && [ -n "$fhost" ]; then
                    valid_port "$fport" || { echo "❌ 任务 $name 的最终目标端口无效：${fport:-空}"; return 1; }
                fi
                ;;
            *)
                echo "❌ 任务 $name 的类型无效：$type"
                return 1
                ;;
        esac

        if [ -n "$auser$apass" ] && { [ "$type" = "relay_server" ] || [ "$type" = "relay_client" ]; }; then
            valid_cred "$auser" && valid_cred "$apass" || {
                echo "❌ 任务 $name 的认证用户名/密码不完整，或含不支持的字符。"
                return 1
            }
        fi

        case "$type" in
            tcp)
                taddr="$(target_addr "$host" "$tport")"
                cat >> "$TMP_CONFIG" <<EOF
  - name: "tcp-${name}"
    addr: ":${port}"
    handler:
      type: tcp
    listener:
      type: tcp
    forwarder:
      nodes:
        - name: "target-${name}"
          addr: $(yaml_q "$taddr")
EOF
                ;;
            udp)
                taddr="$(target_addr "$host" "$tport")"
                cat >> "$TMP_CONFIG" <<EOF
  - name: "udp-${name}"
    addr: ":${port}"
    handler:
      type: udp
    listener:
      type: udp
    forwarder:
      nodes:
        - name: "target-${name}"
          addr: $(yaml_q "$taddr")
EOF
                ;;
            relay_server)
                cat >> "$TMP_CONFIG" <<EOF
  - name: "relay-server-${name}"
    addr: ":${port}"
    handler:
      type: relay
EOF
                if [ -n "$auser" ]; then
                    cat >> "$TMP_CONFIG" <<EOF
      auth:
        username: $(yaml_q "$auser")
        password: $(yaml_q "$apass")
EOF
                fi
                cat >> "$TMP_CONFIG" <<EOF
    listener:
      type: ${transport}
EOF
                if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                    cat >> "$TMP_CONFIG" <<EOF
      metadata:
        path: $(yaml_q "${path:-/ws}")
        enableCompression: false
EOF
                    [ -n "$ws_host" ] && printf '        host: %s\n' "$(yaml_q "$ws_host")" >> "$TMP_CONFIG"
                fi

                if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                    if [ -n "$cert" ] || [ -n "$key" ] || [ -n "$ca" ]; then
                        cat >> "$TMP_CONFIG" <<EOF
      tls:
EOF
                        [ -n "$cert" ] && printf '        certFile: %s\n' "$(yaml_q "$cert")" >> "$TMP_CONFIG"
                        [ -n "$key" ]  && printf '        keyFile: %s\n' "$(yaml_q "$key")" >> "$TMP_CONFIG"
                        [ -n "$ca" ]   && printf '        caFile: %s\n' "$(yaml_q "$ca")" >> "$TMP_CONFIG"
                    fi
                fi
                ;;
            relay_client)
                cat >> "$TMP_CONFIG" <<EOF
  - name: "relay-client-${name}"
    addr: ":${port}"
    handler:
      type: tcp
      chain: "chain-${name}"
    listener:
      type: tcp
EOF
                if [ -n "$fhost" ]; then
                    taddr="$(target_addr "$fhost" "$fport")"
                    cat >> "$TMP_CONFIG" <<EOF
    forwarder:
      nodes:
        - name: "target-${name}"
          addr: $(yaml_q "$taddr")
EOF
                else
                    echo "⚠️ 任务 $name（Relay 客户端）没有最终目标，转发不可用；请用菜单 5 编辑补充。" >&2
                fi
                need_chains=1
                ;;
        esac
    done < "$DB_FILE"

    # Single chains generator (V2.4): the old version generated chains
    # twice and deleted the first copy with sed; the first copy also
    # emitted a duplicate dialer: block for WS/WSS.
    if [ "$need_chains" -eq 1 ]; then
        printf '\nchains:\n' >> "$TMP_CONFIG"

        while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass || [ -n "$name" ]; do
            [ "$type" = "relay_client" ] || continue
            taddr="$(target_addr "$host" "$tport")"

            cat >> "$TMP_CONFIG" <<EOF
  - name: "chain-${name}"
    hops:
      - name: "hop-${name}"
        nodes:
          - name: "node-${name}"
            addr: $(yaml_q "$taddr")
            connector:
              type: relay
EOF
            if [ -n "$auser" ]; then
                cat >> "$TMP_CONFIG" <<EOF
              auth:
                username: $(yaml_q "$auser")
                password: $(yaml_q "$apass")
EOF
            fi
            cat >> "$TMP_CONFIG" <<EOF
            dialer:
              type: ${transport}
EOF

            # WSS needs both tls: and metadata: under dialer.
            # Old 2nd-pass generator only wrote metadata for ws/wss,
            # silently dropping secure / SNI / CA / cert / key.
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                if [ "$transport" = "tls" ] || [ "$secure" = "true" ] || [ -n "$sni" ] || [ -n "$cert" ] || [ -n "$key" ] || [ -n "$ca" ]; then
                    cat >> "$TMP_CONFIG" <<EOF
              tls:
                secure: ${secure:-false}
EOF
                    [ -n "$sni" ] && printf '                serverName: %s\n' "$(yaml_q "$sni")" >> "$TMP_CONFIG"
                    [ -n "$cert" ] && printf '                certFile: %s\n' "$(yaml_q "$cert")" >> "$TMP_CONFIG"
                    [ -n "$key" ] && printf '                keyFile: %s\n' "$(yaml_q "$key")" >> "$TMP_CONFIG"
                    [ -n "$ca" ] && printf '                caFile: %s\n' "$(yaml_q "$ca")" >> "$TMP_CONFIG"
                fi
            fi
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                cat >> "$TMP_CONFIG" <<EOF
              metadata:
                path: $(yaml_q "${path:-/ws}")
                enableCompression: false
EOF
                [ -n "$ws_host" ] && printf '                host: %s\n' "$(yaml_q "$ws_host")" >> "$TMP_CONFIG"
            fi
        done < "$DB_FILE"
    fi

    chmod 600 "$TMP_CONFIG"
}

# DB snapshot, taken by create/edit/delete BEFORE they mutate the DB.
# apply_yaml() restores it only when the new config fails validation
# (config.yaml is untouched in that case, so DB+config stay in sync).
# It must NOT be taken inside apply_yaml(): by then the caller has
# already appended/replaced the DB, so a snapshot there is already
# the bad state. See the rollback test in the review notes.
DB_SNAPSHOT=""
snapshot_db() {
    DB_SNAPSHOT="$(mktemp "$CONFIG_DIR/registry.bak.XXXXXX")" || return 1
    cp -a "$DB_FILE" "$DB_SNAPSHOT"
}
discard_db_snapshot() {
    [ -n "$DB_SNAPSHOT" ] && rm -f "$DB_SNAPSHOT"
    DB_SNAPSHOT=""
}

apply_yaml() {
    # V2.5：快照在校验通过后也不丢弃，要留到重启成功才丢弃——
    # 重启失败回滚配置时，DB 也要一起回滚，否则下次生成又会产出
    # 同一份起不来的配置。
    generate_yaml || {
        echo "❌ 生成新配置失败，数据库和配置文件均未改动。"
        if [ -n "$DB_SNAPSHOT" ] && [ -f "$DB_SNAPSHOT" ]; then
            cp -a "$DB_SNAPSHOT" "$DB_FILE"
            chmod 600 "$DB_FILE"
        fi
        discard_db_snapshot
        rm -f "$TMP_CONFIG"
        return 1
    }

    echo "🔍 使用 GOST 原生解析器检查新配置..."
    if ! validate_config_file "$TMP_CONFIG"; then
        echo "❌ 新配置未通过 GOST 配置解析。"
        echo "---- GOST 输出 ----"
        "$BINARY_PATH" -C "$TMP_CONFIG" -O yaml 2>&1 || true
        echo "-------------------"
        if [ -n "$DB_SNAPSHOT" ] && [ -f "$DB_SNAPSHOT" ]; then
            cp -a "$DB_SNAPSHOT" "$DB_FILE"
            chmod 600 "$DB_FILE"
        fi
        discard_db_snapshot
        rm -f "$TMP_CONFIG"
        echo "↩️ 任务数据库已回滚到修改前，配置文件未被覆盖。"
        return 1
    fi

    local had_backup=0
    [ -f "$CONFIG_FILE" ] && had_backup=1
    [ -f "$CONFIG_FILE" ] && cp -a "$CONFIG_FILE" "$BACKUP_CONFIG"
    mv -f "$TMP_CONFIG" "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"

    echo "✅ 新配置已经通过 GOST 原生解析。"
    echo "✅ 已原子替换 $CONFIG_FILE"

    if [ -x "$BINARY_PATH" ]; then
        write_systemd
        if restart_gost; then
            discard_db_snapshot
            return 0
        fi
        # V2.5：重启失败 = 新配置起不来，自动回滚配置 + DB。
        echo "❌ 新配置导致 GOST 无法启动，正在回滚到旧配置..."
        if [ "$had_backup" -eq 1 ] && [ -f "$BACKUP_CONFIG" ]; then
            cp -a "$BACKUP_CONFIG" "$CONFIG_FILE"
            chmod 600 "$CONFIG_FILE"
            if [ -n "$DB_SNAPSHOT" ] && [ -f "$DB_SNAPSHOT" ]; then
                cp -a "$DB_SNAPSHOT" "$DB_FILE"
                chmod 600 "$DB_FILE"
            fi
            discard_db_snapshot
            echo "↩️ 已恢复旧配置，正在用旧配置重新启动..."
            restart_gost || true
            echo "↩️ 已回滚到修改前的配置和任务数据库（旧配置见 $BACKUP_CONFIG）。"
        else
            # 没有旧配置可回滚（通常是第一个任务）：DB 若回滚会和新配置
            # 脱节，所以两者都保留，只报错，让用户按日志修配置。
            discard_db_snapshot
            echo "⚠️ 没有旧配置可回滚，新配置和任务数据库均已保留，请按上方日志排查。"
        fi
        return 1
    fi
    discard_db_snapshot
    return 0
}


# ---------------- Registry / 任务 ----------------

list_tasks() {
    local i=1 name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass ft
    [ -s "$DB_FILE" ] || { echo "📭 没有任务。"; return 1; }

    while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        case "$type" in
            tcp) echo "$i. [TCP]       $name :$port -> $(target_addr "$host" "$tport")";;
            udp) echo "$i. [UDP]       $name :$port -> $(target_addr "$host" "$tport")";;
            relay_server) echo "$i. [Relay服务端] $name :$port -> $transport ${path:-} $([ -n "$auser" ] && echo "🔒认证" || echo "⚠️无认证")";;
            relay_client)
                ft="⚠️ 未设置最终目标"
                [ -n "$fhost" ] && ft="$(target_addr "$fhost" "$fport")"
                echo "$i. [Relay客户端] $name :$port -> $ft（经 $(target_addr "$host" "$tport") / $transport）$([ -n "$auser" ] && echo " 🔒")";;
        esac
        i=$((i+1))
    done < "$DB_FILE"
}

name_by_index() {
    local want="$1" i=1 name
    while IFS='|' read -r name _ || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        [ "$i" -eq "$want" ] && { printf '%s' "$name"; return 0; }
        i=$((i+1))
    done < "$DB_FILE"
    return 1
}

# 编辑用：回车保持当前传输方式。结果放 SELECTED_TRANSPORT，
# 不用命令替换，避免菜单被吞进变量（同 V2.4 修掉的 read_transport 问题）。
choose_transport() {
    local current="$1" x
    echo "当前传输方式：${current:-未设置}" >&2
    echo "1. TLS" >&2
    echo "2. WebSocket (WS)" >&2
    echo "3. WebSocket over TLS (WSS)" >&2
    read -r -p "选择传输方式 [保持 ${current}]: " x || return 1
    case "$x" in
        "") SELECTED_TRANSPORT="$current";;
        1) SELECTED_TRANSPORT=tls;;
        2) SELECTED_TRANSPORT=ws;;
        3) SELECTED_TRANSPORT=wss;;
        *) return 1;;
    esac
}

read_transport() {
    local x
    # FIX (V2.4, 高危): 菜单必须走 stderr。原版 echo 走 stdout，
    # 调用处 transport="$(read_transport)" 会把三行菜单也吞进
    # transport，导致数据库行变成多行、YAML 生成失败，
    # Relay 服务端/客户端根本建不出来。
    echo "1. TLS" >&2
    echo "2. WebSocket (WS)" >&2
    echo "3. WebSocket over TLS (WSS)" >&2
    read -r -p "选择传输方式: " x || return 1
    case "$x" in
        1) echo tls;;
        2) echo ws;;
        3) echo wss;;
        *) return 1;;
    esac
}

create_task() {
    init_dirs
    echo "========== 新建任务 =========="
    echo "1. TCP 本地转发"
    echo "2. UDP 本地转发"
    echo "3. Relay 服务端"
    echo "4. Relay 客户端"
    local choice name port host tport transport secure sni path ws_host cert key ca x fhost fport
    read -r -p "选择 (1-4): " choice || return 1
    case "$choice" in 1|2|3|4) ;; *) echo "❌ 无效选择。"; return 1;; esac
    read -r -p "任务名称: " name || return 1

    valid_name "$name" || { echo "❌ 名称只能使用字母、数字、_、-"; return 1; }
    valid_db_value "$name" || { echo "❌ 名称包含不允许的字符。"; return 1; }
    name_exists "$name" && { echo "❌ 名称已存在。"; return 1; }

    case "$choice" in
        1|2)
            choose_listen_port "本机监听端口" "" "" "$([ "$choice" = 2 ] && echo udp || echo tcp)" || return 1
            port="$SELECTED_PORT"
            read -r -p "目标地址: " host
            read -r -p "目标端口: " tport
            valid_port "$tport" || { echo "❌ 目标端口无效。"; return 1; }
            valid_db_value "$host" && [ -n "$host" ] || { echo "❌ 目标地址不能为空，且不能包含 | 或换行符。"; return 1; }
            snapshot_db || return 1
            if [ "$choice" = 1 ]; then
                db_row "$name" tcp "$port" "$host" "$tport" >> "$DB_FILE"
            else
                db_row "$name" udp "$port" "$host" "$tport" >> "$DB_FILE"
            fi
            ;;
        3)
            choose_listen_port "Relay 服务端本机监听端口" || return 1
            port="$SELECTED_PORT"
            transport="$(read_transport)" || { echo "❌ 选择无效。"; return 1; }

            secure="false"; sni=""; path="/ws"; ws_host=""; cert=""; key=""; ca=""
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                read -r -p "证书文件路径（留空使用 GOST 默认/全局证书）: " cert
                read -r -p "私钥文件路径（留空使用 GOST 默认/全局证书）: " key
                read -r -p "CA 文件路径（可留空）: " ca
            fi
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                read -r -p "WS Path [/ws]: " path
                [ -n "$path" ] || path="/ws"
                [[ "$path" == /* ]] || path="/$path"
                read -r -p "WS Host（可留空）: " ws_host
            fi
            valid_db_values "$path" "$ws_host" "$cert" "$key" "$ca" || { echo "❌ 证书/路径/Host 不能包含 | 或换行符。"; return 1; }
            auser=""; apass=""
            read -r -p "启用认证？不启用则任何人都能把本服务当代理 (Y/n): " x
            if [ -z "$x" ] || is_yes "$x"; then
                read -r -p "认证用户名 [gost]: " auser
                auser="${auser:-gost}"
                read -r -p "认证密码（回车自动生成）: " apass
                if [ -z "$apass" ]; then
                    apass="$(gen_password)"
                    [ -n "$apass" ] || { echo "❌ 生成随机密码失败，请手动输入。"; return 1; }
                    echo "🔑 已生成密码：$apass（请记录，Relay 客户端需要）"
                fi
                valid_cred "$auser" && valid_cred "$apass" || { echo "❌ 用户名/密码只允许字母数字及 ._~@%+=^*!-（最长 64）。"; return 1; }
            else
                echo "⚠️ 已选择不启用认证。"
            fi
            snapshot_db || return 1
            db_row "$name" relay_server "$port" "" "$port" "$transport" "$secure" "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" "" "" "$auser" "$apass" >> "$DB_FILE"
            ;;
        4)
            choose_listen_port "Relay 客户端本机监听端口" || return 1
            port="$SELECTED_PORT"
            read -r -p "远端 Relay 地址: " host
            read -r -p "远端 Relay 端口: " tport
            valid_port "$tport" || { echo "❌ 远端端口无效。"; return 1; }
            valid_db_value "$host" && [ -n "$host" ] || { echo "❌ 远端 Relay 地址不能为空，且不能包含 | 或换行符。"; return 1; }
            read -r -p "最终目标地址（经 Relay 转发到的目标）: " fhost
            read -r -p "最终目标端口: " fport
            valid_db_value "$fhost" && [ -n "$fhost" ] || { echo "❌ 最终目标地址不能为空，且不能包含 | 或换行符。"; return 1; }
            valid_port "$fport" || { echo "❌ 最终目标端口无效。"; return 1; }
            transport="$(read_transport)" || { echo "❌ 选择无效。"; return 1; }

            secure="false"; sni=""; path="/ws"; ws_host=""; cert=""; key=""; ca=""
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                read -r -p "验证服务器证书？(y/n，默认 n): " x
                is_yes "$x" && secure="true"
                read -r -p "TLS ServerName/SNI（可留空）: " sni
                read -r -p "CA 文件（可留空，用于证书锁定）: " ca
            fi
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                read -r -p "WS Path [/ws]: " path
                [ -n "$path" ] || path="/ws"
                [[ "$path" == /* ]] || path="/$path"
                read -r -p "WS Host（可留空）: " ws_host
            fi
            valid_db_values "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" || { echo "❌ SNI/证书/路径/Host 不能包含 | 或换行符。"; return 1; }
            auser=""; apass=""
            read -r -p "Relay 认证用户名（服务端未启用认证请留空）: " auser
            if [ -n "$auser" ]; then
                read -r -p "Relay 认证密码: " apass
                valid_cred "$auser" && valid_cred "$apass" || { echo "❌ 用户名/密码不能为空，且只允许字母数字及 ._~@%+=^*!-（最长 64）。"; return 1; }
            fi
            snapshot_db || return 1
            db_row "$name" relay_client "$port" "$host" "$tport" "$transport" "$secure" "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" "$fhost" "$fport" "$auser" "$apass" >> "$DB_FILE"
            ;;
        *) echo "❌ 无效选择。"; return 1;;
    esac

    apply_yaml
}


# 编辑认证信息。依赖调用方（edit_task）的 auser/apass（旧值）和 new_auser/new_apass（新值）。
# $1 = server | client。回车保持，输入 - 清除；服务端密码可输入 gen 自动生成。
prompt_auth_edit() {
    local role="$1" x p
    read -r -p "认证用户名 [${auser:-未设置}]（回车保持，输入 - 清除）: " x
    case "$x" in
        "") ;;
        -) new_auser=""; new_apass=""; return 0;;
        *) new_auser="$x";;
    esac
    [ -n "$new_auser" ] || return 0
    valid_cred "$new_auser" || { echo "❌ 用户名只允许字母数字及 ._~@%+=^*!-（最长 64）。"; return 1; }
    if [ "$role" = server ]; then
        read -r -p "认证密码（回车保持不变，输入 gen 自动生成）: " p
        [ -z "$p" ] && [ -z "$new_apass" ] && p="gen"
        if [ "$p" = gen ]; then
            p="$(gen_password)"
            [ -n "$p" ] || { echo "❌ 生成随机密码失败。"; return 1; }
            echo "🔑 新密码：$p（请同步更新所有 Relay 客户端）"
        fi
    else
        read -r -p "认证密码（回车保持不变）: " p
    fi
    [ -z "$p" ] || new_apass="$p"
    valid_cred "$new_apass" || { echo "❌ 密码未设置，或含不支持的字符。"; return 1; }
    return 0
}

edit_task() {
    list_tasks || return 0

    local n name line cur_name cur_type
    local old_name type old_port host tport transport secure sni path ws_host cert key ca fhost fport auser apass
    local new_name new_port new_host new_tport tmp x new_fhost new_fport new_auser new_apass
    local new_transport new_secure new_sni new_path new_ws_host new_cert new_key new_ca

    read -r -p "选择要编辑的任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效的任务编号。"; return 1; }

    line="$(awk -F'|' -v n="$name" '$1==n{print; exit}' "$DB_FILE")"
    [ -n "$line" ] || { echo "❌ 找不到任务记录。"; return 1; }

    IFS='|' read -r old_name type old_port host tport transport secure sni path ws_host cert key ca fhost fport auser apass <<< "$line"

    # V2.5：先把旧值都抄一份到 new_*，Relay 分支再逐项改。
    # 注意下面的重写循环必须用 cur_* 变量名，不能再复用 transport 等，
    # 否则一读行就把刚改好的新值覆盖掉（原版 edit_task 就有这个隐患，
    # 只是 TCP/UDP 的 transport 本来就是空的，才没暴露）。
    new_transport="$transport"; new_secure="$secure"; new_sni="$sni"
    new_path="$path"; new_ws_host="$ws_host"; new_cert="$cert"; new_key="$key"; new_ca="$ca"
    new_fhost="$fhost"; new_fport="$fport"; new_auser="$auser"; new_apass="$apass"

    echo
    echo "========== 编辑任务：$old_name =========="
    read -r -p "任务名称 [${old_name}]: " new_name
    new_name="${new_name:-$old_name}"
    valid_name "$new_name" || { echo "❌ 名称只能使用字母、数字、_、-"; return 1; }
    valid_db_value "$new_name" || { echo "❌ 名称包含不允许的字符。"; return 1; }
    if [ "$new_name" != "$old_name" ] && name_exists "$new_name"; then
        echo "❌ 新名称已被其他任务使用。"
        return 1
    fi

    choose_listen_port "本机监听端口" "$old_name" "$old_port" "$([ "$type" = udp ] && echo udp || echo tcp)" || return 1
    new_port="$SELECTED_PORT"

    case "$type" in
        tcp|udp)
            read -r -p "目标地址 [${host}]: " new_host
            new_host="${new_host:-$host}"
            valid_db_value "$new_host" && [ -n "$new_host" ] || {
                echo "❌ 目标地址不能为空，且不能包含 | 或换行符。"
                return 1
            }

            read -r -p "目标端口 [${tport}]: " new_tport
            new_tport="${new_tport:-$tport}"
            valid_port "$new_tport" || { echo "❌ 目标端口无效。"; return 1; }
            ;;
        relay_client)
            read -r -p "远端 Relay 地址 [${host}]: " new_host
            new_host="${new_host:-$host}"
            valid_db_value "$new_host" && [ -n "$new_host" ] || {
                echo "❌ 目标地址不能为空，且不能包含 | 或换行符。"
                return 1
            }

            read -r -p "目标端口 [${tport}]: " new_tport
            new_tport="${new_tport:-$tport}"
            valid_port "$new_tport" || { echo "❌ 目标端口无效。"; return 1; }

            read -r -p "最终目标地址 [${fhost}]: " new_fhost
            new_fhost="${new_fhost:-$fhost}"
            valid_db_value "$new_fhost" && [ -n "$new_fhost" ] || {
                echo "❌ 最终目标地址不能为空，且不能包含 | 或换行符。"
                return 1
            }
            read -r -p "最终目标端口 [${fport}]: " new_fport
            new_fport="${new_fport:-$fport}"
            valid_port "$new_fport" || { echo "❌ 最终目标端口无效。"; return 1; }

            prompt_auth_edit client || return 1

            choose_transport "$transport" || { echo "❌ 选择无效。"; return 1; }
            new_transport="$SELECTED_TRANSPORT"

            if [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "验证服务器证书？(y/n，当前 ${secure:-false}): " x
                if [ -n "$x" ]; then
                    is_yes "$x" && new_secure="true" || new_secure="false"
                fi
                read -r -p "TLS ServerName/SNI [${sni}]: " new_sni
                new_sni="${new_sni:-$sni}"
                valid_db_value "$new_sni" || { echo "❌ SNI 不能包含 | 或换行符。"; return 1; }
                read -r -p "证书文件 [${cert}]: " new_cert
                new_cert="${new_cert:-$cert}"
                valid_db_value "$new_cert" || { echo "❌ 证书路径不能包含 | 或换行符。"; return 1; }
                read -r -p "私钥文件 [${key}]: " new_key
                new_key="${new_key:-$key}"
                valid_db_value "$new_key" || { echo "❌ 私钥路径不能包含 | 或换行符。"; return 1; }
                read -r -p "CA 文件 [${ca}]: " new_ca
                new_ca="${new_ca:-$ca}"
                valid_db_value "$new_ca" || { echo "❌ CA 路径不能包含 | 或换行符。"; return 1; }
            fi
            if [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "WS Path [${path:-/ws}]: " new_path
                new_path="${new_path:-$path}"
                [ -n "$new_path" ] || new_path="/ws"
                [[ "$new_path" == /* ]] || new_path="/$new_path"
                valid_db_value "$new_path" || { echo "❌ WS Path 不能包含 | 或换行符。"; return 1; }
                read -r -p "WS Host [${ws_host}]: " new_ws_host
                new_ws_host="${new_ws_host:-$ws_host}"
                valid_db_value "$new_ws_host" || { echo "❌ WS Host 不能包含 | 或换行符。"; return 1; }
            fi
            ;;
        relay_server)
            # 服务端没有目标地址；tport 在数据库里就是监听端口的副本，跟随新端口。
            new_host="$host"
            new_tport="$new_port"

            prompt_auth_edit server || return 1

            choose_transport "$transport" || { echo "❌ 选择无效。"; return 1; }
            new_transport="$SELECTED_TRANSPORT"

            if [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "证书文件路径 [${cert}]: " new_cert
                new_cert="${new_cert:-$cert}"
                valid_db_value "$new_cert" || { echo "❌ 证书路径不能包含 | 或换行符。"; return 1; }
                read -r -p "私钥文件路径 [${key}]: " new_key
                new_key="${new_key:-$key}"
                valid_db_value "$new_key" || { echo "❌ 私钥路径不能包含 | 或换行符。"; return 1; }
                read -r -p "CA 文件路径 [${ca}]: " new_ca
                new_ca="${new_ca:-$ca}"
                valid_db_value "$new_ca" || { echo "❌ CA 路径不能包含 | 或换行符。"; return 1; }
            fi
            if [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ]; then
                read -r -p "WS Path [${path:-/ws}]: " new_path
                new_path="${new_path:-$path}"
                [ -n "$new_path" ] || new_path="/ws"
                [[ "$new_path" == /* ]] || new_path="/$new_path"
                valid_db_value "$new_path" || { echo "❌ WS Path 不能包含 | 或换行符。"; return 1; }
                read -r -p "WS Host [${ws_host}]: " new_ws_host
                new_ws_host="${new_ws_host:-$ws_host}"
                valid_db_value "$new_ws_host" || { echo "❌ WS Host 不能包含 | 或换行符。"; return 1; }
            fi
            ;;
        *)
            echo "❌ 不支持的任务类型：$type"
            return 1
            ;;
    esac

    echo
    echo "========== 修改预览 =========="
    echo "名称：$old_name -> $new_name"
    echo "本机端口：$old_port -> $new_port"
    case "$type" in
        tcp|udp|relay_client)
            echo "目标地址：$host -> $new_host"
            echo "目标端口：$tport -> $new_tport"
            ;;
        relay_server)
            echo "类型：Relay 服务端（不涉及目标地址）"
            ;;
    esac
    if [ "$type" = "relay_client" ]; then
        echo "最终目标：${fhost:-（空）}:${fport} -> ${new_fhost}:${new_fport}"
    fi
    if [ "$type" = "relay_server" ] || [ "$type" = "relay_client" ]; then
        echo "认证：${auser:-（无）} -> ${new_auser:-（无）}$([ "$apass" != "$new_apass" ] && echo "（密码已更改）")"
        if [ "$type" = "relay_server" ] && [ -z "$new_auser" ]; then
            echo "⚠️ 未启用认证：任何能连上该端口的人都可把它当代理。"
        fi
    fi
    case "$type" in
        relay_server|relay_client)
            echo "传输方式：$transport -> $new_transport"
            if [ "$type" = "relay_client" ] && { [ "$new_transport" = "tls" ] || [ "$new_transport" = "wss" ]; }; then
                echo "证书校验：${secure:-false} -> $new_secure"
                echo "SNI：${sni:-（空）} -> ${new_sni:-（空）}"
            fi
            [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ] && echo "WS Path：${path:-/ws} -> ${new_path:-/ws}"
            [ "$new_transport" = "ws" ] || [ "$new_transport" = "wss" ] && echo "WS Host：${ws_host:-（空）} -> ${new_ws_host:-（空）}"
            ;;
    esac
    confirm "确认保存并应用？" || { echo "已取消，未修改任务。"; return 0; }

    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        IFS='|' read -r cur_name cur_type _ <<< "$line"
        if [ "$cur_name" = "$old_name" ]; then
            db_row "$new_name" "$cur_type" "$new_port" "$new_host" "$new_tport" \
                "$new_transport" "$new_secure" "$new_sni" "$new_path" "$new_ws_host" \
                "$new_cert" "$new_key" "$new_ca" "$new_fhost" "$new_fport" "$new_auser" "$new_apass" >> "$tmp"
        else
            printf '%s\n' "$line" >> "$tmp"
        fi
    done < "$DB_FILE"

    chmod 600 "$tmp"
    snapshot_db || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$DB_FILE"
    apply_yaml
}


delete_task() {
    list_tasks || return 0
    local n name tmp
    read -r -p "删除任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效。"; return 1; }
    confirm "确认删除 [$name]？" || return 0
    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    awk -F'|' -v n="$name" '$1!=n{print}' "$DB_FILE" > "$tmp"
    snapshot_db || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$DB_FILE"
    apply_yaml
}


# ---------------- 节点查找 ----------------

search_nodes() {
    local keyword matched_file name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass
    local count=0

    [ -f "$CONFIG_FILE" ] || {
        echo "❌ GOST 配置文件不存在：$CONFIG_FILE"
        return 1
    }

    read -r -p "请输入查询关键字（节点名称 / IP / 域名 / 端口）: " keyword
    [ -n "$keyword" ] || {
        echo "❌ 查询关键字不能为空。"
        return 1
    }

    matched_file="$(mktemp "$CONFIG_DIR/node-search.XXXXXX")" || {
        echo "❌ 无法创建临时查找文件。"
        return 1
    }

    # FIX (V2.5) —— 入口端口查不到的根因，见函数内注释。
    # 原版只在 nodes: 下找节点 name/addr，且 in_nodes 退出条件
    # 只有行首顶格 (/^[^[:space:]#]/)，而 service 条目是缩进 2 格
    # 的 "  - name:"，所以 in_nodes 跨 service 一直为真：
    #   1) 下一个 service 的 "- name: tcp-XXX" / "addr: :18081"
    #      被误当成一个节点，flush 时写出 "tcp-XXX"（只剥 target-/node-，
    #      不剥 tcp-），随后按任务名 grep -Fx 精确匹配必然失败，
    #      于是报“配置中存在匹配节点，但任务数据库中没有对应任务记录”；
    #   2) 第一个 service 的入口端口在 nodes: 之前，根本不在
    #      节点 name/addr 里，查 18080 只会报“没有找到包含关键字的配置节点”；
    #   3) relay_server 根本没有 nodes:，永远查不到。
    # 新版按 service/chain 分组：service 名、service addr（入口端口）、
    # 其下 nodes 的 name/addr 任一命中即算该任务命中；新 service /
    # 顶格行（chains:）出现时立即结束上一组，service 名/addr 不再
    # 被误读成节点。
    awk -v query="$keyword" '
        BEGIN {
            q = tolower(query)
            svc = ""; svc_matched = 0
            node = ""; node_addr = ""
            in_nodes = 0
        }
        function trim_quotes(value) {
            sub(/^[[:space:]]*/, "", value)
            sub(/[[:space:]]*$/, "", value)
            sub(/^"/, "", value)
            sub(/"$/, "", value)
            sub(/^'\''/, "", value)
            sub(/'\''$/, "", value)
            return value
        }
        # 只剥一个前缀：任务名本身可能以 udp-/chain- 等开头，连续剥会改名。
        function strip_prefix(n) {
            if (n ~ /^tcp-/) sub(/^tcp-/, "", n)
            else if (n ~ /^udp-/) sub(/^udp-/, "", n)
            else if (n ~ /^relay-server-/) sub(/^relay-server-/, "", n)
            else if (n ~ /^relay-client-/) sub(/^relay-client-/, "", n)
            else if (n ~ /^chain-/) sub(/^chain-/, "", n)
            else if (n ~ /^target-/) sub(/^target-/, "", n)
            else if (n ~ /^node-/) sub(/^node-/, "", n)
            return n
        }
        function flush_node() {
            if (node == "") return
            if (index(tolower(node), q) > 0 ||
                index(tolower(node_addr), q) > 0) svc_matched = 1
            node = ""; node_addr = ""
        }
        function flush_service() {
            flush_node()
            if (svc != "" && svc_matched && !seen[svc]++) print svc
            svc = ""; svc_matched = 0; in_nodes = 0
        }
        /^[^[:space:]#]/ {
            flush_service()
            next
        }
        /^  - name:[[:space:]]*/ {
            flush_service()
            line = $0
            sub(/^  - name:[[:space:]]*/, "", line)
            svc = strip_prefix(trim_quotes(line))
            if (index(tolower(svc), q) > 0) svc_matched = 1
            next
        }
        !in_nodes && /^    addr:[[:space:]]*/ {
            line = $0
            sub(/^    addr:[[:space:]]*/, "", line)
            if (index(tolower(trim_quotes(line)), q) > 0) svc_matched = 1
            next
        }
        /^[[:space:]]*nodes:[[:space:]]*$/ {
            flush_node()
            in_nodes = 1
            next
        }
        in_nodes && /^[[:space:]]*-[[:space:]]+name:[[:space:]]*/ {
            flush_node()
            line = $0
            sub(/^[[:space:]]*-[[:space:]]+name:[[:space:]]*/, "", line)
            node = strip_prefix(trim_quotes(line))
            next
        }
        in_nodes && /^[[:space:]]+addr:[[:space:]]*/ {
            line = $0
            sub(/^[[:space:]]+addr:[[:space:]]*/, "", line)
            node_addr = trim_quotes(line)
            next
        }
        END {
            flush_service()
        }
    ' "$CONFIG_FILE" > "$matched_file"

    if [ ! -s "$matched_file" ]; then
        rm -f "$matched_file"
        echo "📭 没有找到包含关键字 [$keyword] 的配置节点。"
        return 0
    fi

    echo
    echo "========== 查找结果 =========="

    # 按任务数据库原有顺序输出，序号仅对本次匹配结果连续编号。
    while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca fhost fport auser apass || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        if grep -Fxq -- "$name" "$matched_file"; then
            case "$type" in
                tcp)
                    printf '%s. [TCP]       %s :%s -> %s\n' \
                        "$((count + 1))" "$name" "$port" "$(target_addr "$host" "$tport")"
                    count=$((count + 1))
                    ;;
                udp)
                    printf '%s. [UDP]       %s :%s -> %s\n' \
                        "$((count + 1))" "$name" "$port" "$(target_addr "$host" "$tport")"
                    count=$((count + 1))
                    ;;
                relay_server)
                    printf '%s. [Relay服务端] %s :%s -> %s %s\n' \
                        "$((count + 1))" "$name" "$port" "$transport" "${path:-}"
                    count=$((count + 1))
                    ;;
                relay_client)
                    printf '%s. [Relay客户端] %s :%s -> %s（经 %s / %s）\n' \
                        "$((count + 1))" "$name" "$port" \
                        "$([ -n "$fhost" ] && target_addr "$fhost" "$fport" || echo 未设置最终目标)" \
                        "$(target_addr "$host" "$tport")" "$transport"
                    count=$((count + 1))
                    ;;
            esac
        fi
    done < "$DB_FILE"

    rm -f "$matched_file"

    if [ "$count" -eq 0 ]; then
        echo "📭 配置中存在匹配节点，但任务数据库中没有对应任务记录。"
    else
        echo
        echo "共找到 $count 个匹配节点。"
    fi
}

# ---------------- 扫描校验 / 导入 ----------------
# V2.6 新增：扫描 /etc/gost/config.yaml 与 /etc/gost/.registry.db。
# 四种情况（见 scan_validate_import）：
#   1) 两者都空 -> 提示新建任务
#   2) 只有 config.yaml -> 校验、提示调整、同意后规范化并导入生成 .registry.db
#   3) 只有 .registry.db、没有 config.yaml -> 不做任何操作，反馈操作人清空
#   4) 两者都有 -> 以 config.yaml 为基准校验、调整，再导入覆盖 .registry.db（旧内容不留存）
# 原则：先扫描（只读）-> 报告 -> 确认 -> 备份 -> 操作 -> 事后自动校验。
# “调整”的实现是导入到 DB 后用现有 generate_yaml/apply_yaml 重新生成
# config.yaml，因此规范化后的格式就是本脚本生成的规范格式；手写配置里
# 的多余字段、多余节点、孤儿 chain 等在重新生成时会被丢弃，确认前会列出。

backup_file() {
    local f="$1" ts bak
    [ -f "$f" ] || return 0
    ts="$(date +%Y%m%d%H%M%S 2>/dev/null || echo unknown)"
    bak="${f}.bak.${ts}"
    cp -a "$f" "$bak" || return 1
    chmod 600 "$bak" 2>/dev/null || true
    printf '%s' "$bak"
}

# 解析 config.yaml，输出中间格式到 $2，每行：
# kind|raw_name|task|addr_raw|handler_type|handler_chain|listener_type|node_name|node_addr|node_count|path|ws_host|cert|key|ca|secure|sni|dialer_type
# kind 为 service 或 chain。V2.7：解析与缩进无关——手写 YAML 常用不缩进
# 序列（services: 后 - name: 顶格、nodes: 后 - name: 与 nodes: 同格），
# 也处理带引号/不带引号的值和带中括号的 IPv4/IPv6 地址。服务、hop、
# 节点条目按相对缩进区分（条目缩进 <= 当前服务/chain 条目缩进为新
# 条目，> 为子条目），其余字段按上下文（handler/listener/nodes/
# dialer/metadata/tls）区分。结构差异大的文件解析不到的字段会在
# 校验阶段报“缺少 …”，不会被静默编造。
parse_config_yaml() {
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
        # 只剥一个前缀：任务名本身可能以 udp-/chain- 等开头（如 tcp 任务 "udp-dns"）。
        function strip_prefix(n) {
            if (n ~ /^tcp-/) sub(/^tcp-/, "", n)
            else if (n ~ /^udp-/) sub(/^udp-/, "", n)
            else if (n ~ /^relay-server-/) sub(/^relay-server-/, "", n)
            else if (n ~ /^relay-client-/) sub(/^relay-client-/, "", n)
            else if (n ~ /^chain-/) sub(/^chain-/, "", n)
            return n
        }
        function reset_svc() {
            svc_raw = ""; svc_task = ""; svc_addr = ""
            handler_type = ""; handler_chain = ""; listener_type = ""
            node_name = ""; node_addr = ""; node_count = 0
            ws_path = ""; ws_host = ""; cert = ""; key = ""; ca = ""
            secure = ""; sni = ""; dialer_type = ""
            auth_user = ""; auth_pass = ""; in_auth = 0; in_connector = 0
            in_nodes = 0; in_handler = 0; in_listener = 0
            in_metadata = 0; in_tls = 0; in_dialer = 0
            svc_ind = -1; in_hops = 0
        }
        function reset_chain() {
            ch_raw = ""; ch_task = ""
            node_name = ""; node_addr = ""; node_count = 0
            ws_path = ""; ws_host = ""; cert = ""; key = ""; ca = ""
            secure = ""; sni = ""; dialer_type = ""
            auth_user = ""; auth_pass = ""; in_auth = 0; in_connector = 0
            in_nodes = 0; in_hops = 0; in_metadata = 0; in_tls = 0; in_dialer = 0
            ch_ind = -1
        }
        function flush_svc() {
            if (svc_raw == "") return
            print "service|" svc_raw "|" svc_task "|" svc_addr "|" handler_type "|" handler_chain "|" listener_type "|" node_name "|" node_addr "|" node_count "|" ws_path "|" ws_host "|" cert "|" key "|" ca "|" secure "|" sni "|" dialer_type "|" auth_user "|" auth_pass
            reset_svc()
        }
        function flush_chain() {
            if (ch_raw == "") return
            print "chain|" ch_raw "|" ch_task "|" "" "|" "" "|" "" "|" "" "|" node_name "|" node_addr "|" node_count "|" ws_path "|" ws_host "|" cert "|" key "|" ca "|" secure "|" sni "|" dialer_type "|" auth_user "|" auth_pass
            reset_chain()
        }
        BEGIN {
            section = ""
            reset_svc(); reset_chain()
            in_hops = 0
        }
        /^[ \t]*#/ { next }
        /^[ \t]*$/ { next }
        # 顶格行：只有非 "-" 开头的才是顶层键（services:/chains:/...）。
        # 手写 YAML 的 "- name:" 常顶格，不能当成顶层键，否则服务会被丢弃。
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
            # service / chain 条目：必须先于节点判断——下一个服务/chain
            # 条目缩进 <= 当前条目（或尚未有当前条目），即使 in_nodes
            # 仍为 1 也要先识别为新条目并 flush（flush 会清 in_nodes）。
            # 缩进更深的 "- name:" 不是新条目，会落到后面的节点/hop 判断。
            if (section == "services" && (svc_ind == -1 || ind <= svc_ind) && line ~ /^[ \t]*-[ \t]+name:/) {
                flush_svc()
                sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", line)
                svc_raw = trim(line); svc_task = strip_prefix(svc_raw)
                svc_ind = ind
                next
            }
            if (section == "chains" && (ch_ind == -1 || ind <= ch_ind) && line ~ /^[ \t]*-[ \t]+name:/) {
                flush_chain()
                sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", line)
                ch_raw = trim(line); ch_task = strip_prefix(ch_raw)
                ch_ind = ind
                next
            }
            # hop 条目：只记名，不作任务（缩进比 chain 条目深才到这里）
            if (in_hops && !in_nodes && line ~ /^[ \t]*-[ \t]+name:/) next
            # 节点条目：只保留第一个节点，其余计数。节点一定比所属
            # 服务/chain 条目缩进更深（indentless 写法也如此），
            # 下一个服务/chain 条目缩进 <= 当前条目，不会误判为节点。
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
            if (line ~ /^[ \t]*handler:[ \t]*$/) { in_handler = 1; in_listener = 0; in_dialer = 0; in_metadata = 0; in_tls = 0; in_auth = 0; in_connector = 0; next }
            if (line ~ /^[ \t]*listener:[ \t]*$/) { in_listener = 1; in_handler = 0; in_metadata = 0; in_tls = 0; in_auth = 0; in_connector = 0; next }
            if (line ~ /^[ \t]*forwarder:[ \t]*$/) { in_handler = 0; in_listener = 0; in_auth = 0; next }
            if (line ~ /^[ \t]*connector:[ \t]*$/) { in_connector = 1; in_dialer = 0; in_metadata = 0; in_tls = 0; in_auth = 0; next }
            if (line ~ /^[ \t]*dialer:[ \t]*$/) { in_dialer = 1; in_connector = 0; in_metadata = 0; in_tls = 0; in_auth = 0; next }
            if (line ~ /^[ \t]*auth:[ \t]*$/) { in_auth = 1; next }
            if (line ~ /^[ \t]*username:[ \t]*/) {
                sub(/^[ \t]*username:[ \t]*/, "", line)
                if (in_auth && (in_handler || in_connector)) auth_user = trim(line)
                next
            }
            if (line ~ /^[ \t]*password:[ \t]*/) {
                sub(/^[ \t]*password:[ \t]*/, "", line)
                if (in_auth && (in_handler || in_connector)) auth_pass = trim(line)
                next
            }
            if (line ~ /^[ \t]*metadata:[ \t]*$/) { in_metadata = 1; in_tls = 0; next }
            if (line ~ /^[ \t]*tls:[ \t]*$/) { in_tls = 1; in_metadata = 0; next }
            if (line ~ /^[ \t]*type:[ \t]*/) {
                sub(/^[ \t]*type:[ \t]*/, "", line)
                in_auth = 0
                v = tolower(trim(line))
                if (in_dialer) dialer_type = v
                else if (in_listener) listener_type = v
                else if (in_handler) handler_type = v
                next
            }
            if (line ~ /^[ \t]*addr:[ \t]*/) {
                sub(/^[ \t]*addr:[ \t]*/, "", line)
                v = trim(line)
                if (in_nodes) { if (node_count == 1) node_addr = v }
                else if (section == "services" && svc_raw != "") svc_addr = v
                next
            }
            if (line ~ /^[ \t]*chain:[ \t]*/) {
                sub(/^[ \t]*chain:[ \t]*/, "", line)
                if (in_handler) handler_chain = trim(line)
                next
            }
            if (line ~ /^[ \t]*path:[ \t]*/) {
                sub(/^[ \t]*path:[ \t]*/, "", line)
                if (in_metadata) ws_path = trim(line)
                next
            }
            if (line ~ /^[ \t]*host:[ \t]*/) {
                sub(/^[ \t]*host:[ \t]*/, "", line)
                if (in_metadata) ws_host = trim(line)
                next
            }
            if (line ~ /^[ \t]*certFile:[ \t]*/) {
                sub(/^[ \t]*certFile:[ \t]*/, "", line)
                if (in_tls) cert = trim(line)
                next
            }
            if (line ~ /^[ \t]*keyFile:[ \t]*/) {
                sub(/^[ \t]*keyFile:[ \t]*/, "", line)
                if (in_tls) key = trim(line)
                next
            }
            if (line ~ /^[ \t]*caFile:[ \t]*/) {
                sub(/^[ \t]*caFile:[ \t]*/, "", line)
                if (in_tls) ca = trim(line)
                next
            }
            if (line ~ /^[ \t]*secure:[ \t]*/) {
                sub(/^[ \t]*secure:[ \t]*/, "", line)
                if (in_tls) secure = tolower(trim(line))
                next
            }
            if (line ~ /^[ \t]*serverName:[ \t]*/) {
                sub(/^[ \t]*serverName:[ \t]*/, "", line)
                if (in_tls) sni = trim(line)
                next
            }
        }
        END { flush_svc(); flush_chain() }
    ' "$cfg" > "$out"
}

# 解析目标地址 host:port。IPv6 用 [host]:port；其余取最后一个冒号。
# 成功时输出 "host|port"，失败返回 1。
parse_target_addr() {
    local host="" port=""
    if [[ "$1" == \[*\]*:* ]]; then
        host="${1#\[}"; host="${host%%\]*}"
        port="${1##*:}"
    elif [[ "$1" == *:* ]]; then
        host="${1%:*}"; port="${1##*:}"
    else
        return 1
    fi
    [ -n "$host" ] && valid_port "$port" || return 1
    printf '%s|%s' "$host" "$port"
}

# 从解析文件生成 DB 格式的导入文件，并写问题报告。
# $1 解析文件，$2 导入输出，$3 问题文件（每行以 ❌ 或 ⚠️ 开头）。
# 全局输出：IMPORT_VALID、IMPORT_INVALID、IMPORT_WARNINGS。
build_import_tsv() {
    local parsed="$1" out="$2" issues="$3"
    local kind raw task addr_raw htype hchain ltype node_name node_addr node_count
    local path ws_host cert key ca secure sni dtype auser apass
    local svc_type target parsed_host parsed_port warn_count=0
    : > "$out"; : > "$issues"
    IMPORT_VALID=0; IMPORT_INVALID=0; IMPORT_WARNINGS=0
    declare -A seen_task=() seen_port=() chain_by_task=() chain_by_raw=() service_tasks=()
    # 先登记所有 chain，供 relay_client 查找
    while IFS='|' read -r kind raw task addr_raw htype hchain ltype node_name node_addr node_count path ws_host cert key ca secure sni dtype auser apass || [ -n "$kind" ]; do
        [ "$kind" = "chain" ] || continue
        chain_by_task["$task"]="$node_addr|$dtype|$secure|$sni|$path|$ws_host|$cert|$key|$ca|$node_name|$node_count|$auser|$apass"
        chain_by_raw["$raw"]="$task"
    done < "$parsed"
    while IFS='|' read -r kind raw task addr_raw htype hchain ltype node_name node_addr node_count path ws_host cert key ca secure sni dtype auser apass || [ -n "$kind" ]; do
        [ "$kind" = "service" ] || continue
        [ -n "$task" ] || { echo "❌ 服务 [$raw]：任务名为空，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue; }
        service_tasks["$task"]=1
        if ! valid_name "$task"; then
            echo "❌ 任务 [$task]：名称只能用字母、数字、_、-，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi
        if [ -n "${seen_task[$task]:-}" ]; then
            echo "❌ 任务 [$task]：配置中出现重复任务名，只保留第一次，跳过本次。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi
        # 推断类型
        svc_type=""
        case "$raw" in
            tcp-*) svc_type=tcp;;
            udp-*) svc_type=udp;;
            relay-server-*) svc_type=relay_server;;
            relay-client-*) svc_type=relay_client;;
        esac
        if [ -z "$svc_type" ]; then
            if [ "$htype" = "relay" ]; then svc_type=relay_server
            elif [ -n "$hchain" ]; then svc_type=relay_client
            elif [ "$htype" = "tcp" ] && [ "$ltype" = "tcp" ] && [ -n "$node_addr" ]; then svc_type=tcp
            elif [ "$htype" = "udp" ] && [ "$ltype" = "udp" ] && [ -n "$node_addr" ]; then svc_type=udp
            else
                echo "❌ 任务 [$task]：无法从 handler/listener/chain 推断类型，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
            fi
            echo "⚠️ 任务 [$task]：服务名 [$raw] 没有 tcp-/udp-/relay-server-/relay-client- 前缀，已按 handler/listener 推断为 $svc_type，重新生成后将规范为 ${svc_type}-${task}。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
        fi
        # 入口端口：取最后一个冒号后的部分；":18080"、"18080"、"0.0.0.0:18080" 都取 18080
        local listen_port="${addr_raw##*:}"
        listen_port="${listen_port//[[:space:]]/}"
        if ! valid_port "$listen_port"; then
            echo "❌ 任务 [$task]：入口地址 [$addr_raw] 无效，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi
        if [ "$addr_raw" != ":$listen_port" ]; then
            echo "⚠️ 任务 [$task]：入口地址 [$addr_raw] 不规范，将规范为 :$listen_port。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
        fi
        # V2.9：TCP 与 UDP 可共用同一端口号，按「协议:端口」判重。
        local pk="tcp:$listen_port"
        [ "$svc_type" = "udp" ] && pk="udp:$listen_port"
        if [ -n "${seen_port[$pk]:-}" ]; then
            echo "❌ 任务 [$task]：入口端口 $listen_port 与任务 [${seen_port[$pk]}] 冲突，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); continue
        fi
        seen_task["$task"]=1; seen_port["$pk"]="$task"
        case "$svc_type" in
            tcp|udp)
                if [ "${node_count:-0}" -eq 0 ] || [ -z "$node_addr" ]; then
                    echo "❌ 任务 [$task]：没有转发节点，无法确定目标地址，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                if [ "${node_count:-0}" -gt 1 ]; then
                    echo "⚠️ 任务 [$task]：有 $node_count 个转发节点，本脚本只支持 1 个，只导入第一个，其余将在重新生成时丢弃。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
                fi
                local target_out=""
                target_out="$(parse_target_addr "$node_addr")" || {
                    echo "❌ 任务 [$task]：节点地址 [$node_addr] 无效，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                }
                parsed_host="${target_out%%|*}"; parsed_port="${target_out##*|}"
                db_row "$task" "$svc_type" "$listen_port" "$parsed_host" "$parsed_port" >> "$out"
                IMPORT_VALID=$((IMPORT_VALID+1))
                ;;
            relay_server)
                if ! valid_transport "$ltype"; then
                    echo "❌ 任务 [$task]：Relay 服务端 listener 类型 [$ltype] 无效（只允许 tls/ws/wss），跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                if [ "$ltype" = "ws" ] || [ "$ltype" = "wss" ]; then
                    if [ -z "$path" ]; then path="/ws"; echo "⚠️ 任务 [$task]：WS/WSS 缺少 path，已补默认值 /ws。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1)); fi
                    if [[ "$path" != /* ]]; then path="/$path"; echo "⚠️ 任务 [$task]：WS path 将规范为 $path。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1)); fi
                else
                    path=""; ws_host=""
                fi
                if ! valid_db_value "$path" || ! valid_db_value "$ws_host" || ! valid_db_value "$cert" || ! valid_db_value "$key" || ! valid_db_value "$ca"; then
                    echo "❌ 任务 [$task]：证书/WS 字段含 | 或换行符，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                if [ -n "$auser$apass" ]; then
                    if ! valid_cred "$auser" || ! valid_cred "$apass"; then
                        echo "❌ 任务 [$task]：认证用户名/密码不完整，或含脚本不支持的字符（只允许字母数字及 ._~@%+=^*!-），跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                    fi
                else
                    echo "⚠️ 任务 [$task]：Relay 服务端没有认证，任何能连上该端口的人都可把它当代理，建议导入后用菜单 5 启用认证。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
                fi
                db_row "$task" relay_server "$listen_port" "" "$listen_port" "$ltype" false "" "$path" "$ws_host" "$cert" "$key" "$ca" "" "" "$auser" "$apass" >> "$out"
                IMPORT_VALID=$((IMPORT_VALID+1))
                ;;
            relay_client)
                local chain_info="${chain_by_task[$task]:-}"
                if [ -z "$chain_info" ] && [ -n "$hchain" ]; then
                    local ct="${chain_by_raw[$hchain]:-}"
                    [ -n "$ct" ] && chain_info="${chain_by_task[$ct]:-}"
                fi
                if [ -z "$chain_info" ]; then
                    echo "❌ 任务 [$task]：Relay 客户端找不到对应的 chain（handler.chain=${hchain:-空}），无法确定远端地址，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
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
                local c_node_name="${rest%%|*}"; rest="${rest#*|}"
                local c_node_count="${rest%%|*}"; rest="${rest#*|}"
                local c_auser="${rest%%|*}"; rest="${rest#*|}"
                local c_apass="${rest%%|*}"
                if ! valid_transport "$c_dtype"; then
                    echo "❌ 任务 [$task]：chain 的 dialer 类型 [$c_dtype] 无效（只允许 tls/ws/wss），跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                if [ "${c_node_count:-0}" -eq 0 ] || [ -z "$c_addr" ]; then
                    echo "❌ 任务 [$task]：chain 中没有节点地址，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                local target_out=""
                target_out="$(parse_target_addr "$c_addr")" || {
                    echo "❌ 任务 [$task]：chain 节点地址 [$c_addr] 无效，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                }
                parsed_host="${target_out%%|*}"; parsed_port="${target_out##*|}"
                # V2.8：最终目标取自 relay 客户端服务自己的 forwarder 节点（node_addr/node_count）。
                local f_host="" f_port="" f_out=""
                if [ "${node_count:-0}" -ge 1 ] && [ -n "$node_addr" ]; then
                    if f_out="$(parse_target_addr "$node_addr")"; then
                        f_host="${f_out%%|*}"; f_port="${f_out##*|}"
                        if [ "${node_count:-0}" -gt 1 ]; then
                            echo "⚠️ 任务 [$task]：forwarder 有 $node_count 个节点，只导入第一个。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
                        fi
                    else
                        echo "⚠️ 任务 [$task]：最终目标地址 [$node_addr] 无效，已置空，导入后请用菜单 5 补充。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
                    fi
                else
                    echo "⚠️ 任务 [$task]：Relay 客户端配置里没有最终目标（forwarder），导入后请用菜单 5 补充，否则转发不可用。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
                fi
                [ "$c_secure" = "true" ] || c_secure="false"
                if [ "$c_dtype" = "ws" ] || [ "$c_dtype" = "wss" ]; then
                    if [ -z "$c_path" ]; then c_path="/ws"; echo "⚠️ 任务 [$task]：chain 缺少 WS path，已补默认值 /ws。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1)); fi
                    if [[ "$c_path" != /* ]]; then c_path="/$c_path"; echo "⚠️ 任务 [$task]：chain 的 WS path 将规范为 $c_path。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1)); fi
                fi
                if ! valid_db_value "$f_host" || ! valid_db_value "$parsed_host" || ! valid_db_value "$c_sni" || ! valid_db_value "$c_path" || ! valid_db_value "$c_wshost" || ! valid_db_value "$c_cert" || ! valid_db_value "$c_key" || ! valid_db_value "$c_ca"; then
                    echo "❌ 任务 [$task]：chain 字段含 | 或换行符，跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                if [ -n "$c_auser$c_apass" ] && { ! valid_cred "$c_auser" || ! valid_cred "$c_apass"; }; then
                    echo "❌ 任务 [$task]：chain 的认证用户名/密码不完整，或含脚本不支持的字符（只允许字母数字及 ._~@%+=^*!-），跳过。" >> "$issues"; IMPORT_INVALID=$((IMPORT_INVALID+1)); unset "seen_task[$task]"; unset "seen_port[$pk]"; continue
                fi
                db_row "$task" relay_client "$listen_port" "$parsed_host" "$parsed_port" "$c_dtype" "$c_secure" "$c_sni" "$c_path" "$c_wshost" "$c_cert" "$c_key" "$c_ca" "$f_host" "$f_port" "$c_auser" "$c_apass" >> "$out"
                IMPORT_VALID=$((IMPORT_VALID+1))
                ;;
        esac
    done < "$parsed"
    # 孤儿 chain：没有对应服务的 chain，重新生成时会被丢弃，只警告
    while IFS='|' read -r kind raw task addr_raw htype hchain ltype node_name node_addr node_count path ws_host cert key ca secure sni dtype auser apass || [ -n "$kind" ]; do
        [ "$kind" = "chain" ] || continue
        if [ -z "${service_tasks[$task]:-}" ]; then
            echo "⚠️ 孤儿 chain [$raw]：没有对应的 Relay 客户端服务，重新生成时将被丢弃。" >> "$issues"; IMPORT_WARNINGS=$((IMPORT_WARNINGS+1))
        fi
    done < "$parsed"
    return 0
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

    # 情况 3：只有 .registry.db，没有 config.yaml —— 不做任何操作
    if [ "$config_exists" -eq 0 ] && [ "$db_count" -gt 0 ]; then
        echo "⚠️ 只有任务数据库、没有配置文件，按规则不执行任何操作。"
        echo "   数据库中有 $db_count 条任务，但没有 config.yaml 可作校验基准，"
        echo "   直接从数据库生成配置可能与实际运行状态不一致。"
        echo "   请先清空任务数据库再新建任务："
        echo "   1) 确认这些任务确实不需要后，以 root 执行：rm -f $DB_FILE"
        echo "   2) 再用菜单 4 新建任务（会重新生成 config.yaml）。"
        echo "   如需保留这些任务，请先手动恢复一份 config.yaml 再回来扫描。"
        list_tasks || true
        return 0
    fi

    # 以下 config.yaml 存在（情况 2：DB 空；情况 4：DB 非空）
    local workdir parsed_file import_file issues_file
    workdir="$(mktemp -d /tmp/gost-scan.XXXXXX)" || return 1
    parsed_file="$workdir/parsed.tsv"
    import_file="$workdir/import.db"
    issues_file="$workdir/issues.txt"

    # 先做 GOST 原生校验：通不过说明 YAML 本身有问题，自动调整也不安全，直接停
    if [ -x "$BINARY_PATH" ]; then
        echo "🔍 正在用 GOST 原生解析器校验 config.yaml..."
        if ! validate_config_file "$CONFIG_FILE"; then
            echo "❌ config.yaml 未通过 GOST 原生解析，无法安全导入，已停止，未做任何修改。"
            "$BINARY_PATH" -C "$CONFIG_FILE" -O yaml 2>&1 || true
            rm -rf "$workdir"
            return 1
        fi
        echo "✅ config.yaml 通过 GOST 原生解析。"
    else
        echo "⚠️ GOST 未安装，跳过原生校验，仅按文本解析；导入后仍会用 GOST 校验新配置。"
    fi

    parse_config_yaml "$CONFIG_FILE" "$parsed_file"
    local parsed_services=0
    parsed_services="$(awk -F'|' '$1=="service" {c++} END{print c+0}' "$parsed_file")"
    # 兜底：如果直接解析到 0 个服务，但 GOST 原生校验已通过，说明文件
    # 结构超出了文本解析器的范围（例如流式写法、4 格以上缩进等），
    # 再用 GOST 自己的 -O yaml 规范化输出解析一次。规范化输出是
    # GOST 吐出的标准结构，解析器一定能读；如果它也解析不到，仍按
    # 0 服务处理，不会编造任务。
    if [ "$parsed_services" -eq 0 ] && [ -x "$BINARY_PATH" ]; then
        echo "⚠️ 直接解析到 0 个服务，尝试用 GOST 规范化输出（-O yaml）再解析一次..."
        if "$BINARY_PATH" -C "$CONFIG_FILE" -O yaml > "$workdir/canonical.yaml" 2>/dev/null && [ -s "$workdir/canonical.yaml" ]; then
            parse_config_yaml "$workdir/canonical.yaml" "$parsed_file"
            parsed_services="$(awk -F'|' '$1=="service" {c++} END{print c+0}' "$parsed_file")"
            if [ "$parsed_services" -gt 0 ]; then
                echo "✅ 用 GOST 规范化输出解析到 $parsed_services 个服务，将按此导入（原文件结构不规范，导入后将按脚本规范格式重新生成）。"
            fi
        fi
    fi
    if [ "$parsed_services" -eq 0 ]; then
        echo "📭 config.yaml 中没有可解析的服务，没有可导入的内容，未做任何修改。"
        rm -rf "$workdir"
        if [ "$db_count" -eq 0 ]; then
            if confirm "现在新建任务？"; then create_task; fi
        fi
        return 0
    fi

    build_import_tsv "$parsed_file" "$import_file" "$issues_file"
    local valid="$IMPORT_VALID" invalid="$IMPORT_INVALID" warnings="$IMPORT_WARNINGS"

    echo
    echo "========== 扫描结果 =========="
    echo "配置中解析到服务：$parsed_services 个"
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
    echo "   导入后将按本脚本的规范格式重新生成 config.yaml；"
    echo "   配置中多余的字段、多余节点、孤儿 chain 等将被丢弃。"
    if [ "$valid" -eq 0 ]; then
        echo "❌ 没有可导入的任务，未做任何修改。"
        rm -rf "$workdir"
        return 1
    fi

    if ! confirm "确认按上述结果调整配置并导入任务数据库？"; then
        echo "已取消，未做任何修改。"
        rm -rf "$workdir"
        return 0
    fi

    # 确认后才备份，再操作
    local bak_cfg="" bak_db=""
    bak_cfg="$(backup_file "$CONFIG_FILE")" || { echo "❌ 备份配置文件失败，已停止。"; rm -rf "$workdir"; return 1; }
    if [ "$db_count" -gt 0 ]; then
        bak_db="$(backup_file "$DB_FILE")" || { echo "❌ 备份任务数据库失败，已停止。"; rm -rf "$workdir"; return 1; }
    fi
    echo "💾 已备份："
    [ -n "$bak_cfg" ] && echo "   配置：$bak_cfg"
    [ -n "$bak_db" ] && echo "   数据库：$bak_db"

    snapshot_db || { echo "❌ 快照任务数据库失败，已停止。"; rm -rf "$workdir"; return 1; }
    cp -a "$import_file" "$DB_FILE"
    chmod 600 "$DB_FILE"

    if ! apply_yaml; then
        echo "❌ 导入后校验/启动失败，已按 apply_yaml 的回滚恢复旧配置和旧数据库。"
        echo "   手动备份仍在：$bak_cfg${bak_db:+，$bak_db}"
        rm -rf "$workdir"
        return 1
    fi
    rm -rf "$workdir"

    # 事后自动校验
    echo
    echo "========== 导入后校验 =========="
    local after_count=0
    if [ -s "$DB_FILE" ]; then
        after_count="$(awk -F'|' 'NF>0 && $1!="" {c++} END{print c+0}' "$DB_FILE")"
    fi
    if [ "$after_count" -ne "$valid" ]; then
        echo "❌ 导入后数据库条数 ($after_count) 与预期 ($valid) 不一致，请检查备份并手动恢复。"
        return 1
    fi
    if ! validate_config_file "$CONFIG_FILE"; then
        echo "❌ 导入后 config.yaml 未通过 GOST 原生解析，请用备份手动恢复。"
        return 1
    fi
    if systemctl is-active --quiet gost.service 2>/dev/null; then
        echo "✅ 导入后校验通过：数据库 $after_count 条，配置通过 GOST 解析，GOST 🟢 Running"
    else
        echo "✅ 导入后校验通过：数据库 $after_count 条，配置通过 GOST 解析，GOST 服务未运行（请用菜单 7 重启查看日志）"
    fi
    list_tasks || true
    return 0
}

show_status() {
    echo "========== GOST V2.9 =========="
    echo "版本：$(installed_version 2>/dev/null || echo 未安装)"
    if systemctl is-active --quiet gost.service 2>/dev/null; then
        echo "服务：🟢 Running"
    else
        echo "服务：🔴 Stopped/Failed"
    fi
    echo "配置：$CONFIG_FILE"
    echo
    list_tasks || true
}

show_config() {
    # 认证密码不在终端明文显示（避免被录屏/日志带走）。
    [ -f "$CONFIG_FILE" ] && sed -E 's/^([[:space:]]*password:).*/\1 "******"/' "$CONFIG_FILE" || echo "❌ 配置不存在。"
}
show_logs() { journalctl -u gost.service -n 80 --no-pager; }

uninstall_gost() {
    confirm "彻底删除 GOST、配置和任务？" || return 0
    systemctl stop gost.service 2>/dev/null || true
    systemctl disable gost.service 2>/dev/null || true
    rm -f "$SYSTEMD_FILE" "$BINARY_PATH"
    systemctl daemon-reload
    rm -rf "$CONFIG_DIR"
    echo "✅ 已卸载。"
}

menu() {
    while true; do
        echo
        echo "================================================"
        echo "        GOST V3 管理脚本 V2.9"
        echo "================================================"
        echo "1. 安装 / 重装 GOST"
        echo "2. 检测并升级 GOST"
        echo "3. 卸载 GOST"
        echo "4. 新建 TCP/UDP/Relay 任务"
        echo "5. 编辑已有转发任务"
        echo "6. 删除任务"
        echo "7. 重启 GOST"
        echo "8. 查看状态"
        echo "9. 查看 YAML"
        echo "10. 查找配置节点"
        echo "11. 查看日志"
        echo "12. 扫描校验并导入配置"
        echo "0. 退出"
        echo "================================================"
        local x
        read -r -p "请选择: " x || { echo; exit 0; }
        case "$x" in
            1) install_gost;;
            2) update_gost;;
            3) uninstall_gost;;
            4) create_task;;
            5) edit_task;;
            6) delete_task;;
            7) restart_gost;;
            8) show_status;;
            9) show_config;;
            10) search_nodes;;
            11) show_logs;;
            12) scan_validate_import;;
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
    trap release_lock EXIT
    menu
}
main "$@"
