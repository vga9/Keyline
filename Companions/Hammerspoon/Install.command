#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
print 'This package runs Lua inside Hammerspoon. Install only a package you trust.'
read 'answer?Install this module (disabled initially)? Type YES: '
[[ "$answer" == YES ]] || exit 0
./keyline-pointer install "$PWD" --accept-code
print 'Use Keyline settings/menu or ./keyline-pointer enable. See README for first-load setup if the host was already running without a local loading channel.'
read 'answer?Press Return to close: '
