"""Local lyric alignment. All audio remains on this Mac."""
from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import sys


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--audio", required=True)
    parser.add_argument("--text", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--models", required=True)
    args = parser.parse_args()
    script_root = Path(__file__).resolve().parent
    vendor = script_root / "stable-ts"
    if not vendor.exists():
        vendor = script_root.parent / "third_party" / "stable-ts"
    sys.path.insert(0, str(vendor))

    import torch
    import whisper
    import stable_whisper

    torch.set_num_threads(4)
    # FFmpeg decodes/downmixes/resamples once. This path never needs torchaudio.
    audio = whisper.load_audio(args.audio)
    duration = len(audio) / 16000
    text = Path(args.text).read_text(encoding="utf-8").strip()
    model = stable_whisper.load_model("base", device="cpu", download_root=args.models)
    if text:
        result = model.align(
            audio, text, language="zh", original_split=True,
            token_step=200, verbose=None, regroup=False,
            suppress_silence=False, nonspeech_skip=None,
            failure_threshold=0.3,
        )
        method = "aligned"
    else:
        result = model.transcribe(
            audio, language="zh", fp16=False, verbose=None,
            condition_on_previous_text=False,
            initial_prompt="以下是简体中文诗歌歌词。",
        )
        method = "recognized"
    if result is None:
        raise RuntimeError("No reliable alignment was produced")
    segments = []
    for segment in result.segments:
        start, end = float(segment.start), float(segment.end)
        value = segment.text.strip()
        if value and math.isfinite(start) and math.isfinite(end) and 0 <= start < end <= duration + 0.5 and end-start >= 0.3:
            segments.append({"start": start, "end": end, "text": value})
    if len(segments) < 2:
        raise RuntimeError("Too few aligned lyrics")
    if text:
        expected = len([line for line in text.splitlines() if line.strip()])
        if len(segments) < expected * 0.85:
            raise RuntimeError("Alignment coverage too low; preserve the original lyrics")
        if duration > 60 and segments[-1]["end"] < duration * 0.75:
            raise RuntimeError("Alignment does not cover the end of the song")
    else:
        probabilities = [float(word.probability) for segment in result.segments for word in segment.words if word.probability is not None]
        if not probabilities or sum(probabilities)/len(probabilities) < 0.65:
            raise RuntimeError("Transcription confidence too low; do not replace the displayed lyrics")
    payload = {"schema": 2, "method": method, "review": "pending", "segments": segments}
    output = Path(args.output)
    temporary = output.with_suffix(".partial.json")
    temporary.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    os.replace(temporary, output)
    print(json.dumps({"method": method, "segments": len(segments), "duration": duration}))


if __name__ == "__main__":
    main()
