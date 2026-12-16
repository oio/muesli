"""The release mirror: copy the latest GitHub release of muesli to this Mac.

Installed copies and new users get muesli from the gateway's own address, not from
GitHub, so that nothing is served that has not passed the checks below. This command
(run on a timer, every 10 minutes as deployed) asks
`gh` for the latest release that is neither a draft nor a prerelease. If it is
not the one already mirrored, it downloads the DMG and the appcast into a
staging folder, checks them, and only then switches the folder the gateway
serves (server.py, MUESLI_RELEASE_DIR) to them:

    <dir>/current -> versions/<version>-<id>     a link, replaced in one rename
    <dir>/versions/<version>-<id>/appcast.xml
                                 /muesli-<version>.dmg    plus up to keep-1 older DMGs
                                 /release.json            what was mirrored (never served)
    <dir>/mirrored.json          the sha256 of every DMG ever served, by name (never served)

The checks, in order: the tag is the DMG's version and is an annotated tag that GitHub
verified as signed, with a key we pinned, by an account we allow (check_tag); the sizes
are within bounds; the DMG's name was not
served before with other bytes; the DMG is whole, signed by our team with a
Developer ID and notarized; the muesli.app inside is signed by our team under our
bundle id; the feed is exactly what scripts/appcast.sh writes for this DMG.

A release that fails a check is left out and the old one stays. The feed is served
byte for byte as it was downloaded: it is signed, and installed copies check that.
One JSON line per run on stdout; exit status 0 when there was nothing to do or it
worked.

    muesli-release-mirror --check <appcast.xml> <dmg>

checks only that feed against that DMG file (the release workflow runs it before
publishing, so that a feed the mirror would refuse never becomes a release).

    muesli-release-mirror --check-tag <tag>

asks GitHub about that tag only, with the same rule (the release workflow runs it before
it builds anything).
"""

import base64
import binascii

import fcntl
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree

from . import releases

MIB = 1024 * 1024
TAG = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
TEAM = re.compile(r"[A-Z0-9]{10}")
BUNDLE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,99}")
APP = "muesli.app"

# The feed, as scripts/appcast.sh writes it and Sparkle's sign_update signs it.
FEED_HEAD = '<?xml version="1.0" encoding="utf-8"?>\n'
FEED_SIGNATURE = "<!-- sparkle-signatures:"
FEED_BLOCK = re.compile(r"<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/=]{88})\nlength: ([0-9]{1,7})\n-->\n")
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
PUB_DATE = re.compile(r"[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} \+0000")
BUILD = re.compile(r"[0-9]{1,9}")
SYSTEM = re.compile(r"[0-9]{1,3}(\.[0-9]{1,3}){0,2}")
VIEW_FIELDS = "tagName,isDraft,isPrerelease,assets"
SHA = re.compile(r"[0-9a-f]{40}([0-9a-f]{24})?")
LOGIN = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?(?:\[bot\])?")
FINGERPRINT = re.compile(r"SHA256:[A-Za-z0-9+/]{43}")  # as `ssh-keygen -l` prints an SSH key
SSH_SIGNATURE = re.compile(r"-----BEGIN SSH SIGNATURE-----\n([A-Za-z0-9+/=\n]{1,8000})-----END SSH SIGNATURE-----\n?")
# Who GitHub says the tagger of a tag object is: the account that has the tagger's email.
TAGGER = ("query($owner:String!,$name:String!,$oid:GitObjectID!){repository(owner:$owner,name:$name)"
          "{object(oid:$oid){__typename oid ... on Tag{tagger{user{login}}}}}}")


