#!/bin/zsh
set -euo pipefail
TASK_ROOT="${0:A:h}"
mkdir -p "$TASK_ROOT/build"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Tests/LibrarySmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/library-smoke"
"$TASK_ROOT/build/library-smoke"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Sources/Recommendations.swift" "$TASK_ROOT/Sources/Player.swift" "$TASK_ROOT/Tests/StateSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/state-smoke"
"$TASK_ROOT/build/state-smoke"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Tests/DownloadSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/download-smoke"
"$TASK_ROOT/build/download-smoke"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Sources/Recommendations.swift" "$TASK_ROOT/Sources/Player.swift" "$TASK_ROOT/Tests/AudioCoreSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/audio-core-smoke"
"$TASK_ROOT/build/audio-core-smoke"
NETWORK_PYTHON="$HOME/Library/Application Support/HymnalMusic/engines/network/bin/python"
if [[ -x "$NETWORK_PYTHON" ]]; then
  "$NETWORK_PYTHON" "$TASK_ROOT/Tests/ProgressiveSmoke.py"
  "$NETWORK_PYTHON" "$TASK_ROOT/Tests/ServiceSmoke.py"
fi
/usr/bin/python3 "$TASK_ROOT/Tests/BatchSmoke.py"
/usr/bin/python3 "$TASK_ROOT/Tests/MetadataSmoke.py"
/usr/bin/python3 "$TASK_ROOT/Tests/RecordingSmoke.py"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Tests/MetadataReaderSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/metadata-reader-smoke"
"$TASK_ROOT/build/metadata-reader-smoke"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Tests/RecordingReaderSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/recording-reader-smoke"
"$TASK_ROOT/build/recording-reader-smoke"
xcrun swiftc -swift-version 5 -O \
  "$TASK_ROOT/Sources/Library.swift" "$TASK_ROOT/Sources/Lyrics.swift" "$TASK_ROOT/Sources/Scores.swift" "$TASK_ROOT/Sources/Downloads.swift" "$TASK_ROOT/Sources/Recommendations.swift" "$TASK_ROOT/Sources/Player.swift" "$TASK_ROOT/Tests/ScoreReaderSmoke.swift" \
  -framework AppKit -framework AVFoundation -framework SwiftUI -framework PDFKit -lsqlite3 -o "$TASK_ROOT/build/score-reader-smoke"
"$TASK_ROOT/build/score-reader-smoke"
