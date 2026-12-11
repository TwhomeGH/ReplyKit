#!/usr/bin/env python3
"""對本機 ReplyKit SocketServer 做 loopback 壓力測試。

這個工具只使用標準庫，從外部以 TCP 連線送入換行分隔 JSON，不需要修改 App。
它用來觀察 burst、慢速 client、黏包與多 client 時，SocketServer 是否仍能回應；
真正的排程與 queue 內部耗時仍以 App 的 `[SocketServerHealth]` / `[SocketQueue]`
日誌為準。

範例：
    python Scripts/socket_stress.py --port 9322 --clients 4 --messages 2000
    python Scripts/socket_stress.py --port 9322 --clients 1 --messages 5000 --payload-bytes 8192 --no-read
    python Scripts/socket_stress.py --port 9322 --clients 8 --messages 500 --rate 200
"""

from __future__ import annotations

import argparse
import json
import socket
import statistics
import threading
import time
from dataclasses import dataclass, field
from typing import Protocol


@dataclass
class Stats:
    sent: int = 0
    received: int = 0
    errors: int = 0
    latencies: list[float] = field(default_factory=list)
    lock: threading.Lock = field(default_factory=threading.Lock, repr=False)

    def add_sent(self) -> None:
        with self.lock:
            self.sent += 1

    def add_received(self, latency: float) -> None:
        with self.lock:
            self.received += 1
            self.latencies.append(latency)

    def add_error(self) -> None:
        with self.lock:
            self.errors += 1


def probe_message(token: str, payload_bytes: int) -> bytes:
    """建立一筆 probe 訊息；id 長度可用來放大單筆 payload。"""
    padding = "x" * max(0, payload_bytes)
    payload = {"type": "probe", "id": f"{token}-{padding}"}
    return (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")


class SocketReader(Protocol):
    """read_line 只需要 recv；測試可用假的 socket。"""

    def recv(self, bufsize: int, flags: int = 0, /) -> bytes: ...


def read_line(sock: SocketReader, buffer: bytearray) -> bytes:
    """從 socket 讀到一個換行，保留跨 recv 的尾段。"""
    while True:
        newline = buffer.find(b"\n")
        if newline >= 0:
            line = bytes(buffer[:newline])
            del buffer[: newline + 1]
            return line
        chunk = sock.recv(65536)
        if not chunk:
            raise ConnectionError("server closed the connection")
        buffer.extend(chunk)


def run_client(
    host: str,
    port: int,
    index: int,
    args: argparse.Namespace,
    stats: Stats,
    barrier: threading.Barrier,
) -> None:
    token = f"stress-{index}-{time.time_ns()}"
    try:
        with socket.create_connection((host, port), timeout=args.timeout) as sock:
            sock.settimeout(args.timeout)
            buffer = bytearray()
            barrier.wait(timeout=args.timeout)
            interval = 1.0 / args.rate if args.rate > 0 else 0.0
            for sequence in range(args.messages):
                message = probe_message(f"{token}-{sequence}", args.payload_bytes)
                started = time.perf_counter()
                sock.sendall(message)
                stats.add_sent()
                if not args.no_read:
                    line = read_line(sock, buffer)
                    if b"probeAck" not in line:
                        raise RuntimeError(f"unexpected response: {line[:120]!r}")
                    stats.add_received(time.perf_counter() - started)
                if interval:
                    time.sleep(interval)
    except Exception:
        stats.add_error()


def check_server(host: str, port: int, timeout: float) -> tuple[bool, float]:
    """用一條全新的連線確認 listener 仍然活著。"""
    started = time.perf_counter()
    try:
        with socket.create_connection((host, port), timeout=timeout) as sock:
            sock.settimeout(timeout)
            sock.sendall(probe_message("final-check", 0))
            line = read_line(sock, bytearray())
            return b"probeAck" in line, time.perf_counter() - started
    except Exception:
        return False, time.perf_counter() - started


def percentile(values: list[float], quantile: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    position = min(len(ordered) - 1, max(0, int(round((len(ordered) - 1) * quantile))))
    return ordered[position]


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9322)
    parser.add_argument("--clients", type=int, default=1)
    parser.add_argument("--messages", type=int, default=1000,
                        help="每個 client 送出的訊息數")
    parser.add_argument("--payload-bytes", type=int, default=0,
                        help="probe id 的額外填充長度，用來放大單筆訊息")
    parser.add_argument("--rate", type=float, default=0,
                        help="每個 client 每秒訊息數；0 表示不限速 burst")
    parser.add_argument("--no-read", action="store_true",
                        help="不讀取 server 回應，模擬慢速／不消費的 client")
    parser.add_argument("--timeout", type=float, default=5.0)
    parser.add_argument("--settle", type=float, default=0.5,
                        help="送出後等待多久再檢查 listener")
    parser.add_argument("--json", action="store_true", help="輸出 JSON")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.clients < 1 or args.messages < 1:
        raise SystemExit("clients 與 messages 必須大於 0")
    if args.payload_bytes < 0 or args.payload_bytes > 800_000:
        raise SystemExit("payload-bytes 必須在 0..800000")

    stats = Stats()
    barrier = threading.Barrier(args.clients)
    threads = [
        threading.Thread(
            target=run_client,
            args=(args.host, args.port, index, args, stats, barrier),
            daemon=True,
        )
        for index in range(args.clients)
    ]
    started = time.perf_counter()
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    elapsed = time.perf_counter() - started

    time.sleep(max(0, args.settle))
    alive, probe_elapsed = check_server(args.host, args.port, args.timeout)

    with stats.lock:
        latencies = list(stats.latencies)
        sent, received, errors = stats.sent, stats.received, stats.errors

    report = {
        "host": args.host,
        "port": args.port,
        "clients": args.clients,
        "messages_per_client": args.messages,
        "payload_bytes": args.payload_bytes,
        "no_read": args.no_read,
        "elapsed_seconds": round(elapsed, 3),
        "sent": sent,
        "received": received,
        "errors": errors,
        "send_rate_per_second": round(sent / elapsed, 1) if elapsed > 0 else 0,
        "latency_p50_ms": round(percentile(latencies, 0.50) * 1000, 2),
        "latency_p95_ms": round(percentile(latencies, 0.95) * 1000, 2),
        "latency_max_ms": round(max(latencies, default=0) * 1000, 2),
        "server_alive": alive,
        "final_probe_ms": round(probe_elapsed * 1000, 2),
    }

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print("Socket stress summary")
        for key, value in report.items():
            print(f"{key}: {value}")

    return 0 if errors == 0 and alive else 1


if __name__ == "__main__":
    raise SystemExit(main())
