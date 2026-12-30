// 麥克風錄音介面與 WAV 封裝輔助（Windows / macOS 由 Rust 原生 cpal 收音，Linux 使用標準 arecord）
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// 統一麥克風錄音介面（回傳 16-bit 單聲道 WAV 位元組）
abstract class AiVoiceRecorder {
  /// 目前是否正在收音
  bool get isRecording;

  /// 開始收音
  Future<void> start();

  /// 停止收音並回傳 WAV 位元組
  Future<Uint8List> stop();

  /// 取消本次收音並清理資源
  Future<void> cancel();
}

/// 檢查位元組是否為有效的 RIFF/WAVE 標頭（至少 44 bytes）
bool isValidWavBytes(Uint8List bytes) {
  if (bytes.length < 44) return false;
  return bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x41 && // A
      bytes[10] == 0x56 && // V
      bytes[11] == 0x45; // E
}

/// 將 16-bit PCM 單聲道原始音訊封裝成標準 RIFF/WAVE 位元組
Uint8List buildPcm16MonoWav(Uint8List pcmBytes, {int sampleRate = 16000}) {
  const channels = 1;
  const bitsPerSample = 16;
  const blockAlign = channels * (bitsPerSample ~/ 8);
  final byteRate = sampleRate * blockAlign;
  final dataLen = pcmBytes.length;
  final out = Uint8List(44 + dataLen);
  final bd = ByteData.view(out.buffer);

  // RIFF chunk
  out.setRange(0, 4, [0x52, 0x49, 0x46, 0x46]); // RIFF
  bd.setUint32(4, 36 + dataLen, Endian.little);
  out.setRange(8, 12, [0x57, 0x41, 0x56, 0x45]); // WAVE
  // fmt subchunk
  out.setRange(12, 16, [0x66, 0x6D, 0x74, 0x20]); // "fmt "
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little); // PCM
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, byteRate, Endian.little);
  bd.setUint16(32, blockAlign, Endian.little);
  bd.setUint16(34, bitsPerSample, Endian.little);
  // data subchunk
  out.setRange(36, 40, [0x64, 0x61, 0x74, 0x61]); // "data"
  bd.setUint32(40, dataLen, Endian.little);
  out.setRange(44, 44 + dataLen, pcmBytes);
  return out;
}

/// Linux 標準 ALSA/PulseAudio 錄音器（Cargo.toml 在 Linux 端刻意排除 cpal，因此使用標準 arecord）
class LinuxArecordVoiceRecorder implements AiVoiceRecorder {
  static int _seq = 0;

  bool _recording = false;
  String? _tempPath;
  Process? _proc;

  @override
  bool get isRecording => _recording;

  @override
  Future<void> start() async {
    if (!Platform.isLinux) {
      throw UnsupportedError('LinuxArecordVoiceRecorder is Linux-only.');
    }
    if (_recording) {
      throw StateError('Voice recording is already in progress.');
    }
    _seq++;
    final ts = DateTime.now().millisecondsSinceEpoch;
    _tempPath = '${Directory.systemTemp.path}/rustdesk_ai_voice_${ts}_$_seq.wav';
    _proc = await Process.start('arecord', [
      '-q',
      '-f',
      'S16_LE',
      '-r',
      '16000',
      '-c',
      '1',
      '-t',
      'wav',
      _tempPath!,
    ]);
    _recording = true;
  }

  @override
  Future<Uint8List> stop() async {
    if (!_recording) {
      throw StateError('Voice recording is not active.');
    }
    _recording = false;
    final path = _tempPath!;
    final p = _proc;
    _proc = null;

    try {
      if (p != null) {
        p.kill(ProcessSignal.sigint);
        await p.exitCode.timeout(const Duration(seconds: 3), onTimeout: () {
          p.kill(ProcessSignal.sigkill);
          return -1;
        });
      }

      final file = File(path);
      if (!file.existsSync()) {
        throw StateError('Recorded audio file was not created.');
      }
      final bytes = await file.readAsBytes();
      if (!isValidWavBytes(bytes)) {
        throw StateError('Recorded audio is empty or invalid WAV.');
      }
      return bytes;
    } finally {
      _cleanupTempFile();
    }
  }

  @override
  Future<void> cancel() async {
    _recording = false;
    if (_proc != null) {
      final p = _proc!;
      _proc = null;
      p.kill(ProcessSignal.sigkill);
    }
    _cleanupTempFile();
  }

  /// 刪除暫存音訊檔，避免殘留
  void _cleanupTempFile() {
    final p = _tempPath;
    _tempPath = null;
    if (p == null) return;
    try {
      final f = File(p);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
