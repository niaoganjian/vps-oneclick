# vps-oneclick

[![shellcheck](https://github.com/niaoganjian/vps-oneclick/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/niaoganjian/vps-oneclick/actions/workflows/shellcheck.yml) [![license](https://img.shields.io/github/license/niaoganjian/vps-oneclick)](LICENSE)

把一台新 VPS 一键重装成 **Debian 13**，再完成常用优化和安全加固。脚本只有一个 Bash 文件，有交互菜单，也能直接用命令行跑。

> **重装系统这一步调用的是 [bin456789/reinstall](https://github.com/bin456789/reinstall)（王煎饼的一键 DD / 重装脚本）**，本仓库没有重新实现。脚本会先从 GitHub 下载它，下载失败再走作者的国内镜像 cnb.cool。感谢原作者。

![交互菜单](docs/screenshots/menu.svg)

**特点**：每项改动前自动备份，并生成能直接复制执行的回滚说明 · 装完自检（防爆破会真的封一次测试地址）· 单文件、无遥测、不插广告 · 在两台低配 KVM 上从零重装、故障注入、逐项回滚实测过。

<table><tr>
<td><img src="docs/screenshots/check.svg" alt="检查结果"></td>
<td><img src="docs/screenshots/rollback.svg" alt="自动生成的回滚说明"></td>
</tr></table>

---

## 功能一览

| 功能 | 说明 |
|---|---|
| 重装 Debian 13 | 调用 bin456789/reinstall，**会清空整块硬盘**。支持密码或公钥登录、自定义 SSH 端口 |
| 系统更新、常用工具 | `full-upgrade`，并安装 curl、vim、htop、unzip、jq、dig、iperf3、mtr |
| XanMod 内核 | 自动识别 CPU 等级，选装 v1、v2 或 v3 版本。非 x86_64、开着 Secure Boot、读不到 Secure Boot 状态时都会跳过 |
| BBR + fq | 开启 BBR 拥塞控制和 fq 队列 |
| SSH 防爆破 | fail2ban：10 分钟内失败 5 次封 1 小时，使用 nftables。装完会真的封一次测试地址来自检 |
| 时钟同步 | chrony，时区设为北京时间（SS2022 等协议对时间敏感） |
| 交换区 | 按内存自动定大小，建 `/swapfile` 并写入 fstab |
| 禁用 IPv6（可选） | 会先确认当前 SSH 不依赖 IPv6，防止把自己锁在外面 |
| 禁止中国大陆直连（可选） | nftables + APNIC 官方数据。默认放行当前 SSH 端口，支持白名单 |
| 禁 ping（可选） | 不回应 ICMP echo，ping.pe 这类探测会显示 100% 丢包 |
| 检查结果 | 一条命令核对以上各项是否生效 |
| 备份与回滚 | 除重装外，**每项改动前都自动备份**，并生成可以直接复制执行的回滚说明 |

## 适用范围

- **面向国外 VPS。** 国内机器访问 XanMod 软件源很慢，内核基本装不上；下载 APNIC 数据会超时，禁大陆无法启用（禁大陆本来也只对国外机器有意义）。重装和其余功能在国内机器上未做实测。
- 重装：bin456789/reinstall 支持的绝大多数 KVM / 独服都能用，详见上游说明。
- 初始化和其余功能：针对 **Debian 13**，需要 root 和 systemd。作者在两台 KVM 上做过完整实测（1 核 1G，以及 1 核 453M、5G 硬盘）：从零重装、重复执行、故障注入、照回滚说明逐项回滚、多次重启。
- 时钟同步：如果机房会丢 NTP 包，新装的 chrony 可能 30 秒内同步不上，脚本会尝试改回系统自带的 timesyncd，并在结尾提示。原来就装着 chrony 的，脚本仍会更新、启用并重启它，只是同步不上时不改回 timesyncd；timesyncd 配了自定义时间源的，保留原配置不替换。
- OpenVZ、LXC 这类容器 VPS 不能换内核，也不能重装，不适用。

---

## 快速开始

### 第一步：重装（会清空整盘）

在**旧系统**上以 root 执行：

```bash
curl -fsSLo vps.sh https://raw.githubusercontent.com/niaoganjian/vps-oneclick/v0.1.4/vps.sh
sha256sum vps.sh       # 与 Release 页面公布的 SHA256 对照
bash vps.sh            # 进入菜单，选 1
```

> 上面固定的是 [v0.1.4 正式版](https://github.com/niaoganjian/vps-oneclick/releases/tag/v0.1.4)。想用最新开发版，把网址里的 `v0.1.4` 换成 `main`。

也可以直接用命令行：

```bash
# 公钥登录（推荐）：公钥会成为唯一凭据，脚本会先校验并显示指纹
bash vps.sh reinstall --ssh-key "ssh-ed25519 AAAA... you@pc" --ssh-port 22

# 密码登录
bash vps.sh reinstall --password '你的密码' --ssh-port 22
```

脚本会自动重启开始重装，耗时取决于机器和网络。重装期间可以在服务商的 VNC 里看进度。

> 注意：新系统 SSH 端口填多少，装好后就用这个端口连，用户名是 `root`。

### 第二步：初始化

装好后登录新系统。新系统是精简版，先装 curl：

```bash
apt-get update && apt-get install -y curl
curl -fsSLo vps.sh https://raw.githubusercontent.com/niaoganjian/vps-oneclick/v0.1.4/vps.sh
bash vps.sh            # 菜单选 2，逐项选择 y/n
```

用命令行跑时，**必须**用 `F2B_DIRECT=1` 确认 SSH 是直连本机的，否则不装防爆破（原因见下文「常见问题」）：

```bash
F2B_DIRECT=1 bash vps.sh init                    # 保留 IPv6
F2B_DIRECT=1 bash vps.sh init --disable-ipv6     # 同时禁用 IPv6
```

### 第三步：重启并检查

```bash
reboot
# 重启后重新登录
bash vps.sh check
```

最后一行显示 `✔ 全部检查通过` 就完成了。如果显示「没有异常项；以下优化未启用」，说明有些项目你没选装（比如防爆破、交换区），是有意的就可以忽略；显示红色 `✘` 就按上面各行的提示处理。

---

## 全部命令

| 命令 | 作用 |
|---|---|
| `bash vps.sh` | 交互菜单 |
| `bash vps.sh reinstall [参数]` | 重装 Debian 13。参数见下表 |
| `bash vps.sh init [--disable-ipv6]` | 初始化全套 |
| `bash vps.sh check` | 检查各项结果，有异常时退出码为 1 |
| `bash vps.sh fail2ban` | 单独安装或修复 SSH 防爆破（命令行要加 `F2B_DIRECT=1`） |
| `bash vps.sh clock` | 单独设置时钟同步和北京时区 |
| `bash vps.sh swap` | 单独建交换区，或给在用但没登记的交换区补登记到 fstab |
| `bash vps.sh ipv6` | 单独禁用 IPv6 |
| `bash vps.sh cnblock` | 禁止中国大陆直连本机。重跑一次会更新数据并应用白名单 |
| `bash vps.sh cnblock off` | 撤销禁大陆 |
| `bash vps.sh noping` | 禁 ping |
| `bash vps.sh noping off` | 恢复回应 ping |

`reinstall` 只接受下面这些完整写法，其余一律拒绝，防止被缩写参数绕过校验：

| 参数 | 说明 |
|---|---|
| `--password 密码` | root 密码登录 |
| `--ssh-key 公钥或公钥文件` | 公钥登录。只接受内联公钥或本地文件，不接受 URL |
| `--ssh-port 端口` | 新系统的 SSH 端口 |
| `--username 用户名` | 默认 root |
| `--web-port 端口`、`--hold 值`、`--no-cloud-kernel` | 原样传给 bin456789/reinstall |

可选的环境变量：

| 变量 | 作用 |
|---|---|
| `F2B_DIRECT=1` | 确认 SSH 客户端直连本机（不经 frp、HAProxy、容器转发），命令行装防爆破时必须带 |
| `F2B_ADMIN=1.2.3.4` | 把你自己的管理出口 IP 加进防爆破白名单 |
| `SWAP_MB=2048` | 指定交换区大小（MB），默认按内存自动计算 |
| `NO_COUNTDOWN=1` | 重装前不再等 5 秒倒计时 |

---

## 禁止中国大陆直连（cnblock）

```bash
bash vps.sh cnblock
```

- 数据来自 APNIC 官方分配表，包含 IPv4（约 8800 段）和 IPv6（约 2000 段）。数据明显偏少时，判定为下载不完整，不做改动。
- **默认放行 SSH 端口**，人在国内也能照常登录管理。注意：放行的是执行这条命令时 sshd 实际监听的端口。**以后改了 SSH 端口，先别断开当前连接，重跑 `bash vps.sh cnblock`，再用新端口测试登录。**
- 来自大陆的连接：本机正在监听的服务端口一律丢弃（包括已经建立的连接），其他新建连接也拒绝。本机主动访问国内网站的回程流量不受影响。
- 白名单：在 `/etc/vps-oneclick/cnblock-allow.txt` 里每行写一个 IP 或 CIDR，然后重跑 `bash vps.sh cnblock`。
- 开机自动加载，加载时机在网卡起来之前。数据不会自动更新，需要更新时手动重跑一次。
- Docker 映射出来的端口、iptables/nftables 做的 DNAT 端口转发，同样拦截来自大陆的连接；容器自己访问国内、经本机 DNAT 转到大陆后端的回程不受影响。**本机如果是给国内用户用的 DNAT 中转机，不要启用。**
- 不覆盖：Docker 给容器直接分配公网 IPv6、不做 NAT 的路由模式（不经过 DNAT）。

## 备份与回滚

除重装外，每次改动前，脚本都会把要改的文件和原来的状态备份到：

```
/root/vps-oneclick-bak/<时间>-<功能>-XXXX/
    ├── 原文件……
    └── 回滚说明.txt
```

`回滚说明.txt` 里的命令都带实际路径，复制就能执行，执行后主要配置和服务状态会回到执行这一项之前（例外见下）。

> **例外：系统全量更新（full-upgrade）回滚不了，初始化结尾的 `apt-get autoremove` 也不在回滚范围内。** 旧版本的软件包通常已经不在源里了，脚本只能保存升级前的软件包和版本清单（`packages-before.txt`），方便对比。在意这一点的话，请在初始化前先用服务商面板做一次系统快照。重装也一样，会清空整盘，无法回滚。

例如：

```
vps.sh bbr 执行前的备份（2026-12-16 12:46:41）
  原来不存在：/etc/sysctl.d/99-bbr.conf

恢复到执行前：
  rm -f /etc/sysctl.d/99-bbr.conf
  sysctl -w net.core.default_qdisc=pfifo_fast net.ipv4.tcp_congestion_control=cubic
```

回滚按**执行前的真实状态**生成，比如：
- fail2ban 原来是停着的，回滚后还是停着；
- IPv6 按每个网卡原来的值恢复；
- 时钟原来用的是 timesyncd，就换回 timesyncd；
- XanMod 只卸掉本次新装的包，你用 `apt-mark hold` 锁定的包不会动；
- 脚本顺带装的辅助包（gnupg、wget、python3-systemd 等）只有原来没装的才卸，卸完留下的依赖库按说明执行 `apt-get autoremove` 清理。

备份失败的项目一律跳过、不做改动，init 会在结尾列出被跳过的项目，并以退出码 1 结束。

## 脚本会改动什么

| 功能 | 写入或修改 | 需要重启 | 能否回滚 |
|---|---|---|---|
| 重装 | 整块硬盘（交给 bin456789/reinstall） | 是 | **不能** |
| 系统更新 | 全部已装软件包升级到最新 | 内核更新后建议 | **不能**（只留升级前的包清单） |
| 常用工具 | 安装 curl、vim、htop 等 | 否 | 能（卸载本次新装的包） |
| XanMod 内核 | `/etc/apt/sources.list.d/xanmod-release.list`、`/etc/apt/keyrings/xanmod-archive-keyring.gpg`，安装内核包 | 是 | 能（卸载本次新装的包，重启回到 Debian 内核） |
| BBR + fq | `/etc/sysctl.d/99-bbr.conf` | 否 | 能 |
| 防爆破 | 安装 fail2ban，写 `/etc/fail2ban/jail.d/vps-oneclick.local`（旧版遗留的 `99-vps-oneclick.conf` 备份后删除） | 否 | 能（恢复原来的启停状态） |
| 时钟同步 | 安装 chrony（替换 timesyncd），设北京时区 | 否 | 能 |
| 交换区 | `/swapfile`、`/etc/fstab` | 否 | 能 |
| 禁用 IPv6 | `/etc/sysctl.d/99-disable-ipv6.conf`；用 ifupdown 的机器还会注释 `/etc/network/interfaces`（及 `interfaces.d/`）里的 `inet6` 段 | 否 | 能（按每个网卡原值恢复，网卡配置从备份还原） |
| 禁大陆 | `/etc/vps-oneclick/`、`/etc/systemd/system/vps-cnblock.service`，独立的 nftables 表 | 否 | 能（`bash vps.sh cnblock off`） |
| 禁 ping | `/etc/sysctl.d/98-no-ping.conf` | 否 | 能（`bash vps.sh noping off`） |

除此之外：`/root/vps-oneclick-bak/` 存放备份和回滚说明；GRUB 启动环境只读取用于判断，不会修改；timesyncd 配了自定义时间源时保留原配置不替换。

**运行时会访问的外部地址**（不会上传任何机器信息，没有统计或遥测）：

| 地址 | 用途 |
|---|---|
| `raw.githubusercontent.com/bin456789/reinstall`，失败时改用 `cnb.cool` 镜像 | 下载重装脚本（取上游 main 分支最新版） |
| Debian 官方源 | 系统更新和安装软件包 |
| `dl.xanmod.org`、`deb.xanmod.org` | XanMod 的签名密钥和软件源 |
| `ftp.apnic.net` | 禁大陆用的 IP 分配表 |

## 安全设计

- **尽量不锁死 SSH**：禁大陆放行当前 SSH 端口；禁用 IPv6 前会确认当前 SSH 不依赖 IPv6；防爆破会把你确认过的管理 IP 加进白名单。
- **失败就还原**：禁大陆规则加载失败、开机服务写入失败或回读核对不一致时，自动恢复原规则；禁用 IPv6 写入失败时会还原持久配置（运行时可能已部分生效，脚本会提示）；交换区登记 fstab 失败时会还原 /etc/fstab，已启用的 /swapfile 保留，重启后不会自动挂载。其他项出错会给出提示，可按备份目录里的回滚说明手动恢复。
- **同一时间只跑一个实例**，避免两个进程同时改配置互相覆盖。
- **重装有保护**：参数白名单；公钥先校验再显示指纹；检测到 UEFI BootNext 或 GRUB 一次性启动项时直接取消；中途按 Ctrl+C 会自动撤销重装启动项。

---

## 常见问题

**Q：命令行跑 init 时为什么不装防爆破？**
A：如果 SSH 是经 frp、HAProxy、容器或另一台机器转发进来的，sshd 只能看到代理的地址。这时一旦封禁，就会把整个入口连同你自己一起封掉，而脚本没法自动判断是不是直连。确认是直连后加 `F2B_DIRECT=1` 即可。用菜单时会直接问你。

**Q：把自己封了怎么办？**
A：换一个出口 IP 登录，执行 `fail2ban-client status sshd` 查看被封的地址，再执行 `fail2ban-client set sshd unbanip <你的IP>` 解封。也可以等 1 小时自动解封。

**Q：重装后连不上？**
A：确认用的是重装时填写的 SSH 端口，用户名是 root。用了公钥的话，确认客户端加载的是对应的私钥。还连不上，就到服务商的 VNC 里看重装进度。

**Q：怎么换回 Debian 自带内核？**
A：打开 `/root/vps-oneclick-bak/` 下 `*-kernel-*` 目录里的 `回滚说明.txt`，照着执行，然后重启。

**Q：怎么更新禁大陆的 IP 数据？**
A：重跑 `bash vps.sh cnblock`。

---

## 致谢

- 重装系统：[bin456789/reinstall](https://github.com/bin456789/reinstall)（王煎饼）
- 内核：[XanMod](https://xanmod.org/)
- 中国大陆 IP 数据：[APNIC](https://www.apnic.net/) 官方分配表

## 许可证

本仓库以 [GPL-3.0](LICENSE) 发布。重装步骤在运行时下载并调用的 [bin456789/reinstall](https://github.com/bin456789/reinstall) 是独立项目，同样采用 GPL-3.0，版权归其作者所有。

## 免责声明

重装会清空整块硬盘，请先备份数据。本脚本按现状提供，使用前请确认你清楚每一步在做什么，因使用产生的任何损失需自行承担。
