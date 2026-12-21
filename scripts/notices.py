# SPDX-License-Identifier: GPL-3.0-only
"""Regenerate production notices from the locked dependencies. Run npm ci in Web first."""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import subprocess

root = Path(__file__).resolve().parents[1]


def go(*args, **options):
    return subprocess.check_output(
        ["go", *args], cwd=root / "Host", env={**os.environ, **options}, text=True
    ).strip()


def write(path, libraries):
    notices = defaultdict(list)
    for name, folder in sorted(libraries.items()):
        files = sorted(p for p in folder.iterdir() if p.is_file() and
                       re.fullmatch(r"(?:licen[cs]e|ofl|copying|notice)(?:[.-].*)?", p.name, re.I))
        if not files:
            raise RuntimeError(f"Missing notice for {name}")
        terms = "\n\n".join(p.read_text().strip() for p in files)
        notices["\n".join(line.rstrip() for line in terms.splitlines())].append(name)
    with path.open("w") as out:
        print("Pairhop third-party notices", file=out)
        for terms, names in notices.items():
            print("", *names, sep="\n", file=out)
            print("", terms, sep="\n", file=out)
    print(f"{path.name} covers {len(libraries)} packages")


# Include every locked Go module, including platform-specific dependencies.
go("mod", "download")
libs = {"Go": Path(go("env", "GOROOT"))}
modules = json.loads(go("mod", "edit", "-json"))["Require"]
for module in modules:
    name, version = module["Path"], module["Version"]
    folder = go("list", "-m", "-f", "{{.Dir}}", name)
    if not folder:
        raise RuntimeError(f"Module unavailable for {name}")
    libs[f"{name} {version}"] = Path(folder)
write(root / "ThirdParty.txt", libs)

web = root / "Web"
# Web deploys on its own. Include the same GPL text in both builds.
(web / "public/license.txt").write_bytes((root / "LICENSE").read_bytes())
packages = json.loads((web / "package-lock.json").read_text())["packages"]
libs = {}
for path, item in packages.items():
    if not path or item.get("dev"):
        continue
    folder = web / path
    manifest = json.loads((folder / "package.json").read_text())
    if item["version"] != manifest["version"]:
        raise RuntimeError(f"Run npm ci in Web to update {path}")
    libs[f"{manifest['name']} {item['version']}"] = folder
write(web / "public/third-party.txt", libs)
