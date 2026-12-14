# sing-box Manager

面向轻量 VPS 的 sing-box 一键安装与运维管理脚本，支持多种 Linux 发行版，集成 Trojan、Hysteria2（HY2）、AnyTLS、TLS 自动续期、TCP BBR 网络优化，以及带密码保护的 HTTPS 客户端配置面板。

![Version](https://img.shields.io/badge/version-2.0.1-blue)
![Platform](https://img.shields.io/badge/platform-Linux-lightgrey)
![Architecture](https://img.shields.io/badge/arch-amd64%20%7C%20arm64-blue)
![Deployment](https://img.shields.io/badge/deployment-systemd-green)

无需 Docker、数据库或常驻 Python Web 服务。适用于个人及家庭的轻量网络服务部署，例如 2 vCPU / 1 GB RAM / 40 GB Disk 的 VPS。

## 功能特性

- **跨发行版部署**：自动识别 Linux 发行版、CPU 架构及软件包管理器。
- **多协议支持**：Trojan、Hysteria2、AnyTLS，可独立启用、禁用和修改端口，各协议使用独立随机密码。
- **原生运行**：使用官方 sing-box 二进制发布包，systemd 管理服务，支持开机启动及故障重启。
- **版本管理**：安装稳定版或指定版本，下载时校验 GitHub 发布资产的 SHA-256，支持升级、回滚及查看历史版本。
- **TLS 管理**：使用 Certbot 申请 Let's Encrypt 证书，自动检查续期并更新服务证书。
- **网络优化**：支持 TCP BBR / CUBIC 切换，配置 FQ 队列调度。
- **客户端配置面板**：HTTPS、密码认证、二维码、节点链接复制、sing-box JSON 配置片段下载。
- **Shadowrocket 订阅**：可选启用订阅地址，支持令牌轮换和禁用。
- **运维管理**：交互菜单及 CLI 子命令，支持日志、状态查询、配置备份、恢复、诊断和卸载。
- **安全保护**：不自动关闭 SELinux、不覆盖自定义防火墙，不自动修改 SSH 端口；配置变更前检查并备份，失败时尝试回滚。

## 系统支持

| 发行版 | 目标适配版本 | 软件包管理器 |
| --- | --- | --- |
| Debian | 12 / 13 | APT |
| Ubuntu | 22.04 / 24.04 LTS | APT |
| Rocky Linux | 9 / 10 | DNF |
| AlmaLinux | 9 / 10 | DNF |
| CentOS Stream | 9 / 10 | DNF |

- CPU 架构：`x86_64`（AMD64）、`aarch64`（ARM64）。
- 服务管理：必须使用 systemd。
- 建议系统：Debian 12 / 13 Minimal。
- 建议资源：2 vCPU、1 GB RAM 或以上；实际资源需求取决于连接数与负载。

> 上述系统已编写适配逻辑，但尚未逐个完成真实 VPS 的安装和端到端测试。请勿将目标适配范围视为经过认证的兼容性矩阵。

## 快速开始

### 1. 准备服务器与域名

- 推荐使用尚未部署 sing-box 或 Nginx 的全新 VPS，拥有 root 权限及可从公网访问的 IPv4 地址。
- 准备一个域名，例如 `proxy.example.com`，添加 A 记录指向 VPS 的公网 IPv4。
- 如果使用 Cloudflare DNS，请设为 **DNS only（灰色云朵）**。当前脚本默认仅监听 IPv4，不要配置不可用的 AAAA 记录。
- 确保系统时间正确，能访问 GitHub、系统软件仓库以及 Let's Encrypt。
- 在云服务商防火墙、安全组中放行下文所列的必要端口。

### 2. 获取并执行脚本

在 VPS 上以 root 用户身份执行（非 root 用户可先执行 `sudo -i`）。直接从 [GitHub 仓库](https://github.com/memetea/sing-box-manager) 下载管理脚本，无需手动上传，也无需安装 Git：

```bash
curl -fsSL \
  https://raw.githubusercontent.com/memetea/sing-box-manager/main/sing-box-manager.sh \
  -o /usr/local/sbin/sing-box-manager \
  && chmod 755 /usr/local/sbin/sing-box-manager
```

脚本将永久保存在 `/usr/local/sbin/sing-box-manager`。请先审阅下载的脚本，再执行安装：

```bash
sing-box-manager install
```

也可以直接运行 `sing-box-manager`，在交互菜单中选择 Install。

安装程序会提示输入域名和 ACME 联系邮箱。也可以直接传入参数：

```bash
sing-box-manager install proxy.example.com admin@example.com
```

> 此安装方式需要 v2.0.1 或更新版本。v2.0 会将已保存到目标位置的管理脚本误判为冲突部署。上述下载命令适用于首次安装；已有部署请先备份管理脚本，不要重新执行 install。`main` 分支内容可能变化，生产环境建议使用已审核的固定提交版本。

默认安装三个协议及 HTTPS 面板，自动生成独立密码、申请证书、配置服务和尝试开启 BBR。

如需指定 sing-box 版本，可在邮箱之后添加版本号（必须是实际存在的稳定版，且不低于 1.12.0）：

```bash
sudo sing-box-manager install proxy.example.com admin@example.com 1.12.0
```

上面的版本号仅用于演示参数格式，新部署建议使用当前稳定版而不是刻意安装旧版本。

### 3. 开始管理

安装完成后，可在任意目录执行以下命令打开管理菜单：

```bash
sudo sing-box-manager
```

查看服务运行状态和客户端配置：

```bash
sudo sing-box-manager status
sudo sing-box-manager client
```

## 默认端口

| 服务 | 端口 | 传输协议 | 用途 |
| --- | ---: | --- | --- |
| Trojan | 443 | TCP | 代理连接 |
| Hysteria2 | 443 | UDP | QUIC 代理连接 |
| AnyTLS | 8443 | TCP | 代理连接 |
| HTTPS 面板 | 9443 | TCP | 查看客户端配置及二维码 |
| ACME HTTP-01 | 80 | TCP | TLS 证书申请与自动续期 |

Trojan 与 Hysteria2 使用不同的传输层协议，可以共用同一端口号。请保持 SSH 原有访问规则，并确保 TCP 80 在证书续期时仍可从公网访问且未被其他服务占用。

脚本只适配已经运行的 UFW 或 firewalld，不会自动启用防火墙。若使用独立 nftables 规则或云防火墙，请自行放行所需端口。

## 自定义安装

通过环境变量修改默认配置：

```bash
sudo env TROJAN_PORT=443 HY2_PORT=443 ANYTLS_PORT=10443 \
  PANEL_PORT=9443 \
  /usr/local/sbin/sing-box-manager install proxy.example.com admin@example.com
```

仅安装 Trojan 和 Hysteria2：

```bash
sudo env PROTOCOLS=trojan,hysteria2 \
  /usr/local/sbin/sing-box-manager install proxy.example.com admin@example.com
```

不安装网页面板：

```bash
sudo env ENABLE_PANEL=0 \
  /usr/local/sbin/sing-box-manager install proxy.example.com admin@example.com
```

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `TROJAN_PORT` | `443` | Trojan TCP 端口 |
| `HY2_PORT` | `443` | Hysteria2 UDP 端口 |
| `ANYTLS_PORT` | `8443` | AnyTLS TCP 端口 |
| `PANEL_PORT` | `9443` | HTTPS 面板 TCP 端口 |
| `PROTOCOLS` | `trojan,hysteria2,anytls` | 逗号分隔的协议列表 |
| `ENABLE_PANEL` | `1` | `0` 表示不安装面板 |
| `FIREWALL_ZONE` | 自动识别 | 指定已启用的 firewalld 区域 |
| `REUSE_NGINX` | `0` | `1` 允许复用未运行的 Nginx 软件包；不会接管正在运行的 Nginx |

TCP 服务端口不得相互冲突；端口 80 保留用于证书管理。安装时关闭的面板目前需要重新部署才能启用。

## 客户端配置面板

安装完成后，在浏览器访问（替换为实际域名及端口）：

```text
https://proxy.example.com:9443/
```

浏览器会提示输入用户名和密码：

- 用户名：`admin`
- 初始密码：自动生成，保存在仅 root 可读的文件中。

查看登录信息：

```bash
sudo cat /etc/sing-box-manager/panel-login.txt
```

修改网页登录密码：

```bash
sudo sing-box-manager panel password
```

面板支持查看节点信息、显示或隐藏密码、一键复制、扫描二维码、下载 `outbounds.json`。二维码通过服务器上的 `qrencode` 本地生成，不会将节点密码发送给第三方二维码服务。

`outbounds.json` 是 sing-box 客户端配置片段，而不是包含 DNS、路由、TUN 等设置的完整客户端配置文件。请按客户端实际需要合并。

使用 Shadowrocket（小火箭）时，请选择支持相应协议的版本，通过客户端扫码或导入分享链接。客户端对 AnyTLS URI 和订阅格式的兼容性仍需实际验证。

### Shadowrocket 订阅

订阅默认关闭。需要时执行：

```bash
sudo sing-box-manager subscription on
sudo sing-box-manager subscription info
```

将输出的 HTTPS 订阅地址导入支持相应格式的客户端。订阅返回 Base64 编码的节点 URI 列表，修改代理配置后会自动更新内容。

```bash
sudo sing-box-manager subscription rotate  # 更换访问令牌
sudo sing-box-manager subscription off     # 禁用订阅
```

**订阅 URL 本身就是访问凭证**，无需面板登录密码即可读取节点列表。请勿将其发到公开仓库、Issue 或日志中。令牌泄露后应立即轮换，并考虑重置代理密码。

## 管理命令

不带参数运行 `sudo sing-box-manager` 可打开交互菜单；每次选择执行一个操作。也支持以下 CLI 命令，适合远程运维或自动化调用。

以下命令假设已经拥有 root 权限，非 root 用户请加 `sudo`。

### 服务及诊断

| 命令 | 说明 |
| --- | --- |
| `sing-box-manager status` | 查看版本、服务、续期定时器及拥塞控制状态 |
| `sing-box-manager start` | 启动代理服务 |
| `sing-box-manager stop` | 停止代理服务 |
| `sing-box-manager restart` | 重启代理服务 |
| `sing-box-manager logs` | 实时查看代理日志（Ctrl+C 退出） |
| `sing-box-manager client` | 查看节点 URI 及 JSON 文件位置 |
| `sing-box-manager doctor` | 检查配置、端口、证书及服务状态 |
| `sing-box-manager help` | 查看参数说明 |

### 协议管理

```bash
sing-box-manager password trojan       # 重新生成 Trojan 密码
sing-box-manager password hysteria2    # 重新生成 HY2 密码
sing-box-manager password anytls       # 重新生成 AnyTLS 密码
sing-box-manager port anytls 10443     # 修改端口
sing-box-manager protocol anytls off  # 禁用协议
sing-box-manager protocol anytls on   # 启用协议
```

必须至少保留一个启用的代理协议。变更前会检查配置、检测新端口冲突并备份，成功后刷新面板及订阅。旧的防火墙规则不会自动删除，必要时请手动清理。

### 面板管理

| 命令 | 说明 |
| --- | --- |
| `sing-box-manager panel info` | 查看访问地址与登录信息位置 |
| `sing-box-manager panel refresh` | 重新生成网页、二维码和客户端配置 |
| `sing-box-manager panel password` | 修改面板密码 |
| `sing-box-manager panel start` | 启动面板服务 |
| `sing-box-manager panel stop` | 停止面板服务 |

### 版本管理

```bash
sing-box-manager update            # 升级至最新稳定版
sing-box-manager versions          # 查看本机已保存版本
sing-box-manager rollback          # 回滚到上一次切换前的版本
```

`update <version>` 支持下载指定稳定版，`rollback <version>` 支持切换到已安装的指定版本。切换前会使用目标版本验证现有配置，若启动失败则尝试恢复旧版本。脚本不会自动升级 sing-box 二进制文件。

### TLS 证书与拥塞控制

```bash
sing-box-manager cert info         # 查看证书信息
sing-box-manager cert renew        # 检查并尝试续期
sing-box-manager cert test         # ACME 续期模拟测试
sing-box-manager congestion        # 查看当前 TCP 拥塞控制算法
sing-box-manager congestion bbr    # 启用 BBR + FQ
sing-box-manager congestion cubic  # 切换 CUBIC + FQ
```

BBR 需要宿主机内核支持。Trojan 和 AnyTLS 使用 TCP；Hysteria2 使用 UDP/QUIC，其拥塞控制并不直接由 Linux 的 TCP BBR 设置决定。

### 备份、恢复与卸载

```bash
sing-box-manager backup
sing-box-manager restore /var/backups/sing-box-manager/<实际备份目录名>
sing-box-manager uninstall
```

恢复命令面向同一域名、邮箱和面板设置的现有部署。备份包含代理配置、管理状态及版本记录，不包含完整系统、证书、面板密码或订阅令牌，也不会自动恢复历史二进制版本。

卸载需要输入 `REMOVE` 确认。卸载会删除管理脚本、代理程序和面板，但保留备份、证书、依赖软件包、已添加的防火墙和 SELinux 规则，以及当前生效的 sysctl 参数。

## 部署结构

```mermaid
flowchart TD
    C[客户端] -->|TCP 443| S[sing-box / systemd]
    C -->|UDP 443| S
    C -->|TCP 8443| S
    B[浏览器 / Shadowrocket 订阅] -->|HTTPS 9443| N[Nginx 静态配置面板]
    M[sing-box Manager] --> S
    M --> N
    A[Certbot / 续期定时器] --> T[TLS 证书]
    T --> S
    T --> N
```

### 文件及服务

| 路径 | 用途 |
| --- | --- |
| `/usr/local/sbin/sing-box-manager` | 管理命令 |
| `/usr/local/lib/sing-box-manager/versions/` | sing-box 各版本二进制文件 |
| `/etc/sing-box-manager/state.json` | 管理状态及协议密码 |
| `/etc/sing-box-manager/config.json` | 服务端配置 |
| `/etc/sing-box-manager/outbounds.json` | 客户端 JSON 配置片段 |
| `/etc/sing-box-manager/links.txt` | 客户端节点链接 |
| `/etc/nginx/sing-box-manager/` | 面板 Nginx 配置及认证文件 |
| `/var/www/sing-box-manager/` | 静态网页与二维码 |
| `/etc/letsencrypt/` | TLS 证书与续期配置 |
| `/etc/sysctl.d/99-sing-box-manager.conf` | 拥塞控制参数 |
| `/var/backups/sing-box-manager/` | 配置备份 |

systemd 服务名称：

- `sing-box-manager-proxy.service`：代理服务。
- `sing-box-manager-panel.service`：HTTPS 面板服务（如已启用）。
- `sing-box-manager-renew.timer`：证书续期定时器。

推荐通过管理命令修改代理参数，避免直接编辑 JSON 导致管理状态与实际配置不一致。

## 安全说明

- 面板仅用于分发客户端配置，不开放在线修改服务端配置或执行系统命令的接口。
- 面板使用 HTTPS、HTTP Basic Auth、bcrypt 密码哈希、访问限流及禁止缓存响应头。
- 面板访问日志默认关闭；节点二维码、URI、订阅令牌及备份均含敏感信息。
- 不关闭 SELinux；如出现端口类型冲突，应更换面板端口或检查系统策略。
- 建议仅对可信来源 IP 开放面板端口，并及时安装系统安全更新。
- 脚本需要 root 权限且会安装软件、创建服务和调整网络参数；运行前请审阅源代码，生产环境请先备份。

## 常见问题

**证书申请失败？**

检查 A 记录是否指向 VPS、Cloudflare 是否为 DNS only、TCP 80 是否公网可达、是否有其他 Web 服务占用端口，以及系统时间是否正确。

**安装后客户端连接失败？**

运行 `sudo sing-box-manager doctor`，检查监听端口、服务状态及证书。确认云防火墙放行相应 TCP/UDP 端口，并检查客户端的域名、密码及 SNI 设置。HY2 需要 UDP 可达。

**BBR 无法启用？**

运行 `sysctl net.ipv4.tcp_available_congestion_control` 检查内核支持情况。部分 VPS 虚拟化环境可能限制内核模块或 sysctl 参数。脚本在安装过程中会尝试启用 BBR，失败时保留可用的 TCP 设置。

**能否覆盖旧版 sing-box 或已运行的 Nginx？**

不能自动迁移。脚本面向全新 VPS，会拒绝检测到的冲突部署。请先备份旧配置，再独立规划迁移。安装失败也可能留下部分配置和依赖，请检查错误信息及服务状态，不要直接反复覆盖安装。

**首次安装提示 Existing sing-box or conflicting managed paths？**

如果使用直接下载至 `/usr/local/sbin/sing-box-manager` 的方式，请确认仓库脚本已更新为 v2.0.1 或更新版本。新版允许从该路径直接安装，并会显示具体冲突项。如果仍有冲突，请检查提示中的文件及服务，不要盲目删除已有配置。

**二维码或订阅不能导入？**

检查客户端是否支持相应协议及 URI 格式，尤其是 AnyTLS。也可在面板中复制参数手动添加节点。反馈问题时请隐藏密码、节点 URI、订阅令牌及其他敏感信息。

## 当前状态与限制

本项目当前为 v2.0.1，跨发行版安装适配及管理功能已编写。各发行版真实安装、SELinux Enforcing、实际 ACME 申请与续期、Shadowrocket 扫码及订阅等仍需端到端验证。脚本依赖 GitHub Release API 提供的资产 SHA-256 digest，缺少校验值时会拒绝下载。

欢迎通过 GitHub Issues 提交问题和改进建议。请附上发行版、架构、sing-box 版本、相关命令及脱敏后的日志。

## 相关项目

- [sing-box](https://github.com/SagerNet/sing-box) · [官方文档](https://sing-box.sagernet.org/)
- [Certbot](https://certbot.eff.org/) · [Let's Encrypt](https://letsencrypt.org/)
- [Nginx](https://nginx.org/)
- [AnyTLS](https://github.com/anytls/anytls-go)

本项目是独立的安装与运维辅助脚本，并非 sing-box 或 Shadowrocket 的官方项目。请遵守所在地法律法规、服务商使用条款及相关上游软件许可证。
