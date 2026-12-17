#!/bin/bash
set -euo pipefail

usage() { echo "Usage: $0 --check SIGN_IDENTITY | SIGN_IDENTITY APP_PATH" >&2; exit 2; }
if [[ $# -eq 2 && $1 == --check ]]; then requested_identity=$2; check_only=1
elif [[ $# -eq 2 ]]; then requested_identity=$1; app_path=$2; check_only=0
else usage; fi

identity_output=$(security find-identity -v -p codesigning)
identity_hashes=()
identity_names=()
while IFS='|' read -r hash name; do
  hash=${hash//[[:space:]]/}; name=${name#\"}; name=${name%\"}
  [[ -n $hash && -n $name ]] || continue
  if [[ $name == "Developer ID Application:"* &&
        ($requested_identity == "$hash" || $requested_identity == "$name" ||
          $requested_identity == "Developer ID Application") ]]; then
    identity_hashes+=("$hash")
    identity_names+=("$name")
  fi
done < <(printf '%s\n' "$identity_output" | awk '
  /^[[:space:]]*[0-9]+\)/ {
    line=$0; sub(/^[[:space:]]*[0-9]+\)[[:space:]]*/, "", line)
    hash=line; sub(/[[:space:]].*$/, "", hash)
    name=line; sub(/^[^[:space:]]+[[:space:]]+/, "", name); sub(/[[:space:]]+$/, "", name)
    print hash "|" name
  }')

if [[ ${#identity_hashes[@]} -eq 0 ]]; then
  echo "Release signing identity '$requested_identity' was not found among valid code-signing certificates." >&2
  echo "Set MR_RELEASE_SIGN_IDENTITY in Config/Local.xcconfig to a Developer ID Application identity." >&2
  exit 1
fi
if [[ ${#identity_hashes[@]} -gt 1 ]]; then
  echo "More than one Developer ID Application identity is available. Set MR_RELEASE_SIGN_IDENTITY in Config/Local.xcconfig to the exact identity name or hash." >&2
  for i in "${!identity_hashes[@]}"; do
    printf '  %s (%s)\n' "${identity_names[$i]}" "${identity_hashes[$i]}" >&2
  done
  exit 1
fi
identity_hash=${identity_hashes[0]}
[[ $check_only -eq 1 ]] && exit 0
[[ -d $app_path ]] || { echo "Release app bundle not found: $app_path" >&2; exit 1; }

sign_path() { /usr/bin/codesign --force --options runtime --timestamp --sign "$identity_hash" "$1"; }
if [[ -d "$app_path/Contents/Frameworks" ]]; then
  while IFS= read -r -d '' framework; do sign_path "$framework"; done \
    < <(find "$app_path/Contents/Frameworks" -depth -type d -name '*.framework' -print0)
fi
sign_path "$app_path"
/usr/bin/codesign --verify --deep --strict "$app_path"

temp_dir=$(mktemp -d)
trap 'rm -rf "$temp_dir"' EXIT
if ! /usr/bin/codesign -d --entitlements :- "$app_path" >"$temp_dir/entitlements.plist" 2>"$temp_dir/entitlements.err"; then
  cat "$temp_dir/entitlements.err" >&2
  echo "Unable to inspect release entitlements." >&2
  exit 1
fi
if awk '
  /<key>(com\.apple\.security\.)?get-task-allow<\/key>/ { getline; if ($0 ~ /<true\/>/) found=1 }
  END { exit found ? 0 : 1 }
' "$temp_dir/entitlements.plist"; then
  echo "Release signature unexpectedly contains get-task-allow=true." >&2
  exit 1
fi
if ! /usr/bin/codesign -dvv "$app_path" >"$temp_dir/details.txt" 2>&1; then
  cat "$temp_dir/details.txt" >&2
  echo "Unable to inspect release signature." >&2
  exit 1
fi
authority=$(awk '/^Authority=/ { if (value == "") value=$0 } END { print value }' "$temp_dir/details.txt")
flags=$(awk '{ if (match($0, /flags=[^[:space:]]+/) && value == "") value=substr($0, RSTART, RLENGTH) } END { print value }' "$temp_dir/details.txt")
if [[ $authority != "Authority=Developer ID Application:"* || $flags != *"0x10000(runtime)"* ]]; then
  echo "Release signature must begin with Developer ID Application authority and enable Hardened Runtime." >&2
  cat "$temp_dir/details.txt" >&2
  exit 1
fi
printf '%s\n%s\n' "$authority" "$flags"
