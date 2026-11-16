"""Versioned, provenance-aware metadata and explicit album artwork.

Collectors return observations, not application mutations. Field selection and
cover publication are independent, so a new source or custom field does not
require changing download scheduling. No title-based cross-recording merge.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import hashlib
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import hymnal_recordings
from urllib.parse import unquote, urljoin, urlparse

SCHEMA_VERSION = 1
EXTRACTOR_VERSION = "lamb-metadata-2"
SOURCE_PRIORITIES = {"catalog": 30, "lamb_official": 70, "hymn_service": 75, "manual": 100}
LIST_FIELDS = {"tags", "artists", "composers", "lyricists", "arrangers", "translators", "choirs", "genres", "languages"}
TEXT_FIELDS = {"title", "album", "album_id", "album_page", "catalog_book", "catalog_category", "ccli", "isrc", "description", "copyright", "cover_url", "cover_file"}
INTEGER_FIELDS = {"year", "track_number", "catalog_number"}


def digest(path):
    result = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def atomic(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".metadata-tmp")
    data = (json.dumps(payload, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()
    if path.exists() and path.read_bytes() == data:
        return False
    with temporary.open("wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)
    return True


def load(path, default=None):
    return json.loads(path.read_text()) if path.exists() else ({} if default is None else default)


def clean(text):
    return " ".join(text.split()).strip()


def validate_fields(fields):
    if not isinstance(fields, dict):
        raise ValueError("metadata fields must be an object")
    result = {}
    for key, value in fields.items():
        if key in LIST_FIELDS:
            if not isinstance(value, list) or any(not isinstance(item, str) for item in value):
                raise ValueError(f"{key} must be a string array")
            value = list(dict.fromkeys(clean(item) for item in value if clean(item)))
        elif key in TEXT_FIELDS:
            if not isinstance(value, str):
                raise ValueError(f"{key} must be text")
            value = clean(value)
        elif key in INTEGER_FIELDS:
            if not isinstance(value, int) or isinstance(value, bool) or value < 0:
                raise ValueError(f"{key} must be a non-negative integer")
        elif re.fullmatch(r"custom\.[A-Za-z][A-Za-z0-9_.-]*", key):
            json.dumps(value, allow_nan=False)
        else:
            raise ValueError(f"unknown metadata field {key}; use custom.<name> for extensions")
        if key == "ccli" and value and not re.fullmatch(r"\d{3,12}", value):
            raise ValueError("invalid CCLI identifier")
        if key == "isrc" and value:
            value = value.upper()
            if not re.fullmatch(r"[A-Z]{2}[A-Z0-9]{3}\d{7}", value):
                raise ValueError("invalid ISRC identifier")
        # Empty manual lists are meaningful: users can explicitly clear tags.
        result[key] = value
    return result


class Page(HTMLParser):
    """A small structural reader; site-wide sidebar tags never become song tags."""
    def __init__(self, text, base):
        super().__init__(convert_charrefs=True)
        self.base = base
        self.meta, self.images, self.links, self.paragraphs, self.text = {}, [], [], [], []
        self.anchor = self.paragraph = None
        self.skip = 0
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag in ("script", "style"):
            self.skip += 1
        if tag == "meta":
            self.meta[attrs.get("property", attrs.get("name", ""))] = attrs.get("content", "")
        if tag == "img":
            self.images.append(attrs)
        if tag == "a":
            self.anchor = [urljoin(self.base, attrs.get("href", "")), []]
        if tag == "p":
            self.paragraph = []

    def handle_data(self, text):
        if self.skip:
            return
        self.text.append(text)
        if self.anchor is not None:
            self.anchor[1].append(text)
        if self.paragraph is not None:
            self.paragraph.append(text)

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self.skip = max(0, self.skip - 1)
        if tag == "a" and self.anchor is not None:
            self.links.append((self.anchor[0], clean("".join(self.anchor[1]))))
            self.anchor = None
        if tag == "p" and self.paragraph is not None:
            self.paragraphs.append(clean("".join(self.paragraph)))
            self.paragraph = None


def public_url(url):
    parsed = urlparse(url)
    return parsed.scheme == "https" and parsed.netloc == "w247.net" and not parsed.fragment


def album_id(page):
    match = re.fullmatch(r"/product/([A-Za-z0-9_-]+)/?", urlparse(page).path)
    return "album:lamb:" + match[1] if match else None


def song_metadata(text, page):
    parsed = Page(text, page)
    fields = {}
    title = parsed.meta.get("og:title", "").removesuffix(" - 小羊詩歌靈修網")
    if title:
        fields["title"] = title
    keywords = [clean(item) for item in re.split(r"[,，]", parsed.meta.get("keywords", "")) if clean(item)]
    if keywords and len(keywords) <= 20 and all(len(item) <= 40 for item in keywords):
        fields["tags"] = keywords
    description = parsed.meta.get("og:description", parsed.meta.get("description", ""))
    if description:
        fields["description"] = description
    albums = {(url, re.search(r"出自《(.+?)》專輯", label)[1]) for url, label in parsed.links
              if public_url(url) and album_id(url) and re.search(r"出自《(.+?)》專輯", label)}
    if len(albums) == 1:
        url, name = albums.pop()
        fields.update(album=name, album_id=album_id(url), album_page=url)
    credits = re.search(r"<!--\s*Credits section begins\s*-->(.*?)<!--\s*Credits section ends\s*-->", text, re.S | re.I)
    if credits:
        rows = Page(credits[1], page).paragraphs
        mapping = {"詞、曲": ["lyricists", "composers"], "詞曲": ["lyricists", "composers"],
                   "詞": ["lyricists"], "曲": ["composers"], "作詞": ["lyricists"], "作曲": ["composers"],
                   "主唱": ["artists"], "合唱": ["choirs"], "編曲": ["arrangers"], "翻譯": ["translators"]}
        for row in rows:
            match = re.match(r"^(.+?)\s*[：:]\s*(.+)$", row)
            if match and match[1] in mapping:
                for key in mapping[match[1]]:
                    fields[key] = list(dict.fromkeys(fields.get(key, []) + [clean(item) for item in re.split(r"[、;；]", match[2]) if clean(item)]))
    plain = clean(" ".join(parsed.text))
    ccli = re.search(r"CCLI\s*#\s*(\d{3,12})\b", plain, re.I)
    isrc = re.search(r"ISRC\s*#\s*([A-Za-z]{2}[A-Za-z0-9]{3}\d{7})\b", plain, re.I)
    if ccli:
        fields["ccli"] = ccli[1]
    if isrc:
        fields["isrc"] = isrc[1].upper()
    return validate_fields(fields)


def album_metadata(text, page):
    parsed = Page(text, page)
    identity = album_id(page)
    if not identity:
        raise ValueError("album metadata requires an explicit product page")
    code = identity.rsplit(":", 1)[1].lower()
    fields = {"album_page": page}
    title = parsed.meta.get("og:title", "").removesuffix(" - 小羊詩歌靈修網")
    if title:
        fields["title"] = title
    # Only an image whose asset name identifies this album is eligible. Generic
    # OG banners, avatars and site logos are deliberately excluded.
    candidates = []
    og = urljoin(page, parsed.meta.get("og:image", ""))
    # An album-specific OG image is useful; a site-wide share image is not.
    if public_url(og) and Path(urlparse(og).path).stem.lower() == code:
        candidates.append((1000000, og))
    for image in parsed.images:
        urls = [image.get("src", "")]
        urls += [part.strip().split()[0] for part in image.get("srcset", "").split(",") if part.strip()]
        for href in urls:
            url = urljoin(page, href)
            name = Path(urlparse(url).path).name.lower()
            if public_url(url) and re.match(re.escape(code) + r"[._-]", name):
                match = re.search(r"(?:^|\s)(\d+)w(?:\s|$)", image.get("srcset", ""))
                width = int(image.get("width", "0")) if image.get("width", "0").isdigit() else 0
                candidates.append((width + (int(match[1]) if match else 0), url))
    if candidates:
        fields["cover_url"] = sorted(candidates, reverse=True)[0][1]
    return validate_fields(fields)


class MetadataStore:
    def __init__(self, state, root):
        self.state, self.root = state, root
        self.db = state.db
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS metadata_observations (
                entity TEXT NOT NULL,provider TEXT NOT NULL,source TEXT NOT NULL,
                input_digest TEXT NOT NULL,extractor TEXT NOT NULL,fields TEXT NOT NULL,
                PRIMARY KEY(entity,provider,source));
        """)

    def observe(self, entity, provider, source, fields, input_digest, extractor=EXTRACTOR_VERSION):
        if provider not in SOURCE_PRIORITIES or not re.fullmatch(r"(?:song:\d+|book:\d+|album:[A-Za-z0-9:_-]+)", entity):
            raise ValueError("invalid metadata identity/provider")
        fields = validate_fields(fields)
        saved = self.db.execute("SELECT input_digest,extractor FROM metadata_observations WHERE entity=? AND provider=? AND source=?", (entity, provider, source)).fetchone()
        if saved and saved[0] == input_digest and saved[1] == extractor:
            return False
        self.db.execute("INSERT OR REPLACE INTO metadata_observations VALUES (?,?,?,?,?,?)", (entity, provider, source, input_digest, extractor, json.dumps(fields, ensure_ascii=False, sort_keys=True)))
        self.db.commit()
        return True

    def manual(self, path, known_songs):
        document = load(path, {"schema_version": 1, "entities": {}})
        if document.get("schema_version") != 1 or not isinstance(document.get("entities"), dict):
            raise ValueError("manual metadata requires schema_version=1 and entities")
        validated = []
        for entity, fields in document["entities"].items():
            if not re.fullmatch(r"(?:song:\d+|book:\d+|album:[A-Za-z0-9:_-]+)", entity):
                raise ValueError("invalid manual entity identity: " + entity)
            if entity.startswith("song:") and int(entity.split(":")[1]) not in known_songs:
                raise ValueError(f"unknown song identity in manual metadata: {entity}")
            fields = validate_fields(fields)
            if fields.get("cover_file"):
                source = Path(fields["cover_file"]).expanduser()
                if not source.is_absolute():
                    source = path.parent / source
                source = source.resolve(strict=True)
                if not source.is_file():
                    raise ValueError("cover_file must identify a local file")
                fields["cover_url"] = source.as_uri() + "?sha256=" + digest(source)
                fields["cover_file"] = str(source)
            validated.append((entity, fields))
        # Validate the whole edit before replacing the prior valid manual layer.
        source = str(path.resolve())
        with self.db:
            self.db.execute("DELETE FROM metadata_observations WHERE provider='manual'")
            for entity, fields in validated:
                self.db.execute("INSERT INTO metadata_observations VALUES (?,?,?,?,?,?)", (entity, "manual", source, hashlib.sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest(), "manual-1", json.dumps(fields, ensure_ascii=False)))

    def entities(self, allowed=None):
        observations = defaultdict(lambda: defaultdict(list))
        for row in self.db.execute("SELECT * FROM metadata_observations ORDER BY entity,provider,source"):
            if allowed is not None and row["entity"] not in allowed:
                continue
            provenance = dict(provider=row["provider"], source=row["source"], input_digest=row["input_digest"], extractor=row["extractor"], confidence="explicit")
            for name, value in json.loads(row["fields"]).items():
                observations[row["entity"]][name].append(dict(value=value, **provenance))
        result = {}
        for entity, fields in observations.items():
            selected, sources, conflicts = {}, {}, {}
            for name, candidates in fields.items():
                candidates.sort(key=lambda item: (-SOURCE_PRIORITIES[item["provider"]], item["source"]))
                selected[name] = candidates[0]["value"]
                sources[name] = {key: value for key, value in candidates[0].items() if key != "value"}
                unique = {json.dumps(item["value"], sort_keys=True, ensure_ascii=False) for item in candidates}
                if len(unique) > 1:
                    conflicts[name] = candidates
            result[entity] = dict(fields=selected, provenance=sources, conflicts=conflicts)
        return result

    def export(self):
        entities = self.entities()
        covers = load(self.root / "covers.json")
        for item in entities.values():
            fields = item["fields"]
            related = entities.get(fields.get("album_id"), {})
            # Album artwork is an explicit relation, separate from recording data.
            url = fields.get("cover_url", related.get("fields", {}).get("cover_url"))
            asset = covers.get(url)
            if asset and valid_cover(self.root, asset):
                item["cover"] = asset
            item["missing"] = [key for key in ["tags", "artists"] if not fields.get(key)] if "catalog_number" in fields else []
            if "catalog_number" in fields and "cover" not in item:
                item["missing"].append("cover")
        document = dict(schema_version=SCHEMA_VERSION, entities=entities)
        changed = atomic(self.root / "manifest.json", document)
        index = defaultdict(list)
        for entity, item in entities.items():
            for tag in item["fields"].get("tags", []):
                index[tag].append(entity)
        atomic(self.root / "tags.json", dict(schema_version=1, tags=dict(sorted(index.items()))))
        atomic(self.root / "review.json", dict(schema_version=1, entities={key: dict(missing=item["missing"], conflicts=sorted(item["conflicts"]))
                                                                        for key, item in entities.items() if item["missing"] or item["conflicts"]}))
        summary = dict(entities=len(entities), songs=sum(key.startswith("song:") for key in entities),
                       albums=sum(key.startswith("album:") for key in entities),
                       songs_with_tags=sum(key.startswith("song:") and bool(item["fields"].get("tags")) for key, item in entities.items()),
                       songs_with_cover=sum(key.startswith("song:") and "cover" in item for key, item in entities.items()),
                       unique_cover_files=len({item["cover"]["filename"] for item in entities.values() if "cover" in item}),
                       fields_with_conflicts=sum(len(item["conflicts"]) for item in entities.values()), manifest_changed=changed)
        return document, summary


