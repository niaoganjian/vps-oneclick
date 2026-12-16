#!/usr/bin/env bash
# 一键：重装 Debian 13（bin456789/reinstall）→ 更新 → XanMod 内核 → BBR+fq → 防爆破 → 时钟 → 交换区 → 可选禁 IPv6/禁大陆/禁 ping
#
# 用法：
#   bash vps.sh                                    # 交互菜单（逐项选择、手动输入密码/端口）
#   bash vps.sh reinstall [reinstall.sh 的参数…]   # 第一步：重装（清空整盘！）
#       例：bash vps.sh reinstall --password 'xxx' --ssh-port 22
#   bash vps.sh init [--disable-ipv6]              # 第二步：重装后登录新系统执行（默认保留 IPv6）
#   bash vps.sh check                              # 重启后核对结果
#   bash vps.sh fail2ban | clock                   # 单独装：SSH 防爆破 / 时钟同步+北京时区
#   bash vps.sh ipv6                               # 单独禁用 IPv6（不跑更新/内核等其他项）
#   bash vps.sh swap                               # 单独建交换区（默认按内存自动定大小，SWAP_MB=2048 bash vps.sh swap 指定）
#   bash vps.sh cnblock [off]                      # 禁止中国大陆直连本机（SSH 端口放行；off 撤销）
#   bash vps.sh noping [off]                       # 禁 ping（不回应 ICMP echo；off 撤销）
# 除重装外，每项改动前都备份到 /root/vps-oneclick-bak/<时间>-<功能>-XXXX/，内有 回滚说明.txt（重装清空整盘，无法回滚）
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "请用 root 运行"; exit 1; }
# 同一时间只允许一个实例：两个实例同时改网卡/sysctl/fstab 会互相覆盖，回滚也会错
exec 9>/run/vps-oneclick.lock
flock -n 9 || { echo "另一个 vps.sh 正在运行，请等它结束再执行（确认没有在跑：fuser -v /run/vps-oneclick.lock 查占用者）"; exit 1; }

VPS_VER=0.1.4
# 颜色只在终端里用：被管道/重定向到日志时不夹带控制字符
if [ -t 1 ]; then C_G=$'\033[32m' C_Y=$'\033[33m' C_R=$'\033[31m' C_C=$'\033[36m' C_B=$'\033[1m' C_0=$'\033[0m'
else C_G="" C_Y="" C_R="" C_C="" C_B="" C_0=""; fi
log()  { printf '%s==> %s%s\n' "$C_G" "$*" "$C_0"; }
warn() { printf '%s%s%s\n' "$C_Y" "⚠ $*" "$C_0"; }
# 只看安装状态（db:Status-Status），不看选择状态：apt-mark hold 的已装包是 "hold ok installed"，也算已装
missing_pkgs() { local p; for p; do [ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null || true)" = installed ] || printf ' %s' "$p"; done; }
AUTORM="卸载后留下的依赖库：apt-get autoremove（先用 apt-get -s autoremove 看清单，确认没有你要的包再执行）"

# 校验要交给安装器的公钥：它会成为唯一凭据（密码登录被关），残缺就永远登不上
# 只接受内联公钥或本地文件；URL / github: 等远程来源无法预先校验，拒绝
check_pubkey() {
  local k=$1 tf fp
  command -v ssh-keygen >/dev/null || { echo "本机没有 ssh-keygen，无法校验公钥，已取消"; exit 1; }
  if [ -f "$k" ]; then tf=$k
  elif [[ $k == ssh-* || $k == ecdsa-* || $k == sk-* ]]; then tf=$(mktemp); printf '%s\n' "$k" > "$tf"
  else echo "--ssh-key 只支持内联公钥或本地文件，已取消"; exit 1; fi
  fp=$(ssh-keygen -lf "$tf" 2>/dev/null) || { [ "$tf" = "$k" ] || rm -f "$tf"; echo "公钥无效（不完整或格式错），已取消"; exit 1; }
  [ "$tf" = "$k" ] || rm -f "$tf"
  echo "公钥指纹：$fp"
}

do_reinstall() {
  # 参数白名单：上游用 getopt，会把缩写（--ssh-k、--pub…）和 --x=值 展开成公钥等选项，绕过下面的校验
  # 所以只放行完整的已知选项，其余一律拒绝
  local i a=("$@")
  for ((i = 0; i < ${#a[@]}; i++)); do
    case ${a[i]} in
      # 文件形式转成绝对路径：后面会 cd /root，相对路径会让上游读到另一份同名文件
      --ssh-key) check_pubkey "${a[i+1]:-}"; [ -f "${a[i+1]}" ] && a[i+1]=$(realpath "${a[i+1]}"); ((++i)) ;;
      --password | --username | --ssh-port | --web-port | --hold)
        [ $((i + 1)) -lt ${#a[@]} ] || { echo "${a[i]} 缺少值，已取消"; exit 1; }
        ((++i)) ;;   # 跳过它的值（值以 - 开头也不误判）
      --no-cloud-kernel) ;;
      *) echo "不支持的参数：${a[i]}（只接受完整写法：--password --ssh-key --ssh-port --username --web-port --hold --no-cloud-kernel），已取消"; exit 1 ;;
    esac
  done
  # 已有 UEFI 一次性启动目标（BootNext，如救援盘）时，上游 reset 会把它一并清掉 → 不碰，直接退出
  if ls /sys/firmware/efi/efivars/BootNext-* >/dev/null 2>&1; then
    echo "检测到已设置 UEFI BootNext（下次启动目标），为免误清，已取消；请先确认/清除它再重装"; exit 1
  fi
  # BIOS + GRUB：grub-reboot 预约的一次性启动项同样会被上游 reset 清掉
  # 用系统上实际存在的那个命令读（Debian 只有 grub-editenv；两个一起跑会因另一个不存在而在 pipefail 下判失败）
  local ge env
  ge=$(command -v grub-editenv || command -v grub2-editenv || true)
  # 有 grubenv 才需要读；读不出来（有文件却读失败）时不冒险，直接取消
  if [ -n "$ge" ] && { [ -f /boot/grub/grubenv ] || [ -f /boot/grub2/grubenv ]; }; then
    env=$("$ge" list 2>/dev/null) || { echo "读取 GRUB 环境块失败，为免误清一次性启动项，已取消"; exit 1; }
  fi
  if grep -q '^next_entry=.' <<<"${env:-}"; then
    echo "检测到 GRUB 已预约一次性启动项（grub-reboot 的 next_entry），为免误清，已取消；请先确认/清除它再重装"; exit 1
  fi
  cd /root
  # 国外走 GitHub，失败再走国内镜像 cnb.cool
  curl -fsSLo reinstall.sh https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh \
    || curl -fsSLo reinstall.sh https://cnb.cool/bin456789/reinstall/-/git/raw/main/reinstall.sh
  # 取消窗口必须在 reinstall.sh 写启动项之前（菜单已让用户输 yes 确认过，就不再倒计时）
  if [ -z "${NO_COUNTDOWN:-}" ]; then
    log "即将重装为 Debian 13，整块硬盘数据会被清空。5 秒内 Ctrl+C 可取消"
    sleep 5
  fi
  # reinstall.sh 不带 --username 会交互询问，一键场景默认 root
  set -- "${a[@]}"   # 用校验/改写过的参数（公钥文件已是绝对路径）
  [[ " $* " == *" --username "* ]] || set -- --username root "$@"
  # 从这里起 reinstall.sh 可能已写下一次启动项：任何中断/失败都要撤销，否则下次随便一重启就清盘
  undo() {
    trap - INT TERM HUP
    echo "未完成重启，撤销重装启动项…"
    if bash /root/reinstall.sh reset; then echo "已撤销，系统未改动"
    else warn "撤销失败！重启前务必手动执行：bash /root/reinstall.sh reset"; fi
    exit 1
  }
  trap undo INT TERM HUP
  bash reinstall.sh debian 13 "$@" || undo
  # 新系统是精简版，curl 和 wget 都没有，要先 apt 装 curl
  log "立即重启开始重装；装好后先 apt-get update && apt-get install -y curl，再下载本脚本执行：bash vps.sh"
  reboot || undo
}

# Secure Boot 状态：on / off / unknown。XanMod 未签名，开着会被拒绝引导 → 开不了机
secure_boot_state() {
  [ -d /sys/firmware/efi ] || { echo off; return; }   # 传统 BIOS 引导，没有 Secure Boot
  local v b; v=$(ls /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null | head -1)
  [ -n "$v" ] || { echo unknown; return; }
  b=$(od -An -t u1 -j4 -N1 "$v" 2>/dev/null | tr -d ' ')
  case $b in 1) echo on ;; 0) echo off ;; *) echo unknown ;; esac
}

# 判断 x86-64 psABI 等级：优先用 glibc 自己的判定（ld.so --help 列出 "x86-64-v3 (supported, searched)"，
# 与系统运行库标准一致）；取不到时退回按 /proc/cpuinfo 标志判断（与 xanmod 官方 check_x86-64_psabi.sh 同一套）
cpu_level() {
  local ld=/lib64/ld-linux-x86-64.so.2 v h=""
  [ -x "$ld" ] && h=$("$ld" --help 2>/dev/null || true)   # 存变量再 grep，避免 pipefail 下 SIGPIPE 误判
  if grep -q 'x86-64-v[0-9] (supported' <<<"$h"; then
    for v in 4 3 2; do grep -q "x86-64-v$v (supported" <<<"$h" && { [ $v = 4 ] && v=3; echo $v; return; }; done
    echo 1; return
  fi
  local f; f=" $(grep -m1 '^flags' /proc/cpuinfo | cut -d: -f2) "
  has() { for x in "$@"; do [[ $f == *" $x "* ]] || return 1; done; }
  if has cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3; then
    if has avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; then echo 3; else echo 2; fi
  else
    echo 1
  fi
}

install_kernel() {
  if [ "$(uname -m)" != x86_64 ]; then
    log "非 x86_64（$(uname -m)），XanMod 不支持，保留 Debian 自带内核（已支持 BBR）"
    return
  fi
  case $(secure_boot_state) in
    on) log "Secure Boot 已开启，XanMod 未签名会导致无法引导，跳过，保留 Debian 内核"; return ;;
    unknown) log "UEFI 机器但读不到 Secure Boot 状态，为防开不了机，跳过 XanMod，保留 Debian 内核"; return ;;
  esac
  local lv pkg; lv=$(cpu_level)
  case $lv in
    3) pkg=linux-xanmod-x64v3 ;;
    2) pkg=linux-xanmod-x64v2 ;;
    *) pkg=linux-xanmod-lts-x64v1 ;;  # 主线不提供 v1，只能用 LTS
  esac
  log "CPU psABI = x86-64-v$lv，安装 $pkg"
  # 记下执行前已装的 XanMod 包：回滚只卸本次新增的（换分支时不误卸原有内核），源与密钥按原样恢复
  local kmiss; kmiss=$(missing_pkgs gnupg wget ca-certificates)
  local before; before=$(dpkg-query -W -f='${db:Status-Abbrev}${Package}\n' '*xanmod*' 2>/dev/null | sed -n 's/^[ih]i *//p' | LC_ALL=C sort || true)
  bak_save kernel "恢复到执行前（卸掉本次新增的 XanMod 包，软件源与密钥恢复原样）：
  1. 执行前$([ -n "$before" ] && echo "已装 XanMod：$(echo $before)" || echo "没装 XanMod，会换回 Debian 内核，先确认还装着它：dpkg -l 'linux-image-*' | grep -E '^[ih]i' | grep -v xanmod
     （没有就先装：apt-get install -y linux-image-amd64，云内核机器用 linux-image-cloud-amd64）")
  2. 执行：
  apt-get purge -y \$(dpkg-query -W -f='\${db:Status-Abbrev}\${Package}\\n' '*xanmod*' | sed -n 's/^[ih]i *//p' | LC_ALL=C sort | LC_ALL=C comm -13 $BAK_ROOT/<本目录>/xanmod-before.txt -)
$(bak_undo /etc/apt/sources.list.d/xanmod-release.list /etc/apt/keyrings/xanmod-archive-keyring.gpg)
  apt-get update; update-grub$([ -z "$kmiss" ] || printf '\n  apt-get remove -y%s' "$kmiss")
  3. 上一步若卸掉了正在运行的内核（执行前运行：$(uname -r)），立即重启并用 uname -r 确认
$AUTORM
执行前已装的内核包：$(dpkg-query -W -f='${Package} ' 'linux-image-*' 2>/dev/null || true)" \
    /etc/apt/sources.list.d/xanmod-release.list /etc/apt/keyrings/xanmod-archive-keyring.gpg &&
    { [ -z "$before" ] || printf '%s\n' "$before" > "$BAK_LAST/xanmod-before.txt"; } && touch "$BAK_LAST/xanmod-before.txt" ||
    { INIT_SKIP+=" XanMod内核"; warn "无法备份，跳过 XanMod 内核"; return 0; }
  apt-get install -y gnupg wget ca-certificates
  install -d /etc/apt/keyrings
  wget -qO - https://dl.xanmod.org/archive.key | gpg --dearmor --yes -o /etc/apt/keyrings/xanmod-archive-keyring.gpg
  . /etc/os-release
  echo "deb [signed-by=/etc/apt/keyrings/xanmod-archive-keyring.gpg] http://deb.xanmod.org ${VERSION_CODENAME} main" \
    > /etc/apt/sources.list.d/xanmod-release.list
  apt-get update
  apt-get install -y "$pkg"
}

enable_bbr() {
  log "开启 BBR + fq"
  bak_save bbr "恢复到执行前：
$(bak_undo /etc/sysctl.d/99-bbr.conf)
  sysctl -w net.core.default_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo pfifo_fast) net.ipv4.tcp_congestion_control=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo cubic)" \
    /etc/sysctl.d/99-bbr.conf || { INIT_SKIP+=" BBR"; warn "无法备份，跳过 BBR"; return 0; }
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -q -p /etc/sysctl.d/99-bbr.conf
}

