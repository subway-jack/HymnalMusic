"""Missing-ID recovery, upstream ID reuse, provenance and resumable publication."""
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts"))
import hymnal_batch as batch
import hymnal_metadata as metadata
import hymnal_recordings as recordings


class RecordingSmoke(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.songs = [dict(id=1, bookid=172, book="灵栖清泉", title="同名", number=10, variant="", vocal_id=0, backing_id=0),
                      dict(id=2, bookid=172, book="灵栖清泉", title="同名", number=11, variant="a", vocal_id=0, backing_id=0)]
        self.book = dict(code=200, msg="", result=dict(id=172, name="灵栖清泉", images=[
            dict(id=song["id"], name=song["title"], no=song["number"], multiTag=song["variant"], gId=0, bId=0)
            for song in self.songs]))
        self.calls = []

    def tearDown(self):
        self.temporary.cleanup()

    def request(self, path, parameters, headers):
        self.calls.append((path, parameters, headers))
        if path == "/catalogue/bi":
            return self.book
        song_id = int(headers["imageId"])
        return dict(code=200, msg="", result=[dict(musicId=100+song_id, fileId=100+song_id,
                    imageId=song_id, bookId=172, name="同名", musicName="关联演唱", type=0, singer="演唱者")])

    def probe(self, recording):
        self.calls.append(("probe", recording))
        return dict(recording_id=recording, passed=True, verified_tls=True, status=206, checked_bytes=1024)

    def sync(self, **options):
        return recordings.sync(self.songs, self.root, self.request, self.probe, workers=1, log=lambda _: None, **options)

    def test_exact_relations_and_offline_repeat_make_no_network_requests(self):
        first = self.sync()
        self.assertEqual(first["counts"]["recovered_vocal"], 2)
        self.assertEqual(len(self.calls), 5)
        self.assertEqual(self.calls[1][2]["imageId"], "1")
        saved = (self.root / "recording-map.json").read_bytes()
        self.calls.clear()
        repeated = self.sync(offline=True)
        self.assertEqual(repeated["counts"].get("requests", 0), 0)
        self.assertFalse(self.calls)
        self.assertEqual(saved, (self.root / "recording-map.json").read_bytes())

    def test_upstream_reused_id_and_changed_variant_never_request_audio(self):
        self.book["result"]["images"][0]["name"] = "另一首歌"
        self.book["result"]["images"][1]["multiTag"] = "b"
        report = self.sync()
        self.assertEqual(report["counts"]["identity_changed_or_missing"], 2)
        self.assertEqual(len(self.calls), 1)
        self.assertFalse(json.loads((self.root / "recording-map.json").read_text())["entries"])

    def test_other_book_and_duplicate_catalogue_ids_are_rejected(self):
        wrong = json.loads(json.dumps(self.book))
        wrong["result"]["id"] = 47
        with self.assertRaises(ValueError): recordings.book_index(wrong, self.songs[0])
        self.book["result"]["images"].append(self.book["result"]["images"][0])
        with self.assertRaises(ValueError): recordings.book_index(self.book, self.songs[0])

    def test_wrong_image_relation_does_not_become_same_title_audio(self):
        payload = self.request("/music", {}, {"imageId": "2"})
        with self.assertRaises(ValueError): recordings.options(payload, self.songs[0])
        payload["result"][0]["imageId"] = 1
        payload["result"][0]["bookId"] = 47
        with self.assertRaises(ValueError): recordings.options(payload, self.songs[0])

    def test_multiple_versions_keep_their_singers_and_separate_backing(self):
        original = self.request
        def versions(path, parameters, headers):
            result = original(path, parameters, headers)
            if path == "/music":
                row = dict(result["result"][0]); row.update(musicId=900, fileId=900, singer="另一演唱者")
                result["result"].append(row)
                backing = dict(row); backing.update(musicId=901, fileId=901, type=1)
                result["result"].append(backing)
            return result
        self.request = versions
        self.sync()
        entry = json.loads((self.root / "recording-map.json").read_text())["entries"]["1"]
        self.assertEqual((entry["vocal_id"], entry["backing_id"]), (101, 901))
        self.assertEqual([row["singer"] for row in entry["options"]], ["演唱者", "另一演唱者", "另一演唱者"])

    def test_failed_probe_is_not_published_as_available_audio(self):
        self.probe = lambda recording: dict(recording_id=recording, passed=False, verified_tls=True, status=404)
        report = self.sync()
        self.assertEqual(report["counts"]["recovered_vocal"], 0)
        self.assertEqual(report["counts"]["audio_probes_failed"], 2)

    def test_request_budget_resumes_from_already_saved_responses(self):
        report = self.sync(max_requests=2)
        self.assertEqual(report["counts"]["requests"], 2)
        self.assertTrue(report["issues"])
        self.calls.clear()
        done = self.sync()
        self.assertEqual(done["counts"]["recovered_vocal"], 2)
        self.assertEqual(len(self.calls), 3)

    def test_collector_batch_reader_and_readonly_database_work_together(self):
        self.sync()
        library = self.root / "LibraryData"
        (library / "db").mkdir(parents=True)
        dbpath = library / "db/booksV5.db"
        with sqlite3.connect(dbpath) as db:
            db.executescript("CREATE TABLE Book(id INT,name TEXT); CREATE TABLE Image(id INT,bookid INT,n TEXT,no INT,mt TEXT,gid INT,bid INT);")
            db.execute("INSERT INTO Book VALUES(172,'灵栖清泉')")
            db.executemany("INSERT INTO Image VALUES(?,?,?,?,?,?,?)", [(s["id"],172,s["title"],s["number"],s["variant"],0,0) for s in self.songs])
        before = hashlib.sha256(dbpath.read_bytes()).hexdigest()
        state = batch.State(self.root / "state")
        store = metadata.MetadataStore(state, library / "Metadata")
        context = dict(songs=self.songs, store=store, state_root=self.root)
        recordings.collect(context); store.export()
        resolved = batch.catalog(library, ["灵栖清泉"])
        self.assertEqual([s["vocal_id"] for s in resolved], [101, 102])
        self.assertEqual([s["catalog_vocal_id"] for s in resolved], [0, 0])
        self.assertEqual(before, hashlib.sha256(dbpath.read_bytes()).hexdigest())
        entry = store.entities()["song:1"]
        self.assertEqual(entry["provenance"][recordings.FIELD]["provider"], "hymn_service")
        self.assertNotIn("artists", entry["fields"])
        self.assertEqual(recordings.collect(context)[1], 2)
        value = entry["fields"][recordings.FIELD]
        value["identity"]["variant"] = "b"
        self.assertFalse(recordings.effective_ids(value, self.songs[0]))

    def test_real_mp3_trailer_repair_preserves_audio_bytes_and_source(self):
        source = self.root / "source.mp3"
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo",
                        "-t", "2", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", str(source)], check=True)
        valid = source.read_bytes()
        source.write_bytes(valid + b"\x00" * 11 + b"not_an_audio_frame" + b"\x00" * 13 + b"\xff")
        original = source.read_bytes()
        self.assertFalse(batch.audio_info(source, decode=True)["valid"])
        prepared = batch.prepare_audio(source, False)
        self.assertTrue(batch.audio_info(prepared, decode=True)["valid"])
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(prepared.read_bytes(), valid)
        # A truncated MPEG frame cannot be mistaken for disposable metadata.
        broken = self.root / "broken.mp3"
        broken.write_bytes(valid + b"\xff\xfb" + b"\x00" * 40)
        self.assertIsNone(batch.trim_non_audio_trailer(broken))


if __name__ == "__main__":
    unittest.main(verbosity=2)
