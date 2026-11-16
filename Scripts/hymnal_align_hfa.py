"""Local Chinese/English singing alignment using HubertFA (Apache-2.0)."""
from __future__ import annotations
import argparse
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time

os.environ.setdefault("MPLBACKEND", "Agg")
import numpy as np
import onnxruntime as ort
from pypinyin import lazy_pinyin, Style


def dictionary(path):
    result = {}
    for line in path.read_text().splitlines():
        if "\t" in line:
            word, phones = line.split("\t", 1)
            result[word.lower()] = phones.strip().split()
    return result


def tokenize(text, model_folder, vocabulary):
    chinese = dictionary(model_folder / "ds-zh-pinyin-lite.txt")
    english = dictionary(model_folder / "ds_cmudict-07b.txt")
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    words, word_lines = [], []
    phones, mapping = ["SP"], [-1]
    for index, line in enumerate(lines):
        tokens = re.findall(r"[\u3400-\u9fff]|[A-Za-z]+(?:'[A-Za-z]+)?", line)
        syllables = iter(lazy_pinyin("".join(t for t in tokens if re.fullmatch(r"[\u3400-\u9fff]", t)), style=Style.NORMAL, v_to_u=False))
        if not tokens:
            raise ValueError("A lyric line contains no supported text")
        for token in tokens:
            if re.fullmatch(r"[\u3400-\u9fff]", token):
                pronunciation = next(syllables)
                sequence = chinese.get(pronunciation)
                language = "zh"
            else:
                sequence = english.get(token.lower())
                language = "en"
            if not sequence:
                raise ValueError(f"No pronunciation for {token}")
            sequence = [f"{language}/{phone}" for phone in sequence if phone != "SP"]
            if not sequence or any(phone not in vocabulary for phone in sequence):
                raise ValueError(f"Unsupported pronunciation for {token}")
            mapping.extend([len(words)]*len(sequence)+[-1])
            phones.extend(sequence+["SP"])
            words.append(token); word_lines.append(index)
    return lines, words, word_lines, phones, mapping


def align(audio, text, models, source, diagnostic=False):
    sys.path.insert(0, str(source))
    from onnx_infer import InferenceOnnx
    began = time.perf_counter()
    model = InferenceOnnx(models / "model.onnx")
    model.load_config(); model.init_decoder()
    lines, words, word_lines, phones, mapping = tokenize(text, models, model.vocab["vocab"])
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4; options.inter_op_num_threads = 1
    session = ort.InferenceSession(str(models / "model.onnx"), sess_options=options, providers=["CPUExecutionProvider"])
    load_seconds = time.perf_counter()-began
    sample_rate = model.mel_cfg["sample_rate"]; hop = model.mel_cfg["hop_size"]
    raw = subprocess.check_output(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-nostdin", "-i", str(audio), "-f", "f32le", "-ac", "1", "-ar", str(sample_rate), "-"])
    wave = np.frombuffer(raw, dtype=np.float32).copy()
    duration = len(wave)/sample_rate; frames = int((len(wave)+0.5)/hop)
    outputs = [item.name for item in session.get_outputs()]
    chunks = {name: [] for name in outputs}
    inference_start = time.perf_counter()
    # Acoustic logits are independent of the lyrics. Context windows bound memory
    # while the final decoder still aligns the complete, ordered lyric sequence.
    for first in range(0, frames, 2000):
        last = min(first+2000, frames)
        context_first = max(0, first-200); context_last = min(frames, last+200)
        waveform = wave[context_first*hop:len(wave) if context_last == frames else context_last*hop]
        result = session.run(outputs, {"waveform": waveform[None, :]})
        offset = first-context_first
        for name, value in zip(outputs, result):
            if value.shape[-1] < offset+last-first:
                raise ValueError("Acoustic frame count mismatch")
            chunks[name].append(value[..., offset:offset+last-first])
        print(json.dumps({"stage": "acoustic", "frames": last, "total": frames}), flush=True)
    logits = {name: np.concatenate(values, axis=-1) for name, values in chunks.items()}
    aligned, _ = model.fa_decoder.decode(logits["ph_frame_logits"], logits["ph_edge_logits"], duration, phones, words, mapping)
    aligned = list(aligned)
    if [word.text for word in aligned] != words:
        raise ValueError("Alignment dropped lyric words")
    segments = []
    for index, line in enumerate(lines):
        selected = [word for word, number in zip(aligned, word_lines) if number == index]
        segments.append({"text": line, "start": float(selected[0].start), "end": float(selected[-1].end)})
    problems = []
    for index, item in enumerate(segments):
        start, end = item["start"], item["end"]
        if not (math.isfinite(start) and math.isfinite(end) and 0 <= start < end <= duration+0.15) or end-start < 0.3:
            problems.append(f"invalid or collapsed line {index+1}")
        if index and start < segments[index-1]["start"]:
            problems.append(f"non-monotonic line {index+1}")
    if duration > 60 and segments[-1]["end"] < duration*0.75:
        problems.append("insufficient final vocal coverage")
    confidence = float(np.exp(np.mean(np.log(model.fa_decoder.frame_confidence+1e-6))/3))
    if confidence < 0.6:
        problems.append("low acoustic confidence")
    payload = {"schema": 3, "method": "hubertfa", "review": "pending", "segments": segments, "confidence": confidence,
               "duration": duration, "load_seconds": load_seconds, "inference_seconds": time.perf_counter()-inference_start,
               "validation_problems": problems}
    if problems and not diagnostic:
        raise ValueError("; ".join(problems))
    return payload


def main():
    parser = argparse.ArgumentParser()
    for key in ("audio", "text", "models", "source", "output"):
        parser.add_argument("--"+key, type=Path, required=True)
    parser.add_argument("--diagnostic", action="store_true")
    args = parser.parse_args()
    payload = align(args.audio, args.text.read_text().strip(), args.models, args.source, args.diagnostic)
    temporary = args.output.with_suffix(".partial.json")
    temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2))
    temporary.replace(args.output)
    print(json.dumps({key: payload[key] for key in ("confidence", "load_seconds", "inference_seconds", "validation_problems")}))


if __name__ == "__main__":
    main()
