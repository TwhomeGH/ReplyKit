#!/usr/bin/env python3
"""檢查 motion fixture 場次的 A1／A2 證據。

這支工具只讀診斷 log，不修改 App 或錄影：
- A1：SCK 是否出現 `captureTimeSources{displayTime=...}`；ReplayKit 是否仍為 unknown。
- A2：`[CaptureAge]` 是否有 samples／contentAgeDropped／clockMissing／flush。
- 另外列出 FrameRateRegime、CaptureStopTail 與 ContentSyncAudit 的 ageSkew。

範例：
    python Scripts/verify_content_age.py diagnostic.txt
    python Scripts/verify_content_age.py diagnostic.txt --expect-source sck --json

    --source 是 --expect-source 的舊別名；來源一律先從 log 自動判別，
    這個參數只做預期來源比對，不會拿來挑選要解析的行。
"""

from __future__ import annotations

import argparse
import json
import re
from dataclasses import dataclass, field


CAPTURE_SOURCES = re.compile(r"captureTimeSources\{([^}]*)\}")
AGE_SUMMARY = re.compile(
    r"\[CaptureAge\].*?samples=(\d+)\s+contentAgeDropped=(\d+)\s+"
    r"threshold=([0-9.]+)\s+lastAge=(\S+)\s+maxAge=(\S+)\s+"
    r"clockMissing=(\d+)\s+pending=(\d+)\s+flushes=(\d+)")
FRAME_REGIME = re.compile(
    r"\[FrameRateRegime\] source=(\w+) event=summary state=(\w+).*?"
    r"sourceFPS=([0-9.]+) outputFPS=([0-9.]+) ratio=([0-9.]+)")
STOP_TAIL = re.compile(r"\[CaptureStopTail\].*?audioTailSeconds=(\S+).*?verdict=(\w+)")
AGE_SKEW = re.compile(r"\[ContentSyncAudit\].*?ageSkew\{[^}]*mean=([-0-9.]+).*?max=([-0-9.]+)")


@dataclass
class CaptureAge:
    samples: int
    contentAgeDropped: int
    threshold: float
    lastAge: float | None
    maxAge: float | None
    clockMissing: int
    pending: int
    flushes: int

    def as_dict(self) -> dict[str, object]:
        return {
            "samples": self.samples,
            "contentAgeDropped": self.contentAgeDropped,
            "threshold": self.threshold,
            "lastAge": self.lastAge,
            "maxAge": self.maxAge,
            "clockMissing": self.clockMissing,
            "pending": self.pending,
            "flushes": self.flushes,
        }


@dataclass
class Report:
    source: str = "unknown"
    capture_time_sources: dict[str, int] = field(default_factory=dict)
    capture_age: CaptureAge | None = None
    age_events: dict[str, int] = field(default_factory=dict)
    frame_regimes: list[dict[str, object]] = field(default_factory=list)
    stop_tail: dict[str, str] | None = None
    age_skew_mean: float | None = None
    age_skew_max: float | None = None


def number(value: str) -> float | None:
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def source_from_line(line: str) -> str | None:
    if "backend=screenCaptureKit" in line or "source=ScreenCaptureKit" in line:
        return "screenCaptureKit"
    if "backend=replayKit" in line or "source=ReplayKit" in line:
        return "replayKit"
    return None


def parse(text: str) -> Report:
    report = Report()
    current_source = "unknown"
    for line in text.splitlines():
        new_source = source_from_line(line)
        if new_source and new_source != current_source:
            current_source = new_source
            report.source = new_source
            # 同一份 log 可能先 ReplayKit、後 SCK；只保留最後一段的證據。
            report.capture_time_sources.clear()
            report.capture_age = None
            report.age_events.clear()
            report.frame_regimes.clear()
            report.stop_tail = None
            report.age_skew_mean = None
            report.age_skew_max = None

        if new_source and new_source != current_source:
            continue

        match = CAPTURE_SOURCES.search(line)
        if match:
            for part in match.group(1).split():
                key, _, value = part.partition("=")
                if value.isdigit():
                    report.capture_time_sources[key] = max(
                        report.capture_time_sources.get(key, 0), int(value))

        match = AGE_SUMMARY.search(line)
        if match:
            report.capture_age = CaptureAge(
                samples=int(match.group(1)),
                contentAgeDropped=int(match.group(2)),
                threshold=float(match.group(3)),
                lastAge=number(match.group(4)),
                maxAge=number(match.group(5)),
                clockMissing=int(match.group(6)),
                pending=int(match.group(7)),
                flushes=int(match.group(8)),
            )
        if "[CaptureAge]" in line:
            if "event=contentAgeDrop" in line:
                report.age_events["contentAgeDrop"] = report.age_events.get("contentAgeDrop", 0) + 1
            if "event=flush" in line:
                report.age_events["flush"] = report.age_events.get("flush", 0) + 1

        match = FRAME_REGIME.search(line)
        if match:
            report.frame_regimes.append({
                "source": match.group(1),
                "state": match.group(2),
                "sourceFPS": float(match.group(3)),
                "outputFPS": float(match.group(4)),
                "ratio": float(match.group(5)),
            })

        match = STOP_TAIL.search(line)
        if match:
            report.stop_tail = {"audioTailSeconds": match.group(1), "verdict": match.group(2)}

        match = AGE_SKEW.search(line)
        if match:
            report.age_skew_mean = number(match.group(1))
            report.age_skew_max = number(match.group(2))
    return report


