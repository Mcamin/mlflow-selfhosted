#!/usr/bin/env python3
"""Copy README.md to the description of a Docker Hub repository.

Docker Hub shows the README on its own, without the files of this repository,
so relative links and in-page anchors are rewritten to absolute GitHub links.

    DOCKERHUB_USERNAME=... DOCKERHUB_TOKEN=... \\
      scripts/dockerhub-description.py <namespace/repository> [--dry-run]

The token needs the "Read, Write, Delete" scope (Docker Hub requires it to edit
a repository). Environment:
    GITHUB_REPOSITORY   owner/repo used for the links (default Mcamin/mlflow-selfhosted)
    GITHUB_REF_NAME     branch used for file links (default master)
Exit codes: 0 updated (or dry run), 1 API or input error, 2 usage.
"""

import json
import os
import re
import sys
import urllib.error
import urllib.request

SHORT_DESCRIPTION = "MLflow tracking server: official full image, non-root, login on by default. Signed."
FULL_LIMIT = 25000  # Docker Hub's maximum for full_description
SHORT_LIMIT = 100

LINK = re.compile(r"\]\((?!https?://|mailto:)([^)\s]+)\)")


def absolute_links(text: str, repo: str, ref: str) -> str:
    base = f"https://github.com/{repo}"

    def fix(match: re.Match) -> str:
        target = match.group(1)
        if target.startswith("#"):
            return f"]({base}{target})"
        path = target[2:] if target.startswith("./") else target
        return f"]({base}/blob/{ref}/{path})"

    return LINK.sub(fix, text)


def call(method: str, url: str, body: dict, token: str | None = None) -> dict:
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(url, data=json.dumps(body).encode(), headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace")[:300]
        raise SystemExit(f"{method} {url}: HTTP {error.code} {detail}") from None


def main() -> int:
    args = [a for a in sys.argv[1:] if a != "--dry-run"]
    dry_run = "--dry-run" in sys.argv[1:]
    if len(args) != 1 or args[0].count("/") != 1:
        print(__doc__, file=sys.stderr)
        return 2
    repository = args[0]

    repo = os.environ.get("GITHUB_REPOSITORY", "Mcamin/mlflow-selfhosted")
    ref = os.environ.get("GITHUB_REF_NAME", "master")
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    with open(os.path.join(root, "README.md"), encoding="utf-8") as f:
        full = absolute_links(f.read(), repo, ref)

    if len(full) > FULL_LIMIT:
        print(f"README is {len(full)} characters, Docker Hub allows {FULL_LIMIT}", file=sys.stderr)
        return 1
    if len(SHORT_DESCRIPTION) > SHORT_LIMIT:
        print(f"short description is {len(SHORT_DESCRIPTION)} characters, Docker Hub allows {SHORT_LIMIT}", file=sys.stderr)
        return 1

    if dry_run:
        sys.stdout.write(full)
        return 0

    username = os.environ.get("DOCKERHUB_USERNAME", "")
    password = os.environ.get("DOCKERHUB_TOKEN", "")
    if not username or not password:
        print("DOCKERHUB_USERNAME and DOCKERHUB_TOKEN must be set", file=sys.stderr)
        return 1

    login = call("POST", "https://hub.docker.com/v2/auth/token", {"identifier": username, "secret": password})
    token = login.get("access_token")
    if not token:
        print("Docker Hub login returned no access token", file=sys.stderr)
        return 1

    result = call(
        "PATCH",
        f"https://hub.docker.com/v2/repositories/{repository}/",
        {"description": SHORT_DESCRIPTION, "full_description": full},
        token,
    )
    stored = (result.get("full_description") or "").strip()
    if stored != full.strip():
        print(f"Docker Hub did not store the new description ({len(stored)} of {len(full)} characters)", file=sys.stderr)
        return 1
    print(f"Updated the description of {repository} ({len(full)} characters)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
