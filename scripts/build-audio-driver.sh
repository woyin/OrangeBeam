#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
destination=${1:-"$project_dir/.build/audio-driver"}
driver_name="OrangeBeamAudio.driver"
driver_dir="$destination/$driver_name"
mkdir -p "$destination"
stage=$(mktemp -d "$destination/.orangebeam-audio.XXXXXX")
chmod 755 "$stage"
cleanup() {
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
cp "$project_dir/driver/OrangeBeamAudio/Info.plist" "$stage/Contents/Info.plist"
cp "$project_dir/LICENSE" "$stage/Contents/Resources/LICENSE"
cp "$project_dir/NOTICE" "$stage/Contents/Resources/NOTICE"
if [ "$(uname -s)" != Darwin ]; then
  echo "Build the audio driver on macOS." >&2
  exit 1
fi
arch=$(uname -m)
case "$arch" in
  arm64|x86_64) ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac
sdk=$(xcrun --show-sdk-path)
clang -bundle -fPIC -fvisibility=hidden -Wall -Wextra -Werror \
  -arch "$arch" -mmacosx-version-min=13.0 \
  -isysroot "$sdk" \
  -I "$sdk/System/Library/Frameworks/CoreAudio.framework/Headers" \
  -I "$sdk/System/Library/Frameworks/CoreFoundation.framework/Headers" \
  -framework CoreAudio -framework CoreFoundation \
  "$project_dir/driver/OrangeBeamAudio/OrangeBeamAudio.c" \
  -o "$stage/Contents/MacOS/OrangeBeamAudio"
# The CFPlugIn factory must remain visible even with hidden default visibility.
# Rebuild without -fvisibility=hidden if the compiler hides it; explicit
# visibility is set in the source for portability.
chmod 755 "$stage/Contents/MacOS/OrangeBeamAudio"
plutil -lint "$stage/Contents/Info.plist" >/dev/null
identity=${CODESIGN_IDENTITY:-}
if [ -n "$identity" ] && [ "$identity" != "-" ]; then
  codesign --force --sign "$identity" --identifier io.github.woyin.orangebeam.audio \
    --requirements '=designated => identifier "io.github.woyin.orangebeam.audio"' "$stage"
else
  codesign --force --sign - --identifier io.github.woyin.orangebeam.audio \
    --requirements '=designated => identifier "io.github.woyin.orangebeam.audio"' "$stage"
fi
codesign --verify --deep --strict "$stage"
if [ -e "$driver_dir" ]; then
  rm -rf "$driver_dir"
fi
mv "$stage" "$driver_dir"
echo "$driver_dir"
