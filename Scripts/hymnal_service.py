"""Read public recordings using the protocol of https://12180.net/.

Song/recording IDs come from the read-only catalog, never a title search. The
publisher's web client builds timestamped requests; persistent manifests keep
only a canonical recording URL so checksums never expire in the cache index.
"""
from __future__ import annotations

from contextlib import nullcontext
from datetime import datetime
import hashlib
import json
from pathlib import Path
import re
import time
import uuid
from urllib.parse import parse_qs, urljoin, urlsplit

CANONICAL_BASE = "https://22.400400.icu:9003/api"
CONTROL_BASE = "https://12180.net:8819/api"
PROVIDER = "诗歌本原服务"
MAX_AUDIO = 60_000_000
MAX_IMAGE = 20_000_000


def canonical_url(recording, kind="music"):
    if isinstance(recording, bool) or not isinstance(recording, int) or not 0 < recording < 2**31:
        raise ValueError("recording ID must be a positive catalog integer")
    if kind not in ("music", "image"):
        raise ValueError("unsupported Hymn resource type")
    return f"{CANONICAL_BASE}/download/{kind}?id={recording}"


def image_url(image):
    return canonical_url(image, "image")


def recording_id(url):
    if urlsplit(url).path != "/api/download/music":
        raise ValueError("not a recording URL")
    return resource_id(url)


def resource_id(url):
    parsed = urlsplit(url)
    if parsed.username or parsed.password or parsed.fragment:
        raise ValueError("invalid recording URL")
    if parsed.scheme != "https" or parsed.netloc != urlsplit(CANONICAL_BASE).netloc or parsed.path not in ("/api/download/music", "/api/download/image"):
        raise ValueError("not a canonical Hymn resource URL")
    query = parse_qs(parsed.query, strict_parsing=True)
    if set(query) != {"id"} or len(query["id"]) != 1 or not re.fullmatch(r"[1-9][0-9]{0,9}", query["id"][0]):
        raise ValueError("recording URL requires exactly one catalog ID")
    number = int(query["id"][0])
    canonical_url(number)
    return number


def allowed_base(base):
    parsed = urlsplit(base)
    if parsed.scheme != "https" or parsed.username or parsed.password or parsed.query or parsed.fragment or parsed.path != "/api":
        return False
    if base in (CANONICAL_BASE, CONTROL_BASE):
        return True
    return bool(re.fullmatch(r"[1-9][0-9]*\.hxoihyia\.xyz", parsed.hostname or "") and parsed.port == 9013)


def client_headers(now=None):
    # Public web-client request format, with no user account or device identity.
    stamp = str(int((time.time() if now is None else now) * 1000))
    return {"appid": "hymn", "timestamp": stamp,
            "token": hashlib.md5(("hymnshigeben" + stamp).encode()).hexdigest()}


def signed_url(base, recording, now=None, kind="music"):
    if not allowed_base(base):
        raise ValueError("untrusted Hymn download host")
    canonical_url(recording, kind)
    # Match the publisher's Date(local 2010-01-01) calculation on the client.
    stamp = int(time.time() if now is None else now) - int(datetime(2010, 1, 1).timestamp())
    checksum = hashlib.md5(f"{stamp}{recording}".encode()).hexdigest()[12:16]
    return f"{base}/download/{kind}?id={recording}&timestamp={stamp}&code={checksum}"


def image_extension(prefix):
    if prefix.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if prefix.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if prefix.startswith((b"GIF87a", b"GIF89a")):
        return ".gif"
    raise ValueError("score response has no supported image signature")


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".new")
    try:
        temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def discover(cache, refresh=False, timeout=6):
    from curl_cffi import requests
    path = cache / "hymn-hosts.json"
    saved = {}
    try:
        saved = json.loads(path.read_text())
        if not refresh and time.time() - saved["saved"] < 3600:
            return [base for base in saved["hosts"] if allowed_base(base)]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    try:
        with requests.Session(verify=True) as session:
            with session.stream("GET", CONTROL_BASE + "/hosts?ver=3", headers=client_headers(),
                                timeout=timeout, allow_redirects=False) as response:
                if response.status_code != 200:
                    raise ValueError(f"Hymn host catalog HTTP {response.status_code}")
                body = bytearray()
                for chunk in response.iter_content(8192):
                    body.extend(chunk)
                    if len(body) > 100_000:
                        raise ValueError("Hymn host catalog is too large")
        payload = json.loads(body)
        if payload.get("code") != 200 or payload.get("msg"):
            raise ValueError("Hymn host catalog rejected the public client request")
        hosts = [row["url"] for row in payload["result"]["downloadHosts"]
                 if row.get("type") in (1, 3) and allowed_base(row.get("url", ""))]
        if not hosts:
            raise ValueError("Hymn host catalog has no usable HTTPS routes")
        write_json(path, dict(schema_version=1, saved=time.time(), source=CONTROL_BASE + "/hosts?ver=3", hosts=hosts))
        return hosts
    except Exception:
        # A known public HTTPS route stays useful if configuration is offline.
        return [base for base in saved.get("hosts", []) if allowed_base(base)]


