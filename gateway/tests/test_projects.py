import json
import os
import stat
import threading
import unittest

from muesli_gateway import projects
from tests.helpers import RunningGateway, free_port

PATH = "/v1/projects"


class NamesTest(unittest.TestCase):
    def test_normalise_trims_collapses_and_composes(self):
        self.assertEqual(projects.normalise("  alpha   beta \u00a0 gamma "), "alpha beta gamma")
        self.assertEqual(projects.normalise("cafe\u0301"), "caf\u00e9")
        self.assertEqual(projects.normalise("x" * 60), "x" * 60)

    def test_refused_names(self):
        for name in ("", "   ", "x" * 61, "al\x00pha", "al\npha", "al\tpha", "al\u2028pha",
                     "#alpha", "  # alpha", None, 7, ["alpha"],
                     "al\u200bpha", "al\u200dpha", "\u202ealpha", "alpha\u2066", "\ufeffalpha",
                     "al\u00adpha"):
            with self.assertRaises(projects.InvalidName, msg=repr(name)):
                projects.normalise(name)

    def test_parse_skips_comments_and_blanks_and_keeps_the_first_spelling(self):
        data = ("\ufeff# the list\n\nAlpha\n  beta  two \n#gamma\n   # indented\nALPHA\n"
                "delta\t\r\n" + "x" * 61 + "\nBeta Two\nlast").encode()
        self.assertEqual(projects.parse(data), ["Alpha", "beta two", "delta", "last"])

    def test_parse_skips_lines_with_format_characters(self):
        data = "\ufeffalpha\nbe\u200bta\n\u202egamma\ndelta\u200d\n\ufeffepsilon\nzeta\n".encode()
        self.assertEqual(projects.parse(data), ["alpha", "zeta"])

    def test_a_file_over_the_cap_is_read_in_whole_lines(self):
        line = b"project %05d\n"
        count = projects.MAX_FILE // 14 + 10
        data = b"".join(line % n for n in range(count))
        self.assertGreater(len(data), projects.MAX_FILE)
        self.assertNotEqual(projects.MAX_FILE % 14, 0)  # the cap falls inside a line
        names = projects.parse(projects.readable(data))
        self.assertEqual(len(names), projects.MAX_FILE // 14)
        self.assertEqual(names[-1], "project %05d" % (len(names) - 1))
        self.assertEqual(projects.readable(b"x" * (projects.MAX_FILE + 5)), b"")
        exact = b"a" * (projects.MAX_FILE - 1) + b"\n"
        self.assertEqual(projects.readable(exact), exact)

    def test_parse_survives_bytes_that_are_not_utf8(self):
        self.assertEqual(projects.parse(b"alpha\n\xff\xfe\nbeta\n")[0], "alpha")
        self.assertIn("beta", projects.parse(b"alpha\n\xff\xfe\nbeta\n"))


class ProjectsCase(unittest.TestCase):
    def start(self, content=None, **settings):
        gateway = RunningGateway("http://127.0.0.1:%d" % free_port(),
                                 projects_file="set below", **settings)
        self.addCleanup(gateway.close)
        self.file = os.path.join(gateway.folder.name, "lists", "projects.txt")
        gateway.httpd.gateway.projects.path = self.file
        if content is not None:
            self.write(content)
        return gateway

    def write(self, content):
        os.makedirs(os.path.dirname(self.file), exist_ok=True)
        with open(self.file, "w", encoding="utf-8") as f:
            f.write(content)

    def read(self):
        with open(self.file, encoding="utf-8") as f:
            return f.read()

    def listed(self, gateway):
        status, headers, body = gateway.request("GET", PATH)
        self.assertEqual(status, 200, body)
        self.assertEqual(headers["Content-Type"], "application/json")
        return json.loads(body)["projects"]

    def add(self, gateway, name, **kwargs):
        status, _, body = gateway.request("POST", PATH, body=json.dumps({"name": name}),
                                          headers={"Content-Type": "application/json"}, **kwargs)
        return status, json.loads(body)

    def error(self, result, status, code):
        self.assertEqual(result[0], status, result[2])
        self.assertEqual(json.loads(result[2]), {"error": code})


class RoutesOffTest(unittest.TestCase):
    def test_without_a_projects_file_the_routes_are_404(self):
        gateway = RunningGateway("http://127.0.0.1:%d" % free_port())
        self.addCleanup(gateway.close)
        for method, body in (("GET", None), ("POST", '{"name":"alpha"}')):
            status, _, answer = gateway.request(method, PATH, body=body)
            self.assertEqual((status, json.loads(answer)), (404, {"error": "not_found"}))


class ListTest(ProjectsCase):
    def test_a_missing_file_is_an_empty_list_and_is_not_created(self):
        gateway = self.start()
        self.assertEqual(self.listed(gateway), [])
        self.assertFalse(os.path.exists(self.file))

    def test_file_order_without_comments_blanks_and_repeats(self):
        gateway = self.start("# ours\nalpha\n\nBeta\n# beta is new\nALPHA\n  gamma  \n")
        self.assertEqual(self.listed(gateway), ["alpha", "Beta", "gamma"])

    def test_a_key_is_needed(self):
        gateway = self.start("alpha\n")
        self.error(gateway.request("GET", PATH, key=None), 401, "unauthorized")
        self.error(gateway.request("POST", PATH, key="nonsense", body='{"name":"beta"}'),
                   401, "unauthorized")
        self.assertEqual(self.read(), "alpha\n")

    def test_other_methods_are_405(self):
        gateway = self.start("alpha\n")
        result = gateway.request("DELETE", PATH)
        self.error(result, 405, "method_not_allowed")
        self.assertEqual(result[1]["Allow"], "GET, POST")
        self.error(gateway.request("GET", PATH + "/alpha"), 404, "not_found")

    def test_a_hand_edit_is_picked_up_without_a_restart(self):
        gateway = self.start("alpha\nbeta\n")
        self.assertEqual(self.listed(gateway), ["alpha", "beta"])
        self.write("alpha\ngamma\n")  # same size, so force another time too
        os.utime(self.file, ns=(1, 1))
        self.assertEqual(self.listed(gateway), ["alpha", "gamma"])
        self.write("# trimmed\ngamma\n")
        self.assertEqual(self.listed(gateway), ["gamma"])
        os.remove(self.file)
        self.assertEqual(self.listed(gateway), [])

    def test_an_editor_that_replaces_the_file_is_picked_up(self):
        gateway = self.start("alpha\n")
        self.assertEqual(self.listed(gateway), ["alpha"])
        before = os.stat(self.file)
        other = self.file + ".new"
        with open(other, "w") as f:
            f.write("gamma\n")
        os.utime(other, ns=(before.st_atime_ns, before.st_mtime_ns))  # same time and size
        os.replace(other, self.file)
        self.assertEqual(self.listed(gateway), ["gamma"])

    def test_the_file_is_not_read_again_while_it_is_unchanged(self):
        gateway = self.start("alpha\n")
        self.assertEqual(self.listed(gateway), ["alpha"])
        store = gateway.httpd.gateway.projects
        store._names = ["from memory"]
        self.assertEqual(self.listed(gateway), ["from memory"])

    def test_a_file_that_cannot_be_read_is_503(self):
        gateway = self.start()
        os.makedirs(self.file)  # a folder where the file should be
        result = gateway.request("GET", PATH)
        self.error(result, 503, "projects_unavailable")
        self.error(gateway.request("POST", PATH, body='{"name":"alpha"}'),
                   503, "projects_unavailable")

    def test_rate_limit_per_key(self):
        gateway = self.start("alpha\n", projects_burst=2, projects_per_minute=6)
        statuses = [gateway.request("GET", PATH)[0] for _ in range(3)]
        self.assertEqual(statuses, [200, 200, 429])


class AddTest(ProjectsCase):
    def test_the_first_add_creates_the_file_mode_600(self):
        gateway = self.start()
        self.assertEqual(self.add(gateway, "alpha"), (201, {"projects": ["alpha"]}))
        self.assertEqual(self.read(), "alpha\n")
        self.assertEqual(stat.S_IMODE(os.stat(self.file).st_mode), 0o600)
        self.assertEqual(self.listed(gateway), ["alpha"])

    def test_a_new_name_is_appended_and_the_rest_of_the_file_is_untouched(self):
        content = "# ours, trimmed by hand\nalpha\n\n  Beta  \n# end"
        gateway = self.start(content)
        self.assertEqual(self.add(gateway, "  gamma \u00a0 two  "),
                         (201, {"projects": ["alpha", "Beta", "gamma two"]}))
        self.assertEqual(self.read(), content + "\ngamma two\n")
        self.assertEqual(self.listed(gateway), ["alpha", "Beta", "gamma two"])

    def test_a_name_that_is_there_in_any_case_changes_nothing(self):
        gateway = self.start("alpha\nBeta\n")
        before = os.stat(self.file)
        self.assertEqual(self.add(gateway, " BETA "), (200, {"projects": ["alpha", "Beta"]}))
        after = os.stat(self.file)
        self.assertEqual(self.read(), "alpha\nBeta\n")
        self.assertEqual((before.st_mtime_ns, before.st_size), (after.st_mtime_ns, after.st_size))

    def test_an_add_after_a_hand_edit_sees_the_edit(self):
        gateway = self.start("alpha\n")
        self.assertEqual(self.listed(gateway), ["alpha"])
        self.write("beta\n")
        self.assertEqual(self.add(gateway, "alpha"), (201, {"projects": ["beta", "alpha"]}))

    def test_names_that_are_refused(self):
        gateway = self.start("alpha\n")
        for name in ("", "   ", "x" * 61, "be\nta", "be\x07ta", "#beta", " #beta", None, 5,
                     "be\u200bta", "\u202ebeta", "beta\u2069", "\ufeffbeta"):
            self.assertEqual(self.add(gateway, name), (400, {"error": "invalid_name"}), repr(name))
        self.error(gateway.request("POST", PATH, body='{"title":"beta"}'), 400, "invalid_name")
        self.assertEqual(self.read(), "alpha\n")

    def test_bodies_that_are_refused(self):
        gateway = self.start("alpha\n")
        self.error(gateway.request("POST", PATH, body="not json"), 400, "bad_request")
        self.error(gateway.request("POST", PATH, body=b"\xff\xfe"), 400, "bad_request")
        self.error(gateway.request("POST", PATH, body='["beta"]'), 400, "bad_request")
        big = json.dumps({"name": "beta", "pad": "x" * 1024})
        self.error(gateway.request("POST", PATH, body=big), 413, "too_large")
        result = gateway.request("POST", PATH, body=iter([b'{"name":"beta"}']),
                                 headers={"Transfer-Encoding": "chunked"})
        self.error(result, 411, "length_required")
        self.assertEqual(self.read(), "alpha\n")

    def test_the_cap(self):
        gateway = self.start("alpha\nbeta\n", projects_max=3)
        self.assertEqual(self.add(gateway, "gamma")[0], 201)
        self.assertEqual(self.add(gateway, "delta"), (409, {"error": "too_many_projects"}))
        self.assertEqual(self.add(gateway, "GAMMA")[0], 200)  # one that is there still answers
        self.assertEqual(self.read(), "alpha\nbeta\ngamma\n")

    def test_the_cap_counts_names_and_not_bytes(self):
        # Many bytes of comments and few names: not full.
        gateway = self.start("# " + "x" * 200 + "\n" + "alpha\n" * 3 + "\n" * 2000, projects_max=3)
        self.assertEqual(self.add(gateway, "beta")[0], 201)
        self.assertEqual(self.add(gateway, "gamma")[0], 201)
        self.assertEqual(self.add(gateway, "delta"), (409, {"error": "too_many_projects"}))

    def test_a_file_over_the_read_cap_is_503_on_add_and_whole_lines_on_list(self):
        gateway = self.start()
        count = projects.MAX_FILE // 14 + 10
        content = "".join("project %05d\n" % n for n in range(count))
        self.write(content)
        listed = self.listed(gateway)
        self.assertEqual(len(listed), projects.MAX_FILE // 14)
        self.assertTrue(all(len(name) == 13 for name in listed))  # no cut name
        result = gateway.request("POST", PATH, body='{"name":"beta"}')
        self.error(result, 503, "projects_unavailable")
        self.assertEqual(result[1]["Retry-After"], "30")
        self.assertEqual((gateway.logs[-1]["route"], gateway.logs[-1]["why"]),
                         ("projects_add", "TooBig"))
        self.assertEqual(self.read(), content)
        # A name in the part that is read is still answered.
        self.assertEqual(self.add(gateway, "PROJECT 00003")[0], 200)

    def test_concurrent_adds_lose_nothing_and_repeat_nothing(self):
        gateway = self.start("# ours\nalpha\n", projects_burst=1000, max_connections=128)
        names = ["project %d" % (n % 20) for n in range(60)]  # each name three times
        statuses = []

        def add(name):
            statuses.append(self.add(gateway, name)[0])

        threads = [threading.Thread(target=add, args=(name,)) for name in names]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(sorted(statuses), [200] * 40 + [201] * 20)
        lines = self.read().splitlines()
        self.assertEqual(lines[:2], ["# ours", "alpha"])
        self.assertEqual(sorted(lines[2:]), sorted(set(names)))
        self.assertEqual(sorted(self.listed(gateway)), sorted(["alpha"] + list(set(names))))


class PrivacyTest(ProjectsCase):
    def test_the_log_has_route_names_and_never_a_project_name(self):
        gateway = self.start("Alpha Client\n")
        self.listed(gateway)
        self.add(gateway, "Beta Client")
        self.add(gateway, "beta client")
        self.add(gateway, "#refused name")
        logged = json.dumps(gateway.logs)
        for word in ("Alpha", "Beta", "beta client", "refused", "projects.txt", "lists"):
            self.assertNotIn(word, logged)
        self.assertEqual([(line["route"], line["status"]) for line in gateway.logs],
                         [("projects_list", 200), ("projects_add", 201), ("projects_add", 200),
                          ("projects_add", 400)])
        allowed = {"ts", "status", "ms", "key", "route", "bytes", "audio_s", "why"}
        for line in gateway.logs:
            self.assertLessEqual(set(line), allowed, line)

    def test_a_file_problem_logs_its_kind_and_not_the_path(self):
        gateway = self.start()
        os.makedirs(self.file)
        gateway.request("GET", PATH)
        self.assertEqual(gateway.logs[-1]["why"], "IsADirectoryError")
        self.assertNotIn("projects.txt", json.dumps(gateway.logs))


if __name__ == "__main__":
    unittest.main()
