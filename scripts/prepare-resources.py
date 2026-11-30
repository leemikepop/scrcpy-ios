#!/usr/bin/env python3
"""Fetch pinned Android-side services; never copy local configuration into the app."""
import hashlib
from pathlib import Path
import subprocess
import sys
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
if (ROOT / 'Resources/ThirdPartyNotices.txt').read_bytes() != (ROOT / 'THIRD_PARTY_NOTICES.md').read_bytes():
    raise SystemExit('Bundled third-party notices are stale; sync Resources/ThirdPartyNotices.txt from THIRD_PARTY_NOTICES.md before building.')
RESOURCES = ROOT / 'Resources'
RESOURCES.mkdir(exist_ok=True)
for localized in RESOURCES.glob('*.lproj/InfoPlist.strings'):
    if (ROOT / 'Sources/App' / localized.parent.name / localized.name).exists():
        raise SystemExit('Duplicate localized InfoPlist.strings in Resources and Sources/App: ' + localized.parent.name)

def fetch(url, expected, destination=None):
    if destination and destination.is_file():
        data = destination.read_bytes()
        if hashlib.sha256(data).hexdigest() == expected:
            return data
    with urllib.request.urlopen(url, timeout=60) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != expected:
        raise SystemExit('Service download SHA-256 mismatch')
    if destination:
        temporary = destination.with_suffix(destination.suffix + '.download')
        temporary.write_bytes(data)
        temporary.replace(destination)
    return data

fetch('https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-server-v5.0.1',
      '764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536', RESOURCES / 'scrcpy-server.jar')
# A DEX-only archive is loaded by the remote Android shell, never executed on iOS.
# The upstream release APK this DEX was extracted from is no longer published,
# so build it from the pinned MicServer.java source instead.
subprocess.run([sys.executable, str(ROOT / 'scripts' / 'build-microphone.py')], check=True)
print('Android services ready; binary resources remain ignored by Git.')