V6CONF=/etc/sysctl.d/99-disable-ipv6.conf
# 禁用 IPv6 是否会把自己锁在外面：是则返回 0，并把原因放进 V6_WHY
# 本机所有地址（含回环），一行一个
# 查询失败或结果为空都返回失败（空结果会让"来源是不是本机"的判断全部落空）
my_addrs() {
  local a; a=$(ip -o addr show 2>/dev/null | awk '{split($4,a,"/"); print a[1]}') && [ -n "$a" ] || return 1
  printf '%s\n' "$a"
}
# 有没有 SSH 会话来自本机（回环或本机任一地址）= 经本机代理（frp/HAProxy 等）转进来
ssh_via_local_proxy() {
  # 三态：0 经代理 / 1 没有 / 2 查不清（查询失败）。调用方对 2 各自保守处理：
  # 禁用 IPv6 当作不安全；fail2ban 不新启用、也不动原有配置（不能因一次查询故障关掉已有防护）
  local me peer est r li unk=0
  est=$(ss -Htnp state established 2>/dev/null) || return 2
  me=$(my_addrs) || return 2
  # 带方括号的是 IPv6（去括号和端口），否则是 IPv4（只去端口）；各只去一次端口，免得截掉 IPv6 末段
  for peer in $(grep -E '"sshd(-session)?"' <<<"$est" |
      awk '{a=$4; if (a ~ /^\[/) {sub(/^\[/,"",a); sub(/\]:[0-9]+$/,"",a); sub(/^::ffff:/,"",a)} else sub(/:[0-9]+$/,"",a); print a}' | sort -u); do
    [[ $peer == 127.* || $peer == ::1 ]] && return 0
    grep -qxF "$peer" <<<"$me" && return 0
    # 来源在本机桥接网卡（docker0/br-* 等容器网络）后面 = 容器里的代理转进来的
    # 路由/接口查询失败记为「查不清」，继续看其他会话（有确认的代理优先返回 0）
    local dev; r=$(ip route get "$peer" 2>/dev/null) || { unk=1; continue; }
    dev=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$r")
    [ -n "$dev" ] || { unk=1; continue; }
    li=$(ip -d link show dev "$dev" 2>/dev/null) || { unk=1; continue; }
    grep -qE '(^| )bridge( |$)' <<<"$li" && return 0
  done
  [ $unk = 0 ] || return 2
  return 1
}
# sshd 是否至少有一个 IPv4 监听（0.0.0.0 或非回环 IPv4）；只监听 IPv6 时禁用 IPv6 = 自断后路
sshd_has_ipv4_listen() {
  local p
  for p in $(sshd_ports | tr , ' '); do
    ss -Htln "sport = :$p" 2>/dev/null | awk '{a=$4; sub(/:[0-9]+$/,"",a); if (a=="0.0.0.0" || a=="*" || (a ~ /^[0-9.]+$/ && a !~ /^127\./)) f=1} END{exit !f}' && return 0
  done
  return 1
}
# 接口是隧道类（底层可能走 IPv6），或连接口详情都查不到：都当作不能证明独立于 IPv6
TUN_RE='wireguard|ip6tnl|ip6gre|ipip6|ip6ip6|gre6|vxlan|geneve|tun |tap '
dev_tunnel_or_unknown() {
  local li; li=$(ip -d link show dev "$1" 2>/dev/null) || return 0
  # 网桥（docker0/br-*）后面是容器里的代理，公网入口可能是 IPv6，同样不能证明独立
  grep -qE "$TUN_RE" <<<"$li" || grep -qE '(^| )bridge( |$)' <<<"$li"
}
v6_unsafe() {
  local cli=${SSH_CONNECTION:-}; cli=${cli%% *}   # 控制台/sudo 清环境时为空
  # 唯一可靠的证据：本次就是经 IPv4 SSH 登录进来的。控制台/无 SSH 会话时无法证明 IPv4 入口可用 → 不禁用
  cli=${cli#::ffff:}
  if ! [[ $cli =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    V6_WHY="当前不是经 IPv4 SSH 登录执行的（控制台/IPv6/sudo 清了环境），无法证明 IPv4 管理入口可用；请从 IPv4 SSH 登录后用 root 直接执行"; return 0
  fi
  local r4; r4=$(ip -4 route show default 2>/dev/null) || r4=""
  if [ -z "$r4" ]; then V6_WHY="没有 IPv4 默认路由（或查询失败）"; return 0; fi
  # IPv4 路由用 IPv6 下一跳（via inet6 fe80::1）：靠 IPv6 邻居发现，禁用后 IPv4 一起断
  if grep -q ' via inet6 ' <<<"$r4"; then V6_WHY="IPv4 默认路由的下一跳是 IPv6 地址"; return 0; fi
  if ! sshd_has_ipv4_listen; then V6_WHY="sshd 没有 IPv4 监听（只监听 IPv6 或识别不到）"; return 0; fi
  # 经本机代理/容器转入的会话：真正的公网入口可能是 IPv6（如 Docker 发布端口），证明不了 IPv4 入口
  local pxy; ssh_via_local_proxy && pxy=0 || pxy=$?
  if [ $pxy = 0 ]; then V6_WHY="有 SSH 会话经本机代理或容器转入，公网入口可能依赖 IPv6"; return 0; fi
  if [ $pxy != 1 ]; then V6_WHY="查不清 SSH 会话是否经本机代理（连接或本机地址查询失败）"; return 0; fi
  # IPv4 默认路由、或任一 SSH 会话的回程，若走隧道类接口（底层可能是 IPv6，证明不了独立），禁用会连 IPv4 一起断
  local dev peer
  dev=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$r4")
  if [ -z "$dev" ] || dev_tunnel_or_unknown "$dev"; then
    V6_WHY="IPv4 默认路由走的是隧道接口或识别不了的接口（${dev:-未知}）"; return 0
  fi
  # frpc 在跑：管理入口可能就是它，而它的上游可能只走 IPv6（控制台执行时没有 SSH 会话也要拦）
  if pgrep -x frpc >/dev/null 2>&1; then V6_WHY="检测到 frpc 在运行，管理入口可能经它接入，无法确认其不依赖 IPv6"; return 0; fi
  # 回程要带上本机地址查（ip route get 对端 from 本机）：有按源地址选路的策略路由时只看对端会查错
  local loc pr myaddrs est sshl cport
  myaddrs=$(my_addrs) || { V6_WHY="查询本机地址失败"; return 0; }
  # 查询失败 ≠ 没有会话：拿不到已建立连接就无法证明安全
  est=$(ss -Htnp state established 2>/dev/null) || { V6_WHY="查询已建立的 SSH 会话失败"; return 0; }
  sshl=$(grep sshd <<<"$est" || true)
  # 必须在其中找到执行本脚本的这条会话（对端 = SSH_CONNECTION 的地址:端口），否则后面的逐条检查证明不了什么
  cport=$(awk '{print $2}' <<<"${SSH_CONNECTION:-}")
  if ! awk -v a="$cli:$cport" -v b="[::ffff:$cli]:$cport" '$4==a || $4==b {f=1} END{exit !f}' <<<"$sshl"; then
    V6_WHY="在已建立的连接里找不到当前 SSH 会话（$cli:$cport），无法确认它的回程"; return 0
  fi
  while read -r loc peer; do
    [ -n "$loc" ] || continue
    loc=$(sed -E 's/^\[::ffff:([0-9.]+)\]/\1/; s/:[0-9]+$//' <<<"$loc")
    peer=$(sed -E 's/^\[::ffff:([0-9.]+)\]/\1/; s/:[0-9]+$//' <<<"$peer")
    # 来源是本机回环或本机任一地址：多半经 frp 等本机代理转进来，代理自身走什么协议无法判断 → 不禁用
    if [[ $peer == 127.* || $peer == ::1 ]] || grep -qxF "$peer" <<<"$myaddrs"; then
      V6_WHY="有 SSH 会话经本机代理（来源 $peer，如 frp）接入，无法确认其不依赖 IPv6"; return 0
    fi
    [[ $peer =~ ^[0-9.]+$ && $loc =~ ^[0-9.]+$ ]] || continue   # IPv6 会话前面已处理
    pr=$(ip -4 route get "$peer" from "$loc" 2>/dev/null) || { V6_WHY="查不到 SSH 会话($peer) 的回程路由"; return 0; }
    if grep -q ' via inet6 ' <<<"$pr"; then V6_WHY="SSH 会话($peer) 的回程下一跳是 IPv6 地址"; return 0; fi
    dev=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$pr")
    # 回程走 lo / local 路由 = 对端其实是本机（本机代理转入），同样证明不了公网入口
    if [ "$dev" = lo ] || [[ $pr == local* ]]; then
      V6_WHY="SSH 会话($peer) 的回程在本机（经本机代理转入），无法确认其不依赖 IPv6"; return 0
    fi
    if [ -z "$dev" ] || dev_tunnel_or_unknown "$dev"; then
      V6_WHY="SSH 会话($peer) 经隧道接口或识别不了的接口（${dev:-未知}）连入"; return 0
    fi
  done < <(awk '{print $3, $4}' <<<"$sshl")
  if [[ $cli == *:* && $cli != ::ffff:* ]]; then V6_WHY="当前 SSH 经 IPv6($cli) 连入"; return 0; fi
  # sudo 等会清掉 SSH_CONNECTION：再看所有已建立的 sshd 连接，有一条来自 IPv6 就算不安全
  if awk '{print $4}' <<<"$sshl" | grep -v '^\[::ffff:' | grep -q '^\['; then
    V6_WHY="有 SSH 会话经 IPv6 连入"; return 0
  fi
  return 1
}
# 是否还有任何接口开着 IPv6（只看全局 all 会漏掉单独开着的网卡）
v6_any_on() {
  local f
  for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    case $f in */conf/default/*) continue ;; esac
    [ "$(cat "$f" 2>/dev/null)" = 0 ] && return 0
  done
  return 1
}
# 必须在任何 apt 操作之前执行：apt 升级 systemd/linux-sysctl-defaults 等包时会重载 sysctl.d，
# 遗留的禁用配置会被提前应用
v6_preflight() {
  if [ "$NOV6" = 1 ] && v6_unsafe; then
    log "$V6_WHY，禁用 IPv6 会失联，本轮改为不禁用"; NOV6=0
  fi
  if [ -f "$V6CONF" ] && [ "$NOV6" != 1 ] && v6_any_on; then
    warn "发现遗留的 $V6CONF，但仍有网卡开着 IPv6，本轮又不禁用（${V6_WHY:-未选择禁用}）。"
    echo "  软件包升级可能重载它把 IPv6 关掉。不想禁用请先 rm $V6CONF；想禁用请改用 IPv4 登录后选 y / --disable-ipv6。已中止，未做改动。"
    exit 1
  fi
}
disable_ipv6() {
  if v6_unsafe; then log "$V6_WHY，禁用 IPv6 会失联，跳过"; return; fi
  log "禁用 IPv6"
  # 先改网络文件（ifupdown 残留 inet6 段在禁用后会让 networking 报错），全部成功后再写 sysctl
  # 备份放 /root：放进 interfaces.d 会被 source 进去；备份失败即中止
  # 每一步都显式判失败（调用方可能处在 set -e 失效的上下文），任何一步失败都统一回滚
  # 备份用 cp -a 保留原权限；按完整路径存放（interfaces 与 interfaces.d/ 下可能同名）
  local f bak tmp targets=() changed=() had_conf=0 ok=1 wrote=0
  # 独占的备份目录（同一秒内再跑一次也不会复用、互相覆盖备份）
  { mkdir -p "$BAK_ROOT" && chmod 700 "$BAK_ROOT" && bak=$(mktemp -d "$BAK_ROOT/$(date +%Y%m%d-%H%M%S)-ipv6-XXXX"); } ||
    { warn "创建备份目录失败，未做任何改动"; return 1; }
  for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
    [ -f "$f" ] && grep -qE '^\s*iface\s+\S+\s+inet6' "$f" && targets+=("$f")
  done
  # 符号链接：备份只存下链接本身，改写会落到链接目标上，回滚也还原不了 → 一处都不动，交给人工
  for f in "${targets[@]}" "$V6CONF"; do
    if [ -L "$f" ]; then log "$f 是符号链接，为免改坏链接目标，不自动禁用 IPv6（未做任何改动），请手动处理"; rmdir "$bak" 2>/dev/null || true; return 0; fi
  done
  for f in "${targets[@]}"; do
    if ! { mkdir -p "$bak${f%/*}" && cp -a "$f" "$bak$f"; }; then warn "备份 $f 失败"; ok=0; break; fi
    # 临时文件放本轮独占的备份目录（不会撞已有文件，残留也不会被 interfaces.d 的 source 读进去）
    # 段落结束于下一条 ifupdown 顶层指令（另一个 inet6 iface 仍要注释）；source 行等照常保留
    if ! { tmp=$(mktemp "$bak/.new.XXXXXX") &&
           awk '/^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6([[:space:]]|$)/{c=1; print "#" $0; next}
         c && /^[[:space:]]*(iface|auto|allow-[^[:space:]]+|source|source-directory|mapping|rename|no-auto-down|no-scripts)([[:space:]]|$)/{c=0}
         { print (c ? "#" : "") $0 }' "$f" > "$tmp" &&
           chmod --reference="$f" "$tmp" && chown --reference="$f" "$tmp"; }; then
      rm -f "${tmp:-}"; warn "生成 $f 的新内容失败（原文件未动）"; ok=0; break
    fi
    # 从这里起原文件可能被改动，才记入回滚清单（之前失败时原文件完好，回滚反而可能截断它）
    changed+=("$f")
    if ! mv -f "$tmp" "$f"; then rm -f "$tmp"; warn "替换 $f 失败"; ok=0; break; fi
    log "已注释 $f 里的 inet6 段（备份在 $bak$f）"
  done
  if [ $ok = 1 ] && [ -f "$V6CONF" ]; then
    had_conf=1
    { mkdir -p "$bak${V6CONF%/*}" && cp -a "$V6CONF" "$bak$V6CONF"; } || { warn "备份 $V6CONF 失败"; ok=0; }
  fi
  # 记下各接口执行前的实际值，回滚按原值恢复（不一律改成 0）
  local v6orig="" pf
  # all 必须先恢复（写 all 会连带改掉各接口），再恢复 default 和各接口
  for pf in /proc/sys/net/ipv6/conf/all/disable_ipv6 /proc/sys/net/ipv6/conf/default/disable_ipv6 /proc/sys/net/ipv6/conf/*/disable_ipv6; do
    case $pf in */conf/all/*|*/conf/default/*) [[ $v6orig == *"$pf"* ]] && continue ;; esac
    v6orig+="  echo $(cat "$pf" 2>/dev/null || echo 0) > $pf"$'\n'; done
  # 回滚说明必须在改 sysctl 之前写好并核对：各接口原值只在内存里，生效后再写失败就找不回了
  if [ $ok = 1 ]; then
    if ! {
      {
        echo "vps.sh ipv6 执行前的备份（$(date '+%F %T')）：文件按原完整路径存放在本目录下"
        echo; echo "恢复 IPv6："
        for f in "${changed[@]}"; do echo "  cp -a $bak$f $f"; done
        if [ $had_conf = 1 ]; then echo "  cp -a $bak$V6CONF $V6CONF"; else echo "  rm -f $V6CONF"; fi
        printf '%s' "$v6orig"
        echo "  然后重启（或 systemctl restart networking）让网卡重新拿到 IPv6 地址"
      } > "$bak/回滚说明.txt" && grep -q '重新拿到 IPv6' "$bak/回滚说明.txt"; }; then
      warn "写回滚说明失败"; ok=0
    fi
  fi
  if [ $ok = 1 ]; then
    wrote=1
    # 写完核对内容（磁盘满等会留下空/截断文件，而 sysctl -p 空文件也返回成功）
    if printf '%s\n' 'net.ipv6.conf.all.disable_ipv6 = 1' 'net.ipv6.conf.default.disable_ipv6 = 1' \
         'net.ipv6.conf.lo.disable_ipv6 = 1' > "$V6CONF" &&
       grep -qx 'net.ipv6.conf.lo.disable_ipv6 = 1' "$V6CONF" && sysctl -q -p "$V6CONF"; then
      V6_DONE=1
      echo "  改动前备份与回滚说明：$bak/回滚说明.txt"
      return 0
    fi
  fi
  # 撤销本轮写下的持久配置，免得下次重启才突然生效
  warn "禁用 IPv6 未完成，撤销本轮修改…"
  local rbad=0
  for f in "${changed[@]}"; do
    if cp -p "$bak$f" "$f" && cmp -s "$bak$f" "$f"; then echo "  已还原 $f"
    else rbad=1; echo "  ⚠ 还原 $f 失败，备份在 $bak$f，请手动恢复"; fi
  done
  if [ $wrote = 1 ]; then
    if [ $had_conf = 1 ]; then
      if cp -p "$bak$V6CONF" "$V6CONF" && cmp -s "$bak$V6CONF" "$V6CONF"; then echo "  已还原原有的 $V6CONF"
      else rbad=1; echo "  ⚠ 还原 $V6CONF 失败，备份在 $bak$V6CONF，请手动恢复"; fi
    elif rm -f "$V6CONF" && [ ! -e "$V6CONF" ]; then echo "  已删除 $V6CONF"
    else rbad=1; echo "  ⚠ 删除 $V6CONF 失败，请手动删除"; fi
  fi
  echo "  运行时状态：$(v6_any_on && echo 仍有接口开着 IPv6 || echo 所有接口已禁用)（失败前可能已部分生效）"
  if [ $rbad = 1 ]; then echo "  ⚠⚠ 有文件未能恢复：处理好上面列出的文件之前，暂勿重启，否则可能失联"
  else echo "  持久配置已全部恢复原样，重启后按原配置"; fi
  return 1
}

# sshd 实际监听的端口（不信 sshd -T：ssh.socket 激活或 ListenAddress 带端口时它会报错端口）
sshd_ports() {
  {
    ss -Htlnp 2>/dev/null | awk '/"sshd"/{print $4}' | sed -E 's/.*:([0-9]+)$/\1/'
    if systemctl is-active -q ssh.socket 2>/dev/null; then
      systemctl show -p Listen --value ssh.socket 2>/dev/null | grep -oE '[0-9]+ \(Stream\)' | grep -oE '^[0-9]+'
    fi
  } | grep -E '^[0-9]+$' | sort -un | paste -sd, || true
}
# 运行本脚本的 SSH 会话来源 IP（能执行脚本 = 已认证），加白名单，防止同出口误触发把自己的会话一起封掉
# 只信 SSH_CONNECTION；不扫 ss，那里会混进尚未认证的连接
ssh_admin_ips() {
  local ip=${SSH_CONNECTION:-}; ip=${ip%% *}; ip=${ip#::ffff:}
  # 来源是本机地址 = 经本机代理转入，放行它等于放行所有经代理来的人
  [[ $ip == 127.* || $ip == ::1 ]] && return 0
  grep -qxF "$ip" <<<"$(my_addrs)" && return 0
  if [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || ( $ip == *:* && $ip =~ ^[0-9A-Fa-f:]+$ ) ]]; then echo "$ip"; fi
}

F2B_CONF=/etc/fail2ban/jail.d/vps-oneclick.local
# 关闭本机 sshd 封禁（SSH 入口经代理/容器转入时用）
f2b_disable_sshd() {
  # 已在跑的 sshd jail（本脚本之前启用的，或 Debian 默认 defaults-debian.conf 启用的）照样会把代理地址（=整个入口）封死：
  # 明确写 enabled = false 关掉它（只关 sshd，不动其他 jail），并核实确实停了
  # 不看服务当时是否在跑：停着时不写，下次启动又会按旧配置启用 sshd jail
  if command -v fail2ban-client >/dev/null; then
    bak_save fail2ban-off "恢复到执行前：
$(bak_undo $F2B_CONF)
$(f2b_state_undo)" $F2B_CONF || { F2B_FAIL=1; return 0; }
    printf '[sshd]\n# vps.sh：SSH 经本机代理/容器转入，本机按来源封禁会封掉整个入口，故关闭\nenabled = false\n' > $F2B_CONF
    if systemctl is-active -q fail2ban; then
      systemctl restart fail2ban 2>/dev/null || { warn "fail2ban 重启失败，确认不了 sshd 封禁已关闭"; F2B_FAIL=1; }
      sleep 3
    fi
  fi
  # 核实：离线解析合并后的最终配置（服务停着也能查；后加载的 jail.d/zz-*.local 等可能把 enabled 又改回 true），
  # 再看运行中的 jail 确实停了；任一不符或解析失败都算失败（F2B_FAIL=1 → 不报成功、菜单不默认重启）
  local d
  if ! command -v fail2ban-client >/dev/null; then return 0; fi
  if ! d=$(fail2ban-client -d 2>/dev/null); then
    warn "无法解析 fail2ban 合并后的配置，确认不了 sshd 封禁已关闭，请手动处理"; F2B_FAIL=1
  elif grep -qF "['add', 'sshd'" <<<"$d"; then
    warn "合并后的配置里 sshd jail 仍被启用（被更后加载的 /etc/fail2ban/jail.d/*.local 或 jail.local 覆盖），入口仍有被整体封死的风险，请手动处理"; F2B_FAIL=1
  # 服务在跑：控制端点必须能应答且 jail 列表里没有 sshd（查询失败 ≠ 已停）
  elif systemctl is-active -q fail2ban && ! fail2ban-client status 2>/dev/null | grep -q "Jail list:"; then
    warn "fail2ban 控制端点无应答，确认不了 sshd 封禁已停，请手动处理"; F2B_FAIL=1
  elif fail2ban-client status 2>/dev/null | grep "Jail list:" | grep -qw sshd; then
    warn "sshd 封禁仍在运行，入口仍有被整体封死的风险，请手动处理"; F2B_FAIL=1
  # 内核里不能残留 sshd 封禁集合（服务异常退出时规则可能留着，继续封整个入口）
  elif grep -qE "addr6?-set-sshd" <<<"$(nft list ruleset 2>/dev/null || true)"; then
    warn "nftables 里仍有 sshd 封禁规则残留（f2b-table），请手动处理：nft delete table inet f2b-table"; F2B_FAIL=1
  elif [ "${F2B_FAIL:-0}" = 1 ]; then :   # 重启失败已在上面报过
  else
    echo "  已关闭本机 sshd 封禁（jail.d/vps-oneclick.local 写入 enabled = false，已核实生效）"
  fi
}

# SSH 防爆破：fail2ban，10 分钟失败 5 次封 1 小时；Debian 13 精简版没有 auth.log，走 systemd 日志；用 nftables 封
setup_fail2ban() {
  local ports admin
  # 必须用 .local：jail.d/*.conf 按文件名排序读取，"99-…" 排在 Debian 的 defaults-debian.conf 之前，
  # 会被它的 enabled/journalmatch 覆盖；jail.d/*.local 在所有 .conf 之后读取，才能真正生效
  ports=$(sshd_ports)
  [ -n "$ports" ] || { warn "识别不到 sshd 实际监听端口，为免封错端口，跳过防爆破"; F2B_FAIL=1; return 0; }
  # SSH 经共享代理/容器转入：所有失败都记在代理地址上，封它 = 把整个入口（包括你自己）封掉 → 不启用
  local pxy; ssh_via_local_proxy && pxy=0 || pxy=$?
  if [ $pxy = 2 ]; then
    warn "查不清 SSH 是否经本机代理（连接或本机地址查询失败），本轮不启用防爆破；原有 fail2ban 配置保持不动"
    F2B_FAIL=1; return 0
  fi
  if [ $pxy = 0 ]; then
    warn "当前 SSH 经本机代理或容器转入，sshd 只能看到代理地址，启用封禁会把整个入口连同你自己一起封掉；"
    echo "  已跳过 SSH 防爆破，请在能看到真实客户端 IP 的公网入口（代理那一层）做限速/封禁"
    f2b_disable_sshd
    F2B_FAIL=1; return 0
  fi
  # 经另一台机器上的代理（HAProxy 等）转发时，sshd 看到的是代理机地址，脚本无从自动识别：
  # 必须由管理员确认「客户端直连本机，sshd 能看到各自的真实来源」才启用按来源封禁
  if [ "${F2B_DIRECT:-0}" != 1 ]; then
    warn "未确认 SSH 公网入口是直连本机（可能经 frp/HAProxy/容器/另一台机器转发，sshd 只看到代理地址），为免把整个入口封死，跳过防爆破"
    echo "  确认是直连时：在菜单里选「是」，或执行 F2B_DIRECT=1 bash vps.sh fail2ban"
    F2B_FAIL=1; return 0
  fi
  admin=${F2B_ADMIN:-}   # 只放行管理员明确确认过的地址（菜单里询问；命令行可用 F2B_ADMIN=IP）
  log "安装 fail2ban（SSH 端口 $ports；白名单：本机回环${admin:+ + 已确认的管理来源 $admin}）"
  local undo fmiss; fmiss=$(missing_pkgs fail2ban python3-systemd nftables)
  undo="恢复到执行前的配置：
$(bak_undo $F2B_CONF /etc/fail2ban/jail.d/99-vps-oneclick.conf)
$(f2b_state_undo)"
  [ -z "$fmiss" ] || undo+="
卸掉本次新装的软件包（remove 保留可能残留的旧配置，不用 purge）：$(case " $fmiss " in *" fail2ban "*) printf '\n  nft delete table inet f2b-table 2>/dev/null || true' ;; esac)
  apt-get remove -y$fmiss
$AUTORM"
  bak_save fail2ban "$undo" $F2B_CONF /etc/fail2ban/jail.d/99-vps-oneclick.conf || { F2B_FAIL=1; return 0; }
  apt-get install -y fail2ban python3-systemd nftables
  # 旧版本写的文件（会被 Debian 默认配置覆盖，没用）：到确定要写新配置时才清，前面任何跳过都不动原有配置
  rm -f /etc/fail2ban/jail.d/99-vps-oneclick.conf
  # 全部只写在 [sshd] 里：写进 [DEFAULT] 会改掉本机其他 jail（如 nginx 读日志文件的）的后端，让它们静默失效
  cat > $F2B_CONF <<EOF
[sshd]
enabled = true
port = $ports
# 显式 tcp：旧配置若残留 protocol = udp，生成的规则只拦 UDP，SSH 完全不受保护
protocol = tcp
backend = systemd
banaction = nftables-multiport
bantime = 1h
findtime = 10m
maxretry = 5
# 已确认的管理员来源 IP 一并放行：nftables 封禁会连已建立的会话一起断
ignoreip = 127.0.0.1/8 ::1 $admin
# OpenSSH 10（Debian 13）登录失败由 sshd-session 记录，自带规则只认 _COMM=sshd → 一条都抓不到
# 按进程名匹配（不绑服务单元名，ssh.socket/自定义单元也能收到）；aggressive 才能匹配公钥认证失败
filter = sshd[mode=aggressive]
journalmatch = _COMM=sshd + _COMM=sshd-session
EOF
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban || true
  # 等它起来再确认 sshd 监狱真的在工作（配置错时服务会起不来或监狱不存在）
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do fail2ban-client status sshd >/dev/null 2>&1 && break; sleep 1; done
  # 经 frp 等本机代理进来的 SSH，来源都是 127.0.0.1（在白名单里），本机 fail2ban 封不到
  if pgrep -x frpc >/dev/null 2>&1 || ssh_via_local_proxy; then
    warn "检测到 SSH 经本机代理（frp/HAProxy 等）接入：这类连接来源都是本机地址，本机 fail2ban 封不到，请在代理的公网入口做防护"
  fi
  if ! fail2ban-client status sshd >/dev/null 2>&1; then
    warn "fail2ban 未正常工作，请查看：journalctl -u fail2ban"; F2B_FAIL=1; return 0
  fi
  # 自检：用保留测试地址真封一次，确认测试地址进了集合、且 input 链上有引用该集合并覆盖每个 SSH 端口的规则
  # （宿主机禁止改 nftables、旧 jail.local 改了 port、nftables-common.local 把链挂到 forward 时，jail 都显示"正常"却封不住）
  local rc jm
  # 手工 banip 绕过了日志识别：再核对 jail 实际生效的日志匹配能收到 sshd-session 的失败记录
  jm=$(fail2ban-client get sshd journalmatch 2>/dev/null | sed 's/^Current match filter: *//' | tr '
' ' ' || true)
  # 只看关键字不够（如 "_COMM=sshd-session _SYSTEMD_UNIT=sshd.service" 要求同时满足，会一条都匹配不上）：
  # 把实际生效的匹配条件原样交给 journalctl，和日志里真实存在的 SSH 登录失败记录对比
  local fp='Failed password|Invalid user|authenticating user|Connection closed by .*\[preauth\]' total hit
  # shellcheck disable=SC2086  # $jm 需要按 journalctl 的「字段=值 / +」语法拆成多个参数
  total=$(journalctl -q --since=-7d -o cat _COMM=sshd + _COMM=sshd-session 2>/dev/null | grep -cE "$fp" || true)
  # shellcheck disable=SC2086
  hit=$(journalctl -q --since=-7d -o cat $jm 2>/dev/null | grep -cE "$fp" || true)
  if [ -z "$jm" ] || { [ "${total:-0}" -gt 0 ] && [ "${hit:-0}" -lt "$total" ]; }; then
    warn "sshd jail 实际生效的日志匹配（${jm:-读不到}）只能匹配到近 7 天 ${total:-0} 条 SSH 登录失败中的 ${hit:-0} 条，真实爆破会漏计；请检查 /etc/fail2ban/ 下的覆盖配置"
    F2B_FAIL=1; return 0
  fi
  [ "${total:-0}" -gt 0 ] || echo "（日志里还没有 SSH 登录失败记录，日志匹配暂无法用真实数据验证）"
  # 端到端：本机用随机密钥连自己的公网地址故意失败 1 次，看「正在运行的」sshd jail 失败计数是否 +1
  # ——验证的是合并后实际生效的全部规则（jail.local 改 failregex、filter.d/sshd.local 等覆盖都包含在内）
  f2b_e2e "$ports" && rc=0 || rc=$?
  if [ $rc = 1 ]; then
    warn "真实登录失败没有被正在运行的 sshd jail 计数（日志匹配或过滤规则被覆盖），真实爆破不会被封；请检查 /etc/fail2ban/ 下的覆盖配置"
    F2B_FAIL=1; return 0
  elif [ $rc != 0 ]; then
    # 探测没跑成（如纯 IPv6 主机）：过滤规则是否真能识别失败未知，不能报「工作中」
    warn "fail2ban 已启用，但真实登录失败能否被识别未验证（见上），请手动确认：fail2ban-client status sshd"
    F2B_FAIL=1; return 0
  fi
  # set -e 下函数返回非零会直接退出脚本，必须用 && || 接住返回码
  f2b_selftest 192.0.2.123 addr-set-sshd "$ports" && rc=0 || rc=$?
  # sshd 开着 IPv6 且系统没禁 IPv6：IPv6 也要单独测（table_family=ip 等配置会让 IPv6 完全没封）
  # 逐接口看（全局 all=1 时个别网卡仍可能开着 IPv6）
  if [ $rc = 0 ] && sshd_listens_ipv6 && v6_any_on; then
    f2b_selftest 2001:db8::123 addr6-set-sshd "$ports" && rc=0 || rc=$?
  fi
  case $rc in
    0) log "fail2ban 已启用，sshd 监狱工作中（封禁自检通过）"
       echo "  提示：aggressive 模式下，部分认证前断开也可能计入失败（如重启时反复试连、客户端断线自动重连）；"
       echo "  本脚本默认 10 分钟 5 次封 1 小时（/etc/fail2ban/ 下若有其他覆盖配置，以实际为准）。"
       echo "  疑似把自己封了（连上即断、拿不到 SSH 标识）：从别的出口登录本机，先 fail2ban-client status sshd 核对被封的是你的出口 IP，"
       echo "  再 fail2ban-client set sshd unbanip <该IP>；或等封禁到期自动解封" ;;
    2) F2B_FAIL=1 ;;   # 原因已在自检里说明
    *) warn "fail2ban 运行中但封禁自检失败，实际封不了；请查看 journalctl -u fail2ban 与 /etc/fail2ban/ 下的覆盖配置"; F2B_FAIL=1 ;;
  esac
}

