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
import zipfile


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


def desktop_zip(root, dest):
    with zipfile.ZipFile(dest, "w") as archive:
        for path in entries(root):
            st = path.lstat()
            directory = stat.S_ISDIR(st.st_mode)
            name = path.relative_to(root.parent).as_posix()
            # ZipInfo defaults to the first DOS date, independent of local time.
            info = zipfile.ZipInfo(name + ("/" if directory else ""))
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


def tar_gz(root, dest, native):
    with dest.open("wb") as out, gzip.GzipFile(filename="", mode="wb", fileobj=out, mtime=0, compresslevel=6) as gz:
        with tarfile.open(fileobj=gz, mode="w") as archive:
            for path in entries(root):
                name = path.relative_to(root if native else root.parent).as_posix()
                info = archive.gettarinfo(str(path), name)
                info.uid = info.gid = info.mtime = 0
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


if __name__ == "__main__":
    extra = sys.argv[3:]
    if extra not in ([], ["--native"]):
        sys.exit("usage: package-archive.py SOURCE OUTPUT [--native]")
    source, output = map(Path, sys.argv[1:3])
    if output.suffix == ".zip":
        desktop_zip(source, output)
    else:
        tar_gz(source, output, extra == ["--native"])
