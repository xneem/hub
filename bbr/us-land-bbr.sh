#!/bin/bash
# TCP 调参 V6 · 多网卡 / 2G 内存 / 1Gbps / 15ms 延迟适配版
# 改编自 omnitt「TCP 迷之调参 V6」(https://omnitt.com/)，原版只处理默认路由网卡、
# 这一版底稿的缓冲上限是发送约 10.9MB、接收 7.5MB。以下改动针对 2G 内存、
# 1Gbps 带宽、双向延迟 15ms、多物理网卡的服务器：
#
# 1. 多网卡：逐块处理所有已启用的物理网卡（/sys/class/net/*/device 存在且
#    operstate=up），不再只改默认路由那一块；lo、未启用、虚拟网卡（veth/tun/
#    docker 网桥等，无 device）跳过。找不到物理网卡时回退到所有 UP 的非 lo 网卡。
# 2. 内存与延迟：1Gbps × 15ms 的带宽延迟积 BDP = 125MB/s × 0.015s ≈ 1.875MB。
#    单连接缓冲上限统一定为 8MB（8388608 字节，约 4.5 倍 BDP），可覆盖延迟抖动
#    到约 67ms；比底稿的 10.9MB/7.5MB 更对称、更省内存，也比 32MB 通用版小得多，
#    2G 内存上多连接并发更安全。同时新增 tcp_mem 把全系统 TCP 内存封顶在
#    512MB（2G 内存的 25%），防止多连接并发时把内存吃光。原版没有 tcp_mem，
#    这是它在小内存机器上最危险的一点。注意：8MB 是按 15ms 算的，如果这条线路
#    的实际延迟明显高于 15ms（例如跨国 100ms+），上限要相应放大。
# 3. 1Gbps 突发：netdev_max_backlog 8192、somaxconn 4096、tcp_max_syn_backlog 8192。
# 4. 更安全：备份缺失的键会追加（原版备份文件已存在时新键不备份）；用
#    sysctl -p 只加载本文件，不再用 sysctl --system 顺带应用无关改动；
#    冲突检查扩大到 /etc/sysctl.d/*.conf；结尾校验实际拥塞算法是否等于预期，
#    不符会明确警告而不是照样报“已应用”；结尾直接给出回滚命令。
# 5. 顺手修了原版一个小 bug：原版用 bbr?* 判断当前算法，? 要求至少一个字符，
#    纯 bbr（三字符）匹配不上，会多走一次 modprobe + grep，可用性全靠后者兜底；
#    这里三处都改成 bbr*。
#
# 适用：Debian/Ubuntu x86 服务器。OpenWrt 别直接用（无 sudo、sysctl --system/
# sysctl -p 行为不同、BBR 需先装 kmod-tcp-bbr）；容器内一般无权改 sysctl/tc。
# 用法：bash tcp-tuning-v6-multi-nic-2g-15ms.sh
# 回滚：见脚本结尾输出（删 99-omnitt-tcp.conf，用备份文件 sysctl -p 恢复）。
#
# 测试用的可覆盖路径（平时不用管）：SYSCTL_D、SYS_CLASS_NET，见下方。

set -u

SYSCTL_D="${SYSCTL_D:-/etc/sysctl.d}"
SYS_CLASS_NET="${SYS_CLASS_NET:-/sys/class/net}"
BACKUP_FILE="$SYSCTL_D/omnitt-tcp.backup"
CONF_FILE="$SYSCTL_D/99-omnitt-tcp.conf"

KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.ipv4.tcp_wmem net.ipv4.tcp_rmem net.core.wmem_max net.core.rmem_max net.ipv4.tcp_notsent_lowat net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mem net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog"

cur=$(sysctl -n net.ipv4.tcp_congestion_control)
if ! { case "$cur" in bbr*) true ;; *) sudo modprobe tcp_bbr 2>/dev/null; grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control ;; esac; }; then
  echo "当前内核不支持 BBR，未做任何修改"
  exit 1
fi

# 备份：首次全量备份；备份已存在时，只追加本次新增的键（例如 tcp_mem），
# 不覆盖原有备份（原有备份仍是“改动前”的原始值）。
if [ ! -e "$BACKUP_FILE" ]; then
  for k in $KEYS; do echo "$k = $(sysctl -n "$k" 2>/dev/null)"; done | sudo tee "$BACKUP_FILE" >/dev/null
