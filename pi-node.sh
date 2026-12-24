#!/usr/bin/env bash
# Pi 节点服务器一键脚本: root 公钥登录 + OpenVPN + 固定客户端IP + socat-panel
# 支持 Ubuntu 22.04 及以上。用法: sudo bash pi-node.sh
set -euo pipefail

RAW="https://raw.githubusercontent.com/XlangNan/socat-panel/main"
CLIENT_IP="10.8.0.100"
PANEL_PORT=8080
DIR=/etc/openvpn/server
CONF=$DIR/server.conf

say() { echo -e "\033[1;32m==>\033[0m $*"; }
die() { echo -e "\033[1;31m错误:\033[0m $*" >&2; exit 1; }
busy() { [ -n "$(ss -H -ln"$1" "sport = :$2")" ]; }   # $1: t 或 u

[ "$(id -u)" -eq 0 ] || die "请用 sudo 运行"
. /etc/os-release
[ "$ID" = ubuntu ] && dpkg --compare-versions "$VERSION_ID" ge 22.04 || die "仅支持 Ubuntu 22.04 及以上"

# ---------- 开启 root 登录 ----------
apply_ssh() {   # $1: 文件名  $2: 内容  $3: 期望的 permitrootlogin 正则
    local d=/etc/ssh/sshd_config.d eff
    rm -f "$d/00-root-key.conf" "$d/00-root-login.conf"
    # 00 开头: sshd 以先读到的值为准
    printf '%b' "$2" > "$d/$1"
    mkdir -p /run/sshd
    if ! sshd -t; then rm -f "$d/$1"; die "SSH 配置检查失败，已撤销改动"; fi
    systemctl try-reload-or-restart ssh
    # 先存进变量: pipefail 下 grep -q 提前退出会造成误报
    eff=$(sshd -T)
    grep -qE "^permitrootlogin ($3)" <<<"$eff" \
        || die "root 登录设置未生效，当前值: $(grep '^permitrootlogin' <<<"$eff")"
    if [ "$LOGIN" = 2 ]; then
        grep -q '^passwordauthentication yes' <<<"$eff" || die "密码登录未生效，请检查 /etc/ssh/sshd_config"
    fi
}

enable_root_key() {
    local home src keys f=/root/.ssh/authorized_keys
    home=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
    src=$home/.ssh/authorized_keys
    keys=$(grep -v '^[[:space:]]*#' "$src" 2>/dev/null | grep -v 'Please login as' \
        | grep -oE '(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+|sk-[a-z0-9@.-]+) AAAA.*' || true)
    [ -n "$keys" ] || die "未在 $src 找到公钥，请确认登录方式是否选对"
    install -d -m 700 /root/.ssh
    touch "$f"
    [ -f "$f.bak" ] || cp -p "$f" "$f.bak"
    # 去掉云厂商禁止 root 登录的限制行，再合并公钥
    { grep -v 'Please login as' "$f" || true; echo "$keys"; } | awk 'NF && !seen[$0]++' > "$f.new"
    mv "$f.new" "$f"
    chmod 600 "$f"
    apply_ssh 00-root-key.conf 'PermitRootLogin prohibit-password\nPubkeyAuthentication yes\n' 'without-password|prohibit-password'
}

enable_root_password() {
    local p1 p2
    # 先装防暴力破解，再开放密码登录
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban
    systemctl enable --now fail2ban
    while true; do
        read -r -s -p "设置 root 密码 (至少 12 位): " p1; echo
        read -r -s -p "再输入一次: " p2; echo
        if [ "$p1" != "$p2" ]; then echo "两次输入不一致"
        elif [ "${#p1}" -lt 12 ]; then echo "密码太短"
        else break
        fi
    done
    printf 'root:%s\n' "$p1" | chpasswd || die "设置密码失败"
    apply_ssh 00-root-login.conf 'PermitRootLogin yes\nPasswordAuthentication yes\n' 'yes'
}

setup_root_login() {
    local how ans
    echo "当前服务器用什么方式登录？"
    echo "  1) 密钥文件"
    echo "  2) 用户名 + 密码"
    echo "  3) 跳过 (已经可以用 root 登录)"
    while true; do
        read -r -p "请选择 [1/2/3]: " LOGIN
        case "$LOGIN" in
            1) enable_root_key; how="公钥文件不变" ;;
            2) enable_root_password; how="密码是刚才设置的 root 密码" ;;
            3) return 0 ;;
            *) echo "请输入 1、2 或 3"; continue ;;
        esac
        break
    done
    ROOT_HINT="请改用 root 账户重新登录，$how"
    say "$ROOT_HINT"
    if [ "${SUDO_USER:-root}" != root ]; then
        echo "    请另开窗口登录 root，成功后在 root 窗口重新执行安装命令 (到时选 3)"
        read -r -p "按回车退出 (输入 c 回车则在当前窗口继续安装): " ans
        [ "$ans" = c ] || exit 0
    fi
}

