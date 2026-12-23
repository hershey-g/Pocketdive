# SPDX-License-Identifier: GPL-3.0-only
"""Check committed source and prepare a source ZIP or a website with matching source."""

import argparse
import hashlib
import json
import re
import subprocess
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GPL_SHA256 = "3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986"
PRIVATE_NAMES = {
    ".git",
    ".build",
    ".cloudflare",
    ".vercel",
    ".wrangler",
    ".ds_store",
    ".npmrc",
    ".netrc",
    ".ssh",
    ".venv",
    "build",
    "dist",
    "deriveddata",
    "node_modules",
    "test-results",
    "playwright-report",
    "xcuserdata",
    "__pycache__",
    "pairhophost-mac",
    "pairhop-host",
    "pocketdivehost-mac",
    "pocketdive-host",
}
PRIVATE_SUFFIXES = (
    ".app",
    ".cer",
    ".crt",
    ".csr",
    ".dmg",
    ".exe",
    ".har",
    ".ipa",
    ".key",
    ".keychain",
    ".keychain-db",
    ".log",
    ".mobileprovision",
    ".mov",
    ".mp4",
    ".p8",
    ".p12",
    ".pem",
    ".pfx",
    ".pkg",
    ".provisionprofile",
    ".token",
    ".xcarchive",
    ".xcresult",
    ".xcuserstate",
    ".zip",
)

# Cover Pairhop-specific values alongside the general secret scan. Never
# echo the matching bytes or the filename, which could itself be an invite.
SENSITIVE = {
    "pairing link": rb"(?:#|%23)(?:pocket|join)(?:=|%3d)[a-z0-9_-]{40,}",
    "native invitation": rb"\bR1:(?:[0-9]{1,3}\.){3}[0-9]{1,3}:(?:darwin|windows):",
    "private key": rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----",
    "TURN credential": (
        rb"\b(?:TURN_KEY_ID|TURN_KEY_API_TOKEN|TURN_HOST_HASHES|POCKETDIVE_TURN_ACCESS)"
        rb"""["']?\s*[:=]\s*["']?[a-z0-9_./+-]{16,}"""
    ),
    "Apple signing team": rb"\bDEVELOPMENT_TEAM\s*=\s*\"?[A-Z0-9]{10}\b",
    "personal Mac path": rb"/Users/[a-z0-9_.-]+/",
    "deployment identifier": rb"\b(?:prj|team|dpl)_[a-z0-9]{16,}",
}
PATTERNS = {name: re.compile(pattern, re.IGNORECASE) for name, pattern in SENSITIVE.items()}


def check_entry(name, mode, data):
    if mode not in (0o100644, 0o100755):
        raise ValueError("Links and submodules require separate review")
    parts = name.casefold().split("/")
    if (
        "\\" in name
        or ":" in name
        or not name.isprintable()
        or any(
            part in ("", ".", "..")
            or part in PRIVATE_NAMES
            or part.startswith((".env", ".dev.vars"))
            or part.endswith(PRIVATE_SUFFIXES)
            for part in parts
        )
        or name.casefold() == "host/host"
    ):
        raise ValueError("Private or generated path in source")
    for label, pattern in PATTERNS.items():
        if pattern.search(name.encode()) or pattern.search(data):
            raise ValueError(f"Review possible {label} privately")


def check_license(files):
    if hashlib.sha256(files["LICENSE"]).hexdigest() != GPL_SHA256:
        raise ValueError("Expected the unmodified GPL version 3 text")
    if files["Web/public/license.txt"] != files["LICENSE"]:
        raise ValueError("Regenerate Web/public/license.txt with scripts/notices.py")
    for path in ("ThirdParty.txt", "Web/public/third-party.txt"):
        if not files[path].strip():
            raise ValueError("Missing third-party notices")
    manifest = json.loads(files["Web/package.json"])
    lock = json.loads(files["Web/package-lock.json"])["packages"][""]
    if any(item.get("license") != "GPL-3.0-only" for item in (manifest, lock)):
        raise ValueError("Check the web license and lockfile")
    if manifest.get("private") is not True:
        raise ValueError("Keep accidental npm publication disabled")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def snapshot(tree="HEAD"):
    files, modes = {}, {}
    # Read Git objects directly, bypassing local files, filters and export rules.
    entries = git("ls-tree", "-rz", "--full-tree", tree).split(b"\0")
    for entry in filter(None, entries):
        metadata, raw_name = entry.split(b"\t", 1)
        mode, kind, oid = metadata.split()
        if kind != b"blob":
            raise ValueError("Unexpected Git object in source")
        name = raw_name.decode()
        data = git("cat-file", "blob", oid.decode())
        check_entry(name, int(mode, 8), data)
        files[name] = data
        modes[name] = int(mode, 8)
    check_license(files)
    return files, modes


def write_zip(path, files, modes):
    # A fixed timestamp and no commit comment keep identities out of the ZIP.
    with zipfile.ZipFile(path, "x") as archive:
        for name, data in sorted(files.items()):
            info = zipfile.ZipInfo("Pairhop/" + name)
            info.create_system = 3
            info.external_attr = modes[name] << 16
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)


def stage_web(path, files, modes):
    """Build an isolated web tree and source download from the same commit."""
    path.mkdir()
    for name, data in files.items():
        if name.startswith("Web/"):
            target = path / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            target.chmod(modes[name] & 0o777)
    public = path / "Web/public/source"
    public.mkdir()
    archive = public / "Pairhop-source.zip"
    write_zip(archive, files, modes)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (public / "SHA256SUMS.txt").write_text(f"{digest}  {archive.name}\n", encoding="ascii")
    (public / "security.txt").write_bytes(files["SECURITY.md"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    outputs = parser.add_mutually_exclusive_group()
    outputs.add_argument("--output", type=Path, help="New ZIP path for the committed HEAD")
    outputs.add_argument("--stage-web", type=Path, help="New folder for Web and the matching source ZIP")
    args = parser.parse_args()
    if (args.output or args.stage_web) and git("status", "--porcelain", "--untracked-files=no"):
        parser.error("Commit or set aside tracked changes before exporting HEAD")
    try:
        files, modes = snapshot()
        if args.output:
            write_zip(args.output, files, modes)
        if args.stage_web:
            stage_web(args.stage_web, files, modes)
    except FileExistsError:
        parser.error("Choose a new output path")
    except (KeyError, ValueError) as error:
        parser.error(str(error))
    print(f"Checked {len(files)} committed files at HEAD")


if __name__ == "__main__":
    main()
