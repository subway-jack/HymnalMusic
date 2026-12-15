"""Export a read-only, private mobile catalog. No listening data or media files."""
from collections import Counter
from hashlib import sha256
from pathlib import Path
from urllib.parse import quote, unquote
import argparse
import csv
import json
import re
import shutil
import sqlite3
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts"))
from hymnal_batch import DEFAULT_LIBRARY, catalog, indexed_lamb_audio, readonly


def transform(lines, rule="Traditional-Simplified"):
    tool = shutil.which("uconv") or "/opt/homebrew/opt/icu4c/bin/uconv"
    text = "\n".join(" ".join(t.splitlines()) for t in lines)
    result = subprocess.run([tool, "-x", rule], input=text,
                            text=True, capture_output=True, check=True).stdout.split("\n")
    assert len(result) == len(lines)
    return result


def title_initials(entries, first):
    characters = sorted({c for row in entries for c in row["title"] if not c.isascii() and c.isalpha()})
    syllables = transform(characters, "Han-Latin; Latin-ASCII; Lower")
    letters = {c: s[0] for c, s in zip(characters, syllables) if s and s[0].isascii() and s[0].isalpha()}
    for row in entries:
        initials = "".join(letters.get(c, "") for c in row["title"])
        yield first.get(row["id"], initials[:1]).lower() + initials[1:]


def audio_reference(row, kind, official):
    link = official.get(row["id"], {}).get(kind)
    if link and re.fullmatch(r"https://w247\.net/files/songs/[^?#\s]+\.mp3", link):
        return quote(unquote(link), safe=":/")
    recording = row[kind + "_id"]
    return recording if 0 < recording < 2**31 else 0


def catalog_columns(records, details, scenes):
    """Index the bundled catalog once, before it reaches a phone."""
    keys = ("ids", "books", "numbers", "names", "vocals", "backings", "simple", "initials")
    columns = {key: [row[i] for row in records] for i, key in enumerate(keys)}
    suffix = re.compile(r"[（(][A-G][b♭#♯]?原?[调調][）)]$")
    families = {}
    family, masks = [], []
    if len(scenes) > 31:
        raise ValueError("Scene masks support up to 31 scenes")
    for index, (sid, _, _, name, _, _, simple, _) in enumerate(records):
        title = simple or name
        base = suffix.sub("", title).rstrip() or title
        family.append(families.setdefault(base, index))
        content = "\n".join([name, simple, *details.get(sid, {}).get("tags", [])])
        mask = 0
        for bit, scene in enumerate(scenes):
            if any(term in content for term in scene["terms"]):
                mask |= 1 << bit
        masks.append(mask)
    columns["family"] = family
    columns["scenes"] = masks
    return columns


