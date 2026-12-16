"""The release mirror, with a fake `gh` and fake hdiutil / codesign / spctl."""

import base64
import fcntl
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

from muesli_gateway import mirror
from tests.helpers import FakeUpstream, RunningGateway

# A stand-in for gh: reads what GitHub "has" from state.json next to it, notes every call.
FAKE_GH = r'''#!%(python)s -I
import json, os, shutil, sys
here = os.path.dirname(os.path.realpath(__file__))
args = sys.argv[1:]
with open(os.path.join(here, "calls.log"), "a") as f:
    f.write(json.dumps(["gh"] + args) + "\n")
with open(os.path.join(here, "state.json")) as f:
    state = json.load(f)
if state.get("gh_fails"):
    sys.stderr.write("HTTP 502: Bad Gateway\n")
    sys.exit(1)
if args[:2] == ["release", "view"]:
    if state.get("release") is None:
        sys.stderr.write("release not found\n")
        sys.exit(1)
    json.dump(state["release"], sys.stdout)
elif args[:2] == ["release", "download"]:
    if state.get("download_fails"):
        sys.stderr.write("connection reset\n")
        sys.exit(1)
    to = args[args.index("-D") + 1]
    wanted = [args[i + 1] for i, a in enumerate(args) if a == "-p"]
    assert args[2] == state["release"]["tagName"], args
    for name in wanted:
        shutil.copy(os.path.join(here, "assets", name), os.path.join(to, name))
elif args[:1] == ["api"]:
    # What GitHub says about a tag: the ref, the tag object, and whose the tagger's email is.
    tags = state.get("tags", {})
    if state.get("api_fails"):
        sys.stderr.write("gh: Bad Gateway (HTTP 502)\n")
        sys.exit(1)
    if state.get("api_garbage"):
        json.dump(state["api_garbage"], sys.stdout)
    elif args[1].startswith("repos/oio/muesli/git/ref/tags/"):
        tag = tags.get(args[1].rpartition("/")[2])
        if tag is None:
            sys.stdout.write('{"message":"Not Found","status":"404"}')
            sys.stderr.write("gh: Not Found (HTTP 404)\n")
            sys.exit(1)
        json.dump({"ref": tag.get("ref", "refs/tags/" + args[1].rpartition("/")[2]),
                   "object": {"type": tag["type"], "sha": tag["sha"]}}, sys.stdout)
    elif args[1].startswith("repos/oio/muesli/git/tags/"):
        found = [tag for tag in tags.values() if tag["sha"] == args[1].rpartition("/")[2] and tag["type"] == "tag"]
        if not found:
            sys.stderr.write("gh: Not Found (HTTP 404)\n")
            sys.exit(1)
        json.dump(found[0]["object"], sys.stdout)
    elif args[1] == "graphql":
        assert "owner=oio" in args and "name=muesli" in args, args
        oid = [a[4:] for a in args if a.startswith("oid=")][0]
        found = [tag for tag in tags.values() if tag["sha"] == oid]
        user = {"login": found[0]["login"]} if found[0]["login"] else None
        json.dump({"data": {"repository": {"object": {"__typename": "Tag", "oid": oid,
                                                      "tagger": {"user": user}}}}}, sys.stdout)
    else:
        sys.exit(2)
else:
    sys.exit(2)
'''

# A stand-in for hdiutil, codesign and spctl: fails when the file says so. "Mounting" an
# image makes muesli.app in the folder, holding the image's bytes; the app's signature is
# bad when they say "bad-appsign".
FAKE_TOOL = r'''#!%(python)s -I
import json, os, shutil, sys
here = os.path.dirname(os.path.realpath(__file__))
name = os.path.basename(sys.argv[0])
with open(os.path.join(here, "calls.log"), "a") as f:
    f.write(json.dumps([name] + sys.argv[1:]) + "\n")
target = sys.argv[-1]
if name == "hdiutil" and sys.argv[1] == "detach":
    app = os.path.join(target, "muesli.app")
    if os.path.isdir(app) and not os.path.islink(app):
        with open(os.path.join(app, "payload"), "rb") as f:
            if b"stuck-mount" in f.read() and "-force" not in sys.argv:
                sys.exit(1)
        shutil.rmtree(app)
    elif os.path.lexists(app):
        os.remove(app)
    sys.exit(0)
if os.path.isdir(target):
    target, marker = os.path.join(target, "payload"), b"bad-appsign"
else:
    marker = ("bad-" + name).encode()
with open(target, "rb") as f:
    data = f.read()
if name == "hdiutil" and sys.argv[1] == "attach":
    app = os.path.join(sys.argv[sys.argv.index("-mountpoint") + 1], "muesli.app")
    if b"bad-attach" in data:
        sys.exit(1)
    if b"link-app" in data:
        os.symlink(os.path.join(here, "assets"), app)
    elif b"no-app" not in data:
        os.mkdir(app)
        with open(os.path.join(app, "payload"), "wb") as f:
            f.write(data)
    sys.exit(0)
sys.exit(1 if marker in data else 0)
'''

BASE_URL = "https://muesli.oio.party"
TEAM = "TEAM123456"
SIGNATURE = "A" * 86 + "=="  # the shape of an ed25519 signature; the mirror does not verify it
# The feed 1.0.1 was released with (before feeds were signed), byte for byte.
FEED_1_0_1 = b'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>muesli</title>
    <link>https://muesli.oio.party/appcast.xml</link>
    <description>muesli updates</description>
    <language>en</language>
    <item>
      <title>muesli 1.0.1</title>
      <pubDate>Tue, 15 Dec 2026 23:04:39 +0000</pubDate>
      <sparkle:version>174</sparkle:version>
      <sparkle:shortVersionString>1.0.1</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="https://muesli.oio.party/download/muesli-1.0.1.dmg" length="10103191" type="application/octet-stream" sparkle:edSignature="CW+LvUA3TAgOQXwgff3paWaiaD/ZF/kyku56a50pBD91YUggfO27VxVPYP9BNC89nm/BeVBFZ4lWs7lvurZbDQ=="/>
    </item>
  </channel>
</rss>
'''


SIGNER = "clawdia67"


def ssh_signature(key=b"the release key"):
    """An SSH signature as git stores it in a tag, by this "public key" (not a real signature:
    GitHub verifies it, the mirror reads which key made it)."""
    part = lambda data: struct.pack(">I", len(data)) + data
    blob = b"SSHSIG" + struct.pack(">I", 1) + b"".join(map(part, (key, b"git", b"", b"sha512", b"signed")))
    lines = base64.encodebytes(blob).decode()
    return "-----BEGIN SSH SIGNATURE-----\n%s-----END SSH SIGNATURE-----\n" % lines


def fingerprint(key=b"the release key"):
    return "SHA256:" + base64.b64encode(hashlib.sha256(key).digest()).decode().rstrip("=")


KEY = fingerprint()
PGP_SIGNATURE = "-----BEGIN PGP SIGNATURE-----\n\niQIzBAABCAAdFiEE4fA2sf7nIh/He\n=abcd\n-----END PGP SIGNATURE-----\n"


def feed(version, size, base=BASE_URL):
    """The feed scripts/appcast.sh writes, before it is signed (tests/test_appcast_script.py
    checks that the script and this agree)."""
    return '''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>muesli</title>
    <link>https://muesli.oio.party/appcast.xml</link>
    <description>muesli updates</description>
    <language>en</language>
    <sparkle:bundleIdentifier>studio.oio.muesli</sparkle:bundleIdentifier>
    <item>
      <title>muesli %(version)s</title>
      <pubDate>Wed, 16 Dec 2026 12:00:00 +0000</pubDate>
      <sparkle:version>180</sparkle:version>
      <sparkle:shortVersionString>%(version)s</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="%(base)s/download/muesli-%(version)s.dmg" length="%(size)d" type="application/octet-stream" sparkle:edSignature="%(signature)s"/>
    </item>
  </channel>
