#!/usr/bin/env python3
"""Export the same dylib from the injection deb for LiveContainer's tweak importer."""
from pathlib import Path
import shutil, sys, tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import debfile

source = max(Path("Jailed/packages").glob("*.deb"), key=lambda p: p.stat().st_mtime)
out = Path("packages/jailed")
out.mkdir(parents=True, exist_ok=True)
shutil.copyfile(source, out / "gotohp-tweak-jailed.deb")
shutil.copyfile(".build/ThirdPartyNotices.txt", out / "ThirdPartyNotices.txt")
with tempfile.TemporaryDirectory() as d:
    debfile.extract(source, d)
    shutil.copyfile(
        Path(d) / "Library/MobileSubstrate/DynamicLibraries/GunshotJailed.dylib",
        out / "GunshotJailed.dylib",
    )
