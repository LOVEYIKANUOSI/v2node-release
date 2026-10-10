#!/usr/bin/env bash
#
# netguard.sh —— 网络失效自动关机哨兵（v2）
#
# 背景：云厂商（AWS Lightsail）在流量耗尽 / 被上游限制后，可能只保留 SSH、
#       把业务端口的入站流量整段摘掉。此时实例仍然是 running 且出站完全正常，
#       但已经无法对外提供服务，等于空跑。
#
# v1 只测「本机能不能出网」，这种情况判不出来（出站是好的）。
# v2 增加第二条判据：「外面还有没有人能连进来」——用真实入站业务流量衡量。
#
# 两条判据（任一条满足即执行动作）：
#   A. 出站探测连续 FAIL_THRESHOLD 次全失败   -> 整机失联
#   B. 入站业务流量连续 BIZ_FAIL_THRESHOLD 次低于阈值 -> 外部连不进来
#
# 子命令：
#   run     执行一次探测（systemd timer 调用；默认）
#   test    逐项探测并打印结果，不计数、不动作
#   status  打印当前状态
#   reset   清零所有计数
#
set -u

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

CONF="${NETGUARD_CONF:-/etc/default/netguard}"
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"

: "${ENABLED:=yes}"                 # yes/no，no 时 run 直接退出
: "${GRACE_SECONDS:=300}"           # 开机宽限期（秒）
: "${ACTION:=poweroff}"             # poweroff | stop-service | none
: "${STOP_SERVICE:=v2node}"         # ACTION=stop-service 时停哪个服务
: "${DRY_RUN:=no}"                  # yes = 只记录日志，不真的关机
: "${STATE_DIR:=/run/netguard}"
: "${PERSIST_DIR:=/var/lib/netguard}"
: "${LOG_FILE:=/var/log/netguard.log}"
: "${LOG_MAX_BYTES:=1048576}"
: "${TAG:=netguard}"
: "${VERBOSE:=no}"

# ---- 判据 A：出站连通性 ---------------------------------------------------
: "${FAIL_THRESHOLD:=60}"            # 连续失败多少次触发（约等于分钟数，60 = 1 小时）
: "${HTTP_TIMEOUT:=4}"
: "${ICMP_TIMEOUT:=2}"
: "${TCP_TIMEOUT:=2}"
: "${HTTP_PROBES:=http://cp.cloudflare.com/generate_204 http://connectivitycheck.gstatic.com/generate_204}"
: "${ICMP_V4:=1.1.1.1 8.8.8.8 223.5.5.5 9.9.9.9}"
: "${ICMP_V6:=2606:4700:4700::1111}"
: "${PROBE_IPV6:=yes}"
: "${TCP_PROBES:=1.1.1.1:443 8.8.8.8:53}"

# ---- 判据 B：入站业务流量 -------------------------------------------------
# 只要外部还能连进来跑业务，入站字节就会持续增长；一旦入站被封锁或
# 业务彻底无人可连，入站速率会塌到接近 0（只剩 DNS/DHCP 的零星噪声）。
: "${BIZ_WATCH:=yes}"               # no = 关闭这条判据
: "${BIZ_FAIL_THRESHOLD:=60}"       # 连续多少次（约等于分钟）无入站业务流量就动作，60 = 1 小时
: "${BIZ_RX_MIN_BYTES_PER_MIN:=1048576}"   # 入站速率低于 1 MiB/分钟 视为「没有业务」
: "${BIZ_MIN_INTERVAL:=20}"         # 两次采样间隔小于该秒数时不判定
: "${IFACE:=auto}"                  # auto = 取默认路由的网卡
: "${RX_STATE_FILE:=$PERSIST_DIR/rx_state}"

# ---- 执行动作前的清理（可选，不可逆）--------------------------------------
: "${PURGE_V2NODE:=no}"             # yes = 关机/停服务前先删除 v2node 数据
: "${PURGE_PATHS:=/etc/v2node}"     # 要删除的路径，空格分隔
: "${PURGE_SERVICE:=v2node}"        # 清理前先停掉并禁用这个服务

