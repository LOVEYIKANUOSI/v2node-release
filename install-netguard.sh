#!/bin/bash
#
# netguard 一键安装 / 升级 / 卸载
#
#   bash <(curl -Ls https://raw.githubusercontent.com/LOVEYIKANUOSI/v2node-release/main/install-netguard.sh)
#
# netguard 是「网络失效自动关机哨兵」：每分钟探测一次本机网络，命中任一判据即关机，
# 用于云厂商（Lightsail 等）掐掉流量后实例空跑、继续计费的情况。
#
#   判据 A  出站断连      —— 本机彻底出不了网
#   判据 B  入站业务塌零  —— 出站正常、SSH 也通，但业务端口入站被摘掉，
#                            外面一个客户都连不进来（入站字节速率塌到接近 0）
#
# 常用参数：
#   --outbound-threshold N     判据A：连续多少次出站全失败触发（默认 15）
#   --inbound-threshold N      判据B：连续多少次无入站业务流量触发（默认 15）
#   --rx-min-bytes-per-min N   判据B 阈值，字节/分钟（默认 1048576 = 1 MiB/分钟）
#   --action MODE              触发动作：poweroff | stop-service | none（默认 poweroff）
#   --stop-service NAME        --action stop-service 时停哪个服务（默认 v2node）
#   --purge-v2node yes|no      动作前删除 v2node 数据（默认 yes，不可逆）
#   --purge-paths "P1 P2"      要删除的路径（默认 /etc/v2node）
#   --dry-run                  演习模式：只记日志不真关机
#   --force-config             用默认配置覆盖已有配置（否则保留并只补新键）
#   --uninstall                卸载（保留配置与日志）
#   -h, --help                 显示帮助
#
set -eu

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; PLAIN='\033[0m'

GITHUB_REPO="${NETGUARD_GITHUB_REPO:-LOVEYIKANUOSI/v2node-release}"
GITHUB_BRANCH="${NETGUARD_GITHUB_BRANCH:-main}"
RAW_BASE_URL="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_BRANCH}"
SRC_DIR="script/netguard"

SCRIPT_PATH="/usr/local/sbin/netguard.sh"
CONF_PATH="/etc/default/netguard"
SVC_PATH="/etc/systemd/system/netguard.service"
TIMER_PATH="/etc/systemd/system/netguard.timer"

OUTBOUND_THRESHOLD=""
INBOUND_THRESHOLD=""
RX_MIN=""
ACTION_ARG=""
STOP_SERVICE_ARG=""
PURGE_ARG=""
PURGE_PATHS_ARG=""
DRY_RUN_ARG=""
FORCE_CONFIG=0
UNINSTALL=0

usage() {
  cat <<'USAGE'
netguard 一键安装 / 升级 / 卸载

用法：
  bash <(curl -Ls https://raw.githubusercontent.com/LOVEYIKANUOSI/v2node-release/main/install-netguard.sh) [选项]
  ./install-netguard.sh [选项]

选项：
  --outbound-threshold N     判据A：连续多少次出站全失败触发（默认 15）
  --inbound-threshold N      判据B：连续多少次无入站业务流量触发（默认 15）
  --rx-min-bytes-per-min N   判据B 阈值，字节/分钟（默认 1048576 = 1 MiB/分钟）
  --action MODE              触发动作：poweroff | stop-service | none（默认 poweroff）
  --stop-service NAME        --action stop-service 时停哪个服务（默认 v2node）
  --purge-v2node yes|no      动作前删除 v2node 数据（默认 yes，不可逆）
  --purge-paths "P1 P2"      要删除的路径（默认 /etc/v2node）
  --dry-run                  演习模式：只记日志不真关机
  --force-config             用默认配置覆盖已有配置（否则保留并只补新键）
  --uninstall                卸载（保留配置与日志）
  -h, --help                 显示本帮助

例：
  # 默认安装：两条判据各 15 分钟，触发即关机，并删除 /etc/v2node
  bash <(curl -Ls .../install-netguard.sh)

  # 只看不管：先演习，确认日志正常再关掉 dry-run
  bash <(curl -Ls .../install-netguard.sh) --dry-run

  # 入站静默 30 分钟才动手，且不删数据
  bash <(curl -Ls .../install-netguard.sh) --inbound-threshold 30 --purge-v2node no
USAGE
}

log()  { echo -e "${GREEN}[netguard]${PLAIN} $*"; }
warn() { echo -e "${YELLOW}[netguard]${PLAIN} $*"; }
die()  { echo -e "${RED}[netguard] 错误：${PLAIN} $*" >&2; exit 1; }

########################################
# 参数解析
########################################
while [[ $# -gt 0 ]]; do
  case "$1" in
    --outbound-threshold)  OUTBOUND_THRESHOLD="$2"; shift 2 ;;
    --inbound-threshold)   INBOUND_THRESHOLD="$2"; shift 2 ;;
    --rx-min-bytes-per-min) RX_MIN="$2"; shift 2 ;;
    --action)              ACTION_ARG="$2"; shift 2 ;;
    --stop-service)        STOP_SERVICE_ARG="$2"; shift 2 ;;
    --purge-v2node)        PURGE_ARG="$2"; shift 2 ;;
    --purge-paths)         PURGE_PATHS_ARG="$2"; shift 2 ;;
    --dry-run)             DRY_RUN_ARG="yes"; shift ;;
    --force-config)        FORCE_CONFIG=1; shift ;;
    --uninstall)           UNINSTALL=1; shift ;;
    -h|--help)             usage; exit 0 ;;
    *) die "未知参数：$1（用 --help 查看用法）" ;;
  esac
