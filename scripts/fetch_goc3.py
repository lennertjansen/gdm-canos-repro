"""Fetch and verify GOC3 candidates for Table IV from OEDI submission 5997."""

import argparse
import hashlib
import shutil
import tempfile
import urllib.request
import zipfile
from pathlib import Path

DATA = Path(__file__).resolve().parents[1] / "data"
BASE_URL = "https://data.openei.org/files/5997/"
EVENT1 = "C3E1_20230214.zip"
EVENT2 = "C3E2D2_20230510.zip"
SHA256 = {
    EVENT1: "6ab530ef7f2d51f03f50c77d71d3506a2254e7fcfbbd5925556b884919c9c811",
    EVENT2: "34649d509f0a4fd206c66a57ba67b05e51e4d2f9787d73a26f97bae712555ee7",
}


def candidates(stretch):
    # Event 1 labels the 617-bus network N00600.
    cases = [(37, 114), (600, 130)]
    if stretch:
        cases.append((1576, 111))
    for network, scenario in cases:
        for division in range(1, 4):
            folder = f"E1/D{division}/C3E1N{network:05d}D{division}"
            yield EVENT1, f"{folder}/scenario_{scenario}.json"
    if stretch:
        yield EVENT2, "D2/C3E2N01576D2/scenario_111.json"


def verify(path, digest):
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != digest:
            raise ValueError(f"SHA-256 mismatch for {path.name}")


def fetch(filename):
    archive = DATA / "raw" / filename
    archive.parent.mkdir(parents=True, exist_ok=True)
    if archive.exists():
        verify(archive, SHA256[filename])
    else:
        with tempfile.TemporaryDirectory(dir=archive.parent) as tmp:
            partial = Path(tmp) / filename
            with urllib.request.urlopen(BASE_URL + filename, timeout=90) as src:
                with partial.open("wb") as dst:
                    shutil.copyfileobj(src, dst)
            verify(partial, SHA256[filename])
            partial.replace(archive)
    return archive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stretch", action="store_true", help="include 1576-bus cases")
    args = parser.parse_args()
    entries = list(candidates(args.stretch))
    for filename in sorted({archive for archive, _ in entries}):
        with zipfile.ZipFile(fetch(filename)) as archive:
            for source, member in entries:
                if source != filename:
                    continue
                target = DATA / "goc3" / member
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(archive.read(member))
                print(member)


if __name__ == "__main__":
    main()
