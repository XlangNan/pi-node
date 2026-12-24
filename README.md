# pi-node

Pi 节点服务器一键部署脚本：**root 登录 + OpenVPN + 固定内网 IP + socat 端口转发面板**。

适用场景：运行 Pi Node 的电脑没有公网 IP，借助一台有公网 IPv4 的服务器提供端口。

```
外网 ──> 服务器公网IP:31400-31409 ──(socat)──> VPN 10.8.0.100 ──> 节点电脑
```

## 一、准备工作

- Ubuntu 22.04 或更高版本的服务器，建议全新系统
- 独立的公网 IPv4
- 能用密钥文件或“用户名 + 密码”登录，且该用户有 `sudo` 权限
- 一台运行 Pi Node 的电脑

## 二、一键安装

普通用户（如 `ubuntu`）：

```bash
curl -fsSL https://raw.githubusercontent.com/XlangNan/pi-node/main/pi-node.sh -o pi-node.sh && sudo bash pi-node.sh
```

已经是 `root`：

```bash
curl -fsSL https://raw.githubusercontent.com/XlangNan/pi-node/main/pi-node.sh -o pi-node.sh && bash pi-node.sh
```

## 三、安装时的选项

### 1. 登录方式

| 选项 | 脚本做什么 | 之后怎么登录 |
|---|---|---|
| 1 密钥文件 | 把当前用户的公钥复制给 root，root 仅限密钥登录 | `root` + 原私钥 |
| 2 用户名 + 密码 | 安装 `fail2ban`，设置 root 密码（至少 12 位），开启密码登录 | `root` + 新密码 |
| 3 跳过 | 不修改 SSH | 不变 |

选 1 或 2 后，如果是普通用户运行，脚本会提示改用 root：

1. **保留当前窗口**，另开一个窗口用 `root` 登录。
2. 登录成功后，在原窗口按回车退出。
3. 在 root 窗口重新执行安装命令，登录方式选 **3**。

也可以输入 `c` 回车，直接在当前窗口继续安装。

### 2. OpenVPN 参数

| 项目 | 默认值 | 说明 |
|---|---|---|
| 端口 | 1194 | TCP 模式下不能用 8080 和 31400-31409 |
| 客户端名称 | pinode | 只能用字母、数字、`_`、`-` |
| 协议 | UDP | UDP 连不上或不稳定时可选 TCP |

## 四、放行云防火墙

在云服务商控制台添加入站规则（AWS Lightsail 在实例的 **Networking → IPv4 Firewall**）：

| 协议 | 端口 | 用途 |
|---|---|---|
| UDP 或 TCP | 1194（或您设置的端口） | OpenVPN |
| TCP | 31400-31409 | Pi 节点 |
| TCP | 8080 | 面板，建议只允许您自己的 IP |
| TCP | 22 | SSH，建议只允许您自己的 IP |

## 五、连接节点电脑

1. 从服务器下载 `/root/pinode.ovpn`（文件名随客户端名称变化）。在自己电脑上执行：

   ```bash
   scp -i 私钥文件 root@服务器IP:/root/pinode.ovpn .
   ```

   密码登录则去掉 `-i 私钥文件`。
2. 节点电脑安装 [OpenVPN Connect](https://openvpn.net/client/)，导入该文件并连接。
3. 确认拿到的内网地址是 `10.8.0.100`。
4. 在节点电脑的系统防火墙放行 TCP 31400-31409。
5. 启动 Pi Node，在软件里检查端口状态。

连接后，节点电脑的上网流量会经过服务器，会消耗服务器流量。一个 `.ovpn` 文件只给一台电脑使用。

## 六、面板管理

安装结束时会显示面板链接、账号 `admin` 和随机密码。**密码请立即保存。**

| 命令 | 作用 |
|---|---|
| `socat-panel url` | 显示面板链接 |
| `socat-panel reset-password` | 重置密码 |
| `socat-panel reset-path` | 更换访问路径 |
| `socat-panel port 端口` | 修改面板端口 |
| `socat-panel status` | 查看状态 |
| `socat-panel restart` | 重启面板 |

面板使用 HTTP 明文。如不想对公网开放，可关闭云防火墙的 8080，用 SSH 隧道访问：

```bash
ssh -i 私钥文件 -L 8080:127.0.0.1:8080 root@服务器IP
```

然后在浏览器打开 `http://127.0.0.1:8080/访问路径/`。

## 七、检查与排错

```bash
systemctl status openvpn-server@server    # VPN 是否运行
ss -lntp | grep -E ':3140[0-9]\b'         # 应有 10 个监听端口
cat /run/openvpn-server/status-server.log # 在线客户端和内网 IP
journalctl -u openvpn-server@server -n 50 # VPN 日志
tail -n 50 /opt/socat-panel/socat.log     # 转发日志
```

| 现象 | 检查方法 |
|---|---|
| VPN 连不上 | 云防火墙的端口和协议是否与安装时一致 |
| 节点端口不通 | VPN 是否在线、IP 是否为 `10.8.0.100`、节点电脑防火墙、Pi Node 是否运行 |
| 面板打不开 | 8080 是否放行，链接里的访问路径是否完整 |
| 端口被占用 | 旧的 `nohup socat` 进程可用 `pkill socat` 停止 |
| SSH 突然连不上（密码模式） | 多次输错密码会被 `fail2ban` 暂时封禁，稍后再试 |

## 八、重复运行

再次运行脚本会沿用已有的端口、名称、协议和面板密码，并把 31400-31409 的规则恢复为指向 `10.8.0.100`。

- 脚本不支持直接修改 VPN 端口或协议，也不支持添加第二个客户端。
- 检测到其他方式安装的 OpenVPN 时会停止，避免覆盖。

## 九、相关文件

| 路径 | 内容 |
|---|---|
| `/etc/openvpn/server/server.conf` | VPN 配置 |
| `/etc/openvpn/server/ccd/` | 固定 IP 配置 |
| `/etc/ssh/sshd_config.d/00-root-*.conf` | root 登录设置 |
| `/etc/systemd/system/pi-node-nat.service` | 上网转发规则 |
| `/opt/socat-panel/` | 面板和转发规则 |

## 安全提醒

- 不要把 `.ovpn`、私钥、`panel.json` 或任何密码上传到 GitHub。
- 开放 root 登录后，私钥或密码泄露等于整台服务器失控。
- 面板程序安装时从 [XlangNan/socat-panel](https://github.com/XlangNan/socat-panel) 下载，该仓库需保持公开。
