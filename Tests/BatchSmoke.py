"""Check resume, aliases, budgets, corruption recovery and original-data preservation."""
from collections import Counter
import importlib.util
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("hymnal_batch", ROOT / "Scripts/hymnal_batch.py")
batch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(batch)
REAL_APP_RUNNING = batch.app_running


class FakeNetwork:
    def __init__(self, fixture):
        self.fixture = fixture
        self.calls = 0
        self.fail = False
        self.budget = SimpleNamespace(used=Counter())
        self.stop = threading.Event()

    def download(self, url, target, kind, maximum):
        self.calls += 1
        if self.fail:
            raise ValueError("fixture connection failure")
        shutil.copyfile(self.fixture, target)
        self.budget.used[kind] += target.stat().st_size
        return dict(bytes=target.stat().st_size)


class BatchSmoke(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = tempfile.TemporaryDirectory(prefix="HymnalMusic-batch-fixtures-")
        cls.fixture = Path(cls.shared.name) / "test.mp3"
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-c:a", "libmp3lame", "-b:a", "64k", str(cls.fixture)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.shared.cleanup()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="HymnalMusic-batch-test-")
        self.root = Path(self.temporary.name)
        self.library = self.root / "LibraryData"
        self.library.mkdir()
        self.state = batch.State(self.root / "Automation")
        self.network = FakeNetwork(self.fixture)
        self.args = SimpleNamespace(workers=2, retry_errors=False, no_compress=True, cache_limit_mb=10)
        self.guard = patch.object(batch, "app_running", return_value=False)
        self.guard.start()

    def tearDown(self):
        self.state.db.close()
        self.guard.stop()
        self.temporary.cleanup()

    def plan(self, ids=(1,), url="https://w247.net/files/songs/shared.mp3"):
        return self.state.plan("vocal", url, "https://w247.net/songs/shared/", ids)

    def execute(self, keys=None):
        batch.execute(self.state.jobs(keys), self.library, self.state, self.network, None, self.args)

    def test_resume_and_new_alias_without_redownload(self):
        key = self.plan()
        self.execute()
        self.assertEqual(self.network.calls, 1)
        self.execute()
        self.assertEqual(self.network.calls, 1)
        index = self.library / "AudioCache/tracks.json"
        tracks = batch.read_json(index)
        tracks["1-vocal"]["keepOffline"] = True
        batch.atomic_json(index, tracks)
        self.plan((2,))
        self.execute()
        tracks = batch.read_json(self.library / "AudioCache/tracks.json")
        self.assertEqual(tracks["1-vocal"]["filename"], tracks["2-vocal"]["filename"])
        self.assertTrue(tracks["1-vocal"]["keepOffline"])
        self.assertFalse(tracks["2-vocal"]["keepOffline"])
        self.assertEqual(self.network.calls, 1)
        self.assertEqual(json.loads(self.state.jobs({key})[0]["songs"]), [1, 2])

    def test_audio_only_reuses_only_matching_permanent_links(self):
        page = "https://w247.net/songs/shared/"
        song = dict(id=1, book="小羊诗歌", official_page=page)
        row = dict(page=page, song_ids=[1, 2], vocal="https://w247.net/files/songs/shared.mp3")
        with patch.object(batch, "resolve_lamb", return_value=([], [])) as refresh:
            resources, issues = batch.resolve([song], None, None, 1, [row])
            self.assertEqual(resources, [dict(row, song_ids=[1])])
            self.assertEqual(issues, [])
            refresh.assert_not_called()
            for index in ([dict(row, page=page + "other")], [dict(row, song_ids=[2])],
                          [dict(row, vocal=row["vocal"] + "?expires=1")], [row, row], []):
                batch.resolve([song], None, None, 1, index)
                refresh.assert_called_once()
                refresh.reset_mock()
            batch.resolve([song], None, None, 1, [row], include_backing=True)
            refresh.assert_called_once()
        self.assertEqual(row["song_ids"], [1, 2])

    def test_fast_aac_checks_duration_decode_and_size(self):
        path = self.root / "high.mp3"
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-i", str(self.fixture),
                        "-c:a", "libmp3lame", "-b:a", "320k", str(path)], check=True)
        original = batch.audio_info(path)
        compact = batch.prepare_audio(path, True, 96)
        self.assertEqual(compact.suffix, ".m4a")
        saved = batch.audio_info(compact, decode=True)
        self.assertTrue(saved["valid"])
        self.assertLess(saved["bytes"], original["bytes"])
        self.assertLess(abs(saved["duration"] - original["duration"]), .15)
        self.assertEqual(batch.prepare_audio(self.fixture, True, 96), self.fixture)

    def test_missing_and_corrupt_cache_are_repaired(self):
        self.plan()
        self.execute()
        path = Path(self.state.jobs()[0]["path"])
        path.unlink()
        self.execute()
        self.assertEqual(self.network.calls, 2)
        path.write_text("<html>corrupt</html>")
        self.execute()
        self.assertEqual(self.network.calls, 3)
        self.assertEqual(batch.sha256(path), batch.sha256(self.fixture))
        self.assertTrue(batch.audio_info(path, decode=True)["valid"])

    def test_failed_job_retries_without_false_success(self):
        self.plan()
        self.network.fail = True
        self.execute()
        self.assertEqual(self.state.jobs()[0]["status"], "error")
        calls = self.network.calls
        self.execute()
        self.assertEqual(self.network.calls, calls)  # backoff is persisted
        self.args.retry_errors = True
        self.network.fail = False
        self.execute()
        self.assertEqual(self.state.jobs()[0]["status"], "done")
        self.assertFalse(list((self.state.root / "work").glob("*")))

    def test_interrupted_state_recovers_as_pending(self):
        key = self.plan()
        self.state.update(key, status="running", attempts=1)
        self.state.db.close()
        self.state = batch.State(self.root / "Automation")
        self.assertEqual(self.state.jobs()[0]["status"], "pending")
        self.assertEqual(self.state.jobs()[0]["attempts"], 1)

    def test_interrupted_temporary_files_are_cleaned_without_following_links(self):
        work = self.state.root / "work"
        work.mkdir()
        owned = work / "0123456789-abcd1234"
        owned.mkdir()
        (owned / "source.partial").write_bytes(b"incomplete")
        keeper = work / "unrelated-data"
        keeper.mkdir()
        external = self.root / "external-keeper"
        external.mkdir()
        (external / "keep").write_text("keep")
        (work / "abcdef1234-link").symlink_to(external, target_is_directory=True)
        self.state.db.close()
        self.state = batch.State(self.root / "Automation")
        self.assertFalse(owned.exists())
        self.assertTrue(keeper.exists())
        self.assertEqual((external / "keep").read_text(), "keep")

    def test_capacity_defers_without_evicting_other_tracks(self):
        self.plan()
        self.execute()
        manifest = self.library / "AudioCache/tracks.json"
        before = manifest.read_bytes()
        audio = Path(self.state.jobs()[0]["path"])
        prepared = self.root / "another.mp3"
        prepared.write_bytes(self.fixture.read_bytes() + b"a-different-hash")
        job = dict(kind="vocal", songs="[2]", page="https://w247.net/songs/two/", url="https://w247.net/files/two.mp3")
        with self.assertRaises(batch.Deferred):
            batch.publish_audio(self.library, job, prepared.stat().st_size, prepared, audio.stat().st_size)
        self.assertEqual(manifest.read_bytes(), before)
        self.assertTrue(audio.exists())
        self.assertTrue(prepared.exists())

    def test_manual_score_and_import_are_preserved(self):
        root = self.library / "LocalAssets"
        root.mkdir()
        manual = root / "manual.pdf"
        manual.write_bytes(b"human-selected-original")
        batch.atomic_json(root / "assets.json", {"score-1": manual.name})
        candidate = self.root / "candidate.pdf"
        candidate.write_bytes(b"new-official-optional-score")
        batch.publish_score(self.library, dict(songs="[1,2]"), candidate)
        result = batch.read_json(root / "assets.json")
        self.assertEqual(result["score-1"], manual.name)
        self.assertEqual(manual.read_bytes(), b"human-selected-original")
        self.assertTrue((root / result["score-2"]).exists())

    def test_changed_content_hash_score_is_repaired(self):
        candidate = self.root / "official.pdf"
        candidate.write_bytes(b"official-file-bytes")
        published = batch.publish_score(self.library, dict(songs="[1]"), candidate)
        digest = published.stem
        published.write_bytes(b"corrupted-pdf")
        candidate.write_bytes(b"official-file-bytes")
        restored = batch.publish_score(self.library, dict(songs="[1]"), candidate)
        self.assertEqual(restored.stem, digest)
        self.assertEqual(batch.sha256(restored), digest)

    def test_original_score_is_separate_from_manual_pdf_and_reused(self):
        # A real PNG, deliberately named .pdf to match the generic score queue.
        import base64
        image = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jB1kAAAAASUVORK5CYII=")
        fixture = self.root / "score.png"
        fixture.write_bytes(image)
        self.network.fixture = fixture
        assets = self.library / "LocalAssets"
        assets.mkdir()
        (assets / "manual.pdf").write_bytes(b"manual-original-bytes")
        batch.atomic_json(assets / "assets.json", {"score-29711": "manual.pdf"})
        media = batch.Media(self.state.root)
        key = self.state.plan("score", batch.hymn_service.image_url(29711), "https://12180.net/", [29711])
        batch.execute(self.state.jobs({key}), self.library, self.state, self.network, media, self.args)
        result = batch.read_json(assets / "assets.json")
        self.assertEqual(result["score-29711"], "manual.pdf")
        self.assertEqual((assets / "manual.pdf").read_bytes(), b"manual-original-bytes")
        self.assertTrue(result["original-29711"].endswith(".png"))
        self.assertEqual((assets / result["original-29711"]).read_bytes(), image)
        batch.execute(self.state.jobs({key}), self.library, self.state, self.network, media, self.args)
        self.assertEqual(self.network.calls, 1)

    def test_application_and_corrupt_manifest_block_publication(self):
        candidate = self.root / "candidate.pdf"
        candidate.write_bytes(b"test")
        with patch.object(batch, "app_running", return_value=True):
            with self.assertRaises(batch.Deferred):
                batch.publish_score(self.library, dict(songs="[1]"), candidate)
        root = self.library / "LocalAssets"
        root.mkdir()
        manifest = root / "assets.json"
        manifest.write_text("broken-json-should-not-be-replaced")
        with self.assertRaises(json.JSONDecodeError):
            batch.publish_score(self.library, dict(songs="[1]"), candidate)
        self.assertEqual(manifest.read_text(), "broken-json-should-not-be-replaced")
        self.assertIsNone(batch.inside_file(root, "../somewhere.pdf"))

    def test_running_application_detection_uses_actual_process_identity(self):
        # A locally built sleeper can run at the test bundle path on macOS.
        binary = self.root / "Fake.app/Contents/MacOS/HymnalMusic"
        binary.parent.mkdir(parents=True)
        subprocess.run(["xcrun", "clang", "-x", "c", "-", "-o", str(binary)],
                       input=b"#include <unistd.h>\nint main(void) { sleep(10); return 0; }", check=True)
        process = subprocess.Popen([str(binary)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.assertIsNone(process.poll())
            self.assertTrue(REAL_APP_RUNNING())
        finally:
            process.terminate()
            process.wait(timeout=3)

    def test_parallel_budget_reservations_cannot_overcommit(self):
        budget = batch.Budget({"audio": 100})
        budget.reserve("audio", 70)
        with self.assertRaises(batch.Deferred):
            budget.reserve("audio", 40)
        budget.finish("audio", 70, 60)
        budget.reserve("audio", 40)
        budget.finish("audio", 40, 35)
        self.assertEqual(budget.used["audio"], 95)
        with self.assertRaises(batch.Deferred):
            budget.reserve("audio", 6)

    def test_link_parser_rejects_off_site_and_preserves_nested_labels(self):
        rows = batch.Links("<a href='/files/a.mp3'><span>mp3 原唱</span>音乐</a><a href='https://elsewhere.test/a'>bad</a>", "https://w247.net/songs/a/").rows
        self.assertEqual(rows, [("https://w247.net/files/a.mp3", "mp3 原唱音乐")])

    def test_dns_resolution_is_shared_across_workers(self):
        network = batch.Network.__new__(batch.Network)
        network.record_lock = threading.Lock()
        network.record_value, network.record_until = None, 0
        calls = []

        def record(cache):
            calls.append(cache)
            return ("validated-ech", ["104.21.12.175"])

        network.original_record = record
        with batch.ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(network.cached_record, [self.root] * 8))
        self.assertEqual(len(calls), 1)
        self.assertEqual(len(set(str(row) for row in results)), 1)

    def test_audit_distinguishes_identical_lyrics_from_same_title(self):
        class IdentityMedia:
            def normalize(self, rows):
                return ["".join(c.lower() for c in row if c.isalnum()) for row in rows]

            def inspect(self, paths):
                return []

        db = self.library / "db"
        db.mkdir()
        with sqlite3.connect(db / "booksV5.db") as connection:
            connection.executescript("""
                CREATE TABLE Book(id INTEGER,name TEXT);
                CREATE TABLE Image(id INTEGER,bookid INTEGER,n TEXT,no INTEGER,mt TEXT,gid INTEGER,bid INTEGER);
                INSERT INTO Book VALUES(28,'小羊诗歌');
                INSERT INTO Image VALUES(1,28,'Same title',1,'',100,0);
                INSERT INTO Image VALUES(2,28,'Same title',2,'a',100,0);
                INSERT INTO Image VALUES(3,28,'Same title',3,'',101,0);
            """)
        with sqlite3.connect(db / "offline.db") as connection:
            connection.executescript("""
                CREATE TABLE words(id INTEGER,content TEXT);
                INSERT INTO words VALUES(1,'Same words!');
                INSERT INTO words VALUES(2,'Same words');
                INSERT INTO words VALUES(3,'Different words');
            """)
        audio = self.library / "诗歌本/music/1/u100.mp3"
        audio.parent.mkdir(parents=True)
        shutil.copyfile(self.fixture, audio)
        before = {path: batch.sha256(path) for path in db.glob("*.db")}
        page = "https://w247.net/songs/shared/"
        entry = dict(fields=dict(catalog_book="小羊诗歌", catalog_number=1),
                     provenance=dict(title=dict(provider="lamb_official", source=page)))
        batch.atomic_json(self.library / "Metadata/manifest.json",
                          dict(schema_version=1, entities={"song:1": entry, "song:2": entry}))
        songs = batch.catalog(self.library, ["小羊诗歌"])
        self.assertEqual([song.get("official_page") for song in songs], [page, None, None])
        result = batch.audit(self.library, songs, self.state, IdentityMedia())
        group = result["versions"][0]
        self.assertEqual(sorted(len(ids) for ids in group["exact_normalized_lyrics_groups"].values()), [1, 2])
        self.assertFalse(group["recordings_merged"])
        self.assertEqual(sum(bool(song["vocal"]) for song in result["songs"]), 2)
        self.assertEqual(before, {path: batch.sha256(path) for path in db.glob("*.db")})
        self.assertEqual(batch.sha256(audio), batch.sha256(self.fixture))


if __name__ == "__main__":
    unittest.main(verbosity=2)
