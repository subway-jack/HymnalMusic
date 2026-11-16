#!/usr/bin/env python3
"""Inspect public, published Hymn client endpoints without installing a client.

The release inspector reads only the Android ZIP directory and its arm64 code
entry using HTTP ranges. No account state, private keys or TLS overrides are used.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import io
import json
from pathlib import Path
import re
import struct
import time
import zipfile
import zlib

from curl_cffi import requests
from hymnal_service import client_headers

WEBSITE = "https://znapps.xyz"
DEFAULT_APP = Path("/Applications/诗歌本.app/Contents/Frameworks/App.framework/Versions/A/App")
MB = 1_000_000


def endpoints(data):
    return sorted({item.decode() for item in re.findall(rb"https?://[a-zA-Z0-9._:-]+/apir?\b", data)})


def get(url, maximum, headers=None):
    if not url.startswith(WEBSITE + "/"):
        raise ValueError("release URL must be on the publisher website")
    with requests.Session(verify=True) as session:
        with session.stream("GET", url, headers=headers or {}, timeout=(8, 45), allow_redirects=False) as response:
            if response.status_code not in (200, 206):
                raise ValueError(f"release HTTP {response.status_code}")
            if headers and response.status_code != 206:
                raise ValueError("publisher did not honor bounded range request")
            if int(response.headers.get("content-length", 0)) > maximum:
                raise ValueError("release range exceeds inspection budget")
            result = bytearray()
            for chunk in response.iter_content(65536):
                result.extend(chunk)
                if len(result) > maximum:
                    raise ValueError("release range exceeds inspection budget")
            return bytes(result), dict(response.headers)


def release_code():
    config, _ = get(WEBSITE + "/url.json", MB)
    hymn = json.loads(config)["hymn"]
    path = hymn["flutter_apkUrl"]
    if not path.startswith("/app/") or ".." in path:
        raise ValueError("invalid public release path")
    url = WEBSITE + path
    tail, headers = get(url, 65536, {"Range": "bytes=-65536"})
    total = int(headers["content-range"].split("/")[-1])
    marker = tail.rfind(b"PK\x05\x06")
    if marker < 0:
        raise ValueError("release ZIP directory missing")
    _, _, _, _, _, directory_size, directory_offset, _ = struct.unpack_from("<4s4H2IH", tail, marker)
    if directory_size > 4 * MB:
        raise ValueError("release directory exceeds inspection budget")
    relative = directory_offset - (total - len(tail))
    if relative >= 0:
        directory = tail[relative:relative + directory_size]
    else:
        directory, _ = get(url, directory_size, {"Range": f"bytes={directory_offset}-{directory_offset + directory_size - 1}"})
    # ZipFile can read the central entries without their payloads; their local
    # header offsets remain the original absolute offsets in the remote APK.
    trailer = struct.pack("<4s4H2IH", b"PK\x05\x06", 0, 0, 1, 1, len(directory), 0, 0)
    archive = zipfile.ZipFile(io.BytesIO(directory + trailer))
    entry = archive.getinfo("lib/arm64-v8a/libapp.so")
    offset = entry.header_offset
    if entry.file_size > 128 * MB or entry.compress_size > 32 * MB:
        raise ValueError("release code exceeds inspection budget")
    header, _ = get(url, 512, {"Range": f"bytes={offset}-{offset + 511}"})
    if header[:4] != b"PK\x03\x04":
        raise ValueError("release code ZIP header mismatch")
    name_length, extra_length = struct.unpack_from("<HH", header, 26)
    start = offset + 30 + name_length + extra_length
    compressed, _ = get(url, entry.compress_size, {"Range": f"bytes={start}-{start + entry.compress_size - 1}"})
    data = zlib.decompress(compressed, -15) if entry.compress_type == zipfile.ZIP_DEFLATED else compressed
    if len(data) != entry.file_size or zlib.crc32(data) != entry.CRC:
        raise ValueError("release code length/CRC mismatch")
    return data, dict(version=hymn["flutter_apkVersion"], url=url, inspected_bytes=len(tail) + len(compressed) + len(header))


def probe(url):
    start = time.monotonic()
    try:
        with requests.Session(verify=True) as session:
            with session.stream("GET", url + "/ping", headers=client_headers(), timeout=6, allow_redirects=False) as response:
                body = next(response.iter_content(1024), b"")
                return dict(endpoint=url, status=response.status_code, content_type=response.headers.get("content-type"),
                            response=body[:240].decode("utf-8", "replace"), seconds=round(time.monotonic() - start, 3))
    except Exception as error:
        return dict(endpoint=url, error=str(error)[:230], seconds=round(time.monotonic() - start, 3))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--latest-release", action="store_true")
    parser.add_argument("--probe", action="store_true")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    result = dict(schema_version=1, installed_endpoints=endpoints(args.app.read_bytes()))
    if args.latest_release:
        data, release = release_code()
        result["release"] = dict(**release, endpoints=endpoints(data))
    if args.probe:
        urls = sorted(set(result["installed_endpoints"] + result.get("release", {}).get("endpoints", [])))
        with ThreadPoolExecutor(max_workers=4) as pool:
            result["probes"] = list(pool.map(probe, urls))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
