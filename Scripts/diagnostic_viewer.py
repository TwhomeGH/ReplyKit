#!/usr/bin/env python3
"""ReplyKit 診斷日誌本機檢視器。

把 `diagnostic-*.txt` 依 `[Tag]`、session 與嚴重度拆開，提供可搜尋的
本機網頁；不依賴外部套件，也不會上傳日誌。

用法:
    python Scripts/diagnostic_viewer.py "E:\\Video5\\crash-symbols\\diagnostic-....txt"
    python Scripts/diagnostic_viewer.py <log.txt> --port 8766 --no-browser
"""

from __future__ import annotations

import argparse
import errno
import json
import re
import sys
import webbrowser
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent
TEMPLATE = ROOT / "diagnostic_viewer.html"
DEFAULT_PORT = 8766

TIMESTAMP = re.compile(
    r"^(?:(?P<prefix>[A-Za-z][A-Za-z0-9_]*):)?\s*"
    r"(?P<time>\d{4}/\d{2}/\d{2}\s+"
    r"(?:(?:凌晨|清晨|早晨|早上|上午|中午|下午|傍晚|晚上|深夜)\s*)?"
    r"\d{1,2}:\d{2}:\d{2}(?:\.\d+)?):\s*(?P<body>.*)$"
)
LOCAL_TIMESTAMP = re.compile(
    r"^(\d{4})/(\d{1,2})/(\d{1,2})\s+"
    r"(?:(凌晨|清晨|早晨|早上|上午|中午|下午|傍晚|晚上|深夜)\s*)?"
    r"(\d{1,2}):(\d{2}):(\d{2})(?:\.(\d+))?$"
)
TAG = re.compile(r"\[([^\[\]]+)\]")
SESSION = re.compile(r"\bsession=([0-9A-Fa-f-]{8,}|[A-Za-z0-9_.-]+)")
FIELD = re.compile(r"(?<![A-Za-z0-9_.-])([A-Za-z_][A-Za-z0-9_.-]*)([={])")
SOURCE_PREFIX = re.compile(r"^(?:liveApp|ReplyKit|HaishinKit):\s*")
ERROR_WORDS = re.compile(
    r"\b(failed|failure|fatal|panic|crash|jetsam|watchdog|abort|exception)\b",
    re.IGNORECASE,
)
WARN_WORDS = re.compile(
    r"(\[!\]|warning|memory\.warning|save failed|incomplete|"
    r"syncState=(drifting|jumped)|lastError=(?!none\b|0\b)\S+)",
    re.IGNORECASE,
)


@dataclass
class LogLine:
    number: int
    time: str
    category: str
    severity: str
    session: str | None
    message: str
    fields: dict[str, str] = field(default_factory=dict)
    epoch_ms: int | None = None
    origin: str = "main"

    def as_dict(self) -> dict:
        return {
            "n": self.number,
            "time": self.time,
            "category": self.category,
            "severity": self.severity,
            "session": self.session,
            "message": self.message,
            "fields": self.fields,
            "epoch": self.epoch_ms,
            "origin": self.origin,
        }


def _matching(text: str, start: int, opening: str, closing: str) -> int:
    """回傳與 start 配對的右括號位置；找不到時回傳 -1。"""
    depth = 0
    quote: str | None = None
    index = start
    while index < len(text):
        char = text[index]
        if quote:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
        elif char in "\"'":
            quote = char
        elif char == opening:
            depth += 1
        elif char == closing:
            depth -= 1
            if depth == 0:
                return index
        index += 1
    return -1


