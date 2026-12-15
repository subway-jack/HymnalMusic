"""Cross-album song retrieval and multi-label prediction using local data only."""
from collections import Counter
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import time

import numpy as np
import onnxruntime as ort
from scipy.stats import rankdata
from sklearn.feature_extraction.text import TfidfVectorizer
from sklearn.metrics import average_precision_score, ndcg_score
from tokenizers import Tokenizer

from hymnal_batch import DEFAULT_BOOKS, DEFAULT_LIBRARY, catalog, readonly

MODEL = "Xenova/bge-small-zh-v1.5"
REVISION = "75c43b069aac4d136ba6bc1122f995fedcfd2781"
CHECKSUMS = {
    "model_quantized.onnx": "15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc",
    "tokenizer.json": "48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26",
}


def simplify(texts):
    tool = shutil.which("uconv") or "/opt/homebrew/opt/icu4c/bin/uconv"
    data = "\n".join(" ".join(text.split()) for text in texts)
    converted = subprocess.run([tool, "-x", "Traditional-Simplified"], input=data, text=True,
                               check=True, capture_output=True).stdout.split("\n")
    assert len(converted) == len(texts)
    return converted


def encode(texts, folder):
    for name, expected in CHECKSUMS.items():
        if hashlib.sha256((folder / name).read_bytes()).hexdigest() != expected:
            raise ValueError("Model checksum mismatch: " + name)
    tokenizer = Tokenizer.from_file(str(folder / "tokenizer.json"))
    tokenizer.enable_truncation(max_length=256)
    tokenizer.enable_padding()
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    session = ort.InferenceSession(str(folder / "model_quantized.onnx"), options,
                                   providers=["CPUExecutionProvider"])
    # Bucket short title-only entries separately from lyric passages.
    order = sorted(range(len(texts)), key=lambda i: len(texts[i]))
    vectors = np.zeros((len(texts), 512), dtype=np.float32)
    for offset in range(0, len(texts), 24):
        indices = order[offset:offset + 24]
        batch = tokenizer.encode_batch([texts[i] for i in indices])
        inputs = {"input_ids": np.array([s.ids for s in batch], dtype=np.int64),
                  "token_type_ids": np.array([s.type_ids for s in batch], dtype=np.int64),
                  "attention_mask": np.array([s.attention_mask for s in batch], dtype=np.int64)}
        vectors[indices] = session.run(None, inputs)[0][:, 0, :]
    vectors /= np.maximum(np.linalg.norm(vectors, axis=1, keepdims=True), 1e-9)
    return vectors


def similarities(texts, vectors):
    sparse = TfidfVectorizer(analyzer="char", ngram_range=(2, 3), sublinear_tf=True,
                             dtype=np.float32).fit_transform(texts)
    lexical = (sparse @ sparse.T).toarray()
    semantic = vectors @ vectors.T
    # Reciprocal rank fusion with midranks for ties (especially zero lexical overlap).
    fused = sum(1 / (20 + rankdata(-x, axis=1)) for x in [semantic, lexical])
    return {"tfidf": lexical, "bge": semantic, "rrf": fused}


