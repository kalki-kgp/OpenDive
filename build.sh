#!/bin/zsh
# Builds OpenDive.app. The full compiler output goes to logs/build.log.
#   DEV=1 ./build.sh     a build that takes test commands from a file (see Sources/DevelopmentHook.swift)
#   SIGN_IDENTITY="Apple Development: …" ./build.sh   pick a signing identity
# A stable identity matters: macOS ties Screen Recording and Accessibility grants to it.
set -euo pipefail
cd "$(dirname "$0")"
APP=OpenDive.app; NEW=.build/$APP; LOG=logs/build.log
mkdir -p .build logs
start=$(date +%s); step() { echo "[$(( $(date +%s) - start ))s] $*" | tee -a "$LOG" }
: > "$LOG"
pgrep -f "$PWD/$APP/Contents/MacOS/OpenDive" >/dev/null && { step "OpenDive is running. Quit it first."; exit 1 }
rm -rf "$NEW"; mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
step "1/3 compile $(ls Sources/*.swift | wc -l | tr -d ' ') files"
swiftc -O ${DEV:+-DDEVELOPMENT} -swift-version 5 -parse-as-library -target arm64-apple-macosx26.0 -module-name OpenDive \
  -lsqlite3 -module-cache-path .build/cache Sources/*.swift -o "$NEW/Contents/MacOS/OpenDive" 2>&1 | tee -a "$LOG"
step "2/3 resources"
cp Info.plist "$NEW/Contents/Info.plist"
setopt NULL_GLOB
for f in Assets/*(.); do cp "$f" "$NEW/Contents/Resources/"; done
step "3/3 sign"
ID=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -nE 's/.*"(Apple Development: [^"]+)".*/\1/p' | sed -n 1p)}
codesign --force --sign "${ID:--}" --identifier dev.kalki.opendive "$NEW" 2>&1 | tee -a "$LOG"
rm -rf "$APP"; mv "$NEW" "$APP"
step "built $PWD/$APP"