else
  for k in $KEYS; do
    ek=${k//./\\.}
    if ! grep -qsE "^[[:space:]]*${ek}[[:space:]]*=" "$BACKUP_FILE"; then
      echo "$k = $(sysctl -n "$k" 2>/dev/null)" | sudo tee -a "$BACKUP_FILE" >/dev/null
    fi
  done
fi

sudo tee "$CONF_FILE" >/dev/null <<'EOF'
# TCP 迷之调参 V6 · 多网卡 / 2G 内存 / 1Gbps / 15ms 适配版
# 单连接缓冲上限 8MB（1Gbps × 15ms BDP ≈ 1.875MB 的约 4.5 倍），全系统 TCP 内存由 tcp_mem 封顶 512MB

# 公平队列，为 BBR 提供发包节奏（pacing）
net.core.default_qdisc = fq
# BBR：不把丢包当作拥塞，有丢包的线路上仍保持高速
net.ipv4.tcp_congestion_control = bbr
# 发送缓冲上限：随带宽与延迟连续变化，按内存预算封顶（8MB）
net.ipv4.tcp_wmem = 4096 16384 8388608
# 接收缓冲上限：随带宽与延迟连续变化，按内存预算封顶（8MB）
net.ipv4.tcp_rmem = 4096 131072 8388608
# 让显式设置 SO_SNDBUF 的程序也能用到同样的上限
net.core.wmem_max = 8388608
# 让显式设置 SO_RCVBUF 的程序也能用到同样的上限
net.core.rmem_max = 8388608
# 限制未发送数据堆积，降低应用层延迟
net.ipv4.tcp_notsent_lowat = 131072
# 仅在检测到 ICMP 黑洞时启用 MTU 探测
net.ipv4.tcp_mtu_probing = 1
# 长连接空闲后不重置拥塞窗口
net.ipv4.tcp_slow_start_after_idle = 0
# 全系统 TCP 内存（页，4KB）：64MB / 256MB / 512MB，2G 内存封顶 25%
net.ipv4.tcp_mem = 16384 65536 131072
# 网卡接收队列积压，1Gbps 突发
net.core.netdev_max_backlog = 8192
# 监听队列上限，代理类多连接服务
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
EOF

# 原来已是 bbr2/bbr3 时保留原算法，不降级成 bbr
case "$cur" in bbr*) sudo sed -i "s/^net\.ipv4\.tcp_congestion_control = bbr\$/net.ipv4.tcp_congestion_control = $cur/" "$CONF_FILE" ;; esac

# 只加载本文件，不用 sysctl --system（后者会顺带应用其他无关改动）
if ! sudo sysctl -p "$CONF_FILE"; then
  echo "错误：sysctl 应用失败，未继续改网卡队列"
  exit 1
fi

# ---- 多网卡：找出所有已启用的物理网卡 ----
list_physical_nics() {
  local path iface state
  for path in "$SYS_CLASS_NET"/*; do
    iface=${path##*/}
    [ "$iface" = lo ] && continue
    [ -e "$SYS_CLASS_NET/$iface/device" ] || continue
    state=$(cat "$SYS_CLASS_NET/$iface/operstate" 2>/dev/null)
    [ "$state" = up ] || continue
    printf '%s\n' "$iface"
  done
}

devs=$(list_physical_nics)
if [ -z "$devs" ]; then
  # 回退：没有可识别的物理网卡时，用所有 UP 的非 lo 网卡（虚拟机/特殊驱动）
  devs=$(ip -o link show up 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -vx lo || true)
  [ -n "$devs" ] && echo "提示：未识别到物理网卡，按 UP 状态回退处理：$(printf '%s' "$devs" | tr '\n' ' ')"
fi
if [ -n "$devs" ]; then
  echo "检测到网卡：$(printf '%s' "$devs" | tr '\n' ' ')"
else
  echo "警告：未找到已启用的网卡，跳过 tc 队列调整（sysctl 部分已生效）"
fi

