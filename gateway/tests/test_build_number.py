"""scripts/build-number.sh: the build number is a base plus the commit count.

Sparkle offers a release only to copies with a lower build number, and 1.0.1 went out as
build 174 from a repository with a longer history than this one. The number must be above
that from the first commit on, and grow by one with each commit.
"""
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "..", "..", "scripts", "build-number.sh")
RELEASED = 174  # 1.0.1


@unittest.skipUnless(shutil.which("git") and shutil.which("bash"), "needs git and bash")
class BuildNumberTest(unittest.TestCase):
    def setUp(self):
        self.repo = tempfile.mkdtemp(prefix="muesli-build-number-")
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)

    def git(self, *args):
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com",
                   GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com",
                   GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull)
        subprocess.run(["git", "-C", self.repo, *args], check=True, capture_output=True, env=env)

    def commit(self):
        self.git("commit", "--allow-empty", "-m", "x")

    def number(self):
        done = subprocess.run(["bash", SCRIPT, self.repo], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return int(done.stdout.strip())

    def test_the_first_commit_is_already_above_every_build_released_before(self):
        self.git("init", "-q")
        self.commit()
        self.assertEqual(self.number(), 1001)
        self.assertGreater(self.number(), RELEASED)

    def test_each_commit_adds_one(self):
        self.git("init", "-q")
        self.commit()
        first = self.number()
        self.commit()
        self.commit()
        self.assertEqual(self.number(), first + 2)

    def test_without_a_repository_it_is_the_base(self):
        self.assertEqual(self.number(), 1000)

    def test_this_checkout_is_above_the_released_builds(self):
        done = subprocess.run(["bash", SCRIPT], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertGreater(int(done.stdout.strip()), RELEASED)

    def test_a_number_at_or_below_the_floor_is_refused(self):
        low = os.path.join(self.repo, "build-number.sh")
        with open(SCRIPT) as source, open(low, "w") as target:
            text = source.read()
            self.assertIn("BASE=1000", text)
            target.write(text.replace("BASE=1000", "BASE=100", 1))
        done = subprocess.run(["bash", low, self.repo], capture_output=True, text=True)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout, "")
        self.assertIn("174", done.stderr)


if __name__ == "__main__":
    unittest.main()
