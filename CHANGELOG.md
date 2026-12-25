# Release history

## Unreleased

- **Breaking:** Unknown fields in recipes and styles files are now errors that suggest the
  closest name. They were ignored before.
- **Breaking:** `centered` now also centers images and videos in their box.
- Read how to write recipes with `illume guide`, or the `guide` tool over MCP. `illume guide skill`
  prints a skill that teaches an agent to use Illume.
- Find mistakes and hard-to-read text with `illume check`, see the whole recipe in one
  image with `illume sheet` and measure sound with `illume loudness`. All three work over MCP.
- Add music, voice-over and sound effects with `audioTracks`.
- Start a recipe from a plain background or a picture, and join clips of different sizes in `sdr`.
- Change the speed of clips and video layers, hold their last frame, zoom to an area and round
  their corners.
- Export `sdr` recipes to H.264 MP4.
- Videos that open on a plain background or a picture show the right color from the first
  frame. These exports encode in two passes and take about twice as long.
- A broken graphics project no longer blocks `illume frame` and `illume stream` at times when it
  is not on screen.

## 0.6.0

- Transparent ProRes 4444 overlays keep their transparency.
- Point a layer at a HyperFrames or Remotion project. Illume renders it with that tool,
  reuses the result and refreshes the preview when the project changes.
  Projects run code, so this needs `--allow-projects`.
- Place SDR video overlays on HLG, PQ and `sdr2020` recipes, with white at 203 nits in HDR.
- Review notes name the graphics project on screen and the second inside it.

## 0.5.0

- Shrink a movie to 720p or 1080p HEVC with `illume convert`. Upright movies stay upright,
  smaller ones keep their size, and HDR and 10-bit color are kept.

## 0.4.1

- Keep the source brightness in SDR exports and preview frames. Shadows and midtones came out lighter.
- Correct title and logo colors in `sdr2020`. Its review window no longer looks too dark.

## 0.4.0

- Isolate the voice from noise and echo with the model built into macOS, over the CLI or MCP.

## 0.3.2

- Preserve intermediate points when a freehand drag ends.

## 0.3.1

- Click the picture to pause or resume playback.
- Draw freehand on a paused frame while writing a note. Review keeps marks out of exports.
- Show agent activity in the toolbar and delivery status on individual notes.

## 0.3.0

- Active agents can wait for notes and reply inside Review through the CLI or MCP.
  Editing a note invalidates pending replies.
- Give button labels and shortcuts more room. Keep Play and Pause the same width.

## 0.2.2

- Combine the title and controls in a dark review window with a single playback bar.
- Show shortcuts on the controls and mark notes and ranges on the timeline.
- Use number keys to jump to feedback and Option with a number to edit it.

## 0.2.1

- Open movies and recipes from the native toolbar and toggle the feedback panel.
- Follow the system appearance and use Liquid Glass controls on macOS 26.
- Show how to share timed feedback with an agent using the CLI, MCP or the clipboard.

## 0.2.0

- Preview recipes in the native player and reload saved edits at the current position.
- Try temporary overlay changes, disable saved layers and inspect frames over CLI or MCP.
- Stream timestamped JPEG samples to standard output without exporting a movie.

## 0.1.0

- Ship illume, illume-focus and illume-stabilize together.
- Add native editing, animated captions, audio mixing, speaker framing and review notes.
- Export 10-bit PQ intros and SDR Rec.2020 video with native color signaling.
- Limit MCP file access to selected directories and support cancellation.
