#!/bin/zsh
# Read-only. Never prints the signing identity or designated requirements.
set -euo pipefail
fail() { print -u2 -- "Upgrade identity rejected: $1"; exit 1; }
[[ $# == 2 ]] || fail 'expected an approved reference and a candidate app'
reference=$1
candidate=$2
bundle_id() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null; }
requirement() { /usr/bin/codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
teams=()
for app in "$reference" "$candidate"; do
  [[ "$app" == /* && -d "$app/Contents" ]] || fail 'expected absolute paths to existing app bundles'
  /usr/bin/codesign --verify --deep --strict "$app" >/dev/null 2>&1 || fail 'invalid bundle signature'
  details=$(/usr/bin/codesign -dv --verbose=4 "$app" 2>&1) || fail 'signature details unavailable'
  [[ "$details" != *'Signature=adhoc'* ]] || fail 'ad-hoc signatures are not eligible for upgrade'
  team=$(printf '%s\n' "$details" | sed -n 's/^TeamIdentifier=//p')
  [[ -n "$team" && "$team" != 'not set' ]] || fail 'missing certificate team'
  teams+=("$team")
done
[[ "${teams[1]}" == "${teams[2]}" ]] || fail 'certificate teams differ'
ref_id=$(bundle_id "$reference") || fail 'missing reference bundle identifier'
candidate_id=$(bundle_id "$candidate") || fail 'missing candidate bundle identifier'
[[ -n "$ref_id" && "$ref_id" == "$candidate_id" ]] || fail 'bundle identifiers differ'
ref_requirement=$(requirement "$reference") || fail 'reference requirement unavailable'
candidate_requirement=$(requirement "$candidate") || fail 'candidate requirement unavailable'
[[ -n "$ref_requirement" && -n "$candidate_requirement" ]] || fail 'missing designated requirement'
/usr/bin/codesign --verify --strict -R "=$ref_requirement" "$candidate" >/dev/null 2>&1 || fail 'candidate does not satisfy the reference requirement'
/usr/bin/codesign --verify --strict -R "=$candidate_requirement" "$reference" >/dev/null 2>&1 || fail 'reference does not satisfy the candidate requirement'
print 'Upgrade identity preflight passed (not a TCC, Gatekeeper, or notarization check).'
