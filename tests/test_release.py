"""Exercise release metadata and packaging on synthetic bundles without running the app."""
import hashlib
from pathlib import Path
import platform
import plistlib
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import build_postgres
import package_release as release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / 'scripts').mkdir()
        for name in ('Taskfile.yml', 'scripts/package_release.py'):
            shutil.copyfile(ROOT / name, self.root / name)
        (self.root / 'VERSION').write_text('1.2.3 17\n')
        self.bundle = self.root / 'build/release/Trace.app'
        self.archive = self.bundle.parent / f'Trace-1.2.3-{platform.machine()}.zip'
        self.dist = self.root / 'build/distributions/v1.2.3' / self.archive.name

    def command(self, *args, success=True):
        result = subprocess.run(args, cwd=self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        if args[:2] == ('task', '--dry'):
            return '\n'.join(line.split('] ', 1)[1] for line in result.stderr.splitlines())
        return result.stdout.strip()

    def prepare_bundle(self):
        for name in release.IMPORT_KIT:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        for name in release.APP_FILES:
            if '/ImportKit/' in name:
                continue
            path = self.bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        info = dict(CFBundleShortVersionString='1.2.3', CFBundleVersion='17')
        (self.bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        self.command(sys.executable, 'scripts/package_release.py', '--install-kit',
                     self.bundle / 'Contents/Resources/ImportKit')

    def package(self, success=True):
        self.command(sys.executable, 'scripts/package_release.py', self.bundle, self.archive, success=success)

    def distribute(self, success=True):
        self.command(sys.executable, 'scripts/package_release.py', '--dist', success=success)

    def test_task_targets_and_version(self):
        for target in ((), ('build',), ('release',)):
            self.assertEqual(self.command('task', '--dry', *target), 'bash scripts/build.sh release')
        combined = self.command('task', '--dry', 'build', 'release')
        self.assertEqual(combined.splitlines().count('bash scripts/build.sh release'), 1)
        self.assertNotIn('scripts/db.py', combined)
        self.assertEqual(self.command('task', '--dry', 'debug'), 'bash scripts/build.sh debug')
        self.assertTrue(self.command('task', '--dry', 'dev').startswith('bash scripts/build.sh debug\n'))
        self.assertEqual(self.command('task', 'version'), 'Orbit 1.2.3 (сборка 17)')
        for value in ('1.2.3 0', '1.2 3', '../1.2.3 4', '1.2.3 4\n2.0.0 5'):
            (self.root / 'VERSION').write_text(value)
            self.command('task', 'version', success=False)

    def test_clean_preserves_distributions_and_other_files(self):
        generated = ('build/debug', 'build/smoke', 'build/release', 'build/icons', 'macos/.build')
        saved = ('build/distributions/v0.1.0/Trace-0.1.0-arm64.zip',
                 'build/distributions/v0.1.0/Trace-0.1.0-arm64.zip.sha256',
                 'build/qa/20/report.json', 'build/notes.txt')
        for name in (*saved, *(f'{directory}/output' for directory in generated)):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        self.command('task', 'clean')
        for directory in generated:
            self.assertFalse((self.root / directory).exists())
        for name in saved:
            self.assertEqual((self.root / name).read_text(), name)

    def test_package_allowlist(self):
        self.prepare_bundle()
        self.package()
        original = self.archive.read_bytes()
        expected = runpy.run_path(str(ROOT / 'tests/acceptance/10.py'))['EXPECTED']
        with zipfile.ZipFile(self.archive) as archive:
            entries = archive.namelist()
            self.assertCountEqual(entries, expected)
            self.assertEqual(len(entries), 71)
            for name in release.PG_FILES:
                path = f'Trace.app/Contents/Resources/Postgres/{name}'
                self.assertEqual(archive.read(path), f'Contents/Resources/Postgres/{name}'.encode())
            for module in ('meeting_import', 'meeting_speech', 'meeting_deadlines'):
                self.assertIn(f'Trace.app/Contents/Resources/ImportKit/scripts/{module}.py', entries)
            self.assertIn('Trace.app/Contents/Resources/ImportKit/scripts/trace_backup.py', entries)
            self.assertEqual([name for name in entries if not name.startswith('Trace.app/')], ['README.md'])
            self.assertEqual(archive.read('README.md').decode('utf-8'), release.README)
            for name in release.IMPORT_KIT:
                self.assertEqual(archive.read(f'Trace.app/Contents/Resources/ImportKit/{name}'), name.encode())
        kit = self.bundle / 'Contents/Resources/ImportKit'
        extra = kit / 'extra'
        extra.mkdir()
        self.package(success=False)
        extra.rmdir()
        extra.write_text('unexpected')
        self.package(success=False)
        extra.unlink()
        (kit / 'scripts/app_import.py').unlink()
        self.package(success=False)
        self.assertEqual(self.archive.read_bytes(), original)

    def test_native_runtime_rejects_missing_libraries_and_cluster_files(self):
        self.prepare_bundle()
        pg = self.bundle / 'Contents/Resources/Postgres'
        extra = pg / 'pgdata'
        extra.mkdir()
        (extra / 'PG_VERSION').write_text('17')
        self.package(success=False)
        shutil.rmtree(extra)
        (pg / 'lib/libpq.5.dylib').unlink()
        self.package(success=False)

    def test_native_source_checksum_is_checked_even_when_cached(self):
        source = self.root / build_postgres.SOURCE
        source.write_bytes(b'local invalid archive')
        with patch.object(build_postgres, 'CACHE', self.root):
            with self.assertRaisesRegex(ValueError, 'Invalid cached source'):
                build_postgres.source()

    def test_distribution_preserves_previous_pair(self):
        self.prepare_bundle()
        self.package()
        self.distribute()
        original = self.archive.read_bytes()
        checksum = self.dist.with_suffix('.zip.sha256')
        expected = f'{hashlib.sha256(original).hexdigest()}  {self.dist.name}\n'
        self.assertEqual(self.dist.read_bytes(), original)
        self.assertEqual(checksum.read_text(), expected)
        self.distribute()
        (self.bundle / 'Contents/MacOS/Trace').write_text('changed')
        self.package()
        self.distribute(success=False)
        self.assertEqual(self.dist.read_bytes(), original)
        self.assertEqual(checksum.read_text(), expected)
        self.archive.write_bytes(original)
        checksum.unlink()
        self.distribute(success=False)
        self.assertFalse(checksum.exists())
        self.assertEqual(self.dist.read_bytes(), original)

    def test_distribution_rejects_stale_build_number(self):
        self.prepare_bundle()
        self.package()
        (self.root / 'VERSION').write_text('1.2.3 18\n')
        self.distribute(success=False)
        self.assertFalse(self.dist.parent.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
