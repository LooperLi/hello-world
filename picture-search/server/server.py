#!/usr/bin/env python3
"""PhotoUploader 服务端：接收 iOS App 的分片上传，支持断点续传。

仅依赖 Python 标准库。启动示例：
    python server.py --port 8000 --dir uploads --token 可选令牌

协议：
    GET    /api/health                          -> {"ok": true}
    POST   /api/uploads                         -> 创建/恢复上传会话
    GET    /api/uploads/<id>                    -> 查询上传状态
    PUT    /api/uploads/<id>/chunks?offset=N    -> 写入分片（原始请求体）
    POST   /api/uploads/<id>/complete           -> 合并并生成最终文件
    DELETE /api/uploads/<id>                    -> 删除上传会话（及未完成文件）
    POST   /api/shortcut-upload?name=xxx        -> 单请求直传（iOS 快捷指令/微信小程序用；原始请求体或 multipart/form-data）
    GET    /                                   -> 网页上传页面（web/index.html）
"""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shutil
import socket
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
MAX_CHUNK_BYTES = 64 * 1024 * 1024
MAX_JSON_BYTES = 1024 * 1024


def now() -> float:
    return time.time()


def sanitize_file_name(name: str) -> str:
    base = os.path.basename(name.replace("\\", "/")).strip()
    base = "".join(ch for ch in base if ch >= " " and ch not in '<>:"/\\|?*')
    base = base.strip(". ")
    if not base:
        base = "upload.bin"
    stem, ext = os.path.splitext(base)
    if len(stem) > 120:
        stem = stem[:120]
    if len(ext) > 16:
        ext = ext[:16]
    return stem + ext


def unique_path(directory: Path, file_name: str) -> Path:
    candidate = directory / file_name
    if not candidate.exists():
        return candidate
    stem, ext = os.path.splitext(file_name)
    index = 1
    while True:
        candidate = directory / f"{stem}_{index}{ext}"
        if not candidate.exists():
            return candidate
        index += 1


