"""Check a PR's visual review without checking out or executing caller code."""
import base64
import hashlib
import io
import json
import os
import re
import sys
from urllib.request import Request, urlopen

from PIL import Image

RULES = {"phone", "duplication", "copy", "inline_edit", "decision_value",
         "consequences", "whole_page", "states_layout"}
VISUAL = {"claude-fable-5-2", "claude-opus-5-5", "claude-opus-5-6",
          "gpt-6-astra", "gpt-6.2-astra", "gpt-6.3-astra"}
SLOTS = {"before390", "after390", "before1280", "after1280"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def visible(path):
    path = path.lower()
    if re.search(r"(^|/)(__tests__|tests?|specs?|__mocks__|e2e)/|[.](spec|test)[.]", path):
        return False
    return bool(re.search(
        r"\.(tsx|jsx|s?css|sass|less|html?|vue|svelte|mjml|hbs|handlebars|mustache|ejs|twig|liquid|jinja2?|pug|erb|astro|mdx)$"
        r"|(^|[/_.-])(e?mails?|messages?|notifications?|templates?)([/_.-]|$)", path))


def picture(raw, width):
    require(len(raw) <= 8_000_000, "PNG too large")
    with Image.open(io.BytesIO(raw), formats=["PNG"]) as image:
        require(image.width == width and 200 <= image.height <= 8000 and not image.is_animated,
                "Wrong screenshot dimensions or animated PNG")
        image.verify()
    with Image.open(io.BytesIO(raw), formats=["PNG"]) as image:
        rgba = image.convert("RGBA")
        require(rgba.getchannel("A").getextrema() == (255, 255), "Use opaque screenshots")
        rgb = rgba.convert("RGB")
        # Reject flat backgrounds, near-solid placeholders and isolated dots.
        thumb = rgb.resize((128, 128))
        require(any(hi - lo >= 12 for lo, hi in thumb.getextrema()) and
                max(n for n, _ in thumb.getcolors(128 * 128)) < 0.995 * 128 * 128,
                "Blank or nearly blank screenshot")
        return hashlib.sha256(rgb.tobytes()).digest()


def text(value):
    return isinstance(value, str) and len(value.strip()) >= 8 and value.strip().lower() not in {
        "not applicable", "placeholder", "todo todo"}


def validate(record, head, fetch):
    require(record["head"] == head, "Stale design review")
    require(record["privacyReviewed"] is True, "Confirm synthetic or redacted captures")
    require(record["change"] in ("changed", "unchanged", "new", "redesign"), "Unknown change type")
    if record["change"] in ("new", "redesign"):
        require(text(record["ownerApproval"]), "Missing owner approval reference")
    roles = [record[key] for key in ("designer", "coder", "reviewer")]
    models = [r["model"].strip().lower().split("/")[-1].removesuffix("[1m]") for r in roles]
    threads = [r["thread"].strip().lower() for r in roles]
    require(len(set(models)) == len(set(threads)) == 3 and
            all(re.fullmatch(r"[a-z0-9][a-z0-9._/-]{2,100}", m) for m in models) and
            all(re.fullmatch(r"(thr_[a-z0-9]{6,}|[0-9a-f]{8}(?:-?[0-9a-f]{4}){3}-?[0-9a-f]{12})", t) for t in threads),
            "Use three distinct model IDs and three distinct thread IDs")
    require(models[0] in VISUAL and models[2] in VISUAL, "Design roles require approved models")
    require(record["verdict"] == "pass" and text(record["comparison"]), "Missing reviewer assessment")
    tasks = record["tasks"]
    require(isinstance(tasks, list) and tasks, "Missing tasks")
    for task in tasks:
        require(text(task["task"]) and task["verdict"] == "pass" and text(task["evidence"])
                and type(task["taps"]) is int and task["taps"] >= 0, "Incomplete or failed task")
    require(set(record["rules"]) == RULES, "Review all eight rules")
    for rule in record["rules"].values():
        require(rule["verdict"] == "pass" and text(rule["evidence"]), "Incomplete or failed rule")
    require(set(record["pictures"]) == SLOTS, "Supply all four screenshots")
    for width in (390, 1280):
        digests = []
        for phase in ("before", "after"):
            oid = record["pictures"][phase + str(width)]
            require(isinstance(oid, str) and re.fullmatch("[a-f0-9]{40}", oid), "Invalid image blob ID")
            digests.append(picture(fetch(oid), width))
        if record["change"] != "unchanged":
            require(digests[0] != digests[1], "Identical captures for a claimed visual change")


def check(pr, get):
    number = int(pr["number"])
    path = f"pulls/{number}"
    live = get(path)
    head = pr["head"]["sha"]
    require(live["head"]["sha"] == head, "Head moved, rerun on the new commit")
    count = live["changed_files"]
    require(0 < count <= 3000, "Cannot inspect complete PR file list")
    files = []
    for page in range(1, (count + 99) // 100 + 1):
        files.extend(get(f"{path}/files?per_page=100&page={page}"))
    require(len({f["filename"] for f in files}) == count == len(files), "Incomplete file list")
    if any(visible(f[key]) for f in files for key in ("filename", "previous_filename") if key in f):
        matches = re.findall(r"^\x60{3}design-gate\r?\n(.*?)^\x60{3}[ \t]*\r?$",
                             live["body"] or "", re.M | re.S)
        require(len(matches) == 1, "Include one design-gate JSON block in the PR body")

        def fetch(oid):
            blob = get("git/blobs/" + oid)
            require(blob["sha"] == oid and blob["encoding"] == "base64", "Invalid blob")
            return base64.b64decode(blob["content"])

        validate(json.loads(matches[0]), head, fetch)
    final = get(path)
    require(all(final[k] == live[k] for k in ("body", "changed_files")) and
            final["head"]["sha"] == head and final["base"]["sha"] == live["base"]["sha"],
            "PR changed during review")


def api(path):
    url = os.environ["GITHUB_API_URL"] + "/repos/" + os.environ["GITHUB_REPOSITORY"] + "/" + path
    req = Request(url, headers={"Authorization": "Bearer " + os.environ["GITHUB_TOKEN"]})
    with urlopen(req, timeout=20) as response:
        return json.loads(response.read(12_000_000))


if __name__ == "__main__":
    try:
        with open(os.environ["GITHUB_EVENT_PATH"]) as event:
            check(json.load(event)["pull_request"], api)
    except Exception as error:
        # Never echo API, reviewer or image contents in a workflow log.
        print(str(error) if type(error) is ValueError else "Invalid evidence or API failure. See design-gate docs.")
        sys.exit(1)
    print("Design gate passed")
