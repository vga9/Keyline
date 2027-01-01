#!/usr/bin/env python3
"""Verify the embedded root helper/installer payload and local self-signed identity."""
from pathlib import Path
import os
import plistlib
import re
import subprocess
import sys

if len(sys.argv) != 2:
    raise SystemExit("Usage: verify-hid-helper-bundle.py /absolute/path/Keyline.app")
identity_name = os.environ.get("KEYLINE_SIGNING_IDENTITY") or "KeylineLocalSigning"
app = Path(sys.argv[1])
contents = app / "Contents"
helper = contents / "MacOS" / "KeylineHIDHelper"
installer = contents / "MacOS" / "KeylineHIDHelperInstall"
launch_daemon = contents / "Library" / "LaunchDaemons" / "local.keyline.mac.hid-helper.plist"
legacy_script = contents / "Resources" / "keyline-hid-helper-install.sh"
repo = Path(__file__).resolve().parents[1]

if not (contents / "Info.plist").is_file():
    raise SystemExit("Not an app bundle")
info = plistlib.loads((contents / "Info.plist").read_bytes())
if info.get("CFBundleIdentifier") != "local.keyline.mac":
    raise SystemExit("Unexpected app bundle identifier")
expected_short_version = (repo / "VERSION").read_text().strip()
repo_info = plistlib.loads((repo / "Packaging/Info.plist").read_bytes())
if str(repo_info.get("CFBundleShortVersionString", "")) != expected_short_version:
    raise SystemExit("VERSION and Packaging/Info.plist short versions differ")
if str(info.get("CFBundleShortVersionString", "")) != expected_short_version:
    raise SystemExit("Unexpected candidate short version string")
if str(info.get("CFBundleVersion", "")) != str(repo_info.get("CFBundleVersion", "")):
    raise SystemExit("Unexpected candidate build version")
if not helper.is_file() or helper.is_symlink() or not (helper.stat().st_mode & 0o111):
    raise SystemExit("Missing executable helper at Contents/MacOS/KeylineHIDHelper")
if not installer.is_file() or installer.is_symlink() or not (installer.stat().st_mode & 0o111):
    raise SystemExit("Missing executable installer at Contents/MacOS/KeylineHIDHelperInstall")
if legacy_script.exists():
    raise SystemExit("Mutable shell installer must not be bundled in the app")
if not launch_daemon.is_file() or launch_daemon.is_symlink():
    raise SystemExit("Missing embedded LaunchDaemons plist")
if launch_daemon.read_bytes() != (repo / "Packaging/local.keyline.mac.hid-helper.plist").read_bytes():
    raise SystemExit("Embedded daemon plist differs from the fixed Packaging template")

plist = plistlib.loads(launch_daemon.read_bytes())
expected = {
    "Label": "local.keyline.mac.hid-helper",
    "Program": "/Library/PrivilegedHelperTools/local.keyline.mac.hid-helper",
    "MachServices": {"local.keyline.mac.hid-helper": True},
}
for key, value in expected.items():
    if plist.get(key) != value:
        raise SystemExit(f"Unexpected daemon plist {key}: {plist.get(key)!r}")
if set(plist) != {"Label", "Program", "MachServices"}:
    raise SystemExit(f"Unexpected daemon plist keys: {sorted(plist)}")

# Version constant and packaged bundle build number must stay in sync.
protocol_source = (repo / "Sources/KeylineHIDProtocol/HIDHelperProtocol.swift").read_text()
match = re.search(r'helperVersion\s*=\s*"([0-9]+(?:\.[0-9]+){0,2})"', protocol_source)
if not match or match.group(1) != str(info.get("CFBundleVersion")):
    raise SystemExit("HIDHelperConstants.helperVersion must match Packaging/Info.plist CFBundleVersion")
build_version = str(info.get("CFBundleVersion"))
marker_match = re.search(r'helperVersionMarker\s*=\s*"KEYLINE_HID_HELPER_VERSION=([^"]+)"', protocol_source)
if not marker_match or marker_match.group(1) != build_version:
    raise SystemExit("HIDHelperConstants.helperVersionMarker must match CFBundleVersion")
helper_bytes = helper.read_bytes()


def first_embedded_version(data: bytes):
    """Mirror HIDHelperBinaryIdentity.embeddedVersion: scan every prefix
    occurrence and return the first valid bounded numeric version, so a bare
    prefix constant followed by NUL cannot mask the real build marker."""
    prefix = b"KEYLINE_HID_HELPER_VERSION="
    start = 0
    while True:
        index = data.find(prefix, start)
        if index < 0:
            return None
        value_start = index + len(prefix)
        end = value_start
        limit = min(len(data), end + 32)
        while end < limit and (48 <= data[end] <= 57 or data[end] == 46):
            end += 1
        value = data[value_start:end].decode("ascii", "replace")
        parts = value.split(".")
        if (value and len(value) <= 32 and 1 <= len(parts) <= 3
                and all(part.isascii() and part.isdigit() and 1 <= len(part) <= 9
                        and (len(part) == 1 or not part.startswith("0")) for part in parts)):
            return value
        start = index + 1


