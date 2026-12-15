#!/bin/zsh
set -euo pipefail
project="${0:A:h:h}"
stage=$(mktemp -d "${TMPDIR:-/tmp}/hymnal-dmg.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
python3 "$project/Mobile/prepare.py" --mac-catalog --output "$stage/export"
bundle="$stage/image/诗歌本 Music.app"
HYMN_CATALOG_DIR="$stage/export/Catalog" HYMN_APP_OUTPUT="$bundle" zsh "$project/build.sh"
ln -s /Applications "$stage/image/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist")
destination="${1:-$project/dist}"
mkdir -p "$destination"
image="$destination/HymnalMusic-macOS-$version-arm64.dmg"
hdiutil create -fs HFS+ -format UDZO -volname '诗歌本 Music' -srcfolder "$stage/image" "$image"
hdiutil verify "$image"
shasum -a 256 "$image"
