#!/usr/bin/env bash
#
# GOST V3 管理脚本 V2.4
# 目标：
#   - 普通 TCP / UDP 本地端口转发
#   - Relay TCP 客户端
#   - Relay over TLS / WS / WSS 服务端
#   - Relay over TLS / WS / WSS 客户端
#   - TLS 服务端证书、CA、SNI
#   - WS/WSS Host、Path
#   - 原子生成 + GOST 原生解析 + 失败不覆盖旧配置
#
# GOST 配置文件：/etc/gost/config.yaml
# 任务数据库：  /etc/gost/.registry.db
#
# registry:
# name|type|listen_port|target_host|target_port|transport|secure|sni|ws_path|ws_host|cert|key|ca
#
set -u
umask 022

CONFIG_DIR="/etc/gost"
CONFIG_FILE="$CONFIG_DIR/config.yaml"
TMP_CONFIG="$CONFIG_DIR/config.tmp.yaml"
BACKUP_CONFIG="$CONFIG_DIR/config.yaml.bak"
DB_FILE="$CONFIG_DIR/.registry.db"
BINARY_PATH="/usr/local/bin/gost"
SYSTEMD_FILE="/etc/systemd/system/gost.service"
GITHUB_API="https://api.github.com/repos/go-gost/gost/releases/latest"

die() { echo "❌ $*"; return 1; }
need_root() { [ "${EUID:-$(id -u)}" -eq 0 ] || { echo "❌ 请使用 root 运行。"; exit 1; }; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

ensure_tools() {
    local x missing=()
    for x in curl tar awk sed grep systemctl install mktemp find ss; do
        command_exists "$x" || missing+=("$x")
    done
    [ "${#missing[@]}" -eq 0 ] || {
        echo "❌ 缺少：${missing[*]}"
        echo "Debian 可执行：apt update && apt install -y curl tar awk sed grep systemd coreutils findutils iproute2"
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
port_conflict() { awk -F'|' -v p="$1" -v n="${2:-}" '$3==p&&$1!=n{f=1}END{exit !f}' "$DB_FILE"; }

# 检查系统当前是否已有 TCP/UDP 监听端口。
# ss 输出的本地地址位于第 5 列；取最后一个冒号后的端口，兼容 IPv4/IPv6。
port_in_use() {
    local p="$1"
    ss -H -lntu 2>/dev/null |
        awk -v p="$p" '{a=$5; sub(/^.*:/,"",a); if (a==p) found=1} END{exit !found}'
}

# 第二个参数排除指定任务名；第三个参数允许当前任务继续使用原监听端口。
port_available() {
    local p="$1" exclude_name="${2:-}" original_port="${3:-}"
    port_conflict "$p" "$exclude_name" && return 1
    [ -n "$original_port" ] && [ "$p" = "$original_port" ] && return 0
    ! port_in_use "$p"
}

# 从 18080 开始，寻找数据库和系统监听状态均未占用的端口。
suggest_listen_port() {
    local p=18080
    while [ "$p" -le 65535 ]; do
        if port_available "$p"; then
            printf '%s' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    return 1
}

# 交互选择本机入口端口。回车采用自动扫描结果。
# 结果保存在全局变量 SELECTED_PORT，避免命令替换导致 read 提示行为异常。
choose_listen_port() {
    local prompt="$1" suggested entered exclude_name="${2:-}" original_port="${3:-}"
    # 编辑任务时优先以该任务原端口作为默认值；新建任务才从 18080 扫描。
    if [ -n "$original_port" ] && port_available "$original_port" "$exclude_name" "$original_port"; then
        suggested="$original_port"
    else
        suggested="$(suggest_listen_port)" || {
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
        if ! port_available "$entered" "$exclude_name" "$original_port"; then
            echo "❌ 端口 $entered 已被现有任务或系统监听占用，请重新输入。"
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

target_addr() {
    local h="$1" p="$2"
    h="${h#[}"; h="${h%]}"
    if [[ "$h" == *:* ]]; then printf '[%s]:%s' "$h" "$p"
    else printf '%s:%s' "$h" "$p"; fi
}

# ---------------- GOST 版本 / 安装 ----------------

latest_version() {
    local j tag
    j="$(curl -fsSL --retry 3 --connect-timeout 10 "$GITHUB_API")" || return 1
    if command_exists jq; then
        tag="$(printf '%s' "$j" | jq -r '.tag_name // empty')"
    else
        tag="$(printf '%s' "$j" | grep -m1 '"tag_name":' |
            sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
    fi
    [ -n "$tag" ] && printf '%s' "${tag#v}"
}

arch_suffix() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64;;
        aarch64|arm64) echo arm64;;
        armv7|armv7l) echo armv7;;
        *) return 1;;
    esac
}

download_url() {
    local arch="$1" j u
    j="$(curl -fsSL --retry 3 --connect-timeout 10 "$GITHUB_API")" || return 1
    if command_exists jq; then
        u="$(printf '%s' "$j" | jq -r --arg a "$arch" '
          .assets[] | select(.name | test("linux_" + $a + "\\.tar\\.gz$")) |
          .browser_download_url' | head -n1)"
    else
        u="$(printf '%s' "$j" | grep -oE '"browser_download_url":[[:space:]]*"[^"]+linux_[^"]+\.tar\.gz"' |
          sed -E 's/.*"browser_download_url":[[:space:]]*"([^"]+)".*/\1/' |
          grep "linux_${arch}\.tar\.gz" | head -n1)"
    fi
    [ -n "$u" ] && printf '%s' "$u"
}

