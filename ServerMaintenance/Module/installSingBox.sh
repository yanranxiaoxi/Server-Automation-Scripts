#!/bin/bash

# Module - installSingBox
#
# 安装 sing-box 代理服务：VLESS + REALITY + Vision（51308/tcp）与 Hysteria2（51308/udp）
#
# Author:	XiaoXi<admin@soraharu.com>
# Website:	https://sh.soraharu.com/
# License:	MIT License

# ============================================================================
# 脚本做了什么
# ============================================================================
#
#   1. 生成 Hysteria2 自签证书（CN=bing.com）到 /podmandirectory/sing-box/certs/
#   2. 生成 UUID、REALITY 密钥对、Short ID、Hysteria2 密码与证书指纹
#   3. 写入 /podmandirectory/sing-box/config.json 与 /etc/containers/systemd/sing-box.container
#   4. 校验配置后启动 sing-box.service
#   5. 打印可直接粘贴到订阅面板「手动节点」的 Mihomo / OpenClash 节点配置
#
# 依赖已创建的 podman1 网络（podman1-network.service），容器固定地址 10.90.0.96 / fd00::1:8:96。
#
# 重新运行会更换全部密钥，已有客户端将无法连接，因此默认拒绝覆盖已有配置；
# 确认更换时在第二个参数传入 true，旧文件会备份为 *.bak.<时间>。

set -euo pipefail

# REALITY 伪装域名，例如 www.usc.edu
realityDomain=${1:-}
# 是否覆盖已有配置
overwrite=${2:-}

image="ghcr.io/sagernet/sing-box:latest"
dataDir="/podmandirectory/sing-box"
certDir="${dataDir}/certs"
configFile="${dataDir}/config.json"
quadletDir="/etc/containers/systemd"
quadletFile="${quadletDir}/sing-box.container"

# 检查权限
if [[ "${EUID}" -ne 0 ]]; then
	echo "错误：请以 root 权限运行此脚本"
	exit 1
fi

# 检查变量
domainPattern='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'
if [[ ! "${realityDomain}" =~ ${domainPattern} ]]; then
	echo "错误：输入变量不正确，请传入伪装域名，例如 www.usc.edu"
	exit 1
fi
if [[ -n "${overwrite}" && "${overwrite}" != "true" ]]; then
	echo "错误：第二个参数只能为空或 true"
	exit 1
fi

# 检查依赖
for command in podman openssl curl systemctl; do
	if ! command -v "${command}" >/dev/null 2>&1; then
		echo "错误：缺少命令 ${command}"
		exit 1
	fi
done

# 处理已有配置
if [[ -e "${configFile}" || -e "${quadletFile}" || -e "${certDir}" ]]; then
	if [[ "${overwrite}" != "true" ]]; then
		echo "错误：已存在 sing-box 配置，重新生成会更换全部密钥，已有客户端将无法连接"
		echo "如确认覆盖，请在第二个参数传入 true，旧文件会备份为 *.bak.<时间>"
		exit 1
	fi
	backupSuffix=".bak.$(date +%Y%m%d%H%M%S)"
	for path in "${configFile}" "${quadletFile}" "${certDir}"; do
		if [[ -e "${path}" ]]; then
			mv "${path}" "${path}${backupSuffix}"
			echo "已备份：${path}${backupSuffix}"
		fi
	done
fi

# YAML 中不加引号的值必须含有 e 以外的字母，否则可能被解析为数字（如全为数字或 1e5 形式）
isPlainText() {
	[[ "$1" =~ [A-DF-Za-df-z] ]]
}

# 在不联网的临时容器中运行 sing-box
singBox() {
	podman run --rm --network=none "${image}" "$@"
}

echo "正在拉取 ${image} ..."
podman pull --quiet "${image}" >/dev/null

# 生成密钥
uuid=$(singBox generate uuid)
while :; do
	keyPair=$(singBox generate reality-keypair)
	privateKey=$(awk '/PrivateKey/ {print $2}' <<<"${keyPair}")
	publicKey=$(awk '/PublicKey/ {print $2}' <<<"${keyPair}")
	isPlainText "${publicKey}" && break
done
while :; do
	shortId=$(singBox generate rand 8 --hex)
	isPlainText "${shortId}" && break
