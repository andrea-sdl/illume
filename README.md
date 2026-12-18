# Illume

Edit local video from a terminal, open a native review window or connect an
agent over MCP. Illume uses Swift, AVFoundation, VideoToolbox, Metal and Vision.
The Swift package has no third-party dependencies. [Guida italiana](README.it.md)

## Install on macOS

Use Apple Silicon and Xcode 26 or newer with the macOS 26 SDK to build all
three commands. The base deployment target is macOS 14. Optical flow needs
15.4 or newer and motion estimation needs 26. The supported Homebrew build
targets macOS 26 or newer. Rendering needs a Metal device. The player needs
a logged-in graphical session.

The main branch doubles as a Homebrew tap. While the repository is private,
you need Git read access and working GitHub credentials for both the tap and the source. Review Formula/illume.rb before trusting it.
On Homebrew versions without the trust command, omit that step.

```sh
brew tap andrea-sdl/illume https://github.com/andrea-sdl/illume.git
brew trust --formula andrea-sdl/illume/illume
brew install andrea-sdl/illume/illume
illume --version
```

The executable is `illume`. Homebrew's `lume` command belongs to a different
project. To remove Illume, run `brew uninstall illume` and
`brew untap andrea-sdl/illume`. This leaves your media and notes in place.

To build from a checkout, run `swift build -c release` and add
`"$PWD/.build/release"` to PATH for the current shell.

## Make a first edit

Put a local video with audio named `input.mov` in a new directory. Use a
clip at least twelve seconds long. From that directory, run the following.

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

The output is ten seconds long. Paths in a recipe are relative to its folder.
Use a new output name for every edit. Times are seconds. The command prints
the render speed as a multiple of real time. See the [title and caption
examples](Examples/TalkingHead/README.md) for styles and timed overlays.

In the player, press Space to pause, I to mark a range start and N to write
or dictate a note. Return saves next to the movie. Run `illume notes result.mov`
to read JSON. To propose silence cuts, run
`illume pauses result.mov result.pauses.json` and reopen the film. Review the
markers before rendering the recipe. A quiet section may be intentional.

## Production recipes

- `illume voices input.mov centered.wav` averages two microphones into stereo.
  Listen for phase cancellation. Set a clip's `soundtrack` to an aligned audio
  file to apply its source-relative cuts to that recording.
- Use `"layout":"reel","followSpeakers":true` for two seated speakers.
  Vision estimates mouth movement. For corrections, replace followSpeakers with
  `"shots":[{"time":0,"center":0.3},{"time":3,"center":0.7}]`.
- `illume-focus input.mov > focus.json` tracks a single face at 5 Hz.
  `illume-stabilize input.mov > motion.json` estimates camera shake.
  Use these as `focus` and `stabilization` in a reel recipe with a complete clip.
- For an SDR Rec.709 intro in a PQ project, use `"mode":"pq","convertSDR":true`.
  Illume writes a 10-bit HEVC intermediate. This cannot recover details lost
  in an 8-bit source.
- For wide-gamut SDR delivery, use `"mode":"sdr2020"` with Rec.2020 SDR input
  or a PQ source and an explicit `pqLUT` mapping PQ signals to SDR Rec.2020.
  This differs from a linear sRGB `lut`. The output is HEVC Main 10 MOV or MP4.
  Illume checks the container and HEVC color records and fails if it cannot
  recognize the encoder layout. Use stills and text for this mode.
- For copy, audio extraction, gradients, animation, inserts, ducking and camera
  settings, see the [recipe guide](README.it.md). Normalize differing source
  dimensions and orientations before joining. Dynamic Dolby Vision metadata
  is not preserved. Check color on a reference display before delivery.

## Connect an agent

From a dedicated media folder, register the local standard I/O server.

```sh
codex mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
```

Other clients can run the same binary with arguments `mcp --root DIRECTORY`.
Repeat `--root` for additional directories. The default is the current directory.
Use absolute paths for MCP arguments. The nine tools are `review`, `status`,
`play`, `pause`, `seek`, `notes`, `voices`, `pauses` and `render`.
To unregister from Codex run `codex mcp remove illume`.

[Security and privacy](SECURITY.md) · [Contributing and tests](CONTRIBUTING.md) ·
[License](LICENSE) · [Release history](CHANGELOG.md)

Copyright © 2026 Andrea Grassi. Distributed under GPL-2.0-only.