installed_version() {
    [ -x "$BINARY_PATH" ] || return 1
    "$BINARY_PATH" -V 2>&1 |
      sed -nE 's/.*gost[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
}

install_gost() {
    ensure_tools || return 1
    init_dirs
    local v a u d archive bin
    v="$(latest_version)" || { echo "❌ 无法获取 GOST 最新版本。"; return 1; }
    a="$(arch_suffix)" || { echo "❌ 不支持架构：$(uname -m)"; return 1; }
    u="$(download_url "$a")" || { echo "❌ 找不到 linux_${a} 发布包。"; return 1; }

    echo "⬇️ GOST $v / $a"
    d="$(mktemp -d /tmp/gost-v21.XXXXXX)"
    archive="$d/gost.tar.gz"

    curl -fL --retry 3 --connect-timeout 10 "$u" -o "$archive" || {
        rm -rf "$d"; echo "❌ 下载失败。"; return 1;
    }
    mkdir -p "$d/x"
    tar -xzf "$archive" -C "$d/x" || {
        rm -rf "$d"; echo "❌ 解压失败。"; return 1;
    }
    bin="$(find "$d/x" -type f -name gost | head -n1)"
    [ -n "$bin" ] || { rm -rf "$d"; echo "❌ 未找到 gost。"; return 1; }

    systemctl stop gost.service 2>/dev/null || true
    install -m 0755 "$bin" "$BINARY_PATH"
    rm -rf "$d"

    echo "✅ GOST $v 安装完成。"
    write_systemd
    [ -f "$CONFIG_FILE" ] && restart_gost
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
    case "$f" in
        *.yaml|*.yml|*.json) ;;
        *) echo "❌ 临时配置扩展名错误：$f"; return 1;;
    esac

    "$BINARY_PATH" -C "$f" -O yaml >/dev/null 2>&1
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
        echo "🟢 GOST Running"
        return 0
    fi

    echo "❌ GOST 启动失败："
    journalctl -u gost.service -n 40 --no-pager
    return 1
}

# ---------------- YAML 生成 ----------------

yaml_q() { printf '"%s"' "$1"; }