def valid_cover(root, item):
    filename = item.get("filename", "")
    path = root / "Covers" / filename
    return (bool(filename) and Path(filename).name == filename and path.is_file() and not path.is_symlink()
            and digest(path) == item.get("sha256"))


def cover_cached(root, url):
    item = load(root / "covers.json").get(url)
    return root / "Covers" / item["filename"] if item and valid_cover(root, item) else None


def prepare_cover(path, media, minimum):
    row = media.inspect([path])[0]
    if not row["valid"] or row.get("format") != "image" or min(row.get("width", 0), row.get("height", 0)) < minimum:
        raise ValueError("cover is invalid or below minimum resolution")
    if not .5 <= row["width"] / row["height"] <= 2:
        raise ValueError("cover has banner-like aspect ratio")
    extension = {"public.jpeg": ".jpg", "public.png": ".png", "org.webmproject.webp": ".webp", "public.webp": ".webp"}.get(row.get("image_type"))
    if not extension:
        raise ValueError("unsupported cover image format")
    target = path.with_suffix(extension)
    if target != path:
        path.replace(target)
    return target


def publish_cover(root, job, prepared, media, limit_bytes, deferred_type):
    root.mkdir(parents=True, exist_ok=True)
    index = load(root / "covers.json")
    destination = root / "Covers"
    destination.mkdir(exist_ok=True)
    checksum = digest(prepared)
    filename = checksum + prepared.suffix.lower()
    target = destination / filename
    current = sum(path.stat().st_size for path in destination.iterdir() if path.is_file() and not path.is_symlink())
    additional = 0 if target.exists() else prepared.stat().st_size
    # Include room for the deterministic preview, even before it is generated.
    if current + additional + 4_000_000 > limit_bytes:
        raise deferred_type("cover_limit: 封面容量已满，保留已有封面")
    row = media.inspect([prepared])[0]
    if not target.exists() or digest(target) != checksum:
        os.replace(prepared, target)
    preview = destination / (checksum + "-512.png")
    if not preview.exists():
        with_preview = media.call("thumbnail", [target], destination)[0]
        produced = with_preview.get("thumbnail")
        if produced:
            Path(produced).replace(preview)
    item = dict(filename=filename, sha256=checksum, width=row["width"], height=row["height"], source=job["url"])
    item["quality"] = "source_thumbnail" if min(row["width"], row["height"]) < 512 else "source_resolution"
    if preview.exists():
        item["thumbnail"] = preview.name
    index[job["url"]] = item
    atomic(root / "covers.json", index)
    return target


