# SPDX-License-Identifier: GPL-3.0-only
"""Prepare a Mac download in a new local folder. Never deploy or publish."""

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

import source


def run(*args, cwd=None):
    subprocess.run(args, check=True, cwd=cwd)


def signing_config():
    signer = os.environ.get("POCKETDIVE_SIGNER", "")
    profile = os.environ.get("POCKETDIVE_NOTARY_PROFILE", "")
    if not re.fullmatch(r"Developer ID Application: .+ \([A-Z0-9]{10}\)", signer):
        raise ValueError("Set POCKETDIVE_SIGNER to the full Developer ID Application identity")
    identities = subprocess.check_output(
        ["security", "find-identity", "-v", "-p", "codesigning"], text=True
    )
    if f'"{signer}"' not in identities:
        raise ValueError("That Developer ID and private key must be available in Keychain")
    if not profile:
        raise ValueError("Set POCKETDIVE_NOTARY_PROFILE to a notarytool Keychain profile name")
    return signer, profile


def check_signature(details, signer):
    fields = details.splitlines()
    if (
        f"Authority={signer}" not in fields
        or f"TeamIdentifier={signer[-11:-1]}" not in fields
        or not any(line.startswith("Timestamp=") for line in fields)
        or not any("flags=" in line and "runtime" in line for line in fields)
    ):
        raise ValueError(
            "Missing Developer ID signature, matching team, hardened runtime or timestamp"
        )


def verify(app, project, signer):
    contents = app / "Contents"
    helper = contents / "Helpers/pairhop-host"
    run("bash", project / "Mac/verify-target.sh", contents / "MacOS/Pairhop", helper)
    for binary in (app, helper):
        run("codesign", "--verify", "--strict", "--deep", binary)
        if signer:
            details = subprocess.check_output(
                ["codesign", "--display", "--verbose=4", binary],
                stderr=subprocess.STDOUT,
                text=True,
            )
            check_signature(details, signer)
    for src, dest in [("LICENSE", "PairhopLicense.txt"), ("ThirdParty.txt", "ThirdParty.txt")]:
        run("cmp", project / src, contents / "Resources" / dest)
    run("cmp", project / "Mac/Info.plist", contents / "Info.plist")
    if any(app.rglob("*.pkg")):
        raise ValueError("Remove the vendor installer from the application")


def notarize(archive, app, profile):
    result = json.loads(
        subprocess.check_output(
            [
                "xcrun",
                "notarytool",
                "submit",
                archive,
                "--keychain-profile",
                profile,
                "--wait",
                "--output-format",
                "json",
            ]
        )
    )
    if result.get("status") != "Accepted":
        raise ValueError(
            f"Apple did not accept the app. Check the notary log for {result.get('id')}"
        )
    run("xcrun", "stapler", "staple", app)


def assess(app):
    run("xcrun", "stapler", "validate", app)
    run("spctl", "--assess", "--type", "execute", "--verbose=4", app)
    run("syspolicy_check", "distribution", app)


def stage_signed_web(destination, files, modes, archive):
    # Keep existing /source links working when the Mac download goes live.
    source.stage_web(destination, files, modes)
    web = destination / "Web"
    if (web / "public/source/Pairhop-source.zip").read_bytes() != archive.read_bytes():
        raise ValueError("Public source differs from the source used to build the Mac app")
    return web / "downloads"


def prepare(work, output, signed):
    signer, profile = signing_config() if signed else ("", "")
    if source.git("status", "--porcelain", "--untracked-files=no"):
        raise ValueError("Commit or set aside tracked changes first")
    files, modes = source.snapshot()
    version = plistlib.loads(files["Mac/Info.plist"])["CFBundleShortVersionString"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Invalid Mac version")
    prefix = "Pairhop-" + version
    archive = work / (prefix + "-source.zip")
    source.write_zip(archive, files, modes)
    run("unzip", "-q", archive, "-d", work)
    project = work / "Pairhop"
    # Build only what is in the corresponding source ZIP. Force local rehearsal
    # to stay ad hoc even if the caller normally signs development builds.
    subprocess.run(
        ["bash", "setup-mac.sh"],
        cwd=project,
        check=True,
        env={**os.environ, "POCKETDIVE_SIGNER": signer or "-"},
    )
    (initial,) = (project / "dist").glob("release.*/Pairhop-Mac.zip")
    run("ditto", "-x", "-k", initial, work / "unpacked")
    app = work / "unpacked/Pairhop.app"
    verify(app, project, signer)
    if signed:
        notarize(initial, app, profile)
    destination = work / "stage"
    if signed:
        downloads = stage_signed_web(destination, files, modes, archive)
        package = downloads / (prefix + "-Mac.zip")
    else:
        downloads = destination
        package = downloads / (prefix + "-DEVELOPMENT-ONLY.zip")
    downloads.mkdir(parents=True)
    # ZIP files cannot themselves be stapled. Rebuild from the ticketed app
    # and run the final checks on a fresh extraction of the exact download.
    run("ditto", "-c", "-k", "--keepParent", app, package)
    run("ditto", "-x", "-k", package, work / "verify")
    restored = work / "verify/Pairhop.app"
    verify(restored, project, signer)
    if signed:
        assess(restored)
    shutil.copyfile(archive, downloads / archive.name)
    (downloads / "SHA256SUMS.txt").write_text(
        "".join(
            f"{hashlib.sha256(file.read_bytes()).hexdigest()}  {file.name}\n"
            for file in (package, downloads / archive.name)
        )
    )
    # The final destination may be on a different volume. Only copy regular
    # files there, verify the copied ZIP bytes and promote the tree atomically.
    with tempfile.TemporaryDirectory(dir=output.parent) as folder:
        result = Path(folder) / "verified"
        shutil.copytree(destination, result, copy_function=shutil.copyfile)
        copied = result / downloads.relative_to(destination)
        run("shasum", "-a", "256", "-c", "SHA256SUMS.txt", cwd=copied)
        if output.exists():
            raise ValueError("Output directory appeared during preparation")
        result.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="A new folder outside the checkout")
    actions = parser.add_mutually_exclusive_group(required=True)
    actions.add_argument(
        "--rehearse", action="store_true", help="Only create a local development build"
    )
    actions.add_argument(
        "--notarize", action="store_true", help="Sign, submit to Apple and stage locally"
    )
    args = parser.parse_args()
    out = args.output.resolve()
    if out.exists() or not out.parent.is_dir() or source.ROOT in out.parents:
        parser.error("Choose a new directory outside the checkout with an existing parent")
    try:
        # File providers may mutate Finder metadata on a loose .app. Keep all
        # extractions, signing and assessments on local temporary storage.
        with tempfile.TemporaryDirectory() as folder:
            prepare(Path(folder), out, args.notarize)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(
        "Signed website staged locally."
        if args.notarize
        else "Development only. Do not distribute."
    )


if __name__ == "__main__":
    main()
