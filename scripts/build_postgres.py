#!/usr/bin/env python3
"""Build a relocatable PostgreSQL runtime for Trace using only the macOS SDK."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

from package_release import PG_BINARIES, PG_FILES, ROOT

VERSION = '17.12'
SHA256 = '9cf136a703d8ee2f83465c43be4e9e8e7930c82b0bfba13be7e2537be769ac55'
CACHE = ROOT / 'build/pg-src'
SOURCE = f'postgresql-{VERSION}.tar.bz2'
URL = f'https://ftp.postgresql.org/pub/source/v{VERSION}/{SOURCE}'
PREFIX = '/Trace/Postgres'
ENV = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', LC_ALL='C', MACOSX_DEPLOYMENT_TARGET='14.0')


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source():
    archive = CACHE / SOURCE
    if not archive.is_file():
        with tempfile.TemporaryDirectory(dir=CACHE) as stage:
            download = Path(stage) / SOURCE
            subprocess.run(['/usr/bin/curl', '-q', '--proto', '=https', '--fail', '--silent', '--show-error',
                            '--max-time', '180', '--retry', '2', '-o', download, URL], check=True)
            if digest(download) != SHA256:
                raise ValueError(f'Checksum failed for {SOURCE}')
            download.replace(archive)
    if archive.is_symlink() or digest(archive) != SHA256:
        raise ValueError(f'Invalid cached source. Remove {archive} and retry.')
    return archive


def compile_postgres(stage):
    archive = source()
    source_dir = stage / f'postgresql-{VERSION}'
    dest = stage / 'dest'
    jobs = min(8, os.cpu_count() or 2)
    log = CACHE / 'build.log'
    print(f'Building PostgreSQL {VERSION} for {platform.machine()} ({log})', file=sys.stderr)
    with log.open('wb') as output:
        def run(*cmd, cwd=source_dir):
            subprocess.run(cmd, check=True, env=ENV, cwd=cwd, stdout=output, stderr=subprocess.STDOUT)
        run('tar', '-xf', archive, cwd=stage)
        # Keep compiler paths independent of the checkout. DESTDIR confines the
        # whole installation to this temporary directory, including extensions.
        run('./configure', f'--prefix={PREFIX}', '--without-readline', '--without-icu',
            '--with-system-tzdata=/usr/share/zoneinfo', '--disable-rpath',
            'LDFLAGS=-Wl,-headerpad_max_install_names')
        for flags in ((), ('-C', 'contrib/pg_trgm')):
            run('make', *flags, f'-j{jobs}')
        for flags in ((), ('-C', 'contrib/pg_trgm')):
            run('make', *flags, 'install', f'DESTDIR={dest}')
    return dest / PREFIX.lstrip('/'), source_dir / 'COPYRIGHT'


def relocate(binary):
    lib = f'{PREFIX}/lib/libpq.5.dylib'
    relative = '@loader_path/../lib/libpq.5.dylib'
    dependencies = subprocess.check_output(['otool', '-L', binary], env=ENV, text=True)
    for line in dependencies.splitlines()[1:]:
        name = line.strip().split(' (', 1)[0]
        if name == lib:
            flags = ['-id', '@loader_path/libpq.5.dylib'] if binary.name == 'libpq.5.dylib' else [
                '-change', lib, relative]
            subprocess.run(['install_name_tool', *flags, binary], check=True, env=ENV)
        elif not name.startswith(('/usr/lib/', '/System/Library/')):
            raise ValueError(f'Unexpected library {name} in {binary.name}')
    subprocess.run(['codesign', '--force', '--sign', '-', binary], check=True, env=ENV, capture_output=True)
    subprocess.run(['codesign', '--verify', '--strict', binary], check=True, env=ENV)


def prepare(installed, license_file, target):
    for name in PG_FILES:
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(license_file if name == 'COPYRIGHT' else installed / name, path)
        path.chmod(0o755 if name in PG_BINARIES else 0o644)
        if name in PG_BINARIES:
            relocate(path)


def checksums(tree):
    lines = []
    for name in PG_FILES:
        path = tree / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'Invalid cached file {name}')
        lines.append(f'{digest(path)}  {name}\n')
    return ''.join(lines)


def runtime():
    CACHE.mkdir(parents=True, exist_ok=True)
    key = hashlib.sha256(Path(__file__).read_bytes() + repr(PG_FILES).encode()).hexdigest()[:16]
    cache = CACHE / f'{VERSION}-{platform.machine()}-{key}'
    tree = cache / 'Postgres'
    with (CACHE / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not cache.exists():
            # PostgreSQL makefiles require a build path without spaces.
            with tempfile.TemporaryDirectory(dir='/tmp', prefix='trace-pg.') as stage, \
                    tempfile.TemporaryDirectory(dir=CACHE) as output:
                installed, license_file = compile_postgres(Path(stage))
                built = Path(output) / 'runtime'
                prepare(installed, license_file, built / 'Postgres')
                (built / 'SHA256SUMS').write_text(checksums(built / 'Postgres'))
                built.rename(cache)
        if checksums(tree) != (cache / 'SHA256SUMS').read_text():
            raise ValueError(f'Corrupt PostgreSQL build. Remove {cache} and retry.')
        return tree


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, nargs='?')
    args = parser.parse_args()
    tree = runtime()
    if args.destination is None:
        print(tree)
    else:
        for name in PG_FILES:
            dest_path = args.destination / name
            dest_path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(tree / name, dest_path)
            dest_path.chmod(0o755 if name in PG_BINARIES else 0o644)
