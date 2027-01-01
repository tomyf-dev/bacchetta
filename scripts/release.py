"""Build the local Homebrew source asset. Does not create a tag or publish anything."""
import argparse
import gzip
import hashlib
import io
from pathlib import Path
import plistlib
import re
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[1]
FORMULA = ROOT / "Formula/bacchetta.rb"
INFO_PLIST = "Sources/Menu/Info.plist"
FILES = ("LICENSE", "Package.swift", "scripts/bundle.sh", INFO_PLIST, "scripts/smoke.py")
INPUTS = ("--", *FILES, "Sources", "Tests")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def sources():
    # Read only index blobs. No .git metadata, local paths, build products or Formula.
    if git("diff", "--name-only", *INPUTS) or git("ls-files", "--others", "--exclude-standard", *INPUTS):
        raise SystemExit("Review and stage the release inputs first.")
    files = {}
    for entry in git("ls-files", "--stage", "-z", *INPUTS).split(b"\0"):
        if not entry:
            continue
        info, path = entry.decode().split("\t", 1)
        mode, oid, stage = info.split()
        if mode != "100644" or stage != "0" or (
            path not in FILES and not re.fullmatch(r"(?:Sources|Tests)/(?:\w+/)+\w+(?:\+\w+)?\.swift", path)
        ):
            raise SystemExit("Unexpected input in the release index.")
        files[path] = git("cat-file", "blob", oid)
    if not set(FILES).issubset(files):
        raise SystemExit("Missing required release files.")
    return files


def archive(files, name):
    # Stable file order and metadata keep the digest independent of the checkout.
    output = io.BytesIO()
    with gzip.GzipFile(fileobj=output, mode="wb", mtime=0, compresslevel=9) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for path, content in sorted(files.items()):
                item = tarfile.TarInfo(name + "/" + path)
                item.size = len(content)
                tar.addfile(item, io.BytesIO(content))
    return output.getvalue()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update-formula", action="store_true", help="Write the URL and digest instead of checking them")
    args = parser.parse_args()
    files = sources()
    version = plistlib.loads(files[INFO_PLIST])["CFBundleShortVersionString"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or (
        f'static let version = "{version}"'.encode() not in files["Sources/Bridge/Installation.swift"]
    ):
        raise SystemExit("Check the app and CLI versions.")
    name = f"bacchetta-{version}"
    data = archive(files, name)
    digest = hashlib.sha256(data).hexdigest()
    path = ROOT / ".build" / (name + ".tar.gz")
    url = f"https://github.com/tomyf-dev/bacchetta/releases/download/v{version}/{path.name}"
    current = FORMULA.read_text(encoding="utf-8")
    new, count = re.subn(r'^  url "[^"]+"\n  sha256 "[0-9a-f]{64}"$', f'  url "{url}"\n  sha256 "{digest}"',
                         current, flags=re.MULTILINE)
    if count != 1 or (new != current and not args.update_formula):
        raise SystemExit("Formula mismatch. Inspect the inputs before updating the Formula.")
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(data)
    if new != current:
        FORMULA.write_text(new, encoding="utf-8")
    print(digest, path.name)


if __name__ == "__main__":
    main()
