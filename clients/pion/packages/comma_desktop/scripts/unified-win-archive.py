#!/usr/bin/env python3
"""The signed feed's Windows archive from a Velopack package: the files Velopack puts in the install's `current` folder,
`sq.version` with them, so an install the signed feed updated is still one Velopack knows and removes.

    unified-win-archive.py <package.nupkg> <program>.exe <out .zip>

<out> has the files at its top, as Invar's `apply-win` unpacks them into `staged`. Velopack's own programs in the package
(its updater, and the stub that starts the program from the install's root) stay where Velopack put them: not packed.
"""
import sys
import zipfile

APP = "lib/app/"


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
            for rel in sorted(files):
                info = zipfile.ZipInfo(rel, files[rel].date_time)
                info.compress_type = zipfile.ZIP_DEFLATED
                with source.open(files[rel]) as src, target.open(info, "w", force_zip64=False) as dst:
                    while block := src.read(1 << 20):
                        dst.write(block)
    print(f"{out}: {len(files)} files")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    unified_archive(*sys.argv[1:])
