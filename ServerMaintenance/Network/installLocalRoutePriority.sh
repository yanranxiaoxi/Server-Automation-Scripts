#!/bin/bash

# Network - installLocalRoutePriority
#
# 让本机直连网段优先于隧道路由
#
# Author:	XiaoXi<admin@soraharu.com>
# Website:	https://sh.soraharu.com/
# License:	MIT License

# 适用场景
# 主机自身位于被隧道路由通告的网段内（例如 10.31.0.0/16），且已启用 accept-routes。
# 此时隧道会写入一条更具体的子网路由（例如 10.31.3.0/24 走 tailscale0），
# 内核按"策略路由规则顺序 + 最长前缀匹配"选中它，导致：
#   1. 本机访问同网段设备时流量被送进隧道
#   2. 对端回包时同样被送进隧道，形成非对称路由
#   3. 若接口 rp_filter 为 1（严格），入向报文还会因反向路径不一致被直接丢弃
#
# 解决思路
# 在 Tunnel 的 ip rule（priority 5210-5270）之前插入一条数值更小的规则，
# 把这些直连网段直接指向 main 表。main 表中的直连路由由内核 / NetworkManager 维护，
# 因此本方案不需要跟随链路抖动重建，也不需要 NetworkManager dispatcher。
#
# 兼容性
# IPv4 与 IPv6 同时处理（Tailscale 同样支持 IPv6 子网路由，且 IPv6 没有 rp_filter，
# 一旦发生劫持表现为"包能进、回包丢失"，比 IPv4 更隐蔽）。

# 辅助脚本路径
helperPath="/usr/local/sbin/local-route-priority"
# systemd 单元路径
servicePath="/etc/systemd/system/local-route-priority.service"

# 检查 root 权限
if [[ "$(id -u)" -ne 0 ]]; then
	echo "错误：请以 root 权限运行"
	exit 1
fi

# 写入辅助脚本
tee "${helperPath}" > /dev/null <<'EOF'
#!/bin/bash

# 让本机直连网段优先于隧道路由（Tailscale 的 table 52 / priority 5270）
#
# up      重建规则（幂等，可重复执行）
# status  打印规则与若干目标的路由判定
# down    移除本脚本插入的全部规则
#
# 优先级可通过 PRIO 环境变量覆盖，但必须小于 5200（Tailscale 占用 5210-5270）。

PRIO="${PRIO:-100}"

reconcile() {
	local prefix device count4=0 count6=0

	while ip rule del priority "${PRIO}" 2>/dev/null; do :; done
	while ip -6 rule del priority "${PRIO}" 2>/dev/null; do :; done

	# 主表中"无网关"的路由即为直连网段，隧道网卡上的路由需要排除。
	# 注意 IPv6 的 SLAAC on-link 路由是 proto ra 而非 proto kernel，
	# 因此这里不按 proto 过滤，改按"是否有 via 网关"判断。
	while read -r prefix device; do
		case "${device}" in
			tailscale*|tun*|tap*|wg*|zt*)
				continue
				;;
		esac
		case "${prefix}" in
			127.*|169.254.*)
				continue
				;;
		esac
		ip rule add priority "${PRIO}" to "${prefix}" lookup main
		echo "  + IPv4 ${prefix} via ${device} -> main"
		count4=$((count4 + 1))
	done <<<"$(ip -o -4 route show | awk '$2 == "dev" {print $1, $3}' | sort -u)"

	while read -r prefix device; do
		case "${device}" in
			tailscale*|tun*|tap*|wg*|zt*)
				continue
				;;
		esac
		case "${prefix}" in
			::1/128|fe80:*|ff00:*)
				continue
				;;
		esac
		ip -6 rule add priority "${PRIO}" to "${prefix}" lookup main
		echo "  + IPv6 ${prefix} via ${device} -> main"
		count6=$((count6 + 1))
	done <<<"$(ip -6 -o route show | awk '$2 == "dev" {print $1, $3}' | sort -u)"

	if [[ $((count4 + count6)) -eq 0 ]]; then
		echo "错误：未发现任何直连网段，网卡可能尚未就绪" >&2
		exit 1
	fi

	echo "规则已重建：IPv4 ${count4} 条，IPv6 ${count6} 条（priority ${PRIO}）"
}

show() {
	echo "--- IPv4 规则 ---"
	ip rule show | head -8
	echo "--- IPv6 规则 ---"
	ip -6 rule show | head -8
	echo "--- 路由判定 ---"
	local target
	for target in "$@"; do
		[[ -n "${target}" ]] || continue
		printf '  %-28s => ' "${target}"
		case "${target}" in
			*:*)
				ip -6 route get "${target}" 2>&1 | head -1
				;;
			*)
				ip route get "${target}" 2>&1 | head -1
				;;
		esac
	done
}

case "${1:-up}" in
	up)
		reconcile
		;;
	status)
		shift
		show "$@"
		;;
	down)
		while ip rule del priority "${PRIO}" 2>/dev/null; do :; done
		while ip -6 rule del priority "${PRIO}" 2>/dev/null; do :; done
		echo "规则已移除（priority ${PRIO}）"
		;;
	*)
		echo "用法：$0 {up|status [ip...]|down}"
		exit 2
		;;
esac
EOF

chmod 0755 "${helperPath}"

# 写入 systemd 单元
tee "${servicePath}" > /dev/null <<'EOF'
[Unit]
Description=Keep directly-attached IP prefixes on their NIC, ahead of tunnelled routes
Wants=network-online.target NetworkManager-wait-online.service
After=network-online.target tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/local-route-priority up
ExecReload=/usr/local/sbin/local-route-priority up
ExecStop=/usr/local/sbin/local-route-priority down

[Install]
WantedBy=multi-user.target
EOF

# 重载并使单元生效
systemctl daemon-reload
systemctl enable local-route-priority.service
systemctl restart local-route-priority.service

# 输出当前状态
/usr/local/sbin/local-route-priority status

echo ""
echo "安装完成。路由规则已固化，重启与链路抖动后均会自动保持。"
echo "如需移除："
echo "  systemctl disable --now local-route-priority.service"
echo "  rm -f ${servicePath} ${helperPath}"
echo "  systemctl daemon-reload"