def parse_fields(text: str, prefix: str = "") -> dict[str, str]:
    """解析一般與巢狀 key=value、key{...}、key[...]。

    巢狀葉節點以點號表示，例如 `encoderHealth.filtered=11`；原始巢狀字串
    同時保留在上一層欄位（過長時截斷），讓舊的欄位展開仍能顯示內容。
    """
    result: dict[str, str] = {}
    cursor = 0
    while cursor < len(text):
        match = FIELD.search(text, cursor)
        if not match:
            break
        key = match.group(1)
        delimiter = match.group(2)
        full_key = f"{prefix}.{key}" if prefix else key
        if delimiter == "{":
            position = match.end() - 1
            end = _matching(text, position, "{", "}")
            if end < 0:
                cursor = match.end()
                continue
            raw = text[position:end + 1]
            result[full_key] = raw[:160] + ("…" if len(raw) > 160 else "")
            for nested_key, nested_value in parse_fields(raw[1:-1], full_key).items():
                result.setdefault(nested_key, nested_value)
            cursor = end + 1
            continue
        position = match.end()
        if position < len(text) and text[position] in "{[":
            opening = text[position]
            closing = "}" if opening == "{" else "]"
            end = _matching(text, position, opening, closing)
            if end < 0:
                cursor = position + 1
                continue
            raw = text[position:end + 1]
            result[full_key] = raw[:160] + ("…" if len(raw) > 160 else "")
            inner = parse_fields(raw[1:-1], full_key)
            for nested_key, nested_value in inner.items():
                result.setdefault(nested_key, nested_value)
            cursor = end + 1
            continue
        end = position
        while end < len(text) and not text[end].isspace() and text[end] not in ",)]}":
            end += 1
        value = text[position:end]
        if len(value) <= 160:
            result[full_key] = value
        cursor = max(end, position + 1)
    return result


def classify_severity(message: str) -> str:
    """只把真正的失敗與警示拉出來。

    `failed=0`、`lastError=none`、累積的 `dropped=1` 都不是錯誤；
    後者只代表總數，應該在欄位裡看，不該讓整段後續紀錄都變紅。
    """
    lowered = message.lower()
    for match in ERROR_WORDS.finditer(lowered):
        word = match.group(1)
        suffix = lowered[match.end():]
        value_match = re.match(r"\s*=\s*([^\s]+)", suffix)
        if value_match and value_match.group(1) in {"0", "none", "false", "no"}:
            continue
        return "error"
    for match in re.finditer(r"\berror\s*=\s*([^\s]+)", lowered):
        value = match.group(1)
        if value not in {"none", "0", "false", "no"}:
            return "error"
    if WARN_WORDS.search(lowered):
        return "warn"
    return "info"


def parse_local_timestamp(text: str) -> int | None:
    """把日誌的本地時間字串轉成 epoch 毫秒。

    日誌使用 `2026/11/26 晚上9:35:11` 這類中文時段，不是 ISO 8601；
    直接丟給 `datetime.fromisoformat` 會失敗，時間範圍篩選也會靜默失效。
    """
    match = LOCAL_TIMESTAMP.match(text.strip())
    if not match:
        return None
    year, month, day, period, hour_text, minute_text, second_text, fraction = match.groups()
    hour = int(hour_text)
    if period in {"下午", "傍晚"} and hour < 12:
        hour += 12
    elif period in {"晚上", "深夜"}:
        if hour == 12:
            hour = 0
        elif hour < 12:
            hour += 12
    elif period == "中午" and hour < 11:
        hour += 12
    elif period in {"凌晨", "清晨", "早晨", "早上", "上午"} and hour == 12:
        hour = 0
    try:
        epoch_ms = int(datetime(
            int(year), int(month), int(day),
            hour, int(minute_text), int(second_text),
        ).timestamp() * 1000)
        if fraction:
            epoch_ms += int(float("0." + fraction) * 1000)
        return epoch_ms
    except (ValueError, OSError):
        return None


def parse_line(number: int, raw: str) -> LogLine:
    raw = raw.rstrip("\r\n")
    match = TIMESTAMP.match(raw)
    origin = "main"
    if match:
        time_text, body = match.group("time"), match.group("body")
        if match.group("prefix") == "UseESocket" or body.startswith("ReplyKit:"):
            origin = "extension"
    else:
        time_text, body = "", raw

    body = SOURCE_PREFIX.sub("", body, count=1).lstrip()
    # 舊格式先移除 liveApp:，再處理 ReplyKit／HaishinKit 前綴。
    if body.startswith("liveApp:"):
        body = body[len("liveApp:"):].lstrip()

    tag = TAG.search(body)
    category = tag.group(1) if tag else "Other"
    if not time_text and body.startswith("[BuildInfo]"):
        category = "BuildInfo"

    session_match = SESSION.search(body)
    session = session_match.group(1) if session_match else None
    if session and session.lower() in {"none", "unknown", "null", "nil"}:
        session = None

    fields = parse_fields(body)
    # 只留下合理大小的值；parse_fields 已將巢狀葉節點保留為短字串。
    fields = {key: value for key, value in fields.items() if len(value) <= 161}

    return LogLine(
        number=number,
        time=time_text,
        category=category,
        severity=classify_severity(body),
        session=session,
        message=body,
        fields=fields,
        epoch_ms=parse_local_timestamp(time_text),
        origin=origin,
    )


