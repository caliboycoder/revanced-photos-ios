#!/usr/bin/env python3
"""Read .deb packages without dpkg (Homebrew no longer supports Intel runners)."""
import gzip
import io
import lzma
from pathlib import Path
import tarfile


def _members(deb):
    data = Path(deb).read_bytes()
    assert data.startswith(b"!<arch>\n"), f"{deb}: not an ar archive"
    offset = 8
    while offset + 60 <= len(data):
        header = data[offset : offset + 60]
        name = header[:16].decode().strip().rstrip("/")
        size = int(header[48:58].decode().strip())
        start = offset + 60
        yield name, data[start : start + size]
        offset = start + size + (size & 1)


def _tar(deb, prefix):
    for name, payload in _members(deb):
        if not name.startswith(prefix + ".tar"):
            continue
        if name.endswith(".gz"):
            payload = gzip.decompress(payload)
        elif name.endswith((".xz", ".lzma")):
            payload = lzma.decompress(payload, format=lzma.FORMAT_AUTO)
        else:
            assert name == prefix + ".tar", f"{deb}: unsupported {name}"
        return tarfile.open(fileobj=io.BytesIO(payload))
    raise AssertionError(f"{deb}: no {prefix}.tar")


def extract(deb, destination):
    """Same files as `dpkg-deb -x deb destination`."""
    with _tar(deb, "data") as archive:
        archive.extractall(destination, filter="data")


def control(deb, destination):
    """Same files as `dpkg-deb -e deb destination`."""
    with _tar(deb, "control") as archive:
        archive.extractall(destination, filter="data")


def field(deb, name):
    """Same value as `dpkg-deb -f deb name`."""
    with _tar(deb, "control") as archive:
        member = next(m for m in archive.getmembers() if Path(m.name).name == "control")
        text = archive.extractfile(member).read().decode()
    for line in text.splitlines():
        key, _, value = line.partition(":")
        if key.strip() == name:
            return value.strip()
    return ""
