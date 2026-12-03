#!/usr/bin/env python3
"""Checks the browser tests' report and traces for the stack's secrets before CI may upload them.

Usage: scan-artifacts.py <env file> <dir> [<dir> ...]

The env file is the stack's (compose/.env, which make up writes): every value in it of 8 characters
or more is a secret. The directories are Playwright's HTML report and its test results. Each file is
read as bytes, and every zip inside them is opened (traces are zips, and the HTML report keeps its
data as a base64 zip inside index.html). When a secret is found, the file it is in is named (never
the value), every directory given is deleted, so CI has nothing to upload, and the exit status is 1.
Exit 0: nothing found, or no env file (a stack without one, like the fake game).
"""
import base64
import io
import pathlib
import re
import shutil
import sys
import zipfile

EMBEDDED_ZIP = re.compile(rb"data:application/zip;base64,([A-Za-z0-9+/=]+)")


def secrets(env_file: pathlib.Path) -> list[bytes]:
    found = []
    for line in env_file.read_text(encoding="utf-8").splitlines():
        key, sep, value = line.partition("=")
        if sep and not key.lstrip().startswith("#") and len(value.strip()) >= 8:
            found.append(value.strip().encode())
    return found


def hits(data: bytes, where: str, needles: list[bytes], depth: int = 0) -> list[str]:
    """Where in this blob (and the zips inside it) a secret appears."""
    out = [where for n in needles if n in data]
    if depth > 3:
        return out
    blobs = []
    if data[:4] == b"PK\x03\x04":
        blobs.append((data, where))
    for i, m in enumerate(EMBEDDED_ZIP.finditer(data)):
        blobs.append((base64.b64decode(m.group(1)), f"{where} (embedded zip {i + 1})"))
    for blob, name in blobs:
        try:
            with zipfile.ZipFile(io.BytesIO(blob)) as z:
                for member in z.namelist():
                    out += hits(z.read(member), f"{name}: {member}", needles, depth + 1)
        except zipfile.BadZipFile:
            out.append(f"{name} (a zip that can't be read, so it can't be checked)")
    return out


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    env_file, dirs = pathlib.Path(argv[1]), [pathlib.Path(d) for d in argv[2:]]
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
        for d in dirs:
            shutil.rmtree(d, ignore_errors=True)
        print("scan-artifacts: removed the report and traces, so nothing is uploaded", file=sys.stderr)
        return 1
    print(f"scan-artifacts: {files} files, {len(needles)} secrets from {env_file}: none found")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
