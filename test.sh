#!/bin/zsh
# Builds and runs the tests. They never capture the screen, post input or call a model.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build logs
swiftc -swift-version 5 -D TESTING -target arm64-apple-macosx26.0 -module-name OpenDive -lsqlite3 \
  -module-cache-path .build/cache $(ls Sources/*.swift | grep -v '/Main.swift$') Tests/*.swift -o .build/tests 2>&1 | tee logs/test.log
.build/tests "$@" 2>&1 | tee -a logs/test.log
