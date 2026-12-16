"""scripts/appcast.sh and the mirror agree: the feed the script writes and signs is one the
mirror accepts, Sparkle's own tool verifies it, and a changed byte breaks its signature.

This runs the real script with Sparkle's sign_update (from a build of the app) and a key pair
made for the test, so it needs macOS, swift and that build; without them it is skipped.
"""

import os
import shutil
import subprocess
import tempfile
import unittest

from muesli_gateway import mirror

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPTS = os.path.join(REPO, "scripts")
BINS = [os.path.join(REPO, folder, "SourcePackages", "artifacts", "sparkle", "Sparkle", "bin")
        for folder in ("build-release", "build")]
BIN = next((folder for folder in BINS if os.access(os.path.join(folder, "sign_update"), os.X_OK)), None)
SWIFT = shutil.which("swift", path="/usr/bin")
INFO = """<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>SUPublicEDKey</key><string>%s</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>CFBundleVersion</key><string>180</string>
<key>CFBundleIdentifier</key><string>studio.oio.muesli</string>
</dict></plist>
"""


def run(arguments, **more):
    return subprocess.run(arguments, capture_output=True, text=True, stdin=subprocess.DEVNULL, **more)


@unittest.skipUnless(BIN and SWIFT and os.path.exists("/usr/libexec/PlistBuddy"),
                     "needs macOS, swift and a build of the app (Sparkle's sign_update)")
class AppcastScriptTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.mkdtemp()
        cls.addClassCleanup(shutil.rmtree, cls.folder)
        cls.key_file = os.path.join(cls.folder, "key")
        made = run([SWIFT, os.path.join(SCRIPTS, "sparkle-keygen.swift"), cls.key_file])
        assert made.returncode == 0, made.stderr
        cls.public = made.stdout.strip()
        with open(cls.key_file) as f:
            cls.private = f.read()
        other = run([SWIFT, os.path.join(SCRIPTS, "sparkle-keygen.swift"), os.path.join(cls.folder, "other")])
        cls.other_public = other.stdout.strip()
        cls.app = os.path.join(cls.folder, "muesli.app")
        os.makedirs(os.path.join(cls.app, "Contents"))
        with open(os.path.join(cls.app, "Contents", "Info.plist"), "w") as f:
            f.write(INFO % cls.public)
        cls.dmg = os.path.join(cls.folder, "muesli-1.0.2.dmg")
        with open(cls.dmg, "wb") as f:
            f.write(b"not a disk image, but a file to sign" * 100)
        cls.feed = os.path.join(cls.folder, "appcast.xml")
        cls.made = run([os.path.join(SCRIPTS, "appcast.sh"), cls.dmg, "1.0.2", "1.0.2", "180", cls.app, cls.feed],
                       env={"PATH": "/usr/bin:/bin", "HOME": cls.folder, "SPARKLE_ED_PRIVATE_KEY": cls.private,
                            "SPARKLE_BIN": BIN})
        with open(cls.feed, "rb") as f:
            cls.data = f.read()

    def verify(self, *arguments):
        return run([SWIFT, os.path.join(SCRIPTS, "verify-update-signature.swift"), *arguments])

    def changed(self, old, new):
        self.assertEqual(self.data.count(old), 1, old)
        path = os.path.join(tempfile.mkdtemp(dir=self.folder), "appcast.xml")
        with open(path, "wb") as f:
            f.write(self.data.replace(old, new))
        return path

    def test_the_script_signs_the_feed_and_checks_it(self):
        self.assertEqual(self.made.returncode, 0, self.made.stderr)
        self.assertIn("the feed's signature verifies", self.made.stdout)
        self.assertNotIn(self.private, self.made.stdout + self.made.stderr)
        self.assertRegex(self.data.decode(), r"</rss>\n<!-- sparkle-signatures:\nedSignature: \S{88}\nlength: \d+\n-->\n\Z")
        self.assertNotIn(b"sparkle-sign-warning", self.data)

    def test_the_mirror_accepts_exactly_this_feed(self):
        settings = mirror.Settings(environ={})
        self.assertIsNone(mirror.check_appcast(settings, self.feed, "muesli-1.0.2.dmg", os.path.getsize(self.dmg)))
        for old, new in ((b"<language>en</language>", b"<language>en</language><link>https://evil.example</link>"),
                         (b"1.0.2</sparkle:shortVersionString>", b"1.0.3</sparkle:shortVersionString>")):
            with self.assertRaises(mirror.Stop):
                mirror.check_appcast(settings, self.changed(old, new), "muesli-1.0.2.dmg", os.path.getsize(self.dmg))

    def test_sparkles_own_tool_verifies_the_feed(self):
        done = run([os.path.join(BIN, "sign_update"), "--verify", "--ed-key-file", self.key_file, self.feed])
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        changed = self.changed(b"<title>muesli 1.0.2</title>", b"<title>muesli 1.0.3</title>")
        self.assertNotEqual(run([os.path.join(BIN, "sign_update"), "--verify", "--ed-key-file", self.key_file,
                                 changed]).returncode, 0)

    def test_our_check_verifies_the_feed_and_the_dmg_it_offers(self):
        self.assertEqual(self.verify("--feed", self.feed, self.public).returncode, 0)
        self.assertEqual(self.verify("--feed", self.feed, self.public, self.dmg).returncode, 0)

    def test_our_check_refuses_what_an_installed_copy_would(self):
        size = b'length="%d"' % os.path.getsize(self.dmg)
        longer = b'length="%d"' % (os.path.getsize(self.dmg) + 1)
        self.assertEqual(len(size), len(longer))
        cases = {
            "another key": (self.feed, self.other_public, "does not verify"),
            "a changed byte": (self.changed(b"<sparkle:version>180<", b"<sparkle:version>181<"), self.public,
                               "does not verify"),
            "a changed length in the enclosure": (self.changed(size, longer), self.public, "does not verify"),
            "a byte more": (self.changed(b"<title>muesli</title>", b"<title>muesli!</title>"), self.public,
                            "bytes, the feed has"),
            "the block cut off": (self.changed(self.data[self.data.index(b"<!-- sparkle-signatures"):], b""),
                                  self.public, "not signed"),
            "something after the block": (self.changed(b"\n-->\n", b"\n-->\n<!-- more -->\n"), self.public,
                                          "does not end with its signature block"),
        }
        for what, (path, key, said) in cases.items():
            done = self.verify("--feed", path, key)
            self.assertEqual(done.returncode, 1, what)
            self.assertIn(said, done.stderr, what)
        other = os.path.join(tempfile.mkdtemp(dir=self.folder), "muesli-1.0.2.dmg")
        with open(other, "wb") as f:
            f.write(b"another file under this name, as long"[:36] * 100)
        self.assertEqual(os.path.getsize(other), os.path.getsize(self.dmg))
        done = self.verify("--feed", self.feed, self.public, other)
        self.assertEqual(done.returncode, 1)
        self.assertIn("enclosure's signature", done.stderr)

    def test_the_old_form_still_checks_one_file(self):
        signature = self.data.decode().split('sparkle:edSignature="')[1].split('"')[0]
        self.assertEqual(self.verify(self.dmg, signature, self.public).returncode, 0)
        self.assertEqual(self.verify(self.feed, signature, self.public).returncode, 1)
        self.assertEqual(self.verify(self.dmg, signature, self.other_public).returncode, 1)

    def test_a_copy_without_the_setting_reads_the_signed_feed_as_before(self):
        # 1.0.1 does not ask for a signed feed: Sparkle gives it the whole file, block included,
        # and parses it with NSXMLDocument. The block is a comment after the root element.
        program = ('import Foundation\n'
                   'let d = try! XMLDocument(data: FileManager.default.contents(atPath: CommandLine.arguments[1])!, '
                   'options: [.nodeLoadExternalEntitiesNever])\n'
                   'let e = try! d.nodes(forXPath: "/rss/channel/item/enclosure")\n'
                   'print(e.count, (e[0] as! XMLElement).attribute(forName: "url")!.stringValue!)\n')
        script = os.path.join(self.folder, "parse.swift")
        with open(script, "w") as f:
            f.write(program)
        done = run([SWIFT, script, self.feed])
        self.assertEqual(done.stdout.strip(), "1 https://muesli.oio.party/download/muesli-1.0.2.dmg", done.stderr)


if __name__ == "__main__":
    unittest.main()