def sniff_extension(head: bytes) -> tuple[str, str]:
    """根据文件头猜测扩展名与 MIME 类型，用于快捷指令直传时自动命名。"""
    if head[:3] == b"\xff\xd8\xff":
        return "jpg", "image/jpeg"
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return "png", "image/png"
    if head[:6] in (b"GIF87a", b"GIF89a"):
        return "gif", "image/gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "webp", "image/webp"
    if head[:2] == b"BM":
        return "bmp", "image/bmp"
    if len(head) >= 12 and head[4:8] == b"ftyp":
        brand = head[8:12]
        if brand in (b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1", b"heim", b"heis", b"hevm", b"hevs"):
            return "heic", "image/heic"
        if brand in (b"avif", b"avis"):
            return "avif", "image/avif"
        if brand == b"qt  ":
            return "mov", "video/quicktime"
        return "mp4", "video/mp4"
    if head[:4] == b"\x1a\x45\xdf\xa3":
        return "webm", "video/webm"
    return "bin", "application/octet-stream"


def extract_multipart_boundary(content_type: str) -> bytes | None:
    """从 Content-Type 里取出 multipart boundary，非 multipart 返回 None。"""
    if not content_type or "multipart/form-data" not in content_type.lower():
        return None
    match = re.search(r'boundary=(?:"([^"]+)"|([^;\s]+))', content_type, re.IGNORECASE)
    if not match:
        return None
    value = (match.group(1) or match.group(2) or "").strip()
    return value.encode("utf-8") if value else None


def parse_header_params(value: str) -> dict[str, str]:
    """解析形如 form-data; name="file"; filename="a.jpg" 的参数。"""
    params: dict[str, str] = {}
    for match in re.finditer(r';\s*([A-Za-z0-9_-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;]*))', value):
        key = match.group(1).lower()
        if match.group(2) is not None:
            val = match.group(2).replace('\\"', '"').replace("\\\\", "\\")
        else:
            val = match.group(3).strip()
        if key.endswith("*"):
            key = key[:-1]
            charset, sep, encoded = val.partition("''")
            if sep:
                try:
                    val = unquote(encoded, encoding=charset or "utf-8")
                except (LookupError, UnicodeDecodeError):
                    pass
        params[key] = val
    return params


class MultipartReader:
    """流式 multipart/form-data 解析器：只缓冲很小一段用于查找边界。

    WeChat 的 wx.uploadFile 以 multipart/form-data 发送单个文件，
    视频可能很大，因此这里边读边写入临时文件，不把整个请求体放进内存。
    """

    def __init__(self, read, boundary: bytes):
        self._read = read
        self.boundary = boundary
        self.buf = b""
        self.eof = False

    def _pull(self) -> None:
        if self.eof:
            return
        data = self._read(256 * 1024)
        if data:
            self.buf += data
        else:
            self.eof = True

    def _fill(self, need: int) -> None:
        while len(self.buf) < need and not self.eof:
            self._pull()

    def begin(self) -> bool:
        """定位到第一个边界；返回 False 表示没有分片。"""
        start = b"--" + self.boundary
        while True:
            idx = self.buf.find(start)
            if idx >= 0:
                self.buf = self.buf[idx + len(start):]
                break
            if len(self.buf) > 64 * 1024 + len(start):
                raise UploadError(400, "multipart 格式错误")
            if self.eof:
                raise UploadError(400, "multipart 请求体不完整")
            self._pull()
        self._fill(2)
        rest = self.buf[:2]
        self.buf = self.buf[2:]
        if rest == b"--":
            return False
        if rest == b"\r\n":
            return True
        raise UploadError(400, "multipart 边界格式错误")

    def read_part_headers(self) -> tuple[str, str]:
        """读取一个分片的头部，返回 (字段名, 文件名)；普通字段文件名为空。"""
        while True:
            idx = self.buf.find(b"\r\n\r\n")
            if idx >= 0:
                raw = self.buf[:idx]
                self.buf = self.buf[idx + 4:]
                break
            if len(self.buf) > 64 * 1024:
                raise UploadError(400, "multipart 头部过大")
            if self.eof:
                raise UploadError(400, "multipart 请求体不完整")
            self._pull()
        text = raw.decode("latin-1", errors="replace")
        field_name = ""
        file_name = ""
        for line in text.split("\r\n"):
            key, sep, value = line.partition(":")
            if not sep:
                continue
            if key.strip().lower() == "content-disposition":
                params = parse_header_params(value)
                field_name = params.get("name", "")
                file_name = params.get("filename", "")
        return field_name, file_name

    def pump_body(self, sink) -> bool:
        """把当前分片内容交给 sink，读到下一个边界；返回 True 表示整个请求结束。"""
        marker = b"\r\n--" + self.boundary
        keep = len(marker) - 1
        while True:
            idx = self.buf.find(marker)
            if idx >= 0:
                if idx:
                    sink(self.buf[:idx])
                self.buf = self.buf[idx + len(marker):]
                self._fill(2)
                rest = self.buf[:2]
                self.buf = self.buf[2:]
                if rest == b"--":
                    return True
                if rest == b"\r\n":
                    return False
                raise UploadError(400, "multipart 边界格式错误")
            if self.eof:
                raise UploadError(400, "multipart 请求体不完整")
            if len(self.buf) > keep:
                emit = len(self.buf) - keep
                sink(self.buf[:emit])
                self.buf = self.buf[emit:]
            self._pull()


def lan_addresses() -> list[str]:
    addresses: list[str] = []
    try:
        host = socket.gethostname()
        for info in socket.getaddrinfo(host, None, socket.AF_INET):
            ip = info[4][0]
            if ip not in addresses:
                addresses.append(ip)
    except OSError:
        pass
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("10.255.255.255", 1))
            ip = sock.getsockname()[0]
            if ip not in addresses:
                addresses.insert(0, ip)
        finally:
            sock.close()
    except OSError:
        pass
    return [ip for ip in addresses if not ip.startswith("169.254.")]


class UploadError(Exception):
    def __init__(self, status: int, message: str, payload: dict | None = None):
        super().__init__(message)
        self.status = status
        self.message = message
        self.payload = payload or {}