def evaluate(report: Report, expected_source: str) -> list[str]:
    warnings: list[str] = []
    if expected_source != "auto" and report.source != expected_source:
        warnings.append(f"來源不符：預期 {expected_source}，log 是 {report.source}")

    display_time = report.capture_time_sources.get("displayTime", 0)
    unknown = report.capture_time_sources.get("unknown", 0)
    if report.source == "screenCaptureKit":
        if display_time == 0:
            warnings.append("A1：SCK 沒有 displayTime，抓幀時間仍缺失")
        if unknown:
            warnings.append(f"A1：SCK 仍有 {unknown} 個 unknown captureTime")
    elif report.source == "replayKit":
        if display_time == 0:
            warnings.append("A1：ReplayKit 仍是 unknown，不能宣稱抓幀時間已驗證")
    else:
        warnings.append("找不到來源；可能不是有效的擷取 log")

    age = report.capture_age
    if report.source == "screenCaptureKit":
        if age is None:
            warnings.append("A2：SCK 沒有 [CaptureAge] 摘要")
        else:
            if age.clockMissing:
                warnings.append(f"A2：clockMissing={age.clockMissing}，內容年齡樣本不完整")
            if age.maxAge is not None and age.maxAge > age.threshold and age.contentAgeDropped == 0:
                warnings.append("A2：maxAge 超過門檻但 contentAgeDropped=0，檢查暖機或判斷路徑")

    for regime in report.frame_regimes[-3:]:
        if regime["state"] == "degraded":
            warnings.append(f"FrameRateRegime degraded：source={regime['sourceFPS']} output={regime['outputFPS']}")

    if report.stop_tail and report.stop_tail["verdict"] not in ("withinOneSecond", "unknown"):
        warnings.append(f"StopTail：{report.stop_tail['verdict']} ({report.stop_tail['audioTailSeconds']}s)")
    return warnings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("log", help="診斷 log 路徑")
    parser.add_argument("--expect-source", "--source", dest="expect_source",
                        choices=["auto", "sck", "replaykit"], default="auto",
                        help="只比對預期來源；實際來源由 log 自動判別")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    expected = {"sck": "screenCaptureKit", "replaykit": "replayKit"}.get(
        args.expect_source, "auto")
    with open(args.log, "r", encoding="utf-8", errors="replace") as handle:
        report = parse(handle.read())
    warnings = evaluate(report, expected)

    payload = {
        "log": args.log,
        "source": report.source,
        "captureTimeSources": report.capture_time_sources,
        "captureAge": report.capture_age.as_dict() if report.capture_age else None,
        "ageEvents": report.age_events,
        "frameRegimes": report.frame_regimes[-5:],
        "stopTail": report.stop_tail,
        "ageSkewMean": report.age_skew_mean,
        "ageSkewMax": report.age_skew_max,
        "warnings": warnings,
    }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        print(f"source: {report.source}")
        print(f"captureTimeSources: {report.capture_time_sources}")
        print(f"captureAge: {report.capture_age}")
        print(f"ageEvents: {report.age_events}")
        print(f"frameRegime: {report.frame_regimes[-1] if report.frame_regimes else 'none'}")
        print(f"stopTail: {report.stop_tail}")
        print(f"ageSkew mean/max: {report.age_skew_mean} / {report.age_skew_max}")
        if warnings:
            print("warnings:")
            for warning in warnings:
                print(f"  - {warning}")
        else:
            print("warnings: none")
    return 1 if warnings and args.expect_source != "auto" and any(w.startswith("A1") or w.startswith("A2") for w in warnings) else 0


if __name__ == "__main__":
    raise SystemExit(main())
