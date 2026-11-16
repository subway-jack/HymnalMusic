"""Metadata provenance, manual edits, cover identity and shared-job behavior."""
from pathlib import Path
import importlib.util
import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts"))
import hymnal_batch as batch
import hymnal_metadata as metadata


class MetadataSmoke(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = tempfile.TemporaryDirectory(prefix="HymnalMusic-cover-fixtures-")
        cls.shared_root = Path(cls.shared.name)
        cls.media = batch.Media(cls.shared_root)
        cls.image = cls.shared_root / "source.png"
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=360x360", "-frames:v", "1", "-threads", "1", str(cls.image)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.shared.cleanup()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="HymnalMusic-metadata-test-")
        self.root = Path(self.temporary.name)
        self.library = self.root / "LibraryData"
        self.library.mkdir()
        self.state = batch.State(self.root / "Automation")
        self.store = metadata.MetadataStore(self.state, self.library / "Metadata")

    def tearDown(self):
        self.state.db.close()
        self.temporary.cleanup()

    def observe(self, entity="song:1", provider="catalog", fields=None, checksum="a", source=None, extractor="test-1"):
        return self.store.observe(entity, provider, source or provider, fields or {"title": "Title"}, checksum, extractor)

    def test_manual_priority_and_empty_array_survive_source_refresh(self):
        self.observe(fields={"title": "Local title", "tags": ["local"]})
        self.observe(provider="lamb_official", fields={"title": "Official title", "tags": ["worship"]})
        manual = self.root / "overrides.json"
        manual.write_text(json.dumps({"schema_version": 1, "entities": {"song:1": {"tags": [], "custom.note": "human choice"}}}))
        self.store.manual(manual, {1})
        self.observe(provider="lamb_official", fields={"title": "Updated", "tags": ["new tag"]}, checksum="updated")
        item = self.store.entities()["song:1"]
        self.assertEqual(item["fields"]["tags"], [])
        self.assertEqual(item["fields"]["title"], "Updated")
        self.assertEqual(item["fields"]["custom.note"], "human choice")
        self.assertEqual(item["provenance"]["tags"]["provider"], "manual")
        self.assertIn("tags", item["conflicts"])

    def test_invalid_manual_file_does_not_erase_valid_overrides(self):
        path = self.root / "overrides.json"
        path.write_text('{"schema_version":1,"entities":{"song:1":{"tags":["keep"]}}}')
        self.store.manual(path, {1})
        path.write_text('{"schema_version":1,"entities":{"song:1":{"tags":["new"]},"song:2":{"tags":"bad"}}}')
        with self.assertRaises(ValueError):
            self.store.manual(path, {1, 2})
        self.assertEqual(self.store.entities()["song:1"]["fields"]["tags"], ["keep"])
        path.write_text('{"schema_version":1,"entities":{"song:999":{"title":"unknown"}}}')
        with self.assertRaises(ValueError):
            self.store.manual(path, {1})

    def test_removed_override_returns_to_automatic_source(self):
        self.observe(fields={"title": "Original"})
        path = self.root / "manual.json"
        path.write_text('{"schema_version":1,"entities":{"song:1":{"title":"Manual"}}}')
        self.store.manual(path, {1})
        self.assertEqual(self.store.entities()["song:1"]["fields"]["title"], "Manual")
        path.write_text('{"schema_version":1,"entities":{}}')
        self.store.manual(path, {1})
        self.assertEqual(self.store.entities()["song:1"]["fields"]["title"], "Original")

    def test_new_extractor_version_reprocesses_same_input(self):
        self.assertTrue(self.observe())
        self.assertFalse(self.observe())
        self.assertTrue(self.observe(fields={"title": "Improved parsing"}, extractor="test-2"))
        self.assertEqual(self.store.entities()["song:1"]["fields"]["title"], "Improved parsing")

    def test_theme_tags_exclude_sitewide_sidebar_and_keep_credit_roles(self):
        text = '''<meta property="og:title" content="永遠 - 小羊詩歌靈修網">
            <meta name="keywords" content="敬拜,感恩">
            <a href="/songs/tag/unrelated/">sitewide unrelated tag</a>
            <a href="/product/lm06/"><span>出自《永遠》專輯</span></a>
            <div>CCLI # 5335019</div><div>ISRC # uspku0860001</div>
            <!-- Credits section begins --><p>詞、曲：林婉容</p><p>主唱：林婉容</p>
            <p>編曲：林婉容、Brian Steckler</p><!-- Credits section ends -->'''
        result = metadata.song_metadata(text, "https://w247.net/songs/yong-yuan/")
        self.assertEqual(result["tags"], ["敬拜", "感恩"])
        self.assertEqual(result["album_id"], "album:lamb:lm06")
        self.assertEqual(result["isrc"], "USPKU0860001")
        self.assertEqual(result["ccli"], "5335019")
        self.assertEqual(result["lyricists"], result["composers"])
        self.assertEqual(result["arrangers"], ["林婉容", "Brian Steckler"])

    def test_same_title_has_no_album_or_recording_metadata_transfer(self):
        self.observe("song:1", fields={"title": "Same", "album_id": "album:lamb:lm06", "tags": ["first"]})
        self.observe("song:2", fields={"title": "Same"})
        items = self.store.entities()
        self.assertNotIn("album_id", items["song:2"]["fields"])
        self.assertNotIn("tags", items["song:2"]["fields"])

    def test_album_specific_cover_wins_generic_share_image_is_rejected(self):
        generic = '<meta property="og:image" content="https://w247.net/images/og-image2c.jpg"><img src="/images/avatar.jpg" width="500">'
        self.assertNotIn("cover_url", metadata.album_metadata(generic, "https://w247.net/product/lm06/"))
        explicit = generic + '<img src="/_astro/lm06.hash.webp" width="240">'
        self.assertEqual(metadata.album_metadata(explicit, "https://w247.net/product/lm06/")["cover_url"], "https://w247.net/_astro/lm06.hash.webp")
        original = '<meta property="og:image" content="https://w247.net/images/product/lm06.jpg">' + explicit
        # A later duplicate meta can override by HTML convention; put explicit last.
        original = explicit + '<meta property="og:image" content="https://w247.net/images/product/lm06.jpg">'
        self.assertEqual(metadata.album_metadata(original, "https://w247.net/product/lm06/")["cover_url"], "https://w247.net/images/product/lm06.jpg")

    def test_custom_fields_and_schema_validation(self):
        self.assertEqual(metadata.validate_fields({"custom.tempo_bpm": 120}), {"custom.tempo_bpm": 120})
        for fields in [{"year": True}, {"tags": "text"}, {"isrc": "wrong"}, {"random_field": "no"}, {"ccli": "javascript:1"}]:
            with self.assertRaises(ValueError):
                metadata.validate_fields(fields)

    def test_manifest_is_deterministic_and_explicit_album_cover_is_shared(self):
        root = self.library / "Metadata"
        cover = root / "Covers/cover.jpg"
        cover.parent.mkdir(parents=True)
        cover.write_bytes(b"original-image-fixture")
        url = "https://w247.net/images/product/lm06.jpg"
        metadata.atomic(root / "covers.json", {url: dict(filename=cover.name, sha256=metadata.digest(cover))})
        self.observe("album:lamb:lm06", fields={"cover_url": url})
        for song_id in [1, 2]:
            self.observe(f"song:{song_id}", fields={"title": "Song", "catalog_number": song_id, "album_id": "album:lamb:lm06", "tags": ["敬拜"]})
        _, first = self.store.export()
        before = (root / "manifest.json").read_bytes()
        document, repeated = self.store.export()
        self.assertTrue(first["manifest_changed"])
        self.assertFalse(repeated["manifest_changed"])
        self.assertEqual(before, (root / "manifest.json").read_bytes())
        self.assertEqual(first["songs_with_cover"], 2)
        self.assertEqual(first["unique_cover_files"], 1)
        self.assertEqual(document["entities"]["song:1"]["cover"], document["entities"]["song:2"]["cover"])
        self.assertEqual(metadata.load(root / "tags.json")["tags"]["敬拜"], ["song:1", "song:2"])
        cover.write_bytes(b"corrupt")
        self.assertIsNone(metadata.cover_cached(root, url))
        _, corrupt = self.store.export()
        self.assertEqual(corrupt["songs_with_cover"], 0)

    def test_cover_tasks_use_existing_scheduler_and_exact_url_aliases(self):
        args = SimpleNamespace(no_compress=True, cache_limit_mb=1000, cover_min_side=256, cover_max_bytes=1000000, cover_limit_mb=8)
        registry = batch.resource_handlers(self.library, None, args)
        self.assertEqual(set(registry), {"vocal", "backing", "score", "cover"})
        first = self.state.plan("cover", "https://w247.net/images/product/lm06.jpg", "album-page", [1])
        second = self.state.plan("cover", "https://w247.net/images/product/lm06.jpg", "album-page", [2])
        self.assertEqual(first, second)
        self.assertEqual(json.loads(self.state.jobs()[0]["songs"]), [1, 2])

    def test_local_cover_import_does_not_change_original_bytes(self):
        original = self.root / "human-cover.png"
        original.write_bytes(b"image-original-bytes")
        overrides = self.root / "manual.json"
        overrides.write_text(json.dumps({"schema_version": 1, "entities": {"song:1": {"cover_file": original.name}}}))
        self.store.manual(overrides, {1})
        fields = self.store.entities()["song:1"]["fields"]
        self.assertTrue(fields["cover_url"].startswith(original.resolve().as_uri()))
        self.assertIn(metadata.digest(original), fields["cover_url"])
        self.assertEqual(original.read_bytes(), b"image-original-bytes")

    def test_registered_source_uses_shared_field_selection(self):
        def collector(context):
            context["store"].observe("song:1", "fixture", "fixture:track1", {"year": 2020, "custom.meter": "4/4"}, "fixture-hash", "fixture-1")
            return [], 0

        with patch.dict(metadata.COLLECTORS, {"fixture": collector}), patch.dict(metadata.SOURCE_PRIORITIES, {"fixture": 60}):
            covers, issues, _ = metadata.enrich(self.store, self.library, [{"id": 1}], [], self.state.root, None, ["fixture"], self.root / "missing.json")
            self.assertEqual(issues, [])
            self.assertFalse(covers)
            self.assertEqual(self.store.entities()["song:1"]["fields"]["year"], 2020)

    def test_missing_manual_file_preserves_human_fields(self):
        path = self.root / "manual.json"
        path.write_text('{"schema_version":1,"entities":{"song:1":{"tags":["keep"]}}}')
        self.store.manual(path, {1})
        path.unlink()
        _, issues, _ = metadata.enrich(self.store, self.library, [{"id": 1}], [], self.state.root, None, ["manual"], path)
        self.assertEqual(issues, [])
        self.assertEqual(self.store.entities()["song:1"]["fields"]["tags"], ["keep"])

    def test_real_offline_cover_import_validation_preview_and_repair(self):
        original = self.root / "cover.png"
        shutil.copyfile(self.image, original)
        before = metadata.digest(original)
        url = original.resolve().as_uri() + "?sha256=" + before
        key = self.state.plan("cover", url, url, [1, 2])
        args = SimpleNamespace(workers=2, retry_errors=False, no_compress=True, cache_limit_mb=1000,
                               reserve_free_mb=0, cover_min_side=128, cover_max_bytes=1000000, cover_limit_mb=16)
        with patch.object(batch, "app_running", return_value=False):
            batch.execute(self.state.jobs({key}), self.library, self.state, None, self.media, args)
            self.assertEqual(self.state.jobs()[0]["status"], "done")
            target = Path(self.state.jobs()[0]["path"])
            self.assertEqual(metadata.digest(target), before)
            cover = metadata.load(self.library / "Metadata/covers.json")[url]
            thumbnail = self.library / "Metadata/Covers" / cover["thumbnail"]
            info = self.media.inspect([thumbnail])[0]
            self.assertTrue(info["valid"])
            self.assertLessEqual(max(info["width"], info["height"]), 512)
            # Losing only the index must repair from the completed source bytes,
            # even if the original import path is no longer available.
            (self.library / "Metadata/covers.json").unlink()
            original.unlink()
            batch.execute(self.state.jobs({key}), self.library, self.state, None, self.media, args)
            self.assertIsNotNone(metadata.cover_cached(self.library / "Metadata", url))
            self.assertEqual(self.state.jobs()[0]["status"], "done")

    def test_invalid_cover_and_capacity_do_not_publish(self):
        invalid = self.root / "error.png"
        invalid.write_text("<html>error</html>")
        with self.assertRaises(ValueError):
            metadata.prepare_cover(invalid, self.media, 128)
        source = self.root / "source.png"
        shutil.copyfile(self.image, source)
        with self.assertRaises(batch.Deferred):
            metadata.publish_cover(self.library / "Metadata", {"url": "https://w247.net/cover.png"}, source, self.media, 1, batch.Deferred)
        self.assertTrue(source.exists())
        self.assertFalse((self.library / "Metadata/covers.json").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
