#!/usr/bin/env python3
"""从 DoubaoIme 的 unified log 判断「会话里是否真的出字」。

判据（2026-12-11 日志倒查确认）：
  - CMIO ... kAudioDevicePropertyDeviceIsRunning is currently 1  → 开麦
  - 同 ... currently 0                                          → 关麦
  - (InputMethodKit) Inserting text                             → 真的上屏

一次会话 = 同线程的一次「开麦 → 关麦」。关麦后 TEXT_GRACE 秒内出现
Inserting text，即认定这次会话成功出字；否则算一次「开了麦却没出字」。

关键：没有会话时返回 sessions=0，调用方必须当成「用户没说话」而非故障。
旧判据（Clash 里有没有 audio-ime-ws）错在把「空闲」当成「故障」——
那是条按需连接，用户不说话时本来就不存在。

stdin : log show --style compact 的输出
stdout: 一行 JSON
"""
import json
import re
import sys
from datetime import datetime

# 出字可能晚于关麦（实测最长约 17 秒），留足窗口
TEXT_GRACE_SECONDS = 25
MAX_SESSIONS = 6

TS_RE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) ")
# 日志形如：2026-12-11 15:51:25.838 Df DoubaoIme[10318:20750f] ...
TID_RE = re.compile(r"DoubaoIme\[\d+:([0-9a-f]+)\]")
START_MARK = "kAudioDevicePropertyDeviceIsRunning is currently 1"
STOP_MARK = "kAudioDevicePropertyDeviceIsRunning is currently 0"
TEXT_MARK = "Inserting text"


def parse_ts(line):
    m = TS_RE.match(line)
    if not m:
        return None
    # 日志时间戳是本地时间、无时区；这里只算「同一次会话内的秒差」，不涉及时区换算
    try:
        return datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S.%f")
    except ValueError:
        return None


def main():
    # 按线程分组：同一线程的开麦/关麦才是一次会话，避免不同线程交叉误配
    open_at = {}   # tid -> datetime
    sessions = []  # (start, stop)
    texts = []
    for line in sys.stdin:
        t = parse_ts(line)
        if t is None:
            continue
        if TEXT_MARK in line:
            texts.append(t)
            continue
        tid_m = TID_RE.search(line)
        if not tid_m:
            continue
        tid = tid_m.group(1)
        if START_MARK in line:
            open_at[tid] = t
        elif STOP_MARK in line and tid in open_at:
            sessions.append((open_at.pop(tid), t))

    texts.sort()
    sessions.sort(key=lambda s: s[1])
    recent = sessions[-MAX_SESSIONS:]

    failed = 0
    details = []
    for start, stop in recent:
        got_text = any(stop <= t and (t - stop).total_seconds() <= TEXT_GRACE_SECONDS
                       for t in texts)
        if not got_text:
            failed += 1
        details.append({
            "start": start.strftime("%H:%M:%S"),
            "stop": stop.strftime("%H:%M:%S"),
            "out": bool(got_text),
        })

    # consecutive_failed: 从最近一次会话往前数，连续多少次没出字
    consecutive = 0
    for d in reversed(details):
        if d["out"]:
            break
        consecutive += 1

    print(json.dumps({
        "sessions": len(recent),
        "failed": failed,
        "consecutive_failed": consecutive,
        "details": details,
    }, ensure_ascii=False))


if __name__ == "__main__":
    main()
