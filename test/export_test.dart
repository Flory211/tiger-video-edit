import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:tiger_video_edit/model.dart';
import 'package:tiger_video_edit/platform_media.dart';

Future<void> tone(String path) async {
  const rate = 44100, count = rate * 2;
  final b = ByteData(44 + count * 2);
  void tag(int at, String text) {
    for (var i = 0; i < text.length; i++) {
      b.setUint8(at + i, text.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, b.lengthInBytes - 8, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, count * 2, Endian.little);
  for (var i = 0; i < count; i++) {
    b.setInt16(44 + i * 2, (i % 100 < 50 ? 4000 : -4000), Endian.little);
  }
  await File(path).writeAsBytes(b.buffer.asUint8List());
}

Future<void> png(String path, ui.Color color) async {
  final r = ui.PictureRecorder();
  final c = ui.Canvas(r);
  c.drawColor(color, ui.BlendMode.src);
  final pic = r.endRecording();
  final image = await pic.toImage(64, 64);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  await File(path).writeAsBytes(bytes!.buffer.asUint8List());
  image.dispose();
  pic.dispose();
}

void main() {
  test('only an unedited video can bypass the canvas', () {
    const clip = Still(path: 'test.mp4', durationUs: 2000000);
    final p = Project(images: [clip], endUs: 1000000, durationUs: 2000000);
    expect(p.needsFrameRendering, isTrue);
    expect(p.canRenderVideoDirectly, isTrue);
    expect(
      p.copy(images: [clip.copy(scale: 1.5)]).canRenderVideoDirectly,
      isFalse,
    );
    expect(p.copy(images: [clip.copy(x: .1)]).canRenderVideoDirectly, isFalse);
    expect(
      p.copy(images: [clip.copy(sourceStartUs: 1)]).canRenderVideoDirectly,
      isFalse,
    );
    expect(
      p
          .copy(
            images: [
              clip.copy(effects: {'flash': .5}),
            ],
          )
          .canRenderVideoDirectly,
      isFalse,
    );
    expect(
      p
          .copy(markers: const [Marker(id: 'cut', timeUs: 500000)])
          .canRenderVideoDirectly,
      isFalse,
    );
    expect(
      p
          .copy(
            captions: const [
              Caption(id: 'title', text: 'a', startUs: 0, endUs: 1),
            ],
          )
          .canRenderVideoDirectly,
      isFalse,
    );
    expect(
      p.copy(images: [clip.copy(durationUs: 500000)]).canRenderVideoDirectly,
      isFalse,
    );
  });
  test('full-frame video respects audio trim, rate and exact end', () async {
    if (!Platform.isWindows) return;
    final dir = await Directory.systemTemp.createTemp('tiger_direct_');
    addTearDown(() => dir.delete(recursive: true));
    await tone('${dir.path}/music.wav');
    final path = '${dir.path}/clip.mp4';
    final generated = await Process.run(mediaTool('ffmpeg'), [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=red:s=854x480:r=30:d=0.5',
      '-f',
      'lavfi',
      '-i',
      'color=blue:s=854x480:r=30:d=0.5',
      '-filter_complex',
      '[0:v][1:v]concat=n=2:v=1:a=0',
      path,
    ]);
    expect(generated.exitCode, 0, reason: '${generated.stderr}');
    for (final rate in [24, 30, 60]) {
      final project = Project(
        audio: '${dir.path}/music.wav',
        durationUs: 2000000,
        startUs: 500000,
        endUs: 1499000,
        frameRate: rate,
        resolution: 480,
        images: [Still(path: path, durationUs: 1000000)],
      );
      final out = '${dir.path}/$rate.mp4';
      await VideoExporter().export(project, out, (_) {});
      final decoded = await Process.run(mediaTool('ffmpeg'), [
        '-v',
        'error',
        '-i',
        out,
        '-vf',
        'scale=1:1',
        '-pix_fmt',
        'rgb24',
        '-f',
        'rawvideo',
        'pipe:1',
      ], stdoutEncoding: null);
      expect(decoded.exitCode, 0, reason: '${decoded.stderr}');
      final bytes = decoded.stdout as List<int>;
      expect(bytes, hasLength(rate * 3));
      for (var i = 0; i < rate; i++) {
        expect(
          bytes[i * 3] > bytes[i * 3 + 2],
          i < rate ~/ 2,
          reason: '$rate fps, frame $i',
        );
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('a corrupt middle packet cannot replace an existing MP4', () async {
    if (!Platform.isWindows) return;
    final dir = await Directory.systemTemp.createTemp('tiger_bad_clip_');
    addTearDown(() => dir.delete(recursive: true));
    await tone('${dir.path}/music.wav');
    final path = '${dir.path}/clip.mp4';
    final result = await Process.run(mediaTool('ffmpeg'), [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=854x480:r=30:d=1',
      '-c:v',
      'libx264',
      '-g',
      '1',
      path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    final packets = await Process.run(mediaTool('ffprobe'), [
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-show_entries',
      'packet=pos',
      '-of',
      'csv=p=0',
      path,
    ]);
    expect(packets.exitCode, 0);
    final position = int.parse(
      (packets.stdout as String).split('\n')[15].trim(),
    );
    final bytes = await File(path).readAsBytes();
    bytes.fillRange(position, position + 4, 0);
    await File(path).writeAsBytes(bytes);
    final project = Project(
      audio: '${dir.path}/music.wav',
      durationUs: 2000000,
      endUs: 1000000,
      resolution: 480,
      images: [Still(path: path, durationUs: 1000000)],
    );
    final output = await File('${dir.path}/existing.mp4').writeAsString('keep');
    await expectLater(
      VideoExporter().export(project, output.path, (_) {}),
      throwsA(isA<StateError>()),
    );
    expect(await output.readAsString(), 'keep');
  }, timeout: const Timeout(Duration(minutes: 1)));
  for (final animated in [false, true]) {
    test(
      'bounded export scratch files, exact 60fps cuts (effects=$animated)',
      () async {
        if (!Platform.isWindows) return;
        final dir = await Directory.systemTemp.createTemp('tiger_cut_');
        addTearDown(() => dir.delete(recursive: true));
        final scratch = await dir.createTemp();
        await tone('${dir.path}/sound.wav');
        await png('${dir.path}/a.png', const ui.Color(0xffff0000));
        await png('${dir.path}/b.png', const ui.Color(0xff0000ff));
        final project = Project(
          audio: '${dir.path}/sound.wav',
          durationUs: 2000000,
          startUs: 100000,
          endUs: 300001,
          resolution: 480,
          frameRate: 60,
          images: [
            Still(
              path: '${dir.path}/a.png',
              effects: animated ? {'zoom': .2} : {},
            ),
            Still(path: '${dir.path}/b.png'),
          ],
          markers: const [
            Marker(id: '1', timeUs: 100001),
            Marker(id: '2', timeUs: 125000),
            Marker(id: '3', timeUs: 300000),
          ],
        );
        final path = '${dir.path}/cuts.mp4';
        var peak = 0;
        final progress = <double>[];
        await IOOverrides.runZoned(
          () => VideoExporter().export(project, path, (value) {
            progress.add(value);
            final files = scratch
                .listSync(recursive: true)
                .whereType<File>()
                .length;
            if (files > peak) peak = files;
          }),
          getSystemTempDirectory: () => scratch,
        );
        expect(scratch.listSync(), isEmpty);
        expect(progress, orderedEquals([...progress]..sort()));
        final decoded = await Process.run(mediaTool('ffmpeg'), [
          '-v',
          'error',
          '-i',
          path,
          '-vf',
          'scale=1:1',
          '-pix_fmt',
          'rgb24',
          '-f',
          'rawvideo',
          'pipe:1',
        ], stdoutEncoding: null);
        expect(decoded.exitCode, 0, reason: '${decoded.stderr}');
        final bytes = decoded.stdout as List<int>;
        expect(bytes, hasLength(13 * 3));
        for (var i = 0; i < 13; i++) {
          expect(
            bytes[i * 3 + 2] > bytes[i * 3],
            i == 1 || i == 12,
            reason: 'frame $i',
          );
        }
        // The final MP4, plus at most two prepared stills and a time list.
        expect(peak, lessThanOrEqualTo(animated ? 1 : 4));
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
  test(
    'failed encoder leaves existing video intact during frame export',
    () async {
      if (!Platform.isWindows) return;
      final dir = await Directory.systemTemp.createTemp('tiger_failure_');
      addTearDown(() => dir.delete(recursive: true));
      await png('${dir.path}/a.png', const ui.Color(0xff880011));
      final existing = await File('${dir.path}/out.mp4').writeAsString('keep');
      final project = Project(
        audio: '${dir.path}/missing.wav',
        durationUs: 1000000,
        endUs: 500000,
        resolution: 480,
        images: [
          Still(path: '${dir.path}/a.png', effects: const {'flash': .5}),
        ],
      );
      await expectLater(
        VideoExporter().export(project, existing.path, (_) {}),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FFmpeg'),
          ),
        ),
      );
      expect(await existing.readAsString(), 'keep');
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
  test('cancelled render preserves an existing destination', () async {
    if (!Platform.isWindows) return;
    final dir = await Directory.systemTemp.createTemp('leos_cancel');
    try {
      await tone('${dir.path}/sound.wav');
      await png('${dir.path}/A.png', const ui.Color(0xffff0000));
      final p = Project(
        audio: '${dir.path}/sound.wav',
        durationUs: 2000000,
        endUs: 2000000,
        images: [Still(path: '${dir.path}/A.png')],
      );
      final out = File('${dir.path}/out.mp4');
      await out.writeAsString('keep existing');
      final job = VideoExporter();
      await expectLater(
        job.export(p, out.path, (progress) {
          if (progress > 0.11) job.cancel();
        }),
        throwsA(isA<ExportCancelled>()),
      );
      expect(await out.readAsString(), 'keep existing');
      expect(await File('${out.path}.tve-pending').exists(), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
  TestWidgetsFlutterBinding.ensureInitialized();
  test('real MP4 contains H264 AAC and correct image boundary', () async {
    if (!Platform.isWindows) return;
    final dir = await Directory.systemTemp.createTemp('leos_тест_');
    try {
      await tone('${dir.path}/sound.wav');
      await png('${dir.path}/A.png', const ui.Color(0xffff0000));
      await png('${dir.path}/B.png', const ui.Color(0xff0000ff));
      final p = Project(
        audio: '${dir.path}/sound.wav',
        durationUs: 2000000,
        startUs: 200000,
        endUs: 1200000,
        images: [
          Still(path: '${dir.path}/A.png'),
          Still(path: '${dir.path}/B.png'),
        ],
        markers: [Marker(id: 'a', timeUs: 700001)],
      );
      final progress = <double>[];
      final out = '${dir.path}/результат.mp4';
      await VideoExporter().export(p, out, progress.add);
      expect(progress.last, 1);
      await validateVideo(out, 1);
      Future<List<int>> pixel(int frame) async {
        final result = await Process.run(mediaTool('ffmpeg'), [
          '-v',
          'error',
          '-i',
          out,
          '-vf',
          'select=eq(n\\,$frame),scale=1:1',
          '-frames:v',
          '1',
          '-f',
          'rawvideo',
          '-pix_fmt',
          'rgb24',
          'pipe:1',
        ], stdoutEncoding: null);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return result.stdout as List<int>;
      }

      final before = await pixel(15), after = await pixel(16);
      expect(before[0], greaterThan(before[2] + 100));
      expect(after[2], greaterThan(after[0] + 100));
      final bins = await waveform(p.audio!, p.durationUs);
      expect(bins.length, 2000);
      expect(bins.any((v) => v > 0), isTrue);
    } finally {
      await dir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
  test('missing or corrupt images fail without creating output', () async {
    final dir = await Directory.systemTemp.createTemp('leos_bad_');
    try {
      await tone('${dir.path}/sound.wav');
      final p = Project(
        audio: '${dir.path}/sound.wav',
        durationUs: 2000000,
        endUs: 1000000,
        images: [Still(path: '${dir.path}/missing.png')],
      );
      await expectLater(
        VideoExporter().export(p, '${dir.path}/out.mp4', (_) {}),
        throwsA(isA<FileSystemException>()),
      );
      await File('${dir.path}/missing.png').writeAsString('not an image');
      await expectLater(
        VideoExporter().export(p, '${dir.path}/out.mp4', (_) {}),
        throwsA(anything),
      );
      expect(await File('${dir.path}/out.mp4').exists(), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
