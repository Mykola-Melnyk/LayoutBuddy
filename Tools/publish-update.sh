#!/usr/bin/env bash
#
# Publishes a LayoutBuddy update that installed copies pick up on their own
# (Sparkle):
#
#   archive → Developer ID export → sign → [notarize] → zip → EdDSA-sign
#     → appcast.xml + DMG → GitHub Release v<version>
#
# The app reads https://github.com/<repo>/releases/latest/download/appcast.xml,
# which GitHub redirects to the newest release's asset — so publishing a
# release is all it takes; nothing is committed. See Tools/UPDATES.md.
#
# Usage:
#   Tools/publish-update.sh --notes notes.md     build and publish
#   Tools/publish-update.sh --dry-run            build everything, publish nothing
#
# Env overrides: TEAM_ID, REPO, SPARKLE_ACCOUNT, BUILD_DIR,
#   NOTARIZE=1 (+ NOTARY_PROFILE) to notarize too,
#   MARKETING_VERSION / CURRENT_PROJECT_VERSION to build another version
#     (for trying an update locally), DOWNLOAD_URL_BASE for the zip's address.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="LayoutBuddy"
TEAM_ID="${TEAM_ID:-2GC3A5P98F}"
REPO="${REPO:-Mykola-Melnyk/LayoutBuddy}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-LayoutBuddy}"
NOTARY_PROFILE="${NOTARY_PROFILE:-LayoutBuddy}"
# Outside iCloud Drive: its daemon tags files with xattrs codesign rejects.
BUILD_DIR="${BUILD_DIR:-/tmp/LayoutBuddy-update}"
DIST_DIR="$ROOT/dist"

DRY_RUN=0
NOTES_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --notes) NOTES_FILE="$2"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '\n\033[1;34m▶ %s\033[0m\n' "$*"; }
ok()  { printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m✖ %s\033[0m\n' "$*" >&2; exit 1; }
run() { # run <logfile> cmd… — quiet unless it fails
  local logf="$1"; shift
  if ! "$@" >"$logf" 2>&1; then tail -40 "$logf"; die "failed: $*"; fi
}

# ---- Preflight ----
command -v xcodebuild >/dev/null || die "xcodebuild not found — install Xcode."
SIGN_ID="$(security find-identity -v -p codesigning | grep "Developer ID Application" | grep "($TEAM_ID)" \
  | head -1 | sed -E 's/^[^"]*"([^"]+)".*/\1/' || true)"
[[ -n "$SIGN_ID" ]] || die "No 'Developer ID Application' certificate for team $TEAM_ID in the keychain."
if [[ $DRY_RUN == 0 ]]; then
  [[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]] || die "Pass --notes <file>: what's new, one '- ' line per change."
  gh auth status >/dev/null 2>&1 || die "Sign in to GitHub first: gh auth login"
  [[ -z "$(git status --porcelain)" ]] || die "Commit your changes first: the release is built from HEAD."
  [[ -n "$(git branch -r --contains HEAD 2>/dev/null)" ]] || die "Push HEAD first: the release is tagged on it."
fi

rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR"
VERSION_ARGS=()
[[ -n "${MARKETING_VERSION:-}" ]] && VERSION_ARGS+=("MARKETING_VERSION=$MARKETING_VERSION")
[[ -n "${CURRENT_PROJECT_VERSION:-}" ]] && VERSION_ARGS+=("CURRENT_PROJECT_VERSION=$CURRENT_PROJECT_VERSION")

# ---- 1. Archive + export ----
log "Archiving…"
PACKAGES="$BUILD_DIR/SourcePackages"
run "$BUILD_DIR/archive.log" xcodebuild archive \
  -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
  -archivePath "$BUILD_DIR/$APP_NAME.xcarchive" -destination 'generic/platform=macOS' \
  -clonedSourcePackagesDirPath "$PACKAGES" -allowProvisioningUpdates \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM_ID" ${VERSION_ARGS[@]+"${VERSION_ARGS[@]}"}
cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
run "$BUILD_DIR/export.log" xcodebuild -exportArchive -archivePath "$BUILD_DIR/$APP_NAME.xcarchive" \
  -exportPath "$BUILD_DIR/export" -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" -allowProvisioningUpdates
