# Recipe guide

An Illume recipe is a JSON file that describes how to cut, frame, style and
export local media. This guide covers every recipe field, overlay option and
standalone media tool in Illume.

For installation and quick start, see [README](../README.md). For live preview,
notes and MCP workflows, see the [review and agent guide](review.md). For
working title and caption templates, see the
[talking head example](../Examples/TalkingHead/README.md).

To read this guide in a terminal, run `illume guide` for a short start and
`illume guide clips` for one topic.

## Start with one recipe

Before choosing cuts, run `illume probe input.mov` in the terminal. The JSON
reports the movie duration in `seconds`, the first video track’s display
`width` and `height` after rotation, and whether an `audio` track exists.
An audio track may be silent. Audio-only files have no video track and fail
this check.

Run a recipe with `illume` and a new output file name.

```sh
illume cut.json output.mov
```

- Every path inside a recipe is relative to the recipe's folder.
- All times are in seconds.
- The output file must not exist yet.
- Use `.mov` for video modes and `.m4a` for `"mode": "audio"`. `sdr` and
  `sdr2020` can also write `.mp4`. In `sdr`, that is H.264, which plays in any
  browser, unless only the sound changes and the source is HEVC.
- When a recipe only joins whole H.264 or HEVC files of the same format, or only
  changes their sound, Illume copies the picture instead of encoding it again. It
  keeps the codec, frame rate, quality and size of the source, so an HEVC source
  stays HEVC, also in `.mp4`. Set `fps` to encode it again. Trimmed, edited or
  unusual clips are always encoded, and so are a single file with no edits and
  HEVC files joined in `sdr` without changing the sound.
