"""Optimize only this client's imported copies. The original application's files stay untouched."""
from pathlib import Path
import hashlib
import json
import os
import subprocess
import time

ROOT = Path.home() / 'Library/Application Support/HymnalMusic/LibraryData'
ORIGINAL = Path.home() / 'Library/Containers/cz.hymn/Data/Documents'
FFMPEG = '/opt/homebrew/bin/ffmpeg'
FFPROBE = '/opt/homebrew/bin/ffprobe'


def probe(path):
    return json.loads(subprocess.check_output([FFPROBE, '-v', 'error', '-show_entries', 'format=duration,bit_rate,size', '-of', 'json', str(path)]))['format']


def run():
    results = []
    encoded = {}
    start = time.monotonic()
    for source in sorted((ROOT / '诗歌本/music').rglob('*.mp3')):
        reference = ORIGINAL / source.relative_to(ROOT)
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        # A recoverable exact original must exist before replacing our imported copy.
        if not reference.is_file() or hashlib.sha256(reference.read_bytes()).hexdigest() != digest:
            results.append(dict(file=str(source.relative_to(ROOT)), status='skipped-no-identical-original'))
            continue
        before = probe(source)
        if int(before.get('bit_rate', 0)) <= 140_000:
            results.append(dict(file=str(source.relative_to(ROOT)), status='kept-low-bitrate', bytes=source.stat().st_size))
            continue
        target = source.with_suffix('.m4a')
        temporary = target.with_name(target.stem + '.working.m4a')
        try:
            if digest in encoded:
                os.link(encoded[digest], temporary)
            else:
                subprocess.run([FFMPEG, '-v', 'error', '-nostdin', '-y', '-i', str(source), '-map', '0:a:0', '-c:a', 'aac_at', '-b:a', '128k', '-movflags', '+faststart', str(temporary)], check=True)
            after = probe(temporary)
            if abs(float(after['duration']) - float(before['duration'])) >= .15:
                raise ValueError('duration mismatch')
            subprocess.run([FFMPEG, '-v', 'error', '-nostdin', '-i', str(temporary), '-f', 'null', '-'], check=True)
            if temporary.stat().st_size >= source.stat().st_size:
                raise ValueError('file did not become smaller')
            # Recheck that the source did not change during encoding.
            if hashlib.sha256(source.read_bytes()).hexdigest() != digest:
                raise ValueError('source changed')
            temporary.replace(target)
            row = dict(file=str(source.relative_to(ROOT)), status='compressed', source_sha256=digest, before_bytes=source.stat().st_size, after_bytes=target.stat().st_size, before_seconds=float(before['duration']), after_seconds=float(after['duration']), original=str(reference), shared_encoded_copy=digest in encoded)
            source.unlink()
            encoded[digest] = target
            results.append(row)
            print(json.dumps(row, ensure_ascii=False), flush=True)
        except Exception as error:
            temporary.unlink(missing_ok=True)
            results.append(dict(file=str(source.relative_to(ROOT)), status='kept-error', error=str(error)))
    report = dict(results=results, seconds=round(time.monotonic()-start, 2), saved_logical_bytes=sum(r.get('before_bytes', 0)-r.get('after_bytes', 0) for r in results))
    (ROOT / 'compression-report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2))
    print(json.dumps({k:v for k,v in report.items() if k != 'results'}, ensure_ascii=False))


if __name__ == '__main__':
    run()
