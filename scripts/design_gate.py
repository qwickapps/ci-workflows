"""Check a PR's visual review without checking out or executing caller code."""
import base64
import hashlib
from fnmatch import fnmatchcase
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


def visible(path, extra=()):
    path = path.lower()
    if any(fnmatchcase(path, pattern.lower()) for pattern in extra):
        return True
    if path.startswith(".github/") or re.search(
        r"^(?:tests?|e2e)/|(?:^|/)__tests__/|[.](?:spec|test)[.][^/]+$", path
    ):
        return False
    if path.endswith(".md") and re.search(
        r"^(?:docs/)?(?:internal|engineering|adrs?|rfcs?|dev-notes)/", path
    ):
        return False
    if re.search(r"\.(tsx|jsx|s?css|sass|less|html?|vue|svelte|mjml|hbs|handlebars|mustache|ejs|twig|"
                 r"liquid|jinja2?|pug|erb|astro|mdx?|dart|swift|kt|php|cshtml|templ|tmpl|svg|png|jpe?g|"
                 r"webp|gif|avif|ico|woff2?|ttf|otf|ttc|eot)$", path):
        return True
    if re.search(r"\.[cm]?[jt]s$", path):
        # Plain script components can render without JSX. Exempt server-only code.
        return not re.search(r"(^|/)(api|backend|db|migrations|infra|server|workers?)/|(^|[/.])(server|worker)\.[jt]s$", path)
    return bool(re.search(r"\.(json|xml|ya?ml|txt|po|arb|strings|ftl|properties)$", path) and
                re.search(r"(^|[/_.-])(e?mails?|messages?|notifications?|templates?|theme|tokens?|"
                          r"i18n|locales?|translations?|strings|copy|content|styles?)([/_.-]|$)", path))


def picture(raw, width, metrics):
    phone = width == 390
    scale = 2 if phone else 1
    height = metrics["height"]
    require(metrics["width"] == width and metrics["deviceScaleFactor"] == scale and
            type(height) is int and 200 <= height <= 4000 and
            type(metrics["scrollWidth"]) is int and type(metrics["clientWidth"]) is int and
            0 < metrics["scrollWidth"] <= metrics["clientWidth"] == width,
            "Invalid viewport or horizontal overflow")
    if phone:
        require(height == 844 and metrics["touch"] is True and metrics["mobile"] is True,
                "Use phone emulation with touch at 390 x 844, scale 2")
    require(len(raw) <= 8_000_000, "PNG too large")
    with Image.open(io.BytesIO(raw), formats=["PNG"]) as image:
        require(image.size == (width * scale, height * scale) and not image.is_animated,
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
    require(record["reviewer"]["head"] == head and record["reviewer"]["change"] == record["change"],
            "Reviewer must attest to the change type at this head")
    roles = [record[key] for key in ("designer", "coder", "reviewer")]
    models = [r["model"].strip().lower().split("/")[-1].removesuffix("[1m]") for r in roles]
    threads = [r["thread"].strip().lower() for r in roles]
    require(len(set(models)) == len(set(threads)) == 3 and
            all(re.fullmatch(r"[a-z0-9][a-z0-9._/-]{2,100}", m) for m in models) and
            all(re.fullmatch(r"(thr_[a-z0-9]{6,}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})", t) for t in threads),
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
    views = record["views"]
    require(isinstance(views, dict) and set(views) == {task["view"] for task in tasks},
            "Every task must name a supplied view and every view must be used")
    seen_views = set()
    changed = False
    for view, pictures in views.items():
        require(re.fullmatch("[a-z][a-z0-9_]{0,63}", view), "Invalid view name")
        require(set(pictures) == SLOTS, "Supply all four screenshots per view")
        quartet = []
        for width in (390, 1280):
            digests = []
            for phase in ("before", "after"):
                slot = phase + str(width)
                oid = pictures[slot]
                require(isinstance(oid, str) and re.fullmatch("[a-f0-9]{40}", oid), "Invalid image blob ID")
                raw, metrics = fetch(view, slot, oid)
                digests.append(picture(raw, width, metrics))
            changed |= digests[0] != digests[1]
            quartet.extend(digests)
        require(tuple(quartet) not in seen_views, "Use one shared view for identical picture sets")
        seen_views.add(tuple(quartet))
    require(changed == (record["change"] != "unchanged"), "Image comparison contradicts review")


def evidence(record, head, base, get):
    commit = record["evidenceCommit"]
    require(isinstance(commit, str) and re.fullmatch("[a-f0-9]{40}", commit), "Invalid evidence commit")
    proof = get("git/commits/" + commit)
    require(proof["sha"] == commit and [p["sha"] for p in proof["parents"]] == [head],
            "Evidence must directly descend from the current head")
    tree = get("git/trees/" + proof["tree"]["sha"])
    require(not tree["truncated"], "Incomplete evidence tree")
    paths = {f["path"]: f["sha"] for f in tree["tree"] if f["mode"] == "100644" and f["type"] == "blob"}

    def read(oid):
        blob = get("git/blobs/" + oid)
        require(blob["sha"] == oid and blob["encoding"] == "base64", "Invalid blob")
        return base64.b64decode(blob["content"])

    metrics = json.loads(read(paths["design-metrics.json"]))

    def fetch(view, slot, oid):
        source = base if slot.startswith("before") else head
        require(paths.get(f"design-{view}-{source}-{slot}.png") == oid, "Missing or mismatched evidence path")
        capture = metrics[view][slot]
        require(capture["source"] == source and capture["blob"] == oid, "Capture provenance mismatch")
        return read(oid), capture

    validate(record, head, fetch)


def check(pr, get, extra=()):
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
    if any(visible(f[key], extra) for f in files for key in ("filename", "previous_filename") if key in f):
        body = re.sub(r"<!--.*?(?:-->|$)", "", live["body"] or "", flags=re.S)
        matches = re.findall(r"^\x60{3}design-gate\r?\n(.*?)^\x60{3}[ \t]*\r?$",
                             body, re.M | re.S)
        require(len(matches) == 1, "Include one design-gate JSON block in the PR body")

        evidence(json.loads(matches[0]), head, live["base"]["sha"], get)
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
            check(json.load(event)["pull_request"], api, os.getenv("EXTRA_PATHS", "").splitlines())
    except Exception as error:
        # Never echo API, reviewer or image contents in a workflow log.
        print(str(error) if type(error) is ValueError else "Invalid evidence or API failure. See design-gate docs.")
        sys.exit(1)
    print("Design gate passed")
