import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'ai_service.dart';
import 'document.dart';
import 'remote_ai_service.dart';

/// Voice memos are AAC in an MP4 (.m4a) container on every platform.
const voiceMemoMimeType = 'audio/mp4';
const maxVoiceMemoLength = Duration(minutes: 10);

/// Upper limit for a spoken AI command (§7.2).
const maxVoiceCommandLength = Duration(seconds: 60);
const voiceMemoSize = Size(220, 56);

String formatMemoDuration(Duration d) =>
    '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

/// Records voice memos on the device. No network or AI is involved.
abstract class VoiceRecorder {
  /// Asks for microphone permission where the platform requires it.
  Future<bool> hasPermission();
  Future<void> start();

  /// Stops and returns the recorded audio.
  Future<Uint8List> stop();
  Future<void> cancel();
  Future<void> dispose();
}

class PlatformVoiceRecorder implements VoiceRecorder {
  final AudioRecorder _recorder = AudioRecorder();
  File? _file;

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start() async {
    final file = await _tempFile('rec-${newId()}');
    _file = file;
    await _recorder.start(
      // Media Foundation's AAC encoder (Windows) only accepts 44.1/48 kHz
      // and 96–192 kbps.
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 96000,
        sampleRate: 44100,
        numChannels: 1,
      ),
      path: file.path,
    );
  }

  @override
  Future<Uint8List> stop() async {
    final path = await _recorder.stop();
    final file = path == null ? _file : File(path);
    _file = null;
    if (file == null) throw const FormatException('録音データがありません。');
    try {
      return await file.readAsBytes();
    } finally {
      await _delete(file);
    }
  }

  @override
  Future<void> cancel() async {
    await _recorder.cancel();
    final file = _file;
    _file = null;
    if (file != null) await _delete(file);
  }

  @override
  Future<void> dispose() => _recorder.dispose();
}

abstract class VoicePlayer {
  Stream<void> get onComplete;
  Future<void> play(String id, Uint8List audio);
  Future<void> stop();
  Future<void> dispose();
}

class PlatformVoicePlayer implements VoicePlayer {
  final AudioPlayer _player = AudioPlayer();
  File? _file;

  @override
  Stream<void> get onComplete => _player.onPlayerComplete;

  @override
  Future<void> play(String id, Uint8List audio) async {
    await _player.stop();
    final previous = _file;
    if (previous != null) await _delete(previous);
    final file = await _tempFile('play-${newId()}');
    await file.writeAsBytes(audio, flush: true);
    _file = file;
    await _player.play(
      DeviceFileSource(file.path, mimeType: voiceMemoMimeType),
    );
  }

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> dispose() async {
    await _player.dispose();
    final file = _file;
    _file = null;
    if (file != null) await _delete(file);
  }
}

Future<File> _tempFile(String name) async {
  final temp = await getTemporaryDirectory();
  final dir = Directory('${temp.path}${Platform.pathSeparator}ideaboard_audio');
  await dir.create(recursive: true);
  return File('${dir.path}${Platform.pathSeparator}$name.m4a');
}

Future<void> _delete(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Temporary files are cleaned up by the OS eventually.
  }
}

/// Builds the board card for a recorded memo centred at [center].
BoardObject voiceMemoObject({
  required Uint8List audio,
  required Duration length,
  required Offset center,
  required String layerId,
}) => BoardObject(
  id: newId(),
  kind: ObjectKind.audio,
  bounds: Rect.fromCenter(
    center: center,
    width: voiceMemoSize.width,
    height: voiceMemoSize.height,
  ),
  layerId: layerId,
  color: 0xff4f5bd5,
  width: 1.5,
  fillColor: 0xffeef0ff,
  text: '音声メモ ${formatMemoDuration(length)}',
  data: base64Encode(audio),
);

/// Text object placed next to [audio] that keeps a reference to it.
BoardObject transcriptObject(BoardObject audio, String text, int color) {
  const width = 320.0;
  const fontSize = 16.0;
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: const TextStyle(fontSize: fontSize),
    ),
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: width);
  final height = painter.height + 8;
  final textWidth = painter.width;
  painter.dispose();
  return BoardObject(
    id: newId(),
    kind: ObjectKind.text,
    bounds: Rect.fromLTWH(
      audio.bounds.right + 16,
      audio.bounds.top,
      math.max(40, math.min(width, textWidth) + 8),
      height,
    ),
    layerId: audio.layerId,
    text: text,
    width: fontSize,
    color: color,
    sourceIds: [audio.id],
  );
}

