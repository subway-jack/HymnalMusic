#!/bin/zsh
set -euo pipefail
TASK_ROOT="${0:A:h}"
# Desktop's file provider can attach FinderInfo after signing. Keep the signed
# default artifact outside that managed directory; explicit output still works.
APP_PATH="${HYMN_APP_OUTPUT:-$HOME/Library/Application Support/HymnalMusic/Build/诗歌本 Music 0.12.3.app}"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources" "$APP_PATH/Contents/Frameworks" "$TASK_ROOT/build"
archive="$TASK_ROOT/build/Sparkle-2.11.0.tar.xz"
digest=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
if [[ ! -f "$archive" ]] || ! shasum -a 256 -c --status <<< "$digest  $archive"; then
  temp=$(mktemp "$archive.XXXXXXXX")
  trap 'rm -f "$temp"' EXIT
  curl -fsSL --retry 2 --max-time 120 https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-2.11.0.tar.xz -o "$temp"
  shasum -a 256 -c <<< "$digest  $temp"
  mv "$temp" "$archive"
fi
tar -xf "$archive" -C "$APP_PATH/Contents/Frameworks" ./Sparkle.framework
tar -xOf "$archive" ./LICENSE > "$APP_PATH/Contents/Resources/Sparkle-LICENSE.txt"
update_key=$(<"$TASK_ROOT/Config/updates-public-key.txt")
swift "$TASK_ROOT/Scripts/build_brand.swift" "$TASK_ROOT"
/bin/cp "$TASK_ROOT/Assets/Brand/AppIcon.icns" "$APP_PATH/Contents/Resources/AppIcon.icns"
/bin/cp "$TASK_ROOT/Assets/Brand/BrandMark.png" "$APP_PATH/Contents/Resources/BrandMark.png"
/bin/cp "$TASK_ROOT/Scripts/hymnal_lyrics.py" "$APP_PATH/Contents/Resources/hymnal_lyrics.py"
/bin/cp "$TASK_ROOT/Scripts/hymnal_network.py" "$APP_PATH/Contents/Resources/hymnal_network.py"
/bin/cp "$TASK_ROOT/Scripts/hymnal_service.py" "$APP_PATH/Contents/Resources/hymnal_service.py"
/bin/cp "$TASK_ROOT/Config/listening-scenes.json" "$APP_PATH/Contents/Resources/"
if [[ -n "${HYMN_CATALOG_DIR:-}" ]]; then
  [[ -f "$HYMN_CATALOG_DIR/db/booksV5.db" && -f "$HYMN_CATALOG_DIR/Metadata/manifest.json" ]]
  [[ ! -e "$APP_PATH/Contents/Resources/Catalog" ]]
  /bin/cp -R "$HYMN_CATALOG_DIR" "$APP_PATH/Contents/Resources/Catalog"
fi
if [[ -f "$TASK_ROOT/output/Benchmarks/neighbors.json" ]]; then
  /bin/cp "$TASK_ROOT/output/Benchmarks/neighbors.json" "$APP_PATH/Contents/Resources/neighbors.json"
else
  /bin/rm -f "$APP_PATH/Contents/Resources/neighbors.json"
fi
/usr/bin/python3 - "$TASK_ROOT/third_party/stable-ts" "$APP_PATH/Contents/Resources/stable-ts" <<'PY'
import shutil,sys
shutil.copytree(sys.argv[1],sys.argv[2],dirs_exist_ok=True,ignore=shutil.ignore_patterns('__pycache__','*.pyc'))
PY
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx14.0 \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Recommendations.swift" "$TASK_ROOT/Sources/Player.swift" \
  "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Views.swift" "$TASK_ROOT/Sources/App.swift" \
  -F "$APP_PATH/Contents/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework PDFKit -lsqlite3 \
  -o "$APP_PATH/Contents/MacOS/HymnalMusic"
/usr/libexec/PlistBuddy -c 'Clear dict' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string local.hymnal.music' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleName string HymnalMusic' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleDisplayName string 诗歌本 Music' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleExecutable string HymnalMusic' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundlePackageType string APPL' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.12.3' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleVersion string 124' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SUFeedURL string https://github.com/subway-jack/HymnalMusic/releases/latest/download/macOS.xml' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $update_key" "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SUEnableAutomaticChecks bool true' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SUAutomaticallyUpdate bool true' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SUScheduledCheckInterval integer 86400' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :SUVerifyUpdateBeforeExtraction bool true' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :LSMinimumSystemVersion string 14.0' "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :NSHighResolutionCapable bool true' "$APP_PATH/Contents/Info.plist"
/usr/bin/xattr -cr "$APP_PATH"
if /usr/bin/xattr -p com.apple.FinderInfo "$APP_PATH" >/dev/null 2>&1; then
  /usr/bin/xattr -d com.apple.FinderInfo "$APP_PATH"
fi
for SIGN_ATTEMPT in 1 2 3; do
  # Desktop file-provider metadata may reappear while compilation completes.
  # Retry only this generated bundle; source/original application metadata stays intact.
  /usr/bin/xattr -cr "$APP_PATH"
  if /usr/bin/codesign --force --sign - "$APP_PATH" && /usr/bin/codesign --verify --deep --strict "$APP_PATH"; then
    break
  fi
  if [[ "$SIGN_ATTEMPT" == 3 ]]; then
    exit 1
  fi
done
print -r -- "$APP_PATH"
