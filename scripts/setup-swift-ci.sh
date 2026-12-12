#!/bin/bash
# Select the exact Swift.org patch release on the ephemeral macOS runner.
set -euo pipefail

version=$(cat .swift-version)
toolchain="$HOME/Library/Developer/Toolchains/swift-$version-RELEASE.xctoolchain"
if [[ ! -x "$toolchain/usr/bin/swift" ]]; then
    pkg="$RUNNER_TEMP/swift-$version.pkg"
    curl -fsSL --retry 3 -o "$pkg" \
        "https://download.swift.org/swift-$version-release/xcode/swift-$version-RELEASE/swift-$version-RELEASE-osx.pkg"
    pkgutil --check-signature "$pkg" | grep -F 'Developer ID Installer: Swift Open Source (V9AUD2URP3)'
    installer -pkg "$pkg" -target CurrentUserHomeDirectory
fi

TOOLCHAINS=$(plutil -extract CFBundleIdentifier raw "$toolchain/Info.plist")
export TOOLCHAINS
swift --version | grep -F "Swift version $version "
echo "TOOLCHAINS=$TOOLCHAINS" >> "$GITHUB_ENV"