/// Asks before sending [audio] to [transcriber], shows progress and lets the
/// user edit the transcript. Returns null when cancelled or discarded.
Future<String?> showTranscriptionDialog(
  BuildContext context, {
  required AudioTranscriber transcriber,
  required String memoLabel,
  required Uint8List audio,
  String title = '文字起こし',
  String applyLabel = 'ボードに追加',
}) => showDialog<String>(
  context: context,
  barrierDismissible: false,
  builder: (context) => _TranscriptionDialog(
    transcriber: transcriber,
    memoLabel: memoLabel,
    audio: audio,
    title: title,
    applyLabel: applyLabel,
  ),
);

enum _Step { confirm, running, review }

class _TranscriptionDialog extends StatefulWidget {
  const _TranscriptionDialog({
    required this.transcriber,
    required this.memoLabel,
    required this.audio,
    required this.title,
    required this.applyLabel,
  });
  final AudioTranscriber transcriber;
  final String memoLabel;
  final Uint8List audio;
  final String title;
  final String applyLabel;

  @override
  State<_TranscriptionDialog> createState() => _TranscriptionDialogState();
}

class _TranscriptionDialogState extends State<_TranscriptionDialog> {
  final _text = TextEditingController();
  _Step _step = _Step.confirm;
  AICancellation? _cancellation;
  String? _error;

  @override
  void dispose() {
    _cancellation?.cancel();
    _text.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final cancellation = AICancellation();
    setState(() {
      _cancellation = cancellation;
      _step = _Step.running;
      _error = null;
    });
    try {
      final text = await widget.transcriber.transcribe(
        widget.audio,
        mimeType: voiceMemoMimeType,
        cancellation: cancellation,
      );
      if (!mounted || cancellation.isCancelled) return;
      if (text.isEmpty) {
        setState(() {
          _error = '音声から文字を認識できませんでした。';
          _step = _Step.confirm;
        });
        return;
      }
      _text.text = text;
      setState(() => _step = _Step.review);
    } on AIServiceException catch (error) {
      if (!mounted || cancellation.isCancelled) return;
      setState(() {
        _error = error.message;
        _step = _Step.confirm;
      });
    } on StateError {
      // Cancelled by the user.
      if (mounted && !cancellation.isCancelled) {
        setState(() => _step = _Step.confirm);
      }
    } on Exception catch (error) {
      if (!mounted || cancellation.isCancelled) return;
      setState(() {
        _error = '文字起こしに失敗しました: $error';
        _step = _Step.confirm;
      });
    }
  }

  void _cancel() {
    _cancellation?.cancel();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final kb = (widget.audio.length / 1024).ceil();
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 420,
        child: switch (_step) {
          _Step.confirm => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('送信先: ${widget.transcriber.displayName}'),
              const SizedBox(height: 4),
              Text('送信する内容: 「${widget.memoLabel}」の音声のみ（$kb KB）'),
              const SizedBox(height: 8),
              const Text(
                'ボード上の他の内容は送信しません。結果は確認・編集してからボードに追加します。',
                style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  key: const ValueKey('transcription-error'),
                  style: const TextStyle(color: Color(0xffc62828)),
                ),
              ],
            ],
          ),
          _Step.running => const Row(
            children: [
              SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 12),
              Expanded(child: Text('文字起こし中…')),
            ],
          ),
          _Step.review => TextField(
            key: const ValueKey('transcript-text'),
            controller: _text,
            minLines: 3,
            maxLines: 10,
            decoration: const InputDecoration(
              labelText: '文字起こし結果（編集できます）',
              border: OutlineInputBorder(),
            ),
          ),
        },
      ),
      actions: switch (_step) {
        _Step.confirm => [
          TextButton(onPressed: _cancel, child: const Text('キャンセル')),
          FilledButton(
            key: const ValueKey('transcription-send'),
            onPressed: _send,
            child: Text(_error == null ? '送信して文字起こし' : '再試行'),
          ),
        ],
        _Step.running => [
          TextButton(onPressed: _cancel, child: const Text('キャンセル')),
        ],
        _Step.review => [
          TextButton(onPressed: _cancel, child: const Text('破棄')),
          FilledButton(
            key: const ValueKey('transcription-apply'),
            onPressed: () {
              final text = _text.text.trim();
              if (text.isEmpty) return;
              Navigator.pop(context, text);
            },
            child: Text(widget.applyLabel),
          ),
        ],
      },
    );
  }
}