ROOT_HINT=""
setup_root_login

# ---------- 选择参数 ----------
if [ -f "$CONF" ]; then
    grep -q '^# pi-node ' "$CONF" || die "检测到其他方式安装的 OpenVPN ($CONF)，为避免覆盖已停止"
    read -r _ _ CLIENT PORT PROTO < <(grep '^# pi-node ' "$CONF")
    say "沿用已有配置: $CLIENT $PROTO/$PORT"
else
    read -r -p "OpenVPN 端口 [1194]: " PORT;  PORT=${PORT:-1194}
    [[ "$PORT" =~ ^[0-9]{1,5}$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "端口无效"
    read -r -p "客户端名称 [pinode]: " CLIENT; CLIENT=${CLIENT:-pinode}
    [[ "$CLIENT" =~ ^[A-Za-z0-9_-]{1,32}$ ]] && [ "$CLIENT" != server ] || die "名称只能用字母、数字、_ -，且不能是 server"
    echo "协议: 1) UDP  2) TCP"
    read -r -p "请选择 [1]: " P
    case "${P:-1}" in 1) PROTO=udp ;; 2) PROTO=tcp ;; *) die "请输入 1 或 2" ;; esac
    if [ "$PROTO" = tcp ]; then
        [ "$PORT" -ne "$PANEL_PORT" ] && { [ "$PORT" -lt 31400 ] || [ "$PORT" -gt 31409 ]; } \
            || die "该端口与面板或转发端口冲突"
    fi
    if busy "${PROTO:0:1}" "$PORT"; then die "端口 $PORT/$PROTO 已被占用"; fi
fi

# ---------- 依赖 ----------
say "安装依赖"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y openvpn easy-rsa openssl iptables socat python3 curl iproute2

if [ ! -f /opt/socat-panel/panel.json ]; then
    for p in $PANEL_PORT $(seq 31400 31409); do
        if busy t "$p"; then die "TCP 端口 $p 已被占用 (旧的 socat 可用 pkill socat 停止)"; fi
    done
fi

SERVER_IP=${SERVER_IP:-$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)}
[ -n "$SERVER_IP" ] || die "获取公网IP失败，请用: sudo SERVER_IP=你的IP bash pi-node.sh"

# ---------- 证书和服务端配置 ----------
if [ ! -f "$CONF" ]; then
    say "生成证书"
    rm -rf "$DIR/easy-rsa"
    mkdir -p "$DIR/easy-rsa" "$DIR/ccd"
    cp -r /usr/share/easy-rsa/. "$DIR/easy-rsa/"
    cd "$DIR/easy-rsa"
    export EASYRSA_BATCH=1 EASYRSA_CA_EXPIRE=3650 EASYRSA_CERT_EXPIRE=3650
    ./easyrsa init-pki
    EASYRSA_REQ_CN=pi-node-ca ./easyrsa build-ca nopass
    ./easyrsa build-server-full server nopass
    ./easyrsa build-client-full "$CLIENT" nopass
    cp pki/ca.crt pki/issued/server.crt pki/private/server.key "$DIR/"
    openvpn --genkey secret "$DIR/tc.key"
    cd /

    cat > "$CONF" <<CFG
# pi-node $CLIENT $PORT $PROTO
port $PORT
proto $PROTO
dev tun
ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt tc.key
topology subnet
server 10.8.0.0 255.255.255.0
client-config-dir $DIR/ccd
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
keepalive 10 120
data-ciphers AES-256-GCM:AES-128-GCM
auth SHA256
user nobody
group nogroup
persist-key
persist-tun
verb 3
CFG
    [ "$PROTO" = udp ] && echo "explicit-exit-notify 1" >> "$CONF"
fi

# 固定客户端 IP (服务降权后仍需能读取)
mkdir -p "$DIR/ccd"
echo "ifconfig-push $CLIENT_IP 255.255.255.0" > "$DIR/ccd/$CLIENT"
chmod o+x "$DIR"
chmod 755 "$DIR/ccd"
chmod 644 "$DIR/ccd/$CLIENT"