if first_embedded_version(helper_bytes) != build_version:
    raise SystemExit("Helper binary is missing its embedded version build marker")
if helper_bytes[:4] != bytes([0xCF, 0xFA, 0xED, 0xFE]) or helper_bytes[4:8] != bytes([0x0C, 0x00, 0x00, 0x01]):
    raise SystemExit("Helper binary is not a little-endian arm64 Mach-O executable")
if "Contents/Resources/keyline-hid-helper-install.sh" in (
    repo / "Sources/Keyline/KeylineHIDHelperIntegration.swift"
).read_text():
    raise SystemExit("App integration still references the retired shell installer")

subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(helper)], check=True)
subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(installer)], check=True)


def details(path):
    return subprocess.check_output(
        ["/usr/bin/codesign", "-dv", "--verbose=4", str(path)],
        stderr=subprocess.STDOUT,
    ).decode("utf-8", "replace")


def designated(path):
    output = subprocess.check_output(
        ["/usr/bin/codesign", "-d", "-r-", str(path)],
        stderr=subprocess.STDOUT,
    ).decode("utf-8", "replace")
    line = next((line for line in output.splitlines() if line.startswith("designated =>")), "")
    return line.split("designated =>", 1)[1].strip() if line else ""


def entitlements(path):
    output = subprocess.run(
        ["/usr/bin/codesign", "-d", "--entitlements", ":-", str(path)],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
    ).stdout
    if not output.strip():
        return {}
    try:
        return plistlib.loads(output)
    except Exception:
        return {"invalid": True}


helper_details = details(helper)
installer_details = details(installer)
app_details = details(app)
identifiers = {
    "helper": ("local.keyline.mac.hid-helper", helper_details, helper),
    "installer": ("local.keyline.mac.hid-helper-install", installer_details, installer),
    "app": ("local.keyline.mac", app_details, app),
}
for label, (identifier, text, _) in identifiers.items():
    if f"Identifier={identifier}" not in text:
        raise SystemExit(f"{label} signing identifier is not {identifier}")
    if "Signature=adhoc" in text:
        raise SystemExit(f"{label} is ad-hoc; Plan 1 build requires the local self-signed identity")
    if not any(line.strip() == f"Authority={identity_name}" for line in text.splitlines()):
        raise SystemExit(f"{label} is not signed by the local {identity_name} identity")

requirements = {}
for label, (identifier, _, path) in identifiers.items():
    req = designated(path)
    if not req:
        raise SystemExit(f"Missing designated requirement for {label}")
    escaped = re.escape(identifier).replace(r"\-", "-")
    if not re.search(rf'identifier\s+"?{escaped}"?\s+and', req):
        raise SystemExit(f"{label} designated requirement has unexpected identifier: {req}")
    if "cdhash" in req.lower():
        raise SystemExit(f"{label} designated requirement uses unstable cdhash: {req}")
    hash_match = re.search(r'certificate (?:root|leaf)\s*=\s*H"([0-9a-fA-F]{40})"', req)
    if not hash_match:
        raise SystemExit(f"{label} designated requirement is not certificate-pinned: {req}")
    requirements[label] = (req, identifier, hash_match.group(1).lower())

cert_hashes = {value[2] for value in requirements.values()}
if len(cert_hashes) != 1:
    raise SystemExit("App, helper and installer designated requirements are not pinned to the same certificate")
cert_sha1 = next(iter(cert_hashes)).upper()
for label, (identifier, _, path) in identifiers.items():
    runtime_req = f'identifier "{identifier}" and certificate leaf = H"{cert_sha1}"'
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", f"={runtime_req}", str(path)], check=True)
    for other_label, (other_identifier, _, other_path) in identifiers.items():
        if other_label == label:
            continue
        other_req = f'identifier "{other_identifier}" and certificate leaf = H"{cert_sha1}"'
        if subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", f"={other_req}", str(path)],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            raise SystemExit(f"{label} unexpectedly satisfies the {other_label}-only requirement")

if entitlements(app) != {"com.apple.security.device.audio-input": True}:
    raise SystemExit("Unexpected app entitlements; only audio-input is allowed")
if entitlements(helper) or entitlements(installer):
    raise SystemExit("Helper and privileged installer must have no entitlements")

print(
    "PASS: embedded helper/installer, fixed daemon plist, build marker/version, local self-signed identity "
    f"and cross-identity requirements verified (certificate SHA-1 {cert_sha1}; not notarized, no daemon loaded)."
)
