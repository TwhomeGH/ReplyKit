import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import socket_stress


class FakeSocket:
    def __init__(self, chunks):
        self.chunks = list(chunks)

    def recv(self, _bufsize, _flags=0, /):
        if not self.chunks:
            return b""
        return self.chunks.pop(0)


class SocketStressTests(unittest.TestCase):
    def test_probe_message_is_newline_delimited_json(self):
        message = socket_stress.probe_message("token", 4)
        self.assertTrue(message.endswith(b"\n"))
        payload = json.loads(message.decode("utf-8"))
        self.assertEqual(payload["type"], "probe")
        self.assertEqual(payload["id"], "token-xxxx")

    def test_read_line_preserves_split_chunks(self):
        sock = FakeSocket([b'{"type":"probeAck",', b'"id":"x"}\nnext\n'])
        buffer = bytearray()
        line = socket_stress.read_line(sock, buffer)
        self.assertEqual(line, b'{"type":"probeAck","id":"x"}')
        self.assertEqual(bytes(buffer), b"next\n")

    def test_percentile_handles_empty_and_bounds(self):
        self.assertEqual(socket_stress.percentile([], 0.95), 0.0)
        self.assertEqual(socket_stress.percentile([1.0, 2.0, 3.0], 0.0), 1.0)
        self.assertEqual(socket_stress.percentile([1.0, 2.0, 3.0], 1.0), 3.0)

    def test_percentile_p95_is_near_upper_band(self):
        values = [float(index) for index in range(1, 101)]
        self.assertEqual(socket_stress.percentile(values, 0.95), 95.0)


if __name__ == "__main__":
    unittest.main()
