import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import verify_content_age as verify


class VerifyContentAgeTests(unittest.TestCase):
    def test_parses_sck_display_time_and_age(self):
        text = "\n".join([
            "[CaptureSource] backend=screenCaptureKit session=x mode=stream",
            "[ContentSyncAudit] captureTime=hostTime captureHostTimeSamples=120 "
            "captureTimeSources{displayTime=120} ageSkew{count=10 mean=0.012 min=-0.010 max=0.050}",
            "[CaptureAge] session=x samples=120 contentAgeDropped=3 threshold=0.200 "
            "lastAge=0.010 maxAge=0.412 clockMissing=0 pending=0 flushes=1 "
            "lastFlush{dropped=3 lag=0.412 gap=0.100}",
            "[CaptureAge] session=x event=contentAgeDrop age=0.412 threshold=0.200",
            "[FrameRateRegime] source=ScreenCaptureKit event=summary state=normal "
            "sourceFPS=59.9 outputFPS=59.8 ratio=1.0 consecutiveLow=0 alerts=0",
            "[CaptureStopTail] session=x audioTailSeconds=-0.010 verdict=withinOneSecond",
        ])
        report = verify.parse(text)
        self.assertEqual(report.source, "screenCaptureKit")
        self.assertEqual(report.capture_time_sources, {"displayTime": 120})
        age = report.capture_age
        self.assertIsNotNone(age)
        if age is None:
            return
        self.assertEqual(age.contentAgeDropped, 3)
        self.assertEqual(report.age_events["contentAgeDrop"], 1)
        stop_tail = report.stop_tail
        self.assertIsNotNone(stop_tail)
        if stop_tail is None:
            return
        self.assertEqual(stop_tail["verdict"], "withinOneSecond")
        self.assertEqual(verify.evaluate(report, "screenCaptureKit"), [])

    def test_last_source_segment_wins(self):
        text = "\n".join([
            "[FrameRateRegime] source=ReplayKit event=summary state=normal "
            "sourceFPS=60 outputFPS=60 ratio=1.0",
            "[ContentSyncAudit] captureTime=sourcePTS captureTimeSources{unknown=99}",
            "[CaptureSource] backend=screenCaptureKit session=y mode=stream",
            "[ContentSyncAudit] captureTime=hostTime captureTimeSources{displayTime=10}",
        ])
        report = verify.parse(text)
        self.assertEqual(report.source, "screenCaptureKit")
        self.assertEqual(report.capture_time_sources, {"displayTime": 10})

    def test_replaykit_unknown_is_a1_warning(self):
        text = "[ContentSyncAudit] captureTime=sourcePTS captureTimeSources{unknown=20}"
        report = verify.parse(text)
        report.source = "replayKit"
        warnings = verify.evaluate(report, "replayKit")
        self.assertTrue(any(w.startswith("A1") for w in warnings))

    def test_build_info_video_gap_and_html_dashboard(self):
        text = "\n".join([
            "[BuildInfo] App commit：abc123",
            "[BuildInfo] 建置通道：分支測試",
            "[CaptureSource] backend=screenCaptureKit session=x mode=stream",
            "[ContentSyncAudit] captureTime=hostTime captureHostTimeSamples=120 "
            "captureTimeSources{displayTime=120} ageSkew{count=10 mean=0.012 min=-0.010 max=0.050}",
            "[CaptureAge] session=x samples=120 contentAgeDropped=3 threshold=0.200 "
            "lastAge=0.010 maxAge=0.412 clockMissing=0 pending=0 flushes=1",
            "[FrameRateRegime] source=ScreenCaptureKit event=summary state=normal "
            "sourceFPS=59.9 outputFPS=59.8 ratio=1.0",
            "[CaptureCallbacks] session=x video{callbacks=120 maxCallbackGapSeconds=2.590697 "
            "lastGapSeconds=0.010 gapsOver500ms=3 gapsOver2s=1 gapsOver5s=0}",
            "[CaptureStopTail] session=x audioTailSeconds=-0.010 verdict=withinOneSecond",
        ])
        report = verify.parse(text)
        self.assertEqual(report.build_info["App commit"], "abc123")
        self.assertEqual(report.video_gaps["gapsOver2s"], 1)
        payload = verify.build_payload(report, "sample.txt", verify.evaluate(report, "auto"))
        page = verify.render_html(payload)
        self.assertIn("A1 抓幀時間", page)
        self.assertIn("Video callback gap", page)
        self.assertIn("abc123", page)
        self.assertIn("WARN", page)
        self.assertNotIn("<script>", page)

    def test_default_html_is_stable_artifact_path(self):
        path = str(verify.DEFAULT_HTML).replace("\\", "/")
        self.assertTrue(path.endswith("/Artifacts/content-age/dashboard.html"))

    def test_html_escapes_log_path(self):
        report = verify.Report(source="unknown")
        page = verify.render_html(verify.build_payload(report, "<log>.txt", []))
        self.assertIn("&lt;log&gt;.txt", page)
        self.assertNotIn("<log>.txt", page)


if __name__ == "__main__":
    unittest.main()
