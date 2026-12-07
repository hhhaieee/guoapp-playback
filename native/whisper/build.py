"""Build a minimal, static whisper.xcframework for iOS (device + simulator).

Upstream: ggml-org/whisper.cpp v1.9.6. Metal is enabled (GGML_METAL=ON); CoreML,
BLAS, examples, tests and server are disabled to keep the framework small and the
link simple. The result is placed at ios/Whisper/whisper.xcframework and consumed
by a local CocoaPods pod (see ios/Whisper/Whisper.podspec).

A stamp file caches the expensive build: as long as this script, the Xcode version
and the upstream revision are unchanged, repeated CI runs skip compilation.
"""

import hashlib
import os
import shutil
import subprocess
import tarfile
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

UPSTREAM_TAG = 'v1.9.6'
# sha256 of the GitHub tag tarball (verified 2026-12-08).
SOURCE_SHA256 = '7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445'
SOURCE_URL = f'https://github.com/ggml-org/whisper.cpp/archive/refs/tags/{UPSTREAM_TAG}.tar.gz'

WORK = ROOT / 'native' / 'build' / 'whisper'
SOURCE = WORK / 'src'
OUTPUT = ROOT / 'ios' / 'Whisper' / 'whisper.xcframework'
STAMP = WORK / 'stamp'

IOS_MIN = '15.1'


def run(*args, cwd=None, env=None):
    subprocess.run(args, check=True, cwd=cwd, env=env)


def xcode_version():
    return subprocess.check_output(['xcodebuild', '-version'], text=True).strip()


def build_key():
    digest = hashlib.sha256()
    digest.update(HERE.joinpath('build.py').read_bytes())
    digest.update(xcode_version().encode())
    digest.update(UPSTREAM_TAG.encode())
    return digest.hexdigest()


def fetch_source():
    marker = SOURCE / 'CMakeLists.txt'
    if marker.is_file():
        return
    WORK.mkdir(parents=True, exist_ok=True)
    archive = WORK / f'whisper-{UPSTREAM_TAG}.tar.gz'
    if not archive.is_file():
        print(f'Downloading whisper.cpp {UPSTREAM_TAG} ...')
        urllib.request.urlretrieve(SOURCE_URL, archive)
    actual = hashlib.sha256(archive.read_bytes()).hexdigest()
    if actual != SOURCE_SHA256:
        raise RuntimeError(f'whisper.cpp tarball sha256 mismatch: {actual}')
    print('Extracting whisper.cpp ...')
    with tarfile.open(archive) as tar:
        # Strip the single top-level directory produced by GitHub's tarball.
        members = []
        for m in tar.getmembers():
            parts = m.name.split('/', 1)
            if len(parts) == 2 and parts[1]:
                m.name = parts[1]
                members.append(m)
        tar.extractall(SOURCE, members=members)


COMMON_CMAKE = [
    '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO',
    '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY=',
    '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO',
    '-DBUILD_SHARED_LIBS=OFF',
    '-DWHISPER_BUILD_EXAMPLES=OFF',
    '-DWHISPER_BUILD_TESTS=OFF',
    '-DWHISPER_BUILD_SERVER=OFF',
    '-DGGML_METAL=ON',
    '-DGGML_METAL_EMBED_LIBRARY=ON',
    '-DGGML_METAL_USE_BF16=ON',
    '-DGGML_NATIVE=OFF',
    '-DGGML_OPENMP=OFF',
    '-DGGML_BLAS_DEFAULT=OFF',
    '-DWHISPER_COREML=OFF',
]


def cmake_build(name, sysroot, archs, supported):
    build_dir = WORK / name
    run('cmake', '-B', str(build_dir), '-G', 'Xcode',
        *COMMON_CMAKE,
        f'-DCMAKE_OSX_DEPLOYMENT_TARGET={IOS_MIN}',
        '-DCMAKE_SYSTEM_NAME=iOS',
        f'-DCMAKE_OSX_SYSROOT={sysroot}',
        f'-DCMAKE_OSX_ARCHITECTURES={archs}',
        f'-DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS={supported}',
        '-S', str(SOURCE))
    run('cmake', '--build', str(build_dir), '--config', 'Release', '--', '-quiet')


