#!/usr/bin/env python3
"""The signed feed's Windows archive from a Velopack package: the files Velopack puts in the install's `current` folder,
`sq.version` with them, so an install the signed feed updated is still one Velopack knows and removes.

    unified-win-archive.py <package.nupkg> <program>.exe <out .zip>

<out> has the files at its top, as Invar's `apply-win` unpacks them into `staged`. Velopack's own programs in the package
(its updater, and the stub that starts the program from the install's root) stay where Velopack put them: not packed.
"""
import struct
import sys
import zipfile

APP = "lib/app/"
LOCAL_HEADER_STRUCT = struct.Struct("<4s5H3I2H")
LOCAL_HEADER_SIGNATURE = b"PK\x03\x04"
FLAG_ENCRYPTED = 0x1
FLAG_DATA_DESCRIPTOR = 0x8
FLAG_UTF8 = 0x800
MAX_NON_ZIP64 = 0xFFFFFFFF


def _can_raw_copy(entry, source_fp, target_offset):
    if entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        return None
    if entry.flag_bits & FLAG_ENCRYPTED:
        return None
    if entry.flag_bits & FLAG_DATA_DESCRIPTOR:
        return None
    if (
        entry.file_size < 0
        or entry.compress_size < 0
        or entry.file_size >= MAX_NON_ZIP64
        or entry.compress_size >= MAX_NON_ZIP64
        or target_offset >= MAX_NON_ZIP64
    ):
        return None
    if entry.file_size >= zipfile.ZIP64_LIMIT or entry.compress_size >= zipfile.ZIP64_LIMIT:
        return None
    if not source_fp or not source_fp.seekable():
        return None
    source_fp.seek(entry.header_offset)
    raw = source_fp.read(LOCAL_HEADER_STRUCT.size)
    if len(raw) != LOCAL_HEADER_STRUCT.size:
        return None
    sig, _ver, flags, method, _mtime, _mdate, crc, csize, usize, fname_len, extra_len = (
        LOCAL_HEADER_STRUCT.unpack(raw)
    )
    if sig != LOCAL_HEADER_SIGNATURE:
        return None
    if flags & (FLAG_ENCRYPTED | FLAG_DATA_DESCRIPTOR):
        return None
    if method != entry.compress_type:
        return None
    if crc != entry.CRC or csize != entry.compress_size or usize != entry.file_size:
        return None
    return entry.header_offset + LOCAL_HEADER_STRUCT.size + fname_len + extra_len


def _write_raw_entry(target, entry, rel, data_offset, source_fp):
    info = zipfile.ZipInfo(rel, entry.date_time)
    info.compress_type = entry.compress_type
    info.flag_bits = entry.flag_bits & FLAG_UTF8
    info.create_system = entry.create_system
    info.create_version = max(20, entry.extract_version)
    info.extract_version = max(20, entry.extract_version)
    info.external_attr = entry.external_attr
    info.CRC = entry.CRC
    info.compress_size = entry.compress_size
    info.file_size = entry.file_size
    info.header_offset = target.fp.tell()
    header = info.FileHeader(zip64=False)
    if info.header_offset + len(header) + info.compress_size >= zipfile.ZIP64_LIMIT:
        return False
    target.fp.write(header)
    source_fp.seek(data_offset)
    remaining = info.compress_size
    while remaining > 0:
        chunk = source_fp.read(min(1 << 20, remaining))
        if not chunk:
            raise SystemExit(f"unexpected EOF while copying raw stream for {rel}")
        target.fp.write(chunk)
        remaining -= len(chunk)
    target.filelist.append(info)
    target.NameToInfo[info.filename] = info
    target._didModify = True
    target.start_dir = target.fp.tell()
    return True


def unified_archive(package, program, out):
    with zipfile.ZipFile(package) as source:
        files = {}
        for entry in source.infolist():
            name = entry.filename.replace("\\", "/")
            if entry.is_dir() or not name.startswith(APP):
                continue
            rel = name[len(APP):]
            if rel == "Squirrel.exe" or ("/" not in rel and rel.endswith("_ExecutionStub.exe")):
                continue
            if rel.startswith("/") or ".." in rel.split("/"):
                raise SystemExit(f"{package}: unsafe name {name}")
            files[rel] = entry
        missing = [n for n in (program, "sq.version", "invar-updater.exe", "resources/build.json") if n not in files]
        if missing:
            raise SystemExit(f"{package} has no {', '.join(missing)} in {APP}")
        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as target:
            src_fp = source.fp
            for rel in sorted(files):
                entry = files[rel]
                data_offset = _can_raw_copy(entry, src_fp, target.fp.tell())
                if data_offset is not None and _write_raw_entry(target, entry, rel, data_offset, src_fp):
                    continue
                info = zipfile.ZipInfo(rel, entry.date_time)
                info.compress_type = zipfile.ZIP_DEFLATED
                with source.open(entry) as src, target.open(info, "w", force_zip64=False) as dst:
                    while block := src.read(1 << 20):
                        dst.write(block)
    print(f"{out}: {len(files)} files")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    unified_archive(*sys.argv[1:])
