"""Local hardware regression. Give a 16:9 SDR intro, PQ movie and PQ signal LUT."""
from array import array
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def capture(*args):
    return subprocess.check_output(args)


def check(video, transfer):
    streams = json.loads(capture("ffprobe", "-v", "error", "-show_streams", "-of", "json", video))["streams"]
    stream = next(s for s in streams if s["codec_type"] == "video")
    assert stream["profile"] == "Main 10" and stream["pix_fmt"] == "yuv420p10le"
    assert stream["color_space"] == "bt2020nc" and stream["color_primaries"] == "bt2020"
    assert stream["color_transfer"] == transfer
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", video, "-f", "null", "-"], check=True)


def frame(path, filters):
    raw = capture("ffmpeg", "-v", "error", "-ss", "1", "-i", path, "-vf", filters,
                  "-frames:v", "1", "-pix_fmt", "yuv420p10le", "-f", "rawvideo", "-")
    pixels = array("H", raw)
    assert len(pixels) == 1920*1080*3//2
    return pixels[:1920*1080]


binary = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    for name, file in zip(("intro.mp4", "source.mp4", "signal.cube"), sys.argv[2:], strict=True):
        (root/name).symlink_to(Path(file).resolve(strict=True))
    recipe = root / "recipe.json"
    recipe.write_text(json.dumps(dict(mode="pq", convertSDR=True, fps=30, clips=[dict(file="intro.mp4", end=2)])))
    subprocess.run([binary, recipe, root/"intro.mov"], check=True)
    check(root/"intro.mov", "smpte2084")
    recipe.write_text(json.dumps(dict(mode="sdr2020", pqLUT="signal.cube", layout="landscape", fps=30,
                                      clips=[dict(file="source.mp4", end=2)])))
    for suffix in ("mp4", "mov"):
        result = root / ("wide."+suffix)
        subprocess.run([binary, recipe, result], check=True)
        check(result, "bt2020-10")
    reference = frame(root/"source.mp4", "scale=1920:1080:in_color_matrix=bt2020:out_range=pc,"
                      "format=gbrp16le,lut3d=signal.cube:interp=tetrahedral,scale=out_color_matrix=bt2020:out_range=tv"
                      .replace("signal.cube", str(root/"signal.cube")))
    actual = frame(root/"wide.mp4", "null")
    error = sum(abs(a-b) for a,b in zip(reference, actual)) / len(actual)
    print(f"Mean absolute luma error {error:.2f} codes out of 1023")
    assert error < 12
