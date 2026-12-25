# Illume

Illume is a macOS video editor you run from a terminal or drive with an AI
agent over MCP. It opens a native review window and renders with Swift,
AVFoundation, VideoToolbox, Metal and Vision. The Swift package has no
third-party dependencies. [Guida italiana](README.it.md)

[![Watch the 58-second Illume demo](.github/demo.jpg)](https://github.com/andrea-sdl/illume/releases/download/v0.6.0/illume-demo.mp4)

[Watch the demo](https://github.com/andrea-sdl/illume/releases/download/v0.6.0/illume-demo.mp4) (58 seconds, 6.5 MB, with sound)

## What you get

- **Feedback on the picture.** Draw on a frame, type or dictate a note and read
  your agent's reply in the same window.
- **Live preview.** Save a recipe and the open player updates without an export.
- **Titles, captions and layouts.** Build landscape and vertical versions from
  the same footage.
- **Introductions without footage.** Start from a plain background, pictures and
  screen recordings, then add zooms, music and a voice-over.
- **Checks an agent can use.** Find mistakes and unreadable text, see every cut in
  one image and measure loudness.
- **Web graphics.** Place transparent videos, or point a layer at a HyperFrames
  or Remotion project and see it refresh as you edit.
- **Cleaner sound.** Isolate a voice from noise and echo, detect long pauses
  and mix two microphones.
- **Steadier framing.** Follow two seated speakers, track a face and reduce
  camera shake.
- **Smaller files.** Shrink a movie to 720p or 1080p HEVC while keeping HDR.
- **Small install.** 1.4 MB to download, about 3.9 MB installed, with no
  third-party libraries.

[Review a cut with your agent](#review-a-cut-with-your-agent) · [Connect an agent](#connect-an-agent) · [Recipe guide](docs/recipes.md) · [Review guide](docs/review.md)

## Install on macOS

Homebrew installs a prebuilt bottle on Apple Silicon with macOS 27. You do not
need Xcode. On macOS 26, Homebrew builds Illume from source, which needs Xcode 26
or newer. Rendering needs a Metal device, and the player needs a logged-in
graphical session.

The main branch doubles as a Homebrew tap. Review `Formula/illume.rb` before
trusting it. On Homebrew versions without `brew trust`, skip that step.

```sh
brew tap andrea-sdl/illume https://github.com/andrea-sdl/illume.git
brew trust --formula andrea-sdl/illume/illume
brew install andrea-sdl/illume/illume
illume --version
```

To remove Illume, run `brew uninstall illume` and `brew untap andrea-sdl/illume`.
Your media and notes stay in place.

To build from a checkout, use Xcode 26 or newer with the macOS 26 SDK. Run
`swift build -c release` and add `"$PWD/.build/release"` to `PATH` for your
current shell. The base deployment target is macOS 14. Optical flow needs
macOS 15.4 or newer, and motion estimation needs macOS 26.

## Make a first edit

Put a local video with audio named `input.mov` in a new directory. Use a clip
at least twelve seconds long. From that directory, run these commands.

```sh
cat > edit.json <<'JSON'
{
  "mode": "sdr", "layout": "landscape", "fps": 30,
  "clips": [
    {"file": "input.mov", "end": 5},
    {"file": "input.mov", "start": 7, "end": 12}
  ]
}
JSON
illume edit.json result.mov
illume review result.mov 4.5
illume play
illume status
```

This creates a ten-second movie in `result.mov` and opens it in the player at
4.5 seconds. Paths in a recipe are relative to the recipe's folder, times are
in seconds and every export needs a new output name. Illume prints the render
speed as a multiple of real time.

In the player, press `Space` to pause, `I` to mark a range start and `N` to
write or dictate a note. Press `Return` to save the note next to the movie.
See the [recipe guide](docs/recipes.md) for titles, layouts, audio,
stabilization, color, sound cleanup, pause detection and conversion.

## Review a cut with your agent

![Illume live preview with a point note, a range and Copy for AI](Examples/TalkingHead/review.png)

Open a recipe with `illume preview edit.json 4.5` to watch changes without
exporting. Saving the recipe refreshes the open player automatically. You can
pause, draw directly on a frame, type or dictate a note and press `Return` to
save it next to the file.

An active agent with MCP or CLI access can wait for new notes, inspect frames,
preview temporary layer edits and send replies inside the review window. Without
agent access, use **Copy for AI** to copy timestamped JSON and paste it into
chat.

Keep these boundaries in mind:

- Notes stay local until an agent reads them or you copy them.
- Illume cannot start a model or wake a closed chat.
- Your agent's provider can receive anything the agent reads.
- A preview edit changes memory only and never modifies the saved recipe.

See the [review and agent guide](docs/review.md) for live preview, drawings,
the `wait_notes` and `reply` loop, toolbar states, keyboard shortcuts, MCP
tools and frame sampling. Try a short feedback round with the
[talking head example](Examples/TalkingHead/README.md#try-a-feedback-round).

## Connect an agent

From a dedicated media folder, register the local stdio MCP server with Claude
Code or Codex.

```sh
claude mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
codex mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
```

Claude Code registers the server for that folder only, so start `claude` from
there.

To teach an agent how to use Illume, install its skill, for example in Claude
Code:

```sh
mkdir -p ~/.claude/skills/illume
illume guide skill > ~/.claude/skills/illume/SKILL.md
```

Any agent can also read `illume guide`, or call the `guide` tool over MCP. It
comes with the command and matches your version. Run the lines above again after
an update.

Other MCP clients can run the `illume` binary with arguments
`mcp --root DIRECTORY`. Repeat `--root` to allow more folders. If you omit
`--root`, Illume uses the current directory. The server communicates over
standard input and output with no network listener, and MCP tool calls expect
absolute paths under a configured root.

To unregister, run `claude mcp remove illume` from the same folder or
`codex mcp remove illume`. See the [review and agent guide](docs/review.md)
for the full list of MCP tools and arguments.

## Read more

- [Recipe guide](docs/recipes.md): clips, modes, styles, layers, graphics
  projects, animation, audio and ducking, vertical framing, stabilization, HDR,
  LUTs, sound tools, pauses and conversion.
- [Review and agent guide](docs/review.md): live preview, notes and drawings,
  the `wait_notes` and `reply` loop, toolbar states, shortcuts, MCP tools,
  temporary layer edits and frame sampling.
- [Talking head example](Examples/TalkingHead/README.md): sample titles,
  captions, vertical framing and a five-second feedback round.
- [Guida italiana](README.it.md): Italian guide.

[Security and privacy](SECURITY.md) · [Contributing and tests](CONTRIBUTING.md) · [License](LICENSE) · [Release history](CHANGELOG.md)

Copyright © 2026 Andrea Grassi. Distributed under GPL-2.0-only.
