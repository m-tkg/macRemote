#!/bin/bash
set -euo pipefail

source_app=${1:?Usage: package_release.sh DERIVED_APP SIGN_IDENTITY}
identity=${2:?Usage: package_release.sh DERIVED_APP SIGN_IDENTITY}
release_dir=build/Release
destination="$release_dir/MacRemote.app"
mkdir -p "$release_dir"
stage_dir=$(mktemp -d "$release_dir/.MacRemote-stage.XXXXXX")
stage_app="$stage_dir/MacRemote.app"
backup="$release_dir/.MacRemote-backup.$$"
had_backup=0
cleanup() {
  status=$?
  if [[ $status -ne 0 && $had_backup -eq 1 && ! -e $destination ]]; then mv "$backup" "$destination"; fi
  rm -rf "$stage_dir"
  if [[ -e $backup ]]; then rm -rf "$backup"; fi
  exit "$status"
}
trap cleanup EXIT

ditto "$source_app" "$stage_app"
Scripts/sign_release.sh "$identity" "$stage_app"
if [[ -e $destination ]]; then mv "$destination" "$backup"; had_backup=1; fi
mv "$stage_app" "$destination"
if [[ $had_backup -eq 1 ]]; then rm -rf "$backup"; had_backup=0; fi
