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

# ---- 豆包 ASR 自愈参数（2026-12-11 改用「开麦却不出字」判据） ----
DOUBAO_PROCESS="DoubaoIme"
DOUBAO_GRACE_SECONDS=3600      # 冷启动期不判故障：刚起来还没经历过完整会话
DOUBAO_FAIL_THRESHOLD=3        # 连续 N 次会话都「开麦没出字」才算真故障
DOUBAO_MISS_THRESHOLD=2        # 连续 N 轮检查都命中故障才动手（每轮 10 分钟）
DOUBAO_IDLE_MIN_SECONDS=60     # 用户正在操作时只记 deferred，不打断打字
DOUBAO_STATE="$BASE/doubao-stream.state"
ASR_CHECK="$BASE/bin/doubao-asr-check.py"
LOG_LOOKBACK_MINUTES=20        # 覆盖 StartInterval(10min) 两轮，够取到最近几次会话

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
  # 解析失败返回 0 秒（等于没做过 root 修复，最保守），但和「字段恰好为 0」共用口径。
  local v
  v=$(json_field_file "$STATE" lastRootFix) || v=0
  # 必须守住整数口径：文件若被手改成非数字，算术比较会报错
  case "$v" in ''|*[!0-9]*) v=0 ;; esac
  printf '%s\n' "$v"
}

save_root_fix() {
  local now
  now=$(date +%s)
  printf '{"lastRootFix":%s,"lastFixAt":"%s"}\n' "$now" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "$STATE"
}

# ---- 豆包 ASR 自愈（2026-12-11 换成可靠判据，恢复动手） ----
# 旧判据 Clash 里有没有 audio-ime-ws 是错的：那是按需连接，用户不说话时就没有，
# 结果每 ~70 分钟误杀一次输入法，造成 10-30 分钟「转不了文字」空窗。
# 新判据看豆包自己的日志：一次会话 = 同线程「开麦→关麦」，关麦后 25 秒内有
# Inserting text 才算真出字。连续 3 次会话都没出字 = 真故障；没会话 = 没说话，跳过。

# 输出一行 JSON：{sessions, failed, consecutive_failed, details}
# 取不到日志/脚本时返回非 0，调用方必须当作「未知」跳过，不能当故障。
doubao_asr_summary() {
  [ -f "$ASR_CHECK" ] || return 2
  local now start end out
  now=$(date +%s)
  start=$(date -r $((now - LOG_LOOKBACK_MINUTES * 60)) '+%Y-%m-%d %H:%M:%S')
  end=$(date '+%Y-%m-%d %H:%M:%S')
  # 注意：本脚本定义了 log() 写日志，会遮蔽系统的 /usr/bin/log。
  # 这里必须用绝对路径调系统 log show，否则变成 log_timed("show ...")。
  out=$(/usr/bin/log show \
    --predicate 'process == "DoubaoIme" AND (eventMessage CONTAINS[c] "Inserting text" OR eventMessage CONTAINS[c] "kAudioDevicePropertyDeviceIsRunning")' \
    --start "$start" --end "$end" --style compact 2>/dev/null \
    | python3 "$ASR_CHECK") || return 2
  [ -n "${out:-}" ] || return 2
  printf '%s\n' "$out"
}

# 重启豆包输入法并等它真正回来。旧版只等 3 秒就判失败，实际系统要几分钟才拉起。
# 返回 0 表示拿到新 PID（与旧 PID 不同），1 表示超时没回来。
restart_doubao() {
  local oldpid="$1" newpid i
  kill "$oldpid" 2>/dev/null || return 1
  for i in $(seq 1 30); do
    sleep 1
    newpid=$(proc_pid "$DOUBAO_PROCESS")
    if [ -n "${newpid:-}" ] && [ "$newpid" != "$oldpid" ]; then
      printf '%s\n' "$newpid"
      return 0
    fi
  done
  # 历史日志显示系统最终会重新拉起输入法，只是可能要十几分钟。
  # 这里不额外 open 主 App（会弹窗打扰，属于在故障链路上加变量），
  # 等满窗口仍没起来就大声告警；下一轮 pid 为空会记 not_running，不会反复 kill。
  log "DOUBAO RECOVER CRITICAL 输入法被杀后未及时恢复，请手动切换输入法或重启豆包"
  return 1
}

check_doubao_stream() {
  local pid up sum sessions consecutive miss idle newpid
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

  if ! sum=$(doubao_asr_summary); then
    log "DOUBAO skipped reason=asr_probe_unavailable pid=$pid"
    return 0
  fi

  # 解析失败必须当成「未知」跳过，不能吞成 0——否则探针坏掉会被当成「没出字」误杀。
  sessions=$(printf '%s' "$sum" | json_field sessions) || {
    log "DOUBAO skipped reason=asr_parse_failed pid=$pid"
    return 0
  }
  consecutive=$(printf '%s' "$sum" | json_field consecutive_failed) || {
    log "DOUBAO skipped reason=asr_parse_failed pid=$pid"
    return 0
  }

  case "${sessions:-}" in ''|*[!0-9]*) log "DOUBAO skipped reason=asr_parse_failed pid=$pid"; return 0 ;; esac
  case "${consecutive:-}" in ''|*[!0-9]*) log "DOUBAO skipped reason=asr_parse_failed pid=$pid"; return 0 ;; esac

  # 没有会话 = 用户没说话，不是故障。直接清零，别让旧失败累积。
  if [ "${sessions:-0}" -eq 0 ]; then
    state_write_int "$DOUBAO_STATE" 0
    log "DOUBAO skipped reason=no_sessions pid=$pid（用户未说话，正常）"
    return 0
  fi

  # 最近几次里有出字 = 通道是好的，清零。
  if [ "${consecutive:-0}" -lt "$DOUBAO_FAIL_THRESHOLD" ]; then
    state_write_int "$DOUBAO_STATE" 0
    log "DOUBAO ok pid=$pid sessions=$sessions consecutive_failed=$consecutive"
    return 0
  fi

  # 连续 N 次会话「开麦无出字」——真故障。累计到阈值才动手，防抖。
  miss=$(state_read_int "$DOUBAO_STATE" 0)
  miss=$((miss + 1))
  state_write_int "$DOUBAO_STATE" "$miss"
  log "DOUBAO stream=stuck pid=$pid sessions=$sessions consecutive_failed=$consecutive miss=${miss}/${DOUBAO_MISS_THRESHOLD} detail=$sum"

  if [ "$miss" -lt "$DOUBAO_MISS_THRESHOLD" ]; then
    return 1
  fi

  # 读不到空闲时间时按「正在操作」处理：宁可多等一轮，也不在你打字时掐掉输入法。
  if ! idle=$(hid_idle_seconds); then
    log "DOUBAO RECOVER deferred reason=idle_unknown"
    return 1
  fi
  if awk -v i="$idle" -v t="$DOUBAO_IDLE_MIN_SECONDS" 'BEGIN{exit !(i < t)}'; then
    log "DOUBAO RECOVER deferred reason=user_active idle=${idle}s"
    return 1
  fi

  log "DOUBAO RECOVER restart pid=$pid reason=consecutive_no_text miss=$miss"
  if newpid=$(restart_doubao "$pid"); then
    state_write_int "$DOUBAO_STATE" 0
    log "DOUBAO RECOVER done new_pid=${newpid}（下一轮复查是否出字）"
    return 0
  fi
  return 1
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