class UploadStore:
    """线程安全的上传状态存储：<dir>/.state/<id>.json + <id>.part。"""

    def __init__(self, directory: Path):
        self.directory = directory.resolve()
        self.state_dir = self.directory / ".state"
        self.directory.mkdir(parents=True, exist_ok=True)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()

    # --- 状态读写 ---

    def _state_path(self, upload_id: str) -> Path:
        return self.state_dir / f"{upload_id}.json"

    def _part_path(self, upload_id: str) -> Path:
        return self.state_dir / f"{upload_id}.part"

    def _check_id(self, upload_id: str) -> str:
        if not ID_RE.match(upload_id):
            raise UploadError(400, "上传 ID 无效")
        return upload_id

    def _load(self, upload_id: str) -> dict:
        path = self._state_path(upload_id)
        if not path.exists():
            raise UploadError(404, "上传会话不存在")
        try:
            with open(path, "r", encoding="utf-8") as handle:
                return json.load(handle)
        except (OSError, ValueError):
            raise UploadError(500, "上传状态损坏")

    def _save(self, state: dict) -> None:
        path = self._state_path(state["id"])
        tmp = path.with_suffix(".json.tmp")
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(state, handle, ensure_ascii=False)
        os.replace(tmp, path)

    def _public_status(self, state: dict) -> dict:
        return {
            "id": state["id"],
            "fileName": state.get("finalFileName") or state["fileName"],
            "size": state["size"],
            "received": state["received"],
            "completed": bool(state.get("completed")),
        }

    # --- 操作 ---

    def init(self, payload: dict) -> dict:
        upload_id = self._check_id(str(payload.get("id", "")))
        file_name = sanitize_file_name(str(payload.get("fileName", "")))
        mime_type = str(payload.get("mimeType", "application/octet-stream"))
        try:
            size = int(payload.get("size", 0))
            chunk_size = int(payload.get("chunkSize", 0))
        except (TypeError, ValueError):
            raise UploadError(400, "size / chunkSize 无效")
        if size <= 0:
            raise UploadError(400, "文件大小必须大于 0")
        if chunk_size <= 0:
            chunk_size = 4 * 1024 * 1024

        with self.lock:
            state_path = self._state_path(upload_id)
            part_path = self._part_path(upload_id)
            state = None
            if state_path.exists():
                try:
                    state = self._load(upload_id)
                except UploadError:
                    state = None

            if state is not None and state.get("completed"):
                final = state.get("finalFileName")
                if final and (self.directory / final).exists():
                    return self._public_status(state)
                state = None
            if state is not None and (state.get("size") != size or state.get("fileName") != file_name):
                state = None

            if state is None:
                if part_path.exists():
                    part_path.unlink()
                state = {
                    "id": upload_id,
                    "fileName": file_name,
                    "mimeType": mime_type,
                    "size": size,
                    "chunkSize": chunk_size,
                    "received": 0,
                    "completed": False,
                    "createdAt": now(),
                    "updatedAt": now(),
                }
                self._save(state)

            part_path.touch(exist_ok=True)
            return self._public_status(state)

    def status(self, upload_id: str) -> dict:
        upload_id = self._check_id(upload_id)
        with self.lock:
            return self._public_status(self._load(upload_id))

    def write_chunk(self, upload_id: str, offset: int, length: int, stream) -> dict:
        upload_id = self._check_id(upload_id)
        if offset < 0:
            raise UploadError(400, "offset 无效")
        if length < 0 or length > MAX_CHUNK_BYTES:
            raise UploadError(413, "分片过大")

        with self.lock:
            state = self._load(upload_id)
            if state.get("completed"):
                raise UploadError(409, "上传已完成", {"received": state["size"], "size": state["size"]})

            received = int(state["received"])
            size = int(state["size"])
            if offset != received:
                raise UploadError(409, "offset 与服务器不一致", {"received": received, "size": size})
            if received + length > size:
                raise UploadError(400, "分片超出文件大小", {"received": received, "size": size})

            part_path = self._part_path(upload_id)
            if not part_path.exists():
                part_path.touch()
            # 从服务器确认的 offset 开始覆盖写入；如果请求中途断开或写入失败，
            # 把文件截断回 received，保证重试同一 offset 时不会产生重复数据。
            with open(part_path, "r+b") as handle:
                handle.seek(received)
                handle.truncate()
                remaining = length
                try:
                    while remaining > 0:
                        data = stream(remaining)
                        if not data:
                            raise UploadError(400, "请求体不完整", {"received": received, "size": size})
                        handle.write(data)
                        remaining -= len(data)
                except Exception:
                    handle.seek(received)
                    handle.truncate()
                    raise

            state["received"] = received + length
            state["updatedAt"] = now()
            self._save(state)
            return self._public_status(state)

    def complete(self, upload_id: str) -> dict:
        upload_id = self._check_id(upload_id)
        with self.lock:
            state = self._load(upload_id)
            size = int(state["size"])
            if state.get("completed"):
                final = state.get("finalFileName")
                if final and (self.directory / final).exists():
                    return {
                        "id": upload_id,
                        "fileName": final,
                        "size": size,
                        "received": size,
                        "completed": True,
                    }
                raise UploadError(500, "已完成但文件丢失")

            received = int(state["received"])
            if received != size:
                raise UploadError(409, "上传尚未完成", {"received": received, "size": size})

            part_path = self._part_path(upload_id)
            if not part_path.exists():
                raise UploadError(500, "分片文件不存在")

            target = unique_path(self.directory, state["fileName"])
            shutil.move(str(part_path), str(target))
            state["completed"] = True
            state["finalFileName"] = target.name
            state["updatedAt"] = now()
            self._save(state)
            return {
                "id": upload_id,
                "fileName": target.name,
                "size": size,
                "received": size,
                "completed": True,
            }

    def delete(self, upload_id: str) -> None:
        upload_id = self._check_id(upload_id)
        with self.lock:
            state = None
            if self._state_path(upload_id).exists():
                try:
                    state = self._load(upload_id)
                except UploadError:
                    state = None
            if state and state.get("completed") and state.get("finalFileName"):
                final = self.directory / state["finalFileName"]
                try:
                    final.unlink()
                except OSError:
                    pass
            for path in (self._part_path(upload_id), self._state_path(upload_id)):
                try:
                    path.unlink()
                except OSError:
                    pass

    def save_temp_file(self, tmp: Path, file_name: str | None) -> dict:
        """把已经写好的临时文件按文件头命名并移动到 uploads/，无论成败都清理临时文件。"""
        try:
            if not tmp.exists() or tmp.stat().st_size <= 0:
                raise UploadError(400, "文件为空")
            with open(tmp, "rb") as handle:
                head = handle.read(16)
            size = tmp.stat().st_size
            ext, mime = sniff_extension(head)
            provided = (file_name or "").strip()
            if not provided:
                prefix = "IMG" if mime.startswith("image/") else ("VID" if mime.startswith("video/") else "FILE")
                final_name = f"{prefix}_{time.strftime('%Y%m%d_%H%M%S')}_{secrets.token_hex(2)}.{ext}"
            else:
                final_name = sanitize_file_name(provided)
                if not os.path.splitext(final_name)[1]:
                    final_name = f"{final_name}.{ext}"
            with self.lock:
                target = unique_path(self.directory, final_name)
                shutil.move(str(tmp), str(target))
            return {"ok": True, "fileName": target.name, "size": size, "mimeType": mime}
        finally:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass

    def quick_save(self, file_name: str | None, stream, length: int) -> dict:
        """单请求直传：把请求体原样写入 uploads/，失败时删除临时文件。"""
        if length <= 0:
            raise UploadError(400, "文件为空")
        tmp = self.state_dir / f"quick-{uuid.uuid4().hex}.part"
        try:
            written = 0
            with open(tmp, "wb") as handle:
                while written < length:
                    data = stream(min(1024 * 1024, length - written))
                    if not data:
                        raise UploadError(400, "请求体不完整")
                    handle.write(data)
                    written += len(data)
            return self.save_temp_file(tmp, file_name)
        finally:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass

    def cleanup(self, days: int) -> int:
        if days <= 0:
            return 0
        cutoff = now() - days * 86400
        removed = 0
        with self.lock:
            for state_path in self.state_dir.glob("*.json"):
                try:
                    with open(state_path, "r", encoding="utf-8") as handle:
                        state = json.load(handle)
                except (OSError, ValueError):
                    state_path.unlink(missing_ok=True)
                    removed += 1
                    continue
                if not state.get("completed"):
                    # 未完成的会话保留更久一些，避免误删正在续传的上传。
                    continue
                if float(state.get("updatedAt", 0)) < cutoff:
                    upload_id = state.get("id") or state_path.stem
                    state_path.unlink(missing_ok=True)
                    self._part_path(upload_id).unlink(missing_ok=True)
                    removed += 1
        return removed