class Settings:
    """Settings, each from an environment variable MUESLI_MIRROR_<NAME>."""

    defaults = {
        "repo": "oio/muesli",
        "dir": "~/Library/Application Support/muesli-releases",
        "base_url": "https://muesli.oio.party",  # the appcast must name the DMG under it
        "team_id": "",                # the Apple team that must have signed the DMG and the app; required
        # Who may release (check_tag). Lists, separated by commas or spaces. While either of the
        # first two is empty no new release is mirrored.
        "tag_signers": "",            # GitHub logins whose signed tags are releases
        "tag_keys": "",               # the SSH keys those tags must be signed with: SHA256:… fingerprints
        "tag_grandfathered": "",      # <tag>=<sha of its tag object>: releases from before tags were signed
        "bundle_id": "studio.oio.muesli",  # the app in the DMG, and the feed's sparkle:bundleIdentifier
        "signed_feed": 1,             # 0: also accept a feed without Sparkle's signature block (1.0.1's)
        "keep": 3,                    # DMGs served: the release and the versions before it
        "gatekeeper": 1,              # 0: skip spctl (the DMG need not be notarized)
        "retry_after": 21600.0,       # seconds before a release that failed a check is tried again
        "gh_timeout": 60.0,           # seconds for the question to GitHub
        "download_timeout": 900.0,    # seconds for the download
        "check_timeout": 300.0,       # seconds for each of hdiutil, codesign, spctl
        "max_appcast": MIB,
        "max_dmg": 200 * MIB,         # a larger DMG is not downloaded
        "gh": "gh",
        "hdiutil": "/usr/bin/hdiutil",
        "codesign": "/usr/bin/codesign",
        "spctl": "/usr/sbin/spctl",
    }

    def __init__(self, environ=None, **overrides):
        environ = os.environ if environ is None else environ
        for name, default in self.defaults.items():
            value = overrides.get(name, environ.get("MUESLI_MIRROR_" + name.upper()) or default)
            setattr(self, name, type(default)(value))
        self.dir = os.path.expanduser(self.dir)
        listed = lambda text: re.split(r"[,\s]+", text.strip())
        self.tag_signers = {login.lower() for login in listed(self.tag_signers) if LOGIN.fullmatch(login)}
        self.tag_keys = {key for key in listed(self.tag_keys) if FINGERPRINT.fullmatch(key)}
        self.tag_grandfathered = dict(pair.split("=") for pair in listed(self.tag_grandfathered)
                                      if re.fullmatch(TAG.pattern + "=" + SHA.pattern, pair))
        self.base_url = self.base_url.rstrip("/")


class Stop(Exception):
    """The run ends here: the result for the log, and why."""

    def __init__(self, result, why=""):
        self.result, self.why = result, why


def command(arguments, timeout):
    """Run a command. Return (exit status, stdout, first line of stderr)."""
    environ = dict(os.environ, GH_PROMPT_DISABLED="1", GH_NO_UPDATE_NOTIFIER="1", NO_COLOR="1")
    try:
        done = subprocess.run(arguments, capture_output=True, timeout=timeout, env=environ,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return -1, b"", "timeout"
    except OSError as e:
        return -1, b"", type(e).__name__
    words = done.stderr.decode("utf-8", "replace").strip().splitlines()
    return done.returncode, done.stdout, (words[0][:200] if words else "")


def latest_release(settings):
    """What GitHub calls the latest release: (tag, DMG asset, appcast asset), or None."""
    status, out, said = command([settings.gh, "release", "view", "-R", settings.repo,
                                 "--json", VIEW_FIELDS], settings.gh_timeout)
    if status != 0:
        if "release not found" in said:
            return None
        raise Stop("error", "gh: " + (said or "exit %d" % status))
    try:
        release = json.loads(out)
        tag, assets = release["tagName"], release["assets"]
        if not (isinstance(tag, str) and TAG.fullmatch(tag) and isinstance(assets, list)):
            raise ValueError
        if release.get("isDraft") or release.get("isPrerelease"):
            return None
        named = {}
        for asset in assets:
            if asset.get("state", "uploaded") != "uploaded" or not isinstance(asset["size"], int):
                continue
            if asset["name"] == releases.APPCAST or releases.version(asset["name"]) is not None:
                named.setdefault(asset["name"], []).append(asset)
    except (ValueError, KeyError, TypeError, AttributeError):
        raise Stop("error", "gh: not a release")
    dmgs = [name for name in named if name != releases.APPCAST]
    if len(dmgs) != 1 or releases.APPCAST not in named or any(len(found) != 1 for found in named.values()):
        # Usually a release whose files are still being uploaded: the next run sees them.
        raise Stop("incomplete")
    return tag, named[dmgs[0]][0], named[releases.APPCAST][0]


def signature(tag, *assets):
    """What tells one upload of a release from another."""
    return {"tag": tag, "assets": sorted([a["name"], a["size"], str(a.get("updatedAt", "")),
                                          str(a.get("digest") or "")] for a in assets)}


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            found = json.load(f)
        return found if isinstance(found, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path, content):
    with open(path + ".new", "w", encoding="utf-8") as f:
        json.dump(content, f, indent=1)
        f.write("\n")
    os.chmod(path + ".new", 0o644)
    os.replace(path + ".new", path)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for part in iter(lambda: f.read(MIB), b""):
            digest.update(part)
    return digest.hexdigest()


def download(settings, tag, assets, folder):
    """Fetch the assets into the folder; each must be the file GitHub listed."""
    arguments = [settings.gh, "release", "download", tag, "-R", settings.repo, "-D", folder]
    for asset in assets:
        arguments += ["-p", asset["name"]]
    status, _, said = command(arguments, settings.download_timeout)
    if status != 0:
        raise Stop("download_failed", "gh: " + (said or "exit %d" % status))
    for asset in assets:
        path = os.path.join(folder, asset["name"])
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) != asset["size"]:
            raise Stop("download_failed", "size")
        kind, _, wanted = str(asset.get("digest") or "").partition(":")
        if kind == "sha256" and sha256(path) != wanted.lower():
            raise Stop("download_failed", "checksum")
        os.chmod(path, 0o644)
        with open(path, "rb") as f:
            os.fsync(f.fileno())
    if sorted(os.listdir(folder)) != sorted(asset["name"] for asset in assets):
        raise Stop("download_failed", "unexpected files")