def collect_catalog(context):
    store, library, songs = context["store"], context["library"], context["songs"]
    cached = 0
    with sqlite3.connect("file:" + str(library / "db/booksV5.db") + "?mode=ro", uri=True) as db:
        columns = {row[1] for row in db.execute("PRAGMA table_info(Image)")}
        categories = dict(db.execute("SELECT id,category FROM Image")) if "category" in columns else {}
    for song in songs:
        fields = dict(title=song["title"], catalog_book=song["book"], catalog_number=song["number"])
        if categories.get(song["id"]):
            fields["catalog_category"] = categories[song["id"]]
        content = json.dumps(fields, ensure_ascii=False, sort_keys=True)
        cached += not store.observe(f"song:{song['id']}", "catalog", "catalog:" + str(song["id"]), fields, hashlib.sha256(content.encode()).hexdigest(), "catalog-1")
    return [], cached


def collect_lamb(context):
    store, songs, resources, fetch_html = (context[key] for key in ["store", "songs", "resources", "fetch_html"])
    problems, cached = [], 0
    selected = {song["id"] for song in songs}
    albums = defaultdict(set)
    for resource in resources:
        # Each collector owns its source namespace; audio providers may share
        # the resource queue without becoming metadata sources for other books.
        if not public_url(resource.get("page", "")) or not urlparse(resource["page"]).path.startswith("/songs/"):
            continue
        ids = selected.intersection(resource.get("song_ids", []))
        if not ids:
            continue
        page = resource["page"]
        try:
            text = fetch_html(page)
            fields = song_metadata(text, page)
            checksum = hashlib.sha256(text.encode()).hexdigest()
            for song_id in ids:
                cached += not store.observe(f"song:{song_id}", "lamb_official", page, fields, checksum)
            if fields.get("album_page"):
                albums[fields["album_page"]].update(ids)
        except Exception as error:
            problems.append(dict(stage="metadata", source=page, error=str(error)[:240]))
    for page in sorted(albums):
        try:
            text = fetch_html(page)
            fields = album_metadata(text, page)
            identity = album_id(page)
            cached += not store.observe(identity, "lamb_official", page, fields, hashlib.sha256(text.encode()).hexdigest())
        except Exception as error:
            problems.append(dict(stage="metadata", source=page, error=str(error)[:240]))
    return problems, cached