done

########################################
# 前置检查
########################################
[[ $EUID -ne 0 ]] && die "必须用 root 运行（sudo -i 后再执行）"

if ! command -v systemctl >/dev/null 2>&1; then
  die "本机没有 systemd，netguard 依赖 systemd timer，无法安装"
fi

########################################
# 卸载
########################################
if [[ $UNINSTALL -eq 1 ]]; then
  log "卸载 netguard ..."
  systemctl disable --now netguard.timer 2>/dev/null || true
  rm -f "$SVC_PATH" "$TIMER_PATH" "$SCRIPT_PATH"
  rm -rf /run/netguard
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed netguard.service 2>/dev/null || true
  log "已卸载。配置 $CONF_PATH 与日志 /var/log/netguard.log 已保留，"
  log "如需彻底清除：rm -f $CONF_PATH /var/log/netguard.log && rm -rf /var/lib/netguard"
  exit 0
fi

########################################
# 下载
########################################
TMP_DIR="$(mktemp -d /tmp/netguard.XXXXXX)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

download() {
  local rel="$1" out="$2" url="${RAW_BASE_URL}/${rel}" rc=0
  # 带时间戳绕过 raw CDN 缓存
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 15 --max-time 120 "${url}?t=$(date +%s)" -o "${out}.tmp" || rc=$?
  elif command -v wget >/dev/null 2>&1; then
    wget -q --timeout=15 -O "${out}.tmp" "${url}?t=$(date +%s)" || rc=$?
  else
    die "需要 curl 或 wget 才能下载"
  fi
  [[ $rc -eq 0 ]] || die "下载失败（HTTP 错误）：${url}"
  [[ -s "${out}.tmp" ]] || die "下载内容为空：${url}"
  mv -f "${out}.tmp" "$out"
  # 防御 CRLF：Windows 侧提交若带了 \r，脚本在 Linux 上会直接报语法错
  sed -i 's/\r$//' "$out"
  log "已下载 $rel"
}

log "从 ${GITHUB_REPO}@${GITHUB_BRANCH} 下载 ..."
download "${SRC_DIR}/netguard.sh"      "$TMP_DIR/netguard.sh"
download "${SRC_DIR}/netguard.service" "$TMP_DIR/netguard.service"
download "${SRC_DIR}/netguard.timer"   "$TMP_DIR/netguard.timer"
download "${SRC_DIR}/netguard.default" "$TMP_DIR/netguard.default"
# 说明文档是可选文件，下载失败不影响安装
( download "${SRC_DIR}/README.md" "$TMP_DIR/README.md" ) 2>/dev/null \
  || warn "说明文档下载失败，跳过（不影响安装）"

bash -n "$TMP_DIR/netguard.sh" || die "下载的主脚本语法检查未通过"

