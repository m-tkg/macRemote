#!/bin/bash
set -euo pipefail

usage() { echo "Usage: $0 --check SIGN_IDENTITY | SIGN_IDENTITY APP_PATH" >&2; exit 2; }
if [[ $# -eq 2 && $1 == --check ]]; then requested_identity=$2; check_only=1
elif [[ $# -eq 2 ]]; then requested_identity=$1; app_path=$2; check_only=0
else usage; fi
requested_identity=$(printf '%s' "$requested_identity" | tr -d '\r\n' \
  | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/^"(.*)"$/\1/')
if [[ $requested_identity =~ ^[[:xdigit:]]{40}$ ]]; then
  requested_identity=$(printf '%s' "$requested_identity" | tr '[:lower:]' '[:upper:]')
fi

run_codesign() {
  local output status
  if output=$(/usr/bin/codesign "$@" 2>&1); then return 0; else status=$?; fi
  printf 'codesign failed (exit code %s):\n%s\n' "$status" "$output" >&2
  return "$status"
}

run_codesign_to_file() {
  local output_file=$1
  shift
  local status
  if /usr/bin/codesign "$@" >"$output_file" 2>&1; then
    return 0
  else
    status=$?
  fi
  printf 'codesign failed (exit code %s):\n' "$status" >&2
  cat "$output_file" >&2
  return "$status"
}

if [[ $requested_identity == "-" ]]; then
  [[ $check_only -eq 1 ]] && exit 0
  [[ -d $app_path ]] || { echo "Release app bundle not found." >&2; exit 1; }
  sign_path() { run_codesign --force --sign - "$1"; }
  if [[ -d "$app_path/Contents/Frameworks" ]]; then
    while IFS= read -r -d '' framework; do sign_path "$framework" || { echo "Ad-hoc framework signing failed." >&2; exit 1; }; done \
      < <(find "$app_path/Contents/Frameworks" -depth -type d -name '*.framework' -print0)
  fi
  sign_path "$app_path" || { echo "Ad-hoc app signing failed." >&2; exit 1; }
  run_codesign --verify --deep --strict "$app_path" \
    || { echo "Ad-hoc signature verification failed." >&2; exit 1; }
  exit 0
fi

identity_output=$(security find-identity -v -p codesigning)
identity_hashes=()
while IFS='|' read -r hash name; do
  hash=${hash//[[:space:]]/}; hash=$(printf '%s' "$hash" | tr '[:lower:]' '[:upper:]')
  name=${name#\"}; name=${name%\"}
  [[ -n $hash && -n $name ]] || continue
  if [[ $name == "Developer ID Application:"* &&
        ($requested_identity == "$hash" || $requested_identity == "$name" ||
          $requested_identity == "Developer ID Application") ]]; then
    identity_hashes+=("$hash")
  fi
done < <(printf '%s\n' "$identity_output" | awk '
  /^[[:space:]]*[0-9]+\)/ {
    line=$0; sub(/^[[:space:]]*[0-9]+\)[[:space:]]*/, "", line)
    hash=line; sub(/[[:space:]].*$/, "", hash)
    name=line; sub(/^[^[:space:]]+[[:space:]]+/, "", name); sub(/[[:space:]]+$/, "", name)
    print hash "|" name
  }')

if [[ ${#identity_hashes[@]} -eq 0 ]]; then
  echo "Configured Developer ID Application signing identity was not found among valid code-signing certificates." >&2
  echo "Set MR_RELEASE_SIGN_IDENTITY in Config/Local.xcconfig to a Developer ID Application identity." >&2
  exit 1
fi
if [[ ${#identity_hashes[@]} -gt 1 ]]; then
  echo "More than one Developer ID Application identity is available. Set MR_RELEASE_SIGN_IDENTITY in Config/Local.xcconfig to the exact identity name or hash." >&2
  exit 1
fi
identity_hash=${identity_hashes[0]}
[[ $check_only -eq 1 ]] && exit 0
[[ -d $app_path ]] || { echo "Release app bundle not found: $app_path" >&2; exit 1; }

sign_path() { run_codesign --force --options runtime --timestamp --sign "$identity_hash" "$1"; }
if [[ -d "$app_path/Contents/Frameworks" ]]; then
  while IFS= read -r -d '' framework; do sign_path "$framework" || { echo "Developer ID framework signing failed." >&2; exit 1; }; done \
    < <(find "$app_path/Contents/Frameworks" -depth -type d -name '*.framework' -print0)
fi
sign_path "$app_path" || { echo "Developer ID app signing failed." >&2; exit 1; }
run_codesign --verify --deep --strict "$app_path" \
  || { echo "Developer ID signature verification failed." >&2; exit 1; }

temp_dir=$(mktemp -d)
trap 'rm -rf "$temp_dir"' EXIT
run_codesign_to_file "$temp_dir/entitlements.plist" -d --entitlements :- "$app_path" \
  || { echo "Unable to inspect release entitlements." >&2; exit 1; }
if awk '
  /<key>(com\.apple\.security\.)?get-task-allow<\/key>/ { getline; if ($0 ~ /<true\/>/) found=1 }
  END { exit found ? 0 : 1 }
' "$temp_dir/entitlements.plist"; then
  echo "Release signature unexpectedly contains get-task-allow=true." >&2
  exit 1
fi
run_codesign_to_file "$temp_dir/details.txt" -dvv "$app_path" \
  || { echo "Unable to inspect release signature." >&2; exit 1; }
authority=$(awk '/^Authority=/ { if (value == "") value=$0 } END { print value }' "$temp_dir/details.txt")
flags=$(awk '{ if (match($0, /flags=[^[:space:]]+/) && value == "") value=substr($0, RSTART, RLENGTH) } END { print value }' "$temp_dir/details.txt")
if [[ $authority != "Authority=Developer ID Application:"* || $flags != *"0x10000(runtime)"* ]]; then
  echo "Release signature must begin with Developer ID Application authority and enable Hardened Runtime." >&2
  exit 1
fi