def evaluate(rows, texts, vectors):
    tags = sorted(set(tag for row in rows for tag in row["tags"]))
    labels = np.array([[int(t in row["tags"]) for t in tags] for row in rows])
    results = {k: [] for k in ["prior", "tfidf", "bge", "rrf"]}
    # Refit IDF on the training albums for each fold, excluding each query's
    # same-title and shared-recording candidates from retrieval and voting.
    for album in sorted({row["album"] for row in rows}):
        train = [i for i, x in enumerate(rows) if x["album"] != album]
        test = [i for i, x in enumerate(rows) if x["album"] == album]
        model = TfidfVectorizer(analyzer="char", ngram_range=(2, 3), sublinear_tf=True)
        candidates = model.fit_transform([texts[i] for i in train])
        lexical = (model.transform([texts[i] for i in test]) @ candidates.T).toarray()
        semantic = vectors[test] @ vectors[train].T
        for j, i in enumerate(test):
            valid = [k for k, a in enumerate(train)
                     if rows[a]["simple"] != rows[i]["simple"]
                     and not (rows[i]["vocal_id"] and rows[i]["vocal_id"] == rows[a]["vocal_id"])]
            available = labels[np.array(train)[valid]]
            shared = available @ labels[i]
            relevance = shared / np.maximum(1, available.sum(axis=1) + labels[i].sum() - shared)
            scores = {"tfidf": lexical[j, valid], "bge": semantic[j, valid]}
            scores["rrf"] = sum(1 / (20 + rankdata(-s)) for s in scores.values())
            prior = available.mean(axis=0)
            results["prior"].append((i, prior, None))
            for name, sim in scores.items():
                ndcg = ndcg_score([relevance], [sim], k=5)
                # Soft kNN over the top ten cross-album tracks with prior smoothing.
                ranks = rankdata(-sim)
                weights = np.where(ranks <= 10, 1 / np.sqrt(ranks), 0)
                prediction = (weights @ available + prior) / (weights.sum() + 1)
                results[name].append((i, prediction, ndcg))
    report = {}
    for name, values in results.items():
        predicted = np.array([v[1] for v in sorted(values)])
        top = np.argsort(-predicted, axis=1, kind="stable")[:, :3]
        hits = np.take_along_axis(labels, top, axis=1).sum(axis=1)
        report[name] = {
            "ndcg@5": round(float(np.mean([v[2] for v in values])), 5) if name != "prior" else None,
            "tag_precision@3": round(float(np.mean(hits / 3)), 5),
            "tag_macro_ap": round(float(average_precision_score(labels, predicted, average="macro")), 5),
        }
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, default=DEFAULT_LIBRARY)
    parser.add_argument("--model", type=Path, default=Path("models/hymnal-bge-small-zh"))
    parser.add_argument("--output", type=Path, default=Path("output/Benchmarks"))
    parser.add_argument("--neighbors", choices=["bge", "rrf", "tfidf"])
    args = parser.parse_args()
    start = time.monotonic()
    songs = catalog(args.library, DEFAULT_BOOKS)
    manifest = (args.library / "Metadata/manifest.json").read_bytes()
    data = json.loads(manifest)["entities"]
    with readonly(args.library / "db/offline.db") as conn:
        lyrics = dict(conn.execute("SELECT id,content FROM words WHERE length(trim(content))>0"))
    for row in songs:
        entry = data.get("song:" + str(row["id"]), {})
        fields = entry.get("fields", {})
        if (entry.get("provenance", {}).get("tags", {}).get("provider") == "lamb_official"
                and row.get("official_page") and fields.get("album_id") and fields.get("tags")):
            row["tags"], row["album"] = fields["tags"], fields["album_id"]
    titles = simplify([row["title"] for row in songs])
    texts = simplify([row["title"] + " " + lyrics.get(row["id"], "") for row in songs])
    for row, title in zip(songs, titles):
        row["simple"] = title
    labeled = [i for i, row in enumerate(songs) if row.get("tags")]
    rows = [songs[i] for i in labeled]
    if len(set(x["album"] for x in rows)) < 2:
        raise ValueError("At least two tagged albums are required")
    vectors = encode(texts, args.model)
    report = dict(schema_version=1, model=MODEL, revision=REVISION, checksums=CHECKSUMS,
                  manifest_sha256=hashlib.sha256(manifest).hexdigest(),
                  documents_sha256=hashlib.sha256(json.dumps(list(zip([r["id"] for r in songs], texts))).encode()).hexdigest(),
                  catalog=len(songs), tagged=len(rows), lyrics=sum(s["id"] in lyrics for s in songs),
                  labels=len(set(t for r in rows for t in r["tags"])),
                  folds=dict(Counter(r["album"] for r in rows)),
                  metrics=evaluate(rows, [texts[i] for i in labeled], vectors[labeled]),
                  seconds=round(time.monotonic() - start, 2))
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "recommendations.json").write_text(json.dumps(report, indent=2) + "\n")
    print(report["metrics"], report["seconds"], flush=True)
    if args.neighbors:
        scores = similarities(texts, vectors)[args.neighbors]
        edges = {}
        for i, row in enumerate(songs):
            seen = {row["simple"]}
            picks = []
            for j in np.argsort(-scores[i], kind="stable"):
                item = songs[j]
                if item["simple"] in seen or (row["vocal_id"] and item["vocal_id"] == row["vocal_id"]):
                    continue
                seen.add(item["simple"])
                picks.append(item["id"])
                if len(picks) == 12:
                    break
            edges[row["id"]] = picks
        identities = {s["id"]: [str(s["bookid"]), str(s["number"]), s["variant"], s["title"]] for s in songs}
        payload = dict(schema_version=1, model=MODEL, revision=REVISION, algorithm=args.neighbors,
                       input_sha256=report["documents_sha256"], identities=identities, edges=edges)
        (args.output / "neighbors.json").write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))


if __name__ == "__main__":
    main()
