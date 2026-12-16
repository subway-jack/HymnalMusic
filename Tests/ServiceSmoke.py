"""Recording identity, transfer validation, fallback and queue integration checks."""
from datetime import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts"))
import hymnal_service as service
import hymnal_network as network
import hymnal_batch as batch
import hymnal_metadata as metadata


class Response:
    def __init__(self, body=b"ID3" + b"x" * 2045, status=200, content_type="audio/mpeg", length=None):
        self.body, self.status_code = body, status
        self.headers = {"content-type": content_type, "content-length": str(len(body) if length is None else length)}

    def __enter__(self): return self
    def __exit__(self, *_): pass
    def iter_content(self, _): return iter([self.body])


class ServiceSmoke(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="HymnalMusic-service-test-")
        self.root = Path(self.temporary.name)
        self.calls, self.options = [], []
        self.responses = [Response()]
        owner = self

        class Session:
            def __init__(self, **options): owner.options.append(options)
            def __enter__(self): return self
            def __exit__(self, *_): pass
            def stream(self, method, url, **options):
                owner.calls.append((url, options))
                return owner.responses.pop(0)

        self.mock = patch("curl_cffi.requests.Session", Session)
        self.mock.start()
        self.routes = patch.object(service, "discover", return_value=[])
        self.routes.start()

    def tearDown(self):
        self.routes.stop()
        self.mock.stop()
        self.temporary.cleanup()

    def fetch(self, **options):
        return network.fetch(service.canonical_url(12696), self.root / "audio", self.root, 1_000_000, **options)

    def test_canonical_identity_is_not_a_title(self):
        self.assertEqual(service.recording_id(service.canonical_url(12696)), 12696)
        for value in [0, -1, True, 2**31, "12696"]:
            with self.assertRaises(ValueError): service.canonical_url(value)
        self.assertNotEqual(service.canonical_url(12696), service.canonical_url(12697))

    def test_original_score_uses_song_id_and_shared_verified_transfer(self):
        url = service.image_url(29711)
        self.assertEqual(service.resource_id(url), 29711)
        self.assertNotEqual(url, service.canonical_url(29711))
        with self.assertRaises(ValueError): service.recording_id(url)
        for suffix in ["&id=2", "&timestamp=1&code=old", "#fragment"]:
            with self.assertRaises(ValueError): network.allowed(url + suffix)
        # The service labels some PNG bytes as image/jpeg: inspect the bytes.
        self.responses = [Response(b"\x89PNG\r\n\x1a\n" + b"x" * 2040, content_type="image/jpeg")]
        result = network.fetch(url, self.root / "score", self.root, 1_000_000)
        self.assertEqual(result["url"], url)
        self.assertEqual(result["image_id"], 29711)
        self.assertTrue(result["verified_tls"])
        self.assertIn("/download/image?id=29711&timestamp=", self.calls[0][0])

    def test_invalid_or_truncated_score_is_not_cached(self):
        for response in [Response(b"<html>error</html>", content_type="image/jpeg"),
                         Response(b"\x89PNG\r\n\x1a\n" + b"x" * 2040, content_type="image/jpeg", length=4096)]:
            self.responses = [response]
            with self.assertRaises(ValueError):
                network.fetch(service.image_url(29711), self.root / "score", self.root, 1_000_000)
            self.assertFalse((self.root / "score").exists())
            self.assertFalse((self.root / "score.partial").exists())

    def test_canonical_rejects_expired_or_untrusted_urls(self):
        for suffix in ["&timestamp=1&code=old", "&id=2", "#fragment", "&redirect=https://other.example"]:
            with self.assertRaises(ValueError): service.recording_id(service.canonical_url(12696) + suffix)
        for url in ["http://22.400400.icu:9003/api/download/music?id=1", "https://22.400400.icu:9003/api/download/music?id=0", "https://user@22.400400.icu:9003/api/download/music?id=1", "https://127.0.0.1/api/download/music?id=1"]:
            with self.assertRaises(ValueError): network.allowed(url)

    def test_web_protocol_fresh_parameters(self):
        now = 1_798_000_000
        stamp = now - int(datetime(2010, 1, 1).timestamp())
        code = hashlib.md5(f"{stamp}12696".encode()).hexdigest()[12:16]
        self.assertTrue(service.signed_url(service.CANONICAL_BASE, 12696, now).endswith(f"timestamp={stamp}&code={code}"))
        self.assertEqual(service.client_headers(now)["timestamp"], str(now * 1000))
        self.assertNotEqual(service.signed_url(service.CANONICAL_BASE, 12696, now), service.signed_url(service.CANONICAL_BASE, 12696, now + 1))

    def test_verified_stream_keeps_canonical_identity(self):
        updates = []
        result = self.fetch(progress=lambda p, size, total, complete: updates.append((size, complete)), max_seconds=12)
        self.assertTrue(result["verified_tls"])
        self.assertEqual(result["recording_id"], 12696)
        self.assertEqual(result["url"], service.canonical_url(12696))
        self.assertTrue(self.calls[0][0].startswith(service.DOWNLOAD_BASE + "/download/music?"))
        self.assertEqual(result["origin"], service.DOWNLOAD_BASE)
        self.assertNotIn("timestamp", result["url"])
        self.assertIn("timestamp=", self.calls[0][0])
        self.assertTrue(all(row["verify"] for row in self.options))
        self.assertEqual(updates[0], (0, False))
        self.assertEqual(updates[-1], (2048, True))
        self.assertEqual((self.root / "audio").read_bytes(), b"ID3" + b"x" * 2045)

    def test_budget_abort_does_not_try_another_route(self):
        def budget(*_): raise batch.Deferred("audio_budget")
        with self.assertRaises(batch.Deferred): self.fetch(progress=budget)
        self.assertEqual(len(self.calls), 1)
        self.assertFalse((self.root / "audio").exists())
        self.assertFalse((self.root / "audio.partial").exists())

    def test_html_and_json_never_publish_as_audio(self):
        for response in [Response(b"<html>error</html>", content_type="text/html"), Response(b'{"code":0}' * 150), Response(status=404)]:
            self.responses = [response]
            with self.assertRaises(ValueError): self.fetch()
            self.assertFalse((self.root / "audio").exists())

    def test_truncated_audio_cannot_complete(self):
        self.responses = [Response(length=4096)]
        with self.assertRaises(ValueError): self.fetch()
        self.assertFalse((self.root / "audio").exists())
        self.assertFalse((self.root / "audio.partial").exists())

    def test_stream_resumes_on_a_validated_range(self):
        payload = self.responses[0].body
        start = Response(payload[:1024], length=len(payload))
        start.headers["etag"] = '"v1"'
        tail = Response(payload[1024:], status=206)
        tail.headers.update({"etag": '"v1"', "content-range": "bytes 1024-2047/2048"})
        self.responses = [start, tail]
        retries, sizes = [], []
        with patch.object(service.time, "sleep"):
            self.fetch(progress=lambda p, n, *_: sizes.append(n), on_retry=retries.append)
        self.assertEqual(retries, [1])
        self.assertEqual(sizes, [0, 1024, 2048, 2048])
        self.assertEqual(self.calls[1][1]["headers"]["Range"], "bytes=1024-")
        self.assertEqual(self.calls[1][1]["headers"]["If-Range"], '"v1"')
        self.assertTrue(self.calls[1][0].startswith(service.DOWNLOAD_BASE + "/"))
        self.assertEqual((self.root / "audio").read_bytes(), payload)

    def test_stream_replay_checks_every_prefix_byte_and_limits_retries(self):
        payload = self.responses[0].body
        start = Response(payload[:1024], length=len(payload))
        self.responses = [start, Response(payload)]
        retries = []
        with patch.object(service.time, "sleep"):
            result = self.fetch(progress=lambda *_: None, on_retry=retries.append)
            self.assertEqual((self.root / "audio").read_bytes(), payload)
            self.assertNotIn("Range", self.calls[1][1]["headers"])
            self.assertEqual(result["origin"], service.BACKUP_BASE)
            self.assertTrue(self.calls[1][0].startswith(service.BACKUP_BASE + "/download/music?id=12696&"))
            (self.root / "audio").unlink()
            self.responses = [start, Response(payload[:1023] + b"Z" + payload[1024:])]
            with self.assertRaisesRegex(ValueError, "prefix changed"):
                self.fetch(progress=lambda *_: None, on_retry=retries.append)
            retries.clear()
            self.responses = [start, start, start]
            with self.assertRaises(ConnectionError):
                self.fetch(progress=lambda *_: None, on_retry=retries.append)
        self.assertEqual(retries, [1, 2])
        self.assertFalse((self.root / "audio").exists())
        self.assertFalse((self.root / "audio.partial").exists())

    def test_stream_rejects_wrong_offset_or_changed_recording(self):
        start = Response(length=4096)
        start.headers["etag"] = '"v1"'
        for etag, interval in [('"v2"', "bytes 2048-4095/4096"), ('"v1"', "bytes 1024-3071/4096")]:
            tail = Response(status=206)
            tail.headers.update({"etag": etag, "content-range": interval})
            self.responses = [start, tail]
            with patch.object(service.time, "sleep"), self.assertRaises(ValueError):
                self.fetch(progress=lambda *_: None, on_retry=lambda _: None)
            self.assertFalse((self.root / "audio").exists())

    def test_backup_route_works_without_catalog_and_preserves_recording_id(self):
        self.responses = [Response(status=503), Response()]
        with patch.object(service, "discover") as discover:
            result = self.fetch()
            discover.assert_not_called()
        self.assertEqual(result["origin"], service.BACKUP_BASE)
        self.assertEqual(result["url"], service.canonical_url(12696))
        self.assertTrue(all("id=12696&" in row[0] for row in self.calls))

    def test_next_song_uses_recent_success_without_polling_or_affecting_scores(self):
        image = Response(b"\x89PNG\r\n\x1a\n" + b"x" * 2040, content_type="image/png")
        self.responses = [Response(status=503), Response(), Response(), image, Response()]
        with patch.object(service, "discover") as discover:
            with patch.object(service.time, "time", return_value=1_800_000_000):
                self.fetch()
            with patch.object(service.time, "time", return_value=1_800_000_060):
                next_song = network.fetch(service.canonical_url(51691), self.root / "next", self.root, 1_000_000)
                score = network.fetch(service.image_url(29711), self.root / "score", self.root, 1_000_000)
            with patch.object(service.time, "time", return_value=1_800_000_901):
                expired = self.fetch()
            discover.assert_not_called()
        self.assertEqual(next_song["origin"], service.BACKUP_BASE)
        self.assertIn("/download/music?id=51691&", self.calls[2][0])
        self.assertEqual(score["origin"], service.DOWNLOAD_BASE)
        self.assertEqual(expired["origin"], service.DOWNLOAD_BASE)
        self.assertEqual(len(self.calls), 5)

    def test_interrupted_stream_refreshes_routes_and_remembers_verified_recovery(self):
        replacement = "https://31.40012122.xyz:9000/api"
        payload = self.responses[0].body
        self.responses = [Response(payload[:1024], length=len(payload)), Response(status=503),
                          Response(payload), Response()]
        retries = []
        with patch.object(service, "discover", return_value=[service.DOWNLOAD_BASE, replacement]) as discover, \
                patch.object(service.time, "sleep"):
            result = self.fetch(progress=lambda *_: None, on_retry=retries.append)
            self.assertEqual(result["origin"], replacement)
            self.assertEqual((self.root / "audio").read_bytes(), payload)
            self.assertEqual(self.fetch()["origin"], replacement)
            discover.assert_called_once()
            self.assertTrue(discover.call_args.kwargs["refresh"])
        self.assertEqual(retries, [1, 2])
        self.assertEqual(len(self.calls), 4)

    def test_bad_route_hints_and_cache_write_errors_do_not_block_playback(self):
        path = self.root / "hymn-route-music.json"
        service.write_json(path, dict(saved=service.time.time(), source=service.HOSTS_URL,
                                      origin="https://other.example/api"))
        self.responses = [Response(status=503), Response()]
        with patch.object(service, "write_json", side_effect=OSError("read only")):
            result = self.fetch()
        self.assertTrue(self.calls[0][0].startswith(service.DOWNLOAD_BASE + "/"))
        self.assertEqual(result["origin"], service.BACKUP_BASE)
        self.assertEqual((self.root / "audio").read_bytes(), Response().body)

    def test_failed_recovery_does_not_promote_or_repeatedly_refresh_routes(self):
        alternatives = [f"https://{n}.40012122.xyz:9000/api" for n in (31, 31, 32, 33)]
        self.responses = [Response(status=503)] * 4
        with patch.object(service, "discover", return_value=alternatives) as discover:
            with self.assertRaisesRegex(ValueError, "routes unavailable"):
                self.fetch()
            discover.assert_called_once()
        self.assertEqual(len(self.calls), 4)
        self.assertEqual(len({url.split("/download/")[0] for url, _ in self.calls}), 4)
        self.assertFalse((self.root / "hymn-route-music.json").exists())

    def test_failed_static_routes_refresh_even_a_recent_catalog(self):
        self.routes.stop()
        service.write_json(self.root / "hymn-hosts.json", dict(
            saved=service.time.time(), source=service.HOSTS_URL,
            downloadHosts=[{"url": service.DOWNLOAD_BASE, "type": 1}]))
        replacement = "https://31.40012122.xyz:9000/api"
        hosts = [{"url": route, "type": 1} for route in
                 (service.DOWNLOAD_BASE, service.BACKUP_BASE, replacement)]
        catalog = Response(json.dumps(dict(code=200, result=dict(downloadHosts=hosts))).encode())
        self.responses = [Response(status=503), Response(status=503), catalog, Response()]
        result = self.fetch()
        self.assertEqual(result["origin"], replacement)
        self.assertEqual(len(self.calls), 4)
        self.assertEqual(self.calls[2][0], service.HOSTS_URL)
        self.assertIn("/download/music?id=12696&", self.calls[3][0])
        self.assertTrue(all(row["verify"] for row in self.options))

    def test_mislabeled_error_does_not_start_the_player(self):
        self.responses = [Response(b"<html>offline</html>" * 100), Response()]
        updates = []
        with patch.object(service, "discover", return_value=[service.BACKUP_BASE]):
            result = self.fetch(progress=lambda _, n, total, done: updates.append((n, total, done)),
                                on_retry=lambda _: None)
        self.assertEqual(result["origin"], service.BACKUP_BASE)
        self.assertEqual(updates, [(0, 2048, False), (2048, 2048, False), (2048, 2048, True)])

    def test_mislabeled_aac_uses_mp4_stream_even_with_split_header(self):
        payload = bytes.fromhex("00000018667479706d7034320000000069736f6d6d703432") + bytes(2048)
        response = Response(payload, content_type="audio/mpeg")
        response.iter_content = lambda _: iter([payload[:5], payload[5:]])
        self.responses = [response]
        stream = network.ProgressiveAudio(self.root / "state.json")
        try:
            self.fetch(progress=stream.update, rename_lock=stream.condition, on_retry=stream.retry)
            self.assertTrue(stream.url.endswith("/audio.m4a"))
            self.assertEqual(stream.content_type, "audio/mp4")
            self.assertEqual((self.root / "audio").read_bytes(), payload)
        finally:
            stream.close()
        self.assertIsNone(service.audio_extension(b"xxxxftypmp42"))
        self.assertIsNone(service.audio_extension(payload[:8] + b"heic"))

    def test_control_routes_reject_http_and_unrelated_hosts(self):
        self.assertTrue(service.allowed_base(service.DOWNLOAD_BASE))
        for host in ["http://11.40012122.xyz:9000/api", "https://127.0.0.1:9000/api",
                     "https://11.40012122.xyz.evil.example:9000/api", "https://31.40012122.xyz:9000/other",
                     "https://31.40012122.xyz:9000/api?token=x", "https://11.hxoihyia.xyz:9013/api"]:
            self.assertFalse(service.allowed_base(host))

    def test_discovery_replaces_old_cache_and_filters_by_media_type(self):
        self.routes.stop()
        service.write_json(self.root / "hymn-hosts.json", dict(
            saved=service.time.time(), hosts=["https://11.hxoihyia.xyz:9013/api"],
            source=service.CONTROL_BASE + "/hosts?ver=3"))
        rows = [{"url": service.DOWNLOAD_BASE, "type": 1}, {"url": service.BACKUP_BASE, "type": 2},
                {"url": "https://other.example/api", "type": 3}]
        self.responses = [Response(json.dumps(dict(code=200, result=dict(downloadHosts=rows))).encode())]
        self.assertEqual(service.discover(self.root), [service.DOWNLOAD_BASE])
        self.assertEqual(service.discover(self.root, kind="image"), [service.BACKUP_BASE])
        self.assertEqual([url for url, _ in self.calls], [service.HOSTS_URL])

    def test_batch_maps_exact_ids_and_missing_backing(self):
        songs = [dict(id=1, book="赞美之泉", title="同名", vocal_id=12696, backing_id=0),
                 dict(id=2, book="灵栖清泉", title="同名", vocal_id=51691, backing_id=51692),
                 dict(id=3, book="灵栖清泉", title="无录音", vocal_id=0, backing_id=0)]
        resources, problems = batch.resolve(songs, None, None, 1)
        self.assertFalse(problems)
        self.assertEqual(len(resources), 3)
        self.assertNotIn("backing", resources[0])
        self.assertEqual(resources[0]["vocal"], service.canonical_url(12696))
        self.assertEqual(resources[1]["backing"], service.canonical_url(51692))
        self.assertEqual(songs[2]["source_status"], "score_only")
        self.assertEqual(resources[2]["score"], service.image_url(3))
        self.assertNotIn("vocal", resources[2])
        self.assertEqual(resources[0]["song_ids"], [1])
        self.assertEqual(resources[1]["song_ids"], [2])

    def test_lamb_metadata_collector_ignores_other_audio_provider(self):
        def unrelated(_): raise AssertionError("Lamb collector crossed into another provider")
        issues, reused = metadata.collect_lamb(dict(store=None, songs=[dict(id=1)],
            resources=[dict(page="https://12180.net/", song_ids=[1])], fetch_html=unrelated))
        self.assertEqual((issues, reused), ([], 0))

    def test_packaged_bridge_does_not_modify_signed_resource_directory(self):
        for name in ("hymnal_network.py", "hymnal_service.py"):
            shutil.copyfile(ROOT / "Scripts" / name, self.root / name)
        environment = dict(os.environ)
        environment.pop("PYTHONDONTWRITEBYTECODE", None)
        subprocess.run([sys.executable, str(self.root / "hymnal_network.py"), "--help"], env=environment,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=15)
        self.assertFalse((self.root / "__pycache__").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