def parse_log(path: Path) -> list[LogLine]:
    text = path.read_text(encoding="utf-8-sig", errors="replace")
    return [parse_line(index + 1, line) for index, line in enumerate(text.splitlines())]


def summarize(path: Path, lines: list[LogLine]) -> dict:
    categories = Counter(line.category for line in lines)
    sessions = sorted({line.session for line in lines if line.session})
    times = [line.time for line in lines if line.time]
    epochs = [line.epoch_ms for line in lines if line.epoch_ms is not None]
    latest_line = max(
        (line for line in lines if line.epoch_ms is not None),
        key=lambda line: line.epoch_ms or 0,
        default=None,
    )
    warnings = sum(1 for line in lines if line.severity == "warn")
    errors = sum(1 for line in lines if line.severity == "error")
    return {
        "file": str(path),
        "range": f"{times[0]} ～ {times[-1]}" if times else "無時間戳",
        "lines": len(lines),
        "earliest": min(epochs) if epochs else None,
        "latest": max(epochs) if epochs else None,
        "latestTime": latest_line.time if latest_line else None,
        "categories": [
            {"name": name, "count": count}
            for name, count in categories.most_common()
        ],
        "sessions": sessions,
        "warn": warnings,
        "error": errors,
    }


def filter_indices(
    lines: list[LogLine], *, category: str = "", severity: str = "",
    session: str = "", search: str = "", from_ms: int = 0, to_ms: int = 0,
) -> list[int]:
    """依可見篩選與時間範圍回傳符合的原始索引。"""
    result: list[int] = []
    for index, line in enumerate(lines):
        if category and line.category != category:
            continue
        if severity and line.severity != severity:
            continue
        if session and line.session != session:
            continue
        if from_ms and (line.epoch_ms is None or line.epoch_ms < from_ms):
            continue
        if to_ms and (line.epoch_ms is None or line.epoch_ms > to_ms):
            continue
        if search:
            haystack = " ".join(
                [line.message, line.category, line.session or ""]
                + [f"{key}={value}" for key, value in line.fields.items()]
            ).lower()
            if search not in haystack:
                continue
        result.append(index)
    return result


def _number(fields: dict[str, str], key: str) -> float | None:
    text = fields.get(key)
    if text is None:
        return None
    try:
        value = float(text.rstrip("，。,"))
    except (TypeError, ValueError):
        return None
    return value if value == value else None  # 排除 NaN


def build_sessions(lines: list[LogLine]) -> list[dict]:
    """依 session 彙整時間窗、行數、來源與警示數，供總表使用。"""
    groups: dict[str, list[LogLine]] = {}
    for line in lines:
        if line.session:
            groups.setdefault(line.session, []).append(line)
    result: list[dict] = []
    for session, items in groups.items():
        epochs = [item.epoch_ms for item in items if item.epoch_ms is not None]
        joined = " ".join(item.message for item in items)
        backend = "unknown"
        if "ReplayKit" in joined or "ReplayVideo" in joined or "replayKit" in joined:
            backend = "ReplayKit"
        if "screenCaptureKit" in joined or "ScreenCaptureKit" in joined:
            backend = "ScreenCaptureKit"
        result.append({
            "id": session,
            "backend": backend,
            "start": min(epochs) if epochs else None,
            "end": max(epochs) if epochs else None,
            "lines": len(items),
            "warn": sum(1 for item in items if item.severity == "warn"),
            "error": sum(1 for item in items if item.severity == "error"),
            "categories": Counter(item.category for item in items).most_common(5),
        })
    result.sort(key=lambda item: item["start"] or 0)
    return result