# sshd 是否在非回环 IPv6 上监听（[::]、全局地址，或 ssh.socket 双栈通配 *:端口）
sshd_listens_ipv6() {
  local p
  for p in $(sshd_ports | tr , ' '); do
    ss -Htln "sport = :$p" 2>/dev/null | awk '{a=$4; sub(/:[0-9]+$/,"",a); if ((a ~ /^\[/ && a != "[::1]") || a=="*") f=1} END{exit !f}' && return 0
  done
  return 1
}

# f2b_e2e 端口列表：0 计数正常 / 1 失败没被计数 / 2 无法验证（缺 ssh 客户端、取不到本机地址）
f2b_e2e() {
  local p=${1%%,*} src b a k i r=1
  command -v ssh >/dev/null && command -v ssh-keygen >/dev/null || { echo "（本机没有 ssh 客户端，真实失败计数未验证）"; return 2; }
  src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
  [ -n "$src" ] || { echo "（取不到本机 IPv4 地址，真实失败计数未验证）"; return 2; }
  # 只数本次探测来源（本机地址）的 "[sshd] Found 地址" 记录：总失败数会被同时间段别人的爆破带涨，证明不了这次探测被识别
  b=$(f2b_found "$src")
  # 本机地址默认被 ignoreself 忽略：测试期间临时关闭，测完无论结果都恢复，并对本机地址解封以防万一
  fail2ban-client set sshd ignoreself false >/dev/null 2>&1 || true
  k=$(mktemp -u /tmp/f2b-e2e-XXXXXX); ssh-keygen -q -t ed25519 -N "" -f "$k" >/dev/null 2>&1
  ssh -p "$p" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o ConnectTimeout=5 -i "$k" "root@$src" true >/dev/null 2>&1 || true
  rm -f "$k" "$k.pub"
  for i in 1 2 3 4 5 6 7 8; do
    sleep 1; a=$(f2b_found "$src")
    [ "${a:-0}" -gt "${b:-0}" ] && { r=0; break; }
  done
  fail2ban-client set sshd ignoreself true >/dev/null 2>&1 || true
  fail2ban-client set sshd unbanip "$src" >/dev/null 2>&1 || true
  return $r
}

