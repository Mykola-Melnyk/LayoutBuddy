# Self-updates (Sparkle)

Installed copies of LayoutBuddy check once a day for a newer version and
install it (asking first, unless "Download and install updates automatically"
is on in Settings → General). "Check for Updates…" in the menu checks now.

## How it fits together

- **Feed:** `SUFeedURL` in `Info.plist` is
  `https://github.com/Mykola-Melnyk/LayoutBuddy/releases/latest/download/appcast.xml`.
  GitHub redirects it to the `appcast.xml` attached to the newest release, so
  publishing a release is all an update takes — nothing is committed.
- **Trust:** every update zip is signed with an EdDSA key. The private key is
  in the login Keychain of the Mac that publishes (Keychain account
  `LayoutBuddy`); its public half is `SUPublicEDKey` in `Info.plist`. The app
  refuses an update without a valid signature. **Back the key up** — without
  it no further update can be published to installed copies:

  ```sh
  "$(find /tmp/LayoutBuddy-update -path '*Sparkle/bin/generate_keys' | head -1)" \
    --account LayoutBuddy -x ~/LayoutBuddy-sparkle-key.txt   # keep it somewhere safe
  ```

- **Code signing:** builds are signed with the Developer ID certificate
  (valid until 1 Feb 2027). Updates installed by Sparkle aren't quarantined,
  so they open without Gatekeeper's "Open Anyway" even when not notarized.

## Publishing an update

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (Xcode → target →
   General), commit, merge to `main`, push.
2. Write the release notes, one `- ` line per change, e.g. `notes.md`.
3. Run:

   ```sh
   Tools/publish-update.sh --notes notes.md
   ```

   It builds, signs, zips, signs the zip for Sparkle, writes `appcast.xml`,
   builds a DMG (also copied to `dist/`), and creates GitHub Release
   `v<version>` with all three. `--dry-run` builds everything and publishes
   nothing; `NOTARIZE=1` notarizes too (needs a working `notarytool` profile).

## Trying an update without publishing it

```sh
S=/tmp/lb-try
BUILD_DIR=$S MARKETING_VERSION=9.9.9 CURRENT_PROJECT_VERSION=999 \
  DOWNLOAD_URL_BASE=http://127.0.0.1:8765 Tools/publish-update.sh --dry-run
(cd $S && python3 -m http.server 8765 --bind 127.0.0.1) &
defaults write mmelnyk.LayoutBuddy UpdateFeedURLOverride http://127.0.0.1:8765/appcast.xml
# restart LayoutBuddy, then "Check for Updates…"; afterwards:
defaults delete mmelnyk.LayoutBuddy UpdateFeedURLOverride
```

Sparkle only fetches over http(s), so a `file://` feed doesn't work.
