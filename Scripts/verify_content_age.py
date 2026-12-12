#!/usr/bin/env python3
"""檢查 motion fixture 場次的 A1／A2 證據。

這支工具只讀診斷 log，不修改 App 或錄影：
- A1：SCK 是否出現 `captureTimeSources{displayTime=...}`；ReplayKit 是否仍為 unknown。
- A2：`[CaptureAge]` 是否有 samples／contentAgeDropped／clockMissing／flush。
- 另外列出 FrameRateRegime、CaptureStopTail 與 ContentSyncAudit 的 ageSkew。

範例：
    python Scripts/verify_content_age.py diagnostic.txt
    python Scripts/verify_content_age.py diagnostic.txt --expect-source sck --json
    python Scripts/verify_content_age.py diagnostic.txt --html
    # 省略 PATH 時固定覆寫 Artifacts/content-age/dashboard.html；
    # 需要另存時才指定 --html report.html。

    --source 是 --expect-source 的舊別名；來源一律先從 log 自動判別，
    這個參數只做預期來源比對，不會拿來挑選要解析的行。
"""

from __future__ import annotations

import argparse
import datetime
import html
import json
import pathlib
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
BUILD_INFO = re.compile(r"\[BuildInfo\]\s*([^：:]+)[：:]\s*(.+)")
VIDEO_CALLBACKS = re.compile(
    r"\[CaptureCallbacks\].*?video\{[^}]*?maxCallbackGapSeconds=([0-9.]+).*?"
    r"gapsOver500ms=(\d+).*?gapsOver2s=(\d+)")


DEFAULT_HTML = pathlib.Path(__file__).resolve().parents[1] / "Artifacts" / "content-age" / "dashboard.html"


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
    build_info: dict[str, str] = field(default_factory=dict)
    video_gaps: dict[str, float] | None = None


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
            report.video_gaps = None

        if new_source and new_source != current_source:
            continue

        match = BUILD_INFO.search(line)
        if match:
            report.build_info[match.group(1).strip()] = match.group(2).strip()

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

        match = VIDEO_CALLBACKS.search(line)
        if match:
            report.video_gaps = {
                "maxCallbackGapSeconds": float(match.group(1)),
                "gapsOver500ms": int(match.group(2)),
                "gapsOver2s": int(match.group(3)),
            }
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