APP="$BUILD_DIR/export/$APP_NAME.app"
[[ -d "$APP" ]] || die "Export produced no app (see $BUILD_DIR/export.log)."

# ---- 2. Sign ----
# The export signs Sparkle's framework and helpers; re-sign the app itself
# with the hardened runtime, then check everything inside verifies.
log "Signing…"
xattr -cr "$APP"
codesign --force --options runtime --timestamp \
  --entitlements "$ROOT/$APP_NAME/$APP_NAME.entitlements" --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP" || die "Signature check failed."
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")"
ok "$APP_NAME $VERSION ($BUILD) signed as $SIGN_ID"
if [[ $DRY_RUN == 0 ]] && git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
  die "Tag v$VERSION exists: bump MARKETING_VERSION and CURRENT_PROJECT_VERSION first."
fi

ZIP="$BUILD_DIR/$APP_NAME-$VERSION.zip"
zip_app() { rm -f "$ZIP"; ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"; }
zip_app

# ---- 3. Notarize (optional) ----
if [[ "${NOTARIZE:-0}" == 1 ]]; then
  log "Notarizing…"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$BUILD_DIR/notary.log"
  grep -q "status: Accepted" "$BUILD_DIR/notary.log" || die "Notarization was not accepted."
  xcrun stapler staple "$APP"
  zip_app
  ok "Notarized"
fi

# ---- 4. EdDSA signature for Sparkle ----
log "Signing the update…"
SIGN_UPDATE="$PACKAGES/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$SIGN_UPDATE" ]] || die "Sparkle's sign_update not found at $SIGN_UPDATE."
# Prints: sparkle:edSignature="…" length="…"
ED_ATTRS="$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$ZIP")"
[[ "$ED_ATTRS" == *edSignature=* ]] || die "sign_update gave no signature: $ED_ATTRS"
ok "Signed with the '$SPARKLE_ACCOUNT' key"

# ---- 5. appcast.xml ----
log "Writing appcast.xml…"
escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
if [[ -n "$NOTES_FILE" ]]; then
  NOTES_HTML="<ul>$(grep -E '^[-*] ' "$NOTES_FILE" | sed -E 's/^[-*] //' | escape | sed -E 's#^(.*)$#<li>\1</li>#' | tr -d '\n')</ul>"
else
  NOTES_HTML="<p>LayoutBuddy $VERSION</p>"
fi
DOWNLOAD_URL_BASE="${DOWNLOAD_URL_BASE:-https://github.com/$REPO/releases/download/v$VERSION}"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null || echo 14.0)"
cat > "$BUILD_DIR/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP_NAME</title>
    <item>
      <title>$APP_NAME $VERSION</title>
      <pubDate>$PUB_DATE</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES_HTML]]></description>
      <enclosure url="$DOWNLOAD_URL_BASE/$APP_NAME-$VERSION.zip" type="application/octet-stream" $ED_ATTRS/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$BUILD_DIR/appcast.xml" || die "appcast.xml is not valid XML."

# ---- 6. DMG for installing by hand ----
log "Building the DMG…"
STAGE="$BUILD_DIR/dmg"; mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
DMG="$BUILD_DIR/$APP_NAME-$VERSION.dmg"
run "$BUILD_DIR/dmg.log" hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
xattr -c "$DMG"
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
ok "DMG built"

if [[ $DRY_RUN == 1 ]]; then
  log "Dry run — nothing published. Built in $BUILD_DIR:"
  ls -1 "$ZIP" "$BUILD_DIR/appcast.xml" "$DMG"
  exit 0
fi

# ---- 7. Publish ----
log "Publishing GitHub Release v$VERSION…"
gh release create "v$VERSION" "$ZIP" "$BUILD_DIR/appcast.xml" "$DMG" \
  --repo "$REPO" --target "$(git rev-parse HEAD)" \
  --title "$APP_NAME $VERSION" --notes-file "$NOTES_FILE"
mkdir -p "$DIST_DIR"; cp -f "$DMG" "$DIST_DIR/"
log "✅ Published $APP_NAME $VERSION — installed copies will offer it within a day."
