#!/bin/zsh
# Read only this app's bounded permission-window records; no TCC/defaults/UI changes.
set -euo pipefail
out="${1:-$HOME/Desktop/Keyline-Window-Diagnostics.log}"
[[ "$out" == /* && ! -e "$out" && ! -L "$out" ]] || { print -u2 'Choose a new absolute output file.'; exit 1; }
umask 077
# noclobber also protects an output created between the check and redirection.
setopt noclobber
/usr/bin/log show --last 10m --style compact --predicate \
 'subsystem == "com.keyline.permissions" AND (category == "WindowSource" OR category == "FirstRun")' > "$out"
print 'Saved Keyline permission/window diagnostics. No keys, audio or screen contents were collected.'
