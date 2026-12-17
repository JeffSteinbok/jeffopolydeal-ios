#!/bin/bash
set -euo pipefail

# Keep CI and TestFlight on the same toolchain, independent of the image default.
# https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md
export DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer
ios_sdk=27.2

xcodebuild -version
for platform in iphoneos iphonesimulator; do
  version=$(xcrun --sdk "$platform" --show-sdk-version)
  echo "$platform SDK $version"
  if [[ "$version" != "$ios_sdk" ]]; then
    echo "::error::Expected $platform SDK $ios_sdk, found $version"
    exit 1
  fi
done

echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
