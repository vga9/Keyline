#!/usr/bin/env python3
"""Guard keyboard core isolation, not the optional module's legitimate settings host."""
from pathlib import Path
import sys
root=Path(__file__).resolve().parents[1]
errors=[]
for path in (root/'Sources').rglob('*.swift'):
    text=path.read_text()
    if any(word in text for word in ['mouseKeysCodes', 'pointerControl', 'searchAliases(for:', 'Mouse Keys', '鼠标键']):
        errors.append(f'retired system Mouse Keys integration: {path.relative_to(root)}')
    if path.parent.name in ['KeylinePointerModule', 'KeylinePointerCLI'] or path.name in ['PointerModuleSettingsView.swift', 'OptionalDependencyLink.swift', 'OptionalPointerHostInstaller.swift']:
        continue
    if any(word in text.lower() for word in ['hammerspoon', 'keylinepointermodule', 'keyline-pointer', 'pointerconfiguration']):
        errors.append(f'pointer module leaked into keyboard/runtime core: {path.relative_to(root)}')
for path in (root/'Packaging').rglob('*.strings'):
    if '鼠标键' in path.read_text() or 'Mouse Keys' in path.read_text():
        errors.append(f'retired Mouse Keys UI text: {path.relative_to(root)}')
# The optional host gets exactly the owned Lua resource package; never an upstream app or driver.
if len(sys.argv)>1:
    import hashlib, json
    bundle=Path(sys.argv[1])
    resources=bundle/'Contents/Resources'
    pointer=resources/'KeylinePointer'
    if not (bundle/'Contents/Info.plist').is_file(): errors.append('not an app bundle')
    expected={'manifest.json', 'module.lua', 'inputs.json', 'LICENSE'}
    if not pointer.is_dir() or {p.name for p in pointer.iterdir()} != expected:
        errors.append('missing or unexpected bundled pointer resources')
    else:
        manifest=json.loads((pointer/'manifest.json').read_text())
        for name, key in [('module.lua', 'sha256'), ('inputs.json', 'inputsSHA256')]:
            if manifest.get(key) != hashlib.sha256((pointer/name).read_bytes()).hexdigest():
                errors.append(f'bundled pointer checksum mismatch: {name}')
    for path in resources.rglob('*'):
        if path.suffix in {'.app', '.driver', '.pkg'} or path.name=='keyline-pointer' or (path.suffix=='.lua' and path != pointer/'module.lua'):
            errors.append(f'unexpected upstream/standalone payload: {path}')
if errors: raise SystemExit('\n'.join(errors))
print('PASS: pointer lifecycle stays outside keyboard core; only the owned optional resource payload is allowed.')
