#!/usr/bin/env bash
#
# install-res-alert.sh — 一键安装 res-alert（内存 / 磁盘告警 → 飞书 Lark）
#
# 支持: Amazon Linux 2 / 2023、RHEL / CentOS / Rocky / Alma、Ubuntu / Debian
#
# 执行内容:
#   1. 识别系统与包管理器
#   2. 检查 cron 是否安装 / 运行，缺失则自动安装并启动（RHEL 系: cronie/crond，Debian 系: cron）
#   3. 检查依赖命令 curl / openssl / flock / lsblk / logger / ps / timeout / hostname，缺失自动安装
#   4. 安装 /usr/local/bin/res-alert.sh（内容内嵌在本脚本中，已存在且不同则先备份）
#   5. 写入 /etc/res-alert.conf（已存在则只更新下方变量，保留其他自定义项）
#   6. 写入 /etc/cron.d/res-alert，并清理 root 用户 crontab 中残留的 res-alert 条目
#   7. 自检: 语法检查、打印当前取值、发送飞书测试消息
#
# 用法:
#   修改下方变量后:  bash install-res-alert.sh
#   或用环境变量覆盖: LARK_WEBHOOK='https://...' LARK_SECRET='xxx' HOST_LABEL='db-future' bash install-res-alert.sh
#
# 可重复执行（幂等）。
#
set -euo pipefail

# ============================ 需要修改的变量 ============================
LARK_WEBHOOK="${LARK_WEBHOOK:-https://open.larksuite.com/open-apis/bot/v2/hook/xxxxxxxx}"
LARK_SECRET="${LARK_SECRET:-}"            # 机器人开启"签名校验"时填写，否则留空
HOST_LABEL="${HOST_LABEL:-$(hostname -s 2>/dev/null || uname -n | cut -d. -f1)}"   # 告警中的主机名，默认 hostname -s
# =======================================================================

# ------------------------------ 可选变量 ------------------------------
CRON_SCHEDULE="${CRON_SCHEDULE:-*/10 * * * *}"  # 巡检频率（默认每 10 分钟）
SEND_TEST="${SEND_TEST:-1}"                      # 安装完成后发送测试消息: 1=发送 0=不发
BIN_PATH="${BIN_PATH:-/usr/local/bin/res-alert.sh}"
CONF_PATH="${CONF_PATH:-/etc/res-alert.conf}"
CRON_FILE="${CRON_FILE:-/etc/cron.d/res-alert}"
# -----------------------------------------------------------------------

