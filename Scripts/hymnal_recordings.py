"""Recover explicit image-to-recording relations from the original public service.

The read-only source catalog is never modified. A current book identity check
precedes per-image requests because some image IDs have been reused upstream.
Responses and bounded MP3 probes are cached independently for resumable runs.
"""
from __future__ import annotations

from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import csv
import json
from pathlib import Path
import sqlite3
import threading
import time

import hymnal_service as service

FIELD = "custom.hymn_audio"
EXTRACTOR = "hymn-recordings-1"
BOOKS = {"赞美之泉", "灵栖清泉"}


def positive(value):
    return type(value) is int and 0 < value < 2**31


def identity(song):
    return dict(id=song["id"], book_id=song["bookid"], book=song["book"],
                title=song["title"], number=song["number"], variant=song["variant"])


def book_index(payload, song):
    if payload.get("code") != 200 or payload.get("msg"):
        raise ValueError("public catalogue request failed")
    book = payload.get("result", {})
    if not positive(book.get("id")) or book.get("id") != song["bookid"] or book.get("name") != song["book"]:
        raise ValueError("public catalogue returned another book")
    rows = book.get("images")
    if not isinstance(rows, list) or len(rows) > 200_000:
        raise ValueError("invalid public catalogue")
    result = {}
    for row in rows:
        if not isinstance(row, dict) or not positive(row.get("id")) or row["id"] in result:
            raise ValueError("invalid or duplicate catalogue image ID")
        result[row["id"]] = row
    return result


def matches(song, row):
    return (row is not None and not row.get("isDeleted") and row.get("id") == song["id"]
            and row.get("name") == song["title"] and row.get("no") == song["number"]
            and (row.get("multiTag") or "") == song["variant"])


def options(payload, song):
    if payload.get("code") != 200 or payload.get("msg") or not isinstance(payload.get("result"), list):
        raise ValueError("public recording relation request failed")
    result, seen = [], set()
    for row in payload["result"]:
        if (not isinstance(row, dict) or not positive(row.get("imageId")) or not positive(row.get("bookId")) or row.get("imageId") != song["id"]
                or row.get("bookId") != song["bookid"] or row.get("name") != song["title"]):
            raise ValueError("recording relation belongs to another image/book/title")
        if type(row.get("type")) is not int or row["type"] not in (0, 1):
            continue
        recording = row.get("musicId")
        if not positive(recording) or not positive(row.get("fileId")):
            continue
        key = (row["type"], recording)
        if key in seen:
            continue
        seen.add(key)
        result.append(dict(recording_id=recording, file_id=row["fileId"], image_id=song["id"],
                           book_id=song["bookid"], kind="vocal" if row["type"] == 0 else "backing",
                           singer=str(row.get("singer") or ""), title=str(row.get("musicName") or row["name"])))
    return result


def effective_ids(value, song):
    """Validate generated metadata again at both batch and native read boundaries."""
    if (not isinstance(value, dict) or type(value.get("schema_version")) is not int
            or value["schema_version"] != 1 or value.get("identity") != identity(song)):
        return {}
    result = {}
    candidates = value.get("options", [])
    if not isinstance(candidates, list):
        return {}
    for kind in ("vocal", "backing"):
        wanted = value.get(kind + "_id")
        if not positive(wanted):
            continue
        if any(isinstance(item, dict) and item.get("recording_id") == wanted and item.get("kind") == kind
               and item.get("image_id") == song["id"] and item.get("book_id") == song["bookid"]
               and isinstance(item.get("probe"), dict) and item["probe"].get("passed") is True
               and item["probe"].get("verified_tls") is True for item in candidates):
            result[kind] = wanted
    return result


def cached(root, name, fetch, offline, refresh=False):
    path = root / (name + ".json")
    if path.exists() and not refresh and (offline or time.time() - path.stat().st_mtime < 86400):
        try:
            value = json.loads(path.read_text())
            if value.get("schema_version") == 1 and value.get("name") == name and isinstance(value.get("payload"), dict):
                return value["payload"]
        except (ValueError, OSError, AttributeError):
            pass
        if offline:
            raise ValueError("invalid recording response cache: " + name)
    if offline:
        raise ValueError("response not cached: " + name)
    value = fetch()
    if not isinstance(value, dict):
        raise ValueError("invalid recording response")
    if "code" in value and (value.get("code") != 200 or value.get("msg")):
        raise ValueError("public service rejected recording request")
    service.write_json(path, dict(schema_version=1, name=name, payload=value))
    return value