generate_yaml() {
    init_dirs
    cat > "$TMP_CONFIG" <<'EOF'
# GOST V3 configuration generated by gost-v3-manager V2.4
# DO NOT EDIT MANUALLY.
services:
EOF

    local name type port host tport transport secure sni path ws_host cert key ca
    local taddr
    local need_chains=0

    while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca; do
        [ -n "$name" ] || continue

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
          addr: "${taddr}"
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
          addr: "${taddr}"
EOF
                ;;
            relay_server)
                cat >> "$TMP_CONFIG" <<EOF
  - name: "relay-server-${name}"
    addr: ":${port}"
    handler:
      type: relay
    listener:
      type: ${transport}
EOF
                if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                    cat >> "$TMP_CONFIG" <<EOF
      metadata:
        path: "${path:-/ws}"
        enableCompression: false
EOF
                    [ -n "$ws_host" ] && cat >> "$TMP_CONFIG" <<EOF
        host: "${ws_host}"
EOF
                fi

                if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                    if [ -n "$cert" ] || [ -n "$key" ] || [ -n "$ca" ]; then
                        cat >> "$TMP_CONFIG" <<EOF
      tls:
EOF
                        [ -n "$cert" ] && printf '        certFile: "%s"\n' "$cert" >> "$TMP_CONFIG"
                        [ -n "$key" ]  && printf '        keyFile: "%s"\n' "$key" >> "$TMP_CONFIG"
                        [ -n "$ca" ]   && printf '        caFile: "%s"\n' "$ca" >> "$TMP_CONFIG"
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
                need_chains=1
                ;;
        esac
    done < "$DB_FILE"

    # WS/WSS 的 path/host 属于 dialer.metadata；TLS/WSS 的证书参数属于 dialer.tls。
    if [ "$need_chains" -eq 1 ]; then
        printf '\nchains:\n' >> "$TMP_CONFIG"

        while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca; do
            [ "$type" = "relay_client" ] || continue
            taddr="$(target_addr "$host" "$tport")"

            cat >> "$TMP_CONFIG" <<EOF
  - name: "chain-${name}"
    hops:
      - name: "hop-${name}"
        nodes:
          - name: "node-${name}"
            addr: "${taddr}"
            connector:
              type: relay
            dialer:
              type: ${transport}
EOF

            # tls 与 wss 都需要 tls 块（secure / SNI / 证书）
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                cat >> "$TMP_CONFIG" <<EOF
              tls:
                secure: ${secure:-false}
EOF
                [ -n "$sni" ] && printf '                serverName: "%s"\n' "$sni" >> "$TMP_CONFIG"
                [ -n "$cert" ] && printf '                certFile: "%s"\n' "$cert" >> "$TMP_CONFIG"
                [ -n "$key" ] && printf '                keyFile: "%s"\n' "$key" >> "$TMP_CONFIG"
                [ -n "$ca" ] && printf '                caFile: "%s"\n' "$ca" >> "$TMP_CONFIG"
            fi

            # ws 与 wss 需要 metadata（path / host）
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                cat >> "$TMP_CONFIG" <<EOF
              metadata:
                path: "${path:-/ws}"
                enableCompression: false
EOF
                [ -n "$ws_host" ] && printf '                host: "%s"\n' "$ws_host" >> "$TMP_CONFIG"
            fi
        done < "$DB_FILE"
    fi

    chmod 600 "$TMP_CONFIG"
}

apply_yaml() {
    generate_yaml

    echo "🔍 使用 GOST 原生解析器检查新配置..."
    if ! validate_config_file "$TMP_CONFIG"; then
        echo "❌ 新配置未通过 GOST 配置解析。"
        echo "---- GOST 输出 ----"
        "$BINARY_PATH" -C "$TMP_CONFIG" -O yaml 2>&1 || true
        echo "-------------------"
        rm -f "$TMP_CONFIG"
        return 2
    fi

    [ -f "$CONFIG_FILE" ] && cp -a "$CONFIG_FILE" "$BACKUP_CONFIG"
    mv -f "$TMP_CONFIG" "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"

    echo "✅ 新配置已经通过 GOST 原生解析。"
    echo "✅ 已原子替换 $CONFIG_FILE"

    if [ -x "$BINARY_PATH" ]; then
        write_systemd
        restart_gost
    fi
}