# fail2ban 日志里 sshd jail 识别到某地址失败的次数（日志写文件时读文件，否则读服务的 journal）
f2b_found() {
  local t; t=$(fail2ban-client get logtarget 2>/dev/null | sed -n 's/^`- //p')
  if [ -f "$t" ]; then grep -cF "[sshd] Found $1 " "$t" || true
  else journalctl -q -u fail2ban -o cat 2>/dev/null | grep -cF "[sshd] Found $1 " || true; fi
}

# f2b_selftest 测试地址 集合名 端口列表：0 通过 / 1 测试地址没进集合（规则写不进去）/ 2 input 链规则没覆盖端口
f2b_selftest() {
  local t=$1 set=$2 ports=$3 i in=0 rules rs p miss=""
  fail2ban-client set sshd banip "$t" >/dev/null 2>&1 || true
  # 先存变量再 grep：pipefail 下「nft | grep -q」会因 grep 提前退出、nft 收到 SIGPIPE 而整体判失败（实测约 4 成误判）
  for i in 1 2 3 4 5; do rs=$(nft list ruleset 2>/dev/null || true); grep -qF "$t" <<<"$rs" && { in=1; break; }; sleep 1; done
  # 只认挂在 hook input 链上、引用该集合并按端口封禁的规则
  # 只认 fail2ban 自己的独立基链（table f2b-table / chain f2b-chain，hook input）：
  # 追加到站点已有 input 链末尾时，前面的 SSH 放行规则会先 accept，封禁规则根本走不到
  rules=$(nft list ruleset 2>/dev/null | awk -v s="@$set" '/^table /{tbl=$3} /^[[:space:]]*chain /{chn=$2; hook=""} /hook input/{hook="input"}
      tbl=="f2b-table" && chn=="f2b-chain" && hook=="input" && index($0,s) && /tcp dport/ && /(reject|drop)/' || true)
  fail2ban-client set sshd unbanip "$t" >/dev/null 2>&1 || true
  [ $in = 1 ] || { warn "测试地址 $t 没能进入封禁集合 $set（nftables 规则没写进去，或该地址族未被封禁）"; return 1; }
  for p in ${ports//,/ }; do grep -qE "tcp dport (\{ )?([0-9]+, )*$p([,} ]|$)" <<<"$rules" || miss+=" $p"; done
  [ -z "$miss" ] && return 0
  warn "input 链上会拒绝/丢弃的封禁规则（$set）没有覆盖 SSH 实际端口:$miss（可能被旧的 jail.local / nftables-common.local 等配置覆盖了 port、协议、挂链/链名或地址族，请检查 /etc/fail2ban/）"
  return 2
}

# 时钟：chrony 同步时间（会替换系统自带的 systemd-timesyncd），时区设为北京时间
# SS2022 等协议对时间敏感，时间偏差大会连不上
setup_clock() {
  local undo custom=0 had_c=0
  # timesyncd 配了自定义时间源（可能是只放行内网 NTP 的环境）：替换会丢源，保留不动
  grep -hsqE '^[[:space:]]*(NTP|FallbackNTP)[[:space:]]*=[[:space:]]*[^[:space:]]' \
      /etc/systemd/timesyncd.conf /etc/systemd/timesyncd.conf.d/*.conf && custom=1
  [ -n "$(missing_pkgs chrony)" ] || had_c=1
  undo="恢复时区：
  timedatectl set-timezone $(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)"
  if [ $custom = 1 ]; then
    systemctl is-active -q chrony || systemctl is-active -q systemd-timesyncd || undo+="
执行前没有校时服务在运行（本次按原配置启动了 timesyncd），撤销：
  systemctl disable --now systemd-timesyncd"
  elif [ $had_c = 0 ]; then
    # timesyncd 包在就按它原来的运行/自启状态装回（装 chrony 会把它卸掉）；不在就只卸 chrony
    if [ -z "$(missing_pkgs systemd-timesyncd)" ]; then undo+="
本次用 chrony 替换了 systemd-timesyncd，换回去（装 timesyncd 会顺带卸掉 chrony）：
  apt-get install -y systemd-timesyncd
  systemctl $(systemctl is-enabled -q systemd-timesyncd && echo enable || echo disable) systemd-timesyncd
  systemctl $(systemctl is-active -q systemd-timesyncd && echo restart || echo stop) systemd-timesyncd
  apt-get remove -y chrony"
    else undo+="
本次新装了 chrony（执行前没装 timesyncd），撤销：
  apt-get remove -y chrony"; fi
  else undo+="
恢复 chrony 执行前的运行/自启状态：
  systemctl $(systemctl is-active -q chrony && echo restart || echo stop) chrony
  systemctl $(systemctl is-enabled -q chrony && echo enable || echo disable) chrony"
  fi
  bak_save clock "$undo" || { INIT_SKIP+=" 时钟"; warn "无法备份，跳过时钟"; return 0; }
  timedatectl set-timezone Asia/Shanghai || true
  if [ $custom = 1 ]; then
    log "timesyncd 配置了自定义时间源，保留它不替换；已设时区 Asia/Shanghai"
    # 只有配置不够：确认真有校时服务在跑；都没有就按原配置拉起 timesyncd
    if systemctl is-active -q chrony || systemctl is-active -q systemd-timesyncd; then return 0; fi
    if systemctl enable --now systemd-timesyncd >/dev/null 2>&1 && systemctl is-active -q systemd-timesyncd; then
      log "已按原配置启动 systemd-timesyncd"
    else CLOCK_FAIL=1; CLOCK_NOSYNC=1; warn "有自定义时间源配置，但没有任何校时服务在运行，也启动不了 timesyncd"; fi
    return 0
  fi
  # 原来就装着 chrony（可能配了内网源）：同步慢只告警，绝不回退——装 timesyncd 会把它连配置一起卸掉
  local had_chrony=0
  [ -n "$(missing_pkgs chrony)" ] || had_chrony=1
  log "安装 chrony 并设置时区 Asia/Shanghai"
  # 安装 chrony 会顺带卸掉 timesyncd：中途失败也要把校时服务恢复回来
  if ! apt-get install -y chrony; then
    if [ $had_chrony = 1 ]; then CLOCK_FAIL=1; CLOCK_KEPT=1; warn "chrony 更新失败（本机原有 chrony，保留不动）"; return 0; fi
    warn "chrony 安装失败"; clock_fallback; return 0
  fi
  systemctl enable chrony >/dev/null 2>&1 || true
  systemctl restart chrony || true
  # 最多等 30 秒；同步不上就换回 timesyncd，别让机器处于没人校时的状态
  if chronyc -n waitsync 6 0.5 0 5 >/dev/null 2>&1; then log "时间已同步：$(date '+%F %T %Z')"
  elif [ $had_chrony = 1 ]; then
    CLOCK_FAIL=1; CLOCK_KEPT=1; warn "chrony 30 秒内未同步（chrony 是本机原有的，保留不动；稍后用 chronyc tracking 查看）"
  else warn "chrony 30 秒内未同步"; clock_fallback; fi
}
# 回退到 systemd-timesyncd，并确认它真的在运行
clock_fallback() {
  CLOCK_FAIL=1
  echo "回退到 systemd-timesyncd…"
  if apt-get install -y systemd-timesyncd && systemctl enable --now systemd-timesyncd && systemctl is-active -q systemd-timesyncd; then
    echo "已回退到 systemd-timesyncd"
  else CLOCK_NOSYNC=1; warn "回退 timesyncd 也失败了，当前没有校时服务；请手动执行：apt-get install -y systemd-timesyncd"; fi
}

# 交换区：建 /swapfile，写入 fstab 开机挂载
# 默认按内存自动定大小（SWAP_MB 可指定）：≤2G 内存给 2 倍；2~8G 与内存相同；>8G 固定 4G
# 已有任何交换区、/swapfile 已存在、btrfs、磁盘不够都跳过；失败置 SWAP_FAIL=1
SWAPFILE=/swapfile
swap_auto_mb() {
  local m; m=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
  [[ ${m:-} =~ ^[0-9]+$ ]] && [ "$m" -gt 0 ] || { echo 1024; return; }   # 读不到内存就退回 1G
  if [ "$m" -le 2048 ]; then echo $((m * 2)); elif [ "$m" -le 8192 ]; then echo "$m"; else echo 4096; fi
}
# 把 /swapfile 登记进 fstab（已登记则不动）：先补齐原文件末尾换行，写完回读核对，失败还原
# 只认会开机自动挂载的登记（带 noauto 的不算）
swap_in_fstab() { awk -v f="$SWAPFILE" '$1==f && $3=="swap" && $4!~/(^|,)noauto(,|$)/{h=1} END{exit !h}' /etc/fstab 2>/dev/null; }
swap_fstab() {
  local bk
  swap_in_fstab && return 0
  if [ "${SWAP_BAKED:-0}" != 1 ]; then
    bak_save swap-fstab "恢复执行前的 /etc/fstab：
  cp -a $BAK_ROOT/<本目录>/fstab /etc/fstab" /etc/fstab || return 1
  fi
  # 已登记成 noauto：是有意不开机挂载，保留原配置不追加重复行，但不能报「重启后保持」
  if awk -v f="$SWAPFILE" '$1==f && $3=="swap"{h=1} END{exit !h}' /etc/fstab 2>/dev/null; then
    warn "/etc/fstab 里 $SWAPFILE 登记为 noauto，已保留原配置，重启后不会自动挂载"; return 1
  fi
  bk=$(mktemp /etc/.fstab-vps-bak.XXXXXX) && cp -p /etc/fstab "$bk" || { rm -f "${bk:-}"; warn "备份 /etc/fstab 失败，未登记交换区，重启后不会自动挂载"; return 1; }
  if { [ ! -s /etc/fstab ] || [ -z "$(tail -c1 /etc/fstab)" ] || echo >> /etc/fstab; } &&
     printf '%s none swap sw 0 0\n' "$SWAPFILE" >> /etc/fstab && swap_in_fstab; then
    rm -f "$bk"; return 0
  fi
  if cp -p "$bk" /etc/fstab; then rm -f "$bk"; else warn "还原 /etc/fstab 失败，原文件备份在 $bk"; fi
  warn "写入 /etc/fstab 失败：交换区本次已启用，但重启后不会自动挂载（修好后重跑 bash vps.sh swap 会补登记）"
  return 1
}
setup_swap() {
  local mb=${SWAP_MB:-$(swap_auto_mb)} avail cur
  # 只查一次：查询失败不能当成「没有交换区」去新建，也不能当成「已登记」跳过
  if ! cur=$(swapon --noheadings --show=NAME,SIZE 2>/dev/null); then
    warn "查询现有交换区失败（swapon），为免重复创建或漏登记，本次不改动"; SWAP_FAIL=1; return 0
  fi
  local names; names=$(awk '{print $1}' <<<"$cur"); cur=$(printf %s "$cur" | tr -s ' \n' ' ')   # 不用 <<<：它会补换行，空结果也变成一个空格
  if [ -n "$names" ]; then
    # /swapfile 在用但没登记（上次写 fstab 失败，或管理员临时开的）：
    # 只有显式 bash vps.sh swap / 菜单 7 才补登记；init 不改动原有配置，只提示
    if grep -qxF "$SWAPFILE" <<<"$names" && ! swap_in_fstab; then
      if [ "${SWAP_REPAIR:-0}" != 1 ]; then
        warn "$SWAPFILE 在用，但 /etc/fstab 里没有开机自动挂载的登记（未登记或为 noauto），本次不改动；需要持久化请执行 bash vps.sh swap"
      elif swap_fstab; then log "已把在用的 $SWAPFILE 补登记到 /etc/fstab（重启后保持）"; return 0
      else SWAP_FAIL=1; return 0; fi
    fi
    log "已有交换区（$cur），跳过"; return 0
  fi
  # 统一按十进制（前导零在 $(( )) 里会被当八进制，和 dd 的理解不一致）；上限 1T 防手误
  if [[ $mb =~ ^[0-9]{1,7}$ ]]; then mb=$((10#$mb)); else mb=0; fi
  if [ "$mb" -lt 128 ]; then warn "SWAP_MB 必须是 128~9999999 的整数（单位 MB），跳过交换区"; SWAP_FAIL=1; return 0; fi
  if [ -e "$SWAPFILE" ] || [ -L "$SWAPFILE" ]; then
    warn "$SWAPFILE 已存在但未启用，为免覆盖已有文件，跳过；确认没用就删掉后重跑 bash vps.sh swap"; SWAP_FAIL=1; return 0
  fi
  # btrfs 上普通交换文件会被拒（需 nocow 等专门处理），不在这里折腾
  if [ "$(stat -f -c %T / 2>/dev/null)" = btrfs ]; then warn "根分区是 btrfs，跳过交换区（需手动用 btrfs filesystem mkswapfile）"; SWAP_FAIL=1; return 0; fi
  avail=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')
  if ! [[ ${avail:-} =~ ^[0-9]+$ ]] || [ "$avail" -lt $((mb + 1024)) ]; then
    warn "根分区剩余 ${avail:-未知}MB，放 ${mb}MB 交换文件后不足 1G 余量，跳过"; SWAP_FAIL=1; return 0
  fi
  log "创建 ${mb}MB 交换文件 $SWAPFILE"
  bak_save swap "撤销本次建的交换区：
  swapoff $SWAPFILE
  cp -a $BAK_ROOT/<本目录>/fstab /etc/fstab
  rm -f $SWAPFILE" /etc/fstab || { SWAP_FAIL=1; return 0; }
  SWAP_BAKED=1
  # dd 写满实际数据块（fallocate 的空洞文件在部分文件系统上 swapon 会拒）；先收紧权限再写
  if ! { (umask 077; dd if=/dev/zero of="$SWAPFILE" bs=1M count="$mb" status=none) &&
         chmod 600 "$SWAPFILE" && mkswap -q "$SWAPFILE" && swapon "$SWAPFILE"; }; then
    swapoff "$SWAPFILE" 2>/dev/null || true; rm -f "$SWAPFILE"
    warn "创建交换文件失败，已清理"; SWAP_FAIL=1; return 0
  fi
  if ! swap_fstab; then SWAP_FAIL=1; return 0; fi   # 原因已由 swap_fstab 打印
  log "交换区已启用：$(swapon --noheadings --show=NAME,SIZE | tr -s ' \n' ' ')（已写入 /etc/fstab，重启后保持）"
}

do_swap() { SWAP_FAIL=0 SWAP_REPAIR=1; setup_swap; [ "$SWAP_FAIL" = 0 ] || exit 1; }

# ---------- 改动前的持久备份 + 回滚说明 ----------
# bak_save 功能名 回滚说明 文件…：把现有文件复制到 /root/vps-oneclick-bak/<时间>-<功能名>/，原来不存在的记下来，写 回滚说明.txt
BAK_ROOT=/root/vps-oneclick-bak
bak_save() {
  local name=$1 note=$2 d f; shift 2
  # 符号链接：备份只能存下链接本身，后续写入落在链接目标上，回滚恢复不了原内容 → 本项不改
  for f; do if [ -L "$f" ]; then warn "$f 是符号链接，备份存不下它指向的内容，为免改坏，本项跳过（未改动）"; return 1; fi; done
  # mktemp 保证唯一：同一秒内连跑两次也不会覆盖前一次的备份
  mkdir -p "$BAK_ROOT" && chmod 700 "$BAK_ROOT" && d=$(mktemp -d "$BAK_ROOT/$(date +%Y%m%d-%H%M%S)-$name-XXXX") ||
    { warn "建备份目录失败（$BAK_ROOT），未改动"; return 1; }
  note=${note//"$BAK_ROOT/<本目录>"/$d}   # 说明里的占位换成实际目录，复制即可用
  {
    echo "vps.sh $name 执行前的备份（$(date '+%F %T')）"
    for f; do
      if [ -e "$f" ] || [ -L "$f" ]; then cp -a "$f" "$d/" || { echo "⚠ 备份 $f 失败，未改动" >&2; return 1; }; echo "  已备份：$f"
      else echo "  原来不存在：$f"; fi
    done
    echo; echo "$note"
  } > "$d/回滚说明.txt" || return 1
  BAK_LAST=$d
  echo "  改动前备份与回滚说明：$d/回滚说明.txt"
}
# 按执行前 fail2ban 的运行/自启状态生成恢复命令（原来停着的不能回滚成启动）
f2b_state_undo() {
  if systemctl is-active -q fail2ban 2>/dev/null; then echo "  systemctl restart fail2ban"; else echo "  systemctl stop fail2ban"; fi
  if systemctl is-enabled -q fail2ban 2>/dev/null; then echo "  systemctl enable fail2ban"; else echo "  systemctl disable fail2ban"; fi
}
# 回滚说明里「把文件恢复成执行前」的命令：原来有 → 从备份拷回；原来没有 → 删掉
bak_undo() {
  local f
  for f; do
    if [ -e "$f" ] || [ -L "$f" ]; then echo "  cp -a $BAK_ROOT/<本目录>/${f##*/} $f"; else echo "  rm -f $f"; fi
  done
}

# ---------- 禁止中国大陆直连（nftables）----------
# 数据源 APNIC 官方分配表（IPv4+IPv6）；SSH 端口永远放行（管理员多在国内），白名单里的地址放行
# 对本机在监听的服务端口做无状态丢弃（连已建立的大陆连接一起断）；本机主动出站的回程包照常放行
# 开机由 vps-cnblock.service 在网卡起来之前加载；不加定时刷新，要更新数据就重跑 bash vps.sh cnblock
CNB_DIR=/etc/vps-oneclick
CNB_NFT=$CNB_DIR/cnblock.nft
CNB_ALLOW=$CNB_DIR/cnblock-allow.txt
CNB_UNIT=/etc/systemd/system/vps-cnblock.service
CNB_SRC=https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest
# 本机对外监听的端口（$1=t 或 u），排除回环和 $2（逗号分隔的 SSH 端口）
cnb_svc_ports() {
  ss -Hln"$1" 2>/dev/null | awk -v ex=",$2," '{a=$4; if (a ~ /^127\./ || a ~ /^\[::1\]/ || a ~ /%lo[]:]/) next
    p=a; sub(/.*:/,"",p); if (p ~ /^[0-9]+$/ && index(ex, "," p ",") == 0) print p}' | sort -un | paste -sd, || true
}
cnb_active() { nft list table inet vps_cnblock >/dev/null 2>&1; }
cnb_unit_text() {
  printf '%s\n' '[Unit]' 'Description=vps-oneclick: block mainland China direct inbound (nftables)' \
    'DefaultDependencies=no' 'After=local-fs.target nftables.service' 'Before=network-pre.target shutdown.target' \
    'Wants=network-pre.target' 'Conflicts=shutdown.target' '' '[Service]' 'Type=oneshot' 'RemainAfterExit=yes' \
    "ExecStart=$(command -v nft) -f $CNB_NFT" '' '[Install]' 'WantedBy=sysinit.target'
}
setup_cnblock() {
  local ssh pxy tmp n4 n6 tcp udp a4="" a6="" old="" e nmiss pkg_new=0 dir_new=0 pre_on=0 reload_ok=0
  # 执行前目录是否已有（nftables 是否已装、规则表是否在生效，到临装/临加载前再看）。都等到确定要改时才动，失败时据此还原
  [ -d "$CNB_DIR" ] || dir_new=1
  ssh=$(sshd_ports)
  [ -n "$ssh" ] || { warn "识别不到 sshd 实际监听端口，为免把自己锁在外面，未启用禁大陆"; return 1; }
  # SSH 经本机代理/容器转入时，公网入口是代理端口：它会被当成服务端口封掉 → 国内管理员连不上
  ssh_via_local_proxy && pxy=0 || pxy=$?
  case $pxy in
    0) warn "当前 SSH 经本机代理/容器转入，启用后国内可能连不上入口，未启用禁大陆"; return 1 ;;
    2) warn "查不清当前 SSH 是否经本机代理转入，为免锁死，未启用禁大陆"; return 1 ;;
  esac
  warn "Docker 映射端口、DNAT 端口转发也会拦截大陆来源（含已建立的连接）；本机若给国内用户做 DNAT 中转，不要启用"
  tmp=$(mktemp -d)
  log "下载 APNIC 分配表"
  if ! curl -fsSL --max-time 120 -o "$tmp/apnic" "$CNB_SRC"; then rm -rf "$tmp"; warn "下载 APNIC 数据失败，未改动"; return 1; fi
  # IPv4 给的是「起始地址+数量」，换成 a.b.c.d-e.f.g.h 区间（nft 区间集合直接认，不用 python 拆 CIDR）
  awk -F'|' '$1=="apnic" && $2=="CN" && $3=="ipv4" {split($4,o,"."); s=((o[1]*256+o[2])*256+o[3])*256+o[4]; e=s+$5-1
    printf "%s-%d.%d.%d.%d\n", $4, int(e/16777216), int(e/65536)%256, int(e/256)%256, e%256}' "$tmp/apnic" > "$tmp/v4"
  awk -F'|' '$1=="apnic" && $2=="CN" && $3=="ipv6" {print $4 "/" $5}' "$tmp/apnic" > "$tmp/v6"
  n4=$(wc -l < "$tmp/v4"); n6=$(wc -l < "$tmp/v6")
  # 正常 CN IPv4 约 8000~9000 段、IPv6 约 3000 段；明显偏少 = 下载残缺，宁可不动
  if [ "$n4" -lt 5000 ] || [ "$n6" -lt 1000 ]; then rm -rf "$tmp"; warn "APNIC 数据异常（IPv4 $n4 段 / IPv6 $n6 段），未改动"; return 1; fi
  # 白名单此处只读；原来没有时内容就是空的，模板等规则加载成功后才建
  [ ! -f "$CNB_ALLOW" ] || for e in $(sed 's/#.*//' "$CNB_ALLOW"); do if [[ $e == *:* ]]; then a6+="${a6:+, }$e"; else a4+="${a4:+, }$e"; fi; done
  tcp=$(cnb_svc_ports t "$ssh"); udp=$(cnb_svc_ports u "$ssh")
  {
    echo "# 由 vps.sh cnblock 生成（$(date '+%F %T')）：IPv4 $n4 段 / IPv6 $n6 段；SSH 端口 $ssh 放行"
    echo "# 改白名单编辑 $CNB_ALLOW 后重跑 bash vps.sh cnblock；撤销 bash vps.sh cnblock off"
    echo 'table inet vps_cnblock'
    echo 'delete table inet vps_cnblock'
    echo 'table inet vps_cnblock {'
    echo '  set cn4 { type ipv4_addr; flags interval; auto-merge'
    echo "    elements = { $(paste -sd, "$tmp/v4" | sed 's/,/, /g') } }"
    echo '  set cn6 { type ipv6_addr; flags interval; auto-merge'
    echo "    elements = { $(paste -sd, "$tmp/v6" | sed 's/,/, /g') } }"
    # 每条声明都以分号结尾：白名单为空时 "flags interval }" 少了分号，nft 不认
    if [ -n "$a4" ]; then echo "  set allow4 { type ipv4_addr; flags interval; elements = { $a4 }; }"
    else echo '  set allow4 { type ipv4_addr; flags interval; }'; fi
    if [ -n "$a6" ]; then echo "  set allow6 { type ipv6_addr; flags interval; elements = { $a6 }; }"
    else echo '  set allow6 { type ipv6_addr; flags interval; }'; fi
    echo '  chain input {'
    echo '    type filter hook input priority filter - 5; policy accept;'
    echo '    iif "lo" accept'
    echo "    tcp dport { $ssh } accept"   # 永远第一优先：管理通道不能被锁死
    echo '    ip saddr @allow4 accept'
    echo '    ip6 saddr @allow6 accept'
    # 服务端口无状态丢弃：只列本机在监听的端口，绝不能写成「除 SSH 外全部」，否则会拦掉本机出站连接的回程包
    [ -z "$tcp" ] || echo "    ip saddr @cn4 tcp dport { $tcp } drop"$'\n'"    ip6 saddr @cn6 tcp dport { $tcp } drop"
    [ -z "$udp" ] || echo "    ip saddr @cn4 udp dport { $udp } drop"$'\n'"    ip6 saddr @cn6 udp dport { $udp } drop"
    echo '    ct state established,related accept'
    echo '    ip saddr @cn4 drop'
    echo '    ip6 saddr @cn6 drop'
    echo '  }'
    # Docker 映射端口 / DNAT 端口转发：prerouting 已改成容器（或别的主机）地址，走 forward 不走 input
    # 只拦经过 DNAT 的（=从外面打进映射端口的）；容器出站是 SNAT，回程包不受影响。和 input 一样连已建立的一起断
    # 只看原始方向：海外客户端经本机 DNAT 到大陆后端时，后端回包源地址是大陆、也带 dnat 标记，不能拦
    # 优先级 filter-5 早于 Docker 自己的 forward 链；任一基链 drop 即最终结果，Docker 那边放行也没用
    echo '  chain forward {'
    echo '    type filter hook forward priority filter - 5; policy accept;'
    echo '    ip saddr @allow4 accept'
    echo '    ip6 saddr @allow6 accept'
    echo '    ct direction original ct status dnat ip saddr @cn4 drop'
    echo '    ct direction original ct status dnat ip6 saddr @cn6 drop'
    echo '  }'
    echo '}'
  } > "$tmp/new.nft"
  # 本次新装的 nftables：失败还原时一并卸掉，否则提示「未改动 / 已还原」却留下了新装的包
  # 判断已装看 dpkg 记录：装到一半失败（unpacked/half-configured 等）也要卸；失败返回 1，调用处必须接住
  cnb_unpkg() {
    local st; [ $pkg_new = 1 ] || return 0
    st=$(dpkg-query -W -f='${db:Status-Status}' nftables 2>/dev/null || true)
    case $st in ""|not-installed|config-files) return 0 ;; esac
    apt-get remove -y nftables >/dev/null 2>&1 && return 0
    warn "卸载本次新装的 nftables 失败：apt-get remove -y nftables"; return 1
  }
  nmiss=$(missing_pkgs nftables)   # 临装前才判断：下载期间别的 apt 任务装上的不算本次新装
  # 本次新装 = 装之前 dpkg 里完全没有（原来就装到一半的，修好它但失败时不归本次卸）
  case $(dpkg-query -W -f='${db:Status-Status}' nftables 2>/dev/null || true) in ""|not-installed|config-files) [ -z "$nmiss" ] || pkg_new=1 ;; esac
  if [ -n "$nmiss" ]; then
    log "安装 nftables"
    { apt-get update && apt-get install -y nftables; } || { rm -rf "$tmp"; cnb_unpkg || true; warn "安装 nftables 失败，未启用禁大陆"; return 1; }
  fi
  if ! e=$(nft -c -f "$tmp/new.nft" 2>&1); then
    rm -rf "$tmp"
    if cnb_unpkg; then warn "生成的规则未通过 nft 预检（白名单 $CNB_ALLOW 里有写错的地址？），未改动："
    else warn "生成的规则未通过 nft 预检（白名单 $CNB_ALLOW 里有写错的地址？）；本次新装的 nftables 未能卸掉，见上方："; fi
    echo "$e" | head -3; return 1
  fi
  # 记下原状态，任何一步失败都还原：原规则文件、原服务单元、原来是否启用
  [ -f "$CNB_NFT" ] && cp -p "$CNB_NFT" "$tmp/old.nft" && old=1
  [ -f "$CNB_UNIT" ] && cp -p "$CNB_UNIT" "$tmp/old.unit"
  local was_on=0; systemctl is-enabled -q vps-cnblock 2>/dev/null && was_on=1
  # 规则表此刻是否在生效（nft 已可用）：决定失败时是加载回旧规则还是删表，不能拿「包是否已装」来推断
  # 查询出错 ≠ 表不存在：查不清原状态就不动，免得失败还原时把原来在生效的规则删掉
  local tabs; if ! tabs=$(nft list tables 2>/dev/null); then
    rm -rf "$tmp"; cnb_unpkg || true; warn "无法查询 nftables 规则集，查不清原状态，未启用禁大陆"; return 1
  fi
  grep -qx 'table inet vps_cnblock' <<<"$tabs" && pre_on=1
  local undo unit_undo   # 不在赋值里写 $([ … ] && …)：条件为假时赋值返回 1，set -e 会中止脚本
  if [ -f "$tmp/old.unit" ]; then unit_undo="cp -p $BAK_ROOT/<本目录>/vps-cnblock.service $CNB_UNIT"; else unit_undo="rm -f $CNB_UNIT"; fi
  if [ $was_on = 1 ]; then unit_undo+="; systemctl daemon-reload; systemctl enable vps-cnblock"; else unit_undo+="; systemctl daemon-reload"; fi
  if [ -n "$old" ]; then
    undo="恢复到本次执行之前（上一版规则；原开机服务$([ $was_on = 1 ] && echo 已 || echo 未)启用）：
  systemctl disable vps-cnblock
  cp -p $BAK_ROOT/<本目录>/cnblock.nft $CNB_NFT$([ $pre_on = 1 ] && echo " && nft -f $CNB_NFT" || echo "; nft delete table inet vps_cnblock 2>/dev/null || true")
  $unit_undo"
  else
    undo="本次之前没有启用禁大陆，恢复原状 = 整体撤销：
  bash vps.sh cnblock off
  （或手动：systemctl disable vps-cnblock; rm -f $CNB_UNIT $CNB_NFT; systemctl daemon-reload; nft delete table inet vps_cnblock）"
  fi
  [ $pkg_new = 0 ] || undo+="
