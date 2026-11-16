"""Import existing resources for the three selected books; original databases stay read-only."""
from pathlib import Path
import json
import sqlite3
import subprocess
import shutil

source = Path.home() / "Library/Containers/cz.hymn/Data/Documents"
target = Path.home() / "Library/Application Support/HymnalMusic/LibraryData"
selected = ["赞美之泉", "灵栖清泉", "小羊诗歌"]
(target / "db").mkdir(parents=True, exist_ok=True)

for name in ["booksV5.db", "offline.db", "personal.db"]:
    with sqlite3.connect("file:" + str(source / "db" / name) + "?mode=ro", uri=True) as original:
        temporary = target / "db" / (name + ".import")
        with sqlite3.connect(temporary) as destination:
            original.backup(destination)
        temporary.replace(target / "db" / name)

database = sqlite3.connect("file:" + str(source / "db/booksV5.db") + "?mode=ro", uri=True)
audio_ids = set()
for book in selected:
    for vocal, backing in database.execute("SELECT i.gid,i.bid FROM Image i JOIN Book b ON i.bookid=b.id WHERE b.name=?", (book,)):
        audio_ids.update(value for value in [vocal, backing] if value and value > 0)

files = []
for book in selected:
    directory = source / "诗歌本" / book
    if directory.exists():
        files.extend(path for path in directory.rglob("*") if path.is_file() and not path.name.startswith("."))
for path in (source / "诗歌本/music").rglob("*"):
    if path.is_file() and path.stem.lstrip("u").isdigit() and int(path.stem.lstrip("u")) in audio_ids:
        files.append(path)

copied = 0
for path in files:
    destination = target / path.relative_to(source)
    destination.parent.mkdir(parents=True, exist_ok=True)
    if path.suffix.lower() == '.mp3' and destination.with_suffix('.m4a').exists():
        continue  # Keep this client's validated compressed copy on subsequent imports.
    if destination.exists() and destination.stat().st_size == path.stat().st_size:
        continue
    temporary = destination.with_name(destination.name + ".import")
    result = subprocess.run(["/bin/cp", "-c", str(path), str(temporary)], capture_output=True)
    if result.returncode:
        shutil.copyfile(path, temporary)
    temporary.replace(destination)
    copied += 1
report = {"selected_books": selected, "resource_files": len(files), "newly_copied": copied, "logical_bytes": sum(path.stat().st_size for path in files), "target": str(target)}
(target / "import-report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
print(json.dumps(report, ensure_ascii=False))
