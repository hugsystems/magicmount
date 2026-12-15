"""Read GitHub's latest release JSON from stdin before changing the cask."""
import json
import os
from pathlib import Path
import re
import sys


def updated(cask, latest, release_id, version, sha):
    if (not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)
            or not re.fullmatch(r"[a-f0-9]{64}", sha)
            or str(latest["id"]) != release_id or latest["tag_name"] != "v" + version
            or latest["draft"] or latest["prerelease"] or not latest["published_at"]):
        raise ValueError("Expected release is not published as latest")

    assets = {a["name"]: a for a in latest["assets"] if a["state"] == "uploaded" and a["size"] > 0}
    archive = assets.get(f"MagicMount-{version}.zip", {})
    if "appcast.xml" not in assets or archive.get("digest") != "sha256:" + sha:
        raise ValueError("Missing appcast or incorrect published ZIP digest")

    pattern = r'(?m)^  version "([0-9]+\.[0-9]+\.[0-9]+)"\n  sha256 "([a-f0-9]{64})"$'
    [(previous, digest)] = re.findall(pattern, cask)
    if previous == version and digest == sha:
        return cask
    if tuple(map(int, previous.split("."))) >= tuple(map(int, version.split("."))):
        raise ValueError("Refusing to downgrade or replace an existing version")
    return re.sub(pattern, f'  version "{version}"\n  sha256 "{sha}"', cask)


if __name__ == "__main__":
    path = Path("Casks/magicmount.rb")
    content = updated(path.read_text(), json.load(sys.stdin), os.environ["RELEASE_ID"],
                      os.environ["VERSION"], os.environ["SHA256"])
    path.write_text(content)
