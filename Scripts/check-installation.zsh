#!/bin/zsh
# Read-only distribution preflight. Does not launch Keyline, request permissions,
# contact hardware, change routes, remove files, or disable macOS protections.
set -eu
if [[ "${1:-}" == --help ]]; then
  print 'Usage: zsh Scripts/check-installation.zsh [/absolute/path/Keyline.app]'
  print 'Read-only. Exit 0: package/platform/Gatekeeper pass; 1: blocked; 2: invalid invocation.'
  exit 0
fi
(( $# <= 1 )) || { print -u2 'Expected at most one application path'; exit 2; }
app="${1:-/Applications/Keyline.app}"
[[ "$app" == /* && -d "$app/Contents" && -f "$app/Contents/Info.plist" ]] || {
  print -u2 'Application not found: pass an absolute path to an extracted Keyline.app'; exit 2
}
blocked=0
print 'Keyline installation preflight (read-only)'
arch=$(/usr/bin/uname -m)
version=$(/usr/bin/sw_vers -productVersion)
major="${version%%.*}"; rest="${version#*.}"; minor="${rest%%.*}"
if [[ "$arch" == arm64 ]] && (( major > 14 || (major == 14 && minor >= 2) )); then
  print 'Platform: PASS (Apple silicon, macOS 14.2+)'
else
  print 'Platform: BLOCKED (requires Apple silicon and macOS 14.2+)'; blocked=1
fi
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist" 2>/dev/null || true)
if [[ "$identifier" == local.keyline.mac && "$build" == <-> ]]; then
  print "Package: Keyline build $build"
else
  print 'Package: BLOCKED (unexpected identifier or build)'; blocked=1
fi
if /usr/bin/codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
  print 'Signature integrity: PASS (not proof of publisher trust or notarization)'
else
  print 'Signature integrity: BLOCKED'; blocked=1
fi
if /usr/sbin/spctl --assess --type execute "$app" >/dev/null 2>&1; then
  print 'Gatekeeper on this Mac: PASS (not proof of clean-Mac acceptance)'
else
  print 'Gatekeeper on this Mac: BLOCKED (do not disable system protections)'; blocked=1
fi
if [[ -d /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver ]]; then
  print 'BlackHole 2ch files: present (device availability and format not tested)'
else
  print 'BlackHole 2ch files: absent (optional; needed only for remote microphone forwarding)'
fi
print 'Permissions, Bluetooth pairing, key response and audio lifecycle: require in-app/physical acceptance.'
print 'No permissions, defaults, devices, routes or user files were changed.'
exit $blocked
