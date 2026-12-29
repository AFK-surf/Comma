"""Write desktop packages and Station native parts in a stable order."""
import gzip
import io
import json
import os
from pathlib import Path
import shutil
import stat
import sys
import tarfile
import time
import zipfile

DOS_MIN_MTIME = 315532800   # 1980-01-01 00:00:00 UTC
DOS_MAX_MTIME = 4354819199  # 2107-12-31 23:59:59 UTC
GZIP_MAX_MTIME = 0xFFFFFFFF


def entries(root):
    yield root
    for path in sorted(root.iterdir()):
        if not path.is_symlink() and path.is_dir():
            yield from entries(path)
        else:
            yield path


def mode(bits):
    if stat.S_ISLNK(bits):
        return 0o777
    return 0o755 if stat.S_ISDIR(bits) or bits & 0o111 else 0o644


def desktop_zip(root, dest, mtime=None):
    # Default to the first DOS date (1980-01-01) when --mtime is omitted; callers can pass a
    # deterministic per-build Unix timestamp so macOS LaunchServices sees a distinct .app mtime.
    date_time = time.gmtime(mtime)[:6] if mtime is not None else (1980, 1, 1, 0, 0, 0)
    with zipfile.ZipFile(dest, "w") as archive:
        for path in entries(root):
            st = path.lstat()
            directory = stat.S_ISDIR(st.st_mode)
            name = path.relative_to(root.parent).as_posix()
            info = zipfile.ZipInfo(name + ("/" if directory else ""), date_time=date_time)
            info.create_system = 3
            info.external_attr = (stat.S_IFMT(st.st_mode) | mode(st.st_mode)) << 16
            if directory:
                info.external_attr |= 0x10
                archive.writestr(info, b"")
            elif stat.S_ISLNK(st.st_mode):
                archive.writestr(info, os.fsencode(os.readlink(path)))
            else:
                info.compress_type = zipfile.ZIP_DEFLATED
                info.file_size = st.st_size
                with path.open("rb") as src, archive.open(info, "w") as out:
                    shutil.copyfileobj(src, out)


def tar_gz(root, dest, native, mtime=0):
    with dest.open("wb") as out, gzip.GzipFile(filename="", mode="wb", fileobj=out, mtime=mtime, compresslevel=6) as gz:
        with tarfile.open(fileobj=gz, mode="w") as archive:
            for path in entries(root):
                name = path.relative_to(root if native else root.parent).as_posix()
                info = archive.gettarinfo(str(path), name)
                info.uid = info.gid = 0
                info.mtime = mtime
                info.uname = info.gname = ""
                info.mode = mode(path.lstat().st_mode)
                if not info.isfile():
                    archive.addfile(info)
                elif native and name == "manifest.json":
                    # Keep the build identity. Cache location, host and time stay local.
                    manifest = json.loads(path.read_bytes())
                    for key in ("from", "host", "builtAt"):
                        manifest.pop(key, None)
                    data = (json.dumps(manifest, sort_keys=True, indent=2) + "\n").encode()
                    info.size = len(data)
                    archive.addfile(info, io.BytesIO(data))
                else:
                    with path.open("rb") as src:
                        archive.addfile(info, src)


def parse_args(argv):
    usage = "usage: package-archive.py SOURCE OUTPUT [--native] [--mtime UNIX_SECONDS]"
    if len(argv) < 3:
        sys.exit(usage)
    source, output = Path(argv[1]), Path(argv[2])
    native = False
    mtime = None
    i = 3
    while i < len(argv):
        arg = argv[i]
        if arg == "--native" and not native:
            native = True
            i += 1
        elif arg == "--mtime" and mtime is None and i + 1 < len(argv):
            raw = argv[i + 1]
            try:
                val = int(raw)
            except ValueError:
                sys.exit(f"package-archive.py: --mtime must be an integer (got {raw!r})")
            if val < 0:
                sys.exit(f"package-archive.py: --mtime must be non-negative (got {raw!r})")
            mtime = val
            i += 2
        else:
            sys.exit(usage)
    if mtime is not None:
        if output.suffix == ".zip":
            if mtime < DOS_MIN_MTIME or mtime > DOS_MAX_MTIME:
                sys.exit(
                    f"package-archive.py: --mtime for .zip must be in DOS range "
                    f"[{DOS_MIN_MTIME}, {DOS_MAX_MTIME}] (got {mtime})"
                )
        elif mtime > GZIP_MAX_MTIME:
            sys.exit(f"package-archive.py: --mtime for .tar.gz must be <= {GZIP_MAX_MTIME} (got {mtime})")
    return source, output, native, mtime


if __name__ == "__main__":
    source, output, native, mtime = parse_args(sys.argv)
    if output.suffix == ".zip":
        if native:
            sys.exit("package-archive.py: --native is only supported for tar.gz archives")
        desktop_zip(source, output, mtime=mtime)
    else:
        tar_gz(source, output, native, mtime=0 if mtime is None else mtime)
