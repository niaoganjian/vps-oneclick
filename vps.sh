#!/usr/bin/env bash
# 一键：重装 Debian 13 → 更新系统 → XanMod 内核(自动选 v1/v2/v3) → BBR+fq → 禁用 IPv6
#
# 用法：
#   bash vps.sh                                    # 交互菜单（逐项选择、手动输入密码/端口）
#   bash vps.sh reinstall [reinstall.sh 的参数…]   # 第一步：重装（清空整盘！）
#       例：bash vps.sh reinstall --password 'xxx' --ssh-port 22
#   bash vps.sh init                               # 第二步：重装后登录新系统执行
#   bash vps.sh check                              # 重启后核对结果
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "请用 root 运行"; exit 1; }

log() { echo -e "\033[32m==> $*\033[0m"; }

do_reinstall() {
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
  [[ " $* " == *" --username "* ]] || set -- --username root "$@"
  bash reinstall.sh debian 13 "$@"
  # 走到这里重装启动项已写好：此后被中断必须撤销，否则下次随便一重启就清盘
  trap 'echo "已中断，撤销重装启动项"; bash /root/reinstall.sh reset; exit 1' INT TERM
  # 新系统是精简版，curl 和 wget 都没有，要先 apt 装 curl
  log "立即重启开始重装；装好后先 apt-get update && apt-get install -y curl，再下载本脚本执行：bash vps.sh"
  reboot || { echo "reboot 失败，撤销重装启动项"; bash /root/reinstall.sh reset; exit 1; }
}

# Secure Boot 开着时 XanMod（未签名）会被拒绝引导 → 开不了机
secure_boot_on() {
  local v; v=$(ls /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null | head -1)
  [ -n "$v" ] && [ "$(od -An -t u1 -j4 -N1 "$v" | tr -d ' ')" = 1 ]
}

# 按 /proc/cpuinfo 判断 x86-64 psABI 等级（与 xanmod 官方 check_x86-64_psabi.sh 同一套标志）
cpu_level() {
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
  if secure_boot_on; then
    log "检测到 Secure Boot 已开启，XanMod 未签名会导致无法引导，跳过，保留 Debian 内核"
    return
  fi
  local lv pkg; lv=$(cpu_level)
  case $lv in
    3) pkg=linux-xanmod-x64v3 ;;
    2) pkg=linux-xanmod-x64v2 ;;
    *) pkg=linux-xanmod-lts-x64v1 ;;  # 主线不提供 v1，只能用 LTS
  esac
  log "CPU psABI = x86-64-v$lv，安装 $pkg"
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
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
}

disable_ipv6() {
  # 没有 IPv4 出口、或当前 SSH 是经 IPv6 连进来的：禁用会把自己锁在外面，跳过
  local cli=${SSH_CONNECTION%% *}
  if ! ip -4 route show default 2>/dev/null | grep -q .; then
    log "没有 IPv4 默认路由，禁用 IPv6 会失联，跳过"; return
  fi
  if [[ $cli == *:* && $cli != ::ffff:* ]]; then
    log "当前 SSH 经 IPv6($cli) 连入，禁用会立即断开，跳过；请改用 IPv4 登录后再执行"; return
  fi
  log "禁用 IPv6"
  cat > /etc/sysctl.d/99-disable-ipv6.conf <<'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
  # ifupdown 里残留的 inet6 段在禁用后会让 networking 启动报错，注释掉整段（含 interfaces.d）
  # 备份放 /root：放进 interfaces.d 会被 source 进去
  local f bak; bak=/root/interfaces-bak-$(date +%Y%m%d%H%M%S)
  for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
    [ -f "$f" ] && grep -qE '^\s*iface\s+\S+\s+inet6' "$f" || continue
    mkdir -p "$bak" && cp -a "$f" "$bak/"
    # 段落结束于下一条顶层指令（但另一个 inet6 iface 仍属要注释的部分）；source 行路径含 inet6 也照常保留
    awk '/^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6([[:space:]]|$)/{c=1; print "#" $0; next}
         c && /^[[:space:]]*(iface|auto|allow-|source|mapping|no-auto-down|no-scripts)/{c=0}
         { print (c ? "#" : "") $0 }' "$f" > "$f.new"
    mv "$f.new" "$f"
    log "已注释 $f 里的 inet6 段（备份在 $bak）"
  done
}