def inspect_sources(cache, recordings):
    """Bounded live headers/signature checks, separate from full playback tests."""
    from curl_cffi import requests
    hosts = discover(cache, refresh=True)
    samples = []
    for recording in recordings:
        row = dict(recording_id=recording, url=canonical_url(recording))
        start = time.monotonic()
        try:
            with requests.Session(verify=True) as session:
                with session.stream("GET", signed_url(CANONICAL_BASE, recording), headers=client_headers(),
                                    allow_redirects=False, timeout=8) as response:
                    prefix = next(response.iter_content(512), b"")
                    row.update(status=response.status_code, content_type=response.headers.get("content-type"),
                               source_bytes=int(response.headers.get("content-length", 0)))
                    row["mp3_signature"] = prefix.startswith(b"ID3") or (len(prefix) >= 2 and prefix[0] == 255 and prefix[1] & 224 == 224)
                    row["passed"] = response.status_code == 200 and row["mp3_signature"] and "audio" in (row["content_type"] or "")
        except Exception as error:
            row.update(passed=False, error=type(error).__name__)
        row["seconds"] = round(time.monotonic() - start, 3)
        samples.append(row)
    return dict(schema_version=1, provider=PROVIDER, protocol_source="https://12180.net/main.dart.js",
                canonical_host=CANONICAL_BASE, discovered_https_routes=hosts,
                validation="live_headers_and_MP3_signature_not_full_decode_or_playback", samples=samples)


def audio_chunks(response, reopen, partial, total, on_retry):
    """Continue an interactive transfer without replacing bytes already served to AVPlayer."""
    if on_retry is None:
        yield from response.iter_content(65536)
        return
    from curl_cffi.requests.exceptions import RequestException

    etag = response.headers.get("etag", "")
    strong = etag.startswith('"') and etag.endswith('"')
    received = 0
    for attempt in range(3):
        headers = {}
        if attempt:
            on_retry(attempt)
            time.sleep(0.25 * attempt)
            if received and total and strong:
                headers = {"Range": f"bytes={received}-", "If-Range": etag}
        try:
            with (reopen(headers) if attempt else nullcontext(response)) as current:
                replay = 0
                if attempt:
                    if current.status_code in (408, 500, 502, 503, 504):
                        raise ConnectionError("Temporary audio service error")
                    if strong and current.headers.get("etag", etag) != etag:
                        raise ValueError("Recording changed during retry")
                    length = int(current.headers.get("content-length", 0))
                    if current.status_code == 206:
                        expected = f"bytes {received}-{total - 1}/{total}"
                        if not headers or current.headers.get("content-range") != expected or length != total - received:
                            raise ValueError("Incorrect recording range")
                    elif current.status_code == 200 and length == total:
                        # A server can ignore Range, or supply no strong validator.
                        # Compare the entire prefix before publishing another byte.
                        replay = received
                    else:
                        raise ValueError("Unexpected recording response on retry")
                with (partial.open("rb") if replay else nullcontext()) as previous:
                    for chunk in current.iter_content(65536):
                        if replay:
                            count = min(len(chunk), replay)
                            if previous.read(count) != chunk[:count]:
                                raise ValueError("Recording prefix changed during retry")
                            chunk = chunk[count:]
                            replay -= count
                        if not chunk:
                            continue
                        received += len(chunk)
                        if total and received > total:
                            raise ValueError("Recording exceeds the declared size")
                        yield chunk
                if replay or not received or (total and received != total):
                    raise ConnectionError("Incomplete audio transfer")
                return
        except (RequestException, ConnectionError, TimeoutError):
            if attempt == 2 or (total and received >= total):
                raise