class UploadHandler(BaseHTTPRequestHandler):
    server_version = "PhotoUploader/1.0"
    protocol_version = "HTTP/1.1"

    # 由 make_server 注入
    store: UploadStore
    token: str = ""
    quiet: bool = False
    web_dir: Path | None = None

    # --- 响应辅助 ---

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        # 如果请求体没有读干净（例如提前返回错误），必须关闭连接，
        # 否则残留的字节会被当成下一个请求解析。
        if getattr(self, "_body_remaining", 0) > 0:
            self.close_connection = True
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _send_error_json(self, status: int, message: str, extra: dict | None = None) -> None:
        payload = {"error": message}
        if extra:
            payload.update(extra)
        self._send_json(status, payload)

    def _read_body_reader(self):
        def read(n: int) -> bytes:
            if self._body_remaining <= 0:
                return b""
            chunk = self.rfile.read(min(n, self._body_remaining))
            self._body_remaining -= len(chunk)
            return chunk

        return read

    def _drain_body(self) -> None:
        """读完剩余的请求体（例如 multipart 结尾的 epilogue），保证 keep-alive 不错位。"""
        while self._body_remaining > 0:
            chunk = self.rfile.read(min(65536, self._body_remaining))
            if not chunk:
                self._body_remaining = 0
                break
            self._body_remaining -= len(chunk)

    def _handle_multipart_upload(self, name_override: str | None) -> dict:
        """处理 wx.uploadFile 发送的 multipart/form-data 单文件上传。"""
        boundary = extract_multipart_boundary(self.headers.get("Content-Type", ""))
        if not boundary:
            raise UploadError(400, "multipart 缺少 boundary")
        reader = MultipartReader(self._read_body_reader(), boundary)
        if not reader.begin():
            raise UploadError(400, "multipart 中没有文件")
        fields: dict[str, str] = {}
        saved: dict | None = None
        while True:
            field_name, file_name = reader.read_part_headers()
            if file_name:
                if saved is not None:
                    raise UploadError(400, "每次只支持上传一个文件")
                tmp = self.store.state_dir / f"quick-{uuid.uuid4().hex}.part"
                written = 0
                final = False
                try:
                    with open(tmp, "wb") as handle:

                        def sink(data: bytes) -> None:
                            nonlocal written
                            handle.write(data)
                            written += len(data)

                        final = reader.pump_body(sink)
                    if written <= 0:
                        raise UploadError(400, "文件为空")
                except UploadError:
                    tmp.unlink(missing_ok=True)
                    raise
                except OSError:
                    tmp.unlink(missing_ok=True)
                    raise
                saved = self.store.save_temp_file(tmp, name_override or fields.get("name") or file_name)
            else:
                chunks: list[bytes] = []
                total = 0

                def field_sink(data: bytes) -> None:
                    nonlocal total
                    total += len(data)
                    if total > 4096:
                        raise UploadError(400, "表单字段过大")
                    chunks.append(data)

                final = reader.pump_body(field_sink)
                if field_name:
                    fields[field_name] = b"".join(chunks).decode("utf-8", errors="replace").strip()
            if final:
                break
        if saved is None:
            raise UploadError(400, "multipart 中没有文件")
        return saved

    def _read_json_body(self) -> dict:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            self._body_remaining = 0
            raise UploadError(400, "Content-Length 无效")
        if length <= 0 or length > MAX_JSON_BYTES:
            # 请求体过大时不读取，交由 _send_json 关闭连接。
            raise UploadError(400, "请求体无效")
        raw = self.rfile.read(length)
        self._body_remaining = max(0, self._body_remaining - len(raw))
        try:
            value = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            raise UploadError(400, "JSON 格式错误")
        if not isinstance(value, dict):
            raise UploadError(400, "JSON 必须是一个对象")
        return value

    def _check_auth(self) -> bool:
        if not self.token:
            return True
        provided = self.headers.get("X-Upload-Token", "")
        if provided != self.token:
            raise UploadError(401, "访问令牌错误")
        return True

    def _serve_static(self, name: str, content_type: str | None = None) -> None:
        web_dir = self.web_dir
        if web_dir is None or not (web_dir / name).is_file():
            raise UploadError(404, "文件不存在")
        data = (web_dir / name).read_bytes()
        if content_type is None:
            content_type = {
                ".html": "text/html; charset=utf-8",
                ".webmanifest": "application/manifest+json; charset=utf-8",
                ".png": "image/png",
            }.get(Path(name).suffix, "application/octet-stream")
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    # --- 路由 ---

    def _split_path(self):
        parsed = urlparse(self.path)
        parts = [p for p in parsed.path.split("/") if p]
        return parsed, parts

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PUT(self):
        self._handle("PUT")

    def do_DELETE(self):
        self._handle("DELETE")

    def _handle(self, method: str):
        parsed, parts = self._split_path()
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        self._body_remaining = max(0, length)
        try:
            if method == "GET" and parts == ["api", "health"]:
                self._send_json(200, {"ok": True})
                return

            # --- 网页上传界面（无需令牌，页面内的接口请求才需要令牌） ---
            if method == "GET" and parts == []:
                self._serve_static("index.html")
                return
            if method == "GET" and parts == ["index.html"]:
                self._serve_static("index.html")
                return
            if method == "GET" and parts == ["manifest.webmanifest"]:
                self._serve_static("manifest.webmanifest")
                return
            if method == "GET" and parts == ["icon.png"]:
                self._serve_static("icon.png")
                return

            if not parts or parts[0] != "api":
                raise UploadError(404, "接口不存在")

            self._check_auth()

            if parts == ["api", "uploads"] and method == "POST":
                payload = self._read_json_body()
                result = self.store.init(payload)
                self._send_json(200, result)
                return

            if parts == ["api", "shortcut-upload"] and method == "POST":
                try:
                    length = int(self.headers.get("Content-Length") or -1)
                except ValueError:
                    length = -1
                if length < 0:
                    raise UploadError(411, "缺少 Content-Length")
                name = parse_qs(parsed.query).get("name", [""])[0] or None
                if extract_multipart_boundary(self.headers.get("Content-Type", "")) is not None:
                    result = self._handle_multipart_upload(name)
                    self._drain_body()
                else:
                    read = self._read_body_reader()
                    result = self.store.quick_save(name, read, length)
                self._send_json(200, result)
                return

            if len(parts) == 3 and parts[0] == "api" and parts[1] == "uploads":
                upload_id = parts[2]
                if method == "GET":
                    self._send_json(200, self.store.status(upload_id))
                    return
                if method == "DELETE":
                    self.store.delete(upload_id)
                    self._send_json(200, {"ok": True})
                    return

            if len(parts) == 4 and parts[0] == "api" and parts[1] == "uploads" and parts[3] == "chunks":
                if method != "PUT":
                    raise UploadError(405, "方法不允许")
                upload_id = parts[2]
                offset_values = parse_qs(parsed.query).get("offset", ["0"])
                try:
                    offset = int(offset_values[0])
                except ValueError:
                    raise UploadError(400, "offset 无效")
                try:
                    length = int(self.headers.get("Content-Length") or -1)
                except ValueError:
                    length = -1
                if length < 0:
                    raise UploadError(411, "缺少 Content-Length")
                read = self._read_body_reader()
                result = self.store.write_chunk(upload_id, offset, length, read)
                if self._body_remaining > 0:
                    raise UploadError(400, "请求体长度与 Content-Length 不一致")
                self._send_json(200, result)
                return

            if len(parts) == 4 and parts[0] == "api" and parts[1] == "uploads" and parts[3] == "complete":
                if method != "POST":
                    raise UploadError(405, "方法不允许")
                upload_id = parts[2]
                # 请求体（通常是 "{}"）必须读完，否则 keep-alive 连接会错位。
                try:
                    length = int(self.headers.get("Content-Length") or 0)
                except ValueError:
                    length = 0
                if length > 0:
                    raw = self.rfile.read(length)
                    self._body_remaining = max(0, self._body_remaining - len(raw))
                self._send_json(200, self.store.complete(upload_id))
                return

            raise UploadError(404, "接口不存在")

        except UploadError as error:
            self._send_error_json(error.status, error.message, error.payload)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as error:  # pragma: no cover - 兜底
            print(f"[error] {method} {self.path}: {error!r}", file=sys.stderr, flush=True)
            try:
                self._send_error_json(500, "服务器内部错误")
            except OSError:
                pass

    def log_message(self, fmt: str, *args) -> None:
        if self.quiet:
            return
        sys.stderr.write("[%s] %s\n" % (self.log_date_time_string(), fmt % args))
        sys.stderr.flush()


