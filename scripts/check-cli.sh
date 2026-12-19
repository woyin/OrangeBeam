#!/bin/sh
set -eu
bin=$1
for percent in -1 0 9 151 999999999999999999999 abc; do
  if output=$("$bin" test-speed 99999 "$percent" 2>&1); then
    echo "Unexpected success for $percent" >&2
    exit 1
  fi
  case "$output" in
    *'PERCENT must be 10..150'*) ;;
    *) echo "$output" >&2; exit 1 ;;
  esac
done
echo 'PASS invalid speed arguments rejected before device access'