# 各项开关默认全开；菜单里可逐项关掉
UPG=1 TOOLS=1 KERNEL=1 BBR=1 NOV6=1

do_init() {
  export DEBIAN_FRONTEND=noninteractive
  local o=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  apt-get update
  if [ $UPG = 1 ]; then log "更新系统"; apt-get "${o[@]}" full-upgrade -y; fi
  if [ $TOOLS = 1 ]; then
    log "安装常用工具"
    apt-get "${o[@]}" install -y curl vim htop unzip jq dnsutils iperf3 mtr-tiny
  fi
  [ $KERNEL = 1 ] && install_kernel
  [ $BBR = 1 ] && enable_bbr
  [ $NOV6 = 1 ] && disable_ipv6
  sysctl --system >/dev/null
  apt-get autoremove -y
  log "完成。重启后执行 bash vps.sh check 核对"
}

# ---------- 交互菜单 ----------
# 从 /dev/tty 读（脚本被管道执行时 stdin 不是键盘）；读失败（无终端/Ctrl+D）一律中止，绝不当成默认值继续
die_input() { echo; echo "读取输入失败（无终端或 Ctrl+D），已取消，未做任何改动"; exit 1; }
# ask 变量名 提示 默认值
ask() { local __a; read -rp "$2 [$3]: " __a </dev/tty || die_input; printf -v "$1" '%s' "${__a:-$3}"; }
yn() { local __r; ask __r "$1 (y/n)" "${2:-y}"; [[ $__r =~ ^[Yy] ]]; }

menu_reinstall() {
  local args=() p1 p2 key="" port mode tf fp confirm
  ask mode "新系统登录方式：1=密码 2=SSH公钥" 1
  case $mode in
    2) ask key "粘贴公钥（ssh-ed25519 ...）" ""
       # 公钥会成为唯一凭据（密码登录被关），粘贴不全就永远登不上：必须能被 ssh-keygen 解析
       command -v ssh-keygen >/dev/null || { echo "本机没有 ssh-keygen，无法校验公钥，已取消"; exit 1; }
       tf=$(mktemp); printf '%s\n' "$key" > "$tf"
       fp=$(ssh-keygen -lf "$tf" 2>/dev/null) || { rm -f "$tf"; echo "公钥无效（不完整或格式错），已取消"; exit 1; }
       rm -f "$tf"
       echo "公钥指纹：$fp"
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
  echo "⚠ 将清空整块硬盘重装 Debian 13；用户 root，登录方式：$([ -n "$key" ] && echo 公钥 || echo 密码)，SSH 端口：$port"
  ask confirm "确认请输入 yes" no
  [ "$confirm" = yes ] || { echo "已取消"; exit 0; }
  NO_COUNTDOWN=1 do_reinstall "${args[@]}"
}

menu_init() {
  yn "更新系统 (full-upgrade)" || UPG=0
  yn "安装常用工具 (curl vim htop unzip jq dig iperf3 mtr)" || TOOLS=0
  yn "安装 XanMod 内核 (自动识别 v1/v2/v3)" || KERNEL=0
  yn "开启 BBR + fq" || BBR=0
  yn "禁用 IPv6" || NOV6=0
  do_init
  if yn "现在重启" y; then reboot; fi
}

menu() {
  echo "1) 重装 Debian 13（清盘）"
  echo "2) 初始化：更新/工具/内核/BBR/禁用IPv6（重装后执行）"
  echo "3) 检查结果"
  echo "0) 退出"
  local c; ask c "请选择" 2
  case $c in
    1) menu_reinstall ;;
    2) menu_init ;;
    3) do_check ;;
    *) exit 0 ;;
  esac
}

do_check() {
  echo "内核:     $(uname -r)"
  echo "拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control)"
  echo "队列:     $(sysctl -n net.core.default_qdisc)"
  local v6 a
  if [ ! -d /proc/sys/net/ipv6 ]; then v6=内核已无IPv6
  else v6=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) || v6=查询失败; fi
  echo "IPv6禁用: $v6"
  if a=$(ip -6 addr show scope global 2>/dev/null); then
    echo "IPv6地址: $(grep -c inet6 <<<"$a" || true) 个"
  else echo "IPv6地址: 查询失败"; fi
}

case ${1:-} in
  reinstall) shift; do_reinstall "$@" ;;
  init) do_init ;;
  check) do_check ;;
  "") menu ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