STATE_FILE="$STATE_DIR/fails"
BIZ_FAILS_FILE="$STATE_DIR/biz_fails"
HEARTBEAT_FILE="$STATE_DIR/last_check"
PROBE_HIT=""
BIZ_RATE_PER_MIN=""

resolve_iface() {
  if [ "$IFACE" = auto ]; then
    IFACE=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
  fi
  [ -n "${IFACE:-}" ] || IFACE=ens5
}

log() {
  local msg sz=0
  msg="$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"
  mkdir -p "$STATE_DIR" 2>/dev/null
  if [ -f "$LOG_FILE" ]; then
    sz=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
    case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
    if [ "$sz" -gt "$LOG_MAX_BYTES" ]; then
      tail -c $((LOG_MAX_BYTES / 2)) "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null \
        && mv -f "$LOG_FILE.tmp" "$LOG_FILE"
    fi
  fi
  printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null
  logger -t "$TAG" -- "$*" 2>/dev/null
  if [ "$VERBOSE" = yes ]; then printf '%s\n' "$msg"; fi
  return 0
}

read_int() {  # read_int <file> -> 打印非负整数
  local v
  v=$(cat "$1" 2>/dev/null)
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s' "$v"
}

get_fails()     { read_int "$STATE_FILE"; }
set_fails()     { mkdir -p "$STATE_DIR" 2>/dev/null; printf '%s\n' "$1" > "$STATE_FILE" 2>/dev/null; }
get_biz_fails() { read_int "$BIZ_FAILS_FILE"; }
set_biz_fails() { mkdir -p "$STATE_DIR" 2>/dev/null; printf '%s\n' "$1" > "$BIZ_FAILS_FILE" 2>/dev/null; }

heartbeat() {
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" > "$HEARTBEAT_FILE" 2>/dev/null
}

uptime_seconds() { awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0; }

# ---- 判据 A 的探测 --------------------------------------------------------

probe_http() {
  local u code
  for u in $HTTP_PROBES; do
    code=$(curl -s -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$u" 2>/dev/null)
    case "$code" in
      2??|3??|4??) PROBE_HIT="http $u -> $code"; return 0 ;;
    esac
  done
  return 1
}

probe_icmp() {
  local t
  for t in $ICMP_V4; do
    if ping -4 -c1 -W"$ICMP_TIMEOUT" -n "$t" >/dev/null 2>&1; then
      PROBE_HIT="icmp4 $t"; return 0
    fi
  done
  if [ "$PROBE_IPV6" = yes ]; then
    for t in $ICMP_V6; do
      if ping -6 -c1 -W"$ICMP_TIMEOUT" -n "$t" >/dev/null 2>&1; then
        PROBE_HIT="icmp6 $t"; return 0
      fi
    done
  fi
  return 1
}

probe_tcp() {
  local hp host port
  for hp in $TCP_PROBES; do
    host="${hp%%:*}"; port="${hp##*:}"
    if timeout "$TCP_TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1; then
      PROBE_HIT="tcp $hp"; return 0
    fi
  done
  return 1
}

probe_online() {
  PROBE_HIT=""
  probe_http && return 0
  probe_icmp && return 0
  probe_tcp && return 0
  return 1
}