# ---------------- Registry / 任务 ----------------

DB_BAK="$DB_FILE.bak"

# 修改任务数据库前先备份；新配置未通过 GOST 解析（apply_yaml 返回 2）时恢复，
# 避免数据库与正在运行的 config.yaml 不一致。
db_backup() { cp -p "$DB_FILE" "$DB_BAK" 2>/dev/null; chmod 600 "$DB_BAK" 2>/dev/null; }
apply_or_rollback() {
    local rc
    apply_yaml
    rc=$?
    if [ "$rc" -eq 2 ] && [ -f "$DB_BAK" ]; then
        cp -f "$DB_BAK" "$DB_FILE" && chmod 600 "$DB_FILE"
        echo "↩️ 已回滚任务数据库，本次修改未生效。"
    fi
    return "$rc"
}

list_tasks() {
    local i=1 name type port host tport transport secure sni path ws_host cert key ca
    [ -s "$DB_FILE" ] || { echo "📭 没有任务。"; return 1; }

    while IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca; do
        [ -n "$name" ] || continue
        case "$type" in
            tcp) echo "$i. [TCP]       $name :$port -> $(target_addr "$host" "$tport")";;
            udp) echo "$i. [UDP]       $name :$port -> $(target_addr "$host" "$tport")";;
            relay_server) echo "$i. [Relay服务端] $name :$port -> $transport ${path:-}";;
            relay_client) echo "$i. [Relay客户端] $name :$port -> $(target_addr "$host" "$tport") / $transport";;
        esac
        i=$((i+1))
    done < "$DB_FILE"
}

name_by_index() {
    local want="$1" i=1 name
    while IFS='|' read -r name _; do
        [ -n "$name" ] || continue
        [ "$i" -eq "$want" ] && { printf '%s' "$name"; return 0; }
        i=$((i+1))
    done < "$DB_FILE"
    return 1
}

