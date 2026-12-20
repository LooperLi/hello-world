#!/usr/bin/env python3
"""对 server/server.py 做端到端协议冒烟测试（仅用标准库）。"""

from __future__ import annotations

import hashlib
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import quote

ROOT = Path(__file__).resolve().parent.parent
SERVER = ROOT / "server" / "server.py"
TOKEN = "test-token-123"


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(port: int, method: str, path: str, body: bytes | None = None, headers: dict | None = None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        response = conn.getresponse()
        data = response.read()
        return response.status, data
    finally:
        conn.close()


def request_json(port: int, method: str, path: str, payload: dict | None = None, token: str | None = TOKEN):
    headers = {}
    body = None
    if payload is not None:
        body = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if token is not None:
        headers["X-Upload-Token"] = token
    status, data = request(port, method, path, body, headers)
    parsed = None
    if data:
        try:
            parsed = json.loads(data.decode("utf-8"))
        except ValueError:
            parsed = data.decode("utf-8", errors="replace")
    return status, parsed


def wait_ready(port: int, proc: subprocess.Popen, timeout: float = 15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("server exited early: " + proc.stderr.read().decode("utf-8", errors="replace"))
        try:
            status, data = request_json(port, "GET", "/api/health", token=None)
            if status == 200 and data == {"ok": True}:
                return
        except OSError:
            pass
        time.sleep(0.2)
    raise RuntimeError("server did not become ready")


def put_chunk(port: int, upload_id: str, offset: int, chunk: bytes):
    status, data = request(
        port,
        "PUT",
        f"/api/uploads/{upload_id}/chunks?offset={offset}",
        body=chunk,
        headers={
            "X-Upload-Token": TOKEN,
            "Content-Type": "application/octet-stream",
            "Content-Length": str(len(chunk)),
        },
    )
    return status, json.loads(data.decode("utf-8")) if data else None


def main() -> int:
    port = free_port()
    # 用工作区内的临时目录，避免被运行环境的沙箱限制。
    directory = ROOT / ".smoke-tmp"
    shutil.rmtree(directory, ignore_errors=True)
    directory.mkdir(parents=True, exist_ok=True)
    upload_dir = directory / "uploads"
    proc = subprocess.Popen(
        [
            sys.executable,
            str(SERVER),
            "--host",
            "127.0.0.1",
            "--port",
            str(port),
            "--dir",
            str(upload_dir),
            "--token",
            TOKEN,
            "--quiet",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    try:
        wait_ready(port, proc)
        print("1. health ok")

        status, _ = request_json(port, "POST", "/api/uploads", {"id": "x"}, token=None)
        assert status == 401, f"expected 401 without token, got {status}"
        print("2. token auth ok")

        status, _ = request_json(port, "POST", "/api/uploads", {"id": "x"}, token="wrong")
        assert status == 401, f"expected 401 with wrong token, got {status}"

        # --- 正常上传（分 3 片） ---
        content = os.urandom(300_000)
        size = len(content)
        chunk_size = 100_000
        upload_id = "smoke-upload-001"
        init = {
            "id": upload_id,
            "fileName": "照片 test?.jpg",
            "mimeType": "image/jpeg",
            "size": size,
            "chunkSize": chunk_size,
        }
        status, data = request_json(port, "POST", "/api/uploads", init)
        assert status == 200 and data["received"] == 0 and data["size"] == size, (status, data)
        assert data["completed"] is False
        print("3. init ok, sanitized fileName =", data["fileName"])

        # 第一片
        status, data = put_chunk(port, upload_id, 0, content[:chunk_size])
        assert status == 200 and data["received"] == chunk_size, (status, data)

        # 重复 offset -> 409，并带 received
        status, data = put_chunk(port, upload_id, 0, content[:chunk_size])
        assert status == 409 and data["received"] == chunk_size, (status, data)
        print("4. offset conflict -> 409 with received ok")

        # 未完成时 complete -> 409
        status, data = request_json(port, "POST", f"/api/uploads/{upload_id}/complete", {}, token=TOKEN)
        assert status == 409 and data["received"] == chunk_size, (status, data)

        # 模拟 App 重新连接：再 init 应返回已收到的偏移
        status, data = request_json(port, "POST", "/api/uploads", init)
        assert status == 200 and data["received"] == chunk_size, (status, data)
        print("5. resume init returns received ok")

        # 续传剩余两片
        offset = chunk_size
        while offset < size:
            part = content[offset : offset + chunk_size]
            status, data = put_chunk(port, upload_id, offset, part)
            assert status == 200 and data["received"] == offset + len(part), (status, data)
            offset += len(part)
        print("6. remaining chunks ok")

        status, data = request_json(port, "POST", f"/api/uploads/{upload_id}/complete", {}, token=TOKEN)
        assert status == 200 and data["completed"] is True, (status, data)
        final_name = data["fileName"]
        final_path = upload_dir / final_name
        assert final_path.exists(), final_path
        assert hashlib.sha256(final_path.read_bytes()).hexdigest() == hashlib.sha256(content).hexdigest()
        assert "?" not in final_name and "/" not in final_name
        print("7. complete + sha256 verify ok ->", final_name)

        # 已完成再 init / complete 都幂等
        status, data = request_json(port, "POST", "/api/uploads", init)
        assert status == 200 and data["completed"] is True and data["fileName"] == final_name, (status, data)
        status, data = request_json(port, "POST", f"/api/uploads/{upload_id}/complete", {}, token=TOKEN)
        assert status == 200 and data["fileName"] == final_name, (status, data)

        # GET 状态
        status, data = request_json(port, "GET", f"/api/uploads/{upload_id}")
        assert status == 200 and data["completed"] is True and data["received"] == size, (status, data)
        print("8. idempotent complete + status ok")

        # 模拟分片写到一半连接断开：服务器必须丢弃未完成字节，重试同 offset 仍成功
        upload_id3 = "smoke-upload-trunc"
        content3 = b"0123456789"
        init3 = {
            "id": upload_id3,
            "fileName": "trunc.bin",
            "mimeType": "application/octet-stream",
            "size": len(content3),
            "chunkSize": len(content3),
        }
        status, data = request_json(port, "POST", "/api/uploads", init3)
        assert status == 200, (status, data)
        raw = socket.create_connection(("127.0.0.1", port), timeout=10)
        head = (
            f"PUT /api/uploads/{upload_id3}/chunks?offset=0 HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"X-Upload-Token: {TOKEN}\r\n"
            f"Content-Length: {len(content3)}\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("ascii")
        raw.sendall(head + content3[:3])
        raw.close()
        time.sleep(0.5)
        status, data = put_chunk(port, upload_id3, 0, content3)
        assert status == 200 and data["received"] == len(content3), (status, data)
        status, data = request_json(port, "POST", f"/api/uploads/{upload_id3}/complete", {}, token=TOKEN)
        assert status == 200, (status, data)
        assert (upload_dir / data["fileName"]).read_bytes() == content3
        print("9b. truncated chunk rollback ok")

        # 同名文件 -> 自动重命名
        upload_id2 = "smoke-upload-002"
        init2 = dict(init, id=upload_id2, size=5, chunkSize=5)
        status, data = request_json(port, "POST", "/api/uploads", init2)
        assert status == 200, (status, data)
        status, data = put_chunk(port, upload_id2, 0, b"12345")
        assert status == 200, (status, data)
        status, data = request_json(port, "POST", f"/api/uploads/{upload_id2}/complete", {}, token=TOKEN)
        assert status == 200 and data["fileName"] != final_name, (status, data)
        name2 = data["fileName"]
        assert (upload_dir / name2).exists()
        print("9. unique filename ok ->", name2)

        # 会话不存在
        status, data = request_json(port, "GET", "/api/uploads/does-not-exist")
        assert status == 404, (status, data)

        # 非法 ID
        status, data = request_json(port, "GET", "/api/uploads/bad%20id")
        assert status in (400, 404), (status, data)

        # 删除会话
        status, data = request_json(port, "DELETE", f"/api/uploads/{upload_id2}")
        assert status == 200 and data == {"ok": True}, (status, data)
        assert not (upload_dir / name2).exists(), f"file {name2} should be deleted"
        status, data = request_json(port, "GET", f"/api/uploads/{upload_id2}")
        assert status == 404, (status, data)
        print("10. delete ok")

        # 网页上传页面（无需令牌）
        status, body = request(port, "GET", "/")
        assert status == 200 and "<html" in body.decode("utf-8").lower(), status
        assert "照片视频上传" in body.decode("utf-8")
        status, body = request(port, "GET", "/manifest.webmanifest")
        assert status == 200 and b"short_name" in body, status
        status, body = request(port, "GET", "/icon.png")
        assert status == 200 and body[:8] == b"\x89PNG\r\n\x1a\n", status
        print("11. web page / manifest / icon ok")

        # 快捷指令直传：无文件名时按文件头自动命名；带令牌校验
        jpg_bytes = b"\xff\xd8\xff\xe0" + b"0" * 100
        status, _ = request(port, "POST", "/api/shortcut-upload", body=jpg_bytes, headers={"Content-Type": "image/jpeg"})
        assert status == 401, f"expected 401 without token, got {status}"
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload",
            body=jpg_bytes,
            headers={"X-Upload-Token": TOKEN, "Content-Type": "image/jpeg"},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"].startswith("IMG_") and data["fileName"].endswith(".jpg"), (status, data)
        assert data["size"] == len(jpg_bytes) and data["mimeType"] == "image/jpeg"
        assert (upload_dir / data["fileName"]).read_bytes() == jpg_bytes
        mov_bytes = b"\x00\x00\x00\x14ftypqt  " + b"0" * 20
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload?name=clip",
            body=mov_bytes,
            headers={"X-Upload-Token": TOKEN, "Content-Type": "video/quicktime"},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"] == "clip.mov", (status, data)
        assert (upload_dir / "clip.mov").read_bytes() == mov_bytes
        print("12. shortcut upload ok ->", data["fileName"])

        # 微信小程序上传：multipart/form-data（wx.uploadFile 的格式）
        def multipart_body(boundary: str, fields: list[tuple[str, str, bytes]], file_part: tuple[str, str, bytes]):
            buf = b""
            for key, value in [(k, v) for k, v in fields]:
                buf += (
                    f"--{boundary}\r\n"
                    f'Content-Disposition: form-data; name="{key}"\r\n\r\n'
                    f"{value}\r\n"
                ).encode("utf-8")
            name, filename, content = file_part
            buf += (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'
                "Content-Type: application/octet-stream\r\n\r\n"
            ).encode("utf-8")
            buf += content
            buf += f"\r\n--{boundary}--\r\n".encode("utf-8")
            return buf

        boundary = "----PhotoUploaderTestBoundary123"
        wx_jpg = b"\xff\xd8\xff\xe0" + os.urandom(5000)
        body = multipart_body(boundary, [("name", "微信图片_1")], ("file", "wx_tmp_0001.jpg", wx_jpg))
        status, _ = request(port, "POST", "/api/shortcut-upload", body=body, headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
        assert status == 401, f"expected 401 without token, got {status}"
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload",
            body=body,
            headers={"X-Upload-Token": TOKEN, "Content-Type": f"multipart/form-data; boundary={boundary}"},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"] == "微信图片_1.jpg" and data["size"] == len(wx_jpg), (status, data)
        assert (upload_dir / "微信图片_1.jpg").read_bytes() == wx_jpg
        wx_mp4 = b"\x00\x00\x00\x18ftypmp42" + os.urandom(3000)
        body = multipart_body(boundary, [], ("file", "wx_tmp_video.mp4", wx_mp4))
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload?name=" + quote("微信视频"),
            body=body,
            headers={"X-Upload-Token": TOKEN, "Content-Type": f"multipart/form-data; boundary={boundary}"},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"] == "微信视频.mp4" and data["size"] == len(wx_mp4), (status, data)
        assert (upload_dir / "微信视频.mp4").read_bytes() == wx_mp4
        # 文件名没有扩展名时按文件头补全
        png_bytes = b"\x89PNG\r\n\x1a\n" + os.urandom(1000)
        body = multipart_body(boundary, [], ("file", "wx_tmp_0003", png_bytes))
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload",
            body=body,
            headers={"X-Upload-Token": TOKEN, "Content-Type": f'multipart/form-data; boundary="{boundary}"'},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"] == "wx_tmp_0003.png", (status, data)
        assert (upload_dir / "wx_tmp_0003.png").read_bytes() == png_bytes
        # 大文件（跨多次 read 读取）验证流式解析与边界切分
        big_bytes = b"\xff\xd8\xff\xe0" + os.urandom(600_000)
        body = multipart_body(boundary, [("name", "wx_big"), ("extra", "1")], ("file", "wx_tmp_big.jpg", big_bytes))
        status, raw_body = request(
            port,
            "POST",
            "/api/shortcut-upload",
            body=body,
            headers={"X-Upload-Token": TOKEN, "Content-Type": f"multipart/form-data; boundary={boundary}"},
        )
        data = json.loads(raw_body.decode("utf-8"))
        assert status == 200 and data["fileName"] == "wx_big.jpg" and data["size"] == len(big_bytes), (status, data)
        assert hashlib.sha256((upload_dir / "wx_big.jpg").read_bytes()).hexdigest() == hashlib.sha256(big_bytes).hexdigest()
        print("13. multipart (WeChat) upload ok ->", data["fileName"])

        print("ALL SMOKE TESTS PASSED")
        return 0
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        shutil.rmtree(directory, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
