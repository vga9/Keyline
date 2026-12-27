#!/bin/zsh
# Local app only: no driver build, installer, network SDK, launch, or system changes.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
APP="${KEYLINE_OUTPUT_APP:-$ROOT/dist/Keyline Development.app}"
[[ "$APP" == /* && "${APP:e}" == app ]] || { print -u2 'Output must be an absolute .app path.'; exit 1; }
if [[ -e "$APP" || -L "$APP" ]]; then
  print -u2 "Refusing to overwrite $APP. Move the old build aside first."
  exit 1
fi

# Plan 1 distribution builds always use the local long-lived self-signed
# identity so Keyline.app and KeylineHIDHelper share one stable certificate
# leaf and designated requirement. There is no ad-hoc fallback here.
SIGNING_DIR="${KEYLINE_SIGNING_DIR:-$HOME/Library/Application Support/Keyline/LocalSigning}"
# Keychain Access may save the keychain as `<name>.keychain-db` or
# `<name>.keychain` depending on macOS version; accept either actual file and
# prefer `.keychain-db` when both exist. An explicit env override always wins.
DEFAULT_KEYCHAIN_DB="$SIGNING_DIR/KeylineLocalSigning.keychain-db"
DEFAULT_KEYCHAIN_LEGACY="$SIGNING_DIR/KeylineLocalSigning.keychain"
if [[ -n "${KEYLINE_SIGNING_KEYCHAIN:-}" ]]; then
  KEYCHAIN="$KEYLINE_SIGNING_KEYCHAIN"
elif [[ -f "$DEFAULT_KEYCHAIN_DB" && -f "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
  print -u2 "WARNING: both $DEFAULT_KEYCHAIN_DB and $DEFAULT_KEYCHAIN_LEGACY exist; using $KEYCHAIN."
elif [[ -f "$DEFAULT_KEYCHAIN_DB" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
elif [[ -f "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_LEGACY"
else
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
fi
IDENTITY="${KEYLINE_SIGNING_IDENTITY:-KeylineLocalSigning}"
if [[ ! -f "$KEYCHAIN" ]]; then
  print -u2 "Missing local signing identity. Create it once with:"
  print -u2 "  zsh Scripts/keyline-local-signing.sh create"
  exit 1
fi
previous_keychains=()
restore_keychains() {
  if (( ${#previous_keychains[@]} > 0 )); then
    /usr/bin/security list-keychains -d user -s "${previous_keychains[@]}" >/dev/null 2>&1 || true
  fi
  /usr/bin/security lock-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
}
on_exit() {
  local rc=$?
  restore_keychains
  exit "$rc"
}
trap on_exit EXIT
trap 'restore_keychains; exit 130' INT
trap 'restore_keychains; exit 143' TERM
# Interactive-only keychain unlock: this script never accepts, reads, writes or
# passes the keychain password (no password file, no environment password mode,
# no stdin/argv secret). If the keychain is locked, unlock it interactively
# beforehand (Keychain Access or `security unlock-keychain "$KEYCHAIN"` in a
# terminal) or let codesign request interactive keychain/item authorization.
# The keychain is ALWAYS locked again on exit (success/failure/INT/TERM),
# including sessions where the owner unlocked it interactively beforehand.
initial_lock_state="unknown"
if /usr/bin/security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1; then
  initial_lock_state="unlocked-or-readable"
else
  initial_lock_state="locked"
  print -u2 "Local signing keychain appears locked; codesign will request interactive keychain/item authorization."
  print -u2 "If needed, unlock it interactively first (Keychain Access or: security unlock-keychain \"$KEYCHAIN\"); no password argument is accepted."
fi
CERT_PEM="$(/usr/bin/security find-certificate -c "$IDENTITY" -p "$KEYCHAIN" 2>/dev/null)" || {
  print -u2 "Local signing identity '$IDENTITY' not found in $KEYCHAIN"; exit 1
}
CERT_SHA1="$(/usr/bin/printf '%s' "$CERT_PEM" | /usr/bin/openssl x509 -noout -fingerprint -sha1 2>/dev/null \
  | /usr/bin/sed 's/.*=//; s/://g' | /usr/bin/tr '[:lower:]' '[:upper:]')"
[[ ${#CERT_SHA1} == 40 ]] || { print -u2 'Could not read local signing certificate fingerprint.'; exit 1; }
# codesign resolves identities from the keychain search list; add the local
# keychain for this build and restore the previous list on exit.
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line#\"}"
  line="${line%\"}"
  [[ -n "$line" ]] && previous_keychains+=("$line")
done < <(/usr/bin/security list-keychains -d user)
/usr/bin/security list-keychains -d user -s "$KEYCHAIN" "${previous_keychains[@]}" >/dev/null

# Opt-in local validation only. Normal builds omit fixture taps and test entry points.
if [[ "${KEYLINE_RECORDING_VALIDATION:-0}" == 1 ]]; then
  swift build -c release --product Keyline -Xswiftc -DRECORDING_VALIDATION
else
  swift build -c release --product Keyline
fi
swift build -c release --product KeylineHIDHelper
swift build -c release --product KeylineHIDHelperInstall
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"
cp .build/release/Keyline "$APP/Contents/MacOS/Keyline"
cp .build/release/KeylineHIDHelper "$APP/Contents/MacOS/KeylineHIDHelper"
cp .build/release/KeylineHIDHelperInstall "$APP/Contents/MacOS/KeylineHIDHelperInstall"
chmod 755 "$APP/Contents/MacOS/KeylineHIDHelperInstall"
cp Packaging/local.keyline.mac.hid-helper.plist "$APP/Contents/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist"
# Remove Swift object/source debug maps before signing any distributable bundle.
strip -S "$APP/Contents/MacOS/Keyline"
strip -S "$APP/Contents/MacOS/KeylineHIDHelper"
strip -S "$APP/Contents/MacOS/KeylineHIDHelperInstall"
python3 Scripts/verify-binary-privacy.py "$APP/Contents/MacOS/Keyline" "$APP/Contents/MacOS/KeylineHIDHelper" "$APP/Contents/MacOS/KeylineHIDHelperInstall"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/LICENSE"
for localization in Packaging/*.lproj; do
  ditto "$localization" "$APP/Contents/Resources/${localization:t}"
done
python3 Scripts/package-bundled-pointer.py Companions/Hammerspoon "$APP/Contents/Resources/KeylinePointer"
# SVGs and native button regions come from the same geometry, not image textures.
.build/release/Keyline --export-remote-artwork "$APP/Contents/Resources/RemoteArtwork"
# Donation is local presentation, never a remote commerce configuration.
python3 Scripts/package-donation.py "$ROOT/Resources/Donation" "$APP/Contents/Resources/Donation"
# The monochrome SVG is canonical; derive macOS raster/ICNS assets at build time.
sips -s format png "$ROOT/Design/Keyline/Keyline.svg" --out "$APP/Contents/Resources/KeylineLogo.png" >/dev/null
cp Design/Keyline/Keyline.svg "$APP/Contents/Resources/KeylineLogo.svg"
# Package existing artwork into the standard macOS icon format.
ICONSET="$ROOT/.build/Keyline.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$APP/Contents/Resources/KeylineLogo.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$APP/Contents/Resources/KeylineLogo.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Keyline.icns"

# Long-lived local self-signed identity: sign the embedded helper first, then
# the app. Both carry stable designated requirements pinned to this certificate,
# so TCC identity survives rebuilds and XPC can verify both directions.
/usr/bin/codesign --force --sign "$CERT_SHA1" --keychain "$KEYCHAIN" \
  --options runtime --timestamp=none \
  --identifier local.keyline.mac.hid-helper "$APP/Contents/MacOS/KeylineHIDHelper"
/usr/bin/codesign --verify --strict "$APP/Contents/MacOS/KeylineHIDHelper"
/usr/bin/codesign --force --sign "$CERT_SHA1" --keychain "$KEYCHAIN" \
  --options runtime --timestamp=none \
  --identifier local.keyline.mac.hid-helper-install "$APP/Contents/MacOS/KeylineHIDHelperInstall"
/usr/bin/codesign --verify --strict "$APP/Contents/MacOS/KeylineHIDHelperInstall"
/usr/bin/codesign --force --sign "$CERT_SHA1" --keychain "$KEYCHAIN" \
  --options runtime --timestamp=none \
  --identifier local.keyline.mac \
  --entitlements "$ROOT/Packaging/Keyline.entitlements" "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
python3 Scripts/verify-keyboard-only-boundary.py "$APP"
python3 Scripts/verify-hid-helper-bundle.py "$APP"
plutil -lint "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Library/LaunchDaemons/local.keyline.mac.hid-helper.plist"
print "Built (not installed or launched; local self-signed Plan 1 candidate with embedded helper; Gatekeeper still requires first-run Open Anyway; not notarized): $APP"
print "Local signing keychain is locked again on script exit (initial state: $initial_lock_state)."
