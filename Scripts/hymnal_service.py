"""Read public recordings using the protocol of https://12180.net/.

Song/recording IDs come from the read-only catalog, never a title search. The
publisher's web client builds timestamped requests; persistent manifests keep
only a canonical recording URL so checksums never expire in the cache index.
"""
from __future__ import annotations

from contextlib import nullcontext, suppress
from datetime import datetime
import hashlib
from itertools import islice
import json
from pathlib import Path
import re
import time
import uuid
from urllib.parse import parse_qs, urljoin, urlsplit

# Keep existing cache, manifest and batch job keys independent of the current CDN.
CANONICAL_BASE = "https://22.400400.icu:9003/api"
DOWNLOAD_BASE = "https://11.40012122.xyz:9000/api"
BACKUP_BASE = "https://23.40012122.xyz:9000/api"
HOSTS_URL = "https://api.shigeben.xyz/api/hosts"
ROUTE_TTL = 15 * 60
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
    return isinstance(base, str) and bool(re.fullmatch(
        r"https://[1-9][0-9]*\.40012122\.xyz:9000/api", base))


def client_headers(now=None):
    # Public web-client request format, with no user account or device identity.
    stamp = str(int((time.time() if now is None else now) * 1000))
    return {"appid": "hymn", "timestamp": stamp,
            "token": hashlib.md5(("hymnshigeben" + stamp).encode()).hexdigest()}


def signed_url(base, recording, now=None, kind="music"):
    if base == CANONICAL_BASE:
        base = DOWNLOAD_BASE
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