def build_dashboard(lines: list[LogLine]) -> dict:
    """從長日誌抽取可比較的管線摘要與分桶時間序列。"""
    import math

    epochs = [line.epoch_ms for line in lines if line.epoch_ms is not None]
    earliest = min(epochs) if epochs else None
    latest = max(epochs) if epochs else None
    span = (latest - earliest) if earliest is not None and latest is not None else 0
    bucket_ms = max(1000, int(math.ceil(span / 360 / 1000)) * 1000) if span else 1000
    points: dict[int, dict] = {}

    replay = {
        "snapshots": 0, "paths": Counter(), "failedMax": 0, "inFlightMax": 0,
        "busyMax": 0.0, "submitMsMax": 0.0, "preparationMsMax": 0.0,
        "consecutiveDropsMax": 0, "submittedTotal": 0, "completedTotal": 0,
        "resets": 0, "lastSubmitted": 0, "lastCompleted": 0, "lastFailed": 0,
    }
    vt = {
        "snapshots": 0, "healthStates": Counter(), "pressureStates": Counter(),
        "failedMax": 0, "droppedMax": 0, "filteredMax": 0,
        "sessionChangedMax": 0, "maxWaitMs": 0.0, "elapsedMinMs": None,
        "elapsedMaxMs": None, "lastSubmitted": 0, "lastDelivered": 0,
    }
    sck = {"snapshots": 0, "failedMax": 0, "poolExhaustedMax": 0,
           "meanMsMax": 0.0, "maxMsMax": 0.0}
    frame = {"snapshots": 0, "states": Counter(), "minSourceFPS": None,
             "maxSourceFPS": None, "minOutputFPS": None, "maxOutputFPS": None,
             "lastState": None, "lastSourceFPS": None, "lastOutputFPS": None}
    audio = {"snapshots": 0, "lastMixedBlocks": 0, "lastAppZero": None,
             "lastMicZero": None, "lastMixedZero": None, "lastMixedRMS": None}
    gpu_events: list[dict] = []
    gpu_failures = 0
    gpu_rebuilds = 0
    previous_replay: dict[str, float] = {}
    previous_vt_submitted: float | None = None
    previous_vt_delivered: float | None = None

    def point(line: LogLine) -> dict:
        bucket = (line.epoch_ms or 0) // bucket_ms * bucket_ms
        return points.setdefault(bucket, {"t": bucket})

    for line in lines:
        fields = line.fields
        category = line.category
        message = line.message
        if category == "ReplayVideoProcessing" and line.epoch_ms is not None:
            path = fields.get("path", "")
            if path == "metal":
                replay["snapshots"] += 1
                replay["paths"][path] += 1
                submitted = _number(fields, "submitted")
                completed = _number(fields, "completed")
                failed = _number(fields, "failed")
                in_flight = _number(fields, "inFlight")
                busy = _number(fields, "busyPercent")
                submit_ms = _number(fields, "submitToCompletionMs")
                prep_ms = _number(fields, "preparationMs")
                drops = _number(fields, "consecutiveDrops")
                if submitted is not None:
                    replay_key = "submitted"
                    prev = previous_replay.get(replay_key)
                    if prev is not None and submitted < prev:
                        replay["resets"] += 1
                    replay["submittedTotal"] += int(
                        submitted if prev is None else (submitted - prev if submitted >= prev else submitted))
                    previous_replay[replay_key] = submitted
                    replay["lastSubmitted"] = int(submitted)
                if completed is not None:
                    completed_key = "completed"
                    prev = previous_replay.get(completed_key)
                    replay["completedTotal"] += int(
                        completed if prev is None else (completed - prev if completed >= prev else completed))
                    previous_replay[completed_key] = completed
                    replay["lastCompleted"] = int(completed)
                if failed is not None:
                    replay["failedMax"] = max(replay["failedMax"], int(failed))
                    replay["lastFailed"] = int(failed)
                if in_flight is not None:
                    replay["inFlightMax"] = max(replay["inFlightMax"], int(in_flight))
                if busy is not None:
                    replay["busyMax"] = max(replay["busyMax"], busy)
                if submit_ms is not None:
                    replay["submitMsMax"] = max(replay["submitMsMax"], submit_ms)
                if prep_ms is not None:
                    replay["preparationMsMax"] = max(replay["preparationMsMax"], prep_ms)
                if drops is not None:
                    replay["consecutiveDropsMax"] = max(replay["consecutiveDropsMax"], int(drops))
                item = point(line)
                for key, value in (("replaySubmitted", submitted), ("replayCompleted", completed),
                                   ("replayFailed", failed), ("replayInFlight", in_flight),
                                   ("replayBusyPercent", busy), ("replaySubmitMs", submit_ms),
                                   ("replayPreparationMs", prep_ms)):
                    if value is not None:
                        item[key] = value
        elif "VideoQueue publish=" in message and line.epoch_ms is not None:
            vt["snapshots"] += 1
            state = fields.get("encoderHealth.state")
            pressure = fields.get("encoderPressure.state")
            if state:
                vt["healthStates"][state] += 1
            if pressure:
                vt["pressureStates"][pressure] += 1
            failed = _number(fields, "encoderHealth.failed")
            dropped = _number(fields, "encoderHealth.dropped")
            filtered = _number(fields, "encoderHealth.filtered")
            session_changed = _number(fields, "encoder.encoderSessionChanged")
            max_wait = _number(fields, "encoderPressure.maxWaitMs")
            elapsed = _number(fields, "encoderPressure.elapsedMs")
            submitted = _number(fields, "encoder.encoderSubmitted")
            delivered = _number(fields, "encoder.encoderDelivered")
            if failed is not None:
                vt["failedMax"] = max(vt["failedMax"], int(failed))
            if dropped is not None:
                vt["droppedMax"] = max(vt["droppedMax"], int(dropped))
            if filtered is not None:
                vt["filteredMax"] = max(vt["filteredMax"], int(filtered))
            if session_changed is not None:
                vt["sessionChangedMax"] = max(vt["sessionChangedMax"], int(session_changed))
            if max_wait is not None:
                vt["maxWaitMs"] = max(vt["maxWaitMs"], max_wait)
            if elapsed is not None:
                vt["elapsedMinMs"] = elapsed if vt["elapsedMinMs"] is None else min(vt["elapsedMinMs"], elapsed)
                vt["elapsedMaxMs"] = elapsed if vt["elapsedMaxMs"] is None else max(vt["elapsedMaxMs"], elapsed)
            if submitted is not None:
                if previous_vt_submitted is not None and submitted < previous_vt_submitted:
                    pass
                vt["lastSubmitted"] = int(submitted)
                previous_vt_submitted = submitted
            if delivered is not None:
                vt["lastDelivered"] = int(delivered)
                previous_vt_delivered = delivered
            item = point(line)
            for key, value in (("vtFailed", failed), ("vtDropped", dropped), ("vtFiltered", filtered),
                               ("vtSessionChanged", session_changed), ("vtMaxWaitMs", max_wait),
                               ("vtElapsedMs", elapsed), ("vtSubmitted", submitted),
                               ("vtDelivered", delivered)):
                if value is not None:
                    item[key] = value
            prefix = "vtMain" if line.origin == "main" else "vtExtension"
            for key, value in (("Failed", failed), ("Filtered", filtered),
                               ("MaxWaitMs", max_wait), ("ElapsedMs", elapsed)):
                if value is not None:
                    item[prefix + key] = value
        elif category == "CaptureVideoProcessing" and line.epoch_ms is not None:
            sck["snapshots"] += 1
            failed = _number(fields, "failed")
            pool = _number(fields, "poolExhausted")
            mean_ms = _number(fields, "meanMs")
            max_ms = _number(fields, "maxMs")
            if failed is not None:
                sck["failedMax"] = max(sck["failedMax"], int(failed))
            if pool is not None:
                sck["poolExhaustedMax"] = max(sck["poolExhaustedMax"], int(pool))
            if mean_ms is not None:
                sck["meanMsMax"] = max(sck["meanMsMax"], mean_ms)
            if max_ms is not None:
                sck["maxMsMax"] = max(sck["maxMsMax"], max_ms)
            item = point(line)
            for key, value in (("sckFailed", failed), ("sckPoolExhausted", pool),
                               ("sckMeanMs", mean_ms), ("sckMaxMs", max_ms)):
                if value is not None:
                    item[key] = value
        elif category == "FrameRateRegime" and line.epoch_ms is not None:
            frame["snapshots"] += 1
            state = fields.get("state")
            source_fps = _number(fields, "sourceFPS")
            output_fps = _number(fields, "outputFPS")
            if state:
                frame["states"][state] += 1
                frame["lastState"] = state
            if source_fps is not None:
                frame["minSourceFPS"] = source_fps if frame["minSourceFPS"] is None else min(frame["minSourceFPS"], source_fps)
                frame["maxSourceFPS"] = source_fps if frame["maxSourceFPS"] is None else max(frame["maxSourceFPS"], source_fps)
                frame["lastSourceFPS"] = source_fps
            if output_fps is not None:
                frame["minOutputFPS"] = output_fps if frame["minOutputFPS"] is None else min(frame["minOutputFPS"], output_fps)
                frame["maxOutputFPS"] = output_fps if frame["maxOutputFPS"] is None else max(frame["maxOutputFPS"], output_fps)
                frame["lastOutputFPS"] = output_fps
            item = point(line)
            if source_fps is not None:
                item["sourceFPS"] = source_fps
            if output_fps is not None:
                item["outputFPS"] = output_fps
        elif category == "CaptureAudioPipeline" and line.epoch_ms is not None:
            audio["snapshots"] += 1
            mixed = _number(fields, "mixed")
            app_zero = _number(fields, "meters.app.zero")
            mic_zero = _number(fields, "meters.mic.zero")
            mixed_zero = _number(fields, "meters.mixed.zero")
            if mixed is not None:
                audio["lastMixedBlocks"] = int(mixed)
            if app_zero is not None:
                audio["lastAppZero"] = int(app_zero)
            if mic_zero is not None:
                audio["lastMicZero"] = int(mic_zero)
            if mixed_zero is not None:
                audio["lastMixedZero"] = int(mixed_zero)
            rms = re.search(r"\brms=\[([^\]]+)\]", message)
            if rms:
                try:
                    values = [float(part.strip()) for part in rms.group(1).split(",")]
                    audio["lastMixedRMS"] = values
                except ValueError:
                    pass
            item = point(line)
            for key, value in (("audioMixedBlocks", mixed), ("audioMixedZero", mixed_zero)):
                if value is not None:
                    item[key] = value
        if "Metal 失敗" in message or "GPU Rotator]" in message and "失敗" in message:
            gpu_failures += 1
            if "連續失敗" in message or "重建管線" in message:
                gpu_rebuilds += 1
            if len(gpu_events) < 60:
                gpu_events.append({
                    "n": line.number, "time": line.time, "epoch": line.epoch_ms,
                    "origin": line.origin, "message": message[:320],
                })
            if line.epoch_ms is not None:
                item = point(line)
                item["gpuFailures"] = item.get("gpuFailures", 0) + 1

    # Counter 重設時 submitted/completed 的差值可能為負；上面的累計已處理 resets。
    vt_by_origin: dict[str, dict] = {}
    for origin in ("main", "extension"):
        stats = {
            "snapshots": 0, "healthStates": Counter(), "pressureStates": Counter(),
            "failedMax": 0, "droppedMax": 0, "filteredMax": 0,
            "sessionChangedMax": 0, "maxWaitMs": 0.0, "elapsedMinMs": None,
            "elapsedMaxMs": None, "lastSubmitted": 0, "lastDelivered": 0,
        }
        for line in lines:
            if line.origin != origin or "VideoQueue publish=" not in line.message:
                continue
            stats["snapshots"] += 1
            fields = line.fields
            state = fields.get("encoderHealth.state")
            pressure = fields.get("encoderPressure.state")
            if state:
                stats["healthStates"][state] += 1
            if pressure:
                stats["pressureStates"][pressure] += 1
            for name, field, mode in (
                ("failedMax", "encoderHealth.failed", "max"),
                ("droppedMax", "encoderHealth.dropped", "max"),
                ("filteredMax", "encoderHealth.filtered", "max"),
                ("sessionChangedMax", "encoder.encoderSessionChanged", "max"),
            ):
                value = _number(fields, field)
                if value is not None:
                    stats[name] = max(stats[name], int(value))
            max_wait = _number(fields, "encoderPressure.maxWaitMs")
            elapsed = _number(fields, "encoderPressure.elapsedMs")
            if max_wait is not None:
                stats["maxWaitMs"] = max(stats["maxWaitMs"], max_wait)
            if elapsed is not None:
                stats["elapsedMinMs"] = elapsed if stats["elapsedMinMs"] is None else min(stats["elapsedMinMs"], elapsed)
                stats["elapsedMaxMs"] = elapsed if stats["elapsedMaxMs"] is None else max(stats["elapsedMaxMs"], elapsed)
            submitted = _number(fields, "encoder.encoderSubmitted")
            delivered = _number(fields, "encoder.encoderDelivered")
            if submitted is not None:
                stats["lastSubmitted"] = int(submitted)
            if delivered is not None:
                stats["lastDelivered"] = int(delivered)
        vt_by_origin[origin] = dict(
            stats, healthStates=dict(stats["healthStates"]),
            pressureStates=dict(stats["pressureStates"]))

    def clean_summary() -> dict:
        return {
            "replay": dict(replay, paths=dict(replay["paths"])),
            "vt": dict(vt, healthStates=dict(vt["healthStates"]),
                       pressureStates=dict(vt["pressureStates"])),
            "vtByOrigin": vt_by_origin,
            "sck": sck,
            "frameRate": dict(frame, states=dict(frame["states"])),
            "audio": audio,
            "gpu": {"failures": gpu_failures, "rebuilds": gpu_rebuilds,
                    "events": gpu_events[:30]},
            "backends": {
                "ReplayKit": sum(1 for line in lines if "ReplayKit" in line.message or "ReplayVideo" in line.message),
                "ScreenCaptureKit": sum(1 for line in lines if "ScreenCaptureKit" in line.message or "screenCaptureKit" in line.message),
            },
        }

    return {
        "earliest": earliest,
        "latest": latest,
        "bucketMs": bucket_ms,
        "series": [points[key] for key in sorted(points)],
        "sessions": build_sessions(lines),
        "summary": clean_summary(),
    }


