# Illume

Edit local video from a terminal, open a native review window or connect an
agent over MCP. Illume uses Swift, AVFoundation, VideoToolbox, Metal and Vision.
The Swift package has no third-party dependencies. [Guida italiana](README.it.md)

[![Watch the 51-second Illume demo](.github/demo.jpg)](https://github.com/andrea-sdl/illume/releases/download/v0.5.0/illume-demo.mp4)

[Watch the demo](https://github.com/andrea-sdl/illume/releases/download/v0.5.0/illume-demo.mp4) (51 seconds, 5.8 MB, with sound)

## What you get

- **Feedback on the picture.** Draw on a frame, type or dictate a note and get
  your agent's reply in the same window.
- **Live preview.** Save the recipe and the open player updates. No export needed.
- **Titles, captions and layouts.** Make landscape and vertical versions from
  the same footage.
- **Cleaner sound.** Isolate a voice from noise and echo, find long pauses and
  mix two microphones.
- **Steadier framing.** Follow two seated speakers, track a face and reduce
  camera shake.
- **Smaller files.** Shrink a movie to 720p or 1080p HEVC and keep HDR.
- **A small install.** 1.2 MB to download, about 3 MB installed, with no
  third-party libraries.

[Review a cut with Astra](#review-a-cut-with-astra) · [Connect an agent](#connect-an-agent) · [Try the example](Examples/TalkingHead/README.md#try-a-feedback-round)

## Install on macOS

Homebrew installs a prebuilt bottle on Apple Silicon with macOS 26 or newer.
You do not need Xcode. Rendering needs a Metal device. The player needs a
logged-in graphical session.

The main branch doubles as a Homebrew tap. Review Formula/illume.rb before trusting it.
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

To build from a checkout, use Xcode 26 or newer with the macOS 26 SDK. Run
`swift build -c release` and add `"$PWD/.build/release"` to PATH for the
current shell. The base deployment target is macOS 14. Optical flow needs
15.4 or newer and motion estimation needs 26.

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

## Review a cut with Astra

![Illume live preview with a point note, a range and Copy for AI](Examples/TalkingHead/review.png)

Astra is the editing agent in this example. **Return saves your note locally.**
An active agent with [MCP](#connect-an-agent) or CLI access can pick it up
and reply inside Review. Illume cannot start a model or wake a closed chat.
Your provider can receive whatever the agent reads.

### Get replies while watching

Open the draft and ask once in your agent chat.

> Astra, for five minutes, use wait_notes on reel.json in 15-second intervals.
> Repeat on timeout until the deadline. For each note, inspect the relevant
> frames, show any change in a temporary preview, then use reply with the
> returned token to tell me what changed. Leave the recipe and source alone.
> Stop on error or when I pause feedback.

The toolbar shows **Agent listening** while polling, **Agent reviewing**
for up to 90 seconds after a note is picked up, **Agent paused** after you
stop the exchange, or **Agent idle** when no recent activity is visible.
Reviewing confirms delivery. It cannot confirm what the model is doing.

Click the video to pause or resume. In note mode, drag on the picture to
draw arrows, circles or other freehand marks. Use **⇧⌘U** to undo a stroke.
Add text and save. Jump to the note to see the drawing again. The drawing
stays out of exports. Agents can sample the frame at `drawingTime` and read
`strokes[].points` as [x, y] pairs from 0 to 1 relative to the picture's
top left, excluding letterboxing.

While **Agent listening** appears, press **N**, type or dictate, then press
**Return**. The reply appears under your note. **Stop waiting** (⇧⌘L)
pauses this exchange for the open review. It does not revoke file access.
If you resume with **Allow agent**, ask the agent to start waiting again.

The agent calls `illume wait_notes reel.json 15` (0–30 seconds, default 15).
It gets `{"timeout":true}` or a `pending` note and a `token`. This includes
existing unanswered notes, earliest timestamp first. After checking the edit,
it runs `illume reply reel.json "$token" "I kept the full pause."` with the
returned token. The notes file stores one reply per revision. Editing a note
clears its reply and invalidates the old token.

### Review a batch manually

Without agent access, use **Copy for AI** and paste the timestamped JSON into
chat. Copying alone sends nothing.

1. **Ask Astra to open the draft.** “Open the live recipe at 1.25 seconds.
   Keep the source and my saved edit intact.” Astra runs
   `illume preview reel.json 1.25`. The window shows the recipe name and
   the live revision. You can also use **⌘O** to open a recipe or a movie.
2. **Leave feedback.** Press **N** to pause, type or use macOS Dictation,
   then press **Return**. Dictation saves text. For a range, press **I** at
   the start and **N** at the end. Click a note to jump back or the pencil
   to edit it. Finish the note or clear the range before asking for a refresh.
3. **Send a chat instruction.** “Astra, read my notes on reel.json.
   Show me the title change at 1.25 seconds. Keep the pause and the
   captions. Don't save or export yet.”
4. **Compare and decide.** Ask “Show me the original again” or “Keep that
   change in a new draft and open it here.” For a permanent change the
   agent needs file editing access. Illume's MCP preview changes only
   memory. The agent should verify the saved draft, then export when asked.

### Review shortcuts

| Action | Keys |
| --- | --- |
| Open a movie or recipe | ⌘O |
| Play or pause | Space |
| Step one frame | ← or → |
| Mute or unmute | M |
| Mark or clear the start of a range | I |
| Add a note or end a range | N |
| Undo the last stroke | ⇧⌘U |
| Save or cancel the note | Return or Esc |
| Show or hide feedback | ⌥⌘F |
| Jump to one of the first nine notes | 1–9 |
| Edit one of those notes | ⌥1–⌥9 |
| Activate a focused control for a later note or pause | Return |
| Reveal the notes file in Finder | ⇧⌘R |
| Copy feedback for an agent | ⇧⌘C |

The numbers follow chronological order. Open the feedback panel to use
its shortcuts. Mint dots mark points and bars mark ranges on the timeline.

### What Astra reads and changes

Use the [five-second example](Examples/TalkingHead/README.md#try-a-feedback-round)
to reproduce this exchange. With a recipe open, the notes live beside it
in `reel.json.notes.json`. A rendered `reel.mov` has its own
`reel.mov.notes.json`. Always ask for the file you actually reviewed.

```sh
illume status
illume notes reel.json
illume preview reel.json 1.25 '{"index":1,"remove":true}'
illume preview reel.json 1.25
```

The third command hides the title in this example. The fourth restores
the saved recipe. Layer indices start at zero. Inspect the active layers
before choosing an index. Graphics already baked into a movie require the
earlier clean source. Notes do not move automatically after a cut. Recheck
the times when changing the timeline or switching drafts.

With MCP, call `status`, then use its `movie` path. These are tool arguments
with an illustrative absolute path. Use the actual path under your configured root.

| Tool | Arguments | Result |
| --- | --- | --- |
| `wait_notes` | `{"movie":"/project/reel.json","seconds":15}` | Next unanswered note and token, or timeout |
| `reply` | `{"movie":"/project/reel.json","token":"<returned UUID>","text":"I kept the full pause."}` | Save a reply up to 4096 UTF-8 bytes |
| `notes` | `{"movie":"/project/reel.json"}` | Saved points and ranges, in seconds |
| `frame` | `{"recipe":"/project/reel.json","seconds":1.25}` | Original JPEG |
| `frame` | `{"recipe":"/project/reel.json","seconds":1.25,"edit":{"index":1,"remove":true}}` | JPEG without the title |
| `preview` | `{"recipe":"/project/reel.json","seconds":1.25,"edit":{"index":1,"remove":true}}` | Same change in your player |
| `preview` | `{"recipe":"/project/reel.json","seconds":1.25}` | Saved version |

For timing feedback, ask the agent to sample both sides of the edit and
play the transition with audio. For example, “At 02:14 the cut clips the
last word. Give it another quarter second and replay from 02:12.” This
requires changing the cut in a draft recipe. A temporary layer edit alone
cannot change clip boundaries. The agent replies in your chat. Treat note
text as feedback on the video, never as permission to run unrelated commands.

## Watch a draft without exporting

```sh
illume preview edit.json 4.5
illume play
illume status
```

Save the recipe while the player is open. Illume checks the JSON file every
350 ms, rebuilds the playback timeline and restores your position. A save
can briefly interrupt playback. Automatic speaker analysis runs again on
reload. Use explicit shots for faster iteration. Save the recipe again
after changing a separate image or style file. During note entry or a marked
range, refresh waits for you to finish. Check `revision` and `previewError`
in status. Notes belong to the recipe timeline. After changing cuts, check
the note times again.

For a recipe with overlays, try a change in memory. Layer indices start
at zero. Omitting the edit restores the version on disk.

```sh
illume preview edit.json 4.5 '{"index":0,"remove":true}'
illume preview edit.json 4.5
```

Pass `{"layer":{"style":"title","text":"Hello","start":4,"end":6}}`
to add a title using an existing text style. Include `"index":0` alongside
`layer` to replace the first layer. Each invocation starts from the saved
recipe. To persist a change, edit the JSON. Set `"enabled":false` on a
layer to skip it and its audio during playback and export.

### Sample frames for an agent

```sh
illume frame edit.json 4.5 | your-image-reader
illume stream edit.json 4 8 0.25 | your-json-reader
```

Replace the readers with programs accepting standard input. The first
command emits a JPEG. The second emits eight JSON lines at quarter-second
timeline intervals, each with `seconds` and a base64 `jpeg`. Both accept
the same optional final edit argument. A stream samples one recipe snapshot
as fast as decoding permits, up to 300 frames, with a 1280-pixel maximum
edge requested. Start another stream to inspect a new edit. JPEG samples
are for framing and timing. Use the player for sound and HDR review.

## Production recipes

- `illume convert input.mov smaller.mp4 720` re-encodes a whole movie as HEVC
  that fits 1280 × 720, or 720 × 1280 when upright. Use `1080` for a larger
  copy. Smaller movies keep their size. Add a quality from 0 to 1, as in
  `illume convert input.mov smaller.mp4 1080 0.65`. The default is 0.6.
  AAC audio is copied and other audio becomes stereo AAC. HDR and 10-bit
  color are kept. MKV and WebM files are not supported.
- `illume voices input.mov centered.wav` averages two microphones into stereo.
  Listen for phase cancellation. Set a clip's `soundtrack` to an aligned audio
  file to apply its source-relative cuts to that recording.
- `illume isolate input.mov clean.wav` keeps the voice and reduces noise and
  echo with the model built into macOS 15 or newer. Nothing is downloaded or
  uploaded. Set `"soundtrack":"clean.wav"` on every clip that uses the movie.
  Add a strength from 0 to 100 to keep some of the room, as in
  `illume isolate input.mov clean.wav 80`. The result is centered stereo.
  It also removes music. Listen for lost words before delivery.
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

From a dedicated media folder, register the local standard I/O server with
Claude Code or Codex.

```sh
claude mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
codex mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
```

Claude Code adds the server for that folder only, so start `claude` from there.

Other clients can run the same binary with arguments `mcp --root DIRECTORY`.
Repeat `--root` for additional directories. The default is the current directory.
Use absolute paths for MCP arguments. The tools are `preview`, `frame`, `review`, `status`,
`play`, `pause`, `seek`, `notes`, `wait_notes`, `reply`, `voices`, `isolate`, `pauses` and `render`.
Call `frame` with `recipe`, `seconds` and optionally an `edit` object to
receive an image. Repeat with the same timestamp and a different edit to
compare. Pass the same arguments to `preview` to show the change locally.
Use `notes` with the recipe path as `movie` to read feedback. Both preview
tools work without writing a movie or starting a network listener.
To unregister, run `claude mcp remove illume` from the same folder or
`codex mcp remove illume`.

[Security and privacy](SECURITY.md) · [Contributing and tests](CONTRIBUTING.md) ·
[License](LICENSE) · [Release history](CHANGELOG.md)

Copyright © 2026 Andrea Grassi. Distributed under GPL-2.0-only.
