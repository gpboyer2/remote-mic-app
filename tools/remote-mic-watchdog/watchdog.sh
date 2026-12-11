#!/bin/bash
# miremote-watchdog —— 检测 MiRemoteV 虚拟声卡是否还在环回、豆包流式通道是否还活；卡死则分级恢复。
#
# 设计原则：
#   1. 只做检测与编排，音频动作交给 miremote-probe 与 miremote-level；
#   2. 恢复分级：L2 重启驱动宿主 → L3 重启 coreaudiod（都需一次 sudo 安装的 helper）；
#   3. 每次动作都落结构化日志，下次一眼能看出「什么时候、因为什么、做了什么」；
#   4. 通用能力（日志、进程时间、状态文件、单实例锁）一律走 lib.sh，本文件只留业务判定。
#
# 为什么不再用 ffmpeg 判环回：它的 avfoundation 输入对这两个虚拟设备一律报 -91dB，
# 环回健康时也是假阴性；装了 helper 后会照着假阴性去杀驱动宿主，等于制造故障。
# miremote-level 走 AVAudioEngine，与豆包读设备是同一条路径。
set -u

BASE="$HOME/Library/Application Support/RemoteMicWatchdog"
BIN="$BASE/bin"
LOG="$BASE/watchdog.log"
STATE="$BASE/state.json"
PROBE="$BIN/miremote-probe"
LEVEL="$BIN/miremote-level"
UNMUTE="$BIN/miremote-unmute"
DEVICE_UID="MiRemoteV2ch_UID"
HELPER="/usr/local/bin/miremote-audio-fix"
COOLDOWN_SECONDS=1800   # 两次 root 级修复之间至少 30 分钟
THRESHOLD_DB=-50        # 回读峰值高于这个值才算「环回正常」

# ---- 豆包流式自愈参数 ----
DOUBAO_PROCESS="DoubaoIme"
DOUBAO_WS_MARKER="audio-ime-ws"
DOUBAO_CLASH_SOCK="${MIREMOTE_CLASH_SOCK:-/tmp/verge/verge-mihomo.sock}"
DOUBAO_GRACE_SECONDS=3600      # 冷启动期：ws 本来就还没建起来，不判故障
DOUBAO_MISS_THRESHOLD=2        # 连续两轮缺失才动手，避免网络瞬断误杀
DOUBAO_IDLE_MIN_SECONDS=60     # 用户正在操作时只记 deferred，不打断打字
DOUBAO_STATE="$BASE/doubao-stream.state"

mkdir -p "$BASE"
# shellcheck source=lib.sh
source "$BASE/lib.sh"
log() { log_timed "$LOG" "$*"; }

rotate_log "$LOG" 1048576 2000

# 返回 0=正常，1=卡死，2=环境异常（找不到设备/工具/权限）
check_loopback() {
  local tmp db
  [ -x "$PROBE" ] || { echo "no_probe"; return 2; }
  [ -x "$LEVEL" ] || { echo "no_level_tool"; return 2; }

  tmp=$(mktemp /tmp/miremote-check.XXXXXX.json)
  # 先起录音，再写入测试音：反过来会漏掉前 0.4 秒
  "$LEVEL" "$DEVICE_UID" 3 > "$tmp" 2>/dev/null &
  local rec=$!
  sleep 0.4
  "$PROBE" "$DEVICE_UID" 1.5 0.5 >/dev/null 2>&1
  wait "$rec" 2>/dev/null

  db=$(sed -n 's/.*"db":\(-\{0,1\}[0-9.]*\).*/\1/p' "$tmp" | head -1)
  if [ -z "${db:-}" ]; then
    rm -f "$tmp"
    echo "no_measurement"; return 2
  fi
  rm -f "$tmp"

  # -170 以下只可能是「没有样本」，有样本的静音也会是约 -91 到 -120。
  # launchd 上下文没有麦克风权限时正是这个读数，若当成故障去恢复就是误杀。
  if awk -v p="$db" 'BEGIN{exit !(p>-170)}'; then :; else
    echo "unknown peak=${db}dB（无权限或设备侧无数据，不做恢复判定）"; return 2
  fi

  # awk 做浮点比较
  if awk -v p="$db" -v t="$THRESHOLD_DB" 'BEGIN{exit !(p>t)}'; then
    echo "ok peak=${db}dB"; return 0
  fi
  echo "silent peak=${db}dB"; return 1
}

last_root_fix() {
  [ -f "$STATE" ] && python3 - "$STATE" <<'PY' 2>/dev/null || echo 0
import json,sys
try:
    print(int(json.load(open(sys.argv[1])).get("lastRootFix", 0)))
except Exception:
    print(0)
PY
}

save_root_fix() {
  local now
  now=$(date +%s)
  printf '{"lastRootFix":%s,"lastFixAt":"%s"}\n' "$now" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "$STATE"
}

# ---- 豆包流式 ASR 通道：只观察，不自动重启（2026-12-11 纠偏） ----
# 历史：2026-11-25 曾据 Clash 连接表里的 audio-ime-ws 缺失，自动 kill DoubaoIme 自愈。
# 2026-12-11 日志倒查证明这是误判：
#   1. audio-ime-ws 是「正在识别」时才建立的按需连接，用户不说话时本来就不在表里；
#      watchdog 每 10 分钟查一次，连续两轮（20 分钟没说话）就判「通道死了」。
#   2. 实测通道健康时连接表里也有这条 ws，判据本身分不清「空闲」和「故障」。
#   3. 后果：每 ~70 分钟 kill 一次 DoubaoIme，kill 后 3 秒 pgrep 不到新进程就记
#      not_relaunched，实际要 10-30 分钟才被系统拉起——这段空窗正是「转不了文字」。
# 真正的长跑失效要看豆包日志 FindAvailableStream 失败且无 Inserting text，
# 不能拿 Clash 连接表当判据。在拿到可靠信号前，只记录状态，绝不自动杀输入法。

