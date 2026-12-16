import unittest

from muesli_gateway import upstream
from tests.helpers import FIXTURE, FakeUpstream, free_port, make_wav


class ParseTest(unittest.TestCase):
    def test_maps_a_recorded_parakeet_reply_to_text_and_sentences(self):
        with open(FIXTURE) as f:
            text, sentences = upstream.parse(f.read())
        self.assertEqual(text, "Hello from the Musley Gateway Test, this is the second "
                               "sentence, spoken on Claudia.")
        self.assertEqual(sentences, [{"text": text, "start": 0.0, "end": 5.2}])
        self.assertEqual(set(sentences[0]), {"text", "start", "end"})  # no tokens

    def test_several_sentences_and_whisper_segments(self):
        text, sentences = upstream.parse(
            '{"text": " One. Two.", "segments": [{"text": " One.", "start": 0.4801, "end": 1},'
            ' {"text": " Two.", "start": 1.2, "end": 2.90999}]}\n')
        self.assertEqual(text, "One. Two.")
        self.assertEqual(sentences, [{"text": "One.", "start": 0.48, "end": 1.0},
                                     {"text": "Two.", "start": 1.2, "end": 2.91}])

    def test_streamed_lines_are_joined(self):
        text, sentences = upstream.parse('{"text": "One.", "start": 0, "end": 1}\n'
                                         '{"text": " Two.", "start": 1, "end": 2}\n')
        self.assertEqual(text, "One. Two.")
        self.assertEqual([s["text"] for s in sentences], ["One.", "Two."])

    def test_a_wrongly_typed_sentence_field_is_an_error_even_when_false(self):
        for field in ("sentences", "segments"):
            for value in ("false", "0", '""', "{}", '"x"'):
                reply = '{"text": "a", "%s": %s}\n' % (field, value)
                with self.assertRaises(upstream.UpstreamError, msg=reply):
                    upstream.parse(reply)
        # absent (or null) is fine: silence, or a streamed piece with its own times
        self.assertEqual(upstream.parse('{"text": ""}\n'), ("", []))
        self.assertEqual(upstream.parse('{"text": "", "sentences": []}\n'), ("", []))
        self.assertEqual(upstream.parse('{"text": "", "sentences": null}\n'), ("", []))

    def test_silence_is_empty_text_and_no_sentences(self):
        self.assertEqual(upstream.parse('{"text": "", "sentences": []}'), ("", []))
        self.assertEqual(upstream.parse('{"text": " ", "sentences": [{"text": " ", "start": 0, "end": 1}]}'),
                         ("", []))

    def test_error_lines_and_bad_replies_are_upstream_errors(self):
        for reply in ('{"error": {"message": "boom"}}', "", "\n\n", "<html>", '{"no": "text"}',
                      '[1, 2]', '{"text": "x", "sentences": [{"text": "x"}]}', '"text"',
                      '{"text": "x", "sentences": [{"text": "x", "start": "a", "end": 1}]}',
                      # review S2: null and odd field types
                      '{"text": null}', '{"text": 5, "sentences": []}', '{"text": ["a"]}',
                      '{"text": "x", "sentences": [{"text": null, "start": 0, "end": 1}]}',
                      '{"text": "x", "sentences": [{"text": 7, "start": 0, "end": 1}]}',
                      '{"text": "x", "sentences": [null]}', '{"text": "x", "sentences": "abc"}',
                      '{"text": "x", "sentences": [{"text": "x", "start": null, "end": 1}]}',
                      '{"text": "x", "sentences": [{"text": "x", "start": true, "end": 1}]}',
                      '{"text": "x", "sentences": [{"text": "x", "start": 0, "end": NaN}]}',
                      'null', '5'):
            with self.assertRaises(upstream.UpstreamError, msg=reply):
                upstream.parse(reply)


class UpstreamTest(unittest.TestCase):
    def fake(self, mode):
        fake = FakeUpstream(mode)
        self.addCleanup(fake.close)
        return fake

    def test_only_a_loopback_http_address_is_accepted(self):
        for url in ("https://127.0.0.1:1", "http://stt.example:8000", "http://10.0.0.1:1", "file:///x"):
            with self.assertRaises(ValueError):
                upstream.Upstream(url, "m", 1)

    def test_sends_the_wav_model_and_language_as_a_form(self):
        fake = self.fake("ok")
        wav = make_wav(0.1)
        text, _ = upstream.Upstream(fake.url, "org/model-x", 5).transcribe(wav, "it")
        self.assertTrue(text.startswith("Hello"))
        method, path, body = fake.requests[0]
        self.assertEqual((method, path), ("POST", "/v1/audio/transcriptions"))
        self.assertIn(wav, body)
        self.assertIn(b'name="model"\r\n\r\norg/model-x\r\n', body)
        self.assertIn(b'name="language"\r\n\r\nit\r\n', body)

    def test_no_language_field_when_none_is_given(self):
        fake = self.fake("ok")
        upstream.Upstream(fake.url, "m", 5).transcribe(make_wav(0.1))
        self.assertNotIn(b"language", fake.requests[0][2])

    def test_nothing_listening_is_unavailable(self):
        up = upstream.Upstream("http://127.0.0.1:%d" % free_port(), "m", 5)
        with self.assertRaises(upstream.Unavailable):
            up.transcribe(make_wav(0.1))
        self.assertFalse(up.healthy())

    def test_a_dropped_connection_is_unavailable(self):
        up = upstream.Upstream(self.fake("drop").url, "m", 5)
        with self.assertRaises(upstream.Unavailable):
            up.transcribe(make_wav(0.1))
        self.assertFalse(up.healthy())

    def test_error_status_error_line_garbage_and_timeout_are_upstream_errors(self):
        for mode in ("http500", "error_line", "garbage", "hang"):
            up = upstream.Upstream(self.fake(mode).url, "m", 0.3)
            with self.assertRaises(upstream.UpstreamError, msg=mode):
                up.transcribe(make_wav(0.1))

    def test_healthy_when_the_model_list_answers(self):
        self.assertTrue(upstream.Upstream(self.fake("ok").url, "m", 5).healthy())


if __name__ == "__main__":
    unittest.main()