卸掉本次新装的 nftables（之后若装了防爆破，它也要用 nftables，就别卸）：
  apt-get remove -y nftables
$AUTORM"
  bak_save cnblock "$undo
白名单：编辑 $CNB_ALLOW 后重跑 bash vps.sh cnblock" "$CNB_NFT" "$CNB_UNIT" "$CNB_ALLOW" || { rm -rf "$tmp"; cnb_unpkg || true; return 1; }
  local rbad=0; rwarn() { rbad=1; warn "$@"; }
  cnb_done() { if [ $rbad = 0 ]; then warn "$1，已还原原状态"; else warn "$1，还原未完成，请按上方提示处理"; fi; }
  cnb_restore() {
    rbad=0   # 还原中有任何一步失败，调用处就不能报「已还原」
    if [ -n "$old" ]; then cp -p "$tmp/old.nft" "$CNB_NFT" || rwarn "还原原规则文件失败，请检查 $CNB_NFT"; else rm -f "$CNB_NFT" || rwarn "删除 $CNB_NFT 失败"; fi
    # 执行前规则表在生效才加载回旧规则；原来没生效（含原来没装 nftables）只拷回文件、删掉本次的表
    if [ -n "$old" ] && [ $pre_on = 1 ]; then nft -f "$tmp/old.nft" 2>/dev/null && reload_ok=1 || rwarn "重新加载原规则失败，请检查 $CNB_NFT"
    else ! cnb_active || nft delete table inet vps_cnblock || rwarn "删除本次加载的规则失败：nft delete table inet vps_cnblock"; fi
    # 先 disable 再删/换单元文件：单元文件先删了，disable 就清不掉 sysinit.target.wants 里的自启链接
    systemctl disable -q vps-cnblock 2>/dev/null || true
    # 每步各自兜底：set -e 下任何一步失败都不能跳过后面的清理和卸包
    { if [ -f "$tmp/old.unit" ]; then cp -p "$tmp/old.unit" "$CNB_UNIT"; else rm -f "$CNB_UNIT"; fi; } || rwarn "还原开机服务单元失败，请检查 $CNB_UNIT"
    systemctl daemon-reload 2>/dev/null || true
    if [ $was_on = 1 ]; then systemctl enable -q vps-cnblock 2>/dev/null || rwarn "重新启用 vps-cnblock 失败"; fi
    # 核对自启实际状态：disable 失败会被上面吞掉，残留的自启链接下次开机就会加载
    if [ $was_on = 0 ] && { systemctl is-enabled -q vps-cnblock 2>/dev/null || [ -L /etc/systemd/system/sysinit.target.wants/vps-cnblock.service ]; }; then
      rwarn "开机自启未能撤销：systemctl disable vps-cnblock；单元文件已删时改用 rm -f /etc/systemd/system/sysinit.target.wants/vps-cnblock.service && systemctl daemon-reload"
    fi
    [ $dir_new = 0 ] || rmdir "$CNB_DIR" 2>/dev/null || true   # 只删本次新建、且仍为空的目录
    rm -rf "$tmp"
    # 规则表删不掉还卸 nftables，会留下在生效、却没有 nft 可查可撤的规则
    # 表还在、却不是「原来就在且已成功加载回旧规则」：卸了 nft 就没法查/撤，保留
    if cnb_active && ! { [ $pre_on = 1 ] && [ $reload_ok = 1 ]; }; then [ $pkg_new = 0 ] || rwarn "规则表仍在且未确认恢复为原规则，保留 nftables 以便手动处理：nft list table inet vps_cnblock"
    elif ! cnb_unpkg; then rbad=1; fi
  }
  if ! { mkdir -p "$CNB_DIR" && install -m 644 "$tmp/new.nft" "$CNB_NFT" && nft -f "$CNB_NFT"; }; then
    cnb_restore; cnb_done "加载规则失败"; return 1
  fi
  if ! { cnb_unit_text > "$CNB_UNIT" && systemctl daemon-reload && systemctl enable -q vps-cnblock; }; then
    cnb_restore; cnb_done "写入/启用开机服务失败（不能只即时生效、重启后却丢失）"; return 1
  fi
  # 回读核对：表在、SSH 放行规则在、开机服务已启用
  # 先存进变量再 grep：管道里 grep -q 提前退出会让 nft 收到 SIGPIPE，pipefail 下整条判失败
  local chain fwd; chain=$(nft list chain inet vps_cnblock input 2>/dev/null) || chain=""
  fwd=$(nft list chain inet vps_cnblock forward 2>/dev/null) || fwd=""
  if ! grep -qE "tcp dport (\{ )?${ssh//,/, }( \})? accept" <<<"$chain" || ! grep -q 'ct direction original ct status dnat ip saddr @cn4 drop' <<<"$fwd" || ! grep -q 'ct direction original ct status dnat ip6 saddr @cn6 drop' <<<"$fwd" || ! systemctl is-enabled -q vps-cnblock; then
    cnb_restore; cnb_done "回读核对失败（SSH 放行规则、转发链规则或开机服务不对）"; return 1
  fi
  rm -rf "$tmp"
  # 白名单模板：set -C 不覆盖已有文件（含运行期间别人建的）；真建了才往回滚说明里追加删除命令
  if [ ! -e "$CNB_ALLOW" ]; then
    if (set -C; printf '# 放行直连本机的大陆地址：每行一个 IP 或 CIDR（IPv4/IPv6 均可），改完重跑 bash vps.sh cnblock\n' > "$CNB_ALLOW") 2>/dev/null; then
      printf '删掉本次新建的白名单：\n  rm -f %s%s\n' "$CNB_ALLOW" "$([ $dir_new = 1 ] && echo "; rmdir $CNB_DIR 2>/dev/null || true" || true)" >> "$BAK_LAST/回滚说明.txt" ||
        warn "回滚说明未能补上删除白名单的命令：rm -f $CNB_ALLOW"
    else warn "建白名单模板失败（不影响规则）：$CNB_ALLOW"; fi
  fi
  log "已禁止中国大陆直连：IPv4 $n4 段 / IPv6 $n6 段；SSH 端口 $ssh 放行；服务端口 tcp:${tcp:-无} udp:${udp:-无}（重启后保持）"
  echo "  白名单 $CNB_ALLOW；更新数据重跑 bash vps.sh cnblock；撤销 bash vps.sh cnblock off"
  echo "  注意：放行的是此刻的 SSH 端口；以后改了 SSH 端口，先保持当前连接，重跑 bash vps.sh cnblock 再用新端口测试登录"
}
cnblock_off() {
  local bad=0
  # 查不了规则集就不能把「查询失败」当成「表不存在」去报撤销成功
  if command -v nft >/dev/null && ! nft list tables >/dev/null 2>&1; then warn "无法查询 nftables 规则集，未撤销"; return 1; fi
  if [ -e "$CNB_NFT" ] || [ -e "$CNB_UNIT" ]; then
    bak_save cnblock-off "恢复撤销前的禁大陆：
  cp -p $BAK_ROOT/<本目录>/cnblock.nft $CNB_NFT && nft -f $CNB_NFT
  cp -p $BAK_ROOT/<本目录>/vps-cnblock.service $CNB_UNIT && systemctl daemon-reload && systemctl enable vps-cnblock
（或直接重跑 bash vps.sh cnblock 按最新数据重新生成）" "$CNB_NFT" "$CNB_UNIT" || return 1
  fi
  if systemctl is-enabled -q vps-cnblock 2>/dev/null; then systemctl disable -q vps-cnblock || bad=1; fi
  rm -f "$CNB_UNIT" "$CNB_NFT"; systemctl daemon-reload || bad=1
  if cnb_active; then nft delete table inet vps_cnblock || bad=1; fi
  if [ $bad = 0 ] && ! cnb_active && [ ! -e "$CNB_UNIT" ]; then log "已撤销禁大陆（白名单 $CNB_ALLOW 保留）"
  else warn "撤销未完全成功，请检查：nft list table inet vps_cnblock / $CNB_UNIT"; return 1; fi
}
do_cnblock() {
  # 不能写成 setup_cnblock || exit 1：|| 左侧的函数体内 set -e 整体失效；失败时 return 1 会在这里按 set -e 退出
  if [ "${1:-}" = off ]; then cnblock_off; return 0; fi
  [ -z "${1:-}" ] || { echo "用法：bash vps.sh cnblock [off]"; exit 1; }
  setup_cnblock
}

