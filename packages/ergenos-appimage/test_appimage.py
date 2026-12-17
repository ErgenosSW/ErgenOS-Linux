import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Integration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.env = dict(os.environ, HOME=tmp.name, XDG_DATA_HOME=tmp.name,
                        PATH=tmp.name + ":" + os.environ["PATH"])
        self.stub("notify-send", 'echo "$@" >> "$HOME/notifications"')
        self.image = self.home / "Example.AppImage"
        self.header = b"\x7fELF0000AI\x02000000"
        self.image.write_bytes(self.header)

    def stub(self, name, body):
        script = self.home / name
        script.write_text("#!/bin/sh\n" + body + "\n")
        script.chmod(0o755)

    def cli(self, *args, success=True):
        result = subprocess.run([sys.executable, Path(__file__).with_name("ergenos-appimage"),
                                 *args], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        return result.stdout

    def entries(self):
        return json.loads(self.cli("list", "--json"))

    def test_lifecycle(self):
        root = self.home / "root"
        root.mkdir()
        (root / "app.svg").write_text('<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><circle r="10"/></svg>')
        (root / ".DirIcon").symlink_to("app.svg")
        archive = self.home / "fs"
        subprocess.run(["mksquashfs", root, archive, "-processors", "1", "-noappend"],
                       check=True, stdout=subprocess.DEVNULL)
        self.image.write_bytes(self.header + archive.read_bytes())
        self.cli("import", self.image)
        self.assertIn("AppImage installed", (self.home / "notifications").read_text())
        entry, = self.entries()
        icon = Path(entry["icon"])
        self.assertTrue(icon.read_bytes().startswith(b"\x89PNG"))
        launcher, = (self.home / "applications").glob("*.desktop")
        self.assertIn(str(icon), launcher.read_text())
        managed = Path(entry["path"])
        self.cli("update", entry["id"], launcher, success=False)
        self.assertEqual(managed.read_bytes(), self.image.read_bytes())
        self.image.write_bytes(self.image.read_bytes() + b"v2")
        self.cli("update", entry["id"], self.image)
        self.assertEqual(self.entries()[0]["id"], entry["id"])
        self.assertEqual(managed.read_bytes(), self.image.read_bytes())
        self.stub("appimageupdatetool", 'printf v3 >> "$1"')
        self.cli("update", entry["id"])
        self.assertTrue(managed.read_bytes().endswith(b"v3"))
        self.cli("remove", entry["id"])
        self.assertEqual(self.entries(), [])
        self.assertTrue(self.image.exists())
        self.assertFalse(any(p.exists() for p in (launcher, managed, icon)))

    def test_duplicate_and_fallback(self):
        self.cli("import", self.image)
        self.cli("import", self.image)
        item, = self.entries()
        self.assertEqual(item["icon"], "application-x-executable")
        self.cli("update", item["id"], self.image, success=False)
        self.assertEqual(self.entries(), [item])


if __name__ == "__main__":
    unittest.main()
