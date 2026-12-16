#!/usr/bin/env python3
"""Repeatable library audit and bounded, resumable public-media acquisition.

Original databases and resources are read-only. Only this client's regenerable
audio cache, separate score assets, and Automation state are written. No lyrics
recognition, alignment, purchases, browser interaction, or remote uploads.
"""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import contextmanager
import csv
import fcntl
import hashlib
from html.parser import HTMLParser
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, quote, unquote, urljoin, urlparse

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "Scripts") not in sys.path:
    sys.path.insert(0, str(ROOT / "Scripts"))
import hymnal_metadata as metadata
import hymnal_service as hymn_service
import hymnal_recordings as recording_metadata
DEFAULT_LIBRARY = Path.home() / "Library/Application Support/HymnalMusic/LibraryData"
DEFAULT_BOOKS = ["小羊诗歌", "赞美之泉", "灵栖清泉"]
APPLE_EPOCH = 978307200
MB = 1_000_000
STAGES = {"audio", "scores", "metadata", "covers"}


def pipeline_config(path):
    config = read_json(path)
    if config.get("schema_version") != 1 or not isinstance(config.get("stages"), list) or set(config["stages"]) - STAGES:
        raise ValueError("pipeline config requires schema_version=1 and known stages")
    options = config.get("metadata", {})
    if not isinstance(options, dict) or not isinstance(options.get("sources"), list) or set(options["sources"]) - metadata.SOURCE_PRIORITIES.keys():
        raise ValueError("pipeline metadata contains an unknown source")
    for name in ["cover_min_side", "cover_max_bytes", "cover_budget_mb", "cover_limit_mb"]:
        if not isinstance(options.get(name), int) or options[name] < 0:
            raise ValueError("invalid pipeline option: " + name)
    return config


class Deferred(Exception):
    """An intentional budget, application-state, or missing-provider deferral."""


def log(message):
    print(message, flush=True)


def read_json(path, default=None):
    if not path.exists():
        return {} if default is None else default
    # Do not turn a corrupt existing manifest into an empty replacement.
    return json.loads(path.read_text())


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".batch-tmp")
    with temporary.open("w") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.flush()
        os.fsync(handle.fileno())
    temporary.replace(path)


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def fingerprint(path):
    item = path.stat()
    return f"{item.st_dev}:{item.st_ino}:{item.st_size}:{item.st_mtime_ns}"


def inside_file(root, name):
    if not isinstance(name, str) or not name or Path(name).name != name:
        return None
    path = root / name
    return path if path.is_file() and not path.is_symlink() else None


def app_running():
    result = subprocess.run(["/bin/ps", "-axo", "comm="], capture_output=True, text=True, check=True)
    return any(line.strip().endswith("/Contents/MacOS/HymnalMusic") for line in result.stdout.splitlines())


def require_closed():
    if app_running():
        raise Deferred("app_running: 保留批处理进度；退出诗歌本 Music 后重跑以发布资源")


