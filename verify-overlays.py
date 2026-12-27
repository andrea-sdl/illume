"""Exercise the actual CLI with two simultaneous videos and unequal frame rates."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def fixture(file, colors, fps):
    args = ["ffmpeg", "-v", "error"]
    for color in colors:
        args += ["-f", "lavfi", "-i", f"color={color}:s=320x180:r={fps}:d=1"]
    args += ["-filter_complex", f"concat=n={len(colors)}:v=1:a=0", "-c:v", "libx264", str(file)]
    subprocess.run(args, check=True)


def check(binary, root):
    fixture(root / "base.mov", ["black"] * 3, 30)
    metadata = json.loads(subprocess.check_output([binary, "probe", root / "base.mov"]))
    assert metadata == {"width": 320, "height": 180, "seconds": 3, "audio": False}, metadata
    fixture(root / "source.mov", ["red", "lime", "blue"], 24)
    styles = {
        "moving": {"kind": "video", "x": 0, "y": 0, "width": 0.25, "height": 0.25},
        "front": {"kind": "video", "x": 0.375, "y": 0.375, "width": 0.25, "height": 0.25}
    }
    (root / "styles.json").write_text(json.dumps(styles))
    moving = {
        "style": "moving", "file": "source.mov", "sourceStart": 1,
        "start": 0.5, "end": 2.5,
        "keyframes": [{"time": 0}, {"time": 1, "x": 0.375, "y": 0.375, "scale": 2}]
    }
    front = {"style": "front", "file": "source.mov", "start": 1.8, "end": 2.2}
    recipe = {"mode": "sdr", "fps": 30, "clips": [{"file": "base.mov"}],
              "styles": "styles.json", "layers": [moving, front]}
    path = root / "test.json"
    output = root / "result.mov"
    path.write_text(json.dumps(recipe))
    subprocess.run([binary, path, output], check=True)
    pixels = subprocess.check_output([
        "ffmpeg", "-v", "error", "-i", output, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"
    ])

    def expect(frame, x, y, color):
        index = 3 * (frame * 320 * 180 + (179-y) * 320 + x)
        actual = pixels[index:index+3]
        if len(actual) != 3 or any(abs(a-b) > 40 for a,b in zip(actual, color)):
            raise ValueError(f"Frame {frame}, ({x},{y}) expected {color}, got {tuple(actual)}")

    black, red, green, blue = (0,0,0), (255,0,0), (0,255,0), (0,0,255)
    expect(14, 40, 22, black)
    expect(15, 40, 22, green)
    expect(30, 100, 56, green)
    expect(49, 40, 22, black)
    expect(49, 160, 90, blue)
    expect(60, 160, 90, red)
    expect(60, 100, 90, blue)
    expect(66, 160, 90, blue)
    expect(75, 160, 90, black)
    print("Verified source offset, timing, slide, zoom, overlap order and 24 to 30 fps.")
    for key, value in [("sourceStart", 2), ("file", "missing.mov")]:
        broken = dict(recipe, layers=[dict(moving, **{key: value})])
        path.write_text(json.dumps(broken))
        target = root / "invalid.mov"
        result = subprocess.run([binary, path, target], capture_output=True)
        if result.returncode != 1 or target.exists():
            raise ValueError("Invalid input accepted or left output behind")
        print(result.stderr.decode().strip())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        check(Path(sys.argv[1]).resolve(), Path(folder))