########################################
# 安装文件
########################################
unlock() {
  local f="$1"
  if command -v lsattr >/dev/null 2>&1 && lsattr "$f" 2>/dev/null | grep -q 'i'; then
    chattr -i "$f" 2>/dev/null || true
  fi
}
command -v lsattr >/dev/null 2>&1 && lsattr -d /etc/systemd/system 2>/dev/null | grep -q 'i' \
  && chattr -i /etc/systemd/system 2>/dev/null || true

install -m 0755 -o root -g root "$TMP_DIR/netguard.sh"      "$SCRIPT_PATH"
install -m 0644 -o root -g root "$TMP_DIR/netguard.service" "$SVC_PATH"
install -m 0644 -o root -g root "$TMP_DIR/netguard.timer"   "$TIMER_PATH"
log "已安装 $SCRIPT_PATH / $SVC_PATH / $TIMER_PATH"

if [[ -s "$TMP_DIR/README.md" ]]; then
  install -m 0644 -o root -g root "$TMP_DIR/README.md" /root/netguard-README.md
  log "已安装说明文档 /root/netguard-README.md"
fi

########################################
# 配置：首次装默认；已存在则保留现值并只补新增的键
########################################
if [[ "$FORCE_CONFIG" -eq 1 ]] || [[ ! -f "$CONF_PATH" ]]; then
  [[ -f "$CONF_PATH" ]] && cp -f "$CONF_PATH" "${CONF_PATH}.bak.$(date +%s)"
  install -m 0644 -o root -g root "$TMP_DIR/netguard.default" "$CONF_PATH"
  log "已写入配置 $CONF_PATH"
else
  cp -f "$CONF_PATH" "${CONF_PATH}.bak.$(date +%s)"
  while IFS= read -r line; do
    key="${line%%=*}"
    [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    grep -qE "^${key}=" "$CONF_PATH" || { printf '%s\n' "$line" >> "$CONF_PATH"; log "配置新增项：$line"; }
  done < "$TMP_DIR/netguard.default"
  log "已保留现有配置（备份为 ${CONF_PATH}.bak.*），仅补齐新键"
fi

set_conf() {
  local k="$1" v="$2"
  case "$v" in *"|"*) die "配置值不能包含 | ：$v" ;; esac
  if grep -qE "^${k}=" "$CONF_PATH"; then
    sed -i "s|^${k}=.*|${k}=${v}|" "$CONF_PATH"
  else
    printf '%s=%s\n' "$k" "$v" >> "$CONF_PATH"
  fi
  log "配置 $k=$v"
}

[[ -n "$OUTBOUND_THRESHOLD" ]] && set_conf FAIL_THRESHOLD "$OUTBOUND_THRESHOLD"
[[ -n "$INBOUND_THRESHOLD"  ]] && set_conf BIZ_FAIL_THRESHOLD "$INBOUND_THRESHOLD"
[[ -n "$RX_MIN"             ]] && set_conf BIZ_RX_MIN_BYTES_PER_MIN "$RX_MIN"
[[ -n "$ACTION_ARG"         ]] && set_conf ACTION "$ACTION_ARG"
[[ -n "$STOP_SERVICE_ARG"   ]] && set_conf STOP_SERVICE "$STOP_SERVICE_ARG"
[[ -n "$PURGE_ARG"          ]] && set_conf PURGE_V2NODE "$PURGE_ARG"
[[ -n "$PURGE_PATHS_ARG"    ]] && set_conf PURGE_PATHS "$PURGE_PATHS_ARG"
[[ -n "$DRY_RUN_ARG"        ]] && set_conf DRY_RUN "$DRY_RUN_ARG"

########################################
# 启用
########################################
command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload
systemctl enable --now netguard.timer >/dev/null 2>&1 || die "netguard.timer 启用失败"
systemctl restart netguard.timer
sleep 2

log "安装完成。当前状态："
echo
"$SCRIPT_PATH" status || true
echo
log "常用命令："
echo "   $SCRIPT_PATH status     # 查看状态与两条判据的计数"
echo "   $SCRIPT_PATH test       # 立即探测一次（不计数、不动作）"
echo "   $SCRIPT_PATH reset      # 计数清零，重新计时"
echo "   $SCRIPT_PATH purge      # 手动执行清理（删 v2node 数据，不关机）"
echo "   tail -f /var/log/netguard.log"
echo
warn "提醒：关机后实例变为 stopped，需要到控制台/服务商手动开机；"
warn "      未绑定静态 IP 时公网 IP 可能变化。"
