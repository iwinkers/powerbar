#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
mini 端局域网电量接收服务。
监听 0.0.0.0:8765，接收另一台 Mac（MacBook）推送的电池电量，写入 remote.json，
供小电表主 App 的采集器读取并入小组件快照。

接口：
  POST /battery   body: {"name": "MacBook", "level": 87, "isCharging": true}
                  level 可为 null（读不到时）；updatedAt 由服务端按收到时刻写入。
  GET  /health    返回 {"ok": true}，用于排查连通性。

仅面向家庭局域网，未做鉴权。
"""

import json
import os
import sys
import tempfile
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = 8765
DATA_DIR = os.path.expanduser("~/Library/Application Support/PowerBar")
REMOTE_FILE = os.path.join(DATA_DIR, "remote.json")


def write_remote(payload: dict) -> None:
    os.makedirs(DATA_DIR, exist_ok=True)
    record = {
        "name": payload.get("name") or "MacBook",
        "level": payload.get("level"),
        "isCharging": bool(payload.get("isCharging", False)),
        "updatedAt": datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds"),
    }
    # 原子写入：临时文件 + 重命名，避免读到半写文件
    fd, tmp = tempfile.mkstemp(dir=DATA_DIR, prefix="remote.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(record, f, ensure_ascii=False)
        os.replace(tmp, REMOTE_FILE)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


class Handler(BaseHTTPRequestHandler):
    def _send(self, code: int, body: dict) -> None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path.rstrip("/") == "/health":
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self) -> None:
        if self.path.rstrip("/") != "/battery":
            self._send(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", 0) or 0)
            raw = self.rfile.read(length) if length else b"{}"
            payload = json.loads(raw.decode("utf-8") or "{}")
            level = payload.get("level")
            if level is not None:
                level = int(level)
                level = max(0, min(100, level))
            write_remote({"name": payload.get("name"), "level": level,
                           "isCharging": payload.get("isCharging")})
            self._send(200, {"ok": True})
        except Exception as exc:  # noqa: BLE001
            self._send(400, {"error": str(exc)})

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))


def main() -> None:
    os.makedirs(DATA_DIR, exist_ok=True)
    server = HTTPServer(("0.0.0.0", PORT), Handler)
    sys.stderr.write("remote battery server listening on 0.0.0.0:%d\n" % PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
