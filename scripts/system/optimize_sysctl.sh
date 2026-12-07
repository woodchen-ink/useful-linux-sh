#!/bin/bash

# Sysctl 系统参数优化脚本
# 优化 TCP 缓冲区、开启 TCP Fast Open、网络性能调优等
# 适用于所有类型服务器（建站、代理等）

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# 日志函数
log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }

# 检查 root 权限
if [[ $EUID -ne 0 ]]; then
    log_error "此脚本需要 root 权限运行"
    echo "请使用: sudo $0"
    exit 1
fi

# 分隔线
print_separator() {
    echo -e "${CYAN}────────────────────────────────────────────────────${NC}"
}

# ============================================================
# containerd 句柄上限检测 (可选步骤, 不属于 sysctl)
# ============================================================
# 背景: containerd 2.x 的 systemd 配置删掉了 LimitNOFILE=infinity,
# 改用系统默认的 1024 (软) / 524288 (硬); 容器进程继承软上限 1024,
# 不会自己提升软上限的程序 (如 Rust 程序) 连接一多就报 Too many open files。
# 这是每进程的 rlimit, fs.file-max 等 sysctl 参数管不到。
# 修复方式: 给 containerd 加 systemd 覆盖配置; 只写配置 + daemon-reload,
# 不自动重启 containerd, 也不重建容器 (由用户自行安排)。

CONTAINERD_NOFILE_MIN=65536
CONTAINERD_NOFILE_TARGET=1048576
CONTAINERD_DROPIN_DIR="/etc/systemd/system/containerd.service.d"
CONTAINERD_DROPIN_FILE="${CONTAINERD_DROPIN_DIR}/99-uls-nofile.conf"

# 读取 containerd 服务的句柄软上限 (输出数字或 infinity, 读不到输出空)
get_containerd_nofile_soft() {
    local value
    value=$(systemctl show containerd -p LimitNOFILESoft --value 2>/dev/null || true)
    # 老版本 systemd 没有 LimitNOFILESoft, 退回读 LimitNOFILE
    if [ -z "$value" ]; then
        value=$(systemctl show containerd -p LimitNOFILE --value 2>/dev/null || true)
    fi
    echo "$value"
}

