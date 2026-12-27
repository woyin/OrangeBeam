#!/bin/sh
set -eu
usage="usage: check-packaged-resources.sh APP_BUNDLE [--require-standard]"
if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "$usage" >&2
  exit 2
fi
require_standard=0
if [ $# -eq 2 ]; then
  case "$2" in
    --require-standard) require_standard=1 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
fi
app_input=$1
app=$(CDPATH= cd -- "$app_input" 2>/dev/null && pwd -P) || {
  echo "No app bundle: $app_input" >&2
  exit 1
}
[ -f "$app/Contents/Info.plist" ] || {
  echo "Missing Contents/Info.plist in $app" >&2
  exit 1
}
bin="$app/Contents/MacOS/orange-beam"
[ -x "$bin" ] || {
  echo "Missing executable: $bin" >&2
  exit 1
}
bundle="$app/Contents/Resources/OrangeBeam_OrangeBeamAppKit.bundle"
[ -d "$bundle" ] || {
  echo "Missing resource bundle: $bundle" >&2
  exit 1
}
for png in RC001-remote-photo.png RC003-remote-photo.png Spotlight-remote-photo.png; do
  if [ -f "$bundle/Contents/Resources/$png" ]; then
    :
  elif [ -f "$bundle/$png" ]; then
    if [ "$require_standard" = 1 ]; then
      echo "Resource $png is not in standard Contents/Resources layout: $bundle" >&2
      exit 1
    fi
  else
    echo "Missing bundled resource: $png" >&2
    exit 1
  fi
done
if [ "$require_standard" = 1 ] && [ ! -f "$bundle/Contents/Info.plist" ]; then
  echo "Missing resource bundle Contents/Info.plist: $bundle" >&2
  exit 1
fi
output=$("$bin" check-resources 2>&1)
printf '%s\n' "$output"
printf '%s\n' "$output" | grep -q '^PASS resources:' || {
  echo "check-resources did not report PASS" >&2
  exit 1
}
if printf '%s\n' "$output" | grep -q '/\.build/\|/Users/runner/work'; then
  echo "Resource lookup referenced a build-machine path" >&2
  exit 1
fi
resource_count=$(printf '%s\n' "$output" | grep -c '^RESOURCE ' || true)
if [ "$resource_count" -ne 4 ]; then
  echo "Expected 4 packaged resource entries, got $resource_count" >&2
  exit 1
fi
printf '%s\n' "$output" | grep '^RESOURCE ' | while IFS= read -r line; do
  rest=${line#RESOURCE }
  path=${rest#* }
  case "$path" in
    "$app"/Contents/Resources/*) ;;
    *)
      echo "Resource path is outside app Contents/Resources: $path" >&2
      exit 1
      ;;
  esac
done
