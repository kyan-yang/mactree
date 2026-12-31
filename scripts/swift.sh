#!/bin/bash
# Full Xcode includes XCTest and macro plugins. A standalone Command Line Tools
# install can ship a newer SDK without them; build and run Swift Testing against
# the installed host-major SDK when CLT is active.
set -euo pipefail
developer=$(xcode-select -p)
case "${1:-}" in build|test) ;; *) exec swift "$@" ;; esac
if [[ $developer != */CommandLineTools ]]; then
  exec swift "$@"
fi
major=$(sw_vers -productVersion | cut -d. -f1)
sdk="$developer/SDKs/MacOSX${major}.sdk"
frameworks="$developer/Library/Developer/Frameworks"
if [[ ! -d $sdk || ! -d $frameworks/Testing.framework || ! -d $developer/usr/lib/swift/host/plugins/testing ]]; then
  exec swift "$@"
fi
cmd=$1; shift
export DYLD_FRAMEWORK_PATH="$frameworks${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}"
exec swift "$cmd" --build-system native --sdk "$(cd "$sdk" && pwd -P)" \
  -Xswiftc -F -Xswiftc "$frameworks" -Xswiftc -plugin-path -Xswiftc "$developer/usr/lib/swift/host/plugins/testing" \
  -Xlinker -F -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" "$@"