TS=$(date +%Y%m%d%H%M%S)
if [[ -t 1 ]]; then C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_0=$'\e[0m'; else C_G=; C_Y=; C_R=; C_0=; fi
info() { printf '%s[ OK ]%s %s\n'   "$C_G" "$C_0" "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf '%s[WARN]%s %s\n'   "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[FAIL]%s %s\n'   "$C_R" "$C_0" "$*" >&2; exit 1; }

# ------------------------------ 前置检查 ------------------------------
[[ $EUID -eq 0 ]] || die "请用 root 执行（sudo bash $0）"
if [[ -z $LARK_WEBHOOK || $LARK_WEBHOOK == *xxxxxxxx* ]]; then
  die "请先在脚本顶部填写 LARK_WEBHOOK（或用环境变量传入）"
fi
[[ $LARK_WEBHOOK =~ ^https:// ]] || die "LARK_WEBHOOK 应以 https:// 开头: $LARK_WEBHOOK"
[[ -n $HOST_LABEL ]] || die "HOST_LABEL 为空，且无法从 hostname 获取"

# ------------------------------ 1. 识别系统 ------------------------------
step "1/7 识别系统"
[[ -r /etc/os-release ]] || die "找不到 /etc/os-release，无法识别系统"
. /etc/os-release
OS_ID=${ID:-unknown}; OS_LIKE=${ID_LIKE:-}; OS_NAME=${PRETTY_NAME:-$OS_ID}

if [[ $OS_ID =~ ^(ubuntu|debian)$ || " $OS_LIKE " == *" debian "* || " $OS_LIKE " == *" ubuntu "* ]]; then
  FAMILY=debian; CRON_PKG=cron;   CRON_SVC=cron;  CRON_BIN=cron
elif [[ $OS_ID =~ ^(amzn|rhel|centos|rocky|almalinux|fedora|ol)$ || $OS_LIKE == *rhel* || $OS_LIKE == *fedora* || $OS_LIKE == *centos* ]]; then
  FAMILY=rhel;   CRON_PKG=cronie; CRON_SVC=crond; CRON_BIN=crond
else
  die "不支持的系统: $OS_NAME（ID=$OS_ID ID_LIKE=$OS_LIKE）"
fi

if   command -v dnf     >/dev/null 2>&1; then PKG=dnf
elif command -v yum     >/dev/null 2>&1; then PKG=yum
elif command -v apt-get >/dev/null 2>&1; then PKG=apt
else die "找不到 dnf / yum / apt-get"; fi
info "$OS_NAME  （系列: $FAMILY，包管理器: $PKG）"

APT_UPDATED=0
pkg_install() {
  [[ $# -gt 0 ]] || return 0
  echo "    安装: $*"
  case $PKG in
    apt)
      if (( ! APT_UPDATED )); then DEBIAN_FRONTEND=noninteractive apt-get update -qq; APT_UPDATED=1; fi
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null ;;
    dnf|yum)
      "$PKG" install -y -q "$@" ;;
  esac
}

has_systemd() { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

# ------------------------------ 2. cron ------------------------------
step "2/7 检查 cron"
if command -v "$CRON_BIN" >/dev/null 2>&1 && command -v crontab >/dev/null 2>&1; then
  info "cron 已安装（$(command -v "$CRON_BIN")）"
else
  warn "cron 未安装，开始安装 $CRON_PKG"
  pkg_install "$CRON_PKG" || die "安装 $CRON_PKG 失败（检查软件源 / 网络）"
  command -v "$CRON_BIN" >/dev/null 2>&1 || die "安装后仍找不到 $CRON_BIN"
  info "已安装 $CRON_PKG"
fi

if has_systemd; then
  # 开机自启（只 enable 不会立即启动：dnf/yum 装完 cronie 后常见 enabled 但 inactive）
  if systemctl is-enabled --quiet "$CRON_SVC" 2>/dev/null; then
    info "$CRON_SVC 已设置开机自启"
  else
    systemctl enable "$CRON_SVC" >/dev/null 2>&1 || die "systemctl enable $CRON_SVC 失败"
    info "已设置 $CRON_SVC 开机自启"
  fi
  # 立即启动
  if systemctl is-active --quiet "$CRON_SVC"; then
    info "$CRON_SVC 正在运行"
  else
    warn "$CRON_SVC 当前状态: $(systemctl is-active "$CRON_SVC" 2>/dev/null || true)，执行 systemctl start $CRON_SVC"
    systemctl start "$CRON_SVC" || true
    for _ in 1 2 3 4 5; do systemctl is-active --quiet "$CRON_SVC" && break; sleep 1; done
    if ! systemctl is-active --quiet "$CRON_SVC"; then
      journalctl -u "$CRON_SVC" -n 20 --no-pager 2>/dev/null || true
      die "$CRON_SVC 启动失败，见上方日志（systemctl status $CRON_SVC）"
    fi
    info "$CRON_SVC 已启动"
  fi
else
  warn "未检测到 systemd，尝试用 service 启动 $CRON_SVC"
  service "$CRON_SVC" start >/dev/null 2>&1 || pgrep -x "$CRON_BIN" >/dev/null || die "无法启动 $CRON_SVC"
  info "$CRON_SVC 正在运行"
fi

# ------------------------------ 3. 依赖 ------------------------------
step "3/7 检查依赖命令"
declare -A DEP_PKG
if [[ $FAMILY == rhel ]]; then
  DEP_PKG=([curl]=curl [openssl]=openssl [flock]=util-linux [lsblk]=util-linux [logger]=util-linux
           [ps]=procps-ng [timeout]=coreutils [hostname]=hostname [awk]=gawk [readlink]=coreutils)
else
  DEP_PKG=([curl]=curl [openssl]=openssl [flock]=util-linux [lsblk]=util-linux [logger]=bsdutils
           [ps]=procps [timeout]=coreutils [hostname]=hostname [awk]=gawk [readlink]=coreutils)
fi
missing_pkgs=()
for cmd in "${!DEP_PKG[@]}"; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    warn "缺少命令: $cmd"
    p=${DEP_PKG[$cmd]}
    [[ " ${missing_pkgs[*]-} " == *" $p "* ]] || missing_pkgs+=("$p")
  fi
done
if (( ${#missing_pkgs[@]} )); then
  pkg_install "${missing_pkgs[@]}" || die "依赖安装失败: ${missing_pkgs[*]}"
fi
for cmd in "${!DEP_PKG[@]}"; do command -v "$cmd" >/dev/null 2>&1 || die "仍缺少命令: $cmd"; done
info "依赖齐全"

# ------------------------------ 4. 安装主脚本 ------------------------------
step "4/7 安装 $BIN_PATH"
TMP_BIN=$(mktemp)
trap 'rm -f "$TMP_BIN"' EXIT
cat > "$TMP_BIN" <<'RES_ALERT_EOF'
#!/usr/bin/env bash
#
# res-alert.sh — 内存 / 磁盘（空间 + inode）巡检，告警推送到飞书（Lark）自定义机器人
#
# 用法:
#   res-alert.sh              正常巡检（crontab 调用）
#   res-alert.sh --status     打印所有检查项当前取值，不发送
#   res-alert.sh --dry-run    打印将要发送的消息 JSON，不发送、不更新状态
#   res-alert.sh --test       发送一条测试消息，验证 webhook / 签名
#
# 配置文件: /etc/res-alert.conf（可用环境变量 RES_ALERT_CONF 指定其他路径）
#
# 告警策略:
#   - 状态变化（OK→WARN→CRIT、升级/降级）立即发送
#   - 持续告警每 REPEAT_INTERVAL 秒重复提醒一次
#   - 恢复到 OK 时发送一次恢复通知
#   - 多个告警项合并为一条卡片消息；发送成功后才更新状态，失败下次重试
#
set -uo pipefail
export LC_ALL=C

CONF_FILE="${RES_ALERT_CONF:-/etc/res-alert.conf}"

# ---------------- 默认配置（在配置文件中覆盖） ----------------
LARK_WEBHOOK=""
LARK_SECRET=""                  # 机器人开启"签名校验"时填写，否则留空
MEM_WARN=85                     # 内存使用率 %（按 MemAvailable 计算，不含可回收缓存）
MEM_CRIT=95
DISK_WARN=85                    # 磁盘空间使用率 %
DISK_CRIT=95
INODE_WARN=85                   # inode 使用率 %
INODE_CRIT=95
MOUNT_OVERRIDE=""               # 单挂载点空间阈值，空格分隔: "/backup=90:97 /data/mongodb/funds=80:90"
EXCLUDE_MOUNTS='^/boot(/|$)'    # 不检查的挂载点（bash 正则），留空表示全部检查
REPEAT_INTERVAL=3600            # 持续告警重复提醒间隔（秒）
TOP_PROCS=5                     # 内存告警时附带的高内存进程数
HOST_LABEL=""                   # 告警中显示的主机名，留空用 hostname -s
ALERT_TZ="Asia/Singapore"
STATE_DIR="/var/lib/res-alert"

[[ -r "$CONF_FILE" ]] && . "$CONF_FILE"

MODE=run
case "${1:-}" in
  ""|--run)  ;;
  --status)  MODE=status ;;
  --dry-run) MODE=dry ;;
  --test)    MODE=test ;;
  -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

# ---------------- 工具函数 ----------------
log() {
  logger -t res-alert -- "$*" 2>/dev/null || true
  [[ -t 2 || $MODE != run ]] && echo "[res-alert] $*" >&2
  return 0
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; s=${s//$'\r'/}
  printf '%s' "$s"
}

# KiB -> 人类可读
kb_h() {
  awk -v k="$1" 'BEGIN{
    split("K M G T P", u, " "); i = 1
    while (k >= 1024 && i < 5) { k /= 1024; i++ }
    if (k >= 100 || i == 1) printf "%.0f%s", k, u[i]; else printf "%.1f%s", k, u[i]
  }'
}

level_of() {   # value warn crit
  if   (( $1 >= $3 )); then echo CRIT
  elif (( $1 >= $2 )); then echo WARN
  else echo OK; fi
}

thresholds_for() {   # mount -> "warn crit"
  local m=$1 w=$DISK_WARN c=$DISK_CRIT tok
  for tok in $MOUNT_OVERRIDE; do
    if [[ ${tok%%=*} == "$m" ]]; then
      local t=${tok#*=}; w=${t%%:*}; c=${t#*:}
    fi
  done
  echo "$w $c"
}

# /dev/xxx -> "<磁盘名> <EBS 卷 ID>"（从 NVMe 序列号解析，Nitro 实例上 SERIAL = vol0abc...）
vol_of() {
  local real name pk disk serial
  real=$(readlink -f "$1"); name=${real#/dev/}
  pk=$(lsblk -no PKNAME "$real" 2>/dev/null | awk 'NF{print; exit}')
  disk=${pk:-$name}
  serial=$(lsblk -dno SERIAL "/dev/$disk" 2>/dev/null | awk 'NF{print $1; exit}')
  [[ $serial =~ ^vol-?([0-9a-f]+)$ ]] && serial="vol-${BASH_REMATCH[1]}"
  echo "$disk ${serial:--}"
}

instance_id() {   # EC2 instance-id（IMDSv2），成功后缓存
  local f="$STATE_DIR/.instance-id" tok id
  [[ -s $f ]] && { cat "$f"; return; }
  tok=$(curl -s -m 1 -X PUT http://169.254.169.254/latest/api/token \
        -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null)
  local hdr=(); [[ -n $tok ]] && hdr=(-H "X-aws-ec2-metadata-token: $tok")
  id=$(curl -s -m 1 "${hdr[@]}" http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null)
  if [[ $id =~ ^i-[0-9a-f]+$ ]]; then
    [[ -w $STATE_DIR ]] && echo "$id" > "$f"
    echo "$id"
  else
    echo "-"
  fi
}

# ---------------- 状态与告警判定 ----------------
FIRE_LINES=(); RECOVER_LINES=(); STATE_UPDATES=()
MAX_LEVEL=OK
NOW=$(date +%s)

state_file() { local k=${1//\//_}; echo "$STATE_DIR/${k// /_}.state"; }

evaluate() {   # key level line
  local key=$1 lvl=$2 line=$3 f prev=OK last=0 icon tag=""
  f=$(state_file "$key")
  [[ -r $f ]] && read -r prev last < "$f"
  prev=${prev:-OK}; last=${last:-0}

  if [[ $MODE == status ]]; then
    printf '%-5s %s\n' "$lvl" "${line//\*\*/}"; return
  fi

  if [[ $lvl != OK ]]; then
    if [[ $lvl != "$prev" ]] || (( NOW - last >= REPEAT_INTERVAL )); then
      case "$prev>$lvl" in
        "$lvl>$lvl") tag="（持续）" ;;
        "WARN>CRIT") tag="（升级）" ;;
        "CRIT>WARN") tag="（降级）" ;;
      esac
      [[ $lvl == CRIT ]] && icon="🔴" || icon="🟠"
      FIRE_LINES+=("$icon $line$tag")
      STATE_UPDATES+=("$f|$lvl $NOW")
      if [[ $lvl == CRIT ]] || [[ $MAX_LEVEL == OK ]]; then MAX_LEVEL=$lvl; fi
    fi
  elif [[ $prev != OK ]]; then
    RECOVER_LINES+=("✅ $line")
    STATE_UPDATES+=("$f|OK $NOW")
  fi
}

# ---------------- 检查项 ----------------
check_mem() {
  local total avail used pct lvl line top
  read -r total avail < <(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{print t+0, a+0}' /proc/meminfo)
  (( total > 0 )) || return 0
  used=$(( total - avail ))
  pct=$(( (used * 100 + total - 1) / total ))
  lvl=$(level_of "$pct" "$MEM_WARN" "$MEM_CRIT")
  line="**内存** 使用 ${pct}%（已用 $(kb_h "$used") / 共 $(kb_h "$total")，可用 $(kb_h "$avail")）"
  if [[ $lvl != OK && $MODE != status ]]; then
    top=$(ps -eo rss=,pid=,comm= --sort=-rss 2>/dev/null | head -n "$TOP_PROCS" | awk '{
      k = $1; split("K M G T", u, " "); i = 1
      while (k >= 1024 && i < 4) { k /= 1024; i++ }
      printf "　· %s (pid %s) %.1f%s\n", $3, $2, k, u[i] }')
    [[ -n $top ]] && line+=$'\n'"${top%$'\n'}"
  fi
  evaluate "mem" "$lvl" "$line"
}

check_disk() {
  local src fstype total used avail pc mnt pct w c lvl disk vol line ip ilvl iline
  local -A ipct=() seen=()

  while read -r src fstype _ _ _ pc mnt; do
    ipct[$mnt]=${pc%\%}
  done < <(timeout 30 df -lPTi 2>/dev/null | awk 'NR>1 && $1 ~ /^\/dev\//')

  while read -r src fstype total used avail pc mnt; do
    [[ -n $EXCLUDE_MOUNTS && $mnt =~ $EXCLUDE_MOUNTS ]] && continue
    [[ -n ${seen[$src]:-} ]] && continue      # 同一设备多次挂载（bind）只算一次
    seen[$src]=1

    pct=${pc%\%}
    [[ $pct =~ ^[0-9]+$ ]] || continue
    read -r w c < <(thresholds_for "$mnt")
    lvl=$(level_of "$pct" "$w" "$c")
    read -r disk vol < <(vol_of "$src")

    line="**${mnt}** 空间 ${pct}%（已用 $(kb_h "$used") / $(kb_h "$total")，剩 $(kb_h "$avail")）　\`${disk}\` · \`${vol}\`"
    evaluate "disk:$mnt" "$lvl" "$line"

    ip=${ipct[$mnt]:-}
    if [[ $ip =~ ^[0-9]+$ ]]; then
      ilvl=$(level_of "$ip" "$INODE_WARN" "$INODE_CRIT")
      iline="**${mnt}** inode ${ip}%　\`${disk}\` · \`${vol}\`"
      [[ $fstype == xfs && $ilvl != OK ]] && iline+="（XFS 的 inode 随空间动态分配，先看空间）"
      evaluate "inode:$mnt" "$ilvl" "$iline"
    fi
  done < <(timeout 30 df -lPTk 2>/dev/null | awk 'NR>1 && $1 ~ /^\/dev\//')
}

# ---------------- 飞书发送 ----------------
md_div() { printf '{"tag":"div","text":{"tag":"lark_md","content":"%s"}}' "$(json_escape "$1")"; }

build_payload() {   # template title
  local tmpl=$1 title=$2 elements sign_part="" ts sign info
  info="**主机**：${HOST}（${HOST_IP:--}）　\`${IID}\`"$'\n'"**时间**：$(TZ="$ALERT_TZ" date -d "@$NOW" '+%F %T %z')"
  elements=$(md_div "$info")
  if (( ${#FIRE_LINES[@]} )); then
    elements+=',{"tag":"hr"},'$(md_div "$(printf '%s\n' "${FIRE_LINES[@]}")")
  fi
  if (( ${#RECOVER_LINES[@]} )); then
    elements+=',{"tag":"hr"},'$(md_div "**已恢复**"$'\n'"$(printf '%s\n' "${RECOVER_LINES[@]}")")
  fi
  if [[ -n $LARK_SECRET ]]; then
    ts=$(date +%s)
    sign=$(printf '' | openssl dgst -sha256 -hmac "${ts}"$'\n'"${LARK_SECRET}" -binary | base64)
    sign_part="\"timestamp\":\"$ts\",\"sign\":\"$sign\","
  fi
  printf '{%s"msg_type":"interactive","card":{"config":{"wide_screen_mode":true},"header":{"template":"%s","title":{"tag":"plain_text","content":"%s"}},"elements":[%s]}}' \
    "$sign_part" "$tmpl" "$(json_escape "$title")" "$elements"
}

send_lark() {
  local resp
  [[ -n $LARK_WEBHOOK ]] || { log "LARK_WEBHOOK 未配置（$CONF_FILE）"; return 1; }
  resp=$(curl -sS -m 10 --retry 2 --retry-delay 2 \
         -H 'Content-Type: application/json' --data-binary "$1" "$LARK_WEBHOOK" 2>&1)
  if [[ $resp == *'"code":0'* ]]; then return 0; fi
  log "飞书发送失败: $resp"
  return 1
}

# ---------------- 主流程 ----------------
if [[ $MODE != status ]]; then
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
  exec 9>"$STATE_DIR/.lock"
  flock -n 9 || { log "上一次巡检仍在运行，跳过"; exit 0; }
fi

HOST=${HOST_LABEL:-$(hostname -s)}
HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
IID=$(instance_id)

if [[ $MODE == test ]]; then
  FIRE_LINES=("🧪 测试消息：webhook 与签名配置正常" "阈值 内存 ${MEM_WARN}/${MEM_CRIT}%　磁盘 ${DISK_WARN}/${DISK_CRIT}%　inode ${INODE_WARN}/${INODE_CRIT}%")
  send_lark "$(build_payload blue "🧪 [TEST] ${HOST} 资源告警测试")" && log "测试消息已发送" || exit 1
  exit 0
fi

check_mem
check_disk

[[ $MODE == status ]] && exit 0
(( ${#FIRE_LINES[@]} + ${#RECOVER_LINES[@]} )) || exit 0

case $MAX_LEVEL in
  CRIT) payload=$(build_payload red    "🔴 [CRIT] ${HOST} 资源告警") ;;
  WARN) payload=$(build_payload orange "🟠 [WARN] ${HOST} 资源告警") ;;
  *)    payload=$(build_payload green  "✅ [恢复] ${HOST} 资源告警已恢复") ;;
esac

if [[ $MODE == dry ]]; then
  echo "$payload"
  exit 0
fi

if send_lark "$payload"; then
  for u in "${STATE_UPDATES[@]}"; do echo "${u#*|}" > "${u%%|*}"; done
  log "已发送: 告警 ${#FIRE_LINES[@]} 项, 恢复 ${#RECOVER_LINES[@]} 项"
else
  exit 1
fi
RES_ALERT_EOF
bash -n "$TMP_BIN" || die "内嵌脚本语法检查失败"
mkdir -p "$(dirname "$BIN_PATH")"
if [[ -f $BIN_PATH ]] && cmp -s "$TMP_BIN" "$BIN_PATH"; then
  info "已是最新版本，跳过"
else
  [[ -f $BIN_PATH ]] && cp -a "$BIN_PATH" "$BIN_PATH.bak.$TS" && info "旧版本已备份: $BIN_PATH.bak.$TS"
  install -m 755 -o root -g root "$TMP_BIN" "$BIN_PATH"
  info "已安装"
fi

# ------------------------------ 5. 配置文件 ------------------------------
step "5/7 写入 $CONF_PATH"
mkdir -p "$(dirname "$CONF_PATH")"
TMP_CONF=$(mktemp)
trap 'rm -f "$TMP_BIN" "$TMP_CONF"' EXIT
if [[ -f $CONF_PATH ]]; then
  cp -a "$CONF_PATH" "$CONF_PATH.bak.$TS"
  grep -vE '^(LARK_WEBHOOK|LARK_SECRET|HOST_LABEL)=' "$CONF_PATH" > "$TMP_CONF" || true
  info "已存在，保留其他自定义项（备份: $CONF_PATH.bak.$TS）"
else
  cat > "$TMP_CONF" <<'CONF_EOF'
# /etc/res-alert.conf — 由 install-res-alert.sh 生成，可手动修改
MEM_WARN=85
MEM_CRIT=95
DISK_WARN=85
DISK_CRIT=95
INODE_WARN=85
INODE_CRIT=95

# 单个挂载点空间阈值（warn:crit），空格分隔，例如:
# MOUNT_OVERRIDE="/data/mongodb/funds=80:90 /backup=90:97"
MOUNT_OVERRIDE=""

EXCLUDE_MOUNTS='^/boot(/|$)'
REPEAT_INTERVAL=3600
TOP_PROCS=5
ALERT_TZ="Asia/Singapore"
CONF_EOF
fi
{
  echo
  echo "# ---- 由 install-res-alert.sh 写入 ($TS) ----"
  printf 'LARK_WEBHOOK=%q\n' "$LARK_WEBHOOK"
  printf 'LARK_SECRET=%q\n'  "$LARK_SECRET"
  printf 'HOST_LABEL=%q\n'   "$HOST_LABEL"
} >> "$TMP_CONF"
install -m 600 -o root -g root "$TMP_CONF" "$CONF_PATH"
bash -n "$CONF_PATH" || die "配置文件语法错误: $CONF_PATH"
info "LARK_WEBHOOK / LARK_SECRET / HOST_LABEL=$HOST_LABEL 已写入（权限 600）"

# ------------------------------ 6. 定时任务 ------------------------------
step "6/7 写入 $CRON_FILE"
mkdir -p "$(dirname "$CRON_FILE")"
{
  echo "# 由 install-res-alert.sh 生成 ($TS)"
  echo "SHELL=/bin/bash"
  echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  printf '%s root RES_ALERT_CONF=%s %s >/dev/null 2>&1\n' "$CRON_SCHEDULE" "$CONF_PATH" "$BIN_PATH"
} > "$CRON_FILE"
chmod 644 "$CRON_FILE"; chown root:root "$CRON_FILE"
info "巡检频率: $CRON_SCHEDULE"

# 清理 root 用户 crontab 中的 res-alert 条目（统一由 cron.d 管理，避免误写 user 字段导致执行失败）
ROOT_CRON=$(crontab -l -u root 2>/dev/null || true)
if grep -q 'res-alert\.sh' <<<"$ROOT_CRON"; then
  printf '%s\n' "$ROOT_CRON" > "/root/crontab.root.bak.$TS"
  { grep -v 'res-alert\.sh' <<<"$ROOT_CRON" || true; } | crontab -u root -
  info "已移除 root crontab 中的 res-alert 条目，其他条目保留（备份: /root/crontab.root.bak.$TS）"
fi

# ------------------------------ 7. 自检 ------------------------------
step "7/7 自检"
export RES_ALERT_CONF="$CONF_PATH"
"$BIN_PATH" --status || warn "--status 执行异常"
if [[ $SEND_TEST == 1 ]]; then
  if "$BIN_PATH" --test; then info "飞书测试消息已发送，请在群里确认"
  else warn "测试消息发送失败：检查 LARK_WEBHOOK / LARK_SECRET、出网（open.larksuite.com:443）"; fi
fi

cat <<EOF

安装完成
  主脚本:   $BIN_PATH
  配置:     $CONF_PATH
  定时任务: $CRON_FILE  ($CRON_SCHEDULE)
  状态目录: /var/lib/res-alert

常用命令
  $BIN_PATH --status     # 查看当前取值
  $BIN_PATH --dry-run    # 预览将发送的告警
  $BIN_PATH --test       # 发送测试消息
  ls -l /var/lib/res-alert/.lock   # 修改时间应在巡检间隔内，说明 cron 在跑
EOF
