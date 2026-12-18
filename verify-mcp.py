"""Run against the built CLI. Pass a movie to exercise the native player and media tools."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid

binary = Path(sys.argv[1]).resolve()
sandbox = tempfile.TemporaryDirectory()
allowed = Path(sandbox.name).resolve()
command = [binary, "mcp", "--root", allowed]
if len(sys.argv) > 2:
    command.extend(["--root", Path(sys.argv[2]).resolve().parent])
server = subprocess.Popen(command, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def send(message):
    server.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    server.stdin.flush()


def rpc(method, **params):
    request = str(uuid.uuid4())
    send({"method": method, "id": request, "params": params})
    reply = json.loads(server.stdout.readline())
    assert reply["id"] == request, reply
    return reply


def tool(name, fail=False, **arguments):
    result = rpc("tools/call", name=name, arguments=arguments)["result"]
    assert result.get("isError", False) == fail, result
    return result["content"][0]["text"]


def integration(movie):
    with tempfile.TemporaryDirectory(dir=allowed) as folder:
        root = Path(folder)
        source = root / "input.mov"
        source.symlink_to(movie)
        recipe = root / "audio.json"
        recipe.write_text(json.dumps({"mode": "audio", "clips": [
            {"file": source.name, "start": 0, "end": 1}]}))
        output = root / "clip.m4a"
        tool("render", recipe=str(recipe), output=str(output))
        assert output.stat().st_size > 0
        tool("render", fail=True, recipe=str(recipe), output=str(output))
        centered = root / "centered.wav"
        tool("voices", movie=str(source), output=str(centered))
        assert centered.stat().st_size > 44
        tool("voices", fail=True, movie=str(source), output=str(centered))
        plan = root / "plan.json"
        tool("pauses", movie=str(source), output=str(plan))
        assert "clips" in json.loads(plan.read_text())
        assert json.loads(tool("notes", movie=str(source)))["notes"] == []
        notes = source.with_suffix(".mov.notes.json")
        notes.write_text(json.dumps({"movie": source.name, "original": source.name, "units": "seconds",
                                     "notes": [{"id": str(uuid.uuid4()), "time": 1, "sourceTime": 2, "text": "Test"}]}))
        assert json.loads(tool("notes", movie=str(source)))["notes"][0]["sourceTime"] == 2
    tool("review", movie=str(movie), seconds=1)
    time.sleep(1)
    state = json.loads(subprocess.check_output([binary, "status"]))
    assert state["movie"] == str(movie) and abs(state["seconds"] - 1) < 0.1, state
    tool("play")
    time.sleep(1)
    state = json.loads(tool("pause"))
    assert not state["playing"] and state["seconds"] > 1, state
    tool("seek", seconds=2)
    time.sleep(0.5)
    assert abs(json.loads(tool("status"))["seconds"] - 2) < 0.1
    tool("seek", fail=True, seconds=999999)
    print("Media and playback passed")


try:
    assert "2026-07-28" in rpc("server/discover", _meta={
        "io.modelcontextprotocol/protocolVersion": "2026-07-28"})["result"]["supportedVersions"]
    assert rpc("initialize", protocolVersion="2025-11-25", capabilities={},
               clientInfo={"name": "test", "version": "1"})["result"]["protocolVersion"] == "2025-11-25"
    send({"method": "notifications/initialized"})
    assert rpc("ping")["result"] == {}
    assert {t["name"] for t in rpc("tools/list")["result"]["tools"]} == {
        "review", "play", "pause", "status", "seek", "notes", "pauses", "render", "voices"}
    assert rpc("tools/call", name="invalid")["error"]["code"] == -32602
    tool("seek", fail=True, seconds=True)
    tool("seek", fail=True, seconds=-1)
    tool("review", fail=True, movie="relative.mov")
    tool("play", fail=True, extra=True)
    with tempfile.TemporaryDirectory() as excluded:
        private = Path(excluded) / "private.mov"
        private.touch()
        linked = allowed / "movie.mov"
        linked.symlink_to(private)
        assert "Outside" in tool("notes", fail=True, movie=str(linked))
        recipe = allowed / "job.json"
        recipe.write_text(json.dumps({"mode": "sdr", "clips": [{"file": "movie.mov"}]}))
        assert "Outside" in tool("render", fail=True, recipe=str(recipe), output=str(allowed / "output.mov"))
    print("MCP protocol and validation passed")
    if len(sys.argv) > 2:
        integration(Path(sys.argv[2]).resolve())
finally:
    server.stdin.close()
    assert server.wait(timeout=5) == 0
    sandbox.cleanup()
