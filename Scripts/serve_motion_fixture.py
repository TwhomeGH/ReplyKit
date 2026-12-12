#!/usr/bin/env python3
"""啟動 ReplyKit motion fixture 的本機 HTTP 服務。

這支程式只負責把 `motion_fixture.html` 送到瀏覽器；它不是診斷工具，
也不讀取 diagnostic log。fixture 提供持續變化的畫面、時間碼、逐幀計數
與每秒一次的 1 kHz 嗶聲，讓 SCK／ReplayKit 有可辨識的內容可擷取。

擷取完成後，請用 `Scripts/verify_content_age.py` 分析 diagnostic log。
"""

from __future__ import annotations

import argparse
import functools
import http.server
import pathlib
import socketserver
import threading
import webbrowser


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:
        # 保留啟動訊息，避免滑鼠移動或長錄影把終端洗版。
        pass


def available_port(host: str, requested: int) -> int:
    """指定的 port 被占用時往上找下一個可用 port。"""
    for port in range(requested, requested + 20):
        with socketserver.TCPServer((host, port), QuietHandler, bind_and_activate=False) as probe:
            try:
                probe.server_bind()
                probe.server_activate()
                return port
            except OSError:
                continue
    raise OSError(f"找不到可用 port：{requested}..{requested + 19}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--no-browser", action="store_true")
    args = parser.parse_args()

    root = pathlib.Path(__file__).resolve().parent
    handler = functools.partial(QuietHandler, directory=str(root))
    port = available_port(args.host, args.port)
    server = http.server.ThreadingHTTPServer((args.host, port), handler)
    url = f"http://{args.host}:{port}/motion_fixture.html"
    print(f"Motion fixture server: {url}")
    print("用途：產生持續變化的測試畫面與嗶聲，不是診斷工具。")
    print("診斷：python Scripts/verify_content_age.py <diagnostic.txt>")
    print("操作：點一下開始，Space 暫停，F 全螢幕，R 重置。")
    if not args.no_browser:
        threading.Timer(0.4, lambda: webbrowser.open(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