def sync(songs, state_root, request, probe, workers=2, refresh=False, offline=False, max_requests=2000, log=print, stop=None):
    root = state_root / "recording-responses"
    root.mkdir(parents=True, exist_ok=True)
    selected = [song for song in songs if song["book"] in BOOKS
                and song.get("catalog_vocal_id", song["vocal_id"]) <= 0]
    lock = threading.Lock()
    counts, entries, issues, indexes = Counter(), {}, [], {}

    def bounded(call):
        with lock:
            if stop is not None and stop.is_set():
                raise ValueError("interrupted; repeat to continue")
            if counts["requests"] >= max_requests:
                raise ValueError("recording request budget reached; repeat to continue")
            counts["requests"] += 1
        return call()

    for song in selected:
        if song["bookid"] in indexes:
            continue
        try:
            value = cached(root, "book-" + str(song["bookid"]),
                           lambda: bounded(lambda: request("/catalogue/bi", {"imageId": song["id"]}, {})), offline, refresh)
            indexes[song["bookid"]] = book_index(value, song)
        except Exception as error:
            indexes[song["bookid"]] = {}
            issues.append(dict(book=song["book"], error=str(error)[:240]))

    def resolve(song):
        current = indexes[song["bookid"]].get(song["id"])
        if not matches(song, current):
            return song, None, "identity_changed_or_missing", current
        value = cached(root, "image-" + str(song["id"]),
                       lambda: bounded(lambda: request("/music", {}, {"imageId": str(song["id"]), "loginName": ""})), offline, refresh)
        candidates = options(value, song)
        entry = dict(schema_version=1, identity=identity(song), options=candidates,
                     catalogue_vocal_id=current.get("gId", 0), catalogue_backing_id=current.get("bId", 0),
                     source=service.CONTROL_BASE + "/music", selection="first_verified_service_association")
        return song, entry, "associated" if candidates else "no_associated_recording", None

    def progress(phase, completed, total):
        service.write_json(state_root / "recording-progress.json", dict(phase=phase, completed=completed, total=total, counts=dict(counts)))
        if completed % 25 == 0 or completed == total:
            log(f"音源映射 {phase}：{completed}/{total}，查询/探测请求 {counts['requests']}")

    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = {executor.submit(resolve, song): song for song in selected}
        try:
            for completed, future in enumerate(as_completed(futures), 1):
                song = futures[future]
                try:
                    _, entry, status, current = future.result()
                    counts[status] += 1
                    if entry is not None:
                        entries[str(song["id"])] = entry
                    else:
                        issues.append(dict(song_id=song["id"], title=song["title"], reason=status,
                                           current_title=(current or {}).get("name")))
                except Exception as error:
                    counts["request_errors"] += 1
                    issues.append(dict(song_id=song["id"], error=str(error)[:240]))
                progress("relations", completed, len(selected))
        except BaseException:
            if stop is not None:
                stop.set()
            for future in futures:
                future.cancel()
            raise

    recording_ids = sorted({item["recording_id"] for entry in entries.values() for item in entry["options"]})
    probes = {}

    def inspect(recording):
        value = cached(root, "probe-" + str(recording), lambda: bounded(lambda: probe(recording)), offline, refresh)
        if value.get("recording_id") != recording or type(value.get("passed")) is not bool:
            raise ValueError("invalid recording probe")
        return value

    with ThreadPoolExecutor(max_workers=workers) as executor:
        futures = {executor.submit(inspect, recording): recording for recording in recording_ids}
        try:
            for completed, future in enumerate(as_completed(futures), 1):
                recording = futures[future]
                try:
                    probes[recording] = future.result()
                    counts["audio_probes_passed" if probes[recording]["passed"] else "audio_probes_failed"] += 1
                except Exception as error:
                    issues.append(dict(recording_id=recording, error=str(error)[:240]))
                    counts["probe_errors"] += 1
                progress("MP3_prefix", completed, len(recording_ids))
        except BaseException:
            if stop is not None:
                stop.set()
            for future in futures:
                future.cancel()
            raise
    for entry in entries.values():
        for item in entry["options"]:
            item["probe"] = probes.get(item["recording_id"], dict(passed=False, reason="probe_incomplete"))
        for kind in ("vocal", "backing"):
            candidates = [item for item in entry["options"] if item["kind"] == kind and item["probe"]["passed"]]
            catalogue_id = entry["catalogue_" + kind + "_id"]
            selected_option = next((item for item in candidates if item["recording_id"] == catalogue_id), candidates[0] if candidates else None)
            entry[kind + "_id"] = selected_option["recording_id"] if selected_option else 0
        counts["recovered_vocal"] += entry["vocal_id"] > 0
        counts["recovered_backing"] += entry["backing_id"] > 0
        counts["multiple_vocals"] += sum(item["kind"] == "vocal" for item in entry["options"]) > 1
    document = dict(schema_version=1, extractor=EXTRACTOR, entries=dict(sorted(entries.items())))
    service.write_json(state_root / "recording-map.json", document)
    report = dict(schema_version=1, selected_missing_vocals=len(selected), counts=dict(counts), issues=issues,
                  remaining_missing_vocals=len(selected) - counts["recovered_vocal"],
                  validation="exact catalogue identity and explicit recording relation; verified TLS and MP3 prefix, not full decode",
                  bytes_downloaded="bounded metadata and initial MP3 bytes only; no full catalogue audio prefetch")
    service.write_json(state_root / "recording-report.json", report)
    return report


