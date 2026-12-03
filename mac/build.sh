#!/bin/sh
# Builds the KvmFollow menu-bar binary next to this script (needs Xcode Command Line Tools).
# If the default SDK does not match the installed Swift compiler, the other installed SDKs are tried.
set -e
cd "$(dirname "$0")"
build() {
    swiftc -O -swift-version 5 $1 -framework Cocoa -framework IOKit -framework Carbon KvmFollow.swift -o KvmFollow 2>build.err
}
if ! build ""; then
    ok=0
    for sdk in $(ls -d "$(xcrun --show-sdk-platform-path 2>/dev/null || echo /Library/Developer/CommandLineTools)"/SDKs/MacOSX*.*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX*.*.sdk 2>/dev/null | sort -rV | uniq); do
        if build "-sdk $sdk"; then echo "(used $sdk)"; ok=1; break; fi
    done
    if [ $ok = 0 ]; then cat build.err; exit 1; fi
fi
rm -f build.err
codesign --force --sign - --identifier local.kvmfollow KvmFollow
echo "built: $(pwd)/KvmFollow"