q=$(sysctl -n net.core.default_qdisc)
for dev in $devs; do
  root=$(tc qdisc show dev "$dev" root 2>/dev/null | awk 'NR == 1 {print $2}')
  if [ "$root" = mq ]; then
    handle=$(tc qdisc show dev "$dev" root 2>/dev/null | awk 'NR == 1 {print $3}')
    if [ "$handle" = "1:" ]; then h=2:; else h=1:; fi
    if sudo tc qdisc replace dev "$dev" root handle "$h" mq; then
      leaf=$(tc qdisc show dev "$dev" 2>/dev/null | awk '$2 != "mq" {print $2; exit}')
      echo "网卡 $dev：mq 已重建（handle $h），子队列 ${leaf:-未知}"
    else
      echo "警告：网卡 $dev mq 重建失败，子队列可能仍不是 fq"
    fi
  elif [ "$root" = fq ]; then
    echo "网卡 $dev：根队列已是 fq，跳过"
  elif [ -n "$root" ] && [ "$root" != noqueue ]; then
    case "$root" in
      cake|fq_codel) echo "注意：网卡 $dev 现有队列为 $root，将被替换为 fq（原 QoS/SQM 配置会失效）" ;;
    esac
    if sudo tc qdisc replace dev "$dev" root "$q"; then
      echo "网卡 $dev：根队列 $root -> $q"
    else
      echo "警告：网卡 $dev 队列替换失败（仍为 $root）"
    fi
  else
    echo "网卡 $dev：${root:-未知}，跳过"
  fi
done

# 冲突检查：/etc/sysctl.conf 和 /etc/sysctl.d/ 下其他文件在下次 sysctl --system
# 或重启时会覆盖本文件（本次 sysctl -p 已生效，不受其影响）
conflicts=$(grep -sE '^[[:space:]]*(net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control|net\.ipv4\.tcp_wmem|net\.ipv4\.tcp_rmem|net\.core\.wmem_max|net\.core\.rmem_max|net\.ipv4\.tcp_notsent_lowat|net\.ipv4\.tcp_mtu_probing|net\.ipv4\.tcp_slow_start_after_idle|net\.ipv4\.tcp_mem|net\.core\.netdev_max_backlog|net\.core\.somaxconn|net\.ipv4\.tcp_max_syn_backlog)[[:space:]]*=' /etc/sysctl.conf "$SYSCTL_D"/*.conf 2>/dev/null | grep -v "$CONF_FILE:" || true)
[ -n "$conflicts" ] && printf '注意：以下设置在下次 sysctl --system 或重启后会覆盖本配置，删除后执行 sudo sysctl --system：\n%s\n' "$conflicts"

# ---- 自检：拥塞算法必须等于预期，否则明确警告 ----
cc=$(sysctl -n net.ipv4.tcp_congestion_control)
case "$cur" in bbr*) expected="$cur" ;; *) expected=bbr ;; esac
if [ "$cc" = "$expected" ]; then
  echo "已应用：拥塞控制 $cc"
else
  echo "警告：拥塞控制实际为 $cc，与预期 $expected 不符（可能被其他 sysctl 文件覆盖），请检查上面的冲突提示"
fi
for dev in $devs; do
  qd=$(tc qdisc show dev "$dev" 2>/dev/null | awk '$2 != "mq" {print $2; exit}')
  echo "网卡 $dev 队列 ${qd:-未知}"
done

stale=$(ss -tni state established 2>/dev/null | grep -E '^[[:space:]]' | grep -cvw "$cc" || true)
[ "${stale:-0}" -gt 0 ] && echo "注意：$stale 条已建立的连接（含当前 SSH）仍用原算法；代理隧道等长连接需重启代理服务或重连后才生效"
ver=; case "$cc" in bbr2) ver=v2 ;; bbr3) ver=v3 ;; bbr) [ "$(cat /sys/module/tcp_bbr/version 2>/dev/null)" = 3 ] && ver=v3 ;; esac
[ -n "$ver" ] && echo "重要：当前为 BBR$ver（非主线内核自带的 BBRv1）。线路丢包超过约 2% 时它会主动降速，实际速度可能明显低于页面推算；本命令未更换算法或内核"

echo "回滚：sudo rm $CONF_FILE && sudo sysctl -p $BACKUP_FILE && sudo sysctl --system（网卡队列重启后恢复，或重启服务器）"
