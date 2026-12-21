"""Exercise version changes with binary and proto manifests from Android build tools."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from zipfile import ZIP_DEFLATED, ZipFile

spec = importlib.util.spec_from_file_location('stamp', Path(__file__).with_name('stamp-android-version.py'))
stamp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stamp)
SDK = Path(os.environ.get('ANDROID_HOME', ''))
TOOL = SDK / 'build-tools/37.0.0/aapt2'
PLATFORM = next(SDK.glob('platforms/*/android.jar'), None)
PACKAGE = 'surf.comma.android'
STAGING = PACKAGE + '.staging'


@unittest.skipUnless(TOOL.is_file() and PLATFORM, 'Android SDK and build-tools 37.0.0 required')
class StampTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def link(self, bundle=False, code=313, name='0.2.0'):
        # A resource table with a file reference requires that file during conversion.
        resource = self.root / 'res/xml/settings.xml'
        resource.parent.mkdir(parents=True, exist_ok=True)
        resource.write_text('<settings/>')
        compiled = self.root / 'compiled.zip'
        subprocess.run([TOOL, 'compile', '--dir', self.root / 'res', '-o', compiled], check=True)
        xml = self.root / 'AndroidManifest.xml'
        # Keep source positions in the linked proto stable across code widths.
        padding = ' ' * (11 - len(str(code)))
        xml.write_text(f'<manifest xmlns:android="{stamp.ANDROID.decode()}" '
                       f'package="{PACKAGE if bundle else STAGING}" android:versionCode="{code}"{padding}'
                       f'android:versionName="{name}">\n<uses-sdk android:minSdkVersion="35"/>'
                       '<application android:label="Test" android:hasCode="false"/></manifest>')
        apk = self.root / f'{code}-{bundle}.apk'
        subprocess.run([TOOL, 'link', '-I', PLATFORM, '--manifest', xml, '-o', apk, compiled,
                        *(['--proto-format'] if bundle else [])], check=True)
        if not bundle:
            return apk
        path = self.root / f'{code}.aab'
        with ZipFile(apk) as src, ZipFile(path, 'w') as dst:
            dst.writestr(stamp.AAB, src.read(stamp.APK), ZIP_DEFLATED)
            dst.writestr('base/resources.pb', src.read('resources.pb'))
            dst.writestr('base/res/xml/settings.xml', src.read('res/xml/settings.xml'))
        return path

    def add_payload(self, path):
        with ZipFile(path, 'a') as archive:
            archive.writestr('assets/图', b'1234' * 400, ZIP_DEFLATED, compresslevel=1)
            archive.writestr('lib/arm64-v8a/libapp.so', b'\x00\x01')
            archive.writestr('META-INF/app.version', b'1')
            for suffix in ('SF', 'RSA', 'DSA', 'EC', 'MF'):
                archive.writestr('META-INF/TEST.' + suffix, b'old signature')

    def payload(self, path):
        with ZipFile(path) as archive:
            result = {}
            for entry in archive.infolist():
                if entry.filename in (stamp.APK, stamp.AAB) or entry.filename.startswith('META-INF/TEST.'):
                    continue
                with archive.open(entry):
                    start = archive.fp.tell()
                    raw = archive.fp.read(entry.compress_size)
                result[entry.filename] = (entry.flag_bits, entry.compress_type, raw, archive.read(entry))
            return result

    def test_apk_matches_linked_manifest(self):
        apk = self.link()
        self.add_payload(apk)
        output = self.root / 'out.apk'
        name = '0.2.0-abc1234-dirty'
        for code in (1, 1001234, 2100000000):
            with self.subTest(code=code):
                expected = self.link(code=code, name=name)
                self.add_payload(expected)
                stamp.stamp(apk, output, STAGING, code, name, TOOL)
                self.assertEqual(self.payload(output), self.payload(apk))
                with ZipFile(output) as archive:
                    self.assertFalse(any(n.startswith('META-INF/TEST.') for n in archive.namelist()))
                for args in (['badging'], ['xmltree', '--file', stamp.APK]):
                    self.assertEqual(subprocess.check_output([TOOL, 'dump', *args, output]),
                                     subprocess.check_output([TOOL, 'dump', *args, expected]))

    def test_bundle_in_place(self):
        path = self.link(bundle=True)
        self.add_payload(path)
        payload = self.payload(path)
        for code in (1, 1001234, 2100000000):
            with self.subTest(code=code):
                stamp.stamp(path, path, PACKAGE, code)
                self.assertEqual(payload, self.payload(path))
                with ZipFile(path) as archive, ZipFile(self.link(True, code)) as expected:
                    self.assertFalse(any(n.startswith('META-INF/TEST.') for n in archive.namelist()))
                    self.assertEqual(archive.read(stamp.AAB), expected.read(stamp.AAB))

    def test_reject_wrong_package_and_invalid_codes_without_replacing_input(self):
        for path, package, extra in ((self.link(), STAGING, ('test', TOOL)), (self.link(True), PACKAGE, ())):
            original = path.read_bytes()
            for target, code in (('wrong', 42), (package, 0), (package, 2100000001)):
                with self.assertRaises(ValueError):
                    stamp.stamp(path, path, target, code, *extra)
                self.assertEqual(path.read_bytes(), original)

    def test_corrupt_or_ambiguous_attributes(self):
        path = self.link(True)
        with ZipFile(path) as archive:
            data = archive.read(stamp.AAB)
        node = stamp.Message(data)
        root = stamp.Message(node.get(1))
        malformed = [data[:-1], b'\x80' * 11, data.replace(b'manifest', b'anything', 1)]
        for key in (b'package', b'versionCode', b'versionName'):
            attr, = [field for field in root.fields if field[0] == 4 and stamp.Message(field[2]).get(2) == key]
            for count in (0, 2):
                changed = stamp.Message(node.get(1))
                changed.fields.remove(attr)
                changed.fields.extend([attr] * count)
                bad = stamp.Message(data)
                bad.set(1, changed.encode())
                malformed.append(bad.encode())
        for raw in malformed:
            with ZipFile(path, 'w') as archive:
                archive.writestr(stamp.AAB, raw)
            original = path.read_bytes()
            with self.assertRaises(ValueError):
                stamp.stamp(path, path, PACKAGE, 42)
            self.assertEqual(original, path.read_bytes())
