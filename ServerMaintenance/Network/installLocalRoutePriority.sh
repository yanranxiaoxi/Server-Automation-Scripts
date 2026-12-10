#!/bin/bash

# Network - installLocalRoutePriority
#
# 让本机直连网段优先于隧道路由
#
# Author:	XiaoXi<admin@soraharu.com>
# Website:	https://sh.soraharu.com/
# License:	MIT License

# ============================================================================
# 什么环境下必须使用本脚本
# ============================================================================
#
# 以下三条同时成立时必须使用（缺任意一条都不需要）：
#
#   1. 隧道客户端已启用「接受子网路由」
#        - Tailscale：tailscale up --accept-routes（debug prefs 中 RouteAll 为 true）
#        - ZeroTier：已接受 Managed Routes
#        - WireGuard：AllowedIPs 中写入了内网网段
#
#   2. tailnet 中存在其它设备通告了「本机自己所在的网段」
#        例：本机地址为 10.31.3.52/16，而另一台设备通告了 10.31.3.0/24
#        通告者是谁、有几台、是否启用 HA 都不重要，只要与本机直连网段重叠就会中招
#
#   3. 本机通过物理网卡直连该网段（接口配置了同网段地址，且与对端处于同一广播域）
#
# 一条命令即可判定是否需要本脚本：
#
#     ip route get <本网段内另一台已知在线主机>
#
#     输出 dev <物理网卡>  → 正常，无需本脚本
#     输出 dev <隧道网卡>  → 已经中招，必须使用本脚本
#
# ============================================================================
# 中招后的典型症状
# ============================================================================
#
#   - 本机 ping 网关正常，但内网其它主机既 ping 不通本机、本机也 ping 不通它们
#   - 内网所有设备都无法访问本机的任何服务（SSH / Web / 数据库 ...），
#     但从 tailnet 直连本机的 Tailscale IP 却完全正常
#   - 本机主动访问同网段主机时流量进入隧道，形成非对称路由
#   - 若物理网卡 rp_filter 为 1（严格），入向报文还会因反向路径不一致被直接丢弃，
#     此时现象与「主机根本不在线」完全一致，极易误判为设备故障、网线问题或防火墙拦截
#
# ============================================================================
# 为什么不能靠调 metric 或改掩码解决
# ============================================================================
#
# 内核选路的优先级是：策略路由规则顺序 > 最长前缀匹配 > metric。
# Tailscale 把子网路由写进独立的 table 52，并用 priority 5270 的规则命中它；
# 而 main 表里的直连路由挂在 32766，永远排在后面，压根没有机会被查询。
# 因此把 metric 调成 0 无效，把掩码改成 /24 也无效。
# 唯一有效的做法是插入一条编号更小的 ip rule。
#
# ============================================================================
# 本脚本做什么
# ============================================================================
#
# 在 priority 100（可用 PRIO 环境变量覆盖，必须小于 5200）处插入规则，
# 把主表中所有「无网关的直连前缀」指向 main 表，使这些网段永远按直连处理：
#
#   - 不新建路由表，不需要 NetworkManager dispatcher
#   - main 表中的直连路由由内核 / NetworkManager 维护，链路抖动后自动恢复
#   - IPv4 与 IPv6 同时处理。IPv6 没有 rp_filter，中招时表现为「包能进、回包丢失」，
#     比 IPv4 更隐蔽，因此同样必须覆盖
#   - 幂等：重复执行会先清空 priority 100 的全部规则再重建
#
# ============================================================================
# 不需要使用本脚本的情况
# ============================================================================
#
#   - 主机本身不在任何被隧道通告的网段内（例如纯公网服务器）
#   - 未启用 accept-routes，隧道没有向本机写入任何子网路由
#   - 隧道通告的网段与本机直连网段没有重叠
#   - 隧道通告仅对远端客户端生效，本机不在受影响范围内
#
# ============================================================================
# 运行环境要求
# ============================================================================
#
#   - Linux + iproute2（需要 ip 命令）+ systemd
#   - root 权限
#   - priority 100 未被其它策略路由占用（若被占用，用 PRIO=xxx 另行指定）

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
