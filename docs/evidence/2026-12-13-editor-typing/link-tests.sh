#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
developer="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
toolchain="$(dirname "$(dirname "$(xcrun --find swiftc)")")"
for arm in main original fixed; do
    build="$root/$arm-dd/Build"
    products="$build/Products/Release"
    objects="$build/Intermediates.noindex/Plainsong.build/Release"
    tests="$products/Plainsong.app/Contents/PlugIns/PerformanceTests.xctest"
    bundle="$root/$arm/PerformanceTests.xctest"
    mkdir -p "$bundle/Contents/MacOS"
    cp "$tests/Contents/Info.plist" "$bundle/Contents/Info.plist"
    xcrun clang -target arm64-apple-macos14.0 -bundle -isysroot "$sdk" -Os \
        -L"$products" -L"$developer/usr/lib" -L"$toolchain/lib/swift/macosx" -L/usr/lib/swift \
        -F"$products/PackageFrameworks" -F"$products" -iframework "$developer/Library/Frameworks" \
        -filelist "$objects/PerformanceTests.build/Objects-normal/arm64/PerformanceTests.LinkFileList" \
        -filelist "$objects/Plainsong.build/Objects-normal/arm64/Plainsong.LinkFileList" \
        -Wl,-rpath,/usr/lib/swift -Wl,-rpath,"$products" -Wl,-rpath,"$developer/Library/Frameworks" \
        -Wl,-rpath,"$developer/usr/lib" -Wl,-no_warn_duplicate_libraries -fobjc-link-runtime \
        -framework Sparkle -framework XCTest -lXCTestSwiftSupport -o "$bundle/Contents/MacOS/PerformanceTests"
done