def version_of(dmg):
    """"1.0.2" for "muesli-1.0.2.dmg"."""
    return dmg[len("muesli-"):-len(".dmg")]


def github(settings, *arguments):
    """Ask GitHub's API through gh. Return the answer, or None when GitHub has no such thing."""
    status, out, said = command([settings.gh, "api", *arguments], settings.gh_timeout)
    if status != 0:
        if "HTTP 404" in said:
            return None
        raise Stop("error", "gh: " + (said or "exit %d" % status))
    try:
        found = json.loads(out)
    except ValueError:
        found = None
    if not isinstance(found, dict):
        raise Stop("error", "gh: not an answer")
    return found


def ssh_key(signature):
    """The fingerprint (SHA256:…, as `ssh-keygen -l` prints it) of the key that made an SSH
    signature, which carries the public key; None when it is not an SSH signature."""
    match = SSH_SIGNATURE.fullmatch(signature) if isinstance(signature, str) else None
    try:
        blob = base64.b64decode(match.group(1).replace("\n", ""), validate=True)
        length, = struct.unpack(">I", blob[10:14])
        key = blob[14:14 + length]
        if blob[:10] != b"SSHSIG\x00\x00\x00\x01" or not 0 < length == len(key):
            return None
    except (AttributeError, binascii.Error, struct.error):
        return None
    return "SHA256:" + base64.b64encode(hashlib.sha256(key).digest()).decode().rstrip("=")