# ---- 判据 B 的采样 --------------------------------------------------------
# 返回：0 = 有业务入站流量   1 = 没有业务入站流量   2 = 首次/无法判断
biz_sample() {
  resolve_iface
  local now rx prev pts prx dt delta ret=2
  now=$(date +%s)
  rx=$(cat "/sys/class/net/$IFACE/statistics/rx_bytes" 2>/dev/null)
  case "$rx" in ''|*[!0-9]*) return 2 ;; esac

  if [ -f "$RX_STATE_FILE" ]; then
    prev=$(cat "$RX_STATE_FILE" 2>/dev/null)
    pts=${prev%% *}
    prx=${prev##* }
    case "$pts" in ''|*[!0-9]*) pts=0 ;; esac
    case "$prx" in ''|*[!0-9]*) prx=0 ;; esac
    dt=$(( now - pts ))
    # rx 变小 = 网卡计数被重置（重启），本次不可比
    if [ "$pts" -gt 0 ] && [ "$dt" -ge "$BIZ_MIN_INTERVAL" ] && [ "$rx" -ge "$prx" ]; then
      delta=$(( rx - prx ))
      BIZ_RATE_PER_MIN=$(( delta * 60 / dt ))
      if [ "$BIZ_RATE_PER_MIN" -lt "$BIZ_RX_MIN_BYTES_PER_MIN" ]; then
        ret=1
      else
        ret=0
      fi
    fi
  fi

  mkdir -p "$(dirname "$RX_STATE_FILE")" 2>/dev/null
  printf '%s %s\n' "$now" "$rx" > "$RX_STATE_FILE" 2>/dev/null
  return $ret
}

# ---- 动作 -----------------------------------------------------------------

# 删除 v2node 数据（不可逆）。只删明确列出的路径，并拒绝危险目标。
purge_v2node_data() {
  [ "$PURGE_V2NODE" = yes ] || return 0

  if [ "$DRY_RUN" = yes ]; then
    log "DRY_RUN: would purge '$PURGE_PATHS' (service $PURGE_SERVICE)"
    return 0
  fi

  log "PURGE: stopping + disabling $PURGE_SERVICE"
  systemctl stop "$PURGE_SERVICE" 2>/dev/null
  systemctl disable "$PURGE_SERVICE" 2>/dev/null

  local d
  for d in $PURGE_PATHS; do
    case "$d" in
      ""|/|/etc|/usr|/var|/root|/home|/bin|/sbin|/lib|/lib64|/boot|/opt|/dev|/proc|/sys|/run)
        log "PURGE: refusing unsafe path '$d'"; continue ;;
    esac
    if [ -e "$d" ]; then
      rm -rf -- "$d" && log "PURGE: removed $d" || log "PURGE: FAILED to remove $d"
    else
      log "PURGE: $d already absent"
    fi
  done
  return 0
}

do_action() {
  local reason="${1:-unknown}"
  case "$ACTION" in
    poweroff)
      if [ "$DRY_RUN" = yes ]; then
        log "DRY_RUN: would purge + power off ($reason)"
        purge_v2node_data
        return 0
      fi
      purge_v2node_data
      log "ACTION: powering off — $reason"
      sync
      systemctl poweroff --no-block 2>/dev/null || /sbin/poweroff 2>/dev/null
      ;;
    stop-service)
      if [ "$DRY_RUN" = yes ]; then
        log "DRY_RUN: would purge + stop $STOP_SERVICE ($reason)"
        purge_v2node_data
        return 0
      fi
      purge_v2node_data
      log "ACTION: stopping $STOP_SERVICE — $reason"
      systemctl stop "$STOP_SERVICE" 2>/dev/null
      ;;
    *) log "ACTION: none (ACTION=$ACTION, reason=$reason)" ;;
  esac
}

# ---- 子命令 ---------------------------------------------------------------

