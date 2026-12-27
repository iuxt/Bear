"""Generate the GitHub Release body for the current checkout."""

import argparse
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
START = "<!-- bear:changelog:start -->"
END = "<!-- bear:changelog:end -->"
STABLE_TAG = r"v?[0-9]+\.[0-9]+\.[0-9]+"
# Match the entire subject so e.g. "Release Bear 1.1.1 with …" stays visible.
VERSION_ONLY = re.compile(
    r"(?:chore(?:\(release\))?:\s*)?"
    r"(?:(?:release|bump|update)\s+)?(?:(?:bear|version)\s+)?(?:to\s+)?"
    + STABLE_TAG + r"(?:[-+][0-9a-z.+-]+)?",
    re.IGNORECASE,
)


def release_history(version, repository, *, cwd=None):
    """Return up to 100 unformatted subjects, newest first, and their GitHub URL."""
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=cwd, encoding="utf-8")

    # Restrict describe to reachable stable tags, excluding this release on retries.
    # Git picks the nearest ancestor, even if a more distant tag has a higher version.
    tags = git("tag", "--merged", "HEAD", "--format=%(refname:strip=2)").splitlines()
    matches = [f"--match={tag}" for tag in tags
               if re.fullmatch(STABLE_TAG, tag) and tag.lstrip("v") != version.lstrip("v")]
    revision = "HEAD"
    link = f"commits/{version}"
    if matches:
        previous = git("describe", "--tags", "--abbrev=0", *matches, "HEAD").strip()
        revision = f"refs/tags/{previous}..HEAD"
        link = f"compare/{previous}...{version}"

    log = git("log", "--no-merges", "--format=%s", revision, "--")
    subjects = [s for s in log.split("\n") if s.strip() and not VERSION_ONLY.fullmatch(s.strip())]
    return subjects[:100], f"https://github.com/{repository}/{link}"


def markdown_subject(subject):
    # Keep titles literal, even if they contain HTML, links or nested list markers.
    escaped = re.sub(r"([\\`*_\[\]~<>&])", r"\\\1", subject)
    if escaped.startswith(("#", "+", "-", "=")):
        return "\\" + escaped
    return re.sub(r"^(\d+)([.)])(?=\s|$)", r"\1\\\2", escaped)


def release_body(subjects, url, repository, *, existing="", supplement=""):
    block = [START, "## What's New", ""]
    if subjects:
        block.extend(f"- {markdown_subject(subject)}" for subject in subjects)
        block.append("")
    block.extend([f"[Full Changelog]({url})", END])
    changelog = "\n".join(block)

    if START in existing or END in existing:
        # Never overwrite ambiguous edits or lose text outside the managed block.
        before, _, rest = existing.partition(START)
        _, end, after = rest.partition(END)
        if not end or existing.count(START) != 1 or existing.count(END) != 1:
            raise ValueError("Expected one complete Bear changelog block in the release body")
        return before + changelog + after

    # Migrate the standalone link previously written by gh --generate-notes.
    manual = re.sub(r"(?m)^\*\*Full Changelog\*\*: " + re.escape(url) + r"\r?$", "", existing)
    manual = manual.strip()
    supplement = supplement.strip()
    if supplement and supplement not in manual:
        manual = f"{supplement}\n\n{manual}".strip()
    sections = [changelog]
    if manual:
        sections.append(manual)
    if not re.search(r"(?im)^#{1,6}\s+(?:install\b|installation\b|安装|安裝)", manual):
        base = f"https://github.com/{repository}/blob/HEAD"
        sections.append(f"""## Installation

Download the DMG for Apple Silicon (`arm64`), Intel (`x86_64`) or both (`universal`).
Open the disk image and drag Bear to Applications. Requires macOS 14 or later.

[Installation guide]({base}/README.md#install) · [中文安装说明]({base}/README_zh.md#安装)""")
    return "\n\n".join(sections) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("repository", help="GitHub owner/repo")
    parser.add_argument("--existing", type=Path, help="JSON from gh release view --json body")
    args = parser.parse_args()
    subjects, url = release_history(args.version, args.repository, cwd=ROOT)
    path = ROOT / "docs" / "releases" / f"{args.version}.md"
    supplement = path.read_text(encoding="utf-8") if path.is_file() else ""
    existing = json.loads(args.existing.read_text(encoding="utf-8"))["body"] if args.existing else ""
    print(release_body(subjects, url, args.repository, existing=existing or "", supplement=supplement),
          end="")


if __name__ == "__main__":
    main()
