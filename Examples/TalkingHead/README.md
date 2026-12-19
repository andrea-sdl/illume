# Talking head styles

Place a landscape clip of at least five seconds named `input.mov` in this directory.
Run `illume social.json social.mov` and `illume reel.json reel.mov`.
The title and caption text are placeholders. Replace the three word intervals
with reviewed speech times. Times are seconds on the final timeline.

* Social uses the system serif on the right, one word per line, with a thin rule.
  The gradient darkens only the right edge. Semibold outlined captions span up to
  66% of the width. The current word is soft gold.
* Reel uses a centered serif title below the face, a lower gradient and a caption
  band up to 76% wide. Use the upper style for the first of two lines.
  The sample places the subject 32% across the source. Replace `focus.json` with horizontal face centers sampled at 5 Hz or remove `focus` to center the crop.
* Both titles start fully visible, rise from 2.6 s and disappear at 3.5 s.
  The gradient clears at 4.2 s. The video stays sharp. Render overlays after tone mapping.
  These examples use Illume's outline and system fonts. They approximate the older
  shadow and font metrics. They do not transcribe speech or apply stabilization.

## Try a feedback round

Use a fresh copy of this folder and a five-second or longer landscape
`input.mov`. Start with the [example notes](feedback.json) or create your own
with N and Return. The copy command preserves an existing notes file.

```sh
cp -n feedback.json reel.json.notes.json
illume preview reel.json 1.25
illume notes reel.json
illume preview reel.json 1.25 '{"index":1,"remove":true}'
illume preview reel.json 1.25
```

The first note asks to hide “First steps” while keeping the captions.
The second protects the pause from 2.0 to 3.5 seconds. Compare the preview
with and without the title. No video is exported. To keep the change,
copy the recipe to a new name in this folder and add `"enabled":false` to
the title layer. Preview the new recipe and check that the caption remains.
Notes stay with the reviewed file. Use the original notes for comparison.