check_containerd_nofile() {
    # 没有 systemd 或没装 containerd 时静默跳过
    command -v systemctl > /dev/null 2>&1 || return 0
    systemctl list-unit-files containerd.service 2>/dev/null | grep -q '^containerd\.service' || return 0

    echo
    print_separator
    echo
    log_info "检测 containerd 的文件句柄上限 (影响 Docker 容器内进程)..."

    local soft
    soft=$(get_containerd_nofile_soft)

    if [ -z "$soft" ]; then
        log_warn "无法读取 containerd 的 LimitNOFILE, 跳过此项"
        return 0
    fi

    if [ "$soft" = "infinity" ] || { [[ "$soft" =~ ^[0-9]+$ ]] && [ "$soft" -ge "$CONTAINERD_NOFILE_MIN" ]; }; then
        echo -e "  ${GREEN}[OK]${NC} containerd 句柄软上限: ${soft}"
        return 0
    fi

    local containerd_ver
    containerd_ver=$(containerd --version 2>/dev/null | awk '{print $3}' || true)

    echo -e "  ${YELLOW}[需优化]${NC} containerd 句柄软上限: ${soft} (版本: ${containerd_ver:-未知})"
    echo
    echo -e "${YELLOW}说明:${NC}"
    echo -e "  - containerd 2.x 不再放开句柄上限, 容器内进程默认只有 ${soft} 个句柄"
    echo -e "  - 不会自己提升软上限的程序 (如 Rust 程序) 连接多时会报 Too many open files"
    echo -e "  - 将写入 ${CONTAINERD_DROPIN_FILE}: LimitNOFILE=${CONTAINERD_NOFILE_TARGET}"
    echo -e "  - 只写配置并 daemon-reload, ${BOLD}不会${NC}自动重启 containerd 或重建容器"
    echo

    local confirm_nofile
    read -p "是否写入 containerd 句柄上限配置? (y/N): " confirm_nofile
    if [[ ! $confirm_nofile =~ ^[Yy] ]]; then
        log_info "已跳过 containerd 句柄上限配置"
        return 0
    fi

    mkdir -p "$CONTAINERD_DROPIN_DIR"
    {
        echo "# ULS: 提升 containerd 及其容器的文件句柄上限"
        echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# 删除此文件后执行 systemctl daemon-reload 并重启 containerd 即可还原"
        echo "[Service]"
        echo "LimitNOFILE=${CONTAINERD_NOFILE_TARGET}"
    } > "$CONTAINERD_DROPIN_FILE"
    log_info "已写入 ${CONTAINERD_DROPIN_FILE}"

    if ! systemctl daemon-reload; then
        log_error "systemctl daemon-reload 失败, 请手动检查"
        return 0
    fi

    soft=$(get_containerd_nofile_soft)
    if [ "$soft" = "$CONTAINERD_NOFILE_TARGET" ] || [ "$soft" = "infinity" ]; then
        log_success "containerd 服务配置已更新 (LimitNOFILE=${soft})"
    else
        log_warn "配置已写入, 但 systemd 读到的值为 ${soft}, 可能有其他覆盖配置, 请检查: systemctl cat containerd"
    fi

    echo
    echo -e "${YELLOW}还需手动完成以下两步才会生效:${NC}"
    echo -e "  1. 重启 containerd (已运行的容器由 shim 托管, 一般不会中断):"
    echo -e "     ${CYAN}sudo systemctl restart containerd${NC}"
    echo -e "  2. 重建需要的容器, 新容器才会拿到新上限, 例如:"
    echo -e "     ${CYAN}docker compose up -d --force-recreate${NC}  或  ${CYAN}docker service update --force <服务名>${NC}"
    echo -e "  验证: ${CYAN}docker exec <容器> sh -c 'ulimit -Sn; ulimit -Hn'${NC}"
    echo -e "  还原: ${CYAN}sudo rm ${CONTAINERD_DROPIN_FILE} && sudo systemctl daemon-reload && sudo systemctl restart containerd${NC}"
}

# 获取当前参数值（如果存在）
get_current_value() {
    local key="$1"
    sysctl -n "$key" 2>/dev/null | tr -s ' \t' ' ' | sed 's/^ //;s/ $//' || echo "(未设置)"
}

# ============================================================
# 定义优化参数
# ============================================================

# 参数格式: "sysctl键=推荐值|说明"
OPTIMIZE_PARAMS=(
    # TCP 缓冲区优化
    "net.core.rmem_max=16777216|TCP 最大接收缓冲区 (16MB)"
    "net.core.wmem_max=16777216|TCP 最大发送缓冲区 (16MB)"
    "net.core.rmem_default=1048576|TCP 默认接收缓冲区 (1MB)"
    "net.core.wmem_default=1048576|TCP 默认发送缓冲区 (1MB)"
    "net.ipv4.tcp_rmem=4096 87380 16777216|TCP 接收缓冲区范围 (最小/默认/最大)"
    "net.ipv4.tcp_wmem=4096 65536 16777216|TCP 发送缓冲区范围 (最小/默认/最大)"

    # TCP Fast Open
    "net.ipv4.tcp_fastopen=3|TCP Fast Open (3=客户端+服务端都启用)"

    # 连接优化
    "net.core.somaxconn=65535|Socket 最大连接队列"
    "net.core.netdev_max_backlog=65535|网络设备接收队列最大长度"
    "net.ipv4.tcp_max_syn_backlog=65535|SYN 队列最大长度"
    "net.ipv4.tcp_max_tw_buckets=2000000|TIME_WAIT 状态最大数量"
    "net.ipv4.tcp_tw_reuse=1|允许复用 TIME_WAIT 连接"
    "net.ipv4.tcp_fin_timeout=10|FIN_WAIT2 超时时间 (秒)"

    # Keepalive 优化
    "net.ipv4.tcp_keepalive_time=600|Keepalive 探测间隔 (秒)"
    "net.ipv4.tcp_keepalive_intvl=30|Keepalive 探测重试间隔 (秒)"
    "net.ipv4.tcp_keepalive_probes=10|Keepalive 探测最大次数"

    # 其他网络优化
    "net.ipv4.tcp_mtu_probing=1|启用 TCP MTU 探测"
    "net.ipv4.tcp_syncookies=1|启用 SYN Cookie 防护"
    "net.core.default_qdisc=fq|默认队列调度算法 (fq 配合 BBR)"
    "net.ipv4.tcp_congestion_control=bbr|TCP 拥塞控制算法 (BBR)"

    # 文件描述符
    "fs.file-max=1000000|系统最大文件描述符数"

    # 内存优化
    "vm.swappiness=10|Swap 使用倾向 (越低越倾向使用物理内存)"
    "net.ipv4.tcp_slow_start_after_idle=0|关闭空闲后慢启动 (保持长连接性能)"
)