- When a clip's sound lasts longer than its picture, the last picture stays on screen.
- Illume refuses fields it does not know, in recipes and in styles files, and
  suggests the closest name. Run [`illume check`](#check-before-you-render) to
  find mistakes without rendering.
- Illume prints the render speed as a multiple of real time, such as `7.6`.
- An `sdr` recipe that opens on a plain background or a picture is encoded in two
  passes, so its first frame has the right colors. It takes about twice as long.
- When nothing moves for at least 20 seconds, such as a cover picture under a
  podcast, Illume encodes a few seconds of it and repeats them, if that saves at
  least half of the timeline. Moving layers, fades and zooms are always encoded.
- To watch a video recipe without exporting, run `illume preview cut.json 4.5`.
  Audio-only recipes cannot be previewed.

Here is a small complete recipe saved as `cut.json`. It reads `input.mov` (a
source video at least 12 seconds long in the same folder), keeps 0 to 5 seconds
and 7 to 12 seconds, crops to 1920 × 1080 at 30 fps and exports Rec.709 SDR.

```json
{
  "mode": "sdr",
  "layout": "landscape",
  "fps": 30,
  "clips": [
    {"file": "input.mov", "end": 5},
    {"file": "input.mov", "start": 7, "end": 12}
  ]
}
```

### Top-level recipe fields

| Field | Required | Type | Description |
| --- | --- | --- | --- |
| `mode` | Yes | string | Output mode: `copy`, `audio`, `sdr`, `sdr2020`, `hlg` or `pq`. |
| `clips` | Yes | array | Ordered list of clips. Must contain at least one clip. |
| `layout` | No | string | Output frame size: `landscape` (1920 × 1080) or `reel` (1080 × 1920). Fills the frame and crops. Omit to keep the source size. |
| `fps` | No | integer | Output frame rate, whole number from 1 to 120. |
| `background` | No | string | Six-digit hex color behind clips that do not fill the frame. Defaults to black. `sdr` mode only. |
| `styles` | No | string | Path to the styles JSON file used by `layers`. |
| `layers` | No | array | Overlays drawn on top of the video in listed order. |
| `audio` | No | object | Volume, fades and volume keyframes for the main audio track. |
| `audioTracks` | No | array | [Music, voice-over and sound effects](#music-voice-over-and-sound-effects) placed on the timeline. |
| `lut` | No | string | Path to a 3D `.cube` file. `sdr` mode only. |
| `focus` | No | string | Path to a face-tracking JSON file. `reel` layout only. |
| `shots` | No | array | Manual horizontal framing keyframes. `reel` layout only. |
| `followSpeakers` | No | boolean | Switch framing between two seated speakers. `reel` layout only. |
| `cropZoom` | No | number | Zoom factor from 1 to 3 with the top edge fixed. `reel` layout only. |
| `stabilization` | No | string | Path to a motion JSON file from `illume-stabilize`. |
| `pqLUT` | No | string | Path to a PQ-to-SDR `.cube` file. `sdr2020` mode only. |
| `convertSDR` | No | boolean | Convert an SDR Rec.709 source into 10-bit PQ. `pq` mode only. |

## Clips

The `clips` array defines the main timeline. Repeat the same file with different
time ranges to cut sections out, or list different files to join them.

| Field | Required | Type | Description |
| --- | --- | --- | --- |
| `file` | No | string | Path to a video or picture, relative to the recipe folder. Omit it for a plain background. |
| `start` | No | number | Start time in seconds. Defaults to the start of the file. |
| `end` | No | number | End time in seconds, exclusive. Defaults to the end of the file. |
| `soundtrack` | No | string | Path to a separate audio file that replaces this clip's audio. |
| `duration` | Pictures and backgrounds | number | Seconds to show a picture or a plain background. Videos use `start` and `end`. |
| `speed` | No | number | Playback speed from `0.1` to `10`. `2` plays twice as fast. Sound keeps its pitch. Videos only. |
| `hold` | No | number | Seconds to keep the last frame on screen, in silence. Videos only. |
| `fit` | No | string | `cover` fills the frame and crops. `contain` shows the whole picture with `background` around it. Defaults to `cover`. |
| `zooms` | No | array | [Move closer to part of the picture](#zoom-to-an-area). |

Rules for clips:

- `end` is not included in the cut, so `0` to `5` gives 5 seconds of video.
- `soundtrack` uses the same `start` and `end` times as the video clip. The
  audio file must begin at the start of the recording and cover the full cut.
- In `sdr` recipes with a `layout`, clips can have different sizes, rotations and
  color. In other cases, joined clips must share the same dimensions, rotation
  and transfer curve, and Illume stops if they differ.
- Pictures, plain backgrounds and `fit` need `sdr` mode. A recipe that uses
  pictures or backgrounds also needs `layout`.
- `speed` and `hold` do not work in `copy` mode. `zooms` do not work in `copy` or
  `audio` mode.
- Without `fps`, recipes with pictures, backgrounds, `speed` or `hold` use 30
  frames a second.

### Example: an introduction without footage

A title on a plain background, a picture, a screen recording and an ending. Use
your own `screenshot.png`, `recording.mov` (at least 10 seconds long),
`voice.wav` and `music.wav`, and save the styles as `intro-styles.json`:

```json
{
  "title": {
    "kind": "text",
    "x": 0.1,
    "y": 0.44,
    "width": 0.8,
    "height": 0.12,
    "size": 0.09,
    "centered": true
  }
}
```

Save the recipe as `intro.json`:

```json
{
  "mode": "sdr",
  "layout": "landscape",
  "fps": 30,
  "background": "101418",
  "clips": [
    {"duration": 3},
    {"file": "screenshot.png", "duration": 3, "fit": "contain"},
    {
      "file": "recording.mov",
      "end": 10,
      "speed": 2,
      "hold": 1,
      "fit": "contain",
      "zooms": [
        {"time": 1, "left": 0.6, "top": 0.1, "width": 0.35, "height": 0.35},
        {"time": 4}
      ]
    },
    {"duration": 3}
  ],
  "styles": "intro-styles.json",
  "layers": [
    {"style": "title", "text": "Meet the app", "end": 3, "fadeOut": 0.3},
    {"style": "title", "text": "Try it today", "start": 12, "fade": 0.3, "fadeOut": 0}
  ],
  "audioTracks": [
    {"file": "voice.wav", "start": 3, "voice": true},
    {
      "file": "music.wav",
      "audio": {
        "volume": 0.5,
        "fadeOut": 1,
        "ducking": {
          "thresholdDB": -42,
          "floor": 0.2,
          "attack": 0.1,
          "hold": 0.3,
          "release": 0.4
        }
      }
    }
  ]
}
```

```sh
illume check intro.json
illume intro.json intro.mp4
```

## Zoom to an area

Clips, image layers and video layers accept `zooms`. Each one moves to a new
area and stays there until the next.

| Field | Required | Description |
| --- | --- | --- |
| `time` | Yes | Seconds from the start of the clip or layer when the move begins. |
| `left`, `top` | No | Corner of the area, as fractions of the picture from its **top left**. |
| `width`, `height` | No | Size of the area, as fractions of the picture. |
| `move` | No | Length of the move in seconds. Defaults to `0.5`. Use `0` to cut. |

- Set all four of `left`, `top`, `width` and `height`, or none. Without them,
  the zoom returns to the starting view.
- Illume shows the whole area. If its shape differs from the frame, some of the
  surroundings stay visible too.
- A move must finish before the next one starts.
- Times count after `speed` is applied.

## Modes

Choose `mode` based on whether you want a fast trim, audio extraction, SDR
delivery or HDR output.

| Mode | Output file | Purpose and limits |
| --- | --- | --- |
| `copy` | `.mov` | Cuts without re-encoding. Cut points depend on keyframes. Disallows `layers`, `lut`, `fps`, `layout`, `stabilization` and `audio`. Joins whole HEVC files without re-encoding when they share one format and are safe to copy, such as untrimmed clips from one camera. Other HEVC joins re-encode with a warning to keep cuts exact, and SDR footage then becomes H.264. |
| `audio` | `.m4a` | Extracts and mixes audio to M4A. Allows `audio` settings and `audioTracks`. Disallows pictures, plain backgrounds, `layers`, `lut`, `fps`, `layout` and `stabilization`. Cannot be previewed. |
| `sdr` | `.mov` or `.mp4` | Encodes Rec.709 SDR in H.264, or copies the picture when only the sound changes. Converts HLG and PQ sources to Rec.709 before applying `lut` and `layers`. |
| `sdr2020` | `.mov` or `.mp4` | Encodes 10-bit HEVC (Main 10) SDR Rec.2020. Accepts SDR Rec.2020 input, or PQ Rec.2020 input with `pqLUT`. Video overlays must be SDR. |
| `hlg` | `.mov` | Experimental HEVC HDR output. Source must already use HLG. Check results on an HDR reference display. Dynamic Dolby Vision metadata is lost. |
| `pq` | `.mov` | Experimental HEVC HDR output. Source must already use PQ unless `convertSDR` is `true`. Check results on an HDR reference display. Dynamic Dolby Vision metadata is lost. |

When rendering video, Illume processes each frame in this order:

1. HDR conversion (if needed).
2. Crop or stabilization.
3. LUT (`lut` or `pqLUT`).
4. `layers` in listed order, with later layers drawn on top.

## Titles and other layers

Overlays need two parts: a styles file referenced by `"styles"` that defines
boxes and appearance, and a `"layers"` array in the recipe that places content
on the timeline.

### Styles file

The styles file is a JSON object mapping each style name to a style definition.
Every box uses fractions of the frame from 0 to 1, measured from the **bottom
left** corner. The box must stay inside the frame (`x + width <= 1` and
`y + height <= 1`).

| Field | Applies to | Default | Description |
| --- | --- | --- | --- |
| `kind` | All | Required | `text`, `gradient`, `image` or `video`. |
| `x` | All | `0` | Left edge of the box as a fraction of frame width. |
| `y` | All | `0` | Bottom edge of the box as a fraction of frame height. |
| `width` | All | `1 - x` | Box width as a fraction of frame width. |
| `height` | All | `1 - y` | Box height as a fraction of frame height. |
| `opacity` | All | `1` | Opacity from `0` (transparent) to `1` (opaque). |
| `color` | `text`, `gradient` | White (`text`), black (`gradient`) | Six-digit hex color `RRGGBB` without `#`. |
| `size` | `text` | `0.06` | Font size as a fraction of frame height. |
| `font` | `text` | `HelveticaNeue-Bold` | PostScript font name, `system-serif` or `system-semibold`. |
| `centered` | `text`, `image`, `video` | `false` | Center the content horizontally inside the box. |
| `radius` | `image`, `video` | `0` | Rounded corners, as a fraction of frame height. |
| `outline` | `text` | `false` | Draw an outline around text characters. |
| `direction` | `gradient` | Bottom solid | Set `"right"` to make the right edge solid and the left clear. By default, the bottom is solid and the top is clear. |

Placement rules:

- Text shrinks to fit inside its box and never grows past `size`. Use one layer
  per line of text.
- Images and videos scale to fit inside the box while keeping their original
  aspect ratio, anchored at the box's bottom-left corner. `centered` centers
  them horizontally.

### Layer fields

Each object in `"layers"` draws one style during a time range on the **final
timeline**.

| Field | Applies to | Default | Description |
| --- | --- | --- | --- |
| `style` | All | Required without `project` | Name of a style defined in the `styles` file. |
| `project` | `video` | None | Folder of a [HyperFrames or Remotion project](#graphics-from-hyperframes-or-remotion), used instead of `file`. |
| `composition` | `video` | `index.html` for HyperFrames | Composition to render from `project`. Required for Remotion. |
| `text` | `text` | Required for `text` | Single line of text to render. |
| `file` | `image`, `video` | Required for `image`/`video` | Path to the image or video file, relative to the recipe folder. |
| `start` | All | `0` | Start time on the final timeline, in seconds (inclusive). |
| `end` | All | End of timeline, or of the graphic with `project` | End time on the final timeline, in seconds (exclusive). |
| `fade` | All | No fade | Fade-in and fade-out duration in seconds. |
| `fadeOut` | All | Value of `fade` | Separate fade-out duration in seconds. Use without `fade` to appear at full opacity and fade out. Set `0` with `fade` to only fade in. |
| `font` | `text` | Style's `font` | Overrides the style's font for this layer. |
| `highlight` | `text` | None | Zero-based word index to color gold (for example, `0` highlights the first word). |
| `enabled` | All | `true` | Set `false` to skip the layer and its audio in preview and export. |
| `sourceStart` | `video` | Start of file | Seconds to skip from the start of the overlay video file. |
| `speed` | `video` | `1` | Playback speed from `0.1` to `10`. |
| `hold` | `video` | `0` | Seconds to keep the last frame at the end of the layer. Counts toward its length. |
| `zooms` | `image`, `video` | None | [Move closer to part of the picture](#zoom-to-an-area). The box stays in place. |
| `audio` | `video` | Silent | Audio settings object (volume, fades, keyframes, ducking). Video layers are muted without this field. |
| `keyframes` | All | None | List of animation keyframes relative to the start of the layer. |

Video layer rules:

- Video layers never loop. Illume stops with an error if the layer needs more
  video than the file has after `sourceStart`. Use `hold` to keep the last frame.
- Without `audio`, a video layer is silent.
- In `sdr` recipes, HLG and PQ video overlays are converted to Rec.709.
- In `hlg` and `pq` recipes, HDR overlays must match the recipe's transfer
  curve. SDR overlays are placed with their white at 203 nits, the reference
  level for graphics. With `convertSDR`, they match the converted clip instead.
- `sdr2020` recipes accept SDR video overlays only.
- Transparent videos keep their transparency. Use ProRes 4444 in a `.mov` file
  with SDR color.

### Example: titles with a styles file

This example uses four files in the same folder:

- `input.mov`: a source video at least 10 seconds long.
- `logo.png`: a small image placed in the top-right corner.
- `title-styles.json`: the styles file shown below.
- `titles.json`: the recipe file shown below.

Save the styles as `title-styles.json`:

```json
{
  "shade": {
    "kind": "gradient",
    "x": 0,
    "y": 0,
    "width": 1,
    "height": 0.35,
    "opacity": 0.75
  },
  "heading": {
    "kind": "text",
    "x": 0.08,
    "y": 0.14,
    "width": 0.84,
    "height": 0.12,
    "size": 0.07,
    "font": "system-serif",
    "color": "FFFFFF",
    "centered": true,
    "outline": true
  },
  "caption": {
    "kind": "text",
    "x": 0.12,
    "y": 0.05,
    "width": 0.76,
    "height": 0.08,
    "size": 0.045,
    "font": "system-semibold",
    "color": "FFFFFF",
    "centered": true,
    "outline": true
  },
  "logo": {
    "kind": "image",
    "x": 0.84,
    "y": 0.84,
    "width": 0.12,
    "height": 0.10,
    "opacity": 0.9
  }
}
```

Save the recipe as `titles.json`:

```json
{
  "mode": "sdr",
  "layout": "landscape",
  "fps": 30,
  "clips": [
    {"file": "input.mov", "end": 10}
  ],
  "styles": "title-styles.json",
  "layers": [
    {
      "style": "shade",
      "start": 0,
      "end": 4.2,
      "fadeOut": 0.7
    },
    {
      "style": "heading",
      "text": "First steps",
      "start": 0,
      "end": 3.5,
      "fadeOut": 0.9
    },
    {
      "style": "caption",
      "text": "Welcome to Illume",
      "start": 1,
      "end": 4,
      "fade": 0.2,
      "highlight": 2
    },
    {
      "style": "logo",
      "file": "logo.png",
      "start": 0,
      "end": 10,
      "fade": 0.5
    }
  ]
}
```

Run `illume titles.json titled.mov` to render the new movie `titled.mov`. The
gradient sits behind the text because it appears first in `layers`.
`"highlight": 2` colors the third word (`Illume`) gold.

## Graphics from HyperFrames or Remotion

A layer can point to a [HyperFrames](https://github.com/heygen-com/hyperframes)
or [Remotion](https://www.remotion.dev) project. Illume asks that tool to render
the project with a transparent background, then places the result like any other
video. Illume does not draw web pages itself.

Save this recipe as `graphics.json`, next to `input.mov` and a HyperFrames
project in a folder named `lower-third`:

```json
{
  "mode": "sdr",
  "clips": [{"file": "input.mov"}],
  "layers": [{"project": "lower-third", "start": 1}]
}
```

```sh
illume graphics.json final.mov --allow-projects
```

- **Permission.** Rendering a project runs its code. Illume refuses until you
  add `--allow-projects`. Use it only with projects you trust.
- **Install the tool first.** Illume looks in the project's `node_modules`, then
  in its parent folders, then on your `PATH`. It never downloads a tool. To
  choose a command yourself, set `ILLUME_HYPERFRAMES` or `ILLUME_REMOTION` to
  its full path.
- **HyperFrames** renders `index.html`. Name another page with `composition`,
  such as `"composition": "compositions/intro.html"`. It uses the recipe's `fps`.
- **Remotion** needs the composition ID, such as `"composition": "Title"`. The
  frame rate comes from the composition. Remotion has its own license, and some
  companies have to pay for it.
- **Position.** Without a `style`, the graphic fills the frame. Add a style of
  kind `video` to place it in a box.
- **Length.** Without `end`, the layer lasts as long as the graphic.
- **Rendering again.** Illume keeps the result in `~/Library/Caches/Illume` and
  renders again only after a project file changes. It ignores hidden files and
  folders named `node_modules`, `renders`, `out` or `dist`, and does not notice
  changes to files outside the project. Results unused for 30 days are deleted.

## Animation

Any layer (`text`, `gradient`, `image` or `video`) accepts a `keyframes` array
to animate position, scale and opacity over time.

| Field | Required | Default | Description |
| --- | --- | --- | --- |
| `time` | Yes | None | Seconds from the **start of the layer**. Must increase and stay within the layer duration. |
| `x` | No | `0` (initial) | Horizontal offset from the style box, as a fraction of frame width. Positive moves right. |
| `y` | No | `0` (initial) | Vertical offset from the style box, as a fraction of frame height. Positive moves up. |
| `scale` | No | `1` (initial) | Positive scale factor around the layer's center. |
| `opacity` | No | `1` (initial) | Opacity from `0` to `1`, multiplied with the style's `opacity` and layer fades. |
| `easing` | No | `linear` | Interpolation curve leading into this keyframe: `linear` or `smooth`. |

Keyframe rules:

- Starting values at the beginning of the layer are `x: 0`, `y: 0`, `scale: 1`
  and `opacity: 1`.
- Any omitted property keeps its previous value.
- After the last keyframe, its values hold until the layer ends.
- Place `easing` on the arriving keyframe to control the transition into it.

## Audio and ducking

Use an `audio` object at the top level of the recipe to control the main audio
track, inside a `video` layer to enable and mix that overlay's audio, or inside
an entry of `audioTracks`.

| Field | Applies to | Default | Description |
| --- | --- | --- | --- |
| `volume` | All | `1` | Base linear volume from `0` to `1`. |
| `fadeIn` | All | No fade | Audio fade-in duration in seconds. |
| `fadeOut` | All | No fade | Audio fade-out duration in seconds. |
| `keyframes` | All | None | List of `{"time": ..., "volume": ...}` points, interpolated linearly. |
| `ducking` | Video layers and `audioTracks` | None | Automatically lowers this sound when the main track or a voice track is active. |

Audio rules:

- `fadeIn` plus `fadeOut` cannot exceed the duration of the timeline (for main
  audio) or the layer (for video overlays).
- Audio fades are independent of visual opacity and layer `fade`.
- For video layers, `keyframes` times count from the start of the layer.
- Illume has no limiter. Leave volume headroom when mixing multiple tracks so
  the combined signal does not clip.

### Music, voice-over and sound effects

Each entry in `audioTracks` plays one sound file. Entries can overlap.

| Field | Required | Description |
| --- | --- | --- |
| `file` | Yes | Path to the sound, relative to the recipe folder. |
| `start` | No | Seconds on the final timeline when it starts. Defaults to `0`. |
| `end` | No | Seconds on the final timeline when it stops. Defaults to the end of the sound or of the video, whichever comes first. |
| `sourceStart` | No | Seconds to skip from the start of the sound. |
| `audio` | No | Volume, fades, keyframes and ducking, as in the table above. Times count from the start of this sound. |
| `voice` | No | Set `true` on speech, so sounds with `ducking` get quieter under it. |

- Sounds never loop. Illume stops if `end` is later than the sound can play.
- `audioTracks` do not work in `copy` mode.

### Measure loudness

```sh
illume loudness intro.json
illume loudness intro.mp4
```

This prints the integrated loudness in LUFS and the true peak in dB, measured as
ITU-R BS.1770 describes. A recipe is measured without exporting it, and
its pictures are not read, so run `illume check` to find mistakes in them. Many web
platforms play sound at about -14 LUFS. Keep the peak below -1 dB. `volume` cannot
go above `1`, so a quiet recording can stay below that level.

### Ducking fields

When you include `ducking`, all five fields are required. For music under a
voice, start with `-42`, `0.2`, `0.1`, `0.3` and `0.4`, in the order below.

| Field | Range | Description |
| --- | --- | --- |
| `thresholdDB` | `-120` to `0` | Level of the main track or a voice track, in dBFS, that triggers ducking. |
| `floor` | `0` to `1` | Multiplier applied to the volume while ducked. |
| `attack` | Above `0` | Seconds before speech when attenuation starts. |
| `hold` | `0` or more | Seconds to hold attenuation across short pauses. |
| `release` | Above `0` | Seconds to return to full volume after speech stops. |

The detector measures the energy of the main track and voice tracks before
automation, in 20 ms windows.
Because it reacts to sound level rather than speech recognition, background
noise can also trigger ducking.

### Example: animated video overlay with ducking

This example uses four files in the same folder:

- `input.mov`: the main video, at least 17 seconds long, with speech audio.
- `broll.mov`: the overlay video, at least 11 seconds long, with audio (3
  seconds skipped by `sourceStart` plus 8 seconds shown on screen).
- `overlay-styles.json`: the styles file defining the inset box.
- `overlay.json`: the recipe file shown below.

Save the styles as `overlay-styles.json`:

```json
{
  "inset": {
    "kind": "video",
    "x": 0.60,
    "y": 0.52,
    "width": 0.35,
    "height": 0.35
  }
}
```

Save the recipe as `overlay.json`:

```json
{
  "mode": "sdr",
  "fps": 30,
  "clips": [
    {"file": "input.mov"}
  ],
  "styles": "overlay-styles.json",
  "layers": [
    {
      "style": "inset",
      "file": "broll.mov",
      "start": 9,
      "end": 17,
      "sourceStart": 3,
      "keyframes": [
        {"time": 0, "x": 0.4, "scale": 0.82, "opacity": 0},
        {"time": 0.6, "x": 0, "scale": 1, "opacity": 1, "easing": "smooth"},
        {"time": 7.4, "scale": 1.08},
        {"time": 8, "x": 0.4, "scale": 0.88, "opacity": 0, "easing": "smooth"}
      ],
      "audio": {
        "volume": 0.24,
        "fadeIn": 0.35,
        "fadeOut": 0.45,
        "keyframes": [
          {"time": 1, "volume": 0.24},
          {"time": 4, "volume": 0.32},
          {"time": 7, "volume": 0.24}
        ],
        "ducking": {
          "thresholdDB": -42,
          "floor": 0.12,
          "attack": 0.06,
          "hold": 0.22,
          "release": 0.30
        }
      }
    }
  ]
}
```

Run `illume overlay.json final.mov` to render the new movie `final.mov`. The
inset slides in from the right over 0.6 seconds, zooms gently to `1.08`, then
slides out while ducking its audio whenever the main track rises above
`-42` dBFS.

## Vertical framing

Setting `"layout": "reel"` produces a 1080 × 1920 vertical frame. Illume fills
the frame and crops what does not fit. Without extra framing options, the crop
is centered.

Four top-level fields control `reel` framing:

| Field | Type | Description |
| --- | --- | --- |
| `shots` | array | Manual horizontal crop positions at chosen timestamps. |
| `focus` | string | Path to a face-tracking JSON file from `illume-focus`. |
| `followSpeakers` | boolean | Automatically switch between two seated people on opposite sides of the frame. |
| `cropZoom` | number | Enlarge the crop from `1` to `3` while keeping the top edge fixed. |

Compatibility rules:

- `shots`, `focus` and `followSpeakers` are mutually exclusive. Use at most one.
- `cropZoom` cannot be combined with `stabilization`.
- `followSpeakers` cannot be combined with `stabilization`.

### Manual shots (`shots`)

Each entry in `shots` sets the horizontal crop center on the final timeline.

| Field | Required | Description |
| --- | --- | --- |
| `time` | Yes | Timestamp in seconds on the final timeline. The first entry must be `0`, times must increase and the last time must be before the end of the timeline. |
| `center` | Yes | Horizontal center of the crop in the source frame, from `0` (left edge) to `1` (right edge). |
| `pan` | No | Set `true` to glide from the previous shot's `center` to this one instead of cutting. |

### Example: a reel with shots

This example uses two files in the same folder:

- `interview.mov`: a landscape recording of two people, at least 10 seconds
  long.
- `reel.json`: the recipe file shown below.

```json
{
  "mode": "sdr",
  "layout": "reel",
  "fps": 30,
  "cropZoom": 1.2,
  "clips": [
    {"file": "interview.mov", "end": 10}
  ],
  "shots": [
    {"time": 0, "center": 0.3},
    {"time": 3, "center": 0.7},
    {"time": 6.5, "center": 0.5, "pan": true}
  ]
}
```

Run `illume reel.json reel.mov` to render the new movie `reel.mov`. The frame
holds on the left speaker (`0.3`), cuts to the right speaker (`0.7`) at
3 seconds and glides from `0.7` to the center (`0.5`) by 6.5 seconds
with a `1.2` top-anchored zoom.

### Face tracking (`focus`)

To follow the largest face in one continuous shot, generate a face track first:

```sh
illume-focus input.mov > focus.json
```

`focus.json` stores one normalized horizontal coordinate every 0.2 seconds
(5 Hz). Reference it with `"focus": "focus.json"` in a `reel` recipe. Values
follow the final timeline, so use one clip that starts at the beginning of the
file. If you cut the clip, the track no longer matches the picture.

### Two seated speakers (`followSpeakers`)

Set `"followSpeakers": true` with `"layout": "reel"` for two seated people on
opposite sides of a shot. Vision estimates who is speaking from lip movement.
Check the cuts in preview, and switch to manual `shots` if faces are missed or
switches are wrong.

## Stabilization

Illume reduces camera shake in two steps: estimate motion with
`illume-stabilize`, then reference the resulting JSON file in `"stabilization"`.

For a landscape clip (`input.mov` is the source clip and `motion.json` is the
generated motion file):

```sh
illume-stabilize input.mov > motion.json
```

To generate both landscape and vertical motion files in one pass with a face
track (`focus.json` from `illume-focus`, `portrait.json` for `reel` and
`motion.json` for `landscape`):

```sh
illume-stabilize input.mov focus.json portrait.json > motion.json
```

Use `"stabilization": "motion.json"` for `landscape`. For `reel`, set both
`"stabilization": "portrait.json"` and `"focus": "focus.json"`. The face track
also helps exclude the subject from the background motion estimate.

Limits and behavior:

- A stabilized recipe must have **exactly one clip** with neither `start` nor
  `end`.
- Generate a fresh motion file for each source video. Illume checks frame size
  and duration, though those values alone do not uniquely identify a clip.
- Stabilization zooms in by `1.10×` and corrects tilt up to `1.5°`.
- Stabilization does not remove motion blur. Scenes with low detail, hard cuts
  or strong independent movement can produce poor estimates.

### Motion estimators

Pass `--estimator` after the file paths to select a motion estimator, for
example:

```sh
illume-stabilize input.mov focus.json portrait.json --estimator hybrid > motion.json
```

| Estimator | macOS requirement | How it works |
| --- | --- | --- |
| `baseline` | macOS 14+ (default) | Built-in Swift block estimator. |
| `smooth` | macOS 14+ | Uses `baseline` with a stronger final filter. Does not start an Optical Flow session. |
| `hybrid` | macOS 15.4+ | Runs `baseline` on each pair and switches to Optical Flow when it finds few reliable points or fast motion. |
| `flow` | macOS 15.4+ | Uses VideoToolbox Optical Flow on compatible hardware. |
| `motion` | macOS 26+ | Uses VideoToolbox motion estimation (`VTMotionEstimationSession`). |

## Color and HDR

### SDR with a LUT (`lut`)

Add `"lut": "look.cube"` (where `look.cube` is a 3D LUT in the recipe folder)
to a `"mode": "sdr"` recipe to apply color grading before overlays.

- `lut` works in `sdr` mode only.
- The file must be a 3D `.cube` LUT in **linear sRGB**, size 2 to 65, domain
  `0` to `1`, with the red axis changing fastest.
- Convert log or Rec.709 gamma LUTs to linear sRGB before using them.

### Wide-gamut SDR (`sdr2020` and `pqLUT`)

Use `"mode": "sdr2020"` to export 10-bit HEVC (Main 10) SDR Rec.2020 as `.mov`
or `.mp4`.

- Pass SDR Rec.2020 footage directly, or pass PQ Rec.2020 footage with
  `"pqLUT": "transfer.cube"` (where `transfer.cube` maps PQ signals to SDR
  Rec.2020).
- `pqLUT` applies directly to the PQ signal before overlays. Do not put a PQ
  LUT in `lut`.
- Illume checks the output container and HEVC color records and stops if it
  cannot verify the encoder layout.
- Video overlays must be SDR in `sdr2020`.

### HDR delivery (`hlg`, `pq` and `convertSDR`)

- Use `"mode": "hlg"` for HLG sources and `"mode": "pq"` for PQ sources. Both
  write HEVC and are experimental: inspect the output on an HDR reference
  display before delivery.
- Dynamic Dolby Vision metadata is not preserved.
- To match an SDR Rec.709 clip (such as an intro) to a PQ timeline, export it
  with `"mode": "pq"` and `"convertSDR": true`. Illume writes a 10-bit PQ
  intermediate, though it cannot recover detail already lost in an 8-bit
  source.

## Check before you render

```sh
illume check intro.json
```

This opens every file, prepares the timeline as an export would and prints JSON
with `ok`, `seconds`, `width`, `height`, `errors` and `warnings`. It exits with an
error only when the recipe cannot be rendered. Warnings name the layer and the
time of text that:

- overlaps other text
- shrinks below 80% of its size to fit the box
- is too small to read on a phone
- leaves the frame
- contains a line break
- shows too briefly: less than half a second plus 0.3 seconds a word

Graphics projects are skipped, with a warning, unless you add
`--allow-projects`. Text inside them, and inside pictures and videos, is not
checked. To look at the result, use a
[contact sheet](review.md#sample-frames-for-an-agent).

## Clean up sound

Two standalone commands prepare cleaned audio tracks that you attach to clips
with `"soundtrack"`.

### Isolate a voice (`illume isolate`)

On macOS 15 or newer, separate speech from background noise and room echo using
the built-in system model. Nothing is downloaded or uploaded.

```sh
illume isolate input.mov clean.wav
illume isolate input.mov clean.wav 80
```

Here `input.mov` is the source movie and `clean.wav` is the new audio file. The
optional strength from `0` to `100` controls how strongly noise is reduced
(lower values keep more room sound). The output is centered stereo and also
removes music. Listen for missing words before exporting.

### Mix two microphones (`illume voices`)

When a stereo recording carries one microphone per channel, average both
channels into a centered 24-bit stereo WAV:

```sh
illume voices input.mov centered.wav
```

Here `input.mov` is the stereo recording and `centered.wav` is the new WAV
file. Listen carefully for phase cancellation before delivery.

### Attach cleaned audio to clips

Set `"soundtrack": "clean.wav"` (or `"centered.wav"`) on every clip in `clips`
that uses `input.mov`. Illume applies each clip's `start` and `end` to the
external audio file as well, so the audio file must align with the start of the
video and cover every cut.

## Find pauses

Detect long silent pauses in an exported movie and generate a draft recipe that
cuts them out:

```sh
illume pauses input.mov cuts.json
illume pauses input.mov cuts.json -50 1 0.66
```

Here `input.mov` is the movie to scan (use a constant-frame-rate export) and
`cuts.json` is the new recipe written next to the movie. Illume never modifies
`input.mov`.

| Argument | Default | Meaning |
| --- | --- | --- |
| `thresholdDB` | `-50` | RMS silence threshold in dBFS. |
| `minimumSeconds` | `1` | Shortest pause duration to consider cutting, in seconds. |
| `retainedSeconds` | `0.66` | Amount of each detected pause to keep, in seconds. |

How pause cutting works:

- Illume skips the first and last 1.5 seconds of the movie.
- It looks for cut points between visually similar frames and leaves a pause
  untouched when the picture changes too much across the gap.
- It adds 12 ms audio fades at each cut.
- Preview or listen to `cuts.json` before rendering (`illume cuts.json short.mov`
  to write a new movie `short.mov`): low volume does not always mean no speech,
  and a pause may be intentional. Rendering re-encodes the video and keeps any
  titles or captions already baked into `input.mov`.

## Convert a movie

Shrink a movie to HEVC without writing a recipe:

```sh
illume convert input.mov smaller.mp4 720
illume convert input.mov smaller.mp4 1080 0.65
```

Here `input.mov` is the source movie and `smaller.mp4` is the new output file. The
output can be `.mp4` or `.mov`.

| Argument | Values | Meaning |
| --- | --- | --- |
| Size | `720` or `1080` | `720` fits within 1280 × 720, or 720 × 1280 when upright. `1080` fits within 1920 × 1080, or 1080 × 1920 when upright. Smaller sources keep their size. |
| Quality | Above `0`, up to `1` (optional, default `0.6`) | HEVC encoder quality. Higher values look better and make larger files. |

- AAC audio is copied unchanged; other audio formats are converted to stereo
  AAC.
- HDR and 10-bit color are preserved.
- MKV and WebM files are not supported.
