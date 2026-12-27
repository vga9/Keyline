#!/bin/zsh
# Separate ad-hoc development artifact; never copies scripts into Keyline.app or edits the user's config.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
VERSION=1.1.2
OUT="${KEYLINE_POINTER_OUTPUT:-$ROOT/dist/Keyline-Pointer-Development-$VERSION}"
[[ ! -e "$OUT" ]] || { print -u2 "Output already exists: $OUT"; exit 1; }
swift build -c release --product KeylinePointerCLI
mkdir -p "$OUT"
cp Companions/Hammerspoon/LICENSE "$OUT/LICENSE"
cp .build/release/KeylinePointerCLI "$OUT/keyline-pointer"
strip -S "$OUT/keyline-pointer"
python3 Scripts/verify-binary-privacy.py "$OUT/keyline-pointer"
codesign --force --sign - --options runtime --timestamp=none "$OUT/keyline-pointer"
codesign --verify --strict "$OUT/keyline-pointer"
cp Companions/Hammerspoon/{module.lua,inputs.json,README.md,Hammerspoon-Codex.keyline.json,Install.command,Uninstall.command} "$OUT/"
chmod +x "$OUT/"*.command
DIGEST="$(shasum -a 256 "$OUT/module.lua" | awk '{print $1}')"
INPUT_DIGEST="$(shasum -a 256 "$OUT/inputs.json" | awk '{print $1}')"
printf '{"format":2,"identifier":"org.keyline.hammerspoon-pointer","version":"%s","sha256":"%s","inputsSHA256":"%s"}\n' "$VERSION" "$DIGEST" "$INPUT_DIGEST" > "$OUT/manifest.json"
# Verify without opening Hammerspoon or executing the Lua payload.
python3 Companions/Hammerspoon/verify-config.py "$OUT"
ditto -c -k --sequesterRsrc --keepParent "$OUT" "$OUT.zip"
shasum -a 256 "$OUT.zip" > "$OUT.zip.sha256"
print "Independent module (ad-hoc development candidate): $OUT.zip"