# ============================================================
# 第一步：检测当前配置
# ============================================================

echo
echo -e "${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║${BOLD}          Sysctl 系统参数优化工具                     ${CYAN}║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
echo

log_info "正在检测当前系统参数配置..."
echo

# 需要优化的参数列表
NEED_OPTIMIZE=()
ALREADY_OPTIMAL=()

printf "  ${BOLD}%-45s %-20s %-20s${NC}\n" "参数" "当前值" "推荐值"
print_separator

for param_entry in "${OPTIMIZE_PARAMS[@]}"; do
    # 解析参数
    local_kv="${param_entry%%|*}"
    local_desc="${param_entry##*|}"
    local_key="${local_kv%%=*}"
    local_recommended="${local_kv#*=}"

    # 获取当前值
    current_value=$(get_current_value "$local_key")

    # 比较当前值与推荐值
    if [ "$current_value" = "$local_recommended" ]; then
        printf "  ${GREEN}%-45s${NC} %-20s %-20s ${GREEN}[OK]${NC}\n" "$local_key" "$current_value" "$local_recommended"
        ALREADY_OPTIMAL+=("$param_entry")
    else
        printf "  ${YELLOW}%-45s${NC} %-20s %-20s ${YELLOW}[需优化]${NC}\n" "$local_key" "$current_value" "$local_recommended"
        NEED_OPTIMIZE+=("$param_entry")
    fi
done

echo
print_separator

