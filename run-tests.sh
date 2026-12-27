#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

FRAMEWORK_DIR="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
USR_LIB_DIR="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
PLUGIN_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

# SwiftPM builds the test modules, then this explicit Swift Testing entry point
# runs them on Command Line Tools installations that do not bundle xctest.
swift test --enable-swift-testing -Xlinker -rpath -Xlinker "$USR_LIB_DIR"

ARCH="$(uname -m)"
DEBUG_DIR=".build/${ARCH}-apple-macosx/debug"
RUNNER=".build/ProxyPulseCoreTestsRunner"

swiftc \
    -o "$RUNNER" \
    -module-name ProxyPulseCoreTests \
    -parse-as-library \
    -enable-testing \
    -D SWIFT_PACKAGE \
    -D DEBUG \
    -D SWIFT_MODULE_RESOURCE_BUNDLE_AVAILABLE \
    -I "$DEBUG_DIR/Modules" \
    -F "$FRAMEWORK_DIR" \
    -plugin-path "$PLUGIN_DIR" \
    -Xfrontend -disable-cross-import-overlays \
    Tests/ProxyPulseCoreTests/*.swift \
    "$DEBUG_DIR/ProxyPulseCoreTests.build/DerivedSources/resource_bundle_accessor.swift" \
    Tests/ProxyPulseCoreTestsMain.swift \
    "$DEBUG_DIR/ProxyPulseCore.build/ProxyPulseCore.swift.o" \
    "$DEBUG_DIR/ProxyPulseCore.build/ProxyPulseRemote.swift.o" \
    "$DEBUG_DIR/ProxyPulseCore.build/ProxyPulseDiagnosticsPresentation.swift.o" \
    -framework Testing \
    -Xlinker -rpath \
    -Xlinker "$FRAMEWORK_DIR" \
    -Xlinker -rpath \
    -Xlinker "$USR_LIB_DIR"

"$RUNNER" --testing-library swift-testing
