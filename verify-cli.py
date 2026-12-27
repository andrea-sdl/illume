"""Portable macOS smoke check. No video, GPU, network or third-party packages."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import wave

binary = Path(sys.argv[1]).resolve(strict=True)
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    source = root / "two voices.wav"
    with wave.open(str(source), "wb") as file:
        file.setparams((2, 2, 48000, 0, "NONE", ""))
        file.writeframes(struct.pack("<hh", 12000, -4000) * 48000)
    probe = subprocess.run([binary, "probe", source], capture_output=True, text=True)
    assert probe.returncode == 1 and "No video track" in probe.stderr
    centered = root / "centered.wav"
    subprocess.run([binary, "voices", source, centered], check=True)
    with wave.open(str(centered), "rb") as file:
        assert file.getnchannels() == 2 and file.getnframes() == 48000
        assert file.getsampwidth() == 3
        data = file.readframes(1)
        assert data[:3] == data[3:] and abs(int.from_bytes(data[:3], "little", signed=True) - 4000*256) <= 1
    recipe = root / "cut.json"
    recipe.write_text(json.dumps({"mode": "audio", "clips": [{"file": centered.name, "end": 0.5}]}))
    output = root / "result.m4a"
    subprocess.run([binary, recipe, output], check=True)
    before = output.read_bytes()
    assert len(before) > 100
    assert subprocess.run([binary, recipe, output], capture_output=True).returncode != 0
    assert before == output.read_bytes()
    print("Centered stereo WAV, cut audio and overwrite guard passed")
