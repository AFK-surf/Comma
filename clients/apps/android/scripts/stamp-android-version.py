#!/usr/bin/env python3
"""Set release versions in unsigned Android artifacts before the signing job."""
import argparse
import copy
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import zipfile

APK = 'AndroidManifest.xml'
AAB = 'base/manifest/' + APK
ANDROID = b'http://schemas.android.com/apk/res/android'
CODE, NAME = 0x0101021b, 0x0101021c


def require(ok, message):
    if not ok:
        raise ValueError(message)


# Resources.proto: retain the order and bytes of unknown fields. The SDK ships
# aapt2, but no Python bindings for XmlNode. Only descend along the root
# element -> attribute -> Item -> Primitive path; aapt2 owns binary XML.
def varint(value):
    result = bytearray()
    while value >= 128:
        result.append(128 | (value & 127))
        value >>= 7
    result.append(value)
    return bytes(result)


def number(data, i):
    value = 0
    for shift in range(0, 70, 7):
        require(i < len(data), 'truncated varint')
        byte = data[i]
        i += 1
        value |= (byte & 127) << shift
        if byte < 128:
            require(value < 1 << 64 and (not shift or byte), 'invalid varint')
            return value, i
    raise ValueError('invalid varint')


class Message:
    def __init__(self, data):
        self.fields = []
        i = 0
        while i < len(data):
            key, i = number(data, i)
            tag, kind = divmod(key, 8)
            require(0 < tag < 1 << 29 and kind in (0, 1, 2, 5), 'invalid field')
            if kind == 0:
                value, i = number(data, i)
            else:
                size = 8 if kind == 1 else 4
                if kind == 2:
                    size, i = number(data, i)
                require(size <= len(data) - i, 'truncated field')
                value = data[i:i + size]
                i += size
            self.fields.append((tag, kind, value))

    def get(self, tag, kind=2, default=None):
        found = [(k, v) for t, k, v in self.fields if t == tag]
        if not found and default is not None:
            return default
        require(len(found) == 1 and found[0][0] == kind, f'missing, duplicate or invalid field {tag}')
        return found[0][1]

    def set(self, tag, value):
        for i, (t, kind, _) in enumerate(self.fields):
            if t == tag:
                self.fields[i] = (tag, kind, value)
                return
        self.fields.append((tag, 2, value))

    def encode(self):
        out = bytearray()
        for tag, kind, value in self.fields:
            out.extend(varint(tag * 8 + kind))
            if kind == 2:
                out.extend(varint(len(value)))
            out.extend(varint(value) if kind == 0 else value)
        return bytes(out)


def manifest(data, package, code=None, name=None):
    node = Message(data)
    require(all(t != 2 for t, _, _ in node.fields), 'unexpected text node')
    root = Message(node.get(1))
    require(root.get(3) == b'manifest' and not root.get(2, default=b''), 'expected manifest')
    expected = {b'package': (b'', 0), b'versionCode': (ANDROID, CODE), b'versionName': (ANDROID, NAME)}
    seen = set()
    for i, (tag, kind, raw) in enumerate(root.fields):
        if tag != 4:
            continue
        require(kind == 2, 'invalid attribute')
        attr = Message(raw)
        key = attr.get(2)
        rid = attr.get(5, 0, 0)
        if key not in expected and rid not in (CODE, NAME):
            continue
        require(key not in seen and expected.get(key) == (attr.get(1, default=b''), rid),
                'duplicate or mismatched manifest attribute')
        seen.add(key)
        value = attr.get(3, default=b'')
        if not rid:
            require(value == package.encode() and not attr.get(6, default=b''), 'wrong package')
        elif rid == CODE:
            item = Message(attr.get(6))
            require(all(t == 7 for t, _, _ in item.fields), 'expected primitive')
            prim = Message(item.get(7))
            old_code = prim.get(6, 0)
            require(len(prim.fields) == 1 and 1 <= old_code <= 2100000000 and
                    value in (b'', str(old_code).encode()), 'inconsistent versionCode')
            if code is not None:
                prim.set(6, code)
                item.set(7, prim.encode())
                attr.set(6, item.encode())
                attr.set(3, str(code).encode())
        else:
            compiled = attr.get(6, default=b'')
            if compiled:
                item = Message(compiled)
                string = Message(item.get(2))
                require(len(item.fields) == 1 and value in (b'', string.get(1)), 'inconsistent versionName')
                value = string.get(1)
                if name is not None:
                    string.set(1, name.encode())
                    item.set(2, string.encode())
                    attr.set(6, item.encode())
            require(value, 'empty versionName')
            old_name = value.decode()
            if name is not None:
                attr.set(3, name.encode())
        root.fields[i] = (tag, kind, attr.encode())
    require(seen == expected.keys(), 'missing manifest attribute')
    node.set(1, root.encode())
    return node.encode(), old_code, old_name


