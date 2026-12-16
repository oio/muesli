import io
import struct
import unittest
import wave

from muesli_gateway import wav
from tests.helpers import make_wav


class WavTest(unittest.TestCase):
    def test_reads_the_samples_of_a_good_file(self):
        samples = wav.read_samples(make_wav(1.5))
        self.assertEqual(len(samples), 48000)
        self.assertEqual(wav.seconds(samples), 1.5)

    def test_refuses_other_formats(self):
        for body in (make_wav(rate=44100), make_wav(rate=8000), make_wav(channels=2),
                     make_wav(width=1), make_wav(width=3)):
            with self.assertRaises(wav.BadAudio):
                wav.read_samples(body)

    def test_refuses_what_is_not_wav(self):
        good = make_wav(1)
        for body in (b"", b"RIFF", b"hello world, this is not audio at all", good[:20],
                     b"RIFX" + good[4:], b"ID3" + b"\x00" * 200, good[:12]):
            with self.assertRaises(wav.BadAudio):
                wav.read_samples(body)

    def test_refuses_a_compressed_wav(self):
        body = bytearray(make_wav(1))
        struct.pack_into("<H", body, 20, 6)  # format tag: A-law instead of PCM
        with self.assertRaises(wav.BadAudio):
            wav.read_samples(bytes(body))

    def test_an_empty_file_has_no_samples(self):
        self.assertEqual(wav.read_samples(make_wav(0)), b"")

    def test_a_header_that_claims_more_than_is_there_is_refused(self):
        # Strict (review S3): the only client is the muesli app, which writes whole files.
        body = bytearray(make_wav(1))
        struct.pack_into("<I", body, 40, 0xFFFFFFF0)  # data chunk size
        with self.assertRaises(wav.BadAudio):
            wav.read_samples(bytes(body))

    def test_a_cut_off_file_is_refused(self):
        with self.assertRaises(wav.BadAudio):
            wav.read_samples(make_wav(1)[:-100])

    def test_half_a_sample_at_the_end_is_refused(self):
        body = bytearray(make_wav(1)) + b"\x00"
        struct.pack_into("<I", body, 40, 32001)
        struct.pack_into("<I", body, 4, len(body) - 8)
        with self.assertRaises(wav.BadAudio):
            wav.read_samples(bytes(body))

    def test_encode_writes_a_plain_wav_without_the_upload_s_other_chunks(self):
        original = make_wav(1)
        extra = b"LIST" + struct.pack("<I", 8) + b"INFOsecr"
        body = original[:12] + extra + original[12:]
        body = body[:4] + struct.pack("<I", len(body) - 8) + body[8:]
        out = wav.encode(wav.read_samples(body))
        self.assertNotIn(b"secr", out)
        self.assertEqual(out, original)

    def test_pieces_cut_at_the_given_length_with_offsets(self):
        samples = wav.read_samples(make_wav(2.5))
        got = list(wav.pieces(samples, 1.0))
        self.assertEqual([offset for offset, _ in got], [0.0, 1.0, 2.0])
        lengths = []
        for _, piece in got:
            with wave.open(io.BytesIO(piece)) as w:
                self.assertEqual((w.getnchannels(), w.getsampwidth(), w.getframerate()), (1, 2, 16000))
                lengths.append(w.getnframes())
        self.assertEqual(lengths, [16000, 16000, 8000])
        self.assertEqual(list(wav.pieces(b"", 1.0)), [])


if __name__ == "__main__":
    unittest.main()