# ---------- 转发和 NAT ----------
say "配置网络"
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-pi-node.conf
sysctl -q -p /etc/sysctl.d/99-pi-node.conf
NIC=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$NIC" ] || die "找不到默认网卡"
IPT=$(command -v iptables)
cat > /etc/systemd/system/pi-node-nat.service <<UNIT
[Unit]
Description=NAT for OpenVPN
After=network-online.target ufw.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$IPT -t nat -A POSTROUTING -s 10.8.0.0/24 -o $NIC -j MASQUERADE
ExecStart=$IPT -I FORWARD -s 10.8.0.0/24 -j ACCEPT
ExecStart=$IPT -I FORWARD -d 10.8.0.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
ExecStop=$IPT -t nat -D POSTROUTING -s 10.8.0.0/24 -o $NIC -j MASQUERADE
ExecStop=$IPT -D FORWARD -s 10.8.0.0/24 -j ACCEPT
ExecStop=$IPT -D FORWARD -d 10.8.0.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable pi-node-nat
systemctl restart pi-node-nat

if command -v ufw >/dev/null && grep -q "Status: active" <<<"$(ufw status)"; then
    ufw allow "$PORT/$PROTO"
    ufw allow "$PANEL_PORT/tcp"
    ufw allow 31400:31409/tcp
    ufw route allow in on tun0 out on "$NIC"
    systemctl restart pi-node-nat
fi

systemctl enable openvpn-server@server
systemctl restart openvpn-server@server
sleep 2
systemctl is-active --quiet openvpn-server@server || die "OpenVPN 启动失败: journalctl -u openvpn-server@server"

# ---------- 客户端文件 ----------
PKI=$DIR/easy-rsa/pki
OVPN=/root/$CLIENT.ovpn
( umask 077
cat > "$OVPN" <<OV
client
dev tun
proto $PROTO
remote $SERVER_IP $PORT
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
data-ciphers AES-256-GCM:AES-128-GCM
auth SHA256
verb 3
<ca>
$(cat "$PKI/ca.crt")
</ca>
<cert>
$(openssl x509 -in "$PKI/issued/$CLIENT.crt")
</cert>
<key>
$(cat "$PKI/private/$CLIENT.key")
</key>
<tls-crypt>
$(cat "$DIR/tc.key")
</tls-crypt>
OV
)
chmod 600 "$OVPN"

# ---------- socat 面板 ----------
say "安装 socat 面板"
PASS=""
[ -f /opt/socat-panel/panel.json ] || PASS=$(openssl rand -hex 8)
TMP=$(mktemp -d)
curl -fsSL "$RAW/install.sh" -o "$TMP/install.sh"
PANEL_PASS="$PASS" PANEL_PORT=$PANEL_PORT bash "$TMP/install.sh"
rm -rf "$TMP"

say "添加转发规则 31400-31409 -> $CLIENT_IP"
systemctl stop socat-panel
python3 - "$CLIENT_IP" <<'PY'
import json, os, secrets, sys
f = "/opt/socat-panel/panel.json"
with open(f, encoding="utf-8") as h:
    cfg = json.load(h)
for port in range(31400, 31410):
    cfg["rules"] = [r for r in cfg["rules"] if r["listen_port"] != port]
    cfg["rules"].append({"id": secrets.token_hex(4), "name": "pi", "bind": "0.0.0.0",
                         "listen_port": port, "target_host": sys.argv[1],
                         "target_port": port, "autostart": True})
with open(f, "w", encoding="utf-8") as h:
    json.dump(cfg, h, ensure_ascii=False, indent=2)
os.chmod(f, 0o600)
PY
systemctl start socat-panel
sleep 5
for p in $(seq 31400 31409); do
    busy t "$p" || die "端口 $p 转发未启动，查看 /opt/socat-panel/socat.log"
done

URL=$(socat-panel url)
PANEL_PATH=$(python3 -c 'import json;print(json.load(open("/opt/socat-panel/panel.json"))["path"])')
CUR_PORT=$(python3 -c 'import json;print(json.load(open("/opt/socat-panel/panel.json"))["port"])')
echo
say "全部完成"
echo "客户端配置: $OVPN"
echo "固定内网IP: $CLIENT_IP"
echo "面板链接:   http://$SERVER_IP:$CUR_PORT/$PANEL_PATH/"
if [ -n "$PASS" ]; then echo "账号: admin   密码: $PASS"; else echo "面板账号密码沿用原设置"; fi
echo "请在云安全组放行: $PORT/$PROTO、TCP 31400-31409、TCP $CUR_PORT(建议只允许你自己的IP)"

if [ -n "$ROOT_HINT" ]; then
    echo
    say "提醒: $ROOT_HINT (ssh root@$SERVER_IP)"
    echo "    请先在新窗口测试，能登录后再关闭当前窗口"
fi
