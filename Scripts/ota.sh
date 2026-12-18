#!/bin/bash
# Builds the iPhone/iPad app for ad-hoc OTA distribution and copies it to a web server.
#
#   Scripts/ota.sh              build into build/ota and deploy
#   Scripts/ota.sh --no-deploy  build only
#
# Settings come from the git-ignored Config/Local.xcconfig; environment variables override them:
#   MR_OTA_TEAM        (OTA_TEAM)        team ID that signs the ad-hoc build
#   MR_OTA_BASE_URL    (OTA_BASE_URL)    https URL the files are served from; write it as
#                                        https:/$()/host/path because // starts an xcconfig comment
#   MR_OTA_SSH         (OTA_SSH)         user@host to copy the files to
#   MR_OTA_REMOTE_DIR  (OTA_REMOTE_DIR)  directory on that host
#
# Ad-hoc builds install only on devices registered with the team.

set -euo pipefail

cd "$(dirname "$0")/.."

DEPLOY=1
for arg in "$@"; do
  case "$arg" in
    --no-deploy) DEPLOY=0 ;;
    *)
      echo "usage: $0 [--no-deploy]" >&2
      exit 1
      ;;
  esac
done

LOCAL_CONFIG=Config/Local.xcconfig
local_setting() {
  [ -f "$LOCAL_CONFIG" ] || return 0
  awk -F= -v key="$1" '
    $1 ~ "^[[:space:]]*" key "[[:space:]]*$" {
      value = substr($0, index($0, "=") + 1)
      sub(/[[:space:]]+\/\/.*$/, "", value)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      gsub(/"/, "", value)
      gsub(/\$\(\)/, "", value)
      print value
      exit
    }' "$LOCAL_CONFIG"
}

TEAM="${OTA_TEAM:-$(local_setting MR_OTA_TEAM)}"
BASE_URL="${OTA_BASE_URL:-$(local_setting MR_OTA_BASE_URL)}"
SSH_TARGET="${OTA_SSH:-$(local_setting MR_OTA_SSH)}"
REMOTE_DIR="${OTA_REMOTE_DIR:-$(local_setting MR_OTA_REMOTE_DIR)}"
BASE_URL="${BASE_URL%/}"

if [ -z "$TEAM" ] || [ -z "$BASE_URL" ]; then
  echo "Set MR_OTA_TEAM and MR_OTA_BASE_URL in $LOCAL_CONFIG (or OTA_TEAM and OTA_BASE_URL)." >&2
  exit 1
fi
case "$BASE_URL" in
  https://*) ;;
  *) echo "MR_OTA_BASE_URL must start with https:// for OTA installs." >&2; exit 1 ;;
esac
if [ "$DEPLOY" -eq 1 ] && { [ -z "$SSH_TARGET" ] || [ -z "$REMOTE_DIR" ]; }; then
  echo "Set MR_OTA_SSH and MR_OTA_REMOTE_DIR to deploy, or pass --no-deploy." >&2
  exit 1
fi

PROJECT=MacRemote.xcodeproj
SCHEME=MacRemoteMobile
APP_NAME=MacRemoteMobile
OUT_DIR=build/ota
ARCHIVE_PATH="$OUT_DIR/$APP_NAME.xcarchive"
EXPORT_OPTIONS="$OUT_DIR/ExportOptions.plist"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)}"
"$XCODEGEN" generate

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

echo "==> archive"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
  -destination 'generic/platform=iOS' \
  -configuration Release \
  -archivePath "$ARCHIVE_PATH" \
  -allowProvisioningUpdates \
  MR_OTA_TEAM="$TEAM" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  archive

echo "==> icons for the install prompt"
SRC_ICON=MobileAssets.xcassets/AppIcon.appiconset/AppIcon_1024.png
sips -z 57 57 "$SRC_ICON" --out "$OUT_DIR/icon57.png" >/dev/null
sips -z 512 512 "$SRC_ICON" --out "$OUT_DIR/icon512.png" >/dev/null

cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>release-testing</string>
    <key>teamID</key>
    <string>${TEAM}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>manifest</key>
    <dict>
        <key>appURL</key>
        <string>${BASE_URL}/${APP_NAME}.ipa</string>
        <key>displayImageURL</key>
        <string>${BASE_URL}/icon57.png</string>
        <key>fullSizeImageURL</key>
        <string>${BASE_URL}/icon512.png</string>
    </dict>
</dict>
</plist>
PLIST

echo "==> export"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$OUT_DIR" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -allowProvisioningUpdates

# The install prompt shows the manifest title.
/usr/libexec/PlistBuddy -c 'Set :items:0:metadata:title macRemote' "$OUT_DIR/manifest.plist"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$ARCHIVE_PATH/Info.plist")"

cat > "$OUT_DIR/index.html" <<HTML
<!doctype html>
<html lang="ja">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>macRemote インストール</title>
</head>
<body style="font-family: -apple-system, sans-serif; text-align: center; padding-top: 4em;">
<img src="icon512.png" width="96" height="96" alt="" style="border-radius: 22px;">
<h1>macRemote</h1>
<p>${VERSION} (${BUILD_NUMBER})</p>
<p>
  <a href="itms-services://?action=download-manifest&amp;url=${BASE_URL}/manifest.plist"
     style="display:inline-block; padding: 1em 2em; background:#007aff; color:#fff; text-decoration:none; border-radius:8px; font-size:1.2em;">
    インストール
  </a>
</p>
</body>
</html>
HTML

FILES=("$OUT_DIR/$APP_NAME.ipa" "$OUT_DIR/manifest.plist" "$OUT_DIR/index.html"
       "$OUT_DIR/icon57.png" "$OUT_DIR/icon512.png")
for file in "${FILES[@]}"; do
  [ -f "$file" ] || { echo "missing $file" >&2; exit 1; }
done

echo
echo "==> built $VERSION ($BUILD_NUMBER) in $OUT_DIR"

if [ "$DEPLOY" -eq 0 ]; then
  echo "    Skipped deploy. Upload the five files under ${BASE_URL} to install over the air."
  exit 0
fi

echo "==> deploy"
ssh "$SSH_TARGET" "mkdir -p '$REMOTE_DIR'"
rsync -avz "${FILES[@]}" "$SSH_TARGET:$REMOTE_DIR/"

echo
echo "==> open ${BASE_URL}/index.html on the iPhone or iPad"