def audio_extension(prefix):
    # The recording service sometimes labels MPEG-4/AAC as audio/mpeg.
    # This selects the container. The player still validates the audio stream.
    if prefix.startswith(b"ID3") or (len(prefix) >= 2 and prefix[0] == 255 and prefix[1] & 224 == 224):
        return ".mp3"
    if (len(prefix) >= 12 and 16 <= int.from_bytes(prefix[:4], "big") <= 4096
            and prefix[4:8] == b"ftyp" and prefix[8:12] in (b"M4A ", b"mp42", b"mp41", b"isom")):
        return ".m4a"
    return None


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".new")
    try:
        temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def discover(cache, refresh=False, timeout=6, kind="music"):
    from curl_cffi import requests
    path = cache / "hymn-hosts.json"
    saved_hosts = []

    def routes(rows):
        accepted = (2, 3) if kind == "image" else (1, 3)
        return [row["url"] for row in rows if isinstance(row, dict)
                and row.get("type") in accepted and allowed_base(row.get("url"))]

    try:
        saved = json.loads(path.read_text())
        if saved["source"] == HOSTS_URL:
            saved_hosts = routes(saved["downloadHosts"])
            if saved_hosts and not refresh and 0 <= time.time() - saved["saved"] < 3600:
                return saved_hosts
    except (OSError, ValueError, KeyError, TypeError):
        pass
    try:
        with requests.Session(verify=True) as session:
            with session.stream("GET", HOSTS_URL, headers={**client_headers(), "ver": "3"},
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
        rows = payload["result"]["downloadHosts"]
        hosts = routes(rows)
        if not hosts:
            raise ValueError("Hymn host catalog has no usable HTTPS routes")
        with suppress(OSError):
            write_json(path, dict(schema_version=2, saved=time.time(), source=HOSTS_URL, downloadHosts=rows))
        return hosts
    except Exception:
        return saved_hosts or [BACKUP_BASE]


def preferred_route(path):
    # Each play starts a separate helper process. Share only the last verified
    # route across processes, never an expiring per-recording URL.
    try:
        saved = json.loads(path.read_text())
        if (saved["source"] == HOSTS_URL and allowed_base(saved["origin"])
                and 0 <= time.time() - saved["saved"] < ROUTE_TTL):
            return saved["origin"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return DOWNLOAD_BASE


def download_routes(cache, kind, preferred, deadline):
    # Startup and mid-stream recovery share one lazy list of distinct routes.
    # No catalog request on the normal path or the first failover.
    initial = list(dict.fromkeys([preferred, DOWNLOAD_BASE, BACKUP_BASE]))
    yield from initial[:2]
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return
    published = discover(cache, refresh=True, kind=kind, timeout=min(6, remaining))
    for base in dict.fromkeys(published + initial[2:]):
        if base not in initial[:2]:
            yield base


def inspect_sources(cache, recordings):
    """Bounded live headers/signature checks, separate from full playback tests."""
    from curl_cffi import requests
    hosts = discover(cache, refresh=True)
    samples = []
    for recording in recordings:
        row = dict(recording_id=recording, url=canonical_url(recording), origin=DOWNLOAD_BASE)
        start = time.monotonic()
        try:
            with requests.Session(verify=True) as session:
                with session.stream("GET", signed_url(DOWNLOAD_BASE, recording), headers=client_headers(),
                                    allow_redirects=False, timeout=8) as response:
                    prefix = next(response.iter_content(512), b"")
                    row.update(status=response.status_code, content_type=response.headers.get("content-type"),
                               source_bytes=int(response.headers.get("content-length", 0)))
                    row["extension"] = audio_extension(prefix)
                    row["mp3_signature"] = row["extension"] == ".mp3"
                    row["passed"] = response.status_code == 200 and row["extension"] is not None and "audio" in (row["content_type"] or "")
        except Exception as error:
            row.update(passed=False, error=type(error).__name__)
        row["seconds"] = round(time.monotonic() - start, 3)
        samples.append(row)
    return dict(schema_version=1, provider=PROVIDER, protocol_source=HOSTS_URL,
                canonical_host=CANONICAL_BASE, discovered_https_routes=hosts,
                validation="live_headers_and_audio_signature_not_full_decode_or_playback", samples=samples)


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
                    if current.status_code in (404, 408, 410, 429, 500, 502, 503, 504):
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
    deadline = time.monotonic() + (max_seconds if max_seconds is not None else 180)
    partial = output.with_name(output.name + ".partial")
    preference = cache / f"hymn-route-{kind}.json"
    preferred = preferred_route(preference)
    candidates = islice(download_routes(cache, kind, preferred, deadline), 4)
    failures = []
    received_any = False
    try:
        for selected in candidates:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                with requests.Session(verify=True, curl_options={CurlOpt.TIMEOUT_MS: max(1, int(remaining * 1000))}) as session:
                    origin = selected

                    def open_recording(base, extra_headers):
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            raise TimeoutError("Recording deadline expired")
                        address = signed_url(base, recording, kind=kind)
                        return session.stream("GET", address, headers={**client_headers(), **extra_headers}, allow_redirects=False,
                                              timeout=(min(timeout[0], 6, remaining), min(timeout[1], remaining)))

                    def retry_recording(headers):
                        nonlocal origin
                        # Keep If-Range on the original server. Without a strong
                        # ETag, try another route and compare every delivered byte.
                        if not headers:
                            origin = next(candidates, selected)
                        return open_recording(origin, headers)

                    with open_recording(selected, {}) as response:
                        if response.status_code != 200:
                            raise ValueError(f"HTTP {response.status_code}")
                        content_type = response.headers.get("content-type", "").split(";")[0].lower()
                        permitted = ("image/jpeg", "image/png", "image/gif", "application/octet-stream") if kind == "image" else (
                            "audio/mpeg", "audio/mp3", "audio/mp4", "audio/x-m4a", "application/octet-stream")
                        if content_type not in permitted:
                            raise ValueError("unexpected Hymn resource content type")
                        total = int(response.headers.get("content-length", 0))
                        if total > maximum or (total and total < 1024):
                            raise ValueError("recording response exceeds permitted size")
                        size, prefix = 0, bytearray()
                        with partial.open("wb") as stream:
                            # Batch downloads reserve their byte budget up front.
                            # For playback, publish the size only after validating
                            # the first chunk so an error page can still fail over.
                            if progress and on_retry is None:
                                received_any = True
                                progress(partial, 0, total, False)
                            for chunk in audio_chunks(response, retry_recording, partial, total, on_retry):
                                if not chunk:
                                    continue
                                if len(prefix) < 12:
                                    prefix.extend(chunk[:12 - len(prefix)])
                                if size < 12 <= len(prefix):
                                    if kind == "image":
                                        image_extension(prefix)
                                    elif not audio_extension(prefix):
                                        raise ValueError("recording has no supported audio signature")
                                    if progress and on_retry is not None:
                                        received_any = True
                                        progress(partial, 0, total, False)
                                size += len(chunk)
                                if size > maximum:
                                    raise ValueError("recording response exceeds permitted size")
                                stream.write(chunk)
                                if progress:
                                    stream.flush()
                                    if size < 12 and on_retry is not None:
                                        continue
                                    received_any = True
                                    progress(partial, size, total, False)
                        if size < 1024 or (total and size != total):
                            raise ValueError("incomplete recording response")
                        with rename_lock if rename_lock is not None else nullcontext():
                            partial.replace(output)
                            if progress:
                                progress(output, size, total or size, True)
                        if origin != preferred:
                            with suppress(OSError):
                                write_json(preference, dict(schema_version=1, source=HOSTS_URL,
                                                            origin=origin, saved=time.time()))
                        return dict(status=200, url=canonical_url(recording, kind), origin=origin,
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
