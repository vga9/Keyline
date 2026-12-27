#!/usr/bin/env python3
"""Assemble Keyline's resource-only pointer module, without Hammerspoon or its CLI."""
from hashlib import sha256
from pathlib import Path
import json
import re
import shutil
import sys

source, output = map(Path, sys.argv[1:])
module = (source / 'module.lua').read_bytes()
inputs = (source / 'inputs.json').read_bytes()
version, = re.findall(rb"^local version = '([0-9]+\.[0-9]+\.[0-9]+)'$", module, re.MULTILINE)
manifest = {
    'format': 2, 'identifier': 'org.keyline.hammerspoon-pointer', 'version': version.decode('ascii'),
    'sha256': sha256(module).hexdigest(), 'inputsSHA256': sha256(inputs).hexdigest(),
}
output.mkdir()
(output / 'module.lua').write_bytes(module)
(output / 'inputs.json').write_bytes(inputs)
(output / 'manifest.json').write_text(json.dumps(manifest, sort_keys=True) + '\n', encoding='utf-8')
shutil.copyfile(source / 'LICENSE', output / 'LICENSE')
