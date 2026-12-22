#!/usr/bin/env python3
"""Locate a valid Xcode provisioning profile (with increased-memory-limit) and signing identity."""
from __future__ import annotations

import datetime
import hashlib
import plistlib
import subprocess
import sys
from pathlib import Path

if len(sys.argv) < 3:
    sys.exit("Usage: find_signing.py BUNDLE_ID IPAD_UDID")

bundle, udid = sys.argv[1], sys.argv[2]
folders = [
    Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    Path.home() / "Library/MobileDevice/Provisioning Profiles",
]
identities = subprocess.run(
    ["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True
).stdout
keychain = {
    line.split()[1]
    for line in identities.splitlines()
    if line.strip()[:2].rstrip(")").isdigit()
}
memory_key = "com.apple.developer.kernel.increased-memory-limit"
reasons = set()
now = datetime.datetime.now(datetime.timezone.utc)

profiles = sorted(
    (p for f in folders if f.is_dir() for p in f.glob("*.mobileprovision")),
    key=lambda p: p.stat().st_mtime,
    reverse=True,
)
for prof in profiles:
    try:
        data = plistlib.loads(
            subprocess.check_output(["security", "cms", "-D", "-i", str(prof)], stderr=subprocess.DEVNULL)
        )
    except Exception:
        continue
    team = data.get("TeamIdentifier", [""])[0]
    ent = data.get("Entitlements", {})
    app_id = ent.get("application-identifier", "")
    if app_id not in (f"{team}.{bundle}", f"{team}.*"):
        continue
    exp = data["ExpirationDate"]
    if exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    if exp < now:
        reasons.add(f"profile for {bundle} expired")
        continue
    if not ent.get(memory_key):
        reasons.add("profile missing Increased Memory Limit capability (enable in Xcode Signing & Capabilities)")
        continue
    if udid not in data.get("ProvisionedDevices", []) and not data.get("ProvisionsAllDevices"):
        reasons.add(f"iPad {udid} not registered in profile")
        continue
    for cert in data.get("DeveloperCertificates", []):
        sha1 = hashlib.sha1(cert).hexdigest().upper()
        if sha1 in keychain:
            print(prof)
            print(sha1)
            sys.exit(0)
    reasons.add("matching signing certificate not in keychain")

msg = "; ".join(sorted(reasons)) if reasons else f"no provisioning profile found for {bundle}"
print(f"No usable signing setup for {bundle}: {msg}", file=sys.stderr)
sys.exit(1)