# ---------- 禁 ping（不回应 ICMP echo，ping.pe 等全球探测显示 100% 丢包）----------
# 只影响别人 ping 本机；本机 ping 出去、TCP/UDP 服务、路径 MTU 探测都不受影响
NOPING_CONF=/etc/sysctl.d/98-no-ping.conf
noping_keys() {   # 本机存在的开关（内核没有 IPv6 时只有 IPv4 那项）
  echo net.ipv4.icmp_echo_ignore_all
  [ ! -e /proc/sys/net/ipv6/icmp/echo_ignore_all ] || echo net.ipv6.icmp.echo_ignore_all
}
do_noping() {
  local k v bad=0 cur=""
  case ${1:-} in off|"") ;; *) echo "用法：bash vps.sh noping [off]"; exit 1 ;; esac
  for k in $(noping_keys); do cur+="sysctl -w $k=$(sysctl -n "$k" 2>/dev/null || echo 0); "; done
  bak_save "noping${1:+-off}" "恢复到本次执行之前：
  $([ -e "$NOPING_CONF" ] && echo "cp -p $BAK_ROOT/<本目录>/$(basename "$NOPING_CONF") $NOPING_CONF" || echo "rm -f $NOPING_CONF")
  $cur" "$NOPING_CONF" || exit 1
  if [ "${1:-}" = off ]; then
    rm -f "$NOPING_CONF"
    for k in $(noping_keys); do sysctl -qw "$k=0" || bad=1; done
  elif [ -z "${1:-}" ]; then
    { echo "# vps.sh noping：不回应 ping；撤销 bash vps.sh noping off"; for k in $(noping_keys); do echo "$k = 1"; done; } > "$NOPING_CONF"
    sysctl -q -p "$NOPING_CONF" || bad=1
  fi
  # 回读核对运行值
  for k in $(noping_keys); do
    v=$(sysctl -n "$k" 2>/dev/null) || { bad=1; continue; }
    [ "$v" = "$([ "${1:-}" = off ] && echo 0 || echo 1)" ] || bad=1
  done
  [ $bad = 0 ] || { warn "设置未完全生效，请检查：sysctl $(noping_keys | paste -sd' ')"; exit 1; }
  if [ "${1:-}" = off ]; then log "已恢复回应 ping"; else log "已禁 ping（即时生效，重启后保持）；撤销 bash vps.sh noping off"; fi
}