</rss>
''' % {"version": version, "size": size, "base": base, "signature": SIGNATURE}


def signed(content):
    """The feed with the block Sparkle's sign_update puts at its end."""
    content = content.encode() if isinstance(content, str) else content
    return content + ("<!-- sparkle-signatures:\nedSignature: %s\nlength: %d\n-->\n"
                      % (SIGNATURE, len(content))).encode()


def appcast(version, size, **more):
    return signed(feed(version, size, **more))


class MirrorCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tools = os.path.join(folder.name, "tools")
        self.assets = os.path.join(self.tools, "assets")
        os.makedirs(self.assets)
        for name, text in (("gh", FAKE_GH), ("hdiutil", FAKE_TOOL), ("codesign", FAKE_TOOL),
                           ("spctl", FAKE_TOOL)):
            path = os.path.join(self.tools, name)
            with open(path, "w") as f:
                f.write(text % {"python": sys.executable})
            os.chmod(path, 0o755)
        self.base = os.path.join(folder.name, "muesli-releases")
        self.current = os.path.join(self.base, "current")
        self.state = {"release": None}
        self.now = 1_800_000_000.0
        self.logs = []
        self.save()

    def save(self):
        with open(os.path.join(self.tools, "state.json"), "w") as f:
            json.dump(self.state, f)

    def tag(self, name, kind="tag", login=SIGNER, signature=None, verified=True, reason=None, **changes):
        """Put a tag on the fake GitHub: annotated, signed with the release key by clawdia67
        and verified, unless told otherwise. `changes` go into the tag object as GitHub gives it."""
        sha = hashlib.sha1(("tag " + name).encode()).hexdigest()
        commit = hashlib.sha1(("commit " + name).encode()).hexdigest()
        signature = ssh_signature() if signature is None else signature
        payload = "object %s\ntype commit\ntag %s\ntagger c <c@example.org> 1800000000 +0000\n\n%s\n" % (
            commit, name, name)
        verification = {"verified": verified, "reason": reason or ("valid" if verified else "unsigned"),
                        "signature": signature or None, "payload": payload if signature else None,
                        "verified_at": "2026-12-16T10:00:00Z" if verified else None}
        self.state.setdefault("tags", {})[name] = {
            "type": kind, "sha": commit if kind == "commit" else sha, "login": login,
            "object": {"tag": name, "sha": sha, "message": name + "\n",
                       "tagger": {"name": "c", "email": "c@example.org", "date": "2026-12-16T10:00:00Z"},
                       "object": {"type": "commit", "sha": commit}, "verification": verification, **changes}}
        self.save()
        return sha, commit

    def release(self, version, dmg=None, feed=None, tag=None, stamp="2026-12-15T10:00:00Z", **more):
        """Put a release on the fake GitHub, with a good tag unless the test made the tag itself."""
        if (tag or "v" + version) not in self.state.get("tags", {}):
            self.tag(tag or "v" + version)
        dmg = ("dmg of %s" % version).encode() if dmg is None else dmg
        name = "muesli-%s.dmg" % version
        feed = appcast(version, len(dmg)) if feed is None else feed
        files = {name: dmg, "appcast.xml": feed}
        for asset, data in files.items():
            with open(os.path.join(self.assets, asset), "wb") as f:
                f.write(data)
        self.state["release"] = {
            "tagName": tag or "v" + version, "isDraft": False, "isPrerelease": False,
            "assets": [{"name": asset, "size": len(data), "updatedAt": stamp, "state": "uploaded"}
                       for asset, data in files.items()], **more}
        self.save()
        return dmg

    def run_mirror(self, **settings):
        tools = {name: os.path.join(self.tools, name) for name in ("gh", "hdiutil", "codesign", "spctl")}
        config = mirror.Settings(environ={}, **{"dir": self.base, "team_id": TEAM, "tag_signers": SIGNER,
                                                "tag_keys": KEY, **tools, **settings})
        code = mirror.run(config, log=lambda **fields: self.logs.append(fields), clock=lambda: self.now)
        return code, self.logs[-1]

    def calls(self, clear=True, api=False):
        """What was run, without the questions about the tag (`api`: only those)."""
        path = os.path.join(self.tools, "calls.log")
        if not os.path.exists(path):
            return []
        with open(path) as f:
            found = [json.loads(line) for line in f]
        if clear:
            os.remove(path)
        return [call for call in found if (call[:2] == ["gh", "api"]) == api]

    def downloads(self):
        return [call for call in self.calls() if call[:3] == ["gh", "release", "download"]]

    def served(self):
        return sorted(os.listdir(self.current))

    def read(self, name):
        with open(os.path.join(self.current, name), "rb") as f:
            return f.read()

    def leftovers(self):
        return sorted(name for name in os.listdir(self.base)
                      if name not in ("current", "versions", "lock", "mirrored.json"))

    def history(self):
        with open(os.path.join(self.base, "mirrored.json")) as f:
            return json.load(f)


class NewReleaseTest(MirrorCase):
    def test_no_release_yet(self):
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (0, "no_release"))
        self.assertFalse(os.path.lexists(self.current))
        self.assertEqual(self.calls(), [["gh", "release", "view", "-R", "oio/muesli", "--json",
                                         "tagName,isDraft,isPrerelease,assets"]])

    def test_a_new_release_is_mirrored(self):
        dmg = self.release("1.0.1")
        code, line = self.run_mirror()
        self.assertEqual(code, 0, line)
        self.assertEqual((line["result"], line["tag"], line["dmg"], line["bytes"]),
                         ("mirrored", "v1.0.1", "muesli-1.0.1.dmg", len(dmg)))
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])
        self.assertEqual(self.read("muesli-1.0.1.dmg"), dmg)
        self.assertEqual(self.read("appcast.xml"), appcast("1.0.1", len(dmg)))  # byte for byte: it is signed
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(self.history(), {"muesli-1.0.1.dmg": hashlib.sha256(dmg).hexdigest()})
        calls = self.calls()
        self.assertEqual(calls[1][:6], ["gh", "release", "download", "v1.0.1", "-R", "oio/muesli"])
        self.assertEqual([c[calls[1].index("-p") + 1] for c in calls[1:2]], ["muesli-1.0.1.dmg"])
        self.assertIn("appcast.xml", calls[1])
        self.assertEqual([c[:2] for c in calls[2:]],
                         [["hdiutil", "verify"], ["codesign", "--verify"], ["spctl", "--assess"],
                          ["hdiutil", "attach"], ["codesign", "--verify"], ["hdiutil", "detach"]])

    def test_the_dmg_and_the_app_inside_must_be_signed_by_our_team(self):
        # Review #12, S2: any Developer ID team's notarized DMG used to pass.
        self.release("1.0.1")
        self.run_mirror()
        image, app = [call for call in self.calls() if call[0] == "codesign"]
        ours = ('anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
                ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
                ' and certificate leaf[subject.OU] = "TEAM123456"')
        self.assertEqual(image[1:-1], ["--verify", "--strict", "-R=" + ours])
        self.assertTrue(image[-1].endswith("/muesli-1.0.1.dmg"))
        self.assertEqual(app[1:-1], ["--verify", "--deep", "--strict", '-R=identifier "studio.oio.muesli" and ' + ours])
        self.assertTrue(app[-1].endswith("/muesli.app"))

    def test_without_a_team_id_nothing_is_mirrored(self):
        self.release("1.0.1")
        for team in ("", "team123456", "TEAM12345", 'X" or "', "TEAM1234567"):
            code, line = self.run_mirror(team_id=team)
            self.assertEqual((code, line["result"]), (1, "error"), team)
            self.assertIn("MUESLI_MIRROR_TEAM_ID", line["why"])
            self.assertEqual(self.calls(), [])
        self.assertFalse(os.path.lexists(self.current))
        self.assertEqual(mirror.Settings(environ={}).team_id, "")
        self.assertEqual(mirror.Settings(environ={"MUESLI_MIRROR_TEAM_ID": "5H3PSA638Y"}).team_id, "5H3PSA638Y")

    def test_the_same_release_again_does_nothing(self):
        self.release("1.0.1")
        self.run_mirror()
        self.calls()
        before = os.path.realpath(self.current)
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (0, "same"))
        self.assertEqual([call[:3] for call in self.calls()], [["gh", "release", "view"]])
        self.assertEqual(os.path.realpath(self.current), before)

    def test_the_same_dmg_uploaded_again_is_mirrored_again(self):
        dmg = self.release("1.0.1")
        self.run_mirror()
        again = appcast("1.0.1", len(dmg)).replace(b"12:00:00", b"13:00:00")
        self.release("1.0.1", feed=again, stamp="2026-12-15T11:00:00Z")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (0, "mirrored"))
        self.assertEqual(self.read("appcast.xml"), again)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])

    def test_the_checksum_github_gives_is_checked(self):
        dmg = self.release("1.0.1")
        self.state["release"]["assets"][0]["digest"] = "sha256:" + hashlib.sha256(dmg).hexdigest()
        self.save()
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.release("1.0.2")
        self.state["release"]["assets"][0]["digest"] = "sha256:" + "0" * 64
        self.save()
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "download_failed", "checksum"))
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])

    def test_drafts_and_prereleases_are_not_mirrored(self):
        for flag in ("isDraft", "isPrerelease"):
            self.release("1.0.1", **{flag: True})
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"]), (0, "no_release"))
            self.assertEqual(self.downloads(), [])
            self.assertFalse(os.path.lexists(self.current))


class KeepTest(MirrorCase):
    def test_the_previous_dmgs_stay_and_at_most_three_are_kept(self):
        dmgs = {}
        for version in ("1.0.0", "1.0.1", "1.0.9", "1.0.10"):
            dmgs[version] = self.release(version)
            self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
            self.assertEqual(self.read("appcast.xml"), appcast(version, len(dmgs[version])))
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "muesli-1.0.10.dmg",
                                         "muesli-1.0.9.dmg", "release.json"])
        for version in ("1.0.1", "1.0.9", "1.0.10"):
            self.assertEqual(self.read("muesli-%s.dmg" % version), dmgs[version])
        # On disk: the folder being served and the one before it, nothing older.
        self.assertEqual(len(os.listdir(os.path.join(self.base, "versions"))), 2)
        self.assertEqual(self.leftovers(), [])

    def test_keep_is_a_setting(self):
        for version in ("1.0.0", "1.0.1", "1.0.2"):
            self.release(version)
            self.run_mirror(keep=1)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.2.dmg", "release.json"])

    def test_going_back_to_an_older_release_drops_the_newer_dmg(self):
        # /download/latest is the highest version in the folder: it must be the release mirrored.
        for version in ("1.0.0", "1.0.1", "1.0.2"):
            self.release(version)
            self.run_mirror()
        self.release("1.0.1", stamp="2026-12-16T10:00:00Z")
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.0.dmg", "muesli-1.0.1.dmg", "release.json"])


class BadReleaseTest(MirrorCase):
    def mirrored(self):
        self.release("1.0.1")
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.calls()
        return os.path.realpath(self.current)

    def untouched(self, before):
        self.assertEqual(os.path.realpath(self.current), before)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])
        self.assertEqual(self.read("muesli-1.0.1.dmg"), b"dmg of 1.0.1")
        self.assertEqual([name for name in self.leftovers() if name != "rejected.json"], [])
        self.assertEqual(len(os.listdir(os.path.join(self.base, "versions"))), 1)
        self.assertEqual(list(self.history()), ["muesli-1.0.1.dmg"])

    def test_a_download_that_fails_is_left_out_and_tried_again(self):
        before = self.mirrored()
        self.release("1.0.2")
        self.state["download_fails"] = True
        self.save()
        for _ in range(2):
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"]), (1, "download_failed"))
            self.untouched(before)
            self.assertEqual(len(self.downloads()), 1)
        self.state["download_fails"] = False
        self.save()
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.assertEqual(self.read("muesli-1.0.2.dmg"), b"dmg of 1.0.2")

    def test_a_download_cut_short_is_left_out_and_tried_again(self):
        before = self.mirrored()
        self.release("1.0.2")
        with open(os.path.join(self.assets, "muesli-1.0.2.dmg"), "wb") as f:
            f.write(b"dmg of")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "download_failed", "size"))
        self.untouched(before)
        self.assertEqual(len(self.downloads()), 1)
        self.run_mirror()
        self.assertEqual(len(self.downloads()), 1)

    def test_github_not_answering_changes_nothing(self):
        before = self.mirrored()
        self.state["gh_fails"] = True
        self.save()
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (1, "error"))
        self.assertIn("502", line["why"])
        self.untouched(before)

    def test_gh_missing_changes_nothing(self):
        before = self.mirrored()
        code, line = self.run_mirror(gh=os.path.join(self.tools, "nothing-here"))
        self.assertEqual((code, line["result"]), (1, "error"))
        self.untouched(before)

    def test_a_dmg_that_fails_a_check_is_left_out(self):
        before = self.mirrored()
        for marker, why in (("bad-hdiutil", "hdiutil"), ("bad-codesign", "codesign"), ("bad-spctl", "spctl"),
                            ("bad-attach", "mount"), ("no-app", "no app"), ("link-app", "no app"),
                            ("bad-appsign", "app codesign"), ("bad-appsign stuck-mount", "app codesign")):
            self.release("1.0.2", dmg=("this is a %s image" % marker).encode(), stamp=marker)
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"], line["why"]), (1, "rejected", why))
            self.untouched(before)
            calls = self.calls()
            # Whatever was mounted is unmounted again; an image that failed before is never mounted.
            attached = [call for call in calls if call[:2] == ["hdiutil", "attach"]]
            detached = [call for call in calls if call[:2] == ["hdiutil", "detach"]]
            self.assertEqual(len(attached), 0 if why in ("hdiutil", "codesign", "spctl") else 1, marker)
            self.assertEqual(len(detached), {"mount": 0, "no app": 1, "app codesign": 1}.get(why, 0)
                             + ("stuck-mount" in marker), marker)
            if "stuck-mount" in marker:
                self.assertEqual(detached[-1][2], "-force")

    def test_a_stuck_mount_does_not_stop_a_good_release(self):
        self.mirrored()
        self.release("1.0.2", dmg=b"a stuck-mount image")
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.assertEqual(self.leftovers(), [])

    def test_a_version_uploaded_again_with_other_bytes_is_refused(self):
        # Review #12, S4: Cloudflare keeps a DMG for a day, and its name is all it goes by.
        before = self.mirrored()
        self.release("1.0.1", dmg=b"built again", stamp="2026-12-15T11:00:00Z")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "version reused"))
        self.untouched(before)
        self.assertEqual([call[0] for call in self.calls()], ["gh", "gh"])  # downloaded, checked no further
        self.now += 600
        self.assertEqual(self.run_mirror()[1]["result"], "rejected_before")

    def test_a_version_is_remembered_after_its_dmg_is_gone(self):
        for version in ("1.0.0", "1.0.1", "1.0.2"):
            self.release(version)
            self.run_mirror(keep=1)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.2.dmg", "release.json"])
        self.assertEqual(sorted(self.history()), ["muesli-1.0.0.dmg", "muesli-1.0.1.dmg", "muesli-1.0.2.dmg"])
        self.release("1.0.0", dmg=b"another 1.0.0", stamp="later")
        code, line = self.run_mirror(keep=1)
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "version reused"))
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.2.dmg", "release.json"])

    def test_what_was_served_before_the_list_existed_counts_too(self):
        before = self.mirrored()
        os.remove(os.path.join(self.base, "mirrored.json"))  # as on the day this check was deployed
        self.release("1.0.1", dmg=b"built again", stamp="2026-12-15T11:00:00Z")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "version reused"))
        self.untouched(before)

    def test_a_dmg_that_is_too_large_is_not_downloaded(self):
        # Review #12, N1.
        before = self.mirrored()
        self.assertEqual(mirror.Settings(environ={}).max_dmg, 200 * 1024 * 1024)
        self.release("1.0.2", dmg=b"x" * 101)
        for sizes in ({"max_dmg": 100}, {"max_appcast": 100}):
            code, line = self.run_mirror(**sizes)
            self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "too large"))
            self.assertEqual(self.downloads(), [])
            self.untouched(before)
        self.state["release"]["assets"][0]["size"] = 200 * 1024 * 1024 + 1  # what GitHub says, before any byte
        self.save()
        self.assertEqual(self.run_mirror()[1]["why"], "too large")
        self.assertEqual(self.downloads(), [])
        self.release("1.0.2", dmg=b"x" * 100)
        self.assertEqual(self.run_mirror(max_dmg=100)[1]["result"], "mirrored")

    def test_the_tag_must_be_the_version_of_the_dmg(self):
        before = self.mirrored()
        for tag in ("v1.0.3", "1.0.2", "v1.0.2-rc1", "latest", "V1.0.2"):
            self.release("1.0.2", tag=tag)
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "tag"), tag)
            self.assertEqual(self.downloads(), [])
            self.untouched(before)

    def test_the_rule_for_tags_is_one_function(self):
        # Review #12, B1: see TagTest. Whatever the rule, it is check_tag.
        before = self.mirrored()

        def nobody(settings, tag, dmg):
            raise mirror.Stop("rejected", "tag: nobody may release")

        check_tag, mirror.check_tag = mirror.check_tag, nobody
        self.addCleanup(setattr, mirror, "check_tag", check_tag)
        self.release("1.0.2")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "tag: nobody may release"))
        self.assertEqual(self.downloads(), [])
        self.untouched(before)

    def test_the_gatekeeper_check_can_be_turned_off(self):
        self.release("1.0.2", dmg=b"a bad-spctl image")
        self.assertEqual(self.run_mirror(gatekeeper=0)[1]["result"], "mirrored")
        self.assertNotIn("spctl", [call[0] for call in self.calls()])

    def test_a_feed_that_is_wrong_is_left_out(self):
        before = self.mirrored()
        size = len(b"dmg of 1.0.2")
        good = feed("1.0.2", size)
        item = good[good.index("    <item>"):good.index("    </item>\n") + len("    </item>\n")]
        enclosure = good[good.index("      <enclosure"):good.index("    </item>")]
        evil = enclosure.replace(BASE_URL, "http://evil.example")
        self.assertNotEqual(evil, enclosure)

        def change(old, new):
            self.assertEqual(good.count(old), 1, old)
            return signed(good.replace(old, new))

        feeds = {
            "not xml": (b"<rss><channel>", "not a UTF-8 XML document"),
            "not a feed": (b"<html><body>404</body></html>", "not a UTF-8 XML document"),
            "empty": (b"", "not a UTF-8 XML document"),
            "cut short": (signed(good.replace("</channel>\n</rss>\n", "</rss>\n")), "not XML"),
            "another root": (signed(good.replace("<rss version", "<feed version").replace("</rss>", "</feed>")), "markup"),
            # It must offer this DMG, here, with its length.
            "does not name the dmg": (appcast("1.0.1", size), "title"),
            "another dmg": (change("muesli-1.0.2.dmg", "muesli-1.0.1.dmg"), "enclosure"),
            "names it on another host": (appcast("1.0.2", size, base="https://evil.example"), "enclosure"),
            "names it over http": (appcast("1.0.2", size, base="http://muesli.oio.party"), "enclosure"),
            "wrong length": (appcast("1.0.2", 5), "enclosure"),
            "no length": (change(' length="%d"' % size, ""), "enclosure"),
            "no signature": (change(' sparkle:edSignature="%s"' % SIGNATURE, ""), "enclosure signature"),
            "short signature": (change('edSignature="A', 'edSignature="'), "enclosure signature"),
            "another type": (change("application/octet-stream", "application/x-pkg"), "enclosure"),
            "an installer type": (change(' type="application', ' sparkle:installationType="package" type="application'),
                                  "enclosure"),
            "another version": (change("<sparkle:shortVersionString>1.0.2", "<sparkle:shortVersionString>9.9.9"),
                                "sparkle:shortVersionString"),
            "a build number that is not one": (change("<sparkle:version>180", "<sparkle:version>1.0.2"),
                                               "sparkle:version"),
            "another app": (change("studio.oio.muesli", "studio.oio.ora"), "channel"),
            "no bundle id": (change("    <sparkle:bundleIdentifier>studio.oio.muesli</sparkle:bundleIdentifier>\n", ""),
                             "no sparkle:bundleIdentifier"),
            # Review #12, S3: one item, one enclosure, nothing Sparkle would show or open.
            "a second item": (change(item, item + item), "channel"),
            "no item": (change(item, ""), "channel"),
            "a second enclosure": (change(enclosure, enclosure + evil), "item"),
            "a second enclosure first": (change(enclosure, evil + enclosure), "item"),
            "an informational update": (change(enclosure, "      <sparkle:informationalUpdate/>\n" + enclosure), "item"),
            "a link": (change(enclosure, "      <link>https://evil.example/fix.pkg</link>\n" + enclosure), "item"),
            "release notes": (change(enclosure, "      <sparkle:releaseNotesLink>https://evil.example/n.html"
                                     "</sparkle:releaseNotesLink>\n" + enclosure), "item"),
            "a description": (change(enclosure, "      <description>&lt;a href='x'&gt;fix&lt;/a&gt;</description>\n"
                                     + enclosure), "item"),
            "a critical update": (change(enclosure, "      <sparkle:criticalUpdate/>\n" + enclosure), "item"),
            "a channel": (change(enclosure, "      <sparkle:channel>beta</sparkle:channel>\n" + enclosure), "item"),
            "deltas": (change(enclosure, "      <sparkle:deltas>" + evil.strip() + "</sparkle:deltas>\n" + enclosure), "item"),
            "an element in another namespace": (change("<sparkle:version>180</sparkle:version>",
                                                       '<x:version xmlns:x="urn:x">180</x:version>'), "item"),
            "text in the item": (change("    <item>\n", "    <item>hello\n"), "item"),
            "an attribute on the item": (change("    <item>", '    <item sparkle:x="1">'), "item"),
            "an attribute on a text": (change("<sparkle:version>", '<sparkle:version sparkle:os="x">'), "sparkle:version"),
            "markup in the title": (change("<title>muesli 1.0.2</title>", "<title>muesli <b>1.0.2</b></title>"), "title"),
            "something inside the enclosure": (change('"/>\n', '"><link>x</link></enclosure>\n'), "enclosure"),
            "another channel title": (change("<title>muesli</title>", "<title>ora</title>"), "channel"),
            "a second channel": (change("</channel>\n", "</channel>\n  <channel/>\n"), "rss"),
            "something after the feed": (signed(good + "<rss/>\n"), "markup"),
            # No DOCTYPE, entity, comment, CDATA or instruction; UTF-8 only.
            "doctype": (change("<rss", '<!DOCTYPE rss [<!ENTITY x "y">]><rss'), "markup"),
            "doctype in small letters": (change("<rss", "<!doctype rss><rss"), "markup"),
            "an entity nobody declared": (change("<title>muesli</title>", "<title>&x;</title>"), "not XML"),
            "a comment": (change("  <channel>", "  <!-- hello --><channel>"), "markup"),
            "cdata": (change("<title>muesli</title>", "<title><![CDATA[muesli]]></title>"), "markup"),
            "an instruction": (change("<rss", '<?xml-stylesheet href="https://evil.example/x.xsl"?><rss'), "markup"),
            "utf-16": (signed(good.replace('"utf-8"', '"UTF-16"').encode("utf-16")), "not UTF-8"),
            "utf-16 without a mark": (signed(good.replace('"utf-8"', '"UTF-16"').encode("utf-16-le")),
                                      "not a UTF-8 XML document"),
            "a byte order mark": (signed(b"\xef\xbb\xbf" + good.encode()), "not a UTF-8 XML document"),
            "says latin-1": (change('encoding="utf-8"', 'encoding="iso-8859-1"'), "not a UTF-8 XML document"),
            "bytes that are not utf-8": (signed(good.encode().replace(b"<title>muesli</title>", b"<title>m\xfc</title>")),
                                         "not UTF-8"),
            "no declaration": (signed(good.split("\n", 1)[1]), "not a UTF-8 XML document"),
            "a carriage return": (change("<channel>\n", "<channel>\r\n"), "control characters"),
            # The signature block Sparkle's sign_update writes, once, at the end, about this feed.
            "not signed": (good.encode(), "not signed"),
            "signed for another length": (signed(good)[:-1].replace(b"length: ", b"length: 1") + b"\n", "signature block"),
            "a signature that is not one": (signed(good).replace(b"edSignature: A", b"edSignature: *"), "signature block"),
            "two signature blocks": (signed(signed(good)), "signature block"),
            "something after the block": (signed(good) + b"<!-- more -->\n", "signature block"),
            "the block before the feed": (signed(b"").replace(b"length: 0", b"length: %d" % len(good.encode()))
                                          + good.encode(), "not a UTF-8 XML document"),
        }
        for number, (what, (data, why)) in enumerate(feeds.items()):
            self.release("1.0.2", feed=data, stamp=str(number))
            code, line = self.run_mirror()
            with self.subTest(what):
                self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "appcast: " + why))
                self.untouched(before)
        self.calls()
        self.release("1.0.2", feed=signed(good) + b" " * (2 * 1024 * 1024), stamp="huge")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected", "too large"))
        self.assertEqual(self.downloads(), [])
        self.untouched(before)
        self.release("1.0.2", feed=signed(good), stamp="good")
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")

    def test_the_two_feeds_the_review_got_through(self):
        # Review #12, S3, as its author wrote them: both were accepted.
        ns = 'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"'
        enclosure = ('<enclosure url="https://muesli.oio.party/download/muesli-1.0.2.dmg" length="100" '
                     'sparkle:edSignature="x"/>')
        utf16 = ('<?xml version="1.0" encoding="UTF-16"?><!DOCTYPE rss [<!ENTITY a "aa">]>'
                 '<rss %s><channel><item><title>&a;</title>%s</item></channel></rss>' % (ns, enclosure)).encode("utf-16")
        informational = ('<rss %s><channel><item><sparkle:version>99999</sparkle:version><sparkle:informationalUpdate/>'
                         '<link>https://evil.example/fix.pkg</link></item><item>%s</item></channel></rss>'
                         % (ns, enclosure)).encode()
        folder = tempfile.mkdtemp()
        self.addCleanup(__import__("shutil").rmtree, folder)
        path = os.path.join(folder, "appcast.xml")
        for data in (utf16, informational, signed(utf16), signed(informational)):
            for signed_feed in (0, 1):
                with open(path, "wb") as f:
                    f.write(data)
                with self.assertRaises(mirror.Stop) as stopped:
                    mirror.check_appcast(mirror.Settings(environ={}, signed_feed=signed_feed), path,
                                         "muesli-1.0.2.dmg", 100)
                self.assertEqual(stopped.exception.result, "rejected")

    def test_a_feed_without_a_signature_only_when_that_is_allowed(self):
        # 1.0.1 was released before feeds were signed. Its feed passes with signed_feed=0 only.
        folder = tempfile.mkdtemp()
        self.addCleanup(__import__("shutil").rmtree, folder)
        path = os.path.join(folder, "appcast.xml")
        with open(path, "wb") as f:
            f.write(FEED_1_0_1)
        old = mirror.Settings(environ={"MUESLI_MIRROR_SIGNED_FEED": "0"})
        self.assertIsNone(mirror.check_appcast(old, path, "muesli-1.0.1.dmg", 10103191))
        with self.assertRaises(mirror.Stop) as stopped:
            mirror.check_appcast(mirror.Settings(environ={}), path, "muesli-1.0.1.dmg", 10103191)
        self.assertEqual(stopped.exception.why, "appcast: not signed")
        # The rest of the shape is checked all the same.
        with open(path, "wb") as f:
            f.write(FEED_1_0_1.replace(b"    </item>", b"    </item><item/>"))
        with self.assertRaises(mirror.Stop):
            mirror.check_appcast(old, path, "muesli-1.0.1.dmg", 10103191)
        # And a signed feed passes either way.
        with open(path, "wb") as f:
            f.write(appcast("1.0.2", 7))
        for settings in (old, mirror.Settings(environ={})):
            self.assertIsNone(mirror.check_appcast(settings, path, "muesli-1.0.2.dmg", 7))

    def test_a_rejected_release_is_not_downloaded_every_ten_minutes(self):
        before = self.mirrored()
        self.release("1.0.2", dmg=b"a bad-hdiutil image")
        self.assertEqual(self.run_mirror()[1]["result"], "rejected")
        self.assertEqual(len(self.downloads()), 1)
        self.now += 600
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"], line["why"]), (1, "rejected_before", "hdiutil"))
        self.assertEqual(self.downloads(), [])
        self.untouched(before)
        self.now += 6 * 3600  # tried again after a while: a check can fail for a passing reason
        self.assertEqual(self.run_mirror()[1]["result"], "rejected")
        self.assertEqual(len(self.downloads()), 1)
        self.release("1.0.2", stamp="2026-12-15T12:00:00Z")  # fixed and uploaded again: at once
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.assertEqual(self.leftovers(), [])

    def test_a_release_without_its_two_files_is_not_downloaded(self):
        before = self.mirrored()
        self.release("1.0.2")
        whole = self.state["release"]["assets"]
        other = dict(whole[0], name="muesli-1.0.3.dmg")
        uploading = [dict(whole[0], state="starter"), whole[1]]
        for assets in (whole[:1], whole[1:], [], whole + [other], uploading,
                       [dict(whole[0], name="muesli-1.0.2.zip"), whole[1]],
                       [dict(whole[0], name="../muesli-1.0.2.dmg"), whole[1]]):
            self.state["release"]["assets"] = assets
            self.save()
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"]), (1, "incomplete"), assets)
            self.assertEqual(self.downloads(), [])
            self.untouched(before)
        self.state["release"]["assets"] = whole  # the upload finished
        self.save()
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")

    def test_an_answer_that_is_not_a_release_changes_nothing(self):
        before = self.mirrored()
        for answer in ([], "x", {"tagName": 5}, {"tagName": "v1 && rm -rf", "assets": []},
                       {"tagName": "-R", "assets": []}, {"tagName": "v1.0.2", "assets": "x"}):
            self.state["release"] = answer
            self.save()
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"]), (1, "error"), answer)
            self.assertEqual(self.downloads(), [])
            self.untouched(before)


class TagTest(MirrorCase):
    """Who may release: an annotated tag that GitHub verified as signed, with the
    pinned SSH key, by clawdia67."""

    def mirrored(self):
        self.release("1.0.1")
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.calls()
        return os.path.realpath(self.current)

    def refused(self, why, before, result="rejected", **settings):
        code, line = self.run_mirror(**settings)
        self.assertEqual((code, line["result"], line.get("why")), (1, result, why), line)
        self.assertEqual(self.downloads(), [])
        self.assertEqual(os.path.realpath(self.current), before)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])
        self.assertEqual(self.leftovers(), [])  # not remembered: the tag can change, the files not

    def test_a_signed_and_verified_tag_is_mirrored_and_written_down(self):
        sha, commit = self.tag("v1.0.2")
        self.release("1.0.2")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (0, "mirrored"), line)
        about = json.loads(self.read("release.json"))
        self.assertEqual({name: about.get(name) for name in ("tag", "tag_sha", "commit", "signer", "key")},
                         {"tag": "v1.0.2", "tag_sha": sha, "commit": commit, "signer": SIGNER, "key": KEY})
        self.assertNotIn("grandfathered", about)
        asked = self.calls(api=True)
        self.assertEqual([call[2] for call in asked],
                         ["repos/oio/muesli/git/ref/tags/v1.0.2", "repos/oio/muesli/git/tags/" + sha, "graphql"])
        self.assertIn("oid=" + sha, asked[2])  # the signer of that object, not of whatever the tag is now

    def test_a_lightweight_tag_is_refused(self):
        before = self.mirrored()
        self.tag("v1.0.2", kind="commit")
        self.release("1.0.2")
        self.refused("tag: not annotated", before)

    def test_a_tag_that_is_not_signed_or_not_verified_is_refused(self):
        before = self.mirrored()
        for reason, signature in (("unsigned", ""), ("unknown_key", None), ("unverified_email", None),
                                  ("no_user", None), ("bad_email", None), ("invalid", None)):
            self.tag("v1.0.2", verified=False, reason=reason, signature=signature)
            self.release("1.0.2")
            self.refused("tag: not verified (%s)" % reason, before)
        for verified in (None, "true", 1, "yes"):  # only GitHub's true is true
            self.tag("v1.0.2", verified=verified, reason="valid")
            self.refused("tag: not verified (valid)", before)
        self.tag("v1.0.2", verified=False, reason="<b>x</b>\n")
        self.refused("tag: not verified", before)

    def test_a_tag_signed_by_someone_else_is_refused(self):
        before = self.mirrored()
        self.release("1.0.2")
        for login, why in (("octocat", "tag: signer octocat"), ("some-one", "tag: signer some-one"),
                           ("clawdia67x", "tag: signer clawdia67x"), (None, "tag: unknown signer"),
                           ("a b", "tag: unknown signer")):
            self.tag("v1.0.2", login=login)
            self.refused(why, before)
        self.tag("v1.0.2", login="Clawdia67")  # logins do not tell upper from lower case
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")

    def test_a_tag_signed_with_another_key_is_refused(self):
        # Verified, and by clawdia67: a key someone added to the account is still not the pinned one.
        before = self.mirrored()
        self.release("1.0.2")
        self.tag("v1.0.2", signature=ssh_signature(b"another key"))
        self.refused("tag: unknown key " + fingerprint(b"another key"), before)
        for signature in (PGP_SIGNATURE, "x", ssh_signature()[:-40], ssh_signature().replace("U1NI", "U1NJ"),
                          "-----BEGIN SSH SIGNATURE-----\nAAAA\n-----END SSH SIGNATURE-----\n"):
            self.tag("v1.0.2", signature=signature)
            self.refused("tag: not an SSH signature", before)
        self.tag("v1.0.2", signature=ssh_signature(b"another key"))
        both = "%s, %s" % (KEY, fingerprint(b"another key"))  # two keys while one is being replaced
        self.assertEqual(self.run_mirror(tag_keys=both)[1]["result"], "mirrored")

    def test_nothing_new_is_mirrored_until_the_signer_and_the_key_are_set(self):
        before = self.mirrored()
        self.release("1.0.2")
        self.refused("tag: MUESLI_MIRROR_TAG_KEYS is not set", before, tag_keys="")
        self.refused("tag: MUESLI_MIRROR_TAG_KEYS is not set", before, tag_keys="SHA256:REPLACE-ME")
        self.refused("tag: MUESLI_MIRROR_TAG_SIGNERS is not set", before, tag_signers="")
        self.refused("tag: MUESLI_MIRROR_TAG_SIGNERS is not set", before, tag_signers=" , ", tag_keys="")
        # What is being served stays, and is not asked about again.
        self.release("1.0.1")
        code, line = self.run_mirror(tag_keys="", tag_signers="")
        self.assertEqual((code, line["result"]), (0, "same"))

    def test_a_signed_tag_under_another_name_is_refused(self):
        # The signed tag object of 1.0.2, pushed again as refs/tags/v1.0.3.
        before = self.mirrored()
        self.tag("v1.0.3", tag="v1.0.2")
        self.release("1.0.3")
        self.refused("tag: named otherwise", before)
        self.tag("v1.0.3", object={"type": "tree", "sha": "0" * 40})
        self.refused("tag: not on a commit", before)
        self.tag("v1.0.3", object={"type": "tag", "sha": "0" * 40})
        self.refused("tag: not on a commit", before)

    def test_a_release_whose_tag_is_gone_is_refused(self):
        before = self.mirrored()
        self.release("1.0.2")
        del self.state["tags"]["v1.0.2"]
        self.save()
        self.refused("tag: not found", before)
        self.tag("v1.0.2")
        self.state["tags"]["v1.0.2"]["ref"] = "refs/tags/v1.0.20"  # an answer about another tag
        self.save()
        self.refused("tag: not found", before)

    def test_the_tag_from_before_tags_were_signed_stays(self):
        # v1.0.1: annotated, not signed, tagged by clawdia67 on 2026-12-15. Named with its tag object.
        sha, commit = self.tag("v1.0.1", verified=False, signature="")
        unsigned = feed("1.0.1", len(b"dmg of 1.0.1")).encode()  # 1.0.1's feed was not signed either
        self.release("1.0.1", feed=unsigned)
        old = {"tag_grandfathered": "v1.0.1=" + sha, "signed_feed": 0}
        code, line = self.run_mirror(**old)
        self.assertEqual((code, line["result"]), (0, "mirrored"), line)
        about = json.loads(self.read("release.json"))
        self.assertEqual((about["tag_sha"], about["commit"], about["grandfathered"]), (sha, commit, True))
        self.assertNotIn("signer", about)
        self.assertEqual(len(self.calls(api=True)), 2)
        # It does not need the signer or the key to be set, and does not block the runs after it.
        self.assertEqual(self.run_mirror(**old, tag_keys="", tag_signers="")[1]["result"], "same")
        self.assertEqual(self.calls(api=True), [])
        before = os.path.realpath(self.current)
        # The name alone is not enough: v1.0.1 tagged again is a new tag.
        self.release("1.0.1", feed=unsigned, stamp="2026-12-17T10:00:00Z")
        self.refused("tag: not verified (unsigned)", before, tag_grandfathered="v1.0.1=" + "0" * 40, signed_feed=0)
        self.refused("tag: not verified (unsigned)", before, signed_feed=0)
        # And it excuses no other tag.
        self.tag("v1.0.2", verified=False, signature="")
        self.release("1.0.2")
        self.refused("tag: not verified (unsigned)", before, **old)
        self.tag("v1.0.2")
        self.assertEqual(self.run_mirror(**old)[1]["result"], "mirrored")

    def test_github_not_answering_about_the_tag_is_not_a_refusal(self):
        before = self.mirrored()
        self.release("1.0.2")
        self.state["api_fails"] = True
        self.save()
        self.refused("gh: gh: Bad Gateway (HTTP 502)", before, result="error")
        del self.state["api_fails"]
        for garbage in ({"ref": "refs/tags/v1.0.2"}, {"ref": "refs/tags/v1.0.2", "object": {"type": "tag", "sha": "x"}},
                        {"ref": "refs/tags/v1.0.2", "object": {"type": "tag", "sha": "../../users/x"}}):
            self.state["api_garbage"] = garbage
            self.save()
            self.refused("gh: not a tag", before, result="error")
        del self.state["api_garbage"]
        self.save()
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")

    def test_a_tag_object_without_what_is_needed_is_an_error(self):
        before = self.mirrored()
        self.release("1.0.2")
        for changes in ({"verification": None}, {"verification": {}}, {"sha": "0" * 40}, {"object": None}):
            self.tag("v1.0.2", **changes)
            self.refused("gh: not a tag", before, result="error")

    def test_the_key_of_a_real_ssh_signature(self):
        # ssh-keygen signs as git does (`git tag -s` with gpg.format ssh runs `ssh-keygen -Y sign -n git`).
        keygen = shutil.which("ssh-keygen")
        if not keygen:
            self.skipTest("no ssh-keygen")
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder)
        key, payload = os.path.join(folder, "key"), os.path.join(folder, "payload")
        with open(payload, "w") as f:
            f.write("object %s\ntype commit\ntag v1.0.2\n" % ("0" * 40))
        quiet = {"capture_output": True, "text": True, "stdin": subprocess.DEVNULL}
        for kind in ("ed25519", "ecdsa", "rsa"):
            for name in os.listdir(folder):
                if name != "payload":
                    os.remove(os.path.join(folder, name))
            subprocess.run([keygen, "-q", "-t", kind, "-N", "", "-C", "test", "-f", key], check=True, **quiet)
            subprocess.run([keygen, "-Y", "sign", "-n", "git", "-f", key, payload], check=True, **quiet)
            with open(payload + ".sig") as f:
                signature = f.read()
            listed = subprocess.run([keygen, "-l", "-f", key + ".pub"], check=True, **quiet).stdout.split()[1]
            self.assertEqual(mirror.ssh_key(signature), listed, kind)
            self.assertRegex(listed, mirror.FINGERPRINT)
            self.assertEqual(mirror.ssh_key(signature.replace("\n", "\r\n")), None)

    def test_the_command_can_check_one_tag(self):
        # The release workflow asks this before it builds anything.
        launcher = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "bin", "muesli-release-mirror")
        environ = {"PATH": "/usr/bin:/bin", "MUESLI_MIRROR_GH": os.path.join(self.tools, "gh"),
                   "MUESLI_MIRROR_TAG_SIGNERS": SIGNER, "MUESLI_MIRROR_TAG_KEYS": KEY}

        def check(*arguments, **more):
            done = subprocess.run([sys.executable, "-I", "-B", launcher, "--check-tag", *arguments],
                                  env=dict(environ, **more), capture_output=True, text=True)
            return done.returncode, done.stdout, done.stderr

        sha, commit = self.tag("v1.0.2")
        code, out, said = check("v1.0.2")
        self.assertEqual((code, said), (0, ""))
        self.assertIn(commit, out)
        self.assertEqual(check("v1.0.2", MUESLI_MIRROR_TAG_KEYS="")[::2],
                         (1, "the mirror would refuse this release: tag: MUESLI_MIRROR_TAG_KEYS is not set\n"))
        self.tag("v1.0.3", kind="commit")
        self.assertEqual(check("v1.0.3")[::2], (1, "the mirror would refuse this release: tag: not annotated\n"))
        self.assertEqual(check("v1.0.4")[::2], (1, "the mirror would refuse this release: tag: not found\n"))
        self.assertEqual(check("../v1.0.2")[::2], (1, "the mirror would refuse this release: tag\n"))
        self.state["api_fails"] = True
        self.save()
        self.assertEqual(check("v1.0.2")[::2], (1, "the tag could not be checked: gh: gh: Bad Gateway (HTTP 502)\n"))
        self.assertEqual(check()[0], 2)
        self.assertFalse(os.path.exists(self.base))  # it mirrors nothing


class SwitchTest(MirrorCase):
    def test_current_is_a_link_that_is_replaced_in_one_step(self):
        self.release("1.0.1")
        self.run_mirror()
        self.assertTrue(os.path.islink(self.current))
        first = os.path.realpath(self.current)
        old_feed = open(os.path.join(self.current, "appcast.xml"), "rb")
        self.addCleanup(old_feed.close)
        old_dmg = open(os.path.join(self.current, "muesli-1.0.1.dmg"), "rb")
        self.addCleanup(old_dmg.close)

        seen = []
        replace = os.replace

        def watched(source, target):
            if target == self.current:
                # Just before the switch: the old release is whole, the new one is whole beside it.
                seen.append((os.path.realpath(self.current), sorted(os.listdir(self.current)),
                             sorted(os.listdir(os.path.join(self.base, os.readlink(source))))))
            replace(source, target)

        mirror.os.replace = watched
        self.addCleanup(setattr, mirror.os, "replace", replace)
        self.release("1.0.2")
        self.run_mirror()
        self.assertEqual(seen, [(first, ["appcast.xml", "muesli-1.0.1.dmg", "release.json"],
                                 ["appcast.xml", "muesli-1.0.1.dmg", "muesli-1.0.2.dmg", "release.json"])])
        self.assertTrue(os.path.islink(self.current))
        self.assertNotEqual(os.path.realpath(self.current), first)
        self.assertFalse(os.path.isabs(os.readlink(self.current)))
        # A download that began before the switch still gets the old file, to the end.
        self.assertEqual(old_dmg.read(), b"dmg of 1.0.1")
        self.assertIn(b"1.0.1", old_feed.read())
        for version in ("1.0.3", "1.0.4"):
            self.release(version)
            self.run_mirror()
        self.assertEqual(old_dmg.read(), b"")
        self.assertEqual(self.leftovers(), [])

    def test_a_switch_that_fails_leaves_the_old_release(self):
        self.release("1.0.1")
        self.run_mirror()
        first = os.path.realpath(self.current)
        replace = os.replace

        def broken(source, target):
            if target == self.current:
                raise OSError("disk trouble")
            replace(source, target)

        mirror.os.replace = broken
        self.addCleanup(setattr, mirror.os, "replace", replace)
        self.release("1.0.2")
        code, line = self.run_mirror()
        self.assertEqual((code, line["result"]), (1, "error"))
        self.assertEqual(os.path.realpath(self.current), first)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])
        mirror.os.replace = replace
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(len(os.listdir(os.path.join(self.base, "versions"))), 2)

    def test_what_a_killed_run_left_behind_is_cleared(self):
        self.release("1.0.1")
        self.run_mirror()
        os.makedirs(os.path.join(self.base, "staging-abc"))
        with open(os.path.join(self.base, "staging-abc", "muesli-1.0.2.dmg"), "wb") as f:
            f.write(b"half")
        os.symlink("versions/nothing", os.path.join(self.base, "current.new"))
        os.makedirs(os.path.join(self.base, "versions", "orphan"))
        os.makedirs(os.path.join(self.base, "mount-abc"))  # not mounted any more (a restart)
        self.assertEqual(self.run_mirror()[1]["result"], "same")
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(len(os.listdir(os.path.join(self.base, "versions"))), 1)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])

    def test_only_one_run_at_a_time(self):
        os.makedirs(self.base)
        with open(os.path.join(self.base, "lock"), "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            self.release("1.0.1")
            code, line = self.run_mirror()
            self.assertEqual((code, line["result"]), (0, "busy"))
            self.assertEqual(self.calls(), [])
        self.assertEqual(self.run_mirror()[1]["result"], "mirrored")

    def test_files_can_be_read_by_the_gateway_and_changed_by_nobody_else(self):
        self.release("1.0.1")
        self.run_mirror()
        for name in self.served():
            self.assertEqual(os.stat(os.path.join(self.current, name)).st_mode & 0o777, 0o644, name)
        self.assertEqual(os.stat(self.base).st_mode & 0o777, 0o755)


class LogTest(MirrorCase):
    def test_one_line_per_run_with_known_fields(self):
        self.run_mirror()
        self.release("1.0.1")
        self.run_mirror()
        self.run_mirror()
        self.release("1.0.2", dmg=b"a bad-codesign image")
        self.run_mirror()
        self.assertEqual([line["result"] for line in self.logs], ["no_release", "mirrored", "same", "rejected"])
        fields = {"event", "result", "tag", "dmg", "bytes", "why", "kept"}
        for line in self.logs:
            self.assertEqual(line["event"], "mirror")
            self.assertLessEqual(set(line), fields)

    def test_the_command_writes_json_lines(self):
        import subprocess
        launcher = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "bin", "muesli-release-mirror")
        self.release("1.0.1")
        environ = {"MUESLI_MIRROR_DIR": self.base, "MUESLI_MIRROR_GATEKEEPER": "0", "PATH": "/usr/bin:/bin",
                   "MUESLI_MIRROR_TEAM_ID": TEAM, "MUESLI_MIRROR_TAG_SIGNERS": SIGNER,
                   "MUESLI_MIRROR_TAG_KEYS": KEY}
        for tool in ("gh", "hdiutil", "codesign"):
            environ["MUESLI_MIRROR_" + tool.upper()] = os.path.join(self.tools, tool)
        done = subprocess.run([sys.executable, "-I", "-B", launcher], env=environ, capture_output=True, text=True)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        line = json.loads(done.stdout)
        self.assertEqual((line["event"], line["result"], line["tag"]), ("mirror", "mirrored", "v1.0.1"))
        self.assertIn("ts", line)
        self.assertEqual(self.served(), ["appcast.xml", "muesli-1.0.1.dmg", "release.json"])

    def test_the_command_can_check_one_feed(self):
        # The release workflow asks this before it publishes.
        import subprocess
        launcher = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "bin", "muesli-release-mirror")
        dmg = os.path.join(self.assets, "muesli-1.0.2.dmg")
        feed_file = os.path.join(self.assets, "appcast.xml")
        with open(dmg, "wb") as f:
            f.write(b"1234567")

        def check(data, *arguments):
            with open(feed_file, "wb") as f:
                f.write(data)
            done = subprocess.run([sys.executable, "-I", "-B", launcher, "--check", *arguments],
                                  env={"PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
            return done.returncode, done.stderr

        self.assertEqual(check(appcast("1.0.2", 7), feed_file, dmg), (0, ""))
        code, said = check(appcast("1.0.2", 8), feed_file, dmg)
        self.assertEqual((code, said), (1, "the mirror would refuse this release: appcast: enclosure\n"))
        self.assertEqual(check(feed("1.0.2", 7).encode(), feed_file, dmg)[1],
                         "the mirror would refuse this release: appcast: not signed\n")
        self.assertEqual(check(appcast("1.0.2", 7), feed_file, feed_file)[0], 1)
        self.assertEqual(check(appcast("1.0.2", 7), feed_file)[0], 2)
        self.assertFalse(os.path.exists(self.base))  # it mirrors nothing


class ServedTest(MirrorCase):
    def test_the_gateway_serves_what_the_mirror_put_there(self):
        fake = FakeUpstream()
        self.addCleanup(fake.close)
        gateway = RunningGateway(fake.url, release_dir=self.current)
        self.addCleanup(gateway.close)
        self.assertEqual(gateway.request("GET", "/download/latest", key=None)[0], 404)
        for version in ("1.0.1", "1.0.2"):
            dmg = self.release(version)
            self.run_mirror()
            status, headers, _ = gateway.request("GET", "/download/latest", key=None)
            self.assertEqual((status, headers["Location"]), (302, "/download/muesli-%s.dmg" % version))
            self.assertEqual(gateway.request("GET", headers["Location"], key=None)[2], dmg)
            self.assertEqual(gateway.request("GET", "/appcast.xml", key=None)[2],
                             appcast(version, len(dmg)))
        self.assertEqual(gateway.request("GET", "/download/muesli-1.0.1.dmg", key=None)[2], b"dmg of 1.0.1")
        self.assertEqual(gateway.request("GET", "/download/release.json", key=None)[0], 404)


if __name__ == "__main__":
    unittest.main()
