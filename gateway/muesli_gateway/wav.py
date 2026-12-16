"""The one audio format the gateway takes: 16 kHz mono 16-bit PCM WAV.

The upload is parsed here and only its samples go on: what the transcription server receives is
a WAV the gateway wrote itself, never the uploaded bytes.
"""

import io
import struct
import wave

RATE = 16000
WIDTH = 2  # bytes per sample


class BadAudio(Exception):
    pass


def read_samples(body):
    """Return the PCM samples of a 16 kHz mono 16-bit WAV, or raise BadAudio.

    Strict: the data chunk must hold exactly the bytes its header declares, in
    whole samples. A cut-off file or a header that was never filled in is
    refused, not repaired (the only client is the muesli app).
    """
    try:
        with wave.open(io.BytesIO(body), "rb") as source:
            if (source.getnchannels(), source.getsampwidth(), source.getframerate(),
                    source.getcomptype()) != (1, WIDTH, RATE, "NONE"):
                raise BadAudio("not 16 kHz mono 16-bit PCM")
            samples = source.readframes(source.getnframes())
    except (wave.Error, EOFError, ValueError, OverflowError, MemoryError) as e:
        raise BadAudio("not a WAV file: %s" % type(e).__name__)
    declared = _data_size(body)
    if declared is None or declared % WIDTH or len(samples) != declared:
        raise BadAudio("the data chunk is not as long as its header says")
    return samples


def _data_size(body):
    """The declared size of the first data chunk, or None."""
    at = 12
    while at + 8 <= len(body):
        size = struct.unpack_from("<I", body, at + 4)[0]
        if body[at:at + 4] == b"data":
            return size
        at += 8 + size + (size & 1)
    return None


def seconds(samples):
    return len(samples) / (RATE * WIDTH)


def encode(samples):
    out = io.BytesIO()
    with wave.open(out, "wb") as target:
        target.setnchannels(1)
        target.setsampwidth(WIDTH)
        target.setframerate(RATE)
        target.writeframes(samples)
    return out.getvalue()


def pieces(samples, piece_seconds):
    """Yield (offset in seconds, WAV bytes) for pieces of at most piece_seconds."""
    step = int(piece_seconds * RATE) * WIDTH
    for start in range(0, len(samples), step):
        yield start / (RATE * WIDTH), encode(samples[start:start + step])
