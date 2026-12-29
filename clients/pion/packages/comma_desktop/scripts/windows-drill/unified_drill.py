#!/usr/bin/env python3
"""The packages of the drill's hop to Invar's updater (unified-hop.ps1), made from the packaging workflow's: the one
difference is the update key in build.json, a throwaway one of this run, as the drill cannot sign with the real one.

    unified_drill.py rekey <artifact dir> <out dir> <public key>
        a Velopack package's artifact folder (release/, SHA256SUMS), its feed files' digests and sizes with it
    unified_drill.py archive <archive .zip> <out dir> <public key> <kind> <channel> [--build <n>] [--program <name>=<file>]
        the signed feed's archive, and `payload.json` beside it for `invar-updater.exe sign-manifest`; --build: another
        build number; --program: this file in the program's place (a build that does not run)
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import zipfile


def digests(path):
    sha1, sha256 = hashlib.sha1(), hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(1 << 20):
            sha1.update(block)
            sha256.update(block)
    return sha1.hexdigest(), sha256.hexdigest(), os.path.getsize(path)


def rewrite(source, out, name, change, replaced=None):
    """`source` with its entry `name` (a JSON object) as `change` leaves it, and `replaced` {entry: file}."""
    replaced = replaced or {}
    with zipfile.ZipFile(source) as src, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as dst:
        names = set(src.namelist())
        for need in (name, *replaced):
            if need not in names:
                raise SystemExit(f"{source} has no {need}")
        for entry in src.infolist():
            data = src.read(entry)
            if entry.filename == name:
                build = json.loads(data)
                change(build)
                data = (json.dumps(build, indent=2) + "\n").encode()
            elif entry.filename in replaced:
                with open(replaced[entry.filename], "rb") as f:
                    data = f.read()
            info = zipfile.ZipInfo(entry.filename, entry.date_time)
            info.compress_type = entry.compress_type
            info.external_attr = entry.external_attr
            dst.writestr(info, data)
    return build


def rekey(source, out, key):
    release = os.path.join(source, "release")
    target = os.path.join(out, "release")
    os.makedirs(target)
    (package,) = [f for f in os.listdir(release) if f.endswith("-full.nupkg")]
    for f in os.listdir(release):
        if f != package and os.path.isfile(os.path.join(release, f)):
            shutil.copyfile(os.path.join(release, f), os.path.join(target, f))
    made = os.path.join(target, package)
    rewrite(os.path.join(release, package), made, "lib/app/resources/build.json", lambda b: b.update(updateKeys={"active": key}))
    sha1, sha256, size = digests(made)
    for f in sorted(os.listdir(target)):
        path = os.path.join(target, f)
        if re.fullmatch(r"releases\.[a-z]+\.json", f):
            with open(path, encoding="utf-8-sig") as h:
                feed = json.load(h)
            (asset,) = [a for a in feed["Assets"] if a["FileName"] == package]
            asset.update(SHA1=sha1.upper(), SHA256=sha256.upper(), Size=size)
            with open(path, "w", encoding="utf-8", newline="") as h:
                json.dump(feed, h, separators=(",", ":"))
        elif f.startswith("RELEASES"):
            with open(path, encoding="utf-8", newline="") as h:
                text = h.read()
            text, n = re.subn(r"[0-9A-Fa-f]{40} " + re.escape(package) + r" \d+", f"{sha1.upper()} {package} {size}", text)
            if n != 1:
                raise SystemExit(f"{f} names {package} {n} times")
            with open(path, "w", encoding="utf-8", newline="") as h:
                h.write(text)
    with open(os.path.join(out, "SHA256SUMS"), "w", encoding="utf-8", newline="\n") as h:
        for f in sorted(os.listdir(target)):
            h.write(f"{digests(os.path.join(target, f))[1]}  release/{f}\n")


def archive(source, out, key, kind, channel, build=None, program=None):
    os.makedirs(out)

    def change(b):
        b["updateKeys"] = {"active": key}
        if build:
            b["versionCode"] = build

    unmade = os.path.join(out, "archive.tmp")
    made = rewrite(source, unmade, "resources/build.json", change, dict([program.split("=", 1)]) if program else {})
    code = made["versionCode"]
    # (Invar reads the build's number from the archive's name)
    name = f"windows-x64-{code}-Drill-{code}-x64-win.zip"
    os.replace(unmade, os.path.join(out, name))
    _, sha256, size = digests(os.path.join(out, name))
    payload = {"kind": kind, "channel": channel, "version": made["version"], "build": code, "file": name, "sha256": sha256, "size": size}
    with open(os.path.join(out, "payload.json"), "w", encoding="utf-8", newline="\n") as h:
        json.dump(payload, h)
    print(json.dumps(payload))


def main(argv):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)
    r = sub.add_parser("rekey")
    a = sub.add_parser("archive")
    for c in (r, a):
        c.add_argument("source")
        c.add_argument("out")
        c.add_argument("key")
    a.add_argument("kind")
    a.add_argument("channel")
    a.add_argument("--build", type=int)
    a.add_argument("--program")
    o = vars(p.parse_args(argv))
    {"rekey": rekey, "archive": archive}[o.pop("command")](**o)


if __name__ == "__main__":
    main(sys.argv[1:])