def check_tag(settings, tag, dmg=None):
    """Who may release, in one place. The tag is the one the
    release workflow gives this DMG, v<version>, and on GitHub it is

    - an annotated tag, carrying this name, on a commit;
    - signed, and GitHub calls the signature verified: it is valid, and the key is a signing
      key of the account that has the tagger's email as a verified one;
    - signed with an SSH key in tag_keys (the key is part of the signature GitHub verified);
    - by an account in tag_signers (the account GitHub finds for the tagger's email, which
      "verified" makes the key's account).

    A tag in tag_grandfathered, still the same tag object, is taken as it is. GitHub is asked
    about the ref once and about the object by its hash, so the answers are about one thing.
    Return what goes into release.json; raise Stop("rejected", "tag: …").
    """
    if not TAG.fullmatch(tag) or (dmg is not None and tag != "v" + version_of(dmg)):
        raise Stop("rejected", "tag")
    try:
        ref = github(settings, "repos/%s/git/ref/tags/%s" % (settings.repo, tag))
        if ref is None or ref["ref"] != "refs/tags/" + tag:
            raise Stop("rejected", "tag: not found")
        kind, sha = ref["object"]["type"], ref["object"]["sha"]
        if not (isinstance(sha, str) and SHA.fullmatch(sha)):
            raise ValueError
        if kind != "tag":
            raise Stop("rejected", "tag: not annotated")  # a lightweight tag: nothing to sign
        found = github(settings, "repos/%s/git/tags/%s" % (settings.repo, sha))
        if found is None or found["sha"] != sha:
            raise ValueError
        commit, verification = found["object"]["sha"], found["verification"]
        if found["tag"] != tag:
            raise Stop("rejected", "tag: named otherwise")  # a signed tag pushed under another name
        if found["object"]["type"] != "commit" or not (isinstance(commit, str) and SHA.fullmatch(commit)):
            raise Stop("rejected", "tag: not on a commit")
        facts = {"tag_sha": sha, "commit": commit}
        if settings.tag_grandfathered.get(tag) == sha:
            return dict(facts, grandfathered=True)
        if not settings.tag_signers or not settings.tag_keys:
            raise Stop("rejected", "tag: MUESLI_MIRROR_TAG_%s is not set"
                       % ("KEYS" if settings.tag_signers else "SIGNERS"))
        if verification["verified"] is not True:
            reason = str(verification.get("reason") or "")
            raise Stop("rejected", "tag: not verified" + (" (%s)" % reason if re.fullmatch("[a-z_]{1,40}", reason) else ""))
        key = ssh_key(verification["signature"])
        if key is None:
            raise Stop("rejected", "tag: not an SSH signature")
        if key not in settings.tag_keys:
            raise Stop("rejected", "tag: unknown key " + key)
        owner, _, name = settings.repo.partition("/")
        answer = github(settings, "graphql", "-f", "query=" + TAGGER, "-f", "owner=" + owner,
                        "-f", "name=" + name, "-f", "oid=" + sha)
        tagged = answer["data"]["repository"]["object"]
        if tagged["__typename"] != "Tag" or tagged["oid"] != sha:
            raise ValueError
        login = ((tagged["tagger"] or {}).get("user") or {}).get("login")
        if not (isinstance(login, str) and LOGIN.fullmatch(login)):
            raise Stop("rejected", "tag: unknown signer")
        if login.lower() not in settings.tag_signers:
            raise Stop("rejected", "tag: signer " + login)
        return dict(facts, signer=login, key=key)
    except (ValueError, KeyError, TypeError, AttributeError):
        raise Stop("error", "gh: not a tag")


def check_sizes(settings, dmg_asset, feed_asset):
    """Nothing is downloaded that is larger than a release can be."""
    if dmg_asset["size"] > settings.max_dmg or feed_asset["size"] > settings.max_appcast:
        raise Stop("rejected", "too large")


def served_before(settings, current):
    """{DMG name: sha256} of every DMG served so far: mirrored.json, and whatever is being
    served that it does not list yet (the releases mirrored before this file existed)."""
    path = os.path.join(settings.dir, "mirrored.json")
    known = {name: digest for name, digest in read_json(path).items() if isinstance(digest, str)}
    missing = [name for name in releases.dmgs(current) if name not in known]
    for name in missing:
        known[name] = sha256(os.path.join(current, name))
    if missing:
        write_json(path, known)
    return known


def requirement(settings, identifier=None):
    """The code requirement: signed with a Developer ID Application certificate of our
    team (and, with an identifier, under that bundle id)."""
    return ('%sanchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
            ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
            ' and certificate leaf[subject.OU] = "%s"'
            % ('identifier "%s" and ' % identifier if identifier else "", settings.team_id))