# 0=有 ws，1=没有 ws，2=无法判断（Clash 不在 / 查询失败 / 没有具体域名，不能只凭 IP 猜）
doubao_audio_ws_state() {
  local json
  [ -S "$DOUBAO_CLASH_SOCK" ] || return 2
  json=$(curl -s --max-time 3 --unix-socket "$DOUBAO_CLASH_SOCK" \
    "http://localhost/connections" 2>/dev/null) || return 2
  [ -n "${json:-}" ] || return 2
  printf '%s' "$json" | grep -q "$DOUBAO_WS_MARKER"
}

# 保留函数但不再被调用：留作将来拿到可靠判据（豆包日志侧）后恢复自动恢复用。
restart_doubao() {
  local pid="$1" newpid
  kill "$pid" 2>/dev/null || return 1
  sleep 3
  newpid=$(proc_pid "$DOUBAO_PROCESS")
  if [ -z "${newpid:-}" ]; then
    log "DOUBAO RECOVER failed reason=not_relaunched"
    return 1
  fi
  printf '%s\n' "$newpid"
}

check_doubao_stream() {
  local pid up rc
  pid=$(proc_pid "$DOUBAO_PROCESS")
  if [ -z "${pid:-}" ]; then
    log "DOUBAO skipped reason=not_running"
    return 0
  fi

  if ! up=$(proc_uptime_seconds "$pid"); then
    log "DOUBAO skipped reason=uptime_unknown pid=$pid"
    return 0
  fi
  if [ "$up" -lt "$DOUBAO_GRACE_SECONDS" ]; then
    log "DOUBAO skipped reason=startup_grace uptime=${up}s pid=$pid"
    return 0
  fi

  doubao_audio_ws_state; rc=$?
  case "$rc" in
    0) log "DOUBAO observe stream=present pid=$pid uptime=${up}s" ;;
    1) log "DOUBAO observe stream=absent pid=$pid uptime=${up}s（空闲属正常，不自动重启）" ;;
    2) log "DOUBAO observe reason=clash_unavailable pid=$pid" ;;
  esac
  return 0
}

restart_app() {
  local pid
  pid=$(proc_pid RemoteMic)
  if [ -n "${pid:-}" ]; then
    kill "$pid" 2>/dev/null
    sleep 2
  fi
  open "/Applications/Remote Mic.app" 2>/dev/null
  sleep 4
}

main() {
  local result rc

  # 豆包流式通道自愈先跑：它不碰音频，失败也不影响后面的环回检测。
  check_doubao_stream || true

  # 第一步永远先看静音状态位：它不需要音频权限，也是 2026-11/19 两次事故的真实根因。
  [ -x "$UNMUTE" ] && "$UNMUTE" "$DEVICE_UID" input >/dev/null 2>&1

  result=$(check_loopback); rc=$?

  if [ "$rc" -eq 0 ]; then
    log "CHECK ok $result"
    exit 0
  fi
  if [ "$rc" -eq 2 ]; then
    log "CHECK environment_error $result"
    exit 2
  fi

  # 不再做「重启客户端」这一步：
  # 实测无效，而且每次重建 IOContext 都会在驱动宿主里新增 Mach port，
  # 正好加剧根因（端口泄漏）。
  log "CHECK failed $result -> 需要 root 级恢复"

  if [ ! -x "$HELPER" ]; then
    log "RECOVER skipped reason=helper_not_installed hint='sudo $BASE/install-helper.sh'"
    exit 1
  fi
  if ! sudo -n "$HELPER" driver >/dev/null 2>&1; then
    log "RECOVER skipped reason=sudo_not_configured"
    exit 1
  fi

  local last now
  last=$(last_root_fix); now=$(date +%s)
  if [ $((now - last)) -lt "$COOLDOWN_SECONDS" ]; then
    log "RECOVER skipped reason=cooldown elapsed=$((now - last))s"
    exit 1
  fi

  # L2：只杀 MiRemoteV 的驱动宿主，爆炸半径小于 coreaudiod
  log "RECOVER L2 restart driver"
  save_root_fix
  sleep 5
  result=$(check_loopback); rc=$?
  if [ "$rc" -eq 0 ]; then
    log "RECOVER L2 ok $result"
    exit 0
  fi
  log "RECOVER L2 failed $result -> L3 restart coreaudiod"

  # L3：重启 coreaudiod（全系统音频中断 1-2 秒）
  sudo -n "$HELPER" coreaudiod >/dev/null 2>&1
  sleep 8
  result=$(check_loopback); rc=$?
  if [ "$rc" -eq 0 ]; then
    log "RECOVER L3 ok $result"
    exit 0
  fi
  log "RECOVER L3 failed $result -> 建议重启机器"
  exit 1
}

if ! acquire_single_instance "$BASE" watch; then
  log "SKIP 已有实例在跑，跳过本轮（避免两个实例抢设备造成假阴性）"
  exit 0
fi

main "$@"
