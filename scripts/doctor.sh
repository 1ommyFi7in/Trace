#!/bin/bash
set -u
fail=0
check() { "$@" || fail=1; }
[[ "$(uname -s)" == Darwin ]] || { echo 'Нужна macOS для SwiftUI'; fail=1; }
check xcode-select -p
check xcrun swift --version
check go version
check task --version
check python3 -c 'import sys; print(sys.version); assert sys.version_info >= (3,9)'
check docker compose version
check docker info --format '{{.ServerVersion}}'
check git --version
exit "$fail"
