"""Check displacement sign, units and stationary footage on a supported Mac."""
import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile


def fixture(folder, width, height, jump=10):
    # The patch moves four pixels right and two up.
    rng = random.Random(1)
    rows = []
    for _ in range(height + 8):
        # A two-pixel repeating texture aliases the baseline's sampling grid.
        rows.append(bytes(rng.randrange(24, 226) for _ in range(width + 8)))
    before = b"".join(row[4:4+width] for row in rows[:height])
    after = b"".join(row[:width] for row in rows[2:2+height])
    video = folder / f"{width}-{jump}.mov"
    subprocess.run([
        "ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "gray",
        "-s", f"{width}x{height}", "-framerate", "30", "-i", "-",
        "-pix_fmt", "yuv420p", "-c:v", "libx264", "-qp", "0", str(video)
    ], input=before*jump + after*(20-jump), check=True)
    return video


def verify(binary, video, mode, jump=10):
    result = subprocess.run([binary, str(video), "--estimator", mode],
                            capture_output=True, check=True)
    frames = json.loads(result.stdout)["frames"]
    if mode == "hybrid" and b"Optical flow pairs: 1 of 19" not in result.stderr:
        raise ValueError(f"Expected flow only on the jump, got {result.stderr!r}")
    if mode == "smooth" and b"Optical flow pairs" in result.stderr:
        raise ValueError("Swift smoothing submitted an optical flow request")
    if len(frames) != 20:
        raise ValueError(f"{mode} returned {len(frames)} frames")
    # Half-strength stabilization applies the inverse shift, minus a small
    # change in the Gaussian-smoothed path between adjacent frames.
    dx = frames[jump]["x"] - frames[jump-1]["x"]
    dy = frames[jump]["y"] - frames[jump-1]["y"]
    gain = 1
    if mode in ("hybrid", "smooth"):
        # A three-frame filter spreads the step across its two neighbors.
        gain = 1.35 * (0.85 if jump == 19 else 0.70)
    if abs(dx+2*gain) > 0.4 or abs(dy-gain) > 0.4:
        raise ValueError(f"{mode} wrong correction {dx}, {dy}")
    for i in range(1, len(frames)):
        if i == jump:
            continue
        if mode in ("hybrid", "smooth") and abs(i-jump) == 1:
            neighbor = frames[i]["x"] - frames[i-1]["x"]
            if not -0.55 < neighbor < -0.25:
                raise ValueError(f"Wrong smoothing at frame {i}")
            continue
        if any(abs(frames[i][k]-frames[i-1][k]) > 0.15 for k in ("x", "y")):
            raise ValueError(f"{mode} unstable at stationary frame {i}")
    print(video.name, mode, f"correction {dx:.3f}, {dy:.3f} px")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as root:
        for dimensions in [(480, 270), (270, 480)]:
            source = fixture(Path(root), *dimensions)
            for estimator in ("baseline", "motion", "flow", "hybrid", "smooth"):
                verify(sys.argv[1], source, estimator)
            # A request on the final pair must be drained before writing JSON.
            last = fixture(Path(root), *dimensions, jump=19)
            verify(sys.argv[1], last, "hybrid", jump=19)