def status_for(report: Report) -> dict[str, tuple[str, str, str]]:
    """回傳 dashboard 各區塊的 (標籤, 說明, tone)；資料不足不偽裝通過。"""
    display_time = report.capture_time_sources.get("displayTime", 0)
    unknown = report.capture_time_sources.get("unknown", 0)
    if report.source == "screenCaptureKit":
        if display_time == 0:
            a1 = ("FAIL", "SCK 沒有 displayTime，抓幀時間仍缺失", "fail")
        elif unknown:
            a1 = ("WARN", f"有 displayTime，但仍有 {unknown} 個 unknown", "warn")
        else:
            a1 = ("PASS", f"displayTime={display_time}，unknown=0", "pass")
    elif report.source == "replayKit":
        if display_time:
            a1 = ("WARN", "ReplayKit 有 displayTime；仍需確認是否真的是抓幀時間", "warn")
        else:
            a1 = ("未證明", "ReplayKit 仍是 unknown；A1 尚未驗證", "unknown")
    else:
        a1 = ("資料不足", "找不到可辨識的擷取來源", "unknown")

    age = report.capture_age
    if age is None:
        a2 = ("資料不足", "沒有 [CaptureAge] 摘要", "unknown")
    elif age.clockMissing:
        a2 = ("WARN", f"clockMissing={age.clockMissing}，內容年齡樣本不完整", "warn")
    elif age.maxAge is not None and age.maxAge > age.threshold and age.contentAgeDropped == 0:
        a2 = ("WARN", "maxAge 超過門檻但 contentAgeDropped=0", "warn")
    elif age.contentAgeDropped:
        a2 = ("PASS", f"samples={age.samples}，已丟棄 {age.contentAgeDropped} 張 stale", "pass")
    else:
        a2 = ("PASS", f"samples={age.samples}，maxAge={age.maxAge}", "pass")

    if not report.frame_regimes:
        rate = ("資料不足", "沒有 FrameRateRegime", "unknown")
    else:
        last = report.frame_regimes[-1]
        if last["state"] == "degraded":
            rate = ("WARN", f"degraded source={last['sourceFPS']} output={last['outputFPS']}", "warn")
        else:
            rate = ("PASS", f"{last['state']} source={last['sourceFPS']} output={last['outputFPS']}", "pass")

    if report.stop_tail is None:
        stop = ("資料不足", "沒有 [CaptureStopTail]", "unknown")
    elif report.stop_tail["verdict"] == "withinOneSecond":
        stop = ("PASS", "尾端在 1 秒容差內", "pass")
    elif report.stop_tail["verdict"] == "unknown":
        stop = ("未證明", "尾端 verdict=unknown", "unknown")
    else:
        stop = ("FAIL", f"verdict={report.stop_tail['verdict']}", "fail")

    if report.age_skew_max is None:
        skew = ("資料不足", "沒有 ageSkew", "unknown")
    elif report.age_skew_max > 0.100:
        skew = ("WARN", f"ageSkew max={report.age_skew_max:.3f}s", "warn")
    else:
        skew = ("PASS", f"ageSkew max={report.age_skew_max:.3f}s", "pass")

    gaps = report.video_gaps
    if gaps is None:
        video_gap = ("資料不足", "沒有 CaptureCallbacks video 缺口", "unknown")
    elif gaps["gapsOver2s"] or gaps["maxCallbackGapSeconds"] > 2.0:
        video_gap = ("WARN", f"max={gaps['maxCallbackGapSeconds']:.3f}s，>2s={int(gaps['gapsOver2s'])}", "warn")
    else:
        video_gap = ("PASS", f"max={gaps['maxCallbackGapSeconds']:.3f}s，>500ms={int(gaps['gapsOver500ms'])}", "pass")

    return {"A1": a1, "A2": a2, "rate": rate, "stop": stop, "skew": skew, "videoGap": video_gap}


def overall_status(statuses: dict[str, tuple[str, str, str]]) -> tuple[str, str]:
    tones = [value[2] for value in statuses.values()]
    if "fail" in tones:
        return ("FAIL", "有項目失敗，先修正再重跑")
    if "warn" in tones:
        return ("WARN", "有項目需要判讀；不要直接當成通過")
    if "unknown" in tones:
        return ("資料不足", "有些項目沒有足夠資料")
    return ("PASS", "所有可檢查項目通過")


def build_payload(report: Report, log_path: str, warnings: list[str]) -> dict[str, object]:
    return {
        "log": log_path,
        "generatedAt": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "source": report.source,
        "buildInfo": report.build_info,
        "captureTimeSources": report.capture_time_sources,
        "captureAge": report.capture_age.as_dict() if report.capture_age else None,
        "ageEvents": report.age_events,
        "frameRegimes": report.frame_regimes[-5:],
        "stopTail": report.stop_tail,
        "ageSkewMean": report.age_skew_mean,
        "ageSkewMax": report.age_skew_max,
        "videoGaps": report.video_gaps,
        "warnings": warnings,
    }


def _esc(value: object) -> str:
    return html.escape(str(value), quote=True)


def _badge(label: str, tone: str) -> str:
    return f'<span class="badge {tone}">{_esc(label)}</span>'


def _value(value: object, suffix: str = "") -> str:
    return "—" if value is None else f"{_esc(value)}{suffix}"


