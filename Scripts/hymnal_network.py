"""Fetch public Hymn recordings and Lamb Music resources with verified TLS.

No system DNS/proxy settings or browser sessions are changed.
"""
from __future__ import annotations
import argparse
import base64
import ipaddress
import json
from pathlib import Path
import re
import sys
import time
import threading
import secrets
from contextlib import nullcontext
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urljoin, urlparse

# Bundled helpers must never create __pycache__ inside the signed application,
# including when invoked directly for diagnostics rather than through Swift.
sys.dont_write_bytecode = True
from curl_cffi import CurlOpt, requests

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hymnal_service

HOST = "w247.net"
RESOLVERS = ["https://cloudflare-dns.com/dns-query", "https://doh.dns.sb/dns-query", "https://dns.google/resolve"]


def parse_record(payload):
    for answer in payload.get("Answer", []):
        if answer.get("name", "").rstrip(".") != HOST or answer.get("type") != 65:
            continue
        text = answer.get("data", "")
        key = re.search(r'ech="?([A-Za-z0-9+/=]+)', text)
        hints = re.search(r'ipv4hint="?([0-9.,]+)', text)
        if not key or not hints:
            continue
        encoded = key.group(1)
        decoded = base64.b64decode(encoded, validate=True)
        if not 8 <= len(decoded) <= 4096:
            continue
        addresses = [str(ipaddress.IPv4Address(ip)) for ip in hints.group(1).split(",") if ipaddress.IPv4Address(ip).is_global]
        if addresses:
            return encoded, addresses
    raise ValueError("No usable HTTPS DNS record")


def record(cache):
    path = cache / "w247-https.json"
    saved = None
    if path.exists():
        try:
            saved = json.loads(path.read_text())
            parse_record(saved["response"])
            if time.time() < saved["expires"]:
                return parse_record(saved["response"])
        except (ValueError, KeyError, TypeError):
            saved = None
    try:
        failure = None
        for resolver in RESOLVERS:
            try:
                response = requests.get(resolver, params={"name": HOST, "type": "65"}, headers={"accept": "application/dns-json"}, timeout=6, verify=True)
                response.raise_for_status()
                payload = response.json()
                result = parse_record(payload)
                break
            except Exception as error:
                failure = error
        else:
            raise failure or ValueError("No HTTPS DNS resolver available")
        ttl = min(300, max(30, min(item.get("TTL", 30) for item in payload["Answer"])))
        cache.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"expires": time.time()+ttl, "saved": time.time(), "response": payload}))
        return result
    except Exception:
        # The certificate and ECH handshake still validate an older public key.
        if saved and time.time()-saved.get("saved", 0) < 86400:
            return parse_record(saved["response"])
        raise


def allowed(url):
    parsed = urlparse(url)
    if parsed.hostname == urlparse(hymnal_service.CANONICAL_BASE).hostname:
        hymnal_service.resource_id(url)
        return
    if parsed.scheme != "https" or parsed.hostname != HOST or parsed.username or parsed.password or parsed.port not in (None, 443):
        raise ValueError("Only the public HTTPS Lamb Music host is supported")


def fetch(url, output, cache, maximum, progress=None, rename_lock=None, timeout=(12, 180), max_seconds=None, on_retry=None):
    allowed(url)
    if urlparse(url).hostname != HOST:
        return hymnal_service.fetch(url, output, cache, maximum, progress, rename_lock, timeout, max_seconds, on_retry)
    key, addresses = record(cache)
    error = None
    partial = output.with_name(output.name + ".partial")
    try:
        for address in addresses:
            try:
                current = url
                for _ in range(4):
                    allowed(current)
                    options = {CurlOpt.ECH: ("ecl:"+key).encode(), CurlOpt.RESOLVE: [f"{HOST}:443:{address}".encode()]}
                    if max_seconds is not None:
                        # Streaming read timeouts in curl_cffi are low-speed
                        # windows. Set an explicit total deadline for batch work.
                        options[CurlOpt.TIMEOUT_MS] = int(max_seconds * 1000)
                    with requests.Session(impersonate="chrome", verify=True, curl_options=options) as session:
                        def open_recording(headers):
                            return session.stream("GET", current, headers=headers, allow_redirects=False, timeout=timeout)

                        with open_recording({}) as response:
                            if response.status_code in (301, 302, 303, 307, 308):
                                current = urljoin(current, response.headers["location"])
                                continue
                            if response.status_code != 200:
                                raise ValueError(f"HTTP {response.status_code}")
                            total = int(response.headers.get("content-length", 0))
                            if total > maximum:
                                raise ValueError("Response is larger than allowed")
                            size = 0
                            with partial.open("wb") as stream:
                                if progress:
                                    progress(partial, 0, total, False)
                                for chunk in hymnal_service.audio_chunks(response, open_recording, partial, total, on_retry):
                                    size += len(chunk)
                                    if size > maximum:
                                        raise ValueError("Response is larger than allowed")
                                    stream.write(chunk)
                                    if progress:
                                        stream.flush()
                                        progress(partial, size, total, False)
                            if size == 0:
                                raise ValueError("Empty response")
                            if total and size != total:
                                raise ValueError("Incomplete response")
                            with rename_lock if rename_lock is not None else nullcontext():
                                partial.replace(output)
                                if progress:
                                    progress(output, size, total or size, True)
                            return {"status": 200, "url": current, "bytes": size, "verified_tls": True, "encrypted_client_hello": True}
                raise ValueError("Too many redirects")
            except Exception as caught:
                error = caught
                if progress and partial.exists() and partial.stat().st_size:
                    raise
        raise error or ValueError("No address available")
    finally:
        partial.unlink(missing_ok=True)