class ViewerHandler(BaseHTTPRequestHandler):
    lines: list[LogLine] = []
    summary: dict = {}
    dashboard: dict = {}

    def log_message(self, format: str, *args) -> None:  # noqa: A002,A003
        # 避免每個 API 請求都洗版；真正錯誤仍可從主控台看到。
        return

    def send_json(self, value: dict, status: int = 200) -> None:
        body = json.dumps(value, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_html(self) -> None:
        try:
            body = TEMPLATE.read_bytes()
        except OSError as error:
            self.send_error(500, f"找不到 diagnostic_viewer.html: {error}")
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        if parsed.path in ("/", "/index.html"):
            self.send_html()
            return
        if parsed.path == "/favicon.ico":
            self.send_response(204)
            self.end_headers()
            return
        if parsed.path == "/api/summary":
            self.send_json(self.summary)
            return
        if parsed.path == "/api/dashboard":
            self.send_json(self.dashboard)
            return
        if parsed.path == "/api/lines":
            self.handle_lines(parse_qs(parsed.query))
            return
        self.send_error(404)

    def handle_lines(self, query: dict[str, list[str]]) -> None:
        def first(name: str) -> str:
            return (query.get(name) or [""])[0]

        category = first("category")
        severity = first("severity")
        session = first("session")
        search = first("q").lower()
        order = "desc" if first("order") == "desc" else "asc"
        try:
            offset = max(0, int(first("offset") or "0"))
            limit = min(1000, max(1, int(first("limit") or "300")))
            context = min(10, max(0, int(first("context") or "0")))
            from_ms = max(0, int(first("from") or "0"))
            to_ms = max(0, int(first("to") or "0"))
        except ValueError:
            self.send_json({"error": "offset/limit/context/from/to 必須是整數"}, 400)
            return

        matched_indices = filter_indices(
            self.lines,
            category=category,
            severity=severity,
            session=session,
            search=search,
            from_ms=from_ms,
            to_ms=to_ms,
        )
        if order == "desc":
            matched_indices.reverse()
        page_matches = matched_indices[offset:offset + limit]
        page = page_with_context(
            self.lines, matched_indices, offset, limit, context, order
        )
        self.send_json({
            "total": len(matched_indices),
            "offset": offset,
            "limit": limit,
            "context": context,
            "order": order,
            "from": from_ms,
            "to": to_ms,
            "matchCount": len(page_matches),
            "lineCount": len(page),
            "hasMore": offset + len(page_matches) < len(matched_indices),
            "lines": [dict(line.as_dict(), isMatch=is_match) for line, is_match in page],
        })


def page_with_context(lines: list[LogLine], matched: list[int],
                      offset: int, limit: int, context: int,
                      order: str = "asc") -> list[tuple[LogLine, bool]]:
    """回傳本頁符合行與其前後鄰近行；is_match 為 True 表示真正符合篩選。"""
    page = matched[offset:offset + limit]
    wanted = set(page)
    indices: set[int] = set()
    for index in page:
        start = max(0, index - context)
        end = min(len(lines), index + context + 1)
        indices.update(range(start, end))
    ordered = sorted(indices, reverse=(order == "desc"))
    return [(lines[index], index in wanted) for index in ordered]


def bind_server(host: str, start_port: int, attempts: int = 20) -> ThreadingHTTPServer:
    """綁定指定 port；使用中時往下一個 port 嘗試，不讓小工具開不起來。"""
    last_error: OSError | None = None
    for offset in range(attempts):
        candidate = 0 if start_port == 0 else start_port + offset
        try:
            server = ThreadingHTTPServer((host, candidate), ViewerHandler)
            if offset:
                print(f"Port {start_port} 已被使用，改用 {server.server_address[1]}。")
            return server
        except OSError as error:
            last_error = error
            # Windows 對已占用 port 可能回 WinError 10013（WSAEACCES），
            # 而不是 Unix 常見的 EADDRINUSE。
            in_use = error.errno in (errno.EADDRINUSE, errno.EACCES, 10048)
            in_use = in_use or getattr(error, "winerror", None) == 10013
            if start_port == 0 or not in_use:
                raise
    raise SystemExit(
        f"Port {start_port}～{start_port + attempts - 1} 都無法使用：{last_error}"
    )


def serve(path: Path, host: str, port: int, open_browser: bool) -> None:
    if not path.is_file():
        raise SystemExit(f"找不到日誌檔：{path}")
    lines = parse_log(path)
    ViewerHandler.lines = lines
    ViewerHandler.summary = summarize(path, lines)
    ViewerHandler.dashboard = build_dashboard(lines)
    template = TEMPLATE
    if not template.is_file():
        raise SystemExit(f"找不到網頁模板：{template}")

    server = bind_server(host, port)
    actual_port = server.server_address[1]
    url = f"http://{host}:{actual_port}/"
    print(f"診斷檢視器：{url}")
    print(f"檔案：{path}（{len(lines)} 行）")
    print("按 Ctrl+C 停止。")
    if open_browser:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止。")
    finally:
        server.server_close()


def main() -> None:
    if sys.platform == "win32":
        for stream in (sys.stdout, sys.stderr):
            reconfigure = getattr(stream, "reconfigure", None)
            if reconfigure is not None:
                reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description="ReplyKit 診斷日誌本機檢視器")
    parser.add_argument("log", type=Path, help="diagnostic-*.txt")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--no-browser", action="store_true", help="不要自動開啟瀏覽器")
    args = parser.parse_args()
    serve(args.log.expanduser(), args.host, args.port, not args.no_browser)


if __name__ == "__main__":
    main()