read_transport() {
    local x
    echo "1. TLS"
    echo "2. WebSocket (WS)"
    echo "3. WebSocket over TLS (WSS)"
    read -r -p "选择传输方式: " x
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
    local choice name port host tport transport secure sni path ws_host cert key ca
    read -r -p "选择 (1-4): " choice
    read -r -p "任务名称: " name

    valid_name "$name" || { echo "❌ 名称只能使用字母、数字、_、-"; return 1; }
    valid_db_value "$name" || { echo "❌ 名称包含不允许的字符。"; return 1; }
    name_exists "$name" && { echo "❌ 名称已存在。"; return 1; }

    db_backup
    case "$choice" in
        1|2)
            choose_listen_port "本机监听端口" || return 1
            port="$SELECTED_PORT"
            read -r -p "目标地址: " host
            [ -n "$host" ] && valid_db_value "$host" || { echo "❌ 目标地址不能为空，且不能包含 | 或换行符。"; return 1; }
            read -r -p "目标端口: " tport
            valid_port "$tport" || { echo "❌ 目标端口无效。"; return 1; }
            if [ "$choice" = 1 ]; then
                printf '%s|tcp|%s|%s|%s||||||||\n' "$name" "$port" "$host" "$tport" >> "$DB_FILE"
            else
                printf '%s|udp|%s|%s|%s||||||||\n' "$name" "$port" "$host" "$tport" >> "$DB_FILE"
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
            printf '%s|relay_server|%s||%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$name" "$port" "$port" "$transport" "$secure" "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" >> "$DB_FILE"
            ;;
        4)
            choose_listen_port "Relay 客户端本机监听端口" || return 1
            port="$SELECTED_PORT"
            read -r -p "远端 Relay 地址: " host
            [ -n "$host" ] && valid_db_value "$host" || { echo "❌ 远端地址不能为空，且不能包含 | 或换行符。"; return 1; }
            read -r -p "远端 Relay 端口: " tport
            valid_port "$tport" || { echo "❌ 远端端口无效。"; return 1; }
            transport="$(read_transport)" || { echo "❌ 选择无效。"; return 1; }

            secure="false"; sni=""; path="/ws"; ws_host=""; cert=""; key=""; ca=""
            if [ "$transport" = "tls" ] || [ "$transport" = "wss" ]; then
                read -r -p "验证服务器证书？(y/n，默认 n): " x
                [ "$x" = "y" ] && secure="true"
                read -r -p "TLS ServerName/SNI（可留空）: " sni
                read -r -p "CA 文件（可留空，用于证书锁定）: " ca
            fi
            if [ "$transport" = "ws" ] || [ "$transport" = "wss" ]; then
                read -r -p "WS Path [/ws]: " path
                [ -n "$path" ] || path="/ws"
                [[ "$path" == /* ]] || path="/$path"
                read -r -p "WS Host（可留空）: " ws_host
            fi
            printf '%s|relay_client|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$name" "$port" "$host" "$tport" "$transport" "$secure" "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" >> "$DB_FILE"
            ;;
        *) echo "❌ 无效选择。"; return 1;;
    esac

    apply_or_rollback
}


edit_task() {
    list_tasks || return 0

    local n name line
    local old_name type old_port host tport transport secure sni path ws_host cert key ca
    local new_name new_port new_host new_tport tmp x

    read -r -p "选择要编辑的任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效的任务编号。"; return 1; }

    line="$(awk -F'|' -v n="$name" '$1==n{print; exit}' "$DB_FILE")"
    [ -n "$line" ] || { echo "❌ 找不到任务记录。"; return 1; }

    IFS='|' read -r old_name type old_port host tport transport secure sni path ws_host cert key ca <<< "$line"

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

    choose_listen_port "本机监听端口" "$old_name" "$old_port" || return 1
    new_port="$SELECTED_PORT"

    case "$type" in
        tcp|udp|relay_client)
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
        relay_server)
            new_host="$host"
            new_tport="$tport"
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
    read -r -p "确认保存并应用？(y/n): " x
    [ "$x" = y ] || { echo "已取消，未修改任务。"; return 0; }

    db_backup
    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        IFS='|' read -r name type port host tport transport secure sni path ws_host cert key ca <<< "$line"
        if [ "$name" = "$old_name" ]; then
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$new_name" "$type" "$new_port" "$new_host" "$new_tport" \
                "$transport" "$secure" "$sni" "$path" "$ws_host" "$cert" "$key" "$ca" >> "$tmp"
        else
            printf '%s\n' "$line" >> "$tmp"
        fi
    done < "$DB_FILE"

    chmod 600 "$tmp"
    mv -f "$tmp" "$DB_FILE"
    apply_or_rollback
}

delete_task() {
    list_tasks || return 0
    local n name tmp x
    read -r -p "删除任务编号: " n
    name="$(name_by_index "$n" 2>/dev/null || true)"
    [ -n "$name" ] || { echo "❌ 无效。"; return 1; }
    read -r -p "确认删除 [$name]？(y/n): " x
    [ "$x" = y ] || return 0
    db_backup
    tmp="$(mktemp "$CONFIG_DIR/registry.XXXXXX")" || return 1
    awk -F'|' -v n="$name" '$1!=n{print}' "$DB_FILE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$DB_FILE"
    apply_or_rollback
}


# ---------------- 节点查找 ----------------

# 直接解析 config.yaml（兼容非本脚本生成的 GOST YAML），不依赖任务数据库。
# 解析对象：
#   - services[]：服务名、入口监听地址(addr)、handler/listener 类型、handler.chain
#   - services[].forwarder.nodes[] 或 forwarder.hop：目标节点 name / addr
#   - chains[].hops[].nodes[] 以及顶层 hops[].nodes[]：链路节点 name / addr / dialer.type
# 匹配规则（文本不区分大小写）：
#   服务名、节点名、地址中的主机部分：子串匹配；入口端口、节点端口：精确匹配。
# 说明：使用缩进路径栈识别层级，因此 services 与 forwarder.nodes 不会再互相混淆。
# 限制：不支持 flow 写法（如 nodes: [{...}]）和 JSON 配置，需使用常规块状 YAML。
search_nodes() {
    local keyword results count

    [ -f "$CONFIG_FILE" ] || {
        echo "❌ GOST 配置文件不存在：$CONFIG_FILE"
        return 1
    }

    read -r -p "请输入查询关键字（节点名称 / IP / 域名 / 端口）: " keyword
    [ -n "$keyword" ] || {
        echo "❌ 查询关键字不能为空。"
        return 1
    }

    results="$(awk -v query="$keyword" '
        BEGIN { q = tolower(query); sq = "\047"; sp = 0 }

        # ---------- 工具函数 ----------
        function clean(v) {
            sub(/^[ \t]+/, "", v)
            if (substr(v, 1, 1) == "\"") {
                v = substr(v, 2); i = index(v, "\""); if (i > 0) v = substr(v, 1, i - 1)
            } else if (substr(v, 1, 1) == sq) {
                v = substr(v, 2); i = index(v, sq); if (i > 0) v = substr(v, 1, i - 1)
            } else {
                sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
            }
            return v
        }
        function path(   i, s) {
            s = ""
            for (i = 1; i <= sp; i++) s = s (i > 1 ? "/" : "") st_key[i]
            return s
        }
        function lastport(a,   n, t) { n = split(a, t, ":"); return t[n] }
        function hostof(a,   n) {
            if (index(a, ":") == 0) return a
            n = length(a) - length(lastport(a))
            return substr(a, 1, n - 1)
        }
        function tmatch(s) { return s != "" && index(tolower(s), q) > 0 }
        function amatch(a) {
            return a != "" && (tmatch(hostof(a)) || lastport(a) == query || tolower(a) == q)
        }
        function find_hop(name,   h) {
            for (h = 1; h <= hopN; h++) if (hop_top[h] && hop_name[h] == name) return h
            return 0
        }
        function find_chain(name,   c) {
            for (c = 1; c <= chN; c++) if (ch_name[c] == name) return c
            return 0
        }
        # kind=1：forwarder 目标节点；kind=2：chain 链路节点
        function add_nodes(h, kind,   j, t) {
            if (hop_nn[h] + 0 == 0 && hop_name[h] != "") {
                t = find_hop(hop_name[h]); if (t > 0) h = t
            }
            for (j = 1; j <= hop_nn[h] + 0; j++) {
                if (kind == 1) {
                    tn_n++; tn_name[tn_n] = hn_name[h, j]; tn_addr[tn_n] = hn_addr[h, j]
                } else {
                    cn_n++; cn_name[cn_n] = hn_name[h, j]; cn_addr[cn_n] = hn_addr[h, j]; cn_dial[cn_n] = hn_dial[h, j]
                }
            }
        }
        function collect(s,   j, t, c, k, cname) {
            tn_n = 0; cn_n = 0
            for (j = 1; j <= svc_nn[s] + 0; j++) {
                tn_n++; tn_name[tn_n] = sn_name[s, j]; tn_addr[tn_n] = sn_addr[s, j]
            }
            if (svc_hop[s] != "") { t = find_hop(svc_hop[s]); if (t > 0) add_nodes(t, 1) }
            cname = svc_chain[s]
            if (cname != "") {
                c = find_chain(cname)
                if (c > 0) for (k = 1; k <= ch_nh[c] + 0; k++) add_nodes(ch_hop[c, k], 2)
            }
        }
        function padlabel(l) {
            if (l == "TCP" || l == "UDP") return "[" l "]       "
            return "[" l "] "
        }

        # ---------- 层级事件 ----------
        function on_item_start(p,   np) {
            if (p == "services/-") { svcN++; cur_s = svcN }
            else if (p == "services/-/forwarder/nodes/-") { svc_nn[cur_s]++ }
            else if (p == "hops/-") { hopN++; cur_h = hopN; hop_top[cur_h] = 1 }
            else if (p == "chains/-") { chN++; cur_c = chN }
            else if (p == "chains/-/hops/-") {
                hopN++; cur_h = hopN; ch_nh[cur_c]++; ch_hop[cur_c, ch_nh[cur_c]] = cur_h
            } else {
                np = p; sub(/^chains\/-\//, "", np)
                if (np == "hops/-/nodes/-") hop_nn[cur_h]++
            }
        }
        function on_scalar(p, v,   np) {
            if      (p == "services/-/name")                       svc_name[cur_s] = v
            else if (p == "services/-/addr")                       svc_addr[cur_s] = v
            else if (p == "services/-/handler/type")               svc_htype[cur_s] = v
            else if (p == "services/-/handler/chain")              svc_chain[cur_s] = v
            else if (p == "services/-/listener/type")              svc_ltype[cur_s] = v
            else if (p == "services/-/listener/chain" && svc_chain[cur_s] == "") svc_chain[cur_s] = v
            else if (p == "services/-/listener/metadata/path")     svc_path[cur_s] = v
            else if (p == "services/-/forwarder/hop")              svc_hop[cur_s] = v
            else if (p == "services/-/forwarder/nodes/-/name")     sn_name[cur_s, svc_nn[cur_s]] = v
            else if (p == "services/-/forwarder/nodes/-/addr")     sn_addr[cur_s, svc_nn[cur_s]] = v
            else if (p == "chains/-/name")                         ch_name[cur_c] = v
            else {
                np = p; sub(/^chains\/-\//, "", np)
                if      (np == "hops/-/name")                      hop_name[cur_h] = v
                else if (np == "hops/-/nodes/-/name")              hn_name[cur_h, hop_nn[cur_h]] = v
                else if (np == "hops/-/nodes/-/addr")              hn_addr[cur_h, hop_nn[cur_h]] = v
                else if (np == "hops/-/nodes/-/dialer/type")       hn_dial[cur_h, hop_nn[cur_h]] = v
            }
        }
        function handle_kv(s, ind,   p, key, val, raw) {
            p = index(s, ":")
            if (p == 0) return
            if (substr(s, p + 1, 1) != "" && substr(s, p + 1, 1) != " " && substr(s, p + 1, 1) != "\t") return
            key = substr(s, 1, p - 1)
            gsub(/^[ \t]+|[ \t]+$/, "", key); gsub(/"/, "", key); gsub(sq, "", key)
            raw = substr(s, p + 1); sub(/^[ \t]+/, "", raw)
            val = clean(raw)
            if (val == "") { sp++; st_ind[sp] = ind; st_key[sp] = key }
            else if (substr(raw, 1, 1) != "[" && substr(raw, 1, 1) != "{" && substr(raw, 1, 1) != "|" && substr(raw, 1, 1) != ">")
                on_scalar(path() "/" key, val)
        }

        # ---------- 逐行解析 ----------
        {
            line = $0; sub(/\r$/, "", line)
            if (line ~ /^[ \t]*(#|$)/) next
            if (line ~ /^(---|\.\.\.)/) next
            match(line, /^ */); ind = RLENGTH
            body = substr(line, ind + 1)
            if (body ~ /^-([ \t]|$)/) {
                while (sp > 0 && (st_ind[sp] > ind || (st_ind[sp] == ind && st_key[sp] == "-"))) sp--
                sp++; st_ind[sp] = ind; st_key[sp] = "-"
                on_item_start(path())
                rest = substr(body, 2); match(rest, /^[ \t]*/)
                cpos = ind + 1 + RLENGTH; content = substr(rest, RLENGTH + 1)
                if (content == "" || content ~ /^#/) next
                handle_kv(content, cpos)
            } else {
                while (sp > 0 && st_ind[sp] >= ind) sp--
                handle_kv(body, ind)
            }
        }

        # ---------- 匹配并输出 ----------
        END {
            n = 0
            for (s = 1; s <= svcN; s++) {
                if (svc_name[s] == "" && svc_addr[s] == "") continue
                collect(s)
                hit = tmatch(svc_name[s]) || amatch(svc_addr[s])
                for (k = 1; !hit && k <= tn_n; k++) if (tmatch(tn_name[k]) || amatch(tn_addr[k])) hit = 1
                for (k = 1; !hit && k <= cn_n; k++) if (tmatch(cn_name[k]) || amatch(cn_addr[k])) hit = 1
                if (!hit) continue

                name = svc_name[s]; label = ""
                if      (name ~ /^tcp-/)          { label = "TCP";          sub(/^tcp-/, "", name) }
                else if (name ~ /^udp-/)          { label = "UDP";          sub(/^udp-/, "", name) }
                else if (name ~ /^relay-server-/) { label = "Relay服务端";  sub(/^relay-server-/, "", name) }
                else if (name ~ /^relay-client-/) { label = "Relay客户端";  sub(/^relay-client-/, "", name) }
                else if (svc_htype[s] == "relay" && tn_n == 0 && svc_chain[s] == "") label = "Relay服务端"
                else if (svc_chain[s] != "")      label = "转发链"
                else if (svc_htype[s] == "tcp")   label = "TCP"
                else if (svc_htype[s] == "udp")   label = "UDP"
                else if (svc_htype[s] != "")      label = toupper(svc_htype[s])
                else                              label = "服务"

                tg = ""
                if (tn_n > 0) {
                    for (k = 1; k <= tn_n; k++) tg = tg (k > 1 ? ", " : "") tn_addr[k]
                } else if (cn_n > 0) {
                    dial = ""
                    for (k = 1; k <= cn_n; k++) {
                        tg = tg (k > 1 ? " -> " : "") cn_addr[k]
                        if (dial == "" && cn_dial[k] != "") dial = cn_dial[k]
                    }
                    if (dial != "") tg = tg " / " dial
                } else {
                    tg = svc_ltype[s]
                    if (svc_path[s] != "") tg = tg " " svc_path[s]
                }

                n++
                printf "%d. %s%s %s -> %s\n", n, padlabel(label), name, svc_addr[s], tg
            }
        }
    ' "$CONFIG_FILE")"

    if [ -z "$results" ]; then
        echo "📭 没有找到包含关键字 [$keyword] 的配置节点。"
        return 0
    fi

    count="$(printf '%s\n' "$results" | grep -c '')"
    echo
    echo "========== 查找结果 =========="
    printf '%s\n' "$results"
    echo
    echo "共找到 $count 个匹配节点。"
}

show_status() {
    echo "========== GOST V2.4 =========="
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

show_config() { [ -f "$CONFIG_FILE" ] && cat "$CONFIG_FILE" || echo "❌ 配置不存在。"; }
show_logs() { journalctl -u gost.service -n 80 --no-pager; }

uninstall_gost() {
    read -r -p "彻底删除 GOST、配置和任务？(y/n): " x
    [ "$x" = y ] || return 0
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
        echo "        GOST V3 管理脚本 V2.4"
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
        echo "0. 退出"
        echo "================================================"
        local x
        read -r -p "请选择: " x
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
            0) exit 0;;
            *) echo "❌ 无效选择。";;
        esac
    done
}

main() {
    need_root
    ensure_tools || exit 1
    init_dirs
    menu
}
main "$@"
