# Faster Windows export implementation plan

> **For agentic workers:** Use superpowers:executing-plans for inline execution.

**Goal** Reduce elapsed time for one MP4 without lowering export settings.

**Architecture** Keep the existing timeline, compositor, audio mix and staged save. Feed one FFmpeg encoder from a still schedule, a compatible unedited clip or a bounded stream of composed pixels.

**Tech stack** Flutter 3.47.8, Dart 3.13.7, bundled FFmpeg and Inno Setup.

**Spec** [Project requirements](../../V3_SPEC_RU.md) and [Windows release policy](../../../AGENTS.md).

## Global constraints

Preserve H.264 CRF, AAC, trim, FPS, scene changes and Android Media3. Never change an active installation or export.

## Review focus

- One-frame cuts and a fractional final frame must survive.
- Effects, clips, titles and mixed sound must match preview.
- Incomplete sources must fail without overwriting existing output.
- Cancelling during a write must release the encoder and leave the destination untouched.
- The previous Windows build must be accepted without replacing runtime files.

### Task 1: Windows export

**Files** `lib/platform_media.dart`, `test/export_test.dart` and the existing media tests.

**Interface** Keep `VideoExporter.export(Project, String, void Function(double))`.

- [ ] Measure both demo projects, a full-frame clip and 80 cuts at 1080p30.
- [ ] Add regression checks for intermediate files, timing and failed writes. Run `flutter test test/export_test.dart` against the old exporter.
- [ ] Replace intermediate animated PNGs and per-cut MP4s on desktop. Keep the existing renderer for any visual edits.
- [ ] Run the same tests and measurements. Check frame counts, audio and sampled pixels with FFmpeg. Run the native v3 export test for transitions, titles, mixing and cancellation.
- [ ] Commit the exporter and regression checks.

### Task 2: Windows 3.0.2

**Files** `pubspec.yaml`, `lib/app_info.dart`, `installer/windows-update.iss`, `installer/windows.iss`, `tools/build-windows-update.ps1`, `tools/test-windows-update.ps1`, release notes and readme.

**Interface** Ship the tested exporter from Task 1 as 3.0.2+3007 with existing native libraries.

- [ ] Accept 3.0.1+3006 as well as both supported 3.0.0 builds in preflight and rollback.
- [ ] Run `flutter analyze`, `flutter test`, release tool tests and secret scan. Review changes and commit release inputs.
- [ ] Build a clean public update with `tools/build-windows-update.ps1`. Run `tools/test-windows-update.ps1` on isolated copies, including the 3.0.1 installation.
- [ ] Publish stable installer, source, provenance and SHA256SUMS. Check anonymous discovery and download with UpdateService for version 3.0.1.