def setup_framework(build_dir, release_dir):
    """Create a static whisper.framework skeleton with headers + modulemap."""
    base = build_dir / 'framework'
    fw = base / 'whisper.framework'
    if fw.exists():
        shutil.rmtree(fw)
    (fw / 'Headers').mkdir(parents=True)
    (fw / 'Modules').mkdir(parents=True)

    headers = [
        SOURCE / 'include' / 'whisper.h',
        SOURCE / 'include' / 'parakeet.h',
        SOURCE / 'ggml' / 'include' / 'ggml.h',
        SOURCE / 'ggml' / 'include' / 'ggml-alloc.h',
        SOURCE / 'ggml' / 'include' / 'ggml-backend.h',
        SOURCE / 'ggml' / 'include' / 'ggml-metal.h',
        SOURCE / 'ggml' / 'include' / 'ggml-cpu.h',
        SOURCE / 'ggml' / 'include' / 'ggml-blas.h',
        SOURCE / 'ggml' / 'include' / 'gguf.h',
    ]
    for header in headers:
        shutil.copy2(header, fw / 'Headers' / header.name)

    (fw / 'Modules' / 'module.modulemap').write_text(
        'framework module whisper {\n'
        + ''.join(f'    header "{h.name}"\n' for h in headers)
        + '    link "c++"\n'
        + '    link framework "Accelerate"\n'
        + '    link framework "Metal"\n'
        + '    link framework "Foundation"\n'
        + '    export *\n'
        + '}\n', encoding='utf-8')

    (fw / 'Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '<key>CFBundleDevelopmentRegion</key><string>en</string>\n'
        '<key>CFBundleExecutable</key><string>whisper</string>\n'
        '<key>CFBundleIdentifier</key><string>org.ggml.whisper</string>\n'
        '<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>\n'
        '<key>CFBundleName</key><string>whisper</string>\n'
        '<key>CFBundlePackageType</key><string>FMWK</string>\n'
        '<key>CFBundleShortVersionString</key><string>1.9.6</string>\n'
        '<key>CFBundleVersion</key><string>1</string>\n'
        f'<key>MinimumOSVersion</key><string>{IOS_MIN}</string>\n'
        '<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>\n'
        '</dict></plist>\n', encoding='utf-8')

    # Combine all static libraries produced by this build slice.
    libs = sorted(build_dir.rglob(f'*/{release_dir}/*.a'))
    if not libs:
        raise RuntimeError(f'No static libraries found in {build_dir}')
    print(f'  Combining {len(libs)} static libraries for {release_dir}')
    run('xcrun', 'libtool', '-static', '-o', str(fw / 'whisper'), *[str(x) for x in libs])
    return fw


def build():
    key = build_key()
    if OUTPUT.exists() and STAMP.is_file() and STAMP.read_text() == key:
        print('whisper.xcframework up to date; skipping build.')
        return OUTPUT

    fetch_source()
    print('Building whisper.cpp for iOS simulator ...')
    cmake_build('build-ios-sim', 'iphonesimulator', 'arm64;x86_64', 'iphonesimulator')
    print('Building whisper.cpp for iOS device ...')
    cmake_build('build-ios-device', 'iphoneos', 'arm64', 'iphoneos')

    sim_fw = setup_framework(WORK / 'build-ios-sim', 'Release-iphonesimulator')
    dev_fw = setup_framework(WORK / 'build-ios-device', 'Release-iphoneos')

    if OUTPUT.exists():
        shutil.rmtree(OUTPUT)
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    run('xcodebuild', '-create-xcframework',
        '-framework', str(sim_fw),
        '-framework', str(dev_fw),
        '-output', str(OUTPUT))
    STAMP.write_text(key)
    print(f'Built {OUTPUT}')
    return OUTPUT


if __name__ == '__main__':
    print(build())