# 统计结果
total=${#OPTIMIZE_PARAMS[@]}
optimal=${#ALREADY_OPTIMAL[@]}
need_optimize=${#NEED_OPTIMIZE[@]}

echo
log_info "检测完成: 共 ${total} 项参数, ${GREEN}${optimal} 项已最优${NC}, ${YELLOW}${need_optimize} 项可优化${NC}"

# 如果全部已最优
if [ ${need_optimize} -eq 0 ]; then
    echo
    log_success "所有参数已处于最优状态，无需修改!"
    check_containerd_nofile
    exit 0
fi

# ============================================================
# 第二步：询问用户是否执行优化
# ============================================================

echo
echo -e "${YELLOW}以下参数将被优化:${NC}"
echo
for param_entry in "${NEED_OPTIMIZE[@]}"; do
    local_kv="${param_entry%%|*}"
    local_desc="${param_entry##*|}"
    local_key="${local_kv%%=*}"
    local_recommended="${local_kv#*=}"
    echo -e "  ${CYAN}${local_key}${NC} = ${GREEN}${local_recommended}${NC}"
    echo -e "    ${local_desc}"
done

echo
echo -e "${YELLOW}注意事项:${NC}"
echo -e "  - 修改前会自动备份原始 /etc/sysctl.conf"
echo -e "  - 优化参数写入 /etc/sysctl.d/99z-uls-optimize.conf (不污染原配置)"
echo -e "  - 若 /etc/sysctl.conf 中有冲突参数，会自动注释掉避免覆盖"
echo -e "  - 重启后参数依然生效"
echo -e "  - 可随时通过删除配置文件并恢复备份还原"
echo

read -p "是否执行优化? (y/N): " confirm

if [[ ! $confirm =~ ^[Yy] ]]; then
    log_info "已取消 sysctl 参数优化"
    check_containerd_nofile
    exit 0
fi

# ============================================================
# 第三步：执行优化
# ============================================================

echo
log_info "开始优化系统参数..."

# 备份原始 sysctl.conf
BACKUP_FILE="/etc/sysctl.conf.bak.$(date +%Y%m%d_%H%M%S)"
cp /etc/sysctl.conf "$BACKUP_FILE"
log_info "已备份原始配置到 ${BACKUP_FILE}"

# 写入优化参数到独立配置文件
CONF_FILE="/etc/sysctl.d/99z-uls-optimize.conf"

{
    echo "# ULS Sysctl 系统参数优化配置"
    echo "# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "# 由 ULS (Useful Linux Scripts) 生成"
    echo "# 删除此文件并执行 sysctl --system 即可还原"
    echo ""
} > "$CONF_FILE"

for param_entry in "${NEED_OPTIMIZE[@]}"; do
    local_kv="${param_entry%%|*}"
    local_desc="${param_entry##*|}"
    local_key="${local_kv%%=*}"
    local_recommended="${local_kv#*=}"

    echo "# ${local_desc}" >> "$CONF_FILE"
    echo "${local_key} = ${local_recommended}" >> "$CONF_FILE"
    echo "" >> "$CONF_FILE"
done

log_info "优化配置已写入 ${CONF_FILE}"

# 检查 /etc/sysctl.conf 是否存在冲突参数，若有则注释掉
# 原因：/etc/sysctl.d/99-sysctl.conf 通常是 /etc/sysctl.conf 的软链接，
# 按字母序排在 99z 之后（99- < 99z），会覆盖我们的配置
SYSCTL_CONF="/etc/sysctl.conf"
CONFLICT_FOUND=0
for param_entry in "${NEED_OPTIMIZE[@]}"; do
    local_kv="${param_entry%%|*}"
    local_key="${local_kv%%=*}"
    # 去除 key 前后空格
    local_key_trimmed="${local_key// /}"
    if grep -qE "^[[:space:]]*${local_key_trimmed}[[:space:]]*=" "$SYSCTL_CONF" 2>/dev/null; then
        sed -i "s|^\([[:space:]]*${local_key_trimmed}[[:space:]]*=.*\)|# [ULS已注释，见99z-uls-optimize.conf] \1|" "$SYSCTL_CONF"
        CONFLICT_FOUND=$((CONFLICT_FOUND + 1))
    fi
done
if [ $CONFLICT_FOUND -gt 0 ]; then
    log_info "已将 /etc/sysctl.conf 中 ${CONFLICT_FOUND} 个冲突参数注释掉（避免覆盖优化配置）"
fi

# 应用配置
log_info "正在应用配置..."
if sysctl --system > /dev/null 2>&1; then
    log_success "配置已成功应用!"
else
    log_warn "部分参数应用可能失败，请检查系统日志"
fi

# ============================================================
# 第四步：验证结果
# ============================================================

echo
log_info "正在验证优化结果..."
echo

VERIFY_OK=0
VERIFY_FAIL=0

for param_entry in "${NEED_OPTIMIZE[@]}"; do
    local_kv="${param_entry%%|*}"
    local_key="${local_kv%%=*}"
    local_recommended="${local_kv#*=}"

    current_value=$(get_current_value "$local_key")
    if [ "$current_value" = "$local_recommended" ]; then
        echo -e "  ${GREEN}[OK]${NC} ${local_key} = ${current_value}"
        VERIFY_OK=$((VERIFY_OK + 1))
    else
        echo -e "  ${RED}[FAIL]${NC} ${local_key}: 期望 ${local_recommended}, 实际 ${current_value}"
        VERIFY_FAIL=$((VERIFY_FAIL + 1))
    fi
done

echo
print_separator
echo
if [ $VERIFY_FAIL -eq 0 ]; then
    log_success "所有 ${VERIFY_OK} 项参数优化成功!"
else
    log_warn "${VERIFY_OK} 项成功, ${VERIFY_FAIL} 项未能生效 (可能需要重启或内核不支持)"
fi

echo
echo -e "${CYAN}还原方法:${NC}"
echo -e "  sudo rm ${CONF_FILE} && sudo cp ${BACKUP_FILE} /etc/sysctl.conf && sudo sysctl --system"

check_containerd_nofile
echo
