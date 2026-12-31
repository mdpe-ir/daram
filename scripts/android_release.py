"""Compare the entire push with its previous tip and prepare release notes."""
import os
from pathlib import Path
import re
import subprocess


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def parse(version):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+\+[1-9][0-9]*", version):
        raise ValueError("Expected pubspec version x.y.z+build")
    name, build = version.split("+")
    return tuple(map(int, name.split("."))), int(build)


def upgrade(old, new):
    old_name, old_build = parse(old)
    new_name, new_build = parse(new)
    return new_name >= old_name and new_build > old_build


def changes(text, version):
    for block in re.split(r"^## +", text, flags=re.M):
        title, _, body = block.partition("\n")
        if title.strip() == f"[{version}]":
            return body.strip()
    return ""


def version_at(ref):
    text = git("show", f"{ref}:pubspec.yaml")
    return re.search(r"^version:\s*(\S+)", text, re.M)[1]


def main():
    before = os.environ["BEFORE"]
    if before == "0" * 40:
        print("No previous main tip to compare.")
        return
    old, new = version_at(before), version_at("HEAD")
    tag = f"v{new}"
    if not upgrade(old, new) or git("tag", "--list", tag):
        print(f"Skipping {old} -> {new}: no upgrade or tag already exists.")
        return
    name, build = new.split("+")
    notes = changes(Path("CHANGELOG.md").read_text(), new)
    if not notes:
        previous = git("log", "-1", "--format=%H", "-G", "^version:", before, "--", "pubspec.yaml")
        notes = git("log", "--no-merges", "--format=- %s (%h)", f"{previous or before}..HEAD")
    Path("release-notes.md").write_text(
        f"## دارام {name} · ساخت {build}\n\n{notes}\n\n"
        "### نصب اندروید\n\n"
        "برای بیشتر گوشی‌ها فایل `arm64-v8a` را بگیر. برای گوشی‌های ۳۲ بیتی "
        "از `armeabi-v7a` و برای شبیه‌سازهای اینتل از `x86_64` استفاده کن. "
        "فقط یکی از این فایل‌ها را نصب کن.\n"
    )
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"tag={tag}\nname={name}\nbuild={build}", file=output)


if __name__ == "__main__":
    main()
