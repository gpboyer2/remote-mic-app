#!/bin/bash
# 从源码同步 remote-mic-watchdog 的运行时副本，并校验两者一致。
#
# 为什么是「复制 + 同步」而不是软链接：
#   软链接指向桌面源码时，launchd 的 LaunchAgent 执行会报 Operation not permitted
#   （退出码 126），看门狗会从安装那一刻起彻底停摆——2026-12-11 实测踩过。
#   运行时必须是实体副本；源码仍是唯一真相源，靠本脚本刷新 + 校验防漂移。
#
# 用法：
#   bash sync-source.sh            # 同步（源码 → 运行时副本）
#   bash sync-source.sh --check    # 只校验，不一致返回 1

set -u
SRC="$(cd "$(dirname "$0")" && pwd)"
BASE="$HOME/Library/Application Support/RemoteMicWatchdog"
FILES=(build.sh lib.sh watchdog.sh mute-guard.sh install-helper.sh uninstall-helper.sh CoreAudioDevice.swift probe.swift unmute.swift level.swift)
# 源文件 → 运行时目标（bin 下的工具路径不同）
declare -a PAIRS
for f in "${FILES[@]}"; do
  PAIRS+=("$SRC/$f|$BASE/$f")
done
PAIRS+=("$SRC/doubao-asr-check.py|$BASE/bin/doubao-asr-check.py")

check_only=0
[ "${1:-}" = "--check" ] && check_only=1

check_source_dir() {
  # .source-manifest 若记录了来源，校验当前源码路径一致，防止改错仓库
  local manifest="$BASE/.source-manifest" recorded
  [ -f "$manifest" ] || return 0
  recorded=$(sed -n 's/^source_dir=//p' "$manifest" | head -1)
  [ -z "$recorded" ] || [ "$recorded" = "$SRC" ]
}

fail=0
if ! check_source_dir; then
  echo "源码目录与已安装清单不符：manifest 指向别处，拒绝操作"
  exit 1
fi

for pair in "${PAIRS[@]}"; do
  src="${pair%%|*}" dst="${pair#*|}"
  if [ ! -f "$src" ]; then
    echo "缺失源码: $src"
    fail=1
    continue
  fi
  if [ "$check_only" -eq 1 ]; then
    if [ -L "$dst" ]; then
      echo "软链接（危险）: $dst"
      fail=1
    elif ! cmp -s "$src" "$dst"; then
      echo "不一致: $dst"
      fail=1
    fi
  else
    # 先删软链接再复制，避免写回源码
    [ -L "$dst" ] && /bin/rm -f "$dst"
    cp "$src" "$dst" || fail=1
    case "$dst" in
      *.sh) chmod 755 "$dst" ;;
      *.py) chmod 644 "$dst" ;;
    esac
  fi
done

if [ "$check_only" -eq 1 ]; then
  if [ "$fail" -eq 0 ]; then
    echo "OK: 运行时副本与源码一致"
  fi
  exit "$fail"
fi

printf 'source_dir=%s\nsynced_at=%s\n' "$SRC" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "$BASE/.source-manifest"
if [ "$fail" -eq 0 ]; then
  echo "OK: 已从源码同步 $((${#PAIRS[@]})) 个文件到运行时目录"
fi
exit "$fail"