@contextmanager
def exclusive(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Deferred("另一个批处理正在运行；本次不重复启动")
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


class State:
    def __init__(self, root):
        self.root = root
        root.mkdir(parents=True, exist_ok=True)
        # The caller holds batch.lock. Only remove this script's abandoned work
        # directories; published files and original resources are outside work/.
        work = root / "work"
        if work.is_dir():
            for path in work.iterdir():
                if path.is_dir() and not path.is_symlink() and re.fullmatch(r"[0-9a-f]{10}-[A-Za-z0-9_-]+", path.name):
                    shutil.rmtree(path)
        self.db = sqlite3.connect(root / "state.sqlite3")
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS files (
                path TEXT PRIMARY KEY, stamp TEXT NOT NULL, digest TEXT NOT NULL, metadata TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS jobs (
                key TEXT PRIMARY KEY, kind TEXT NOT NULL, url TEXT NOT NULL, page TEXT NOT NULL,
                songs TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0,
                retry_at REAL NOT NULL DEFAULT 0, error TEXT, path TEXT, digest TEXT,
                source_bytes INTEGER NOT NULL DEFAULT 0, bytes INTEGER NOT NULL DEFAULT 0, updated REAL NOT NULL);
        """)
        columns = {row[1] for row in self.db.execute("PRAGMA table_info(jobs)")}
        for column in ["download_seconds", "validation_seconds"]:
            if column not in columns:
                self.db.execute("ALTER TABLE jobs ADD COLUMN " + column + " REAL")
        self.db.execute("UPDATE jobs SET status='pending',error='interrupted; resume pending' WHERE status='running'")
        self.db.commit()

    def file(self, path):
        row = self.db.execute("SELECT * FROM files WHERE path=?", (str(path),)).fetchone()
        if row and row["stamp"] == fingerprint(path):
            return dict(digest=row["digest"], **json.loads(row["metadata"]))
        return None

    def save_file(self, path, digest, metadata):
        self.db.execute("INSERT OR REPLACE INTO files VALUES (?,?,?,?)", (str(path), fingerprint(path), digest, json.dumps(metadata)))
        self.db.commit()

    def plan(self, kind, url, page, songs):
        key = hashlib.sha256((kind + "\n" + url).encode()).hexdigest()
        previous = self.db.execute("SELECT songs FROM jobs WHERE key=?", (key,)).fetchone()
        expanded = bool(previous and not set(songs).issubset(json.loads(previous["songs"])))
        if previous:
            songs = sorted(set(songs).union(json.loads(previous["songs"])))
        self.db.execute("""INSERT INTO jobs(key,kind,url,page,songs,updated) VALUES (?,?,?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET songs=excluded.songs,page=excluded.page""",
            (key, kind, url, page, json.dumps(sorted(set(songs))), time.time()))
        self.db.commit()
        if expanded:
            self.update(key, status="pending")
        return key

    def update(self, key, **fields):
        fields["updated"] = time.time()
        self.db.execute("UPDATE jobs SET " + ",".join(name + "=?" for name in fields) + " WHERE key=?", (*fields.values(), key))
        self.db.commit()

    def jobs(self, keys=None):
        rows = [dict(row) for row in self.db.execute("SELECT * FROM jobs ORDER BY CASE kind WHEN 'vocal' THEN 0 WHEN 'score' THEN 1 ELSE 2 END,url")]
        return [row for row in rows if keys is None or row["key"] in keys]


class Media:
    def __init__(self, state_root):
        self.helper = state_root / "bin/batch-media"
        source = ROOT / "Scripts/batch_media.swift"
        if not self.helper.exists() or self.helper.stat().st_mtime < source.stat().st_mtime:
            self.helper.parent.mkdir(parents=True, exist_ok=True)
            log("编译后台媒体检查工具…")
            subprocess.run(["xcrun", "swiftc", "-O", str(source), "-framework", "PDFKit", "-o", str(self.helper)], check=True)

    def call(self, operation, items, *extra):
        if not items:
            return []
        output = subprocess.check_output([str(self.helper), operation, *map(str, extra)], input=json.dumps(list(map(str, items))).encode())
        return json.loads(output)

    def normalize(self, items):
        return self.call("normalize", items)

    def inspect(self, items):
        return self.call("inspect", items)


class Links(HTMLParser):
    def __init__(self, text, base):
        super().__init__(convert_charrefs=True)
        self.base, self.rows, self.href, self.label = base, [], None, []
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        if tag == "a":
            self.href = dict(attrs).get("href")
            self.label = []

    def handle_data(self, text):
        if self.href is not None:
            self.label.append(text)

    def handle_endtag(self, tag):
        if tag == "a" and self.href is not None:
            url = urljoin(self.base, self.href)
            parsed = urlparse(url)
            if parsed.scheme == "https" and parsed.netloc == "w247.net":
                self.rows.append((url, "".join(self.label).strip()))
            self.href = None


class Budget:
    def __init__(self, limits):
        self.limits = limits
        self.used = Counter()
        self.reserved = Counter()
        self.lock = threading.Lock()

    def reserve(self, kind, amount):
        with self.lock:
            if self.used[kind] + self.reserved[kind] + amount > self.limits[kind]:
                raise Deferred(f"{kind}_budget: 达到本次下载预算，重跑可继续")
            self.reserved[kind] += amount

    def finish(self, kind, reserved, received):
        with self.lock:
            self.reserved[kind] -= reserved
            self.used[kind] += received


class Network:
    def __init__(self, state_root, budget, interval, reserve_bytes, attempts=2, dns_seed=None):
        spec = importlib.util.spec_from_file_location("hymnal_verified_network", ROOT / "Scripts/hymnal_network.py")
        self.bridge = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.bridge)
        self.root = state_root
        self.budget = budget
        self.interval, self.reserve_bytes, self.attempts = interval, reserve_bytes, attempts
        self.lock = threading.Lock()
        self.last_request = 0
        self.stop = threading.Event()
        self.service_request_count = 0
        self.cache = state_root / "dns"
        self.cache.mkdir(exist_ok=True)
        if dns_seed and dns_seed.is_file() and not (self.cache / dns_seed.name).exists():
            # Reuse the application's verified public DNS evidence; the bridge
            # still enforces its timestamp, public-IP, certificate and ECH checks.
            try:
                payload = read_json(dns_seed)
                self.bridge.parse_record(payload["response"])
                atomic_json(self.cache / dns_seed.name, payload)
            except (ValueError, KeyError, TypeError):
                pass  # DNS is regenerable; manifests use strict error handling.
        self.record_lock = threading.Lock()
        self.original_record = self.bridge.record
        self.record_value, self.record_until = None, 0
        self.bridge.record = self.cached_record
        # Resolve lazily: a fully cached metadata run does not require DNS/network.

    def cached_record(self, cache):
        # Cache the validated result within this batch. This also prevents all
        # workers retrying the same unavailable DNS services simultaneously.
        with self.record_lock:
            if self.record_value is None or time.monotonic() >= self.record_until:
                self.record_value = self.original_record(cache)
                self.record_until = time.monotonic() + 300
            return self.record_value

    def download(self, url, output, kind, maximum):
        # The shared bridge validates scheme/host/TLS/public address/redirects/length.
        output.parent.mkdir(parents=True, exist_ok=True)
        for attempt in range(self.attempts):
            with self.budget.lock:
                if self.budget.used[kind] + self.budget.reserved[kind] >= self.budget.limits[kind]:
                    raise Deferred("network_budget: 本轮下载预算已用完，保留任务待续跑")
            if self.stop.is_set():
                raise Deferred("interrupted")
            if shutil.disk_usage(output.parent).free < self.reserve_bytes + maximum * 4:
                raise Deferred("disk_reserve: 空闲磁盘不足，保留任务待续跑")
            with self.lock:
                delay = max(0, self.last_request + self.interval - time.monotonic())
                if self.stop.wait(delay):
                    raise Deferred("interrupted")
                self.last_request = time.monotonic()
            reserved = received = 0

            def progress(_path, size, total, _complete):
                nonlocal reserved, received
                if self.stop.is_set():
                    raise Deferred("interrupted")
                if not reserved:
                    amount = total or maximum
                    self.budget.reserve(kind, amount)
                    reserved = amount
                received = size

            try:
                return self.bridge.fetch(url, output, self.cache, maximum, progress, timeout=(8, 45), max_seconds=53)
            except Deferred:
                raise
            except Exception:
                if attempt + 1 == self.attempts:
                    raise
                if self.stop.wait(min(8, 2 ** attempt)):
                    raise Deferred("interrupted")
            finally:
                self.budget.finish(kind, reserved, received)

    def html(self, url):
        path = self.root / "web" / (hashlib.sha256(url.encode()).hexdigest() + ".html")
        if not path.exists() or time.time() - path.stat().st_mtime > 86400:
            self.download(url, path, "web", 5 * MB)
        text = path.read_text(encoding="utf-8")
        if "<html" not in text.lower() or "<a" not in text.lower():
            path.unlink(missing_ok=True)
            raise ValueError("not an HTML song/catalog page")
        return text

    def service_request(self, url, headers, probe_id=None):
        """Share request pacing, retry and byte budgets with metadata discovery."""
        from curl_cffi import CurlOpt, requests
        maximum = 4096 if probe_id is not None else 2 * MB
        for attempt in range(self.attempts):
            if self.stop.is_set():
                raise Deferred("interrupted")
            if shutil.disk_usage(self.root).free < self.reserve_bytes + maximum * 2:
                raise Deferred("disk_reserve: 保留音源映射进度待续跑")
            with self.lock:
                if self.stop.wait(max(0, self.last_request + self.interval - time.monotonic())):
                    raise Deferred("interrupted")
                self.last_request = time.monotonic()
                self.service_request_count += 1
            self.budget.reserve("web", maximum)
            received = 0
            try:
                with requests.Session(verify=True, curl_options={CurlOpt.TIMEOUT_MS: 12000}) as session:
                    if probe_id is not None:
                        base = hymn_service.BACKUP_BASE if attempt else hymn_service.DOWNLOAD_BASE
                        url = hymn_service.signed_url(base, probe_id)
                    with session.stream("GET", url, headers={**hymn_service.client_headers(), **headers},
                                        timeout=(6, 12), allow_redirects=False) as response:
                        if response.status_code >= 500 or response.status_code == 429:
                            raise ValueError(f"temporary original service HTTP {response.status_code}")
                        body = bytearray()
                        for chunk in response.iter_content(1024 if probe_id is not None else 8192):
                            body.extend(chunk)
                            received = len(body)
                            if probe_id is not None:
                                break
                            if received > maximum:
                                raise ValueError("original service metadata exceeds byte limit")
                        if probe_id is not None:
                            audio = body.startswith(b"ID3") or (len(body) >= 2 and body[0] == 255 and body[1] & 224 == 224)
                            content_type = response.headers.get("content-type", "").split(";")[0].lower()
                            valid_range = response.status_code != 206 or response.headers.get("content-range", "").startswith("bytes 0-")
                            return dict(recording_id=probe_id, passed=response.status_code in (200, 206) and valid_range and audio
                                        and content_type in ("audio/mpeg", "audio/mp3", "application/octet-stream"),
                                        status=response.status_code, content_type=content_type, verified_tls=True,
                                        checked_bytes=received, validation="MP3_prefix_not_full_decode")
                        if response.status_code != 200:
                            raise ValueError(f"original service HTTP {response.status_code}")
                        return json.loads(body)
            except Deferred:
                raise
            except Exception:
                if attempt + 1 == self.attempts:
                    raise
                if self.stop.wait(min(8, 2 ** attempt)):
                    raise Deferred("interrupted")
            finally:
                self.budget.finish("web", maximum, received)

    def recording_json(self, path, parameters, headers):
        if path not in ("/catalogue/bi", "/music"):
            raise ValueError("unknown public recording relation endpoint")
        from urllib.parse import urlencode
        url = hymn_service.CONTROL_BASE + path + ("?" + urlencode(parameters) if parameters else "")
        return self.service_request(url, headers)

    def recording_probe(self, recording):
        return self.service_request(hymn_service.canonical_url(recording),
                                    {"Range": "bytes=0-1023"}, recording)


def readonly(path):
    return sqlite3.connect("file:" + quote(str(path)) + "?mode=ro", uri=True)


def catalog(library, books):
    with readonly(library / "db/booksV5.db") as database:
        database.row_factory = sqlite3.Row
        where = " WHERE b.name IN (" + ",".join("?" for _ in books) + ")" if books else ""
        songs = [dict(row) for row in database.execute("""SELECT i.id,i.bookid,b.name AS book,COALESCE(i.n,'') AS title,
            i.no AS number,COALESCE(i.mt,'') AS variant,COALESCE(i.gid,0) AS vocal_id,
            COALESCE(i.bid,0) AS backing_id FROM Image i JOIN Book b ON b.id=i.bookid""" + where + " ORDER BY b.id,i.no,i.mt", books)]
    if not songs:
        raise ValueError("没有找到选定歌本；检查 --library-root / --book")
    try:
        document = read_json(library / "Metadata/manifest.json")
        entities = document.get("entities", {}) if document.get("schema_version") == 1 else {}
    except (ValueError, OSError, AttributeError):
        entities = {}
    for song in songs:
        song["catalog_vocal_id"], song["catalog_backing_id"] = song["vocal_id"], song["backing_id"]
        entry = entities.get(f"song:{song['id']}", {})
        if not isinstance(entry, dict):
            continue
        fields = entry.get("fields", {})
        provenance = entry.get("provenance", {})
        if not isinstance(fields, dict) or not isinstance(provenance, dict):
            continue
        if song["book"] == "小羊诗歌":
            origin = provenance.get("title", {})
            page = origin.get("source") if isinstance(origin, dict) else None
            if (isinstance(page, str) and fields.get("catalog_book") == song["book"]
                    and type(fields.get("catalog_number")) is int and fields["catalog_number"] == song["number"]
                    and origin.get("provider") == "lamb_official"
                    and re.fullmatch(r"https://w247\.net/songs/[^?#\s]+", page)):
                song["official_page"] = page
        recording_source = provenance.get(recording_metadata.FIELD, {})
        if not isinstance(recording_source, dict) or recording_source.get("provider") not in ("hymn_service", "manual"):
            continue
        ids = recording_metadata.effective_ids(fields.get(recording_metadata.FIELD), song)
        for kind, recording in ids.items():
            if song[kind + "_id"] <= 0:
                song[kind + "_id"] = recording
    return songs


def audit(library, songs, state, media):
    assets = read_json(library / "LocalAssets/assets.json")
    tracks = read_json(library / "AudioCache/tracks.json")
    audio_ids, scores = {}, defaultdict(dict)
    for path in sorted((library / "诗歌本").rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        if path.suffix.lower() in (".mp3", ".m4a", ".wav") and "music" in path.parts:
            key = path.stem.removeprefix("u")
            if key.isdigit() and (int(key) not in audio_ids or path.stem.startswith("u")):
                audio_ids[int(key)] = path
        elif path.parent.name == "歌谱" and path.suffix.lower() in (".jpg", ".jpeg", ".png", ".pdf"):
            match = re.match(r"^(\d+[a-z]*)\s", path.name)
            if match:
                scores[path.parent.parent.name][match[1]] = path
    names = media.normalize([song["title"] for song in songs])
    words = {}
    with readonly(library / "db/offline.db") as database:
        for offset in range(0, len(songs), 800):
            ids = [song["id"] for song in songs[offset:offset + 800]]
            words.update(database.execute("SELECT id,content FROM words WHERE id IN (" + ",".join("?" for _ in ids) + ")", ids))
    normalized_words = media.normalize([words.get(song["id"], "") or "" for song in songs])
    all_files = set(audio_ids.values())
    all_files.update(path for entries in scores.values() for path in entries.values())
    all_files.update(path for value in assets.values() if (path := inside_file(library / "LocalAssets", value)))
    all_files.update(path for item in tracks.values() if (path := inside_file(library / "AudioCache", item["filename"])))
    info, changed_scores = {}, []
    for path in sorted(all_files):
        saved = state.file(path)
        if saved:
            info[str(path)] = saved
        elif path.suffix.lower() in (".jpg", ".jpeg", ".png", ".pdf", ".tiff"):
            changed_scores.append(path)
        else:
            metadata = audio_info(path)
            metadata["kind"] = "audio"
            digest = sha256(path)
            state.save_file(path, digest, metadata)
            info[str(path)] = dict(digest=digest, **metadata)
    for row in media.inspect(changed_scores):
        path = Path(row.pop("path"))
        row["kind"] = "score"
        digest = sha256(path)
        state.save_file(path, digest, row)
        info[str(path)] = dict(digest=digest, **row)
    for path, row in info.items():
        if re.fullmatch(r"[0-9a-f]{64}", Path(path).stem) and Path(path).stem != row["digest"]:
            row["valid"] = False
            row["error"] = "content_hash_mismatch"

    def usable(path):
        return path if path and info.get(str(path), {}).get("valid") else None

    groups = defaultdict(list)
    for song, name, word in zip(songs, names, normalized_words):
        song["title_key"] = name
        song["lyrics_digest"] = hashlib.sha256(word.encode()).hexdigest() if word else None
        original = usable(inside_file(library / "LocalAssets", assets.get(f"original-{song['id']}"))) or usable(scores[song["book"]].get(str(song["number"]) + song["variant"]))
        song["original_score"] = str(original) if original else ""
        preferred = usable(inside_file(library / "LocalAssets", assets.get(f"score-{song['id']}")))
        song["score"] = str(preferred) if preferred else song["original_score"]
        for role in ("vocal", "backing"):
            imported = inside_file(library / "LocalAssets", assets.get(f"audio-{song['id']}-{'true' if role == 'backing' else 'false'}"))
            item = tracks.get(f"{song['id']}-{role}", {})
            cached = inside_file(library / "AudioCache", item.get("filename"))
            path = usable(imported) or usable(cached) or usable(audio_ids.get(song[role + "_id"]))
            song[role] = str(path) if path else ""
        groups[name].append(song)
    versions = []
    for name, rows in groups.items():
        if len(rows) > 1:
            hashes = defaultdict(list)
            for row in rows:
                hashes[row["lyrics_digest"] or "missing_lyrics"].append(row["id"])
            versions.append({"title": rows[0]["title"], "title_key": name, "song_ids": [s["id"] for s in rows],
                             "exact_normalized_lyrics_groups": dict(hashes), "recordings_merged": False})
    by_hash = defaultdict(list)
    for path, row in info.items():
        by_hash[row["digest"]].append(path)
    duplicates = [dict(digest=key, files=paths, action="reported_originals_preserved") for key, paths in by_hash.items() if len(paths) > 1]
    return {"songs": songs, "versions": versions, "files": info, "byte_duplicates": duplicates}


def audio_info(path, decode=False):
    result = subprocess.run(["/opt/homebrew/bin/ffprobe", "-v", "error", "-show_entries", "format=duration,bit_rate,size", "-of", "json", str(path)], capture_output=True, text=True, timeout=60)
    try:
        data = json.loads(result.stdout)["format"]
        duration = float(data["duration"])
        if result.returncode or not 1 < duration < 86400:
            raise ValueError("invalid duration")
        if decode:
            subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-xerror", "-nostdin", "-i", str(path), "-f", "null", "-"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=180)
        return dict(valid=True, duration=duration, bitrate=int(data.get("bit_rate", 0)), bytes=path.stat().st_size, full_decode=decode)
    except (ValueError, KeyError, subprocess.SubprocessError) as error:
        return dict(valid=False, error=str(error)[:160])


def parse_page(text, page, media):
    links = Links(text, page).rows
    labels = media.normalize([label for _, label in links])
    found = {}
    for kind, wanted, suffix in [("vocal", "mp3原唱音乐", ".mp3"), ("backing", "mp3伴奏音乐", ".mp3"), ("score", "pdf单页谱", ".pdf")]:
        urls = {url for (url, _), label in zip(links, labels) if label == wanted and urlparse(url).path.lower().endswith(suffix)}
        if kind == "score" and not urls:
            urls = {url for (url, _), label in zip(links, labels) if label == "pdfa5歌谱" and urlparse(url).path.lower().endswith(".pdf")}
        if len(urls) == 1:
            found[kind] = urls.pop()
        elif len(urls) > 1:
            found[kind + "_error"] = "ambiguous_resource_links"
    return found


def resolve_lamb(songs, network, media, workers):
    url = "https://w247.net/catalog/"
    links = Links(network.html(url), url).rows
    labels = media.normalize([label for _, label in links])
    candidates = defaultdict(set)
    for (page, _), label in zip(links, labels):
        if urlparse(page).path.startswith("/songs/"):
            candidates[label].add(page)
    if not candidates:
        raise ValueError("官网目录未解析到歌曲链接；缓存不作为有效目录发布")
    pages, problems = defaultdict(list), []
    for song in songs:
        if song["book"] != "小羊诗歌":
            song["source_status"] = "provider_unavailable"
            continue
        matches = candidates[song["title_key"]]
        if len(matches) != 1:
            song["source_status"] = "ambiguous_title" if matches else "title_not_in_official_catalog"
            continue
        page = next(iter(matches))
        song["page"] = page
        pages[page].append(song["id"])
    resources = []
    atomic_json(network.root / "progress.json", dict(phase="resolve_pages", completed=0, total=len(pages)))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {pool.submit(network.html, page): page for page in sorted(pages)}
        try:
            for index, future in enumerate(as_completed(futures), 1):
                page = futures[future]
                try:
                    resources.append({"page": page, "song_ids": pages[page], **parse_page(future.result(), page, media)})
                except Exception as error:
                    problems.append(dict(page=page, song_ids=pages[page], error=str(error)[:240]))
                atomic_json(network.root / "progress.json", dict(phase="resolve_pages", completed=index, total=len(pages), errors=len(problems)))
                if index % 10 == 0 or index == len(pages):
                    log(f"官网目录解析 {index}/{len(pages)}，失败 {len(problems)}")
        except KeyboardInterrupt:
            network.stop.set()
            for future in futures:
                future.cancel()
            raise
    by_id = {song_id: resource for resource in resources for song_id in resource["song_ids"]}
    for song in songs:
        if "source_status" not in song:
            resource = by_id.get(song["id"])
            song["source_status"] = ("resolved" if any(k in resource for k in ["score", "vocal", "backing"]) else "no_usable_media") if resource else "retryable_page_error"
    return resources, problems


def indexed_lamb_audio(songs, resources, include_backing):
    """Reuse a permanent audio link only for its published song ID and matching page."""
    selected = {song["id"]: song for song in songs if song.get("official_page")}
    counts = Counter(song_id for row in resources for song_id in row["song_ids"])
    kinds = ("vocal", "backing") if include_backing else ("vocal",)
    for row in resources:
        ids = [song_id for song_id in row["song_ids"] if song_id in selected and counts[song_id] == 1
               and selected[song_id]["official_page"] == row.get("page")]
        if not ids:
            continue
        if all(isinstance(row.get(kind), str) and re.fullmatch(r"https://w247\.net/files/songs/[^?#\s]+\.mp3", row[kind])
               for kind in kinds):
            yield dict(row, song_ids=ids)


def resolve(songs, network, media, workers, audio_index=(), include_backing=False):
    """Resolve exact legacy recording IDs and independent Lamb catalog pages."""
    resources = list(indexed_lamb_audio(songs, audio_index, include_backing))
    indexed = {song_id for resource in resources for song_id in resource["song_ids"]}
    problems, lamb = [], []
    for song in songs:
        if song["id"] in indexed:
            song["source_status"] = "resolved"
            song["page"] = song["official_page"]
        elif song["book"] == "小羊诗歌":
            song.pop("source_status", None)
            lamb.append(song)
        else:
            resource = dict(page="https://12180.net/", song_ids=[song["id"]], provider=hymn_service.PROVIDER)
            resource["score"] = hymn_service.image_url(song["id"])
            for kind in ("vocal", "backing"):
                if song[kind + "_id"] > 0:
                    resource[kind] = hymn_service.canonical_url(song[kind + "_id"])
            song["source_status"] = "resolved" if "vocal" in resource or "backing" in resource else "score_only"
            resources.append(resource)
    if lamb:
        try:
            resolved, failed = resolve_lamb(lamb, network, media, workers)
            resources.extend(resolved)
            problems.extend(failed)
        except Exception as error:
            for song in lamb:
                song["source_status"] = "retryable_page_error"
            problems.append(dict(provider="lamb_official", error=str(error)[:240]))
    return resources, problems


def cache_usage(root):
    # Include untracked audio files so a stale manifest cannot hide capacity use.
    return sum(path.stat().st_size for path in root.glob("*") if path.is_file() and not path.is_symlink() and path.suffix.lower() in (".m4a", ".mp3", ".wav"))


def app_preference(key, default):
    value = subprocess.run(["/usr/bin/defaults", "read", "local.hymnal.music", "HymnalMusic." + key], capture_output=True, text=True)
    try:
        return int(value.stdout.strip()) if value.returncode == 0 else default
    except ValueError:
        return default


def configured_cache_limit():
    return max(0, app_preference("cacheLimitMB", 1000))


def storage_inventory(library, automation):
    locations = {"audio_cache": library / "AudioCache", "score_and_manual_assets": library / "LocalAssets",
                 "imported_originals": library / "诗歌本", "metadata_and_covers": library / "Metadata", "databases": library / "db",
                 "automation": automation, "existing_engines": library.parent / "engines",
                 "historical_experiments": ROOT / "experiments", "app_builds": ROOT / "build"}
    result = {}
    for label, directory in locations.items():
        logical = allocated = count = 0
        inodes = set()
        for folder, directories, names in os.walk(directory, followlinks=False):
            directories[:] = [name for name in directories if not (Path(folder) / name).is_symlink()]
            for name in names:
                path = Path(folder) / name
                if path.is_symlink():
                    continue
                try:
                    stat = path.stat()
                except FileNotFoundError:
                    continue
                logical += stat.st_size
                count += 1
                identity = (stat.st_dev, stat.st_ino)
                if identity not in inodes:
                    allocated += stat.st_blocks * 512
                    inodes.add(identity)
        result[label] = dict(path=str(directory), files=count, logical_bytes=logical,
                             allocated_bytes_before_apfs_clone_sharing=allocated)
    return result


def publish_audio(library, job, source, result, limit):
    require_closed()
    root = library / "AudioCache"
    root.mkdir(parents=True, exist_ok=True)
    tracks = read_json(root / "tracks.json")
    digest = sha256(result)
    with result.open("rb") as audio:
        extension = hymn_service.audio_extension(audio.read(12)) or result.suffix.lower()
    name = digest + extension
    target = root / name
    previous_size = target.stat().st_size if inside_file(root, name) else 0
    additional = max(0, result.stat().st_size - previous_size)
    if cache_usage(root) + additional > limit:
        # A bulk prefetch must not repeatedly evict earlier jobs from the same batch.
        raise Deferred("cache_limit: 停止预取，保留现有缓存；可增加容量后续跑")
    if not inside_file(root, name) or sha256(target) != digest:
        os.replace(result, target)
    else:
        result.unlink(missing_ok=True)
    imported = read_json(library / "LocalAssets/assets.json")
    for song_id in json.loads(job["songs"]):
        key = f"{song_id}-{job['kind']}"
        previous = inside_file(root, tracks.get(key, {}).get("filename"))
        if previous and audio_info(previous)["valid"]:
            continue
        if inside_file(library / "LocalAssets", imported.get(f"audio-{song_id}-{'true' if job['kind'] == 'backing' else 'false'}")):
            continue
        provider = "小羊诗歌官网" if urlparse(job["url"]).hostname == "w247.net" else hymn_service.PROVIDER
        tracks[key] = dict(songID=song_id, backing=job["kind"] == "backing", filename=name, provider=provider,
                           page=job["page"], source=job["url"], sourceBytes=source, cachedBytes=target.stat().st_size,
                           lastAccess=time.time() - APPLE_EPOCH, keepOffline=False)
    atomic_json(root / "tracks.json", tracks)
    return target


def publish_score(library, job, result):
    require_closed()
    root = library / "LocalAssets"
    root.mkdir(parents=True, exist_ok=True)
    assets = read_json(root / "assets.json")
    original = job.get("url", "").startswith(hymn_service.CANONICAL_BASE + "/download/image?")
    name = sha256(result) + (result.suffix if original else ".pdf")
    target = root / name
    if not inside_file(root, name) or sha256(target) != Path(name).stem:
        os.replace(result, target)
    for song_id in json.loads(job["songs"]):
        key = f"{'original' if original else 'score'}-{song_id}"
        previous = inside_file(root, assets.get(key))
        corrupted_hash = previous and re.fullmatch(r"[0-9a-f]{64}", previous.stem) and sha256(previous) != previous.stem
        if not previous or corrupted_hash:
            assets[key] = name  # Preserve an existing user-selected score.
    atomic_json(root / "assets.json", assets)
    return target


def reuse_audio(library, job):
    """An exact source URL reuses an existing recording without downloading it again."""
    require_closed()
    root = library / "AudioCache"
    tracks = read_json(root / "tracks.json")
    existing = next((item for item in tracks.values() if item.get("source") == job["url"]
                     and item.get("backing") == (job["kind"] == "backing")
                     and inside_file(root, item.get("filename"))), None)
    if not existing:
        return None
    path = root / existing["filename"]
    if not audio_info(path)["valid"]:
        return None
    digest = sha256(path)
    if re.fullmatch(r"[0-9a-f]{64}", path.stem) and digest != path.stem:
        return None
    imported = read_json(library / "LocalAssets/assets.json")
    for song_id in json.loads(job["songs"]):
        key = f"{song_id}-{job['kind']}"
        if key in tracks and inside_file(root, tracks[key]["filename"]):
            continue
        if inside_file(library / "LocalAssets", imported.get(f"audio-{song_id}-{'true' if job['kind'] == 'backing' else 'false'}")):
            continue
        tracks[key] = dict(existing, songID=song_id, page=job["page"],
                           lastAccess=time.time() - APPLE_EPOCH, keepOffline=False)
    atomic_json(root / "tracks.json", tracks)
    return path


def trim_non_audio_trailer(path):
    """Preserve every MP3 frame; remove only a tiny final non-frame packet."""
    original = audio_info(path)
    if not original.get("valid") or path.suffix.lower() != ".mp3":
        return None
    target = path.with_name(path.stem + ".trimmed.mp3")
    try:
        result = subprocess.run(["/opt/homebrew/bin/ffprobe", "-v", "error", "-select_streams", "a:0",
                                 "-show_packets", "-show_entries", "packet=pos,size", "-of", "json", str(path)],
                                capture_output=True, text=True, check=True, timeout=60)
        if len(result.stdout) > 16 * MB:
            return None
        packets = json.loads(result.stdout)["packets"]
        if len(packets) < 2:
            return None
        last, previous = packets[-1], packets[-2]
        position, size = int(last["pos"]), int(last["size"])
        if not 0 < size <= 256 or position + size != path.stat().st_size or int(previous["pos"]) + int(previous["size"]) != position:
            return None
        with path.open("rb") as source:
            source.seek(position)
            trailer = source.read(size)
            if any(trailer[i] == 255 and trailer[i + 1] & 224 == 224 for i in range(len(trailer) - 1)):
                return None
            source.seek(0)
            with target.open("wb") as output:
                remaining = position
                while remaining:
                    block = source.read(min(remaining, MB))
                    if not block:
                        raise ValueError("source changed during trailer validation")
                    output.write(block)
                    remaining -= len(block)
        cleaned = audio_info(target, decode=True)
        if cleaned.get("valid") and abs(cleaned["duration"] - original["duration"]) < .05:
            return target
    except (ValueError, KeyError, IndexError, OSError, subprocess.SubprocessError):
        pass
    target.unlink(missing_ok=True)
    return None


def smaller_aac(path, before, aac_kbps):
    if not before["valid"] or before["bitrate"] <= aac_kbps * 1000 + 12000:
        return None
    target = path.with_suffix(".m4a")
    if target == path:
        return None
    try:
        # -xerror validates the input during the full conversion, in one pass.
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-xerror", "-nostdin", "-y",
                        "-i", str(path), "-map", "0:a:0", "-c:a", "aac_at", "-aac_at_quality", "2",
                        "-b:a", f"{aac_kbps}k", "-movflags", "+faststart", str(target)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=180, check=True)
        after = audio_info(target, decode=True)
        if (after["valid"] and abs(after["duration"] - before["duration"]) < .15
                and target.stat().st_size < path.stat().st_size):
            return target
    except subprocess.SubprocessError:
        pass
    target.unlink(missing_ok=True)
    return None


def prepare_audio(path, compress, aac_kbps=128):
    if compress:
        encoded = smaller_aac(path, audio_info(path), aac_kbps)
        if encoded:
            return encoded
    if audio_info(path, decode=True)["valid"]:
        return path
    cleaned = trim_non_audio_trailer(path)
    if not cleaned:
        raise ValueError("音频完整解码校验失败")
    if compress:
        return smaller_aac(cleaned, audio_info(cleaned), aac_kbps) or cleaned
    return cleaned


class ResourceHandler:
    def __init__(self, budget, extension, maximum, prepare, publish, reuse=None):
        self.budget, self.extension, self.maximum = budget, extension, maximum
        self.prepare, self.publish, self.reuse = prepare, publish, reuse


def resource_handlers(library, media, args):
    """Resource-specific work is registered here; scheduling/retry stays shared."""
    def score_input(path):
        prefix = path.read_bytes()[:16]
        extension = ".pdf" if prefix.startswith(b"%PDF-") else hymn_service.image_extension(prefix)
        typed = path.with_suffix(extension)
        if typed != path:
            path.rename(typed)
        if not media.inspect([typed])[0]["valid"]:
            raise ValueError("歌谱校验失败")
        return typed

    audio = ResourceHandler("audio", ".mp3", 60 * MB,
                            lambda path: prepare_audio(path, not args.no_compress, getattr(args, "aac_kbps", 128)),
                            lambda job, path, size: publish_audio(library, job, size, path, args.cache_limit_mb * MB),
                            lambda job: reuse_audio(library, job))
    return {
        "vocal": audio, "backing": audio,
        "score": ResourceHandler("score", ".pdf", 20 * MB, score_input,
                                 lambda job, path, size: publish_score(library, job, path)),
        "cover": ResourceHandler("cover", ".image", getattr(args, "cover_max_bytes", 10 * MB),
                                 lambda path: metadata.prepare_cover(path, media, getattr(args, "cover_min_side", 256)),
                                 lambda job, path, size: metadata.publish_cover(library / "Metadata", job, path, media,
                                                                             getattr(args, "cover_limit_mb", 128) * MB, Deferred),
                                 lambda job: metadata.cover_cached(library / "Metadata", job["url"]))
    }


def execute(jobs, library, state, network, media, args):
    require_closed()
    work = state.root / "work"
    work.mkdir(exist_ok=True)
    pending = []
    reused = 0
    handlers = resource_handlers(library, media, args)
    for job in jobs:
        if job["kind"] not in handlers:
            state.update(job["key"], status="error", error="unknown resource handler")
            continue
        handler = handlers[job["kind"]]
        path = Path(job["path"]) if job["path"] else None
        association_exists = job["kind"] != "cover" or metadata.cover_cached(library / "Metadata", job["url"]) is not None
        if job["status"] == "done" and path and path.is_file() and sha256(path) == job["digest"] and association_exists:
            reused += 1
            continue
        if job["kind"] == "score" and path and path.is_file() and sha256(path) == job["digest"]:
            publish_score(library, job, path)
            state.update(job["key"], status="done", retry_at=0, error=None)
            reused += 1
            continue
        if job["kind"] == "cover" and path and path.is_file() and sha256(path) == job["digest"]:
            require_closed()
            metadata.publish_cover(library / "Metadata", job, path, media, args.cover_limit_mb * MB, Deferred)
            state.update(job["key"], status="done", retry_at=0, error=None)
            reused += 1
            continue
        if handler.reuse:
            existing = handler.reuse(job)
            if existing:
                state.update(job["key"], status="done", path=str(existing), digest=sha256(existing), bytes=existing.stat().st_size, retry_at=0, error=None)
                reused += 1
                continue
        if job["retry_at"] > time.time() and not args.retry_errors:
            continue
        state.update(job["key"], status="pending", error=None)
        pending.append(job)
    log(f"批量资源任务 {len(jobs)}；已验证复用 {reused}；本次待执行 {len(pending)}")
    atomic_json(state.root / "progress.json", dict(phase="download_media", completed=0, total=len(pending), reused=reused))

    def fetch(job):
        handler = handlers[job["kind"]]
        directory = Path(tempfile.mkdtemp(prefix=job["key"][:10] + "-", dir=work))
        path = directory / ("source" + handler.extension)
        try:
            start = time.monotonic()
            parsed = urlparse(job["url"])
            if job["kind"] == "cover" and parsed.scheme == "file" and not parsed.netloc:
                source = Path(unquote(parsed.path))
                if not source.is_file() or source.stat().st_size > handler.maximum:
                    raise ValueError("local cover is missing or too large")
                if shutil.disk_usage(directory).free < args.reserve_free_mb * MB + handler.maximum * 4:
                    raise Deferred("disk_reserve: 本地封面导入延期")
                # Manual covers are copied; their source bytes are never altered.
                shutil.copyfile(source, path)
                expected = parse_qs(parsed.query).get("sha256", [None])[0]
                if expected and sha256(path) != expected:
                    raise Deferred("manual_cover_changed: 本地封面已改变，重跑提取新版本")
                result = {"bytes": path.stat().st_size}
            else:
                if network is None:
                    raise Deferred("offline: remote resource remains pending")
                result = network.download(job["url"], path, handler.budget, handler.maximum)
            downloaded = time.monotonic()
            prepared = handler.prepare(path)
            return directory, prepared, result["bytes"], downloaded - start, time.monotonic() - downloaded
        except Exception:
            shutil.rmtree(directory)
            raise

    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        iterator = iter(pending)
        active = {}

        def schedule():
            for job in iterator:
                state.update(job["key"], status="running", attempts=job["attempts"] + 1)
                active[pool.submit(fetch, job)] = job
                return True
            return False

        for _ in range(args.workers):
            schedule()
        completed = 0
        try:
            while active:
                future = next(as_completed(active))
                job = active.pop(future)
                directory = None
                try:
                    directory, prepared, source_bytes, download_seconds, validation_seconds = future.result()
                    require_closed()
                    target = handlers[job["kind"]].publish(job, prepared, source_bytes)
                    state.update(job["key"], status="done", path=str(target), digest=sha256(target), source_bytes=source_bytes, bytes=target.stat().st_size,
                                 download_seconds=download_seconds, validation_seconds=validation_seconds, retry_at=0, error=None)
                except Deferred as error:
                    state.update(job["key"], status="deferred", error=str(error), retry_at=0)
                except Exception as error:
                    state.update(job["key"], status="error", error=str(error)[:240], retry_at=time.time() + min(3600, 30 * 2 ** min(job["attempts"], 6)))
                finally:
                    if directory:
                        shutil.rmtree(directory, ignore_errors=True)
                completed += 1
                atomic_json(state.root / "progress.json", dict(phase="download_media", completed=completed, total=len(pending), reused=reused))
                if completed % 10 == 0 or completed == len(pending):
                    used = network.budget.used if network else Counter()
                    log(f"资源处理 {completed}/{len(pending)}，下载 {used['audio'] / MB:.1f} MB 音频 / {used['score'] / MB:.1f} MB 歌谱 / {used['cover'] / MB:.1f} MB 封面")
                schedule()
        except KeyboardInterrupt:
            if network:
                network.stop.set()
            for future in active:
                future.cancel()
            raise


def write_report(root, data, jobs, problems, budget=None, library=None, metadata_summary=None, pipeline=None):
    songs = data["songs"]
    summary = dict(songs=len(songs), books=dict(Counter(s["book"] for s in songs)),
                   title_groups_with_versions=len(data["versions"]), audio_available=sum(bool(s["vocal"]) for s in songs),
                   title_groups_with_identical_lyrics=sum(any(key != "missing_lyrics" and len(ids) > 1 for key, ids in row["exact_normalized_lyrics_groups"].items()) for row in data["versions"]),
                   scores_available=sum(bool(s["score"]) for s in songs),
                   source_status=dict(Counter(s.get("source_status", "not_resolved") for s in songs)),
                   job_status=dict(Counter(job["status"] for job in jobs)),
                   low_resolution_images=sum(row.get("quality") == "needs_better_source" for row in data["files"].values()),
                   bytes_downloaded=dict(budget.used) if budget else {})
    if metadata_summary:
        summary["metadata"] = metadata_summary
    if library:
        summary["audio_cache_bytes"] = cache_usage(library / "AudioCache")
        atomic_json(root / "storage.json", storage_inventory(library, root))
    report = dict(generated_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), summary=summary,
                  jobs=jobs, page_errors=problems, byte_duplicates=data["byte_duplicates"],
                  download_limits=dict(budget.limits) if budget else {},
                  pipeline=pipeline,
                  policy={"originals": "read_only", "same_title": "candidate_only", "lyrics": "existing_text_hash_only_no_alignment",
                          "pdf": "official_alternative_original_preserved_quality_not_certified", "downloads": "bounded_and_resumable"})
    report["performance"] = {"kind": "download_and_validation_not_playback_latency", "recorded_jobs": sum(bool(job.get("download_seconds")) for job in jobs),
                             "slowest_downloads": sorted([dict(url=job["url"], seconds=job["download_seconds"], bytes=job["source_bytes"],
                                                               mb_per_second=round(job["source_bytes"] / MB / job["download_seconds"], 3))
                                                           for job in jobs if job.get("download_seconds")], key=lambda row: row["seconds"], reverse=True)[:10]}
    atomic_json(root / "latest.json", report)
    atomic_json(root / "catalog.json", songs)
    atomic_json(root / "versions.json", data["versions"])
    atomic_json(root / "score-quality.json", {path: row for path, row in data["files"].items() if row.get("kind") == "score"})
    with (root / "missing.csv").open("w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["song_id", "book", "title", "number", "variant", "audio_missing", "score_missing", "source_status"])
        for song in songs:
            if not song["vocal"] or not song["score"]:
                writer.writerow([song["id"], song["book"], song["title"], song["number"], song["variant"], not bool(song["vocal"]), not bool(song["score"]), song.get("source_status", "not_resolved")])
    text = ["# 诗歌本自动批处理", "", f"生成于 {report['generated_at']}", "", "```json", json.dumps(summary, ensure_ascii=False, indent=2), "```", "",
            "重复运行同一命令即可续跑；已完成文件验证哈希后复用。预算延期不算成功；错误保留原因和重试时间。",
            "同名不自动合并录音；原图不改写；PDF 容器和图片像素数不证明音符准确。",
            "详情：latest.json、catalog.json、versions.json、score-quality.json、missing.csv、metadata-report.json。", ""]
    (root / "REPORT.md").write_text("\n".join(text))
    return summary


def show_status(root):
    summary = read_json(root / "latest.json").get("summary", {})
    summary["progress"] = read_json(root / "progress.json")
    database = root / "state.sqlite3"
    if database.exists():
        with readonly(database) as db:
            summary["live_job_status"] = dict(db.execute("SELECT status,COUNT(*) FROM jobs GROUP BY status"))
    lock = root / "batch.lock"
    summary["batch_running"] = False
    if lock.exists():
        with lock.open("r") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(handle, fcntl.LOCK_UN)
            except BlockingIOError:
                summary["batch_running"] = True
    print(json.dumps(summary, ensure_ascii=False, indent=2))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", nargs="?", choices=["run", "scan", "status", "metadata", "plan", "sources", "recordings"], default="run")
    parser.add_argument("--config", type=Path, default=ROOT / "Config/pipeline.json")
    parser.add_argument("--stages", help="逗号分隔：audio,scores,metadata,covers；默认使用配置")
    parser.add_argument("--overrides", type=Path, help="人工修订 JSON，默认 Automation/overrides.json")
    parser.add_argument("--library-root", type=Path, default=DEFAULT_LIBRARY)
    parser.add_argument("--state-root", type=Path)
    parser.add_argument("--book", action="append", help="可重复；默认小羊诗歌、赞美之泉、灵栖清泉")
    parser.add_argument("--all-books", action="store_true")
    parser.add_argument("--song-id", type=int, action="append", help="只处理指定歌曲；可重复，便于检查或补采")
    parser.add_argument("--workers", type=int, choices=range(1, 5), default=2)
    parser.add_argument("--interval", type=float, default=.6, help="官网请求最小间隔秒数")
    parser.add_argument("--download-budget-mb", type=int, default=512, help="本次音频网络下载预算")
    parser.add_argument("--score-budget-mb", type=int, default=64)
    parser.add_argument("--cache-limit-mb", type=int, help="默认沿用应用设置，未设置时 1000 MB")
    parser.add_argument("--reserve-free-mb", type=int, default=2048)
    parser.add_argument("--include-backing", action="store_true", help="同时批量获取伴奏；默认只下载演唱")
    quality = parser.add_mutually_exclusive_group()
    quality.add_argument("--no-compress", action="store_true")
    quality.add_argument("--aac-kbps", type=int, choices=(96, 128), help="新下载缓存音质，默认沿用应用设置")
    parser.add_argument("--retry-errors", action="store_true")
    parser.add_argument("--refresh-recordings", action="store_true", help="刷新已缓存的原版目录、关联音源与 MP3 探测")
    parser.add_argument("--max-recording-requests", type=int, default=2000, help="关联音源补全的请求数预算；复跑复用缓存")
    parser.add_argument("--offline", action="store_true", help="只审计本地，不联网")
    parser.add_argument("--enhance-images", action="store_true", help="批量生成可选显示增强副本，不覆盖原谱")
    args = parser.parse_args(argv)
    if args.overrides and not args.overrides.expanduser().is_file():
        parser.error("--overrides 文件不存在")
    if args.overrides:
        args.overrides = args.overrides.expanduser().resolve()
    config = pipeline_config(args.config.expanduser())
    stages = set(args.stages.split(",")) if args.stages else ({"metadata", "covers"} if args.command == "metadata" else set(config["stages"]))
    if stages - STAGES:
        parser.error("unknown stages: " + ",".join(sorted(stages - STAGES)))
    options = config["metadata"]
    args.cover_min_side = options["cover_min_side"]
    args.cover_max_bytes = options["cover_max_bytes"]
    args.cover_limit_mb = options["cover_limit_mb"]
    if args.cache_limit_mb is None:
        args.cache_limit_mb = configured_cache_limit()
    if args.aac_kbps is None:
        saved = app_preference("cacheQuality", None)
        if saved is None:
            saved = 128 if app_preference("compressAudio", 1) else 0
        args.no_compress = args.no_compress or saved == 0
        args.aac_kbps = 96 if saved == 96 else 128
    if any(getattr(args, name) < 0 for name in ["download_budget_mb", "score_budget_mb", "cache_limit_mb", "reserve_free_mb"]) or args.interval < 0:
        parser.error("预算、容量和间隔不能为负数")
    library = args.library_root.expanduser().resolve()
    state_root = (args.state_root or library.parent / "Automation").expanduser().resolve()
    original_container = Path.home() / "Library/Containers/cz.hymn"
    if library.is_relative_to(original_container) or state_root.is_relative_to(original_container):
        parser.error("请使用 HymnalMusic 的导入副本与独立状态目录；原版容器保持只读")
    os.umask(0o077)
    if args.command == "plan":
        print(json.dumps(dict(schema_version=1, stages=sorted(stages), config=config, library=str(library),
                              reports=str(state_root), metadata_store=str(library / "Metadata"),
                              audio_cache_kbps=None if args.no_compress else args.aac_kbps, cache_limit_mb=args.cache_limit_mb,
                              resource_handlers=["vocal", "backing", "score", "cover"]), ensure_ascii=False, indent=2))
        return 0
    if args.command == "status":
        show_status(state_root)
        return 0
    if args.command == "sources":
        songs = catalog(library, ["赞美之泉", "灵栖清泉"])
        if args.song_id:
            songs = [song for song in songs if song["id"] in args.song_id]
        samples = []
        for book in ("赞美之泉", "灵栖清泉"):
            song = next((song for song in songs if song["book"] == book and song["vocal_id"] > 0), None)
            if song:
                samples.append(song["vocal_id"])
        report = hymn_service.inspect_sources(state_root / "dns", samples)
        atomic_json(state_root / "sources.json", report)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0 if samples and all(row["passed"] for row in report["samples"]) else 1
    if args.command == "recordings":
        if args.max_recording_requests < 0:
            parser.error("关联音源请求预算不能为负数")
        with exclusive(state_root / "batch.lock"):
            state = State(state_root)
            songs = catalog(library, [] if args.all_books else args.book or DEFAULT_BOOKS)
            if args.song_id:
                selected_ids = set(args.song_id)
                songs = [song for song in songs if song["id"] in selected_ids]
                if {song["id"] for song in songs} != selected_ids:
                    parser.error("--song-id 未全部出现在选定歌本中")
            network = None if args.offline else Network(state_root, Budget(dict(web=64 * MB)), args.interval, args.reserve_free_mb * MB)
            report = recording_metadata.sync(songs, state_root, network.recording_json if network else None,
                                              network.recording_probe if network else None, args.workers,
                                              args.refresh_recordings, args.offline, args.max_recording_requests, log,
                                              network.stop if network else None)
            report["bytes_downloaded"] = dict(network.budget.used) if network else {}
            report["network_attempts_including_retries"] = network.service_request_count if network else 0
            report["other_versions"] = recording_metadata.related_candidates(library, songs, state_root)
            report["published"] = False
            try:
                require_closed()
                store = metadata.MetadataStore(state, library / "Metadata")
                metadata.collect_catalog(dict(store=store, library=library, songs=songs))
                _, reused = recording_metadata.collect(dict(store=store, songs=songs, state_root=state_root))
                _, report["metadata"] = store.export()
                report.update(published=True, unchanged_observations_reused=reused)
            except Deferred as error:
                report["publish_deferred"] = str(error)
            atomic_json(state_root / "recording-report.json", report)
            log(json.dumps(report, ensure_ascii=False, indent=2))
            return 1 if any("error" in issue for issue in report["issues"]) else 0
    with exclusive(state_root / "batch.lock"):
        state = State(state_root)
        atomic_json(state_root / "progress.json", dict(phase="scan_library"))
        media = Media(state_root)
        songs = catalog(library, [] if args.all_books else args.book or DEFAULT_BOOKS)
        if args.song_id:
            selected = set(args.song_id)
            songs = [song for song in songs if song["id"] in selected]
            if {song["id"] for song in songs} != selected:
                parser.error("--song-id 未全部出现在选定歌本中")
        database_hashes = {str(path): sha256(path) for path in (library / "db").glob("*.db")}
        data = audit(library, songs, state, media)
        log(f"扫描完成：{len(songs)} 条记录，{len(data['versions'])} 组同名候选")
        resources = read_json(state_root / "resolved-resources.json", [])
        resolved_ids = {song_id for resource in resources for song_id in resource.get("song_ids", [])}
        previous_catalog = {song["id"]: song for song in read_json(state_root / "catalog.json", [])}
        for song in songs:
            if song["id"] in resolved_ids:
                song["source_status"] = "resolved"
            elif previous_catalog.get(song["id"], {}).get("source_status") not in (None, "not_resolved"):
                song["source_status"] = previous_catalog[song["id"]]["source_status"]
            elif song["book"] != "小羊诗歌":
                song["source_status"] = "provider_unavailable"
        problems, keys, network, metadata_summary = [], set(), None, None
        if args.command in ("run", "metadata") and not args.offline:
            remaining_capacity = max(0, args.cache_limit_mb * MB - cache_usage(library / "AudioCache"))
            budget = Budget(dict(audio=min(args.download_budget_mb * MB, remaining_capacity), score=args.score_budget_mb * MB,
                                 cover=options["cover_budget_mb"] * MB, web=64 * MB))
            try:
                require_closed()
                network = Network(state_root, budget, args.interval, args.reserve_free_mb * MB,
                                  dns_seed=library.parent / "network/w247-https.json")
                by_id = {song["id"]: song for song in songs}
                previous_resources = resources
                if stages.intersection({"audio", "scores"}) or not resources:
                    audio_index = resources if stages == {"audio"} and not args.retry_errors else ()
                    resources, problems = resolve(songs, network, media, args.workers, audio_index, args.include_backing)
                resolved = read_json(library.parent / "resolved.json")
                assets = read_json(library / "LocalAssets/assets.json")
                for resource in resources:
                    for kind in ["score", "vocal"] + (["backing"] if args.include_backing else []):
                        if (kind == "score" and "scores" not in stages) or (kind != "score" and "audio" not in stages):
                            continue
                        if kind not in resource:
                            continue
                        needed = []
                        for song_id in resource["song_ids"]:
                            song = by_id[song_id]
                            if kind == "score":
                                # Existing manual/PDF choices take precedence over automation.
                                original = resource[kind].startswith(hymn_service.CANONICAL_BASE + "/download/image?")
                                existing = song["original_score"] if original else song["score"]
                                preferred = inside_file(library / "LocalAssets", assets.get(f"{'original' if original else 'score'}-{song_id}"))
                                corrupted_hash = preferred and re.fullmatch(r"[0-9a-f]{64}", preferred.stem) and sha256(preferred) != preferred.stem
                                missing = not existing or (not original and not existing.endswith(".pdf"))
                                if corrupted_hash or (not preferred and missing):
                                    needed.append(song_id)
                            elif not song[kind]:
                                needed.append(song_id)
                            if kind in ("vocal", "backing"):
                                resolved[f"{song['bookid']}-{song_id}-{'true' if kind == 'backing' else 'false'}"] = dict(date=time.time() - APPLE_EPOCH, source=dict(page=resource["page"], audio=resource[kind]))
                        if needed:
                            keys.add(state.plan(kind, resource[kind], resource["page"], needed))
                require_closed()
                atomic_json(library.parent / "resolved.json", resolved)
                # A one-song download must not discard the index for other songs.
                published = list(resources)
                if stages == {"audio"}:
                    for row in previous_resources:
                        other_ids = [song_id for song_id in row["song_ids"] if song_id not in by_id]
                        if other_ids:
                            published.append(dict(row, song_ids=other_ids))
                atomic_json(state_root / "resolved-resources.json", published)
                execute(state.jobs(keys), library, state, network, media, args)
            except Deferred as error:
                problems.append(dict(error=str(error)))
            except KeyboardInterrupt:
                if network:
                    network.stop.set()
                problems.append(dict(error="interrupted: 重跑命令即可继续"))
            except Exception as error:
                problems.append(dict(error=f"{type(error).__name__}: {str(error)[:240]}"))
        if args.command in ("run", "metadata") and stages.intersection({"metadata", "covers"}):
            try:
                require_closed()
                atomic_json(state_root / "progress.json", dict(phase="metadata"))
                store = metadata.MetadataStore(state, library / "Metadata")

                def fetch_html(url):
                    if network:
                        return network.html(url)
                    cached = state_root / "web" / (hashlib.sha256(url.encode()).hexdigest() + ".html")
                    if cached.exists():
                        return cached.read_text()
                    raise Deferred("offline: metadata page not cached: " + url)

                cover_sources, issues, reused = metadata.enrich(store, library, songs, resources, state_root, fetch_html,
                                                               options["sources"], args.overrides or state_root / "overrides.json")
                problems.extend(issues)
                cover_keys = set()
                executable_cover_keys = set()
                if "covers" in stages:
                    for url, ids in cover_sources.items():
                        key = state.plan("cover", url, url, ids)
                        cover_keys.add(key)
                        if args.offline and not url.startswith("file://") and not metadata.cover_cached(library / "Metadata", url):
                            problems.append(dict(stage="covers", error="offline: cover not cached: " + url))
                            continue
                        executable_cover_keys.add(key)
                    selected_ids = {song["id"] for song in songs}
                    for old in state.jobs():
                        if old["kind"] == "cover" and selected_ids.intersection(json.loads(old["songs"])) and old["key"] not in cover_keys:
                            state.update(old["key"], status="superseded", error="metadata source selected a different cover")
                    execute(state.jobs(executable_cover_keys), library, state, network, media, args)
                require_closed()
                _, metadata_summary = store.export()
                metadata_summary["unchanged_observations_reused"] = reused
                atomic_json(state_root / "metadata-report.json", dict(schema_version=1, summary=metadata_summary, errors=issues))
                log("元数据：" + json.dumps(metadata_summary, ensure_ascii=False))
            except Deferred as error:
                problems.append(dict(stage="metadata", error=str(error)))
            except KeyboardInterrupt:
                if network:
                    network.stop.set()
                problems.append(dict(stage="metadata", error="interrupted: 重跑可继续"))
            except Exception as error:
                problems.append(dict(stage="metadata", error=f"{type(error).__name__}: {str(error)[:240]}"))
        if args.enhance_images:
            destination = state_root / "enhanced"
            destination.mkdir(exist_ok=True)
            sources = [Path(path) for path, info in data["files"].items() if info.get("quality") == "needs_better_source"]
            # Original names can collide across books, so use one content-hash directory per original.
            enhanced = []
            for source in sources:
                directory = destination / sha256(source)
                directory.mkdir(exist_ok=True)
                if not (directory / (source.name + ".png")).exists():
                    if shutil.disk_usage(directory).free < args.reserve_free_mb * MB + 60 * MB:
                        problems.append(dict(error="disk_reserve: 显示增强副本暂停"))
                        break
                    enhanced.extend(media.call("enhance", [source], directory))
            atomic_json(state_root / "enhanced-this-run.json", enhanced)
        # Re-scan to report actual availability, including newly published assets.
        statuses = {song["id"]: (song.get("source_status"), song.get("page")) for song in songs}
        data = audit(library, songs, state, media)
        for song in songs:
            status, page = statuses[song["id"]]
            if status:
                song["source_status"] = status
            if page:
                song["page"] = page
        unchanged = all(sha256(Path(path)) == digest for path, digest in database_hashes.items())
        if not unchanged:
            problems.append(dict(error="database_changed_during_run: 输入数据库在本轮发生变化"))
        selected = {song["id"] for song in songs}
        jobs = [job for job in state.jobs() if selected.intersection(json.loads(job["songs"]))]
        for job in jobs:
            if job["status"] == "done" and (not Path(job["path"]).is_file() or sha256(Path(job["path"])) != job["digest"]):
                job["status"] = "needs_refetch"
        summary = write_report(state_root, data, jobs, problems, network.budget if network else None, library, metadata_summary,
                               dict(schema_version=1, stages=sorted(stages), config_sha256=sha256(args.config)))
        summary["databases_unchanged"] = unchanged
        atomic_json(state_root / "input-databases.json", dict(unchanged=unchanged, sha256=database_hashes))
        incomplete = bool(problems or summary["job_status"].get("error") or summary["job_status"].get("deferred") or summary["job_status"].get("needs_refetch"))
        atomic_json(state_root / "progress.json", dict(phase="deferred" if incomplete else "complete", report=str(state_root / "REPORT.md")))
        log(json.dumps(summary, ensure_ascii=False, indent=2))
        for problem in problems[:5]:
            log("待处理：" + problem["error"])
        log("报告：" + str(state_root / "REPORT.md"))
        return 2 if incomplete else 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (Deferred, ValueError, FileNotFoundError) as error:
        log(str(error))
        raise SystemExit(2)
