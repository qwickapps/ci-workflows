import copy
import io
import json
import unittest

from PIL import Image, ImageDraw
from scripts.design_gate import RULES, check, validate as run_check, visible


def png(width, color="white", ink=True):
    image = Image.new("RGB", (780, 1688) if width == 390 else (width, 600), color)
    if ink:
        ImageDraw.Draw(image).rectangle((20, 30, 300, 90), fill="black")
    data = io.BytesIO()
    image.save(data, "PNG")
    return data.getvalue()


HEAD = "a" * 40
PASS = {"verdict": "pass", "evidence": "One action is visible on the list."}
RECORD = {
    "head": HEAD, "evidenceCommit": "c"*40, "privacyReviewed": True, "change": "changed",
    "designer": {"thread": "thr_example1", "model": "gpt-6-astra"},
    "coder": {"thread": "thr_example2", "model": "example-code"},
    "reviewer": {"head": HEAD, "change": "changed", "thread": "thr_example3", "model": "claude-opus-5-5"},
    "verdict": "pass", "comparison": "The edit form now opens separately.",
    "tasks": [dict(PASS, task="Edit one item from a phone", taps=2, view="list")],
    "rules": {key: PASS.copy() for key in RULES},
    "views": {"list": {"before390": "1"*40, "after390": "2"*40,
                 "before1280": "3"*40, "after1280": "4"*40}},
}
IMAGES = {oid: png(int(slot.removeprefix("before").removeprefix("after")),
                   "white" if slot.startswith("before") else "orange")
          for slot, oid in RECORD["views"]["list"].items()}


def metrics(slot):
    phone = slot.endswith("390")
    w = 390 if phone else 1280
    return dict(width=w, height=844 if phone else 600, deviceScaleFactor=2 if phone else 1,
                touch=phone, mobile=phone, scrollWidth=w, clientWidth=w,
                source=HEAD if slot.startswith("after") else "b"*40, blob=RECORD["views"]["list"][slot])


def validate(record, head, fetch):
    run_check(record, head, lambda view, slot, oid: (fetch(oid), metrics(slot)))


def unchanged():
    return dict(RECORD, change="unchanged", reviewer=dict(RECORD["reviewer"], change="unchanged"))


