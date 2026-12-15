"""Stage signed desktop updates and stable GitHub download names in a fresh directory."""
import argparse
import base64
from hashlib import sha256
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
from xml.etree import ElementTree as ET
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
RELEASES = "https://github.com/subway-jack/HymnalMusic/releases"
KEY = Path.home() / "Library/Application Support/HymnalMusic/Signing/updates-ed25519.pem"
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def mac_info(disk, mount):
    subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen",
                    "-mountpoint", mount, disk], check=True)
    try:
        app = mount / "诗歌本 Music.app"
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        return plistlib.loads((app / "Contents/Info.plist").read_bytes())
    finally:
        subprocess.run(["hdiutil", "detach", "-quiet", mount], check=True)


def appcast(platform, installer, version, build, tag, key):
    signature = subprocess.check_output(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", installer])
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "诗歌本 Music · " + platform
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = "诗歌本 Music " + version
    ET.SubElement(item, "link").text = f"{RELEASES}/tag/{tag}"
    sparkle = "{" + SPARKLE + "}"
    ET.SubElement(item, sparkle + "version").text = build
    ET.SubElement(item, sparkle + "shortVersionString").text = version
    ET.SubElement(item, sparkle + "minimumSystemVersion").text = "14.0" if platform == "macOS" else "10.0.19045"
    enclosure = ET.SubElement(item, "enclosure", url=f"{RELEASES}/download/{tag}/{installer.name}",
                              length=str(installer.stat().st_size), type="application/octet-stream")
    enclosure.set(sparkle + "edSignature", base64.b64encode(signature).decode())
    if platform == "Windows":
        enclosure.set(sparkle + "os", "windows-x64")
    ET.indent(rss)
    ET.ElementTree(rss).write(installer.parent / (platform + ".xml"), encoding="utf-8", xml_declaration=True)


def mobile_files(stage):
    export = ROOT / "output/Mobile"
    android = ROOT / "Mobile/Android/build/outputs/apk/debug"
    metadata = json.loads((android / "output-metadata.json").read_text())
    apk, = metadata["elements"]
    if metadata["applicationId"] != "local.hymnal.music" or apk["outputFile"] != "HymnalMusic-debug.apk":
        raise ValueError("Unexpected Android package")
    shutil.copyfile(android / apk["outputFile"], stage / "HymnalMusic-Android.apk")
    ios = ROOT / "Mobile/iOS"
    project = ios / "HymnalMusic.xcodeproj/project.pbxproj"
    version, = set(re.findall(r"MARKETING_VERSION = ([0-9.]+);", project.read_text()))
    paths = [project, ios / "Info.plist", *ios.glob("*.swift"), *export.glob("Icon*.png")]
    for folder in ("Web", "Assets.xcassets"):
        paths.extend(file for file in (export / folder).rglob("*") if file.is_file() and not file.name.startswith("."))
    with ZipFile(stage / "HymnalMusic-iOS.zip", "w", compression=ZIP_DEFLATED) as package:
        for file in sorted(paths):
            package.write(file, Path("HymnalMusic-iOS") / file.relative_to(ROOT))
    feed = dict(schema_version=1, Android=apk["versionName"], iOS=version)
    (stage / "mobile.json").write_text(json.dumps(feed, indent=2) + "\n")


def prepare(artifacts, key):
    disk, = artifacts.glob("HymnalMusic-macOS-*-arm64.dmg")
    setup, = artifacts.glob("HymnalMusic-Windows-*-x64-Setup.exe")
    windows = re.fullmatch(r"HymnalMusic-Windows-(\d+\.\d+\.\d+)-x64-Setup.exe", setup.name).group(1)
    public = (ROOT / "Config/updates-public-key.txt").read_text().strip()
    der = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    if len(der) != 44 or base64.b64encode(der[-32:]).decode() != public:
        raise ValueError("Signing key does not match the app's Ed25519 public key")
    with TemporaryDirectory(dir=artifacts) as work:
        info = mac_info(disk, Path(work) / "mounted")
        if info["SUPublicEDKey"] != public or info["CFBundleIdentifier"] != "local.hymnal.music":
            raise ValueError("Unexpected Mac bundle or update key")
        version = info["CFBundleShortVersionString"]
        tag = "v" + version
        stage = Path(work) / tag
        stage.mkdir()
        desktop = [
            ("macOS", disk, "HymnalMusic-macOS-arm64.dmg", version, info["CFBundleVersion"]),
            ("Windows", setup, "HymnalMusic-Windows-x64-Setup.exe", windows, windows),
        ]
        for platform, source, name, display, build in desktop:
            shutil.copyfile(source, stage / name)
            appcast(platform, stage / name, display, build, tag, key)
        mobile_files(stage)
        checksums = [f"{sha256(file.read_bytes()).hexdigest()}  {file.name}\n" for file in sorted(stage.iterdir())]
        (stage / "SHA256SUMS.txt").write_text("".join(checksums))
        stage.rename(artifacts / tag)
        print(artifacts / tag)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=ROOT / "dist")
    parser.add_argument("--key", type=Path, default=KEY)
    args = parser.parse_args()
    prepare(args.artifacts, args.key)