def check_dmg(settings, path, mount):
    """The image is whole, signed by our team and (unless turned off) accepted by
    Gatekeeper; the app inside is ours too. `mount` is a folder to make and remove."""
    checks = [("hdiutil", [settings.hdiutil, "verify", "-quiet", path]),
              ("codesign", [settings.codesign, "--verify", "--strict", "-R=" + requirement(settings), path])]
    if settings.gatekeeper:
        checks.append(("spctl", [settings.spctl, "--assess", "--type", "open",
                                 "--context", "context:primary-signature", path]))
    for name, arguments in checks:
        if command(arguments, settings.check_timeout)[0] != 0:
            raise Stop("rejected", name)
    # Only an image that our team signed is mounted.
    os.mkdir(mount)
    try:
        if command([settings.hdiutil, "attach", "-readonly", "-nobrowse", "-noautoopen", "-noverify",
                    "-mountpoint", mount, path], settings.check_timeout)[0] != 0:
            raise Stop("rejected", "mount")
        try:
            app = os.path.join(mount, APP)
            if os.path.islink(app) or not os.path.isdir(app):
                raise Stop("rejected", "no app")
            if command([settings.codesign, "--verify", "--deep", "--strict",
                        "-R=" + requirement(settings, settings.bundle_id), app], settings.check_timeout)[0] != 0:
                raise Stop("rejected", "app codesign")
        finally:
            unmount(settings, mount)
    finally:
        remove_mount(mount)


def unmount(settings, mount):
    if command([settings.hdiutil, "detach", mount], settings.check_timeout)[0] != 0:
        command([settings.hdiutil, "detach", "-force", mount], settings.check_timeout)


def remove_mount(mount):
    """Remove the empty folder an image was mounted on. Never its contents: if the image
    is somehow still mounted, they are the image's."""
    try:
        os.rmdir(mount)
    except OSError:
        pass


def check_appcast(settings, path, dmg, size):
    """The feed is, to the element, what scripts/appcast.sh writes for this DMG: one item
    with one enclosure, the DMG at the public address with its length; UTF-8; no DOCTYPE,
    entity, comment, CDATA or processing instruction; nothing Sparkle would show or open
    (no informationalUpdate, link, releaseNotesLink or description in the item). Unless
    signed_feed is 0 it ends in Sparkle's signature block, whose length is the feed's.
    The signature itself is checked by the release workflow and by each installed copy."""
    try:
        if os.path.getsize(path) > settings.max_appcast:
            raise ValueError("too large")
        with open(path, "rb") as f:
            data = f.read()
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            raise ValueError("not UTF-8")
        if not text.startswith(FEED_HEAD):
            raise ValueError("not a UTF-8 XML document")
        if any(ord(letter) < 32 and letter != "\n" for letter in text):
            raise ValueError("control characters")
        at = text.find(FEED_SIGNATURE)
        content, block = (text, "") if at < 0 else (text[:at], text[at:])
        if block:
            match = FEED_BLOCK.fullmatch(block)
            if not match or int(match.group(2)) != len(content.encode("utf-8")):
                raise ValueError("signature block")
            try:
                if len(base64.b64decode(match.group(1), validate=True)) != 64:
                    raise ValueError("signature block")
            except binascii.Error:
                raise ValueError("signature block")
        elif settings.signed_feed:
            raise ValueError("not signed")
        if "<!" in content or "<?" in content[len(FEED_HEAD):] or not content.endswith("</rss>\n"):
            raise ValueError("markup")  # DOCTYPE, ENTITY, a comment, CDATA, an instruction
        try:
            root = xml.etree.ElementTree.fromstring(content.encode("utf-8"))
        except xml.etree.ElementTree.ParseError:
            raise ValueError("not XML")

        def inside(element, name, tags, attributes=None):
            """The children of the element, which must be exactly these, in this order."""
            if (element.tag != name or element.attrib != (attributes or {})
                    or [child.tag for child in element] != tags
                    or (element.text or "").strip() or any((child.tail or "").strip() for child in element)):
                raise ValueError(name)
            return list(element)

        def said(element):
            """The text of an element that has nothing else."""
            if len(element) or element.attrib:
                raise ValueError(element.tag.replace(SPARKLE, "sparkle:"))
            return element.text or ""

        def must(right, what):
            if not right:
                raise ValueError(what)

        version = version_of(dmg)
        channel, = inside(root, "rss", ["channel"], {"version": "2.0"})
        about = ["title", "link", "description", "language"]
        named = SPARKLE + "bundleIdentifier" in [child.tag for child in channel]
        must(named or not settings.signed_feed, "no sparkle:bundleIdentifier")
        *about, item = inside(channel, "channel", about + [SPARKLE + "bundleIdentifier"] * named + ["item"])
        wanted = ["muesli", settings.base_url + "/appcast.xml", "muesli updates", "en"] + [settings.bundle_id] * named
        must([said(element) for element in about] == wanted, "channel")
        title, date, build, short, system, enclosure = inside(item, "item", [
            "title", "pubDate", SPARKLE + "version", SPARKLE + "shortVersionString",
            SPARKLE + "minimumSystemVersion", "enclosure"])
        must(said(title) == "muesli " + version, "title")
        must(PUB_DATE.fullmatch(said(date)), "pubDate")
        must(BUILD.fullmatch(said(build)), "sparkle:version")
        must(said(short) == version, "sparkle:shortVersionString")
        must(SYSTEM.fullmatch(said(system)), "sparkle:minimumSystemVersion")
        must(not len(enclosure) and not (enclosure.text or "").strip(), "enclosure")
        offer = dict(enclosure.attrib)
        try:
            must(len(base64.b64decode(offer.pop(SPARKLE + "edSignature", ""), validate=True)) == 64,
                 "enclosure signature")
        except binascii.Error:
            raise ValueError("enclosure signature")
        must(offer == {"url": "%s/download/%s" % (settings.base_url, dmg), "length": str(size),
                       "type": "application/octet-stream"}, "enclosure")
    except (OSError, ValueError) as e:
        raise Stop("rejected", "appcast: %s" % (e if isinstance(e, ValueError) else type(e).__name__))


