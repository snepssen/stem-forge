# Stem Forge worker — MIT licence.
# The model-list update path, end to end on small fake models: run with
#   worker/.venv/bin/python -E -s -m unittest discover -s worker/tests
import hashlib
import http.server
import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from stemforge_worker import download, registry  # noqa: E402


def entry(mid, files, **kw):
    m = {"id": mid, "name": mid.upper(), "pass": "instruments", "arch": "htdemucs", "default": False,
         "stems": ["drums"], "license": "MIT", "license_class": "permissive", "license_note": "",
         "files": [{"role": "weights", "name": n, "size": len(c), "sha256": hashlib.sha256(c).hexdigest(),
                    "url": f"https://example.invalid/{n}"} for n, c in files]}
    m.update(kw)
    return m


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.models = self.tmp / "models"
        self.serve = self.tmp / "www"
        self.serve.mkdir()
        bundled = {"schema": 1, "revision": 1, "license_classes": {}, "models": [entry("a", [("a1.th", b"one")])]}
        (self.tmp / "models.json").write_text(json.dumps(bundled))
        self._old_path = registry.REGISTRY_PATH
        registry.REGISTRY_PATH = self.tmp / "models.json"
        os.environ[registry.CACHE_ENV] = str(self.tmp / "cache" / "model-list.json")
        (self.models / "a").mkdir(parents=True)
        (self.models / "a" / "a1.th").write_bytes(b"one")
        handler = lambda *a, **kw: Quiet(*a, directory=str(self.serve), **kw)
        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/list.json"

    def tearDown(self):
        self.httpd.shutdown()
        registry.REGISTRY_PATH = self._old_path
        del os.environ[registry.CACHE_ENV]

    def publish(self, doc):
        (self.serve / "list.json").write_text(json.dumps(doc))

    def test_newer_list_marks_installed_model_for_update(self):
        self.publish({"schema": 1, "revision": 2, "models": [entry("a", [("a2.th", b"two")]), entry("b", [("b.th", b"bee")])]})
        r = download.check_updates(self.url, self.models)
        self.assertTrue(r["applied"])
        self.assertEqual(r["new_models"], ["b"])
        self.assertEqual(r["updated_models"], ["a"])

        a = registry.model_by_id("a", self.models)
        self.assertEqual(a["files"][0]["name"], "a1.th")            # keeps running on the old files
        self.assertEqual(registry.model_by_id("a", self.models, newest=True)["files"][0]["name"], "a2.th")
        st = registry.status(self.models, a, {})
        self.assertTrue(st["installed"] and st["update_available"])
        self.assertEqual(st["update_bytes"], 3)
        self.assertFalse(registry.status(self.models, registry.model_by_id("b", self.models), {})["installed"])

        (self.models / "a" / "a2.th").write_bytes(b"two")         # as if Update had downloaded it
        a = registry.model_by_id("a", self.models)
        self.assertEqual(a["files"][0]["name"], "a2.th")
        self.assertNotIn("update", a)

    def test_same_or_older_revision_is_ignored(self):
        self.publish({"schema": 1, "revision": 1, "models": [entry("a", [("a2.th", b"two")])]})
        r = download.check_updates(self.url, self.models)
        self.assertFalse(r["applied"])
        self.assertFalse(Path(os.environ[registry.CACHE_ENV]).exists())
        self.assertEqual(registry.model_by_id("a", self.models)["files"][0]["name"], "a1.th")

    def test_bad_lists_are_refused(self):
        bad_entries = [
            entry("a", [("../evil", b"x")]),
            entry("a", [("a.th", b"x")], arch="unknown_net"),
            entry("a", [("a.th", b"x")], license_class="whatever"),
        ]
        plain_http = entry("a", [("a.th", b"x")])
        plain_http["files"][0]["url"] = "http://example.invalid/a.th"
        bad_entries.append(plain_http)
        for e in bad_entries:
            self.publish({"schema": 1, "revision": 5, "models": [e]})
            with self.assertRaises(registry.RegistryError):
                download.check_updates(self.url, self.models)
        self.assertFalse(Path(os.environ[registry.CACHE_ENV]).exists())

    def test_only_https_or_localhost(self):
        with self.assertRaises(ValueError):
            download.check_updates("http://example.com/list.json", self.models)

    def test_shipped_list_is_valid(self):
        registry.validate(json.loads(self._old_path.read_text()))


if __name__ == "__main__":
    unittest.main()