def check_zip(archive, key):
    names = archive.namelist()
    require(len(set(names)) == len(names) and key in names, 'duplicate entry or missing manifest')
    require(archive.testzip() is None, 'corrupt ZIP entry')


def copy_entry(src, dst, info):
    # zipfile.writestr resets flags and recompresses. Copy just this local
    # record, never padding between records or an APK signing block.
    src.seek(info.header_offset)
    header = src.read(30)
    require(header.startswith(b'PK\x03\x04'), 'invalid local header')
    flags = struct.unpack_from('<H', header, 6)[0]
    require(flags == info.flag_bits and (info.filename.isascii() or flags & 0x800),
            'inconsistent ZIP filename flags')
    filename, extra = struct.unpack_from('<HH', header, 26)
    size = filename + extra + info.compress_size
    entry = copy.copy(info)
    entry.header_offset = dst.fp.tell()
    dst.fp.write(header)
    while size:
        block = src.read(min(size, 1024 * 1024))
        require(block, 'truncated ZIP')
        dst.fp.write(block)
        size -= len(block)
    if info.flag_bits & 8:
        dst.fp.write(struct.pack('<4I', 0x08074b50, info.CRC, info.compress_size, info.file_size))
    dst.filelist.append(entry)
    dst.start_dir = dst.fp.tell()


def replace(source, target, key, data):
    with zipfile.ZipFile(source) as src, zipfile.ZipFile(target, 'w', allowZip64=False) as dst:
        dst.comment = src.comment
        for info in src.infolist():
            if info.filename == key:
                dst.writestr(copy.copy(info), data)
            elif not re.fullmatch(r'META-INF/[^/]+\.(SF|RSA|DSA|EC|MF)', info.filename, re.I):
                copy_entry(src.fp, dst, info)


def verify_apk(tool, path, package, code, name):
    def dump(*args):
        return subprocess.check_output([tool, 'dump', *args, path], text=True)

    prefix = f"package: name='{package}' versionCode='{code}' versionName='{name}'"
    require(dump('badging').splitlines()[0].startswith(prefix + ' '), 'badging mismatch')
    tree = dump('xmltree', '--file', APK)
    attrs = [line.strip() for line in tree.splitlines() if line.startswith('    A: ')]
    ns = ANDROID.decode()
    for attr in (f'package="{package}" (Raw: "{package}")', f'{ns}:versionCode(0x0101021b)={code}',
                 f'{ns}:versionName(0x0101021c)="{name}" (Raw: "{name}")'):
        require(attrs.count('A: ' + attr) == 1, 'xmltree mismatch')


def stamp(source, output, package, code, name=None, tool=None):
    require(package and 1 <= code <= 2100000000, 'invalid package or versionCode')
    key = APK if tool else AAB
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        directory = Path(tmp)
        result = directory / ('result.apk' if tool else 'result.aab')
        with zipfile.ZipFile(source) as archive:
            check_zip(archive, key)
        proto = source
        if tool:
            proto = directory / 'converted.apk'
            # Pass the manifest, resource table and its files to aapt2. Its ZIP writer
            # can drop the UTF-8 flag on unrelated assets.
            minimal = directory / 'minimal.apk'
            with zipfile.ZipFile(source) as src, zipfile.ZipFile(minimal, 'w') as dst:
                for entry in src.infolist():
                    if entry.filename in (APK, 'resources.arsc') or entry.filename.startswith('res/'):
                        copy_entry(src.fp, dst, entry)
            subprocess.run([tool, 'convert', '--output-format', 'proto', '-o', proto, minimal], check=True)
        with zipfile.ZipFile(proto) as archive:
            data, _, old_name = manifest(archive.read(key), package, code, name)
        if tool:
            edited, binary = directory / 'edited.apk', directory / 'binary.apk'
            replace(proto, edited, key, data)
            subprocess.run([tool, 'convert', '--output-format', 'binary', '-o', binary, edited], check=True)
            with zipfile.ZipFile(binary) as archive:
                data = archive.read(key)
        replace(source, result, key, data)
        with zipfile.ZipFile(result) as archive:
            check_zip(archive, key)
            if tool:
                verify_apk(tool, result, package, code, name)
            else:
                _, actual, preserved = manifest(archive.read(key), package)
                require((actual, preserved) == (code, old_name), 'bundle version mismatch')
        result.replace(output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    inputs = parser.add_mutually_exclusive_group(required=True)
    inputs.add_argument('--apk', type=Path)
    inputs.add_argument('--aab', type=Path)
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('--expected-package', required=True)
    parser.add_argument('--version-code', required=True, type=int)
    parser.add_argument('--version-name')
    parser.add_argument('--aapt2')
    args = parser.parse_args()
    if args.apk and not (args.aapt2 and args.version_name):
        parser.error('APK requires --aapt2 and --version-name')
    if args.aab and (args.aapt2 or args.version_name is not None):
        parser.error('AAB accepts only a version code')
    stamp(args.apk or args.aab, args.out, args.expected_package, args.version_code, args.version_name, args.aapt2)
