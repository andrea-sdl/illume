"""Run against the built CLI. Pass a movie to exercise the native player and media tools."""
import base64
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


def queued_calls():
    """A running export must not keep the server from reading pings and cancellations."""
    with tempfile.TemporaryDirectory(dir=allowed) as folder:
        root = Path(folder)
        recipe = root / "long.json"
        recipe.write_text(json.dumps({"mode": "sdr", "layout": "landscape", "clips": [{"duration": 60}]}))
        movie = root / "notes.mov"
        movie.touch()

        def call(request, name, **arguments):
            send({"method": "tools/call", "id": request, "params": {"name": name, "arguments": arguments}})

        def cancel(request):
            send({"method": "notifications/cancelled", "params": {"requestId": request}})

        before = set(root.iterdir())
        call(1, "render", recipe=str(recipe), output=str(root / "running.mov"))
        deadline = time.monotonic() + 30
        while set(root.iterdir()) == before:
            assert time.monotonic() < deadline, "The export did not start"
            time.sleep(0.01)
        call(2, "render", recipe=str(recipe), output=str(root / "waiting.mov"))
        call(3, "notes", movie=str(movie))
        # A number and a string are different IDs.
        call("3", "notes", movie=str(movie))
        # Player calls keep their place too. These fail on their arguments, before they reach a player.
        call("seek", "seek", seconds=-1)
        call("status", "status", extra=True)
        call("guide", "guide")
        send({"method": "ping", "id": "ping"})
        cancel(2)
        cancel("3")
        cancel(1)
        call(4, "notes", movie=str(movie))
        replies = [json.loads(server.stdout.readline()) for _ in range(6)]
        # Cancelled calls never reply, and the calls behind them keep their order.
        assert [r["id"] for r in replies] == ["ping", 3, "seek", "status", "guide", 4], [r["id"] for r in replies]
        assert [r["id"] for r in replies if r["result"].get("isError")] == ["seek", "status"], replies
        assert set(root.iterdir()) == before, "A cancelled export left a file"
    print("Calls behind a running export passed")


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
        isolated = root / "isolated.wav"
        tool("isolate", fail=True, movie=str(source), output=str(isolated), strength=101)
        assert not isolated.exists()
        tool("isolate", movie=str(source), output=str(isolated), strength=80)
        assert isolated.stat().st_size > 44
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
    with tempfile.TemporaryDirectory(dir=allowed) as folder:
        root = Path(folder)
        (root / "video.mov").symlink_to(movie)
        recipe = root / "draft.json"
        styles = root / "styles.json"
        styles.write_text(json.dumps({"shade": {"kind": "gradient"}}))
        job = {"mode": "sdr", "clips": [{"file": "video.mov"}], "styles": styles.name}
        recipe.write_text(json.dumps(job))
        example = Path(__file__).parent / "Examples" / "TalkingHead" / "feedback.json"
        notes = json.loads(example.read_text())
        notes["movie"] = notes["original"] = recipe.name
        sidecar = recipe.with_suffix(".json.notes.json")
        sidecar.write_text(json.dumps(notes))
        assert json.loads(tool("notes", movie=str(recipe))) == notes
        def frame(**options):
            result = rpc("tools/call", name="frame", arguments=dict(recipe=str(recipe), seconds=1, **options))
            image = result["result"]["content"][0]
            assert image["type"] == "image" and image["mimeType"] == "image/jpeg", str(image)[:200]
            return base64.b64decode(image["data"], validate=True)
        layer = {"style": "shade", "start": 0.5, "end": 2}
        original = frame()
        shaded = frame(edit={"layer": layer})
        assert original.startswith(b"\xff\xd8") and shaded != original
        assert json.loads(recipe.read_text()) == job
        tool("frame", fail=True, recipe=str(recipe), seconds=999999)
        tool("frame", fail=True, recipe=str(recipe), seconds=1, edit={"layer": dict(layer, file="../outside")})
        state = json.loads(tool("preview", recipe=str(recipe), seconds=1))
        assert state["revision"] == 1 and state["notes"] == 2
        target = str(recipe)
        tool("wait_notes", fail=True, movie=str(movie), seconds=0)
        tool("wait_notes", fail=True, movie=target, seconds=31)
        for note in notes["notes"]:
            pending = json.loads(tool("wait_notes", movie=target, seconds=0))
            assert pending["pending"] == note
            answer = dict(movie=target, token=pending["token"], text="Reviewed " + note["id"])
            assert json.loads(tool("reply", **answer))["accepted"]
            tool("reply", fail=True, **answer)
        saved = json.loads(tool("notes", movie=target))["notes"]
        assert [n["reply"] for n in saved] == ["Reviewed " + n["id"] for n in notes["notes"]]
        assert json.loads(tool("wait_notes", movie=target, seconds=0.5)) == {"timeout": True}

        def wait_until(predicate):
            for _ in range(60):
                state = json.loads(tool("status"))
                if predicate(state):
                    return state
                time.sleep(0.1)
            raise AssertionError(state)
        recipe.write_text("{")
        wait_until(lambda state: "previewError" in state)
        job["layers"] = [layer]
        recipe.write_text(json.dumps(job))
        state = wait_until(lambda state: state["revision"] == 2)
        assert abs(state["seconds"] - 1) < 0.1
        assert frame(edit={"index": 0, "remove": True}) == original
        tool("play")
        time.sleep(0.3)
        layer["enabled"] = False
        recipe.write_text(json.dumps(job))
        state = wait_until(lambda state: state["revision"] == 3)
        assert state["playing"] and state["seconds"] > 1, state
        tool("pause")
        assert frame() == original
        assert sorted(f.name for f in root.iterdir()) == ["draft.json", "draft.json.notes.json", "styles.json", "video.mov"]
        tool("review", movie=str(movie), seconds=1)
    print("Live reload, temporary edits, agent frames and recovery passed")


try:
    assert "2026-07-28" in rpc("server/discover", _meta={
        "io.modelcontextprotocol/protocolVersion": "2026-07-28"})["result"]["supportedVersions"]
    assert rpc("initialize", protocolVersion="2025-11-25", capabilities={},
               clientInfo={"name": "test", "version": "1"})["result"]["protocolVersion"] == "2025-11-25"
    send({"method": "notifications/initialized"})
    assert rpc("ping")["result"] == {}
    assert {t["name"] for t in rpc("tools/list")["result"]["tools"]} == {
        "review", "play", "pause", "status", "seek", "notes", "reply", "wait_notes", "pauses", "render", "voices", "isolate", "frame", "preview",
        "check", "sheet", "loudness", "guide"}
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
        assert "Outside" in tool("frame", fail=True, recipe=str(recipe), seconds=0)
        assert "Outside" in tool("render", fail=True, recipe=str(recipe), output=str(allowed / "output.mov"))
        # Only the person starting the server can let recipes run code.
        (allowed / "intro").mkdir()
        (allowed / "intro" / "index.html").touch()
        recipe.write_text(json.dumps({"mode": "sdr", "clips": [{"file": "job.json"}], "layers": [{"project": "intro"}]}))
        assert "--allow-projects" in tool("frame", fail=True, recipe=str(recipe), seconds=0)
        assert "--allow-projects" in tool("render", fail=True, recipe=str(recipe), output=str(allowed / "output.mov"))
    print("MCP protocol and validation passed")
    queued_calls()
    if len(sys.argv) > 2:
        integration(Path(sys.argv[2]).resolve())
finally:
    server.stdin.close()
    assert server.wait(timeout=5) == 0
    sandbox.cleanup()
