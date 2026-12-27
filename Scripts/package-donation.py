#!/usr/bin/env python3
"""Package only the explicit local donation resource; never add a remote checkout."""
import pathlib
import plistlib
import re
import shutil
import sys

source, destination = map(pathlib.Path, sys.argv[1:])
config = source / "Donation.plist"
if config.is_symlink() or not config.is_file() or config.stat().st_size > 16_384:
    raise SystemExit("Invalid donation configuration")
value = plistlib.loads(config.read_bytes())
name = value.get("weChatQRCodeFile")
if not isinstance(name, str):
    raise SystemExit("Missing weChatQRCodeFile")
if name:
    image = source / name
    if (not re.fullmatch(r"[A-Za-z0-9_-]+\.(png|jpg|jpeg)", name, re.I)
            or image.is_symlink() or not image.is_file() or image.stat().st_size > 5 * 1024 * 1024):
        raise SystemExit("Donation image must be an existing local PNG/JPEG no larger than 5 MB")
    # Decoder validation without opening a UI or processing a payment.
    import subprocess
    result = subprocess.run(["/usr/bin/sips", "-g", "format", "-g", "pixelWidth", "-g", "pixelHeight", str(image)], capture_output=True, text=True)
    dimensions = [re.search(rf"{key}: ([0-9]+)\b", result.stdout) for key in ["pixelWidth", "pixelHeight"]]
    if (result.returncode or not re.search(r"format: (png|jpeg)\b", result.stdout)
            or not all(match and 0 < int(match[1]) <= 8192 for match in dimensions)):
        raise SystemExit("Invalid donation image data")
destination.mkdir(parents=True, exist_ok=True)
shutil.copyfile(config, destination / config.name)
if name:
    shutil.copyfile(source / name, destination / name)
print("Donation resources: local QR configured" if name else "Donation resources: explicit unconfigured placeholder")
