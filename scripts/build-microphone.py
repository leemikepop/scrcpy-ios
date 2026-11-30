#!/usr/bin/env python3
"""Build Resources/microphone-server.jar from the pinned, audited MicServer.java.

Upstream extracted a prebuilt DEX from the scrcpy-apk v1.0.0 release APK, but
that release asset is no longer published. This compiles the same entry class
(cn.felix021.scrcpy.MicServer) from source at the v1.0.0 commit instead.

Needs a JDK (javac) and an Android SDK (a platforms/android-*/android.jar and a
build-tools/*/d8). Set ANDROID_HOME or ANDROID_SDK_ROOT; JAVA_HOME is optional.
"""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parent.parent
COMMIT = '0a5b68d164e5aa8e91a46c09720a879d76f48947'  # moteng-network/scrcpy-apk tag v1.0.0
SOURCE_PATH = 'app/src/main/java/cn/felix021/scrcpy/MicServer.java'
SOURCE_SHA256 = '3a7e1dadfb250dca438c11fcb0c681b4ea569921b952df29e5155ed620401a32'
MIN_API = '21'
OUTPUT = ROOT / 'Resources' / 'microphone-server.jar'
STAMP = ROOT / 'build' / 'microphone' / 'source.sha256'


def version_key(path):
    return [int(part) if part.isdigit() else 0 for part in path.name.replace('android-', '').replace('-', '.').split('.')]


def android_sdk():
    for name in ('ANDROID_HOME', 'ANDROID_SDK_ROOT'):
        if os.environ.get(name) and Path(os.environ[name]).is_dir():
            return Path(os.environ[name])
    for candidate in (Path.home() / 'Library/Android/sdk', Path.home() / 'Android/Sdk',
                      Path(os.environ.get('LOCALAPPDATA', '')) / 'Android/Sdk'):
        if candidate.is_dir():
            return candidate
    raise SystemExit('Android SDK not found; set ANDROID_HOME')


def tool(name):
    java_home = os.environ.get('JAVA_HOME')
    if java_home:
        for suffix in ('', '.exe'):
            path = Path(java_home) / 'bin' / (name + suffix)
            if path.is_file():
                return str(path)
    found = shutil.which(name)
    if not found:
        raise SystemExit(f'{name} not found; install a JDK or set JAVA_HOME')
    return found


def main():
    if OUTPUT.is_file() and STAMP.is_file() and STAMP.read_text().strip() == SOURCE_SHA256:
        try:
            with zipfile.ZipFile(OUTPUT) as archive:
                if archive.namelist() == ['classes.dex']:
                    print('Microphone service already built from pinned source.')
                    return
        except zipfile.BadZipFile:
            pass

    url = f'https://raw.githubusercontent.com/moteng-network/scrcpy-apk/{COMMIT}/{SOURCE_PATH}'
    with urllib.request.urlopen(url, timeout=60) as response:
        source = response.read()
    if hashlib.sha256(source).hexdigest() != SOURCE_SHA256:
        raise SystemExit('MicServer.java SHA-256 mismatch')

    sdk = android_sdk()
    platforms = sorted((p for p in (sdk / 'platforms').glob('android-*') if (p / 'android.jar').is_file()), key=version_key)
    tools = sorted((p for p in (sdk / 'build-tools').iterdir() if (p / 'd8').exists() or (p / 'd8.bat').exists()), key=version_key)
    if not platforms or not tools:
        raise SystemExit('Android SDK needs a platform (android.jar) and build-tools with d8')
    android_jar = platforms[-1] / 'android.jar'
    d8 = tools[-1] / ('d8.bat' if os.name == 'nt' else 'd8')
    print(f'Using {android_jar.parent.name}, build-tools {tools[-1].name}', file=sys.stderr)

    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        java = work / 'src' / SOURCE_PATH.split('java/', 1)[1]
        java.parent.mkdir(parents=True)
        java.write_bytes(source)
        classes, dex = work / 'classes', work / 'dex'
        classes.mkdir(); dex.mkdir()
        subprocess.run([tool('javac'), '-encoding', 'UTF-8', '--release', '8', '-Xlint:-options',
                        '-classpath', str(android_jar), '-d', str(classes), str(java)], check=True)
        class_files = [str(p) for p in classes.rglob('*.class')]
        subprocess.run([str(d8), '--release', '--min-api', MIN_API, '--lib', str(android_jar),
                        '--output', str(dex), *class_files], check=True)
        data = (dex / 'classes.dex').read_bytes()
        OUTPUT.parent.mkdir(exist_ok=True)
        temporary = OUTPUT.with_suffix('.download')
        with zipfile.ZipFile(temporary, 'w', compression=zipfile.ZIP_DEFLATED) as output:
            output.writestr(zipfile.ZipInfo('classes.dex', date_time=(2026, 1, 1, 0, 0, 0)), data)
        temporary.replace(OUTPUT)
    STAMP.parent.mkdir(parents=True, exist_ok=True)
    STAMP.write_text(SOURCE_SHA256 + '\n')
    print(f'Built {OUTPUT.relative_to(ROOT)} (classes.dex SHA-256 {hashlib.sha256(data).hexdigest()})')


if __name__ == '__main__':
    main()