def collect_manual(context):
    path, library, store = (context[key] for key in ["manual_path", "library", "store"])
    # No edit file is not an instruction to erase a prior human edit.
    # An explicit empty entities object removes that manual layer.
    if path.exists():
        with sqlite3.connect("file:" + str(library / "db/booksV5.db") + "?mode=ro", uri=True) as db:
            known = {row[0] for row in db.execute("SELECT id FROM Image")}
        store.manual(path, known)
    return [], 0


COLLECTORS = {"catalog": collect_catalog, "lamb_official": collect_lamb, "hymn_service": hymnal_recordings.collect, "manual": collect_manual}


def enrich(store, library, songs, resources, state_root, fetch_html, enabled_sources, manual_path):
    problems, cached = [], 0
    context = dict(store=store, library=library, songs=songs, resources=resources,
                   state_root=state_root, fetch_html=fetch_html, manual_path=manual_path)
    for provider in enabled_sources:
        try:
            issues, reused = COLLECTORS[provider](context)
            problems.extend(issues)
            cached += reused
        except Exception as error:
            problems.append(dict(stage="metadata", provider=provider, error=str(error)[:240]))
    entities = store.entities()
    covers = defaultdict(set)
    for song in songs:
        row = entities.get(f"song:{song['id']}", {}).get("fields", {})
        related = entities.get(row.get("album_id"), {}).get("fields", {})
        url = row.get("cover_url", related.get("cover_url"))
        if url and (public_url(url) or url.startswith("file://")):
            covers[url].add(song["id"])
    return covers, problems, cached