cmd_run() {
  if [ "$ENABLED" != yes ]; then return 0; fi

  local up
  up=$(uptime_seconds)
  if [ "$up" -lt "$GRACE_SECONDS" ]; then
    biz_sample >/dev/null 2>&1 || true      # 只维护采样基线，不判定
    heartbeat "grace(${up}s)"
    return 0
  fi

  # 无论走哪条分支，都先取一次入站样本（维持基线）
  local biz
  biz_sample; biz=$?

  if probe_online; then
    # --- 出站正常：清理 A 计数，评估 B 判据 ---
    local prev
    prev=$(get_fails)
    [ "$prev" -gt 0 ] && log "ONLINE again via $PROBE_HIT (was offline for $prev checks)"
    set_fails 0

    if [ "$BIZ_WATCH" = yes ]; then
      if [ "$biz" = 1 ]; then
        local bf
        bf=$(( $(get_biz_fails) + 1 ))
        set_biz_fails "$bf"
        log "NO INBOUND BUSINESS: rx ${BIZ_RATE_PER_MIN:-?} B/min < ${BIZ_RX_MIN_BYTES_PER_MIN} (${bf}/${BIZ_FAIL_THRESHOLD})"
        heartbeat "online($PROBE_HIT) noBiz(${bf}/${BIZ_FAIL_THRESHOLD}) rx=${BIZ_RATE_PER_MIN:-?}B/min"
        if [ "$bf" -ge "$BIZ_FAIL_THRESHOLD" ]; then
          do_action "no inbound business traffic for $bf checks (outbound is fine -> inbound blocked / node unusable)"
        fi
        return 0
      elif [ "$biz" = 0 ]; then
        local old
        old=$(get_biz_fails)
        [ "$old" -gt 0 ] && log "business traffic resumed: rx ${BIZ_RATE_PER_MIN} B/min (was ${old} checks of silence)"
        set_biz_fails 0
      fi
      heartbeat "online($PROBE_HIT) rx=${BIZ_RATE_PER_MIN:-?}B/min"
    else
      heartbeat "online($PROBE_HIT)"
    fi
    return 0
  fi

  # --- 出站失败：走 A 判据（此时不累计 B，避免双重计数）---
  local fails
  fails=$(( $(get_fails) + 1 ))
  set_fails "$fails"
  heartbeat "offline($fails/$FAIL_THRESHOLD)"
  log "OFFLINE: all outbound probes failed ($fails/$FAIL_THRESHOLD)"

  if [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
    sleep 5
    if probe_online; then
      log "recheck succeeded via $PROBE_HIT — action cancelled"
      set_fails 0
      heartbeat "online($PROBE_HIT)"
      return 0
    fi
    do_action "outbound unreachable for $FAIL_THRESHOLD consecutive checks"
  fi
  return 0
}

cmd_test() {
  echo "== netguard probe test $(date -u '+%Y-%m-%dT%H:%M:%SZ') =="
  local u code t hp host port
  echo "-- 判据A: 出站 HTTP --"
  for u in $HTTP_PROBES; do
    code=$(curl -s -o /dev/null -m "$HTTP_TIMEOUT" -w '%{http_code}' "$u" 2>/dev/null)
    echo "   $u -> ${code:-000}"
  done
  echo "-- 判据A: 出站 ICMP v4 --"
  for t in $ICMP_V4; do
    ping -4 -c1 -W"$ICMP_TIMEOUT" -n "$t" >/dev/null 2>&1 && echo "   $t -> OK" || echo "   $t -> FAIL"
  done
  if [ "$PROBE_IPV6" = yes ]; then
    echo "-- 判据A: 出站 ICMP v6 --"
    for t in $ICMP_V6; do
      ping -6 -c1 -W"$ICMP_TIMEOUT" -n "$t" >/dev/null 2>&1 && echo "   $t -> OK" || echo "   $t -> FAIL"
    done
  fi
  echo "-- 判据A: 出站 TCP --"
  for hp in $TCP_PROBES; do
    host="${hp%%:*}"; port="${hp##*:}"
    timeout "$TCP_TIMEOUT" bash -c "exec 3<>/dev/tcp/$host/$port" >/dev/null 2>&1 \
      && echo "   $hp -> OK" || echo "   $hp -> FAIL"
  done

  resolve_iface
  echo "-- 判据B: 入站业务流量（网卡 $IFACE，采样 10 秒）--"
  local r1 r2
  r1=$(cat "/sys/class/net/$IFACE/statistics/rx_bytes" 2>/dev/null)
  sleep 10
  r2=$(cat "/sys/class/net/$IFACE/statistics/rx_bytes" 2>/dev/null)
  if [ -n "$r1" ] && [ -n "$r2" ] && [ "$r2" -ge "$r1" ]; then
    printf "   入站 10 秒增量 %s 字节，折算 %.2f MiB/分钟（阈值 %s MiB/分钟）\n" \
      "$((r2 - r1))" "$(awk -v d=$((r2 - r1)) 'BEGIN{printf "%.2f", d*6/1048576}')" \
      "$(awk -v t="$BIZ_RX_MIN_BYTES_PER_MIN" 'BEGIN{printf "%.2f", t/1048576}')"
    [ "$(( (r2 - r1) * 6 ))" -lt "$BIZ_RX_MIN_BYTES_PER_MIN" ] \
      && echo "   => 无业务入站流量（外部可能已连不进来）" \
      || echo "   => 有业务入站流量，正常"
  else
    echo "   采样失败"
  fi

  echo "-- 本机参照 --"
  echo "   网卡: $IFACE  默认网关: $(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')"
  echo
  echo "-- 判据A 结论 --"
  if probe_online; then echo "   ONLINE via $PROBE_HIT"; else echo "   OFFLINE (全部出站探测失败)"; fi
}

cmd_status() {
  echo "netguard status"
  echo "  总开关          : $ENABLED"
  echo "  动作            : $ACTION (dry_run=$DRY_RUN)"
  echo "  判据A 出站断连  : 连续 $FAIL_THRESHOLD 次  ->  当前 $(get_fails)"
  echo "  判据B 无入站业务: 连续 $BIZ_FAIL_THRESHOLD 次  ->  当前 $(get_biz_fails)  (watch=$BIZ_WATCH)"
  echo "  判据B 阈值      : 入站 < $BIZ_RX_MIN_BYTES_PER_MIN B/分钟 视为无业务"
  echo "  开机宽限        : ${GRACE_SECONDS}s（已运行 $(uptime_seconds)s）"
  echo "  最后检查        : $(cat "$HEARTBEAT_FILE" 2>/dev/null || echo '(none)')"
  echo "  入站采样基线    : $(cat "$RX_STATE_FILE" 2>/dev/null || echo '(none)')"
  echo "  关机前清理      : PURGE_V2NODE=$PURGE_V2NODE  paths='$PURGE_PATHS'  service=$PURGE_SERVICE"
  echo "  状态目录        : $STATE_DIR"
  echo "  日志            : $LOG_FILE"
  echo "  timer           : $(systemctl is-active netguard.timer 2>/dev/null || echo unknown) / $(systemctl is-enabled netguard.timer 2>/dev/null || echo unknown)"
  echo "  事件日志尾部    :"
  tail -n 6 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || echo "    (暂无事件)"
}

cmd_reset() {
  set_fails 0
  set_biz_fails 0
  heartbeat "reset"
  echo "counters reset"
}

# 手动执行清理（不关机），用于验证
cmd_purge() {
  echo "清理开关   : PURGE_V2NODE=$PURGE_V2NODE   (dry_run=$DRY_RUN)"
  echo "清理路径   : $PURGE_PATHS"
  echo "清理服务   : $PURGE_SERVICE"
  if [ "$PURGE_V2NODE" != yes ]; then
    echo "PURGE_V2NODE 不是 yes，未执行。"
    echo "要执行: PURGE_V2NODE=yes $0 purge  或改 /etc/default/netguard"
    return 0
  fi
  purge_v2node_data
  echo "--- 执行结果 ---"
  local d
  for d in $PURGE_PATHS; do
    if [ -e "$d" ]; then echo "  仍存在 : $d"; else echo "  已删除 : $d"; fi
  done
  echo "  服务    : $(systemctl is-active "$PURGE_SERVICE" 2>/dev/null || true) / $(systemctl is-enabled "$PURGE_SERVICE" 2>/dev/null || echo disabled)"
  return 0
}

case "${1:-run}" in
  run)    cmd_run ;;
  test)   cmd_test ;;
  status) cmd_status ;;
  reset)  cmd_reset ;;
  purge)  cmd_purge ;;
  *) echo "usage: $0 {run|test|status|reset|purge}" >&2; exit 2 ;;
esac
