# Contributing

Use a current Xcode and run the checks below from the repository root.
Keep changes focused. Add tests for behavior and document recipe changes.
Use synthetic or redistributable fixtures. Never submit private video,
transcripts, local paths, credentials or proprietary LUTs.

```sh
swift build -c release
swift test -c release
python3 verify-cli.py .build/release/illume
python3 verify-mcp.py .build/release/illume
```

For the hardware suite, install FFmpeg with ffprobe and use a Mac with Metal
and supported motion APIs. FFmpeg is an independent test and comparison tool.

```sh
python3 verify-audio.py .build/release/illume
python3 verify-overlays.py .build/release/illume
python3 verify-motion.py .build/release/illume-stabilize
python3 verify-hlg.py input-hlg.mov
python3 verify-main10.py .build/release/illume intro-sdr.mp4 sample-pq.mp4 signal.cube
python3 verify-mcp.py .build/release/illume stereo.mov
```

Use Python 3.12 or newer for the media checks. Use a 30 fps HLG clip of at least 15 seconds, a 16:9 PQ sample, an SDR
intro and a signal-domain PQ conversion cube. The last command changes the
review window and plays one second of sound. Check real dialogue, cut points,
captions, review notes and highlights visually and by listening.

Report issues with the exact command, macOS version, hardware and a small
reproducible example. For security reports follow [SECURITY.md](SECURITY.md).

## Releasing from main

Update the CLI version and changelog, run the checks, sign the source commit
and tag, then pin the tap formula to that tag and revision in a follow-up
commit. Keep the tag immutable. Verify the source checksum, install from a
clean tap, run brew test, check upgrade and uninstall, then publish the release.
Distribute source with any binaries. Sign and notarize prebuilt downloads
before distributing them outside Homebrew.