def tidy(settings, keep):
    """Remove what a killed run left behind and the version folders no longer needed."""
    for name in os.listdir(settings.dir):
        path = os.path.join(settings.dir, name)
        if name.startswith("mount-"):
            if os.path.ismount(path):
                unmount(settings, path)
            remove_mount(path)
        elif name.startswith("staging-"):
            shutil.rmtree(path, ignore_errors=True)
        elif name == "current.new" or name.endswith(".json.new"):
            os.remove(path)
    versions = os.path.join(settings.dir, "versions")
    for name in os.listdir(versions):
        if name not in keep:
            shutil.rmtree(os.path.join(versions, name), ignore_errors=True)


def mirror(settings, clock):
    """One run under the lock. Return the fields of the log line; raise Stop."""
    base = settings.dir
    if not TEAM.fullmatch(settings.team_id) or not BUNDLE.fullmatch(settings.bundle_id):
        raise Stop("error", "MUESLI_MIRROR_TEAM_ID is not a team id" if BUNDLE.fullmatch(settings.bundle_id)
                   else "MUESLI_MIRROR_BUNDLE_ID is not a bundle id")
    current = os.path.join(base, "current")
    rejected_file = os.path.join(base, "rejected.json")
    serving = os.path.basename(os.readlink(current)) if os.path.islink(current) else None
    state = read_json(os.path.join(current, "release.json")) if serving else {}
    tidy(settings, {serving, state.get("previous")})

    found = latest_release(settings)
    if found is None:
        return {"result": "no_release"}
    tag, dmg_asset, feed_asset = found
    dmg = dmg_asset["name"]
    fields = {"tag": tag, "dmg": dmg}
    mark = signature(tag, dmg_asset, feed_asset)
    if state.get("signature") == mark:
        return dict(fields, result="same")
    rejected = read_json(rejected_file)
    if rejected.get("signature") == mark and 0 <= clock() - rejected.get("at", 0) < settings.retry_after:
        raise Stop("rejected_before", rejected.get("why", ""))
    tagged = check_tag(settings, tag, dmg)
    check_sizes(settings, dmg_asset, feed_asset)
    known = served_before(settings, current)

    staging = tempfile.mkdtemp(prefix="staging-", dir=base)
    folder = staging
    try:
        download(settings, tag, [dmg_asset, feed_asset], staging)
        try:
            # A version is one file for ever: Cloudflare and Sparkle both rely on it.
            digest = sha256(os.path.join(staging, dmg))
            if known.get(dmg, digest) != digest:
                raise Stop("rejected", "version reused")
            check_dmg(settings, os.path.join(staging, dmg),
                      os.path.join(base, "mount-" + os.path.basename(staging)[len("staging-"):]))
            check_appcast(settings, os.path.join(staging, releases.APPCAST), dmg, dmg_asset["size"])
        except Stop as stop:
            write_json(rejected_file, {"signature": mark, "why": stop.why, "at": clock()})
            raise
        # The versions before this one stay, so that older feed entries keep working. A
        # newer one does not: /download/latest is the highest version in the folder.
        older = [name for name in releases.dmgs(current) if releases.version(name) < releases.version(dmg)]
        kept = older[:max(0, settings.keep - 1)]
        for name in kept:
            try:
                os.link(os.path.join(current, name), os.path.join(staging, name))
            except OSError:
                shutil.copy2(os.path.join(current, name), os.path.join(staging, name))
        write_json(os.path.join(staging, "release.json"),
                   {"tag": tag, **tagged, "dmg": dmg, "sha256": digest, "signature": mark, "previous": serving,
                    "mirrored": time.strftime("%Y-%m-%dT%H:%M:%S%z")})
        os.chmod(staging, 0o755)
        name = "%s-%s" % (dmg[len("muesli-"):-len(".dmg")], os.path.basename(staging)[len("staging-"):])
        folder = os.path.join(base, "versions", name)
        os.rename(staging, folder)
        # The switch: a new link renamed over the old one. A request sees the old folder
        # or the new one, never a mix; files already open are read to their end.
        os.symlink(os.path.join("versions", name), current + ".new")
        os.replace(current + ".new", current)
    except BaseException:
        shutil.rmtree(folder, ignore_errors=True)
        if os.path.lexists(current + ".new"):
            os.remove(current + ".new")
        raise
    write_json(os.path.join(base, "mirrored.json"), dict(known, **{dmg: digest}))
    tidy(settings, {name, serving})
    if os.path.exists(rejected_file):
        os.remove(rejected_file)
    return dict(fields, result="mirrored", bytes=dmg_asset["size"], kept=len(kept))


