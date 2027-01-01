#!/bin/zsh
# Package an already signed Keyline release candidate matching the repository
# VERSION and Packaging/Info.plist as the single stable ZIP Keyline.zip.
# Verifies the bundle, rejects signing secrets/debug artifacts in the archive,
# and records metadata.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
fail() { print -u2 -- "Candidate packaging rejected: $1"; exit 1; }
APP="${1:-}"
OUT_DIR="${2:-$ROOT/dist/Keyline-package}"
ZIP_NAME="Keyline.zip"
[[ "$APP" == /* && -d "$APP/Contents" && "$APP" == *.app ]] || fail 'pass an absolute signed .app path'
[[ ! -e "$OUT_DIR/$ZIP_NAME" ]] || fail "refusing to overwrite $OUT_DIR/$ZIP_NAME"

python3 Scripts/verify-hid-helper-bundle.py "$APP" || fail 'bundle verification failed'
/usr/bin/codesign --verify --deep --strict "$APP" || fail 'codesign verification failed'
plutil -lint "$APP/Contents/Info.plist" >/dev/null || fail 'invalid Info.plist'
plutil -lint "$APP/Contents/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist" >/dev/null || fail 'invalid daemon plist'

short_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
build_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")
expected_short=$(/usr/bin/tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null) || expected_short=""
expected_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Packaging/Info.plist" 2>/dev/null) || expected_build=""
[[ -n "$expected_short" && "$short_version" == "$expected_short" ]] || fail "unexpected CFBundleShortVersionString: $short_version"
[[ -n "$expected_build" && "$build_version" == "$expected_build" ]] || fail "unexpected CFBundleVersion: $build_version"
[[ "$bundle_id" == "local.keyline.mac" ]] || fail "unexpected CFBundleIdentifier: $bundle_id"

/bin/mkdir -p "$OUT_DIR"
ZIP="$OUT_DIR/$ZIP_NAME"
TMP_ZIP="${ZIP}.tmp.$$"
trap '/bin/rm -f -- "$TMP_ZIP"' EXIT INT TERM
app_name="${APP:t}"
app_parent="${APP:h}"
(
  cd "$app_parent"
  COPYFILE_DISABLE=1 /usr/bin/zip -r -X -q "$TMP_ZIP" "$app_name" \
    -x '*.DS_Store' -x '*/._*' -x '*.keychain-password*' -x '*.keychain-db*' \
    -x '*.keychain' -x '*.keychain-*' \
    -x '*.p12' -x '*.pem' -x '*.key' -x '*.log'
) || fail 'zip creation failed'
unzip -tq "$TMP_ZIP" >/dev/null || fail 'zip integrity check failed'

entries=$(unzip -Z1 "$TMP_ZIP")
for forbidden in '.DS_Store' '/._' '.keychain-password' '.keychain-db' '.keychain' '.p12' '.pem' \
                 'LocalSigning' 'keyline-hid-helper-install.sh' '.swift' 'signing.log'; do
  if print -r -- "$entries" | /usr/bin/grep -Fq -- "$forbidden"; then
    fail "archive contains forbidden entry pattern: $forbidden"
  fi
done

CHECK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/keyline-zip-check.XXXXXXXX")
cleanup_check() { /bin/rm -rf -- "$CHECK_DIR"; }
trap 'cleanup_check; /bin/rm -f -- "$TMP_ZIP"' EXIT INT TERM
/usr/bin/ditto -x -k "$TMP_ZIP" "$CHECK_DIR" || fail 'zip extraction check failed'
diff -qr "$APP" "$CHECK_DIR/$app_name" >/dev/null || fail 'zip contents differ from signed app'
python3 Scripts/verify-hid-helper-bundle.py "$CHECK_DIR/$app_name" >/dev/null || fail 'unpacked bundle verification failed'

/bin/mv -n "$TMP_ZIP" "$ZIP" || fail 'final zip move failed'
chmod 644 "$ZIP"
size=$(stat -f '%z' "$ZIP")
sha=$(shasum -a 256 "$ZIP" | awk '{print $1}')
helper_cdhash=$(/usr/bin/codesign -dv --verbose=4 "$APP/Contents/MacOS/KeylineHIDHelper" 2>&1 | sed -n 's/^CDHash=//p' | head -1)
app_cdhash=$(/usr/bin/codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^CDHash=//p' | head -1)
info_file="$OUT_DIR/candidate-release.txt"
cat > "$info_file" <<EOF
candidate=Keyline
shortVersion=$short_version
build=$build_version
bundleIdentifier=$bundle_id
architecture=arm64
zip=$ZIP
size=$size
sha256=$sha
appCDHash=$app_cdhash
helperCDHash=$helper_cdhash
notarized=no
installed=no
EOF
print "PACKAGED $ZIP"
print "SIZE $size"
print "SHA256 $sha"
print "INFO $info_file"