def related_candidates(library, songs, state_root):
    """Review suggestions never become recording IDs or copied artist metadata."""
    document = json.loads((state_root / "recording-map.json").read_text())
    unresolved = [song for song in songs if song["book"] in BOOKS
                  and song.get("catalog_vocal_id", song["vocal_id"]) <= 0
                  and not effective_ids(document["entries"].get(str(song["id"])), song).get("vocal")]
    rows, seen = [], set()
    with sqlite3.connect((library / "db/booksV5.db").as_uri() + "?mode=ro", uri=True) as db:
        for song in unresolved:
            for other in db.execute("SELECT i.id,b.name,i.no,COALESCE(i.mt,''),i.gid FROM Image i JOIN Book b ON b.id=i.bookid WHERE i.n=? AND i.id<>? AND i.gid>0 ORDER BY b.id,i.no,i.mt", (song["title"], song["id"])):
                if (song["id"], other[4]) in seen:
                    continue
                seen.add((song["id"], other[4]))
                rows.append([song["id"], song["title"], other[0], other[1], other[2], other[3], other[4], "same_title_candidate_requires_user_selection"])
    path = state_root / "recording-candidates.csv"
    temporary = path.with_suffix(".csv.new")
    with temporary.open("w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["song_id", "title", "candidate_song_id", "candidate_book", "candidate_number", "candidate_variant", "candidate_recording_id", "status"])
        writer.writerows(rows)
    temporary.replace(path)
    return dict(songs=len({row[0] for row in rows}), unique_candidate_relations=len(rows), report=str(path),
                selection="user chooses an explicitly labelled singing version; original score retained; no automatic identity merge")


def collect(context):
    path = context["state_root"] / "recording-map.json"
    if not path.exists():
        return [], 0
    document = json.loads(path.read_text())
    if document.get("schema_version") != 1 or document.get("extractor") != EXTRACTOR or not isinstance(document.get("entries"), dict):
        raise ValueError("unsupported recording map")
    reused = 0
    for song in context["songs"]:
        entry = document["entries"].get(str(song["id"]))
        if entry is None or entry.get("identity") != identity(song):
            continue
        for kind in ("vocal", "backing"):
            if entry.get(kind + "_id", 0) and kind not in effective_ids(entry, song):
                raise ValueError("invalid verified recording association")
        content = json.dumps(entry, ensure_ascii=False, sort_keys=True)
        reused += not context["store"].observe(f"song:{song['id']}", "hymn_service", service.CONTROL_BASE + "/music#imageId=" + str(song["id"]),
                                               {FIELD: entry}, hashlib.sha256(content.encode()).hexdigest(), EXTRACTOR)
    return [], reused
