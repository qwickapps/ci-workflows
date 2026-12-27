import copy
import io
import json
import unittest

from PIL import Image, ImageDraw
from scripts.design_gate import RULES, check, validate, visible


def png(width, color="white", ink=True):
    image = Image.new("RGB", (width, 600), color)
    if ink:
        ImageDraw.Draw(image).rectangle((20, 30, 300, 90), fill="black")
    data = io.BytesIO()
    image.save(data, "PNG")
    return data.getvalue()


HEAD = "a" * 40
PASS = {"verdict": "pass", "evidence": "One action is visible on the list."}
RECORD = {
    "head": HEAD, "privacyReviewed": True, "change": "changed",
    "designer": {"thread": "thr_example1", "model": "gpt-6-astra"},
    "coder": {"thread": "thr_example2", "model": "example-code"},
    "reviewer": {"thread": "thr_example3", "model": "claude-opus-5-5"},
    "verdict": "pass", "comparison": "The edit form now opens separately.",
    "tasks": [dict(PASS, task="Edit one item from a phone", taps=2)],
    "rules": {key: PASS.copy() for key in RULES},
    "pictures": {"before390": "1"*40, "after390": "2"*40,
                 "before1280": "3"*40, "after1280": "4"*40},
}
IMAGES = {oid: png(int(slot.removeprefix("before").removeprefix("after")),
                   "white" if slot.startswith("before") else "orange")
          for slot, oid in RECORD["pictures"].items()}


class TestGate(unittest.TestCase):
    def test_paths(self):
        for path in ["a.tsx", "a.JSX", "p.css", "i.html", "c.vue", "c.svelte", "email/body.txt",
                     "src/messages.ts", "templates/welcome.tmpl", "src/welcome-email.ts"]:
            self.assertTrue(visible(path), path)
        for path in ["tests/a.tsx", "a.test.jsx", "src/__tests__/a.css", "main.py", "a.spec.vue"]:
            self.assertFalse(visible(path), path)

    def test_review(self):
        validate(RECORD, HEAD, IMAGES.__getitem__)
        for path, value in [
            (["head"], "b"*40), (["privacyReviewed"], False), (["verdict"], "fail"),
            (["tasks"], []), (["tasks", 0, "verdict"], "fail"), (["tasks", 0, "taps"], True),
            (["rules"], {}), (["rules", "phone", "verdict"], "fail"),
            (["rules", "copy", "evidence"], ""), (["comparison"], ""),
            (["reviewer", "model"], "default_model"), (["designer", "model"], "small"),
            (["coder", "model"], "provider/GPT-6-Astra"), (["reviewer", "thread"], "thr_example1"),
            (["pictures"], {}), (["pictures", "before390"], "https://invalid"),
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
                    validate(dict(RECORD, change=change), HEAD, {**IMAGES, "2"*40: bad}.__getitem__)
        same = {**IMAGES, "2"*40: IMAGES["1"*40]}
        with self.assertRaises(ValueError):
            validate(RECORD, HEAD, same.__getitem__)
        validate(dict(RECORD, change="unchanged"), HEAD, same.__getitem__)
        with self.assertRaises(KeyError):
            validate(dict(RECORD, change="unchanged"), HEAD, {}.__getitem__)

    def test_api(self):
        import base64
        files = [{"filename": f"lib/{i}.py"} for i in range(101)]
        pr = {"number": 1, "head": {"sha": HEAD}, "base": {"sha": "b"*40},
              "changed_files": len(files), "body": ""}

        def get(path):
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
        pr["body"] += "\n" + pr["body"]
        with self.assertRaises(ValueError):
            check(pr, get)
        pr["changed_files"] += 1
        with self.assertRaises(ValueError):
            check(pr, get)