def mac_catalog(out, entries, books, initials, details, source_hash):
    """Project the exported song identities into the native read-only schema."""
    root = out / "Catalog"
    (root / "db").mkdir(parents=True)
    covers = root / "Metadata/Covers"
    covers.mkdir(parents=True)
    entities = {}
    with sqlite3.connect(root / "db/booksV5.db") as db:
        db.execute("PRAGMA user_version = 1")
        db.execute("CREATE TABLE Book (id INTEGER PRIMARY KEY, name TEXT, bookcolor TEXT)")
        db.executemany("INSERT INTO Book (id, name) VALUES (?, ?)", books.items())
        db.execute("""CREATE TABLE Image (id INTEGER PRIMARY KEY, bookid INTEGER, no INTEGER,
                   mt TEXT, n TEXT, gid INTEGER, bid INTEGER, firstletter TEXT, category TEXT)""")
        db.executemany("""INSERT INTO Image (id, bookid, no, mt, n, gid, bid, firstletter)
                       VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
                       ((s["id"], s["bookid"], s["number"], s["variant"], s["title"],
                         audio_reference(s, "vocal", {}), audio_reference(s, "backing", {}),
                         initials.get(s["id"])) for s in entries))
        db.execute("CREATE INDEX by_book ON Image(bookid, no, mt)")
        db.execute("CREATE INDEX by_initial ON Image(firstletter)")
        db.execute("CREATE INDEX by_name ON Image(n)")
    for song in entries:
        sid = song["id"]
        info = details.get(sid)
        if not info and not song.get("official_page"):
            continue
        fields = dict(catalog_book=song["book"], catalog_number=song["number"])
        entry = entities[f"song:{sid}"] = {"fields": fields}
        if song.get("official_page"):
            entry["provenance"] = {"title": {"provider": "lamb_official", "source": song["official_page"]}}
        if info:
            fields.update(album=info["album"], album_id=info["albumId"], tags=info["tags"], artists=info["artists"])
            if info.get("cover"):
                image = out / "Web" / info["cover"]
                shutil.copyfile(image, covers / image.name)
                entry["cover"] = {"filename": image.name, "sha256": sha256(image.read_bytes()).hexdigest()}
    document = dict(schema_version=1, source="Mobile/prepare.py", catalog_sha256=source_hash, entities=entities)
    (root / "Metadata/manifest.json").write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")


def export(library, out, neighbors, include_mac=False):
    web = out / "Web"
    shutil.copytree(ROOT / "Mobile/Web", web, dirs_exist_ok=True)
    images = web / "covers"
    images.mkdir(exist_ok=True)
    icon = ROOT / "Assets/Brand/AppIcon.png"
    drawable = out / "res/drawable-nodpi"
    drawable.mkdir(parents=True, exist_ok=True)
    subprocess.run(["magick", icon, "-resize", "192x192", drawable / "music.png"], check=True)
    (web / "brand.png").unlink(missing_ok=True)
    assets = out / "Assets.xcassets"
    appicon = assets / "AppIcon.appiconset"
    appicon.mkdir(parents=True, exist_ok=True)
    subprocess.run(["magick", icon, "-resize", "1024x1024", "-background", "#fcfaf8",
                    "-alpha", "remove", "-alpha", "off", appicon / "music.png"], check=True)
    # Xcode can compile personal device builds with just the SDK. The release
    # asset catalog compiler also requires a matching simulator runtime.
    for name, size in [("Icon60@2x", 120), ("Icon60@3x", 180), ("Icon76@2x", 152), ("Icon83@2x", 167)]:
        subprocess.run(["magick", appicon / "music.png", "-resize", f"{size}x{size}",
                        out / (name + ".png")], check=True)
    info = {"version": 1, "author": "xcode"}
    (assets / "Contents.json").write_text(json.dumps({"info": info}))
    image = dict(idiom="universal", platform="ios", size="1024x1024", filename="music.png")
    (appicon / "Contents.json").write_text(json.dumps(dict(images=[image], info=info)))
    entries = catalog(library, [])
    with readonly(library / "db/booksV5.db") as db:
        books = dict(db.execute("SELECT id,name FROM Book ORDER BY id"))
        initials = dict(db.execute("SELECT id,firstletter FROM Image WHERE firstletter IS NOT NULL"))
    with readonly(library / "db/offline.db") as db:
        lyrics = {r[0] for r in db.execute("SELECT id FROM words WHERE length(trim(content))>0")}
    manifest = library / "Metadata/manifest.json"
    meta = json.loads(manifest.read_text()) if manifest.exists() else {"schema_version": 1, "entities": {}}
    assert meta["schema_version"] == 1
    sources = library.parent / "Automation/resolved-resources.json"
    raw = json.loads(sources.read_text()) if sources.exists() else None
    official = {i: row for row in indexed_lamb_audio(entries, raw, False) for i in row["song_ids"]} if raw else {}
    graph = json.loads(neighbors.read_text()) if neighbors.exists() else {}
    if graph and (graph["schema_version"] != 1 or graph["algorithm"] != "rrf"):
        raise ValueError("Unsupported neighbor index")
    titles = transform([s["title"] for s in entries])
    records, details, valid = [], {}, set()
    counts = {bid: Counter() for bid in books}
    keys = set()
    for row, simple, letters in zip(entries, titles, title_initials(entries, initials)):
        sid, bid = row["id"], row["bookid"]
        assert sid not in keys and bid in books
        keys.add(sid)
        fields = meta["entities"].get(f"song:{sid}", {})
        facts = fields.get("fields", {})
        number = str(row["number"]) + row["variant"]
        vocal = audio_reference(row, "vocal", official)
        backing = audio_reference(row, "backing", official)
        records.append([sid, bid, number, row["title"], vocal, backing,
                        simple if simple != row["title"] else "", letters])
        count = counts[bid]
        count.update(rows=1, vocal=int(bool(vocal)), backing=int(bool(backing)), lyrics=int(sid in lyrics))
        if graph.get("identities", {}).get(str(sid)) == [str(bid), str(row["number"]), row["variant"], row["title"]]:
            valid.add(sid)
        if (facts.get("catalog_book"), facts.get("catalog_number")) != (row["book"], row["number"]):
            continue
        if facts.get("tags") or facts.get("artists") or facts.get("album_id"):
            details[sid] = info = {"tags": facts.get("tags", []), "artists": facts.get("artists", []),
                                    "album": facts.get("album", ""), "albumId": facts.get("album_id", "")}
            count["tagged"] += int(bool(info["tags"]))
            cover = fields.get("cover") or {}
            filename = cover.get("filename", "")
            if info["albumId"].startswith("album:") and re.fullmatch(r"[a-f0-9]{64}\.(png|jpg|jpeg)", filename):
                source = library / "Metadata/Covers" / filename
                if source.is_file() and not source.is_symlink() and sha256(source.read_bytes()).hexdigest() == cover["sha256"]:
                    shutil.copyfile(source, images / filename)
                    info["cover"] = "covers/" + filename
    if details:
        terms = [" ".join([info["album"], *info["tags"], *info["artists"]]) for info in details.values()]
        for info, simple in zip(details.values(), transform(terms)):
            info["search"] = simple.lower()
    edges = {i: [j for j in graph["edges"][str(i)] if j in valid] for i in sorted(valid)}
    stats = ["rows", "vocal", "backing", "lyrics", "tagged"]
    totals = {k: sum(x[k] for x in counts.values()) for k in stats}
    coverage = {k: sum(x[k] > 0 for x in counts.values()) for k in stats}
    report = dict(schema_version=1, books=len(books), totals=totals, books_with=coverage,
                  exact_official_links=len(official), neighbors=len(edges),
                  same_title_groups=sum(n > 1 for n in Counter(titles).values()))
    with (out / "coverage.csv").open("w", encoding="utf-8-sig") as f:
        writer = csv.writer(f)
        writer.writerow(["歌本 ID", "歌本", "目录条数", "有原唱来源", "有伴奏来源", "有对应歌词", "有主题标签"])
        for bid, name in books.items():
            writer.writerow([bid, name] + [counts[bid][k] for k in stats])
    scenes = json.loads((ROOT / "Config/listening-scenes.json").read_text())
    payload = dict(schema_version=2, books=books, catalog=catalog_columns(records, details, scenes),
                   details=details, neighbors=edges, scenes=scenes)
    data = ("window.library = " + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + ";\n").encode()
    (web / "library.js").write_bytes(data)
    report["catalog_sha256"] = sha256(data).hexdigest()
    if include_mac:
        mac_catalog(out, entries, books, initials, details, report["catalog_sha256"])
    (out / "coverage.json").write_text(json.dumps(report, indent=2) + "\n")
    print(report)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, default=DEFAULT_LIBRARY)
    parser.add_argument("--output", type=Path, default=ROOT / "output/Mobile")
    parser.add_argument("--neighbors", type=Path, default=ROOT / "output/Benchmarks/neighbors.json")
    parser.add_argument("--mac-catalog", action="store_true", help="Export a native Catalog in a fresh output directory")
    args = parser.parse_args()
    export(args.library, args.output, args.neighbors, args.mac_catalog)