# 单独禁用 IPv6：不跑 apt（无需预检），不安全时 disable_ipv6 会跳过 → 以失败退出
do_ipv6() {
  local V6_DONE=0   # 成功标记只能由本轮 disable_ipv6 设置（不吃继承的环境变量）
  # 不能写成 disable_ipv6 || exit 1：|| 左侧的函数体内 set -e 整体失效；失败时 return 1 会在这里按 set -e 退出
  disable_ipv6
  if [ "$V6_DONE" != 1 ]; then
    if [ -f "$V6CONF" ] && v6_any_on; then
      warn "本轮未禁用，但有遗留的 $V6CONF：下次重启或软件包重载 sysctl 时会生效。不想禁用请 rm $V6CONF"
    fi
    exit 1
  fi
  log "已禁用 IPv6（即时生效，重启后保持）。恢复见上面的 回滚说明.txt"
}

# 单独从菜单/命令行执行时也会跑 apt，同样要先过 IPv6 预检
run_alone() {
  export DEBIAN_FRONTEND=noninteractive; v6_preflight; apt-get update; "$1"
  [ "${F2B_FAIL:-0}${CLOCK_FAIL:-0}${SWAP_FAIL:-0}${INIT_SKIP:+1}" = 000 ] || exit 1
}

# 各项开关默认全开；菜单里可逐项关掉
# 禁用 IPv6 默认关：只有公网 IPv6、IPv4 是私网的机器禁用后会远程失联，必须由操作者确认后显式开启
INIT_TOOLS="curl vim htop unzip jq bind9-dnsutils iperf3 mtr-tiny"   # Debian 13 的 dnsutils 只是虚拟包名，查不到安装状态
UPG=1 TOOLS=1 KERNEL=1 BBR=1 F2B=1 CLOCK=1 SWAP=1 NOV6=0

do_init() {
  export DEBIAN_FRONTEND=noninteractive
  local o=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  INIT_SKIP=""
  V6_DONE=0 V6_LEFTOVER=0   # 只按本轮结果判断（不吃继承的环境变量）；menu_init 之后还要读 V6_LEFTOVER，不能 local
  v6_preflight   # 必须在任何 apt 操作之前
  apt-get update
  if [ $UPG = 1 ] || [ $TOOLS = 1 ]; then
    local miss; miss=$(missing_pkgs $INIT_TOOLS)
    if bak_save packages "系统更新（full-upgrade）无法自动回滚：旧版本软件包通常已不在源里。
执行前的软件包与版本清单：本目录 packages-before.txt（对比：dpkg-query -W | diff $BAK_ROOT/<本目录>/packages-before.txt -）
$([ $TOOLS = 1 ] && [ -n "$miss" ] && printf '撤销本次新装的常用工具：\n  apt-get remove -y%s\n%s' "$miss" "$AUTORM" || echo "常用工具：执行前均已安装或本次未选，无需撤销")"; then
      # 清单是升级前唯一的版本记录：写不成功就不升级
      if ! { dpkg-query -W > "$BAK_LAST/packages-before.txt" 2>/dev/null && [ -s "$BAK_LAST/packages-before.txt" ]; }; then
        UPG=0 TOOLS=0; INIT_SKIP+=" 系统更新/常用工具"; warn "软件包清单写入失败，跳过系统更新与常用工具"
      fi
    else UPG=0 TOOLS=0; INIT_SKIP+=" 系统更新/常用工具"; warn "无法备份，跳过系统更新与常用工具"; fi
  fi
  if [ $UPG = 1 ]; then log "更新系统"; apt-get "${o[@]}" full-upgrade -y; fi
  if [ $TOOLS = 1 ]; then
    log "安装常用工具"
    apt-get "${o[@]}" install -y $INIT_TOOLS
  fi
  [ $KERNEL = 1 ] && install_kernel
  [ $BBR = 1 ] && enable_bbr
  [ $F2B = 1 ] && setup_fail2ban
  [ $CLOCK = 1 ] && setup_clock
  [ $SWAP = 1 ] && setup_swap
  [ $NOV6 = 1 ] && disable_ipv6
  # 只即时应用本轮写的配置（不用 sysctl --system，免得重载上次残留的禁用 IPv6 配置把 IPv6 SSH 断掉）
  if [ -f "$V6CONF" ] && [ "${V6_DONE:-0}" != 1 ]; then
    log "注意：$V6CONF 是之前留下的，本轮未应用，但下次开机会生效；不想禁用请删掉它"
    V6_LEFTOVER=1
  fi
  # 没有升级前的软件包清单就不自动卸载（卸了无从对照恢复）
  case $INIT_SKIP in *系统更新*) warn "软件包清单未备份，跳过 apt-get autoremove" ;; *) apt-get autoremove -y ;; esac
  [ "${F2B_FAIL:-0}" = 1 ] && warn "防爆破未成功启用，见上方提示"
  if [ "${CLOCK_NOSYNC:-0}" = 1 ]; then warn "时钟：chrony 失败且回退 timesyncd 也失败，当前没有校时服务，见上方提示"
  elif [ "${CLOCK_KEPT:-0}" = 1 ]; then warn "时钟：本机原有 chrony 未能同步/更新，已保留原样未回退，见上方提示"
  elif [ "${CLOCK_FAIL:-0}" = 1 ]; then warn "时钟：chrony 失败，已回退到 systemd-timesyncd"; fi
  [ "${SWAP_FAIL:-0}" = 1 ] && warn "交换区未成功启用，见上方提示"
  [ -z "$INIT_SKIP" ] || warn "因无法备份而跳过（未改动）：$INIT_SKIP"
  log "完成。重启后执行 bash vps.sh check 核对"
  echo "  本轮各项改动前的备份与回滚说明：$BAK_ROOT/（每个目录一份 回滚说明.txt）"
}

# ---------- 交互菜单 ----------
# 从 /dev/tty 读（脚本被管道执行时 stdin 不是键盘）；读失败（无终端/Ctrl+D）一律中止，绝不当成默认值继续
die_input() { echo; echo "读取输入失败（无终端或 Ctrl+D），已取消，未做任何改动"; exit 1; }
# ask 变量名 提示 默认值
ask() { local __a; read -rp "$2 [$3]: " __a </dev/tty || die_input; printf -v "$1" '%s' "${__a:-$3}"; }
yn() { local __r; ask __r "$1 (y/n)" "${2:-y}"; [[ $__r =~ ^[Yy] ]]; }

