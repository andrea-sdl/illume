# Contributing

Use a current Xcode and run `./check.sh` before you push. It builds Illume and
runs the unit, command-line and MCP checks.
Keep changes focused. Add tests for behavior and document recipe changes.
`illume guide` is built from `docs/recipes.md`, `docs/review.md` and
`skills/illume/SKILL.md`, through the links in `Sources/illume/Guide`.
Use synthetic or redistributable fixtures. Never submit private video,
transcripts, local paths, credentials or proprietary LUTs.

## While you work

Use debug builds between edits. They recompile only what changed, while a release
build recompiles a whole module each time.

```sh
swift build                          # then run .build/debug/illume
swift test --filter TimelineTests    # the tests for the code you changed
```

Avoid switching between `swift test -c release` and `swift build -c release` by hand.
They use different compiler flags in the same folder, so each one rebuilds everything
the other built. When the change is finished, run `./check.sh`, which tests the release
build. Use the release build to measure speed too: motion analysis is slower in debug.

## Hardware checks

For the hardware suite, install FFmpeg with ffprobe and use a Mac with Metal
and supported motion APIs. FFmpeg is an independent test and comparison tool.

```sh
./check.sh --media stereo.mov
python3 verify-hlg.py input-hlg.mov
python3 verify-main10.py .build/release/illume intro-sdr.mp4 sample-pq.mp4 signal.cube
```

`--media` adds the audio, overlay and motion checks. With a stereo movie it also
opens the review window, which stays open, and plays one second of sound. Keep the
screen unlocked.

The last two checks need Python 3.12 or newer. Use a 30 fps HLG clip of at least
15 seconds, a 16:9 PQ sample, an SDR intro and a signal-domain PQ conversion cube.
Check real dialogue, cut points, captions, review notes and highlights visually and
by listening.

Report issues with the exact command, macOS version, hardware and a small
reproducible example. For security reports follow [SECURITY.md](SECURITY.md).

## Where the checks run

- **Your Mac:** `./check.sh` before each push, with `--media` before a release.
- **GitHub Actions:** `./check.sh` on macOS 26 for each pull request, push to `main`
  and version tag.

## Releasing from main

Update the CLI version and changelog, run the checks, sign the source commit
and tag, then pin the tap formula to that tag and revision in a follow-up
commit. Keep the tag immutable. Verify the source checksum, install from a
clean tap, run brew test, check upgrade and uninstall, then publish the release.
Distribute source with any binaries. Sign and notarize prebuilt downloads
before distributing them outside Homebrew.

### Publish the bottle

Pin the formula on a branch and delete any `bottle do` block, which points to the
previous version. Push the branch. The Bottle workflow builds the bottle on
macOS 26, then installs and tests it with Xcode hidden. When it passes, run
the following with the new version. Use a new directory for the download.

```sh
version=0.3.2
gh run list --workflow bottle.yml --branch "$(git branch --show-current)"
gh run download RUN_ID --name bottle --dir bottle
gh release create "v$version" --verify-tag --title "Illume $version" bottle/*.tar.gz
```

Copy the `bottle do` block from the workflow log into Formula/illume.rb after
`license`. Commit it and merge the branch. Merge only after the release is up,
because Homebrew does not fall back to a source build when a download fails.
Never replace a published bottle. Its checksum is in the formula.