def fetch(url, output, cache, maximum, progress=None, rename_lock=None, timeout=(8, 180), max_seconds=None, on_retry=None):
    from curl_cffi import CurlOpt, requests
    recording = resource_id(url)
    kind = "image" if urlsplit(url).path == "/api/download/image" else "music"
    maximum = min(maximum, MAX_IMAGE if kind == "image" else MAX_AUDIO)
    started = time.monotonic()
    deadline = max_seconds if max_seconds is not None else 180
    partial = output.with_name(output.name + ".partial")
    failures, attempted = [], set()
    selected = CANONICAL_BASE
    # Start with the known working public web route. Discover backup hosts only
    # when needed, so normal playback has no extra catalog request or DNS delay.
    candidates = [selected]
    received_any = False
    try:
        for attempt in range(4):
            if attempt == 1:
                candidates.extend(base for base in discover(cache, timeout=min(6, max(1, deadline - (time.monotonic() - started))))
                                  if base not in candidates)
            selected = next((base for base in candidates if base not in attempted), None)
            if selected is None:
                break
            attempted.add(selected)
            remaining = deadline - (time.monotonic() - started)
            if remaining <= 0:
                break
            try:
                with requests.Session(verify=True, curl_options={CurlOpt.TIMEOUT_MS: max(1, int(remaining * 1000))}) as session:
                    def open_recording(extra_headers):
                        address = signed_url(selected, recording, kind=kind)
                        return session.stream("GET", address, headers={**client_headers(), **extra_headers}, allow_redirects=False,
                                              timeout=(min(timeout[0], 6, remaining), min(timeout[1], remaining)))

                    with open_recording({}) as response:
                        if response.status_code != 200:
                            raise ValueError(f"HTTP {response.status_code}")
                        content_type = response.headers.get("content-type", "").split(";")[0].lower()
                        permitted = ("image/jpeg", "image/png", "image/gif", "application/octet-stream") if kind == "image" else ("audio/mpeg", "audio/mp3", "application/octet-stream")
                        if content_type not in permitted:
                            raise ValueError("unexpected Hymn resource content type")
                        total = int(response.headers.get("content-length", 0))
                        if total > maximum or (total and total < 1024):
                            raise ValueError("recording response exceeds permitted size")
                        size, prefix = 0, bytearray()
                        with partial.open("wb") as stream:
                            if progress:
                                received_any = True
                                progress(partial, 0, total, False)
                            for chunk in audio_chunks(response, open_recording, partial, total, on_retry):
                                if not chunk:
                                    continue
                                if not size:
                                    prefix.extend(chunk[:16])
                                    if kind == "image":
                                        image_extension(prefix)
                                    elif len(prefix) < 3 or not (prefix.startswith(b"ID3") or (prefix[0] == 255 and prefix[1] & 224 == 224)):
                                        raise ValueError("recording has no MP3 signature")
                                size += len(chunk)
                                if size > maximum:
                                    raise ValueError("recording response exceeds permitted size")
                                stream.write(chunk)
                                if progress:
                                    stream.flush()
                                    received_any = True
                                    progress(partial, size, total, False)
                        if size < 1024 or (total and size != total):
                            raise ValueError("incomplete recording response")
                        with rename_lock if rename_lock is not None else nullcontext():
                            partial.replace(output)
                            if progress:
                                progress(output, size, total or size, True)
                        return dict(status=200, url=canonical_url(recording, kind), origin=selected,
                                    **{"image_id" if kind == "image" else "recording_id": recording},
                                    bytes=size, verified_tls=True, encrypted_client_hello=False, provider=PROVIDER)
            except Exception as error:
                # Do not reset an active loopback stream or hide a budget/cancel
                # callback by starting a second recording response.
                if received_any:
                    raise
                failures.append(dict(host=selected, error=type(error).__name__))
                partial.unlink(missing_ok=True)
        raise ValueError("Hymn HTTPS routes unavailable: " + json.dumps(failures))
    finally:
        partial.unlink(missing_ok=True)
