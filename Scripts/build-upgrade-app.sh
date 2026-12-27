#!/bin/zsh
# Builds a separately named candidate; does not install, launch, or change permissions.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
fail() { print -u2 -- "Upgrade build blocked: $1"; exit 1; }
reference="${KEYLINE_UPGRADE_REFERENCE_APP:-}"
signer="${KEYLINE_UPGRADE_SIGNER:-}"
app="${KEYLINE_UPGRADE_OUTPUT_APP:-}"
build="${KEYLINE_UPGRADE_BUILD:-}"
[[ "$reference" == /* && -d "$reference/Contents" ]] || fail 'an explicitly approved reference app is required'
[[ "$signer" == /* && -f "$signer" && -x "$signer" ]] || fail 'an explicitly approved external signer is required'
[[ "$app" == /* && "${app:e}" == app && -d "${app:h}" ]] || fail 'an absolute output .app in an existing directory is required'
[[ ! -e "$app" && ! -L "$app" ]] || fail 'refusing to replace an existing bundle'
[[ "${app:A}" != /Applications/* && "${app:A}" != "$HOME"/Applications/* ]] || fail 'output must be in a staging directory, not an application install directory'
zsh Scripts/verify-upgrade-identity.sh "$reference" "$reference" || fail 'reference signature is not eligible'
python3 - "$reference/Contents/Info.plist" Packaging/Info.plist "$build" <<'PY' || fail 'invalid build inputs'
import plistlib, re, sys

def version(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', value):
        raise SystemExit('Expected a numeric CFBundleVersion with up to three components.')
    return tuple(map(int, (value + '.0.0').split('.')[:3]))

with open(sys.argv[1], 'rb') as source:
    reference = plistlib.load(source)
with open(sys.argv[2], 'rb') as source:
    candidate = plistlib.load(source)
if not reference.get('CFBundleIdentifier') or reference['CFBundleIdentifier'] != candidate.get('CFBundleIdentifier'):
    raise SystemExit('Source and reference bundle identifiers differ.')
if version(sys.argv[3]) <= version(reference.get('CFBundleVersion')):
    raise SystemExit('The upgrade build number must be higher than the reference build number.')
PY
stage=$(mktemp -d "${app:h}/.keyline-upgrade.XXXXXXXX")
# Preserve a failed staging result for local investigation; never publish it as the output.
candidate="$stage/Keyline Upgrade.app"
KEYLINE_OUTPUT_APP="$candidate" zsh Scripts/build-keyline-app.sh
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$candidate/Contents/Info.plist"
# A separately maintained, user-authorized signer accepts the staged bundle as its only argument.
# Its stdout/stderr can contain private identity details: keep them out of shared build output.
"$signer" "$candidate" >"$stage/signing.log" 2>&1 || fail 'external signer failed; inspect its log locally'
zsh Scripts/verify-upgrade-identity.sh "$reference" "$candidate" || fail 'signed bundle does not pass upgrade identity preflight'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$candidate/Contents/Info.plist")" == "$build" ]] || fail 'signed bundle build changed unexpectedly'
[[ ! -e "$app" && ! -L "$app" ]] || fail 'output already exists'
mv -n "$candidate" "$app"
[[ ! -e "$candidate" ]] || fail 'output already exists; candidate was not moved'
print "Built upgrade candidate (not installed or launched; notarization and TCC still unverified): $app"
