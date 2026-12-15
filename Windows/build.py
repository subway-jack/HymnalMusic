"""Cross-build the Windows x64 setup on macOS with Mono, ImageMagick and NSIS."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SDK = "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.3405.78/microsoft.web.webview2.1.0.3405.78.nupkg"
BOOTSTRAP = ("https://msedge.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/"
             "6bc1cc9e-830a-4e02-b84e-12837808139d/MicrosoftEdgeWebview2Setup.exe")


def download(url, file, checksum):
    subprocess.run(["curl", "-fsSL", "--retry", "2", "--max-time", "120", url, "-o", file], check=True)
    if sha256(file.read_bytes()).hexdigest() != checksum:
        raise ValueError(f"Invalid checksum for {file.name}")


def web_files(export, web):
    web.mkdir()
    library = export / "Web/library.js"
    report = json.loads((export / "coverage.json").read_text())
    if sha256(library.read_bytes()).hexdigest() != report["catalog_sha256"]:
        raise ValueError("Rebuild catalog with Mobile/prepare.py")
    shutil.copyfile(library, web / "library.js")
    (web / "covers").mkdir()
    for cover in (export / "Web/covers").iterdir():
        if re.fullmatch(r"[a-f0-9]{64}\.(png|jpe?g)", cover.name) and not cover.is_symlink():
            if sha256(cover.read_bytes()).hexdigest() != cover.stem:
                raise ValueError(f"Invalid cover {cover.name}")
            shutil.copyfile(cover, web / "covers" / cover.name)
    for source in (ROOT / "Mobile/Web/music.css", ROOT / "Mobile/Web/music.js", HERE / "player.js", HERE / "desktop.css"):
        shutil.copyfile(source, web / source.name)
    html = (ROOT / "Mobile/Web/index.html").read_text(encoding="utf-8")
    html = html.replace("default-src 'none';", "default-src 'none'; media-src https://recordings.example https://w247.net;")
    html = html.replace('<script defer src="music.js">', '<link rel="stylesheet" href="desktop.css">\n'
                        '  <script defer src="player.js"></script>\n  <script defer src="music.js">')
    (web / "index.html").write_text(html, encoding="utf-8")


def build(stage, export, destination):
    app = stage / "App"
    app.mkdir()
    web_files(export, app / "Web")
    package = stage / "WebView2.zip"
    updater = stage / "WinSparkle.zip"
    download("https://github.com/vslavik/winsparkle/releases/download/v0.9.4/WinSparkle-0.9.4.zip", updater,
             "6037df37fc263bd1650a1c4949681a9d40ffe991d01f35892a406cb5d103c976")
    with ZipFile(updater) as archive:
        (app / "WinSparkle.dll").write_bytes(archive.read("WinSparkle-0.9.4/x64/Release/WinSparkle.dll"))
        for name in ("COPYING", "COPYING.expat"):
            (app / ("WinSparkle-" + name + ".txt")).write_bytes(archive.read("WinSparkle-0.9.4/" + name))
    download(SDK, package, "d035807b2aaba871e8c014759626f566e96934e6ce6f0587056ee81d5228c373")
    download(BOOTSTRAP, stage / "MicrosoftEdgeWebview2Setup.exe",
             "aa0d34bc63ae42c4f6164c2ee6ecfdf573004a2d073234ef23394a8d8ada2577")
    dlls = ["Microsoft.Web.WebView2.Core.dll", "Microsoft.Web.WebView2.WinForms.dll"]
    with ZipFile(package) as archive:
        for name in dlls:
            (app / name).write_bytes(archive.read("lib/net462/" + name))
        (app / "WebView2Loader.dll").write_bytes(archive.read("runtimes/win-x64/native/WebView2Loader.dll"))
        for name in ("LICENSE.txt", "NOTICE.txt"):
            (app / ("WebView2-" + name)).write_bytes(archive.read(name))
    subprocess.run(["magick", ROOT / "Assets/Brand/AppIcon.png", "-define",
                    "icon:auto-resize=256,128,64,48,32,16", "music.ico"], cwd=stage, check=True)
    subprocess.run(["mcs", "-sdk:4.8", "-target:winexe", "-platform:x64", "-optimize+", "-win32icon:music.ico",
                    "-out:App/HymnalMusic.exe", "-r:System.Windows.Forms", "-r:System.Drawing", "-r:System.Net.Http",
                    "-r:System.Web.Extensions", *["-r:App/" + name for name in dlls],
                    f"-resource:{ROOT / 'Config/updates-public-key.txt'},updates.key",
                    HERE / "Program.cs", HERE / "Media.cs", HERE / "Updates.cs"],
                   cwd=stage, check=True)
    # Never recursively delete a destination that may contain user files.
    with (stage / "remove-files.nsh").open("w", encoding="utf-8") as script:
        for file in sorted(app.rglob("*"), reverse=True):
            action = "RMDir" if file.is_dir() else "Delete"
            path = str(file.relative_to(app)).replace("/", "\\")
            print(f'{action} "$INSTDIR\\{path}"', file=script)
    shutil.copyfile(HERE / "Setup.nsi", stage / "Setup.nsi")
    subprocess.run(["makensis", "-V2", "Setup.nsi"], cwd=stage, check=True)
    installer, = stage.glob("HymnalMusic-*-Setup.exe")
    destination.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(installer, destination / installer.name)
    print(sha256(installer.read_bytes()).hexdigest(), destination / installer.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--export", type=Path, default=ROOT / "output/Mobile")
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="hymnal-windows-") as folder:
        build(Path(folder), args.export, args.output)
