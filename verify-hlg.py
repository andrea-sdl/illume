"""Regression check for a 30 fps HLG clip (at least 15 s)."""
import json
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile


def luma(video, seconds):
    frame = subprocess.check_output([
        "ffmpeg", "-v", "error", "-ss", str(seconds), "-i", video,
        "-frames:v", "1", "-vf", "scale=160:90,format=gray", "-f", "rawvideo", "-"
    ])
    if len(frame) != 160 * 90:
        raise ValueError(f"Missing frame at {seconds} in {video}")
    return frame


def verify(source, folder, mode):
    recipe = folder / "join.json"
    recipe.write_text(json.dumps({
        "mode": mode,
        "clips": [{"file": "input.mov", "end": 5},
                  {"file": "input.mov", "start": 10, "end": 15}]
    }))
    result = folder / f"{mode}.mov"
    subprocess.run([".build/release/illume", recipe, result], check=True)
    metadata = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
        "stream=nb_frames,pix_fmt,color_transfer", "-of", "json", result
    ])
    stream = json.loads(metadata)["streams"][0]
    if (stream["nb_frames"], stream["pix_fmt"], stream["color_transfer"]) != (
        "300", "yuv420p10le", "arib-std-b67"
    ):
        raise ValueError(stream)
    # A seek between camera frames returns the next frame. Select the
    # presentation timestamp of the frame on screen at the requested time.
    packets = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-read_intervals", "%+16",
        "-show_entries", "packet=pts_time", "-of", "json", source
    ])
    timestamps = [float(p["pts_time"]) for p in json.loads(packets)["packets"]]
    for time in (1, 4.9, 5.1, 8):
        source_time = time if time < 5 else time + 5
        timestamp = max(t for t in timestamps if t <= source_time)
        original = luma(source, timestamp)
        rendered = luma(result, time)
        error = statistics.mean(abs(a - b) for a, b in zip(original, rendered))
        print(f"{time}s mean absolute luma error {error:.2f}/255")
        # Allow small HEVC differences. A clipped or misordered frame fails.
        if error > 5:
            raise ValueError(f"Check exposure and cut timing at {time}s")


def verify_sdr(folder, layout, width, height):
    project = {
        "mode": "sdr", "layout": layout, "fps": 30,
        "clips": [{"file": "input.mov", "end": 2}]
    }
    if layout == "reel":
        (folder / "focus.json").write_text("[0.25, 0.30, 0.35]")
        project["focus"] = "focus.json"
    recipe = folder / f"{layout}.json"
    recipe.write_text(json.dumps(project))
    result = folder / f"{layout}.mov"
    subprocess.run([".build/release/illume", recipe, result], check=True)
    metadata = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
        "stream=width,height,color_primaries,color_transfer,color_space,nb_frames",
        "-of", "json", result
    ])
    stream = json.loads(metadata)["streams"][0]
    if (stream["width"], stream["height"], stream["nb_frames"]) != (width, height, "60"):
        raise ValueError(stream)
    for field in ("color_primaries", "color_transfer", "color_space"):
        if stream[field] != "bt709":
            raise ValueError(stream)
    print(layout, stream)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        source = Path(sys.argv[1]).resolve(strict=True)
        folder = Path(directory)
        (folder / "input.mov").symlink_to(source)
        for mode in ("copy", "hlg"):
            verify(source, folder, mode)
        verify_sdr(folder, "landscape", 1920, 1080)
        verify_sdr(folder, "reel", 1080, 1920)