def render_html(payload: dict[str, object]) -> str:
    """把 verify 結果轉成無外部依賴的單頁 dashboard。"""
    # 由 payload 重建最小 Report，讓 status_for 與 CLI 使用同一套判讀。
    report = Report(source=str(payload.get("source", "unknown")))
    report.capture_time_sources = dict(payload.get("captureTimeSources") or {})
    age_data = payload.get("captureAge")
    if isinstance(age_data, dict):
        report.capture_age = CaptureAge(
            samples=int(age_data["samples"]),
            contentAgeDropped=int(age_data["contentAgeDropped"]),
            threshold=float(age_data["threshold"]),
            lastAge=age_data.get("lastAge"),
            maxAge=age_data.get("maxAge"),
            clockMissing=int(age_data["clockMissing"]),
            pending=int(age_data["pending"]),
            flushes=int(age_data["flushes"]),
        )
    report.frame_regimes = list(payload.get("frameRegimes") or [])
    report.stop_tail = payload.get("stopTail")
    report.age_skew_mean = payload.get("ageSkewMean")
    report.age_skew_max = payload.get("ageSkewMax")
    report.video_gaps = payload.get("videoGaps")
    statuses = status_for(report)
    overall, overall_note = overall_status(statuses)

    build_rows = "".join(
        f"<tr><th>{_esc(key)}</th><td>{_esc(value)}</td></tr>"
        for key, value in sorted((payload.get("buildInfo") or {}).items()))
    source_rows = "".join(
        f"<tr><th>{_esc(key)}</th><td>{_esc(value)}</td></tr>"
        for key, value in sorted((payload.get("captureTimeSources") or {}).items()))
    age = payload.get("captureAge") or {}
    age_rows = "".join(
        f"<tr><th>{_esc(key)}</th><td>{_value(age.get(key))}</td></tr>"
        for key in ("samples", "contentAgeDropped", "threshold", "lastAge", "maxAge",
                    "clockMissing", "pending", "flushes")) if isinstance(age, dict) else ""
    regime_rows = "".join(
        f"<tr><td>{_esc(item.get('source'))}</td><td>{_esc(item.get('state'))}</td>"
        f"<td>{_value(item.get('sourceFPS'))}</td><td>{_value(item.get('outputFPS'))}</td>"
        f"<td>{_value(item.get('ratio'))}</td></tr>"
        for item in (payload.get("frameRegimes") or []))
    gaps = payload.get("videoGaps") or {}
    gap_rows = "".join(
        f"<tr><th>{_esc(key)}</th><td>{_value(gaps.get(key))}</td></tr>"
        for key in ("maxCallbackGapSeconds", "gapsOver500ms", "gapsOver2s")) if isinstance(gaps, dict) else ""
    card_entries = (
        ("A1 抓幀時間", statuses["A1"]),
        ("A2 內容年齡", statuses["A2"]),
        ("FrameRateRegime", statuses["rate"]),
        ("StopTail", statuses["stop"]),
        ("ageSkew", statuses["skew"]),
        ("Video callback gap", statuses["videoGap"]),
    )
    cards = "".join(
        f'<article class="card"><div class="card-head"><h2>{_esc(name)}</h2>{_badge(label, tone)}</div>'
        f'<p>{_esc(detail)}</p></article>'
        for name, (label, detail, tone) in card_entries
    )
    # warnings 可能只包含 CLI 判讀；把 dashboard 卡片上的 WARN／FAIL 也列進來，
    # 避免出現「整體 WARN 但 Warnings 空白」的矛盾。
    issues = list(payload.get("warnings") or [])
    for name, (_label, detail, tone) in card_entries:
        if tone in ("warn", "fail") and detail not in issues:
            issues.append(f"{name}：{detail}")
    warning_rows = "".join(f"<li>{_esc(item)}</li>" for item in issues)
    data_json = html.escape(json.dumps(payload, ensure_ascii=False, indent=2))
    return f"""<!doctype html>
<html lang="zh-Hant">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ReplyKit Motion 驗收 Dashboard</title>
<style>
:root {{ color-scheme: dark; --bg:#0d1117; --card:#161b22; --ink:#e6edf3; --muted:#9aa4b2; --line:#2a3038; }}
* {{ box-sizing: border-box; }}
body {{ margin:0; background:var(--bg); color:var(--ink); font:14px/1.55 system-ui,-apple-system,"Segoe UI",sans-serif; }}
main {{ max-width:1180px; margin:0 auto; padding:24px; }}
header h1 {{ margin:0 0 4px; font-size:24px; }}
header p {{ margin:0; color:var(--muted); }}
.summary {{ display:flex; gap:16px; align-items:center; margin:20px 0; padding:18px; background:var(--card); border:1px solid var(--line); border-radius:12px; }}
.summary .badge {{ font-size:16px; }}
.grid {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(280px,1fr)); gap:14px; }}
.card {{ background:var(--card); border:1px solid var(--line); border-radius:12px; padding:14px; }}
.card-head {{ display:flex; justify-content:space-between; gap:10px; align-items:center; }}
.card h2 {{ font-size:14px; margin:0; }}
.card p {{ margin:8px 0 0; color:var(--muted); }}
.badge {{ display:inline-block; padding:4px 9px; border-radius:999px; font-size:12px; font-weight:700; white-space:nowrap; }}
.pass {{ background:#123b2a; color:#8ff0b8; }}
.warn {{ background:#3d2b0d; color:#ffd58a; }}
.fail {{ background:#42191c; color:#ffb4b4; }}
.unknown {{ background:#242a35; color:#c4ccd8; }}
table {{ width:100%; border-collapse:collapse; margin-top:10px; }}
th,td {{ text-align:left; border-top:1px solid var(--line); padding:7px 8px; vertical-align:top; }}
th {{ width:42%; color:var(--muted); font-weight:600; }}
section {{ margin-top:22px; }}
section h2 {{ font-size:17px; margin:0 0 8px; }}
ul {{ margin:8px 0 0; padding-left:22px; }}
details {{ margin-top:14px; }}
pre {{ overflow:auto; background:var(--card); border:1px solid var(--line); padding:12px; border-radius:10px; font-size:12px; }}
footer {{ margin-top:24px; color:var(--muted); font-size:12px; }}
</style>
</head>
<body>
<main>
<header>
<h1>ReplyKit Motion 驗收 Dashboard</h1>
<p>來源：{_esc(payload.get("source", "unknown"))} · log：{_esc(payload.get("log", ""))} · 產生：{_esc(payload.get("generatedAt", ""))}</p>
</header>
<div class="summary">{_badge(overall, "pass" if overall == "PASS" else "warn" if overall in ("WARN", "資料不足") else "fail")}<strong>{_esc(overall_note)}</strong></div>
<div class="grid">{cards}</div>
<section><h2>BuildInfo</h2>{f'<table>{build_rows}</table>' if build_rows else '<p>沒有 BuildInfo。</p>'}</section>
<section><h2>Capture time sources</h2>{f'<table>{source_rows}</table>' if source_rows else '<p>沒有 captureTimeSources。</p>'}</section>
<section><h2>CaptureAge</h2>{f'<table>{age_rows}</table>' if age_rows else '<p>沒有 [CaptureAge] 摘要。</p>'}</section>
<section><h2>FrameRateRegime（最近 5 筆）</h2>{f'<table><thead><tr><th>source</th><th>state</th><th>sourceFPS</th><th>outputFPS</th><th>ratio</th></tr></thead><tbody>{regime_rows}</tbody></table>' if regime_rows else '<p>沒有 FrameRateRegime。</p>'}</section>
<section><h2>Video callback gap</h2>{f'<table>{gap_rows}</table>' if gap_rows else '<p>沒有 CaptureCallbacks video 摘要；這不代表沒有 gap。</p>'}</section>
<section><h2>Warnings</h2>{f'<ul>{warning_rows}</ul>' if warning_rows else '<p>沒有 warnings。</p>'}</section>
<details><summary>原始 payload</summary><pre>{data_json}</pre></details>
<footer>這是 dashboard，不是即時監控；缺少資料以「資料不足」呈現。</footer>
</main>
</body>
</html>
"""


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("log", help="診斷 log 路徑")
    parser.add_argument("--expect-source", "--source", dest="expect_source",
                        choices=["auto", "sck", "replaykit"], default="auto",
                        help="只比對預期來源；實際來源由 log 自動判別")
    parser.add_argument("--json", action="store_true")
    parser.add_argument(
        "--html",
        nargs="?",
        const=str(DEFAULT_HTML),
        metavar="PATH",
        help="輸出單頁 HTML dashboard；省略 PATH 時覆寫固定 Artifacts/content-age/dashboard.html",
    )
    args = parser.parse_args()

    expected = {"sck": "screenCaptureKit", "replaykit": "replayKit"}.get(
        args.expect_source, "auto")
    with open(args.log, "r", encoding="utf-8", errors="replace") as handle:
        report = parse(handle.read())
    warnings = evaluate(report, expected)

    payload = build_payload(report, args.log, warnings)
    if args.html:
        target = pathlib.Path(args.html)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(render_html(payload), encoding="utf-8")
        print(f"html: {target}")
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
