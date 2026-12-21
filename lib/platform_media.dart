import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:media_kit/media_kit.dart';

import 'model.dart';
import 'media_bridge.dart';
import 'compositor.dart';
import 'media_frames.dart';
import 'audio_mixer.dart';
export 'media_bridge.dart';
export 'compositor.dart' show paintStill, paintFrame, VisualFrame;

class AudioEngine {
  final Player player = Player();
  Future<int> positionUs() async {
    final native = player.platform;
    if (native is NativePlayer) {
      final seconds = double.tryParse(await native.getProperty('time-pos'));
      if (seconds != null) return (seconds * 1000000).round();
    }
    return player.state.position.inMicroseconds;
  }

  Future<int> open(String path) async {
    await player.open(Media(path), play: false);
    if (player.state.duration > Duration.zero) {
      return player.state.duration.inMicroseconds;
    }
    final value = await player.stream.duration
        .firstWhere((d) => d > Duration.zero)
        .timeout(
          const Duration(seconds: 20),
          onTimeout: () =>
              throw const FormatException('Не удалось декодировать аудио'),
        );
    return value.inMicroseconds;
  }
}

Future<ui.Image> decodeStill(String path) async {
  final bytes = await File(path).readAsBytes();
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

final previewImages = PreviewImageCache();

class PreviewImageCache {
  final _images = <String, ui.Image>{};
  final _pending = <String, Future<ui.Image>>{};
  ui.Image? peek(String path) => _images[path];
  Future<ui.Image> load(String path) async {
    final cached = _images[path];
    if (cached != null) return cached;
    final pending = _pending[path];
    if (pending != null) return pending;
    final task = _decode(path);
    _pending[path] = task;
    try {
      final image = await task;
      _images[path] = image;
      // Bounded to 16 screen-resolution images; active widgets own clones.
      while (_images.length > 16) {
        final first = _images.keys.first;
        _images.remove(first)!.dispose();
      }
      return image;
    } finally {
      _pending.remove(path);
    }
  }

  Future<ui.Image> _decode(String path) async {
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final factor = math.min(
        1.0,
        1920 / math.max(descriptor.width, descriptor.height),
      );
      final codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * factor).round()),
        targetHeight: math.max(1, (descriptor.height * factor).round()),
      );
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  Future<void> prepare(Iterable<String> paths) async {
    for (final path in paths.toSet().take(16)) {
      await load(path);
    }
  }
}

Future<void> renderStill(
  Still still,
  String path,
  int width,
  int height,
) async {
  final image = await decodeStill(still.path);
  final recorder = ui.PictureRecorder();
  paintStill(
    ui.Canvas(recorder),
    ui.Size(width.toDouble(), height.toDouble()),
    image,
    still,
  );
  final picture = recorder.endRecording();
  final output = await picture.toImage(width, height);
  try {
    final bytes = await output.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) throw StateError('Не удалось подготовить изображение');
    await File(path).writeAsBytes(bytes.buffer.asUint8List());
  } finally {
    image.dispose();
    picture.dispose();
    output.dispose();
  }
}

Future<List<double>> waveform(
  String path,
  int durationUs, {
  int bins = 2000,
}) async {
  if (Platform.isAndroid) {
    final values = await nativeMedia.invokeListMethod<num>('waveform', {
      'path': path,
      'durationUs': durationUs,
      'bins': bins,
    });
    return values!.map((e) => e.toDouble()).toList();
  }
  // Bounded output: 1200 signed 16-bit samples per second, aggregated into 2000 bins.
  final process = await Process.start(mediaTool('ffmpeg'), [
    '-v',
    'error',
    '-i',
    path,
    '-vn',
    '-ac',
    '1',
    '-ar',
    '1200',
    '-f',
    's16le',
    'pipe:1',
  ]);
  final error = process.stderr.transform(utf8.decoder).join();
  final peaks = List<double>.filled(bins, 0);
  final count = math.max(1, (durationUs * 1200 / 1000000).ceil());
  var sample = 0;
  int? low;
  await for (final chunk in process.stdout) {
    for (final b in chunk) {
      if (low == null) {
        low = b;
        continue;
      }
      var value = low | (b << 8);
      low = null;
      if (value >= 32768) value -= 65536;
      final index = math.min(bins - 1, sample++ * bins ~/ count);
      peaks[index] = math.max(peaks[index], value.abs() / 32768);
    }
  }
  if (await process.exitCode != 0) {
    throw FormatException('Ошибка звуковой волны: ${await error}');
  }
  return peaks;
}

