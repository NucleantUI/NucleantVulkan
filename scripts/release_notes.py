#!/usr/bin/env python3
"""Write a release's notes: what every pull request merged since the last
release said, then the line every release carries.

    release_notes.py X.Y.Z [--head REF] [--repo OWNER/NAME]

Prints Markdown: one section per pull request merged between the release
before X.Y.Z and REF, oldest first, each with the pull request's title and
its description as written — but for its headings, moved one level down so
they sit under the title. A commit that came to master without a pull
request is listed by its first line. The release commits themselves are left
out.

"The release before" is the highest released version below X.Y.Z, so a
version released again covers the same pull requests as the first time, plus
whatever was merged since. With no release before it, the notes are the
closing line alone.

REF is the tag itself unless given: release.yml passes the commit it runs on,
since the tag is only made once the notes are written.

Reads through `gh api` (GH_TOKEN, and GH_REPO or --repo).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

CLOSING = "Prebuilt libraries for every platform; SwiftPM downloads the one it builds for."
VERSION = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
# A squash or merge commit's first line ends with its pull request.
PULL_REQUEST = re.compile(r"\(#(\d+)\)$")
RELEASE_COMMIT = re.compile(r"^Release \d+\.\d+\.\d+: ")
# A heading with room to go one level down.
HEADING = re.compile(r"^#{1,5}\s")
# GitHub refuses a release body past 125,000 characters.
LIMIT = 120_000


def api(path: str):
    output = subprocess.run(["gh", "api", path], check=True, capture_output=True, text=True).stdout
    return json.loads(output)


def version(tag: str) -> tuple[int, int, int] | None:
    match = VERSION.match(tag)
    return (int(match[1]), int(match[2]), int(match[3])) if match else None


def release_before(repo: str, tag: str) -> str | None:
    """The highest released version below `tag`."""
    this = version(tag)
    assert this is not None, f"{tag} is not X.Y.Z"
    earlier: list[tuple[tuple[int, int, int], str]] = []
    page = 1
    while releases := api(f"repos/{repo}/releases?per_page=100&page={page}"):
        for release in releases:
            released = version(release["tag_name"])
            if not release["draft"] and released is not None and released < this:
                earlier.append((released, release["tag_name"]))
        page += 1
    return max(earlier)[1] if earlier else None


def commits_between(repo: str, base: str, head: str) -> list[str]:
    """First lines of the commits after `base` up to `head`, oldest first."""
    lines: list[str] = []
    page = 1
    while True:
        compare = api(f"repos/{repo}/compare/{base}...{head}?per_page=100&page={page}")
        commits = compare["commits"]
        lines += [commit["commit"]["message"].split("\n", 1)[0] for commit in commits]
        if len(lines) >= compare["total_commits"] or not commits:
            return lines
        page += 1


def under_its_title(body: str) -> str:
    """`body` with every heading one level down. Not inside a code fence,
    where a line starting with `#` is a comment."""
    lines: list[str] = []
    fenced = False
    for line in body.split("\n"):
        if line.lstrip().startswith(("```", "~~~")):
            fenced = not fenced
        elif not fenced and HEADING.match(line):
            line = "#" + line
        lines.append(line)
    return "\n".join(lines)


def notes(repo: str, tag: str, head: str) -> str:
    before = release_before(repo, tag)
    if before is None:
        return CLOSING + "\n"

    sections: list[str] = []
    others: list[str] = []
    seen: set[int] = set()
    for line in commits_between(repo, before, head):
        if RELEASE_COMMIT.match(line):
            continue
        match = PULL_REQUEST.search(line)
        if not match:
            others.append(f"- {line}")
            continue
        number = int(match.group(1))
        if number in seen:
            continue
        seen.add(number)
        pull = api(f"repos/{repo}/pulls/{number}")
        body = under_its_title((pull["body"] or "").replace("\r\n", "\n").strip())
        sections.append(f"## {pull['title']} (#{number})\n" + (f"\n{body}\n" if body else ""))

    if others:
        sections.append("## Other changes\n\n" + "\n".join(others) + "\n")
    text = "\n".join(sections + [CLOSING + "\n"])
    if len(text) > LIMIT:
        compare = f"https://github.com/{repo}/compare/{before}...{tag}"
        text = text[:LIMIT].rsplit("\n", 1)[0] + f"\n\n… cut here; the rest is in {compare}\n\n{CLOSING}\n"
    return text


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tag", help="the version being released, X.Y.Z")
    parser.add_argument("--head", help="what the release is made from (default: the tag)")
    parser.add_argument("--repo", default=os.environ.get("GH_REPO") or os.environ.get("GITHUB_REPOSITORY"))
    arguments = parser.parse_args()
    if version(arguments.tag) is None:
        sys.exit(f"error: {arguments.tag} is not X.Y.Z")
    if not arguments.repo:
        sys.exit("error: no repository: pass --repo or set GH_REPO")
    sys.stdout.write(notes(arguments.repo, arguments.tag, arguments.head or arguments.tag))


if __name__ == "__main__":
    main()