class ProgressiveAudio:
    """Serve only one private, growing audio file on loopback; never proxy arbitrary URLs."""
    def __init__(self, state_path):
        self.state_path = state_path
        self.path = None
        self.received = self.total = 0
        self.complete = False
        self.error = None
        self.retries = 0
        self.filename = "audio.mp3"
        self.content_type = "audio/mpeg"
        self.condition = threading.Condition()
        self.token = secrets.token_urlsafe(24)
        self.last_write = 0
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def do_HEAD(self):
                self.serve_audio(head=True)

            def do_GET(self):
                self.serve_audio()

            def serve_audio(self, head=False):
                if self.path != f"/{owner.token}/{owner.filename}":
                    self.send_error(404)
                    return
                with owner.condition:
                    total = owner.total
                if total <= 0:
                    self.send_error(503)
                    return
                first, last = 0, total - 1
                requested = self.headers.get("Range")
                if requested:
                    match = re.fullmatch(r"bytes=(\d*)-(\d*)", requested)
                    if not match or not any(match.groups()):
                        self.send_error(416)
                        return
                    a, b = match.groups()
                    if a:
                        first = int(a)
                        last = min(int(b), total-1) if b else total-1
                    else:
                        first = max(0, total-int(b))
                    if first > last or first >= total:
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{total}")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                self.send_response(206 if requested else 200)
                self.send_header("Content-Type", owner.content_type)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(last-first+1))
                self.send_header("Cache-Control", "no-store")
                if requested:
                    self.send_header("Content-Range", f"bytes {first}-{last}/{total}")
                self.end_headers()
                if head:
                    return
                position = first
                try:
                    while position <= last:
                        with owner.condition:
                            ready = owner.condition.wait_for(lambda: owner.received > position or owner.complete or owner.error, timeout=45)
                            if not ready or owner.error:
                                self.close_connection = True
                                return
                            count = min(owner.received-position, last-position+1, 65536)
                            if count <= 0:
                                self.close_connection = True
                                return
                            # Open while holding the rename lock so finalization cannot race.
                            with owner.path.open("rb") as stream:
                                stream.seek(position)
                                chunk = stream.read(count)
                        if not chunk:
                            return
                        self.wfile.write(chunk)
                        self.wfile.flush()
                        position += len(chunk)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    self.close_connection = True

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server.server_port}/{self.token}/{self.filename}"

    def update(self, path, received, total, complete):
        with self.condition:
            if received < 12 and not complete:
                return
            if not self.received:
                with path.open("rb") as source:
                    if hymnal_service.audio_extension(source.read(12)) == ".m4a":
                        self.filename = "audio.m4a"
                        self.content_type = "audio/mp4"
            self.retries = 0
            self.path, self.received, self.total, self.complete = path, received, total, complete
            self.condition.notify_all()
            if complete or time.monotonic()-self.last_write > .2 or received == 0:
                self.write_state()

    def write_state(self):
        self.last_write = time.monotonic()
        data = {"url": self.url, "received": self.received, "total": self.total,
                "complete": self.complete, "error": self.error, "retries": self.retries}
        temporary = self.state_path.with_suffix(".new")
        temporary.write_text(json.dumps(data))
        temporary.replace(self.state_path)

    def retry(self, attempt):
        with self.condition:
            self.retries = attempt
            self.write_state()

    def fail(self, error):
        with self.condition:
            self.error = str(error)[:240]
            self.write_state()
            self.condition.notify_all()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--max-bytes", type=int, default=250_000_000)
    parser.add_argument("--serve-state", type=Path)
    args = parser.parse_args()
    stream = ProgressiveAudio(args.serve_state) if args.serve_state else None
    try:
        if stream:
            result = fetch(args.url, args.output, args.cache, args.max_bytes, stream.update, stream.condition,
                           timeout=(6, 15), on_retry=stream.retry)
        else:
            result = fetch(args.url, args.output, args.cache, args.max_bytes)
        print(json.dumps(result, ensure_ascii=False), flush=True)
        if stream:
            while True:
                time.sleep(1)
    except Exception as error:
        if stream:
            stream.fail(error)
        print(json.dumps({"error": type(error).__name__, "detail": str(error)[:240]}), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
