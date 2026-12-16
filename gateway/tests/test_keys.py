import contextlib
import io
import os
import stat
import tempfile
import unittest

from muesli_gateway import keys


class KeysTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = os.path.join(self.folder.name, "sub", "keys.json")

    def test_add_gives_a_key_that_verifies(self):
        key_id, key = keys.add(self.path, "anna")
        self.assertTrue(key.startswith("msl_%s_" % key_id))
        self.assertEqual(keys.KeyStore(self.path).verify(key), key_id)

    def test_store_holds_the_hash_not_the_key_and_is_private(self):
        key_id, key = keys.add(self.path, "anna")
        with open(self.path) as f:
            content = f.read()
        secret = key.split("_", 2)[2]
        self.assertNotIn(key, content)
        self.assertNotIn(secret, content)
        self.assertIn(keys.hash_key(key), content)
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(self.path)).st_mode), 0o700)

    def test_unknown_malformed_and_missing_keys_are_refused(self):
        key_id, key = keys.add(self.path, "anna")
        store = keys.KeyStore(self.path)
        other_id, other = keys.new_key()
        for presented in ("", None, "x", other, key[:-1], key + "x", key.upper(),
                          "msl_%s_%s" % (key_id, other.split("_", 2)[2]), "é" * 50):
            self.assertIsNone(store.verify(presented), presented)

    def test_no_store_lets_nobody_in(self):
        _, key = keys.new_key()
        self.assertIsNone(keys.KeyStore(self.path).verify(key))

    def test_revocation_takes_effect_without_a_new_store_object(self):
        key_id, key = keys.add(self.path, "anna")
        _, other = keys.add(self.path, "bruno")
        store = keys.KeyStore(self.path)
        self.assertEqual(store.verify(key), key_id)
        self.assertEqual(keys.revoke(self.path, "anna"), [key_id])
        self.assertIsNone(store.verify(key))
        self.assertIsNotNone(store.verify(other))

    def test_a_key_added_later_is_seen(self):
        keys.add(self.path, "anna")
        store = keys.KeyStore(self.path)
        store.verify("x")
        key_id, key = keys.add(self.path, "bruno")
        self.assertEqual(store.verify(key), key_id)

    def test_one_active_key_per_name_and_a_new_one_after_revoking(self):
        _, first = keys.add(self.path, "anna")
        with self.assertRaises(keys.StoreError):
            keys.add(self.path, "anna")
        keys.revoke(self.path, "anna")
        new_id, second = keys.add(self.path, "anna")
        store = keys.KeyStore(self.path)
        self.assertIsNone(store.verify(first))
        self.assertEqual(store.verify(second), new_id)

    def test_revoke_of_nobody_and_bad_names_fail(self):
        with self.assertRaises(keys.StoreError):
            keys.revoke(self.path, "nobody")
        for name in ("", "Anna", "a b", "../x", "a" * 33):
            with self.assertRaises(keys.StoreError):
                keys.add(self.path, name)

    def test_a_broken_store_lets_nobody_in_and_says_so(self):
        _, key = keys.add(self.path, "anna")
        errors = []
        store = keys.KeyStore(self.path, on_error=errors.append)
        self.assertIsNotNone(store.verify(key))
        with open(self.path, "w") as f:
            f.write("{not json")
        self.assertIsNone(store.verify(key))
        self.assertEqual(len(errors), 1)
        self.assertNotIn(key, errors[0])

    def test_a_store_others_can_read_lets_nobody_in(self):
        _, key = keys.add(self.path, "anna")
        os.chmod(self.path, 0o644)
        errors = []
        self.assertIsNone(keys.KeyStore(self.path, on_error=errors.append).verify(key))
        self.assertIn("600", errors[0])

    def run_cli(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = keys.main(["--store", self.path, *args])
        return code, out.getvalue(), err.getvalue()

    def test_cli_add_prints_only_the_key_on_stdout_and_list_never_shows_it(self):
        code, out, err = self.run_cli("add", "anna")
        self.assertEqual(code, 0)
        key = out.strip()
        self.assertEqual(out, key + "\n")
        self.assertNotIn(key, err)
        self.assertIsNotNone(keys.KeyStore(self.path).verify(key))
        code, listing, _ = self.run_cli("list")
        self.assertEqual(code, 0)
        self.assertIn("anna", listing)
        self.assertIn("active", listing)
        self.assertNotIn(key.split("_", 2)[2], listing)
        self.assertNotIn(keys.hash_key(key), listing)

    def test_cli_revoke_and_errors(self):
        self.run_cli("add", "anna")
        code, out, _ = self.run_cli("revoke", "anna")
        self.assertEqual(code, 0)
        self.assertIn("revoked", out)
        self.assertIn("revoked", self.run_cli("list")[1])
        code, out, err = self.run_cli("revoke", "anna")
        self.assertEqual((code, out), (1, ""))
        self.assertIn("no active key", err)


if __name__ == "__main__":
    unittest.main()
