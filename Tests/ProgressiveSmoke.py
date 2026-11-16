"""Exercise early bytes, HTTP ranges and completion against the real local streaming server."""
import importlib.util
from pathlib import Path
import tempfile
import urllib.request
import urllib.error
import base64
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("hymnal_network", Path(__file__).resolve().parents[1]/"Scripts/hymnal_network.py")
network = importlib.util.module_from_spec(spec)
spec.loader.exec_module(network)
key=base64.b64encode(b"a"*32).decode()
for quote in ['"','']:
    record={"Answer":[{"name":"w247.net.","type":65,"data":f'1 . ech={quote}{key}{quote} ipv4hint={quote}104.21.12.175{quote}'}]}
    assert network.parse_record(record)==(key,["104.21.12.175"])
print("PASS: HTTPS DNS record parsing accepts both quoted and unquoted resolver formats")

with tempfile.TemporaryDirectory(prefix="HymnalMusic-deadline-test-") as temporary:
    options = []

    class Response:
        status_code = 200
        headers = {"content-length": "3"}

        def __enter__(self): return self
        def __exit__(self, *_): pass
        def iter_content(self, _): return iter([b"abc"])

    class Session:
        def __init__(self, **kwargs): options.append(kwargs["curl_options"])
        def __enter__(self): return self
        def __exit__(self, *_): pass
        def stream(self, *_args, **_kwargs): return Response()

    with patch.object(network, "record", return_value=(key, ["104.21.12.175"])), patch.object(network.requests, "Session", Session):
        root = Path(temporary)
        network.fetch("https://w247.net/test", root/"batch", root, 100, timeout=(8, 45), max_seconds=53)
        assert options[-1][network.CurlOpt.TIMEOUT_MS] == 53000
        network.fetch("https://w247.net/test", root/"player", root, 100)
        assert network.CurlOpt.TIMEOUT_MS not in options[-1]
        assert (root/"batch").read_bytes() == b"abc"
    print("PASS: batch transfers enforce a total request deadline; interactive streaming keeps its existing policy")

with tempfile.TemporaryDirectory(prefix="HymnalMusic-progressive-test-") as temporary:
    root=Path(temporary)
    source=root/"audio.partial"
    payload=bytes(range(256))*1024
    source.write_bytes(payload[:65536])
    stream=network.ProgressiveAudio(root/"state.json")
    try:
        stream.update(source,65536,len(payload),False)
        request=urllib.request.Request(stream.url,headers={"Range":"bytes=0-4095"})
        with urllib.request.urlopen(request,timeout=3) as response:
            assert response.status==206
            assert response.headers["Content-Range"]==f"bytes 0-4095/{len(payload)}"
            assert response.read()==payload[:4096]
        assert not stream.complete
        print("PASS: initial audio bytes can be read while the remote download is incomplete")
        with source.open("ab") as handle: handle.write(payload[65536:])
        final=root/"audio.mp3"; source.replace(final)
        stream.update(final,len(payload),len(payload),True)
        request=urllib.request.Request(stream.url,headers={"Range":"bytes=-256"})
        with urllib.request.urlopen(request,timeout=3) as response: assert response.read()==payload[-256:]
        with urllib.request.urlopen(stream.url,timeout=3) as response: assert response.read()==payload
        for suffix,expected in [("/unrelated",404),("",416)]:
            request=urllib.request.Request(stream.url+suffix,headers={"Range":"bytes=999999-"})
            try:
                urllib.request.urlopen(request,timeout=3)
                raise AssertionError("invalid request accepted")
            except urllib.error.HTTPError as error: assert error.code==expected
        print("PASS: seeking ranges, tail ranges and atomic completion preserve the original bytes")
        print("PASS: loopback serves only its private audio URL and rejects invalid ranges")
    finally:
        stream.close()
