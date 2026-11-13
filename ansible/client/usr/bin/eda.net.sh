#!/usr/bin/env bash

# 1. 追加IP
# nmcli connection modify em1 +ipv4.addresses 192.168.7.11/24
# nmcli connection modify em1 +ipv4.addresses 192.168.0.11/24

# 2. 激活生效
# nmcli connection reload
# nmcli connection up em1
# nmcli connection up p3p1

# 3. 检查配置文件是否已落盘（确认重启不失效）
# cat /etc/sysconfig/network-scripts/ifcfg-em1


cat << 'EOF' > /etc/NetworkManager/dispatcher.d/99-follow-ips
#!/bin/bash

INTERFACE=$1
STATUS=$2

# 1. 自动从主机名提取节点编号 (例如 node11 -> 11)
NODE_ID=$(hostname -s | grep -oE '[0-9]+$')

# 如果主机名不包含数字编号，安全退出
if [ -z "$NODE_ID" ]; then
    exit 0
fi

# 2. 动态构建需要跟随网线的固定 IP 列表
IPS=("192.168.7.${NODE_ID}/24")

# 仅 node11 额外追加 iDRAC 管理网段 IP
if [ "$NODE_ID" = "11" ]; then
    IPS+=("192.168.0.11/24")
fi

# 3. 排除回环、虚拟网口以及 bond 介面，只响应独立物理网口
if [[ "$INTERFACE" == "lo" || "$INTERFACE" == virbr* || "$INTERFACE" == bond* ]]; then
    exit 0
fi

# 4. 当任意物理网口插上网线并连接成功（up）时触发
if [ "$STATUS" = "up" ]; then
    for ip in "${IPS[@]}"; do
        # 先检查并清理其他网口上可能残留的相同 IP
        for dev in $(nmcli -t -f DEVICE device | grep -vE '^(lo|virbr|bond)'); do
            if [ "$dev" != "$INTERFACE" ]; then
                ip addr del "$ip" dev "$dev" 2>/dev/null
            fi
        done
        # 将固定 IP 挂载到当前插上网线的网口
        ip addr add "$ip" dev "$INTERFACE" 2>/dev/null
    done
fi
EOF
chmod +x /etc/NetworkManager/dispatcher.d/99-follow-ips
systemctl enable --now NetworkManager-dispatcher






cat << 'EOF' > /root/auto-cluster-net.sh
#!/usr/bin/env bash

echo "=========================================="
echo "   1. 开始探测当前节点与集群环境..."
echo "=========================================="

# 自动从主机名提取节点编号 (例如 node11 -> 11)
CURRENT_HOST=$(hostname -s)
NODE_ID=$(echo "$CURRENT_HOST" | grep -oE '[0-9]+$')

if [ -z "$NODE_ID" ]; then
    echo "[错误] 无法从当前主机名 ($CURRENT_HOST) 提取数字编号，请先执行 hostnamectl set-hostname nodeXX"
    exit 1
fi

TARGET_IP_7="192.168.7.${NODE_ID}"

echo "[探测结果] 当前主机名: $CURRENT_HOST | 识别编号: $NODE_ID"
if [ "$NODE_ID" = "11" ]; then
    echo "[目标配置] 固定 LAN IP: ${TARGET_IP_7}/24 + 192.168.0.11/24 (iDRAC专用) + 外部 DHCP"
else
    echo "[目标配置] 固定 LAN IP: ${TARGET_IP_7}/24 + 外部 DHCP"
fi

# 探测本机所有物理网卡
ETH_DEVS=$(nmcli -t -f DEVICE,TYPE device | awk -F: '$2=="ethernet"{print $1}')
echo "[探测结果] 发现物理网卡列表: $(echo $ETH_DEVS | tr '\n' ' ')"

# 探测 /etc/hosts 现状
echo "------------------------------------------"
echo "[探测结果] 当前 /etc/hosts 中的集群记录:"
grep -E "192\.168\.7\.|node[0-9]+" /etc/hosts || echo "  (未发现相关记录)"

# 探测局域网内已在线的 192.168.7.x 节点
echo "------------------------------------------"
echo "[探测结果] 正在扫描 192.168.7.11~30 在线节点..."
for i in $(seq 11 30); do
    if [ "$i" != "$NODE_ID" ]; then
        ping -c 1 -W 1 "192.168.7.$i" >/dev/null 2>&1 && echo "  -> 发现活跃节点: 192.168.7.$i (node$i)"
    fi
done

# 冲突检测：检查目标 IP 是否已被其他机器占用
if ping -c 1 -W 1 "$TARGET_IP_7" >/dev/null 2>&1; then
    if ! ip addr | grep -q "$TARGET_IP_7"; then
        echo "[严重警告] 局域网中已有其他设备占用了 $TARGET_IP_7！脚本终止以防冲突。"
        exit 1
    fi
fi

echo "=========================================="
echo "   2. 探测通过，开始部署防坑版 bond0..."
echo "=========================================="

# 如果已存在旧的 bond0，先清理重建以确保参数一致
nmcli connection delete bond0 2>/dev/null
for con in $(nmcli -t -f NAME connection show | grep "^bond0-slave-"); do
    nmcli connection delete "$con" 2>/dev/null
done

# 创建主备模式 bond0（含防交换机假死参数）
nmcli connection add type bond con-name bond0 ifname bond0 \
    bond.options "mode=1,miimon=100,num_grat_arp=5,fail_over_mac=1"

# 开启 DHCP 获取外网网关和 DNS
nmcli connection modify bond0 ipv4.method auto

# 绑定集群内部固定 LAN IP
nmcli connection modify bond0 +ipv4.addresses "${TARGET_IP_7}/24"

# 仅 node11 额外追加 iDRAC 管理网段 IP
if [ "$NODE_ID" = "11" ]; then
    nmcli connection modify bond0 +ipv4.addresses "192.168.0.11/24"
fi

# 清理所有物理网卡的旧连接，并全部作为 Slave 绑定到 bond0
for dev in $ETH_DEVS; do
    nmcli -t -f NAME,DEVICE connection show | awk -F: -v d="$dev" '$2==d{print $1}' | xargs -r -I {} nmcli connection delete "{}"
    nmcli connection add type ethernet con-name "bond0-slave-$dev" ifname "$dev" master bond0
done

# 激活 bond0 及所有物理从属网卡
nmcli connection up bond0
for dev in $ETH_DEVS; do
    nmcli connection up "bond0-slave-$dev" 2>/dev/null
done

echo "=========================================="
echo "   3. 部署完成！当前 bond0 状态如下："
echo "=========================================="
ip -4 addr show bond0
EOF
chmod +x /root/auto-cluster-net.sh
