#!/usr/bin/env python3
"""Checks the browser tests' report and traces for the stack's secrets before CI may upload them.

Usage: scan-artifacts.py <env file> <dir> [<dir> ...]

The env file is the stack's (compose/.env, which make up writes): every value in it of 8 characters
or more is a secret. The directories are Playwright's HTML report and its test results. Each file is
read as bytes, and every zip inside them is opened (traces are zips, and the HTML report keeps its
data as a base64 zip inside index.html). When a secret is found, the file it is in is named (never
the value), every directory given is deleted, so CI has nothing to upload, and the exit status is 1.

It fails closed: a zip it can't open or decode, one nested deeper than it looks, and any error of its
own count as a find, with the same deletion and exit 1.
Exit 0: nothing found, or no env file (a stack without one, like the fake game).
"""
import base64
import binascii
import io
import pathlib
import re
import shutil
import sys
import zipfile

EMBEDDED_ZIP = re.compile(rb"data:application/zip;base64,([A-Za-z0-9+/=]+)")
MAX_DEPTH = 3


def secrets(env_file: pathlib.Path) -> list[bytes]:
    found = []
    for line in env_file.read_text(encoding="utf-8").splitlines():
        key, sep, value = line.partition("=")
        if sep and not key.lstrip().startswith("#") and len(value.strip()) >= 8:
            found.append(value.strip().encode())
    return found


def hits(data: bytes, where: str, needles: list[bytes], depth: int = 0) -> list[str]:
    """Where in this blob (and the zips inside it) a secret appears, or can't be ruled out."""
    out = [where for n in needles if n in data]
    blobs: list[tuple[bytes, str]] = []
    if data[:4] == b"PK\x03\x04":
        blobs.append((data, where))
    for i, m in enumerate(EMBEDDED_ZIP.finditer(data)):
        name = f"{where} (embedded zip {i + 1})"
        try:
            blobs.append((base64.b64decode(m.group(1), validate=True), name))
        except (binascii.Error, ValueError):
            out.append(f"{name} (not valid base64, so it can't be checked)")
    if blobs and depth >= MAX_DEPTH:
        return out + [f"{name} (zips nested deeper than {MAX_DEPTH}, so it can't be checked)" for _, name in blobs]
    for blob, name in blobs:
        try:
            with zipfile.ZipFile(io.BytesIO(blob)) as z:
                for member in z.namelist():
                    out += hits(z.read(member), f"{name}: {member}", needles, depth + 1)
        except Exception as err:  # any zip it can't read: BadZipFile, zlib.error, EOFError, NotImplementedError, ...
            out.append(f"{name} (a zip that can't be read, so it can't be checked: {type(err).__name__})")
    return out


def remove(dirs: list[pathlib.Path]) -> None:
    for d in dirs:
        shutil.rmtree(d, ignore_errors=True)
    left = [str(d) for d in dirs if d.exists()]
    if left:
        print(f"scan-artifacts: couldn't remove {', '.join(left)}", file=sys.stderr)
    else:
        print("scan-artifacts: removed the report and traces, so nothing is uploaded", file=sys.stderr)


def scan(env_file: pathlib.Path, dirs: list[pathlib.Path]) -> int:
    if not env_file.is_file():
        print(f"scan-artifacts: no {env_file}: no stack secrets to look for")
        return 0
    needles = secrets(env_file)
    found: list[str] = []
    files = 0
    for d in dirs:
        for f in sorted(p for p in d.rglob("*") if p.is_file()) if d.is_dir() else []:
            files += 1
            found += hits(f.read_bytes(), str(f), needles)
    if found:
        for where in found:
            print(f"scan-artifacts: a secret from {env_file} is in {where}", file=sys.stderr)
        remove(dirs)
        return 1
    print(f"scan-artifacts: {files} files, {len(needles)} secrets from {env_file}: none found")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    env_file, dirs = pathlib.Path(argv[1]), [pathlib.Path(d) for d in argv[2:]]
    try:
        return scan(env_file, dirs)
    except BaseException as err:  # an error of its own is not a clean scan
        print(f"scan-artifacts: the scan failed ({type(err).__name__}), so it counts as a find", file=sys.stderr)
        remove(dirs)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
