"""Measure mixed tones and isolated speech from the real Illume CLI. FFmpeg is test-only."""
from array import array
import json
from math import cos, sin, hypot, log10, pi
from pathlib import Path
import subprocess
import sys
import tempfile


def fixture(path, signal):
    subprocess.run([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=black:s=320x180:r=30:d=5",
        "-f", "lavfi", "-i", f"aevalsrc={signal}:s=48000:d=5",
        "-c:v", "libx264", "-ac", "2", "-c:a", "aac", "-b:a", "192k", path
    ], check=True)


def amplitude(samples, frequency, center):
    middle = round(center*48000)
    section = samples[middle-1200:middle+1200]
    step = frequency*2*pi/48000
    a = sum(x*cos(i*step) for i,x in enumerate(section))
    b = sum(x*sin(i*step) for i,x in enumerate(section))
    return 2*hypot(a,b)/len(section)


def verify(binary, folder):
    fixture(folder/"main.mov", r"0.3*sin(2*PI*440*t)*between(t\,1\,2)")
    metadata = json.loads(subprocess.check_output([binary, "probe", folder/"main.mov"]))
    assert metadata == {"width": 320, "height": 180, "seconds": 5, "audio": True}, metadata
    fixture(folder/"inset.mov", "0.3*sin(2*PI*880*t)")
    (folder/"styles.json").write_text('{"pip":{"kind":"video","width":0.4}}')
    layer = {"style": "pip", "file": "inset.mov", "start": 0.25, "end": 4.75,
             "sourceStart": 0.1, "audio": {
                 "volume": 0.5, "fadeIn": 0.4, "fadeOut": 0.4,
                 "keyframes": [{"time": 2.5, "volume": 0.5}, {"time": 3.5, "volume": 0.25}],
                 "ducking": {"thresholdDB": -35, "floor": 0.2, "attack": 0.08,
                             "hold": 0.2, "release": 0.2}}}
    recipe = {"mode": "sdr", "clips": [{"file": "main.mov"}], "audio": {"volume": 0.8},
              "styles": "styles.json", "layers": [layer]}
    path = folder/"recipe.json"
    path.write_text(json.dumps(recipe))
    output = folder/"mix.mov"
    subprocess.run([binary, path, output], check=True)
    data = subprocess.check_output(["ffmpeg", "-v", "error", "-i", output, "-vn",
                                    "-ac", "1", "-ar", "48000", "-f", "f32le", "-"])
    samples = array("f", data)
    reference = amplitude(samples, 880, 0.75)
    if reference < 0.05:
        raise ValueError("Missing second track")
    for t, expected in [(0.1,0), (0.45,0.5), (1.5,0.2), (2.1,0.2), (2.6,1),
                        (3.25,0.75), (4.0,0.5), (4.55,0.25), (4.9,0)]:
        measured = amplitude(samples, 880, t)/reference
        print(f"{t:.2f} s expected {expected:.2f} measured {measured:.3f}")
        if abs(measured-expected) > 0.06:
            raise ValueError("Unexpected inset level")
    if abs(amplitude(samples, 440, 1.5)/reference - 1.6) > 0.1:
        raise ValueError("Unexpected main level")


def decode(path, *filters):
    return array("f", subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", path, "-vn", *filters, "-ar", "48000", "-f", "f32le", "-"]))


def level(samples, start, end):
    section = samples[round(start*48000):round(end*48000)]
    return 10*log10(sum(x*x for x in section)/len(section) + 1e-12)


def verify_isolation(binary, folder):
    """Speech over noise in a movie whose sound starts late and ends before the picture."""
    subprocess.run(["say", "-o", folder/"speech.aiff", "Please listen carefully to every word in this recording."], check=True)
    subprocess.run([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=black:s=320x180:r=30:d=8",
        "-itsoffset", "0.5", "-i", folder/"speech.aiff",
        "-itsoffset", "0.5", "-f", "lavfi", "-i", "anoisesrc=color=pink:r=48000:a=0.1:seed=3:d=6.5",
        "-filter_complex", "[1]aresample=48000,adelay=1000,apad=whole_dur=6.5[v];[v][2]amix=inputs=2:normalize=0,aformat=channel_layouts=stereo[a]",
        "-map", "0:v", "-map", "[a]", "-c:v", "libx264", "-c:a", "aac", "-b:a", "192k", folder/"noisy.mov"
    ], check=True)
    results = {}
    for strength in [0, 100]:
        path = folder/f"isolated-{strength}.wav"
        subprocess.run([binary, "isolate", folder/"noisy.mov", path, str(strength)], check=True)
        results[strength] = decode(path, "-af", "pan=mono|c0=c0")
        if abs(len(results[strength])/48000 - 8) > 0.001:
            raise ValueError("Isolated voice must cover the whole movie")
    before, after = results[0], results[100]
    # Strength 0 returns the input, so any difference in position is a sync error.
    source = decode(folder/"noisy.mov", "-af", "aresample=async=1:first_pts=0,pan=mono|c0=0.5*c0+0.5*c1")
    middle = source[96000:120000]
    def similarity(offset):
        return sum(x*y for x, y in zip(middle[::4], before[96000+offset:120000+offset:4]))
    lag = max(range(-240, 241), key=similarity)
    noise = level(after, 0.7, 1.3) - level(before, 0.7, 1.3)
    voice = level(after, 1.8, 3.8) - level(before, 1.8, 3.8)
    print(f"Isolation lag {lag} samples, noise {noise:.1f} dB, voice {voice:.1f} dB")
    if abs(lag) > 48 or noise > -20 or abs(voice) > 2:
        raise ValueError("Unexpected voice isolation")
    (folder/"clean.json").write_text(json.dumps({"mode": "sdr", "layout": "landscape", "clips": [
        {"file": "noisy.mov", "soundtrack": "isolated-100.wav"}]}))
    subprocess.run([binary, folder/"clean.json", folder/"clean.mov"], check=True)
    exported = decode(folder/"clean.mov", "-af", "pan=mono|c0=c0")
    if abs(level(exported, 1.8, 3.8) - level(after, 1.8, 3.8)) > 1 or level(exported, 0.7, 1.3) > level(before, 0.7, 1.3) - 20:
        raise ValueError("Export did not use the isolated voice")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        verify(Path(sys.argv[1]).resolve(), Path(folder))
        verify_isolation(Path(sys.argv[1]).resolve(), Path(folder))