menu_reinstall() {
  local args=() p1 p2 key="" port mode confirm
  ask mode "新系统登录方式：1=密码 2=SSH公钥" 1
  case $mode in
    2) ask key "粘贴公钥（ssh-ed25519 ...）" ""
       check_pubkey "$key"   # 确认前先校验并显示指纹（do_reinstall 里还会再校验一次）
       args+=(--ssh-key "$key") ;;
    *) while :; do
         read -rsp "新 root 密码: " p1 </dev/tty || die_input; echo
         read -rsp "再输一次: " p2 </dev/tty || die_input; echo
         [ -n "$p1" ] && [ "$p1" = "$p2" ] && break
         echo "两次不一致或为空，重输"
       done
       args+=(--password "$p1") ;;
  esac
  # 端口可自定义，回车默认 22；输错会导致新系统 SSH 起不来，所以必须是 1-65535 的数字
  while :; do
    ask port "SSH 端口" 22
    [[ $port =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) && break
    echo "端口必须是 1-65535 的数字，重输"
  done
  port=$((10#$port))
  [ "$port" = 22 ] || args+=(--ssh-port "$port")
  warn "将清空整块硬盘重装 Debian 13；用户 root，登录方式：$([ -n "$key" ] && echo 公钥 || echo 密码)，SSH 端口：$port"
  ask confirm "确认请输入 yes" no
  [ "$confirm" = yes ] || { echo "已取消"; exit 0; }
  NO_COUNTDOWN=1 do_reinstall "${args[@]}"
}

# 是否把当前 SSH 来源加入防爆破白名单：必须由管理员确认（经代理/容器转入时加了等于放行所有人）
ask_admin_ip() {
  [ "$F2B" = 1 ] || return 0
  # 每次都确认入口是否直连：经另一台机器的代理（HAProxy 等）转发时脚本无法识别，所以默认 n，必须显式输入 y
  if yn "SSH 公网入口是直连本机的吗？（客户端直接连本机 IP 才输 y；经 frp/HAProxy/容器/另一台机器转发的选 n）" n; then
    F2B_DIRECT=1
  else
    F2B=0; echo "已跳过 SSH 防爆破：经代理转发时请在代理那一层做限速/封禁（若其实是直连，之后菜单选 4 并输入 y 再开）"
    f2b_disable_sshd   # 已在跑的旧 sshd jail 会把代理地址（=整个入口）封死，关掉它
    return 0
  fi
  [ -n "${SSH_CONNECTION:-}" ] || return 0
  local ip; ip=$(ssh_admin_ips)
  [ -n "$ip" ] || return 0
  if ssh_via_local_proxy; then echo "（当前 SSH 经本机代理/容器转入，不建议加白名单）"; fi
  if yn "把当前 SSH 来源 $ip 加入防爆破白名单？（确认这是你独立的管理出口才选 y）" n; then F2B_ADMIN=$ip; fi
}
menu_init() {
  yn "更新系统 (full-upgrade)" || UPG=0
  yn "安装常用工具 (curl vim htop unzip jq dig iperf3 mtr)" || TOOLS=0
  yn "安装 XanMod 内核 (自动识别 v1/v2/v3)" || KERNEL=0
  yn "开启 BBR + fq" || BBR=0
  yn "SSH 防爆破 (fail2ban)" || F2B=0
  ask_admin_ip
  yn "时钟同步 (chrony + 北京时区)" || CLOCK=0
  yn "交换区 (${SWAP_MB:-$(swap_auto_mb)}MB /swapfile，已有交换区则跳过)" || SWAP=0
  if yn "禁用 IPv6（确认本机有公网 IPv4 再选 y）" n; then NOV6=1; fi
  do_init
  # 此时改动已做完：这里读不到输入不能再说"未做任何改动"
  # 有遗留的禁用 IPv6 配置时，重启会让它生效（仅 IPv6 公网入口的机器会失联）→ 默认不重启
  local r d=y
  [ "${V6_LEFTOVER:-0}" = 1 ] && { d=n; warn "有遗留的禁用 IPv6 配置，重启后 IPv6 会被禁用；确认无影响再重启，否则先删掉 $V6CONF"; }
  # 防爆破/时钟有失败：先处理再重启（尤其没有校时服务时），默认不重启
  [ "${F2B_FAIL:-0}${CLOCK_FAIL:-0}${SWAP_FAIL:-0}${INIT_SKIP:+1}" = 000 ] || { d=n; warn "有项目未成功（见上方提示），建议先处理再重启"; }
  read -rp "现在重启？(y/n) [$d]: " r </dev/tty || { echo; echo "初始化改动已保留，尚未重启；请手动 reboot"; exit 1; }
  # reboot 只是发出请求、立刻返回：不 exit 的话会先打出下面的「未重启」
  if [[ ${r:-$d} =~ ^[Yy] ]]; then echo "正在重启…"; reboot; exit 0; fi
  echo "未重启；新内核等改动要重启后才生效"
  [ "${F2B_FAIL:-0}${CLOCK_FAIL:-0}${SWAP_FAIL:-0}${INIT_SKIP:+1}" = 000 ] || exit 1
}

banner() {
  local os mem
  os=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-未知}") || os=未知
  mem=$(awk '/^MemTotal:/{printf "%.1fG", $2/1048576}' /proc/meminfo 2>/dev/null) || mem="?"
  printf '%s\n' "${C_C}══════════════════════════════════════════════════════${C_0}"
  printf '%s\n' "  ${C_B}vps-oneclick${C_0}  Debian 13 一键重装与优化  ${C_C}v$VPS_VER${C_0}"
  printf '%s\n' "${C_C}══════════════════════════════════════════════════════${C_0}"
  echo "  系统：$os　内核：$(uname -r)　内存：$mem"
  echo "  除重装外，每项改动前自动备份到 $BAK_ROOT/（各目录有 回滚说明.txt）"
  echo "  ${C_R}重装会清空整盘、无法回滚，请先自行异地备份数据${C_0}"
  echo
}
mi() { printf '  %s%2s%s) %s\n' "$C_G" "$1" "$C_0" "$2"; }
menu() {
  banner
  echo "${C_B}【安装】${C_0}"
  mi 1 "重装 Debian 13（${C_R}清空整盘${C_0}，调用 bin456789/reinstall）"
  mi 2 "初始化：更新/工具/XanMod 内核/BBR/防爆破/时钟/交换区/可选禁用 IPv6"
  mi 3 "检查结果"
  echo "${C_B}【加固】${C_0}"
  mi 4 "SSH 防爆破（fail2ban）"
  mi 6 "禁用 IPv6"
  mi 8 "禁止中国大陆直连（SSH 端口照常放行）"
  mi 9 "禁 ping（不回应 ICMP echo）"
  echo "${C_B}【维护】${C_0}"
  mi 5 "时钟同步（chrony + 北京时区）"
  mi 7 "交换区（${SWAP_MB:-$(swap_auto_mb)}MB /swapfile）"
  mi 0 "退出"
  echo
  local c; ask c "请选择" 2
  case $c in
    1) menu_reinstall ;;
    2) menu_init ;;
    3) do_check ;;
    4) F2B=1; ask_admin_ip; if [ "$F2B" = 1 ]; then run_alone setup_fail2ban; fi
       [ "${F2B_FAIL:-0}" = 0 ] || exit 1 ;;
    5) run_alone setup_clock ;;
    6) if yn "禁用 IPv6（确认本机有公网 IPv4 再选 y）" n; then do_ipv6; fi ;;
    7) do_swap ;;
    8) if yn "禁止中国大陆直连本机及 Docker 映射端口/DNAT 转发（SSH 端口 $(sshd_ports) 仍放行；给国内用户做 DNAT 中转的机器别开）" n; then do_cnblock; fi ;;
    9) if yn "禁 ping（别人 ping 本机无回应，本机服务不受影响）" n; then do_noping; fi ;;
    *) exit 0 ;;
  esac
}

do_check() {
  local bad=0 v f on="" off=""   # off：核心优化项未启用（不算异常，单独列出）
  echo "${C_B}━━━━━━━━━━━━ vps.sh 检查结果 ━━━━━━━━━━━━${C_0}"
  echo "内核:     $(uname -r)"
  v=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || { v=查询失败; bad=1; }
  echo "拥塞控制: $v"; [ "$v" = bbr ] || off+=" BBR"
  v=$(sysctl -n net.core.default_qdisc 2>/dev/null) || { v=查询失败; bad=1; }
  echo "队列:     $v"; [ "$v" = fq ] || off+=" fq"
  if [ ! -d /proc/sys/net/ipv6 ]; then
    echo "IPv6:     内核已无 IPv6"
  else
    # 全局开关为 1 时个别接口仍可能开着，逐接口看
    for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
      if v=$(cat "$f" 2>/dev/null); then
        [ "$v" = 1 ] || on+=" $(basename "$(dirname "$f")")"
      elif [ -e "$f" ]; then bad=1; echo "读取失败: $f"   # 已消失的临时接口直接跳过
      fi
    done
    if [ -n "$on" ]; then echo "IPv6:     未禁用的接口:$on"; else echo "IPv6:     所有接口已禁用"; fi
    if v=$(ip -6 addr show 2>/dev/null); then echo "IPv6地址: $(grep -c inet6 <<<"$v" || true) 个"
    else echo "IPv6地址: 查询失败"; bad=1; fi
  fi
  if command -v fail2ban-client >/dev/null; then
    if v=$(fail2ban-client status sshd 2>/dev/null); then
      echo "防爆破:   工作中，当前封禁 $(awk -F: '/Currently banned/{gsub(/[[:space:]]/,"",$2); print $2}' <<<"$v") 个"
    else echo "防爆破:   fail2ban 未正常工作"; bad=1; fi
  else echo "防爆破:   未安装"; off+=" 防爆破"; fi
  if command -v chronyc >/dev/null; then
    if v=$(chronyc -n tracking 2>/dev/null); then
      v=$(awk -F': ' '/Leap status/{print $2}' <<<"$v")
      if [ "$v" = Normal ]; then echo "时钟:     chrony 已同步，$(date '+%F %T %Z')"
      else echo "时钟:     chrony 未同步($v)，$(date '+%F %T %Z')"; bad=1; fi
    else echo "时钟:     chrony 无响应，$(date '+%F %T %Z')"; bad=1; fi
  elif v=$(timedatectl show -p NTPSynchronized --value 2>/dev/null) && [ -n "$v" ]; then
    if [ "$v" = yes ]; then echo "时钟:     已同步（未装 chrony），$(date '+%F %T %Z')"
    else echo "时钟:     未同步（未装 chrony），$(date '+%F %T %Z')"; bad=1; fi
  else echo "时钟:     查询失败（timedatectl 无响应），$(date '+%F %T %Z')"; bad=1; fi
  # 没有交换区只提示不判失败（可能是有意不建）；fstab 里登记了却没启用才算异常
  if v=$(swapon --noheadings --show=NAME,SIZE,USED 2>/dev/null); then
    if [ -n "$v" ]; then echo "交换区:   $(tr -s ' \n' ' ' <<<"$v")"
    else echo "交换区:   无（需要可执行 bash vps.sh swap）"; off+=" 交换区"; fi
    # fstab 里应自动启用的交换项（排除 noauto）逐个核对是否在用（另有交换区在用时也要查）
    local act d ents; act=$(awk '{print $1}' <<<"$v" | xargs -r -n1 readlink -f) || true   # 个别路径解析不了不中断检查
    if ents=$(awk '$1!~/^#/ && $3=="swap" && $4!~/(^|,)noauto(,|$)/{print $1}' /etc/fstab 2>/dev/null); then
      for f in $ents; do
        d=${f//\"/}   # fstab 允许 UUID="..." 带引号写法，findfs 不认引号
        if [[ $d == *=* ]] && ! d=$(findfs "$d" 2>/dev/null); then echo "交换区:   /etc/fstab 登记的 $f 找不到对应设备"; bad=1; continue; fi
        d=$(readlink -f "$d" 2>/dev/null) || d=""
        if [ -z "$d" ] || ! grep -qxF "$d" <<<"$act"; then echo "交换区:   /etc/fstab 登记的 $f 未启用"; bad=1; fi
      done
    else echo "交换区:   读取 /etc/fstab 失败"; bad=1; fi
  else echo "交换区:   查询失败"; bad=1; fi
  # 禁大陆：没启用只提示；开机服务启用了表却不在、或表在却没开机服务，都算异常
  local cu=0 ct=0; systemctl is-enabled -q vps-cnblock 2>/dev/null && cu=1; cnb_active && ct=1
  local fwd=""; [ $ct = 0 ] || fwd=$(nft list chain inet vps_cnblock forward 2>/dev/null) || fwd=""
  if [ $cu$ct = 11 ] && ! grep -q 'ct direction original' <<<"$fwd"; then echo "禁大陆:   已启用，但是旧版规则（不含 Docker 映射端口），重跑 bash vps.sh cnblock 更新"; bad=1
  elif [ $cu$ct = 11 ]; then echo "禁大陆:   已启用，$(sed -n '1s/.*：//p' "$CNB_NFT" 2>/dev/null)"
  elif [ $cu$ct = 00 ]; then echo "禁大陆:   未启用（需要可执行 bash vps.sh cnblock）"
  else echo "禁大陆:   状态不一致（开机服务 $([ $cu = 1 ] && echo 已 || echo 未)启用，规则 $([ $ct = 1 ] && echo 已 || echo 未)加载），重跑 bash vps.sh cnblock"; bad=1; fi
  # IPv4/IPv6 逐项读：全 1 已启用、全 0 未启用，其余（一开一关、读不到）算异常
  local k pv=""; for k in $(noping_keys); do pv+=$(sysctl -n "$k" 2>/dev/null || echo "?"); done
  case $pv in 1|11) echo "禁 ping:  已启用" ;; 0|00) echo "禁 ping:  未启用" ;;
    *) echo "禁 ping:  状态异常（$(noping_keys | paste -sd' ') = $pv），重跑 bash vps.sh noping"; bad=1 ;; esac
  echo "${C_B}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_0}"
  [ $bad = 0 ] || { echo "${C_R}✘ 有检查项未通过，见上方${C_0}"; return 1; }
  if [ -n "$off" ]; then echo "${C_Y}✔ 没有异常项；以下优化未启用（有意不装可忽略）：$off${C_0}"
  else echo "${C_G}✔ 全部检查通过${C_0}"; fi
}

case ${1:-} in
  reinstall) shift; do_reinstall "$@" ;;
  init) [ "${2:-}" = --disable-ipv6 ] && NOV6=1
        [ "${F2B_DIRECT:-0}" = 1 ] || { F2B=0; echo "提示：命令行 init 未加 F2B_DIRECT=1（确认 SSH 入口直连），本次不装防爆破"; }
        do_init; [ "${F2B_FAIL:-0}${CLOCK_FAIL:-0}${SWAP_FAIL:-0}${INIT_SKIP:+1}" = 000 ] || exit 1 ;;
  check) do_check ;;
  fail2ban) run_alone setup_fail2ban ;;
  clock) run_alone setup_clock ;;
  ipv6) do_ipv6 ;;
  swap) do_swap ;;
  cnblock) do_cnblock "${2:-}" ;;
  noping) do_noping "${2:-}" ;;
  "") menu ;;
  *) sed -n '2,15p' "$0"; exit 1 ;;
esac
