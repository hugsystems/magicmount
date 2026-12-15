"""Choose a stable version relative to the most recent published release."""
import re
import sys


def parts(value):
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:[.](?:0|[1-9][0-9]*)){2}", value):
        raise ValueError("Expected a stable version like 1.2.3")
    return tuple(map(int, value.split(".")))


def select_version(tag, requested):
    if not tag.startswith("v"):
        raise ValueError("Unexpected release tag")
    current = parts(tag[1:])
    if requested:
        if parts(requested) <= current:
            raise ValueError("Version must increase")
        return requested
    # This source tree introduces AD and per-account mounts in 1.1.0.
    minimum = "1.1.0"
    if current < parts(minimum):
        return minimum
    major, minor, patch = current
    return f"{major}.{minor}.{patch + 1}"


if __name__ == "__main__":
    print(select_version(*sys.argv[1:]))