class ExportCancelled implements Exception {
  @override
  String toString() => 'Экспорт отменён';
}

class VideoExporter {
  Process? _process;
  bool _cancelled = false;
  bool _running = false;
  void cancel() {
    _cancelled = true;
    _process?.kill();
    if (Platform.isAndroid) unawaited(nativeMedia.invokeMethod('cancel'));
  }

  void _check() {
    if (_cancelled) throw ExportCancelled();
  }

  // Matching nominal rates alone do not rule out a missing or delayed frame.
  // Read only packet timestamps, allowing for H.264 decode order (B frames).
  Future<bool> _regularVideo(String path, int fps, int durationUs) async {
    _check();
    final count = (durationUs * fps + 999999) ~/ 1000000;
    final probe = await Process.start(mediaTool('ffprobe'), [
      '-v',
      'error',
      '-select_streams',
      'v:0',
      '-read_intervals',
      '%+#${count + 32}',
      '-show_entries',
      'packet=pts_time',
      '-of',
      'csv=p=0',
      path,
    ]);
    _process = probe;
    final errors = probe.stderr.drain<void>();
    final pending = <int>{};
    var next = 0;
    try {
      _check();
      await for (final line
          in probe.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        final time = double.tryParse(line);
        if (time == null || !time.isFinite) return false;
        final frame = (time * fps).round();
        if ((time - frame / fps).abs() > .000001 ||
            frame < next ||
            !pending.add(frame) ||
            pending.length > 32) {
          return false;
        }
        while (pending.remove(next)) {
          next++;
        }
      }
      return await probe.exitCode == 0 && next >= count;
    } finally {
      probe.kill();
      await probe.exitCode;
      await errors;
      _process = null;
      _check();
    }
  }

