#!/bin/zsh
# Redraws the app icon after a change to Scripts/icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/AppIcon.iconset
# Only the shapes are needed from Bloom.swift, so the rest of the app isn't compiled.
swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx26.0 -module-cache-path .build/cache \
  Scripts/icon.swift Sources/Bloom.swift Sources/Meter.swift -o .build/icon
.build/icon .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o Assets/AppIcon.icns
echo "wrote Assets/AppIcon.icns"