done
while :; do
	hy2Password=$(singBox generate rand 16 --hex)
	isPlainText "${hy2Password}" && break
done
if [[ ! "${uuid}" =~ ^[0-9a-f-]{36}$ || ${#privateKey} -ne 43 || ${#publicKey} -ne 43 \
	|| ${#shortId} -ne 16 || ${#hy2Password} -ne 32 ]]; then
	echo "错误：密钥生成失败"
	exit 1
fi

# 生成 Hysteria2 自签证书
mkdir -p "${certDir}"
while :; do
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
		-days 3650 -subj '/CN=bing.com' \
		-keyout "${certDir}/hy2.key" -out "${certDir}/hy2.crt" 2>/dev/null
	fingerprint=$(openssl x509 -in "${certDir}/hy2.crt" -noout -fingerprint -sha256 \
		| cut -d= -f2 | tr -d : | tr 'A-F' 'a-f')
	isPlainText "${fingerprint}" && break
done
chmod 600 "${certDir}/hy2.key"

# 获取服务器公网 IPv4
serverIp=$(curl -fsS --max-time 10 -4 https://4.h3.pw 2>/dev/null | tr -d '[:space:]' || true)
if [[ ! "${serverIp}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
	echo "警告：无法通过 4.h3.pw 获取公网 IP，请在节点配置中手动填写 server"
	serverIp="<服务器公网 IP>"
fi

# 写入 sing-box 配置（含私钥与密码，仅 root 可读）
(
	umask 077
	cat >"${configFile}" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "::",
      "listen_port": 51308,
      "users": [
        {
          "name": "xiaoxi",
          "uuid": "${uuid}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${realityDomain}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${realityDomain}",
            "server_port": 443
          },
          "private_key": "${privateKey}",
          "short_id": ["${shortId}"]
        }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "::",
      "listen_port": 51308,
      "users": [
        {
          "name": "xiaoxi",
          "password": "${hy2Password}"
        }
      ],
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "/etc/sing-box/certs/hy2.crt",
        "key_path": "/etc/sing-box/certs/hy2.key"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
)

# 校验配置
if ! podman run --rm --network=none --volume="${dataDir}/:/etc/sing-box/:ro" "${image}" \
	check -c /etc/sing-box/config.json; then
	echo "错误：sing-box 配置校验失败"
	exit 1
fi

# 写入 Quadlet 配置
mkdir -p "${quadletDir}"
cat >"${quadletFile}" <<'EOF'
[Unit]
After=podman1-network.service
Requires=podman1-network.service

[Container]
Pull=always
Image=ghcr.io/sagernet/sing-box:latest
ContainerName=sing-box
AutoUpdate=registry

Network=podman1
IP=10.90.0.96
IP6=fd00::1:8:96

PublishPort=51308:51308/tcp
PublishPort=51308:51308/udp

Volume=/podmandirectory/sing-box/:/etc/sing-box/:ro

Exec=run -c /etc/sing-box/config.json

PodmanArgs=--cpu-shares=1024
PodmanArgs=--memory=256m
PodmanArgs=--memory-reservation=64m

[Service]
Restart=always

[Install]
WantedBy=default.target
EOF

# 启动服务
systemctl daemon-reload
if systemctl restart sing-box.service && sleep 3 \
	&& systemctl is-active --quiet sing-box.service; then
	echo "sing-box.service 已启动"
else
	echo "警告：sing-box.service 启动失败，请执行 journalctl -u sing-box.service -n 50 --no-pager -o cat 查看原因"
fi

# 打印手动节点配置
cat <<EOF

============================================================================
手动节点配置（请将两处 name 修改为自己的节点名称，名称不能重复）
============================================================================

proxies:
  - name: <REALITY 节点名称>
    type: vless
    server: ${serverIp}
    port: 51308
    uuid: ${uuid}
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: ${realityDomain}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${publicKey}
      short-id: ${shortId}
  - name: <Hysteria2 节点名称>
    type: hysteria2
    server: ${serverIp}
    port: 51308
    password: ${hy2Password}
    sni: bing.com
    alpn:
      - h3
    fingerprint: ${fingerprint}

============================================================================

请注意在外部防火墙放行 51308/tcp 51308/udp 端口
EOF