def run(settings, log, clock=time.time):
    """One run. Write one log line; return the exit status."""
    os.makedirs(os.path.join(settings.dir, "versions"), exist_ok=True)
    os.chmod(settings.dir, 0o755)
    with open(os.path.join(settings.dir, "lock"), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            log(event="mirror", result="busy")  # another run is still downloading
            return 0
        try:
            log(event="mirror", **mirror(settings, clock))
            return 0
        except Stop as stop:
            log(event="mirror", result=stop.result, why=stop.why)
        except OSError as e:
            log(event="mirror", result="error", why=type(e).__name__)
        return 1


def main():
    def log(**fields):
        fields = {"ts": time.strftime("%Y-%m-%dT%H:%M:%S%z"), **fields}
        sys.stdout.write(json.dumps(fields) + "\n")
        sys.stdout.flush()

    if sys.argv[1:2] == ["--check"]:
        if len(sys.argv) != 4:
            sys.stderr.write("usage: muesli-release-mirror --check <appcast.xml> <dmg>\n")
            return 2
        feed, dmg = sys.argv[2:]
        try:
            if releases.version(os.path.basename(dmg)) is None:
                raise Stop("rejected", "the DMG is not named muesli-<version>.dmg")
            check_appcast(Settings(), feed, os.path.basename(dmg), os.path.getsize(dmg))
        except Stop as stop:
            sys.stderr.write("the mirror would refuse this release: %s\n" % stop.why)
            return 1
        sys.stdout.write("the mirror accepts %s for %s\n" % (feed, os.path.basename(dmg)))
        return 0
    if sys.argv[1:2] == ["--check-tag"]:
        if len(sys.argv) != 3:
            sys.stderr.write("usage: muesli-release-mirror --check-tag <tag>\n")
            return 2
        try:
            tagged = check_tag(Settings(), sys.argv[2])
        except Stop as stop:
            sys.stderr.write("%s: %s\n" % ("the mirror would refuse this release" if stop.result == "rejected"
                                           else "the tag could not be checked", stop.why))
            return 1
        sys.stdout.write("the mirror accepts the tag %s: %s\n" % (sys.argv[2], json.dumps(tagged, sort_keys=True)))
        return 0
    return run(Settings(), log)


if __name__ == "__main__":
    sys.exit(main())