class TestGate(unittest.TestCase):
    def test_paths(self):
        self.assertTrue(visible("feature.xyz", ["*.xyz"]))
        for path in ["app/test/page.tsx", "src/app/products/specs/page.tsx", "components/spec/Table.tsx",
                     "src/content/en.json", "font.ttf", "font.otf", "copy/en.json", "src/internal/components/Sidebar.ts", "internal/notes.md", "internal/worker.ts", "src/workers/task.ts", "api/messages/route.ts", "content/guides/architecture-overview.md", "theme.ts", "tailwind.config.js", "design-tokens.json", "styles/colors.ts", "i18n/en.json",
                     "locales/en/common.json", "copy.ts", "strings.xml", "guide.md", "ui.js", "admin/fields.ts",
                     "a.dart", "a.swift", "a.kt", "a.php", "a.cshtml", "a.templ", "a.tmpl", "a.svg", "a.png",
                     "a.tsx", "a.JSX", "p.css", "i.html", "c.vue", "c.svelte", "email/body.txt",
                     "src/messages.ts", "templates/welcome.tmpl", "src/welcome-email.ts"]:
            self.assertTrue(visible(path), path)
        for path in [".github/pull_request_template.md", ".github/ISSUE_TEMPLATE/bug.yml",
                     "docs/engineering/process.md", "lib/email_validator.py", "db/migrations/002_notifications.sql",
                     "infra/templates/nginx.conf", "internal/notification/worker.go", "tests/a.tsx", "a.test.jsx", "src/__tests__/a.css", "main.py", "a.spec.vue"]:
            self.assertFalse(visible(path), path)

    def test_review(self):
        validate(RECORD, HEAD, IMAGES.__getitem__)
        for path, value in [
            (["head"], "b"*40), (["privacyReviewed"], False), (["verdict"], "fail"),
            (["tasks"], []), (["tasks", 0, "view"], "missing"), (["tasks", 0, "verdict"], "fail"), (["tasks", 0, "taps"], True),
            (["rules"], {}), (["rules", "phone", "verdict"], "fail"),
            (["rules", "copy", "evidence"], ""), (["comparison"], ""),
            (["reviewer", "model"], "default_model"), (["designer", "model"], "small"),
            (["coder", "model"], "provider/GPT-6-Astra"), (["reviewer", "thread"], "thr_example1"),
            (["views", "list"], {}), (["views", "list", "before390"], "https://invalid"),
            (["change"], "redesign")
        ]:
            with self.subTest(path=path), self.assertRaises((ValueError, KeyError)):
                record = copy.deepcopy(RECORD)
                target = record
                for key in path[:-1]:
                    target = target[key]
                target[path[-1]] = value
                validate(record, HEAD, IMAGES.__getitem__)

    def test_pictures_including_unchanged(self):
        for change in ["changed", "unchanged"]:
            for bad in [b"", b"bad", png(390, ink=False), png(1280), IMAGES["1"*40][:100]]:
                with self.subTest(change=change), self.assertRaises((ValueError, OSError, SyntaxError)):
                    validate(unchanged() if change == "unchanged" else RECORD, HEAD, {**IMAGES, "2"*40: bad}.__getitem__)
        same = {**IMAGES, "2"*40: IMAGES["1"*40]}
        validate(RECORD, HEAD, same.__getitem__)  # desktop-only change
        validate(RECORD, HEAD, {**IMAGES, "4"*40: IMAGES["3"*40]}.__getitem__)
        with self.assertRaises(ValueError):
            validate(unchanged(), HEAD, same.__getitem__)
        same["4"*40] = IMAGES["3"*40]
        with self.assertRaises(ValueError):
            validate(RECORD, HEAD, same.__getitem__)
        validate(unchanged(), HEAD, same.__getitem__)
        with self.assertRaises(KeyError):
            validate(unchanged(), HEAD, {}.__getitem__)

    def test_linked_views(self):
        record = copy.deepcopy(RECORD)
        record["tasks"].append(dict(record["tasks"][0], task="Save the edited item"))
        validate(record, HEAD, IMAGES.__getitem__)
        record["tasks"][1]["view"] = "edit"
        with self.assertRaises(ValueError):
            validate(record, HEAD, IMAGES.__getitem__)
        record["views"]["edit"] = dict(record["views"]["list"])
        with self.assertRaisesRegex(ValueError, "shared view"):
            validate(record, HEAD, IMAGES.__getitem__)
        record["views"]["edit"]["after390"] = "5"*40
        with self.assertRaisesRegex(ValueError, "shared view"):
            validate(record, HEAD, {**IMAGES, "5"*40: png(390, "blue")}.__getitem__)
        second = {"5"*40: png(390, "blue"), "6"*40: png(390, "red"),
                  "7"*40: png(1280, "blue"), "8"*40: png(1280, "red")}
        record["views"]["edit"] = dict(zip(record["views"]["list"], second))
        validate(record, HEAD, {**IMAGES, **second}.__getitem__)
        with self.assertRaisesRegex(ValueError, "shared view"):
            validate(record, HEAD, {**IMAGES, **second, "7"*40: IMAGES["4"*40]}.__getitem__)
        del record["views"]["edit"]["after390"]
        with self.assertRaises(ValueError):
            validate(record, HEAD, IMAGES.__getitem__)

    def test_thread_spelling(self):
        record = copy.deepcopy(RECORD)
        uuid = "12345678-90ab-cdef-1234-567890abcdef"
        record["designer"]["thread"] = uuid
        validate(record, HEAD, IMAGES.__getitem__)
        record["coder"]["thread"] = uuid.replace("-", "")
        with self.assertRaises(ValueError):
            validate(record, HEAD, IMAGES.__getitem__)

    def test_mobile(self):
        for bad in [dict(width=500), dict(height=845), dict(touch=False), dict(mobile=False),
                    dict(deviceScaleFactor=1), dict(scrollWidth=391), dict(clientWidth=500)]:
            def fetch(view, slot, oid):
                return IMAGES[oid], dict(metrics(slot), **bad) if slot == "after390" else metrics(slot)
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                run_check(RECORD, HEAD, fetch)

    def test_api(self):
        import base64
        files = [{"filename": f"lib/{i}.py"} for i in range(101)]
        pr = {"number": 1, "head": {"sha": HEAD}, "base": {"sha": "b"*40},
              "changed_files": len(files), "body": ""}

        manifest = {"list": {slot: metrics(slot) for slot in RECORD["views"]["list"]}}
        tree = [{"mode": "100644", "type": "blob", "sha": m["blob"],
                 "path": f"design-list-{m['source']}-{slot}.png"} for slot, m in manifest["list"].items()]
        tree.append(dict(mode="100644", type="blob", sha="f"*40, path="design-metrics.json"))

        def get(path):
            if path == "git/commits/" + RECORD["evidenceCommit"]:
                return dict(sha=RECORD["evidenceCommit"], parents=[{"sha": HEAD}], tree={"sha": "tree"})
            if path == "git/trees/tree":
                return dict(truncated=False, tree=tree)
            if path == "git/blobs/" + "f"*40:
                return dict(sha="f"*40, encoding="base64", content=base64.b64encode(json.dumps(manifest).encode()))
            if path.startswith("git/blobs/"):
                oid = path.split("/")[-1]
                return dict(sha=oid, encoding="base64", content=base64.b64encode(IMAGES[oid]))
            if path == "pulls/1":
                return pr
            return files[:100] if path.endswith("page=1") else files[100:]

        check(pr, get)
        files[-1]["previous_filename"] = "removed.vue"
        with self.assertRaises(ValueError):
            check(pr, get)
        pr["body"] = "```design-gate\r\n" + json.dumps(RECORD) + "\r\n```"
        check(pr, get)
        original = pr["body"]
        pr["body"] = "<!--\n" + original + "\n-->"
        with self.assertRaises(ValueError):
            check(pr, get)
        pr["body"] = original.replace(HEAD, "d"*40)
        pr["head"]["sha"] = "d"*40
        with self.assertRaisesRegex(ValueError, "directly descend"):
            check(pr, get)
        pr["body"], pr["head"]["sha"] = original, HEAD
        tree[0]["path"] = "other.png"
        with self.assertRaisesRegex(ValueError, "evidence path"):
            check(pr, get)
        pr["body"] += "\n" + pr["body"]
        with self.assertRaises(ValueError):
            check(pr, get)
        pr["changed_files"] += 1
        with self.assertRaises(ValueError):
            check(pr, get)
