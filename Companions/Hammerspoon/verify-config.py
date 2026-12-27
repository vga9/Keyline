#!/usr/bin/env python3
"""Check the standalone keyboard contract. No system input is generated."""
from pathlib import Path
import hashlib, json, re, sys
root = Path(__file__).resolve().parent
lua = (root / 'module.lua').read_text()
archive = json.loads((root / 'Hammerspoon-Codex.keyline.json').read_text())
scheme = archive['schemes'][0]
assert archive['version'] == 4 and not scheme['enabled']
assert 'scheme' not in re.sub(r'--[^\n]*', '', lua).lower()
assert 'runtime-status' not in lua and 'eventSourceUserData' not in lua
groups=json.loads((root/'inputs.json').read_text())
assert [g['id'] for g in groups]==['functionKeys','hyper']
assert [i['keyCode'] for i in groups[0]['inputs']]==[105,107,113,106,64,79,80,90]
assert [i['keyCode'] for i in groups[1]['inputs']]==[34,40,38,37,32,31,16,4]
assert "readJSON('inputs.json')" in lua
assert 'hs.menubar' not in lua and 'setEnabled' not in lua
assert 'function M.shutdown()' in lua and 'controlProtocol=2' in lua
expected = {
    'chromecast': dict(zip(['03','04','05','06','07','0B','0E','0F'], [105,107,113,106,64,79,80,90])),
}
assert set(scheme['bindings']) == set(expected)
for remote, bindings in expected.items():
    for button, code in bindings.items():
        key = scheme['bindings'][remote][button]['shortcut']['_0']
        assert key['keyCode'] == code and key['flags'] == 0
if len(sys.argv) > 1:
    package = Path(sys.argv[1]); manifest = json.loads((package / 'manifest.json').read_text())
    assert manifest['version'] == re.search(r"local version = '([^']+)'", lua).group(1)
    assert manifest['identifier'] == 'org.keyline.hammerspoon-pointer' and manifest['format'] == 2
    assert manifest['sha256'] == hashlib.sha256((package / 'module.lua').read_bytes()).hexdigest()
    assert manifest['inputsSHA256'] == hashlib.sha256((package/'inputs.json').read_bytes()).hexdigest()
    assert (package / 'keyline-pointer').is_file()
print('PASS: independent function/hyper contract, 8 Google example bindings, no Keyline runtime or scheme dependency. Static check only.')