  Future<void> _run(
    List<String> args,
    void Function(double)? onProgress,
    int frames, {
    Future<void> Function(IOSink)? writeFrames,
  }) async {
    _check();
    final proc = await Process.start(mediaTool('ffmpeg'), [
      '-hide_banner',
      '-loglevel',
      'error',
      '-nostdin',
      '-y',
      ...args,
      '-progress',
      'pipe:1',
    ]);
    _process = proc;
    var errors = '';
    final errorDone = proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach((s) {
          errors = (errors + s);
          if (errors.length > 12000) {
            errors = errors.substring(errors.length - 12000);
          }
        });
    final progressDone = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          if (line.startsWith('frame=')) {
            final frame = int.tryParse(line.substring(6).trim()) ?? 0;
            onProgress?.call((frame / math.max(1, frames)).clamp(0, 1));
          }
        });
    // A failed encoder can close the pipe before the next write or close().
    proc.stdin.done.ignore();
    try {
      _check();
      if (writeFrames != null) {
        try {
          await writeFrames(proc.stdin);
          await proc.stdin.close();
        } on IOException {
          _check();
          // Close the input on a source error too, so FFmpeg can finish.
          await proc.stdin.close().catchError((Object _) {});
          if (await proc.exitCode == 0) rethrow;
        }
      }
      final code = await proc.exitCode;
      await Future.wait([errorDone, progressDone]);
      _check();
      if (code != 0) throw StateError('FFmpeg: $errors');
    } catch (_) {
      proc.kill();
      proc.stdin.close().ignore();
      await proc.exitCode;
      _check();
      rethrow;
    } finally {
      _process = null;
    }
  }

  Future<void> _renderFrames(
    Project p,
    ui.ImageByteFormat format,
    Future<void> Function(int, Uint8List) emit,
  ) async {
    final rate = p.frameRate;
    final source = MediaFrameSource(maxDimension: math.max(p.width, p.height));
    final schedule = p.segments;
    bool transition(EffectInstance e) =>
        e.enabled && effectCategories['Transitions']!.contains(e.type);
    final globalTransition =
        p.globalEffectsEnabled &&
        p.globalEffects.any((l) => l.enabled && l.effects.any(transition));
    var segmentIndex = 0;
    ui.Image? previousImage;
    Still? previousItem;
    var previousSegment = -1;
    final previousSource = MediaFrameSource(
      maxDimension: math.max(p.width, p.height),
    );
    final overlaySources = <String, MediaFrameSource>{};
    try {
      for (var frame = 0; frame < p.totalFrames; frame++) {
        _check();
        while (segmentIndex + 1 < schedule.length &&
            schedule[segmentIndex + 1].startFrame <= frame) {
          segmentIndex++;
        }
        final segment = schedule[segmentIndex],
            item = p.images[segment.imageIndex];
        final localUs =
            ((frame - segment.startFrame) * 1000000 + rate - 1) ~/ rate;
        final sourceUs = p.startUs + frame * 1000000 ~/ rate;
        if (previousSegment != segmentIndex) {
          previousSegment = segmentIndex;
          previousImage?.dispose();
          previousImage = null;
          previousItem = null;
          if (segmentIndex > 0 &&
              (globalTransition || item.effectStack.any(transition))) {
            final prev = schedule[segmentIndex - 1];
            previousItem = p.images[prev.imageIndex];
            previousImage = await previousSource.frame(
              previousItem,
              (prev.frameCount - 1) * 1000000 ~/ rate,
            );
          }
        }
        final image = await source.frame(item, localUs);
        final active = p.visualClips.where((c) => c.activeAt(sourceUs)).toList()
          ..sort((a, b) => a.track.compareTo(b.track));
        final overlayFrames = <VisualFrame>[];
        for (final c in active) {
          final decoder = overlaySources.putIfAbsent(
            c.id,
            () => MediaFrameSource(maxDimension: math.max(p.width, p.height)),
          );
          overlayFrames.add(
            VisualFrame(
              c.media,
              await decoder.frame(c.media, sourceUs - c.startUs),
              sourceUs - c.startUs,
              c.opacity,
            ),
          );
        }
        for (final id
            in overlaySources.keys
                .where((id) => !active.any((c) => c.id == id))
                .toList()) {
          await overlaySources.remove(id)!.dispose();
        }
        final recorder = ui.PictureRecorder();
        paintFrame(
          ui.Canvas(recorder),
          ui.Size(p.width.toDouble(), p.height.toDouble()),
          image,
          item,
          localUs: localUs,
          sourceUs: sourceUs,
          captions: p.captions,
          referenceWidth: p.width.toDouble(),
          project: p,
          previousImage: previousImage,
          previousItem: previousItem,
          overlays: overlayFrames,
        );
        final picture = recorder.endRecording();
        final output = await picture.toImage(p.width, p.height);
        try {
          final data = await output.toByteData(format: format);
          if (data == null) throw StateError('Не удалось подготовить кадр');
          await emit(frame, Uint8List.sublistView(data));
        } finally {
          image.dispose();
          picture.dispose();
          output.dispose();
          for (final overlay in overlayFrames) {
            overlay.image.dispose();
          }
        }
      }
    } finally {
      await source.dispose();
      previousImage?.dispose();
      await previousSource.dispose();
      for (final decoder in overlaySources.values) {
        await decoder.dispose();
      }
    }
  }

  Future<void> export(
    Project p,
    String destination,
    void Function(double) progress,
  ) async {
    if (_running) throw StateError('Экспорт уже выполняется');
    _running = true;
    _cancelled = false;
    Directory? temp;
    try {
      p.validate();
      final rate = p.frameRate;
      if (p.audio == null || p.images.isEmpty || p.totalFrames <= 0) {
        throw StateError('Добавьте музыку и изображения');
      }
      temp = await Directory.systemTemp.createTemp('tiger_render_');
      var inputAudio = p.audio!, audioStart = p.startUs;
      if (p.audioClips.isNotEmpty || p.musicVolume != 1 || p.soundVolume != 1) {
        inputAudio = await prepareAudioMix(
          p,
          temp,
          (v) => progress(v * .05),
          () => _cancelled,
        );
        audioStart = 0;
      }
      final staged = '${temp.path}/result.mp4';
      final inputs = <({String path, int frames})>[];
      final animated = p.needsFrameRendering;
      if (animated && Platform.isAndroid) {
        await _renderFrames(p, ui.ImageByteFormat.png, (frame, bytes) async {
          final path =
              '${temp!.path}/frame_${frame.toString().padLeft(8, '0')}.png';
          await File(path).writeAsBytes(bytes);
          inputs.add((path: path, frames: 1));
          progress(.65 * (frame + 1) / p.totalFrames);
        });
      } else if (!animated) {
        final frames = <int, String>{};
        final segments = p.segments;
        final count = segments.map((s) => s.imageIndex).toSet().length;
        for (final segment in segments) {
          final i = segment.imageIndex;
          if (!frames.containsKey(i)) {
            _check();
            final path = '${temp.path}/still_$i.png';
            await renderStill(p.images[i], path, p.width, p.height);
            frames[i] = path;
            progress(.05 + .05 * frames.length / count);
          }
          inputs.add((path: frames[i]!, frames: segment.frameCount));
        }
      }
      if (Platform.isAndroid) {
        await nativeMedia.invokeMethod('startExport', {
          'audio': inputAudio,
          'startUs': audioStart,
          'durationUs': p.totalFrames * 1000000 ~/ rate,
          'fps': rate,
          'videoBitrate':
              (p.width *
                      p.height *
                      rate *
                      (p.videoCrf <= 16
                          ? 0.18
                          : p.videoCrf <= 22
                          ? 0.12
                          : 0.07))
                  .round()
                  .clamp(500000, 50000000),
          'width': p.width,
          'height': p.height,
          'output': staged,
          'segments': [
            for (final input in inputs)
              {'path': input.path, 'frames': input.frames},
          ],
        });
        while (true) {
          _check();
          final state = await nativeMedia.invokeMapMethod<String, dynamic>(
            'exportStatus',
          );
          if (state?['error'] != null) {
            throw StateError(state!['error'] as String);
          }
          progress(
            (animated ? .65 : .1) +
                (animated ? .3 : .85) *
                    ((state?['progress'] as num?)?.toDouble() ?? 0),
          );
          if (state?['done'] == true) break;
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      } else {
        final video = <String>[];
        String? filter;
        Future<void> Function(IOSink)? writeFrames;
        if (p.canRenderVideoDirectly) {
          final path = p.images.single.path;
          final info = await inspectMedia(path);
          final duration = p.endUs - p.startUs;
          if (info.width >= p.width &&
              info.width * p.height == info.height * p.width &&
              info.durationUs >= duration &&
              info.directFps != null &&
              await _regularVideo(path, info.directFps!, duration)) {
            // Same 30 fps sampling grid as MediaFrameSource. Round the
            // next frame's timestamp up when resampling to the project rate.
            video.addAll(['-xerror', '-i', path]);
            filter =
                'fps=30:eof_action=pass,scale=${p.width}:${p.height},'
                'format=rgba,setsar=1,fps=$rate:round=up:eof_action=pass';
          }
        }
        if (!animated) {
          // Generated filenames only. Use frame-aligned cumulative endpoints
          // so rounding a long sequence of short cuts never shifts a marker.
          final list = File('${temp.path}/stills.ffconcat');
          final timeline = StringBuffer('ffconcat version 1.0\n');
          var frame = 0, start = 0;
          for (final input in inputs) {
            frame += input.frames;
            final end = frame * 1000000 ~/ rate;
            timeline.writeln("file '${input.path.split('/').last}'");
            timeline.writeln('option framerate $rate');
            timeline.writeln('duration ${end - start}us');
            start = end;
          }
          // The fps filter needs a following timestamp to hold the last still.
          timeline.writeln("file '${inputs.last.path.split('/').last}'");
          timeline.writeln('option framerate $rate');
          await list.writeAsString(timeline.toString());
          video.addAll(['-f', 'concat', '-safe', '0', '-i', list.path]);
          filter = 'fps=$rate:round=near';
        } else if (video.isEmpty) {
          video.addAll([
            '-f',
            'rawvideo',
            '-pixel_format',
            'rgba',
            '-video_size',
            '${p.width}x${p.height}',
            '-framerate',
            '$rate',
            '-i',
            'pipe:0',
          ]);
          writeFrames = (sink) => _renderFrames(p, ui.ImageByteFormat.rawRgba, (
            frame,
            bytes,
          ) async {
            // Bound memory even when the encoder is slower than the canvas.
            sink.add(bytes);
            await sink.flush();
            progress(.05 + .9 * (frame + 1) / p.totalFrames);
          });
        }
        await _run(
          [
            ...video,
            '-ss',
            '${audioStart / 1000000}',
            '-i',
            inputAudio,
            '-map',
            '0:v:0',
            '-map',
            '1:a:0',
            if (filter != null) ...['-vf', filter],
            '-c:v',
            'libx264',
            '-preset',
            'veryfast',
            '-crf',
            '${p.videoCrf}',
            '-pix_fmt',
            'yuv420p',
            '-c:a',
            'aac',
            '-b:a',
            '192k',
            '-af',
            'apad',
            '-t',
            '${p.totalFrames / rate}',
            '-movflags',
            '+faststart',
            staged,
          ],
          writeFrames == null ? (v) => progress(.1 + .85 * v) : null,
          p.totalFrames,
          writeFrames: writeFrames,
        );
        await validateVideo(
          staged,
          p.totalFrames / rate,
          frames: p.totalFrames,
        );
      }
      _check();
      if (!await File(staged).exists() || await File(staged).length() < 100) {
        throw StateError('Экспорт не создал видео');
      }
      progress(0.98);
      if (Platform.isAndroid) {
        final uri = await nativeMedia.invokeMethod<String>('saveVideo', {
          'path': staged,
          'name': destination,
        });
        if (uri == null) throw ExportCancelled();
      } else {
        final pending = File('$destination.tve-pending');
        try {
          await File(staged).copy(pending.path);
          _check();
          final out = File(destination),
              previous = File('$destination.previous');
          // This short metadata commit cannot interleave with cancellation.
          if (previous.existsSync()) previous.deleteSync();
          final existed = out.existsSync();
          if (existed) out.renameSync(previous.path);
          try {
            pending.renameSync(destination);
          } catch (_) {
            if (existed && previous.existsSync() && !out.existsSync()) {
              previous.renameSync(destination);
            }
            rethrow;
          }
        } finally {
          if (await pending.exists()) await pending.delete();
        }
      }
      progress(1);
    } on AudioMixCancelled {
      throw ExportCancelled();
    } finally {
      _running = false;
      _process = null;
      if (temp != null && await temp.exists()) {
        await temp.delete(recursive: true);
      }
    }
  }
}

Future<void> validateVideo(String path, double seconds, {int? frames}) async {
  final result = await Process.run(mediaTool('ffprobe'), [
    '-v',
    'error',
    '-show_streams',
    '-show_format',
    '-of',
    'json',
    path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('Не удалось проверить экспортированный файл');
  }
  final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
  final streams = json['streams'] as List;
  if (!streams.any(
        (s) =>
            s['codec_name'] == 'h264' &&
            (frames == null || s['nb_frames'] == '$frames'),
      ) ||
      !streams.any((s) => s['codec_name'] == 'aac') ||
      ((double.tryParse(json['format']['duration'] as String) ?? 0) - seconds)
              .abs() >
          0.15) {
    throw StateError('Видео не прошло проверку H.264/AAC/продолжительности');
  }
}
