#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
./keyline-pointer uninstall
read 'answer?Press Return to close: '
