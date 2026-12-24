#!/usr/bin/env python3
"""Builds the static libraries used for calls: libsrtp (SRTP), opencore-amr (AMR-WB decoder) and
vo-amrwbenc (AMR-WB encoder). Sources are downloaded once, verified against pinned SHA-256 digests
and built with the Xcode command line tools into .build/calling-native, once per architecture in
ARCHS and merged with lipo, so the universal app links them on Apple Silicon and Intel alike.

Package.swift links the calling media target only when all three libraries are present, so the app
still builds without them (calls stay disabled).

Set GALAXY_OFFLINE=1 to forbid downloads; archives are then taken from vendor/calling-sources/.
"""
from pathlib import Path
import hashlib
import os
import platform
import shutil
import subprocess
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
PREFIX = ROOT / '.build/calling-native'
SOURCES = ROOT / '.build/calling-sources'
MAX_ARCHIVE = 16 * 1024 * 1024
ARCHS = ['arm64', 'x86_64']
HOSTS = {'arm64': 'aarch64-apple-darwin', 'x86_64': 'x86_64-apple-darwin'}
LIBRARIES = [
    ('libsrtp-2.6.0', 'https://github.com/cisco/libsrtp/archive/refs/tags/v2.6.0.tar.gz',
     'bf641aa654861be10570bfc137d1441283822418e9757dc71ebb69a6cf84ea6b', 'libsrtp2.a'),
    ('opencore-amr-0.1.6', 'https://downloads.sourceforge.net/project/opencore-amr/opencore-amr/opencore-amr-0.1.6.tar.gz',
     '483eb4061088e2b34b358e47540b5d495a96cd468e361050fae615b1809dc4a1', 'libopencore-amrwb.a'),
    ('vo-amrwbenc-0.1.3', 'https://downloads.sourceforge.net/project/opencore-amr/vo-amrwbenc/vo-amrwbenc-0.1.3.tar.gz',
     '5652b391e0f0e296417b841b02987d3fd33e6c0af342c69542cbb016a71d9d4e', 'libvo-amrwbenc.a'),
]


def fetch(name, url, digest):
    archive = SOURCES / (name + '.tar.gz')
    if not archive.exists():
        bundled = ROOT / 'vendor/calling-sources' / archive.name
        if bundled.is_file():
            shutil.copyfile(bundled, archive)
        else:
            if os.environ.get('GALAXY_OFFLINE') == '1':
                raise RuntimeError('Offline source missing: ' + archive.name)
            print('Downloading', name, flush=True)
            with urllib.request.urlopen(url, timeout=60) as response:
                payload = response.read(MAX_ARCHIVE + 1)
            if len(payload) > MAX_ARCHIVE:
                raise RuntimeError('Archive exceeds size limit: ' + name)
            archive.write_bytes(payload)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        archive.unlink()
        raise RuntimeError('Checksum mismatch, archive removed: ' + name)
    return archive


def extract(archive, destination):
    """Unpacks archive into destination (one fresh copy per architecture: autotools builds in place)."""
    with tarfile.open(archive, 'r:gz') as tar:
        members = tar.getmembers()
        root = destination.resolve()
        for member in members:
            if not (destination / member.name).resolve().is_relative_to(root):
                raise RuntimeError('Archive path escapes build directory')
            if member.issym() or member.islnk() or not (member.isfile() or member.isdir()):
                raise RuntimeError('Unsupported archive member')
        directory = destination / members[0].name.split('/')[0]
        if directory.exists():
            shutil.rmtree(directory)
        tar.extractall(destination)  # members validated above
    return directory


def archs_of(path):
    if not path.is_file():
        return set()
    result = subprocess.run(['lipo', '-archs', str(path)], capture_output=True, text=True)
    return set(result.stdout.split()) if result.returncode == 0 else set()


def build(arch, archives, log):
    """Builds every library for one architecture into .build/calling-sources/<arch>/install."""
    work = SOURCES / arch
    install = work / 'install'
    work.mkdir(parents=True, exist_ok=True)
    flags = '-O2 -arch {} -mmacosx-version-min=15.0'.format(arch)
    env = dict(os.environ, CFLAGS=flags, CXXFLAGS=flags, LDFLAGS='-arch ' + arch,
               MACOSX_DEPLOYMENT_TARGET='15.0')
    for name, archive, library in archives:
        directory = extract(archive, work)
        options = ['./configure', '--prefix=' + str(install), '--disable-shared', '--enable-static']
        if arch != platform.machine():  # cross-compiling
            options.append('--host=' + HOSTS[arch])
        if name.startswith('opencore'):
            options += ['--disable-amrnb', '--enable-amrwb']
        if name.startswith('libsrtp'):
            options += ['--disable-openssl']
        print('Building', name, 'for', arch, flush=True)
        for command in (options, ['make', '-j4'], ['make', 'install']):
            subprocess.run(command, cwd=directory, env=env, stdout=log, stderr=subprocess.STDOUT,
                           check=True, timeout=600)
        if archs_of(install / 'lib' / library) != {arch}:
            raise RuntimeError('Missing {} static library: {}'.format(arch, library))
    return install


def main():
    if all(archs_of(PREFIX / 'lib' / lib) >= set(ARCHS) for *_, lib in LIBRARIES):
        print('Calling libraries already built.')
        return
    SOURCES.mkdir(parents=True, exist_ok=True)
    archives = [(name, fetch(name, url, digest), library) for name, url, digest, library in LIBRARIES]
    with (SOURCES / 'build.log').open('wb') as log:
        installs = [build(arch, archives, log) for arch in ARCHS]
    # Libraries built before universal builds hold one architecture only: start over.
    if PREFIX.exists():
        shutil.rmtree(PREFIX)
    (PREFIX / 'lib').mkdir(parents=True)
    shutil.copytree(installs[0] / 'include', PREFIX / 'include')
    for *_, library in LIBRARIES:
        subprocess.run(['lipo', '-create', '-output', str(PREFIX / 'lib' / library)]
                       + [str(install / 'lib' / library) for install in installs], check=True)
    print('Calling libraries ready in', PREFIX, '(' + ', '.join(ARCHS) + ')')


if __name__ == '__main__':
    main()