def make_server(host: str, port: int, directory: Path, token: str, quiet: bool = False, web_dir: Path | None = None) -> ThreadingHTTPServer:
    store = UploadStore(directory)

    class Handler(UploadHandler):
        pass

    Handler.store = store
    Handler.token = token
    Handler.quiet = quiet
    Handler.web_dir = web_dir
    httpd = ThreadingHTTPServer((host, port), Handler)
    httpd.daemon_threads = True
    httpd.store = store  # type: ignore[attr-defined]
    return httpd


def main() -> int:
    parser = argparse.ArgumentParser(description="PhotoUploader 接收端")
    parser.add_argument("--host", default="0.0.0.0", help="监听地址，默认 0.0.0.0")
    parser.add_argument("--port", type=int, default=8000, help="监听端口，默认 8000")
    parser.add_argument("--dir", default="uploads", help="保存上传文件的目录，默认 ./uploads")
    parser.add_argument("--token", default="", help="可选访问令牌，App 设置中要填写相同的值")
    parser.add_argument("--cleanup-days", type=int, default=7, help="清理多少天前已完成的上传记录（0 表示不清理）")
    parser.add_argument("--quiet", action="store_true", help="不打印每个请求的日志")
    parser.add_argument("--web-dir", default="", help="网页上传页面所在目录，默认使用 server 目录上一级的 web 目录")
    args = parser.parse_args()

    directory = Path(args.dir).resolve()
    web_dir = Path(args.web_dir).resolve() if args.web_dir else (Path(__file__).resolve().parent.parent / "web")
    if not (web_dir / "index.html").is_file():
        web_dir = None
    httpd = make_server(args.host, args.port, directory, args.token, args.quiet, web_dir)
    store: UploadStore = httpd.store  # type: ignore[attr-defined]

    removed = store.cleanup(args.cleanup_days)
    if removed:
        print(f"已清理 {removed} 条过期上传记录", flush=True)

    print("PhotoUploader 服务端已启动", flush=True)
    print(f"  保存目录: {directory}", flush=True)
    if args.host in ("0.0.0.0", "::"):
        addresses = lan_addresses()
        print("  App 设置中的服务器地址：", flush=True)
        for index, ip in enumerate(addresses):
            suffix = "（首选）" if index == 0 else ""
            print(f"    http://{ip}:{args.port}{suffix}", flush=True)
        if addresses:
            first = addresses[0]
            if web_dir is not None:
                print(f"  手机浏览器上传页面: http://{first}:{args.port}/", flush=True)
            print(f"  快捷指令上传地址: http://{first}:{args.port}/api/shortcut-upload", flush=True)
            print(f"  微信小程序服务器地址: http://{first}:{args.port}", flush=True)
    else:
        print(f"    http://{args.host}:{args.port}", flush=True)
        if web_dir is not None:
            print(f"  手机浏览器上传页面: http://{args.host}:{args.port}/", flush=True)
        print(f"  快捷指令上传地址: http://{args.host}:{args.port}/api/shortcut-upload", flush=True)
        print(f"  微信小程序服务器地址: http://{args.host}:{args.port}", flush=True)
    if args.token:
        print("  访问令牌: 已启用（与启动参数 --token 相同）", flush=True)
    else:
        print("  访问令牌: 未启用（同一 Wi-Fi 下任何设备都能访问）", flush=True)
    print("  按 Ctrl+C 停止", flush=True)

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\n正在停止…", flush=True)
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
