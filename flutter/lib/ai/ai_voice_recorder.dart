// 跨平台桌面麥克風錄音器（零額外套件依賴：Windows 使用 winmm.dll MCI、Linux 使用 arecord、macOS 使用 rec/ffmpeg）
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// 統一麥克風錄音介面（回傳 16kHz 單聲道 WAV 位元組）
abstract class AiVoiceRecorder {
  /// 目前是否正在收音
  bool get isRecording;

  /// 開始收音
  Future<void> start();

  /// 停止收音並回傳 WAV 位元組
  Future<Uint8List> stop();

  /// 取消本次收音並清理暫存資源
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

typedef _MciSendStringWNative = Uint32 Function(
  Pointer<Utf16> lpszCommand,
  Pointer<Utf16> lpszReturnString,
  Uint32 cchReturn,
  IntPtr hwndCallback,
);
typedef _MciSendStringWDart = int Function(
  Pointer<Utf16> lpszCommand,
  Pointer<Utf16> lpszReturnString,
  int cchReturn,
  int hwndCallback,
);

/// 桌面端實際麥克風錄音器（支援 Windows / Linux / macOS）
class DesktopAiVoiceRecorder implements AiVoiceRecorder {
  static int _seq = 0;

  bool _recording = false;
  String? _tempPath;
  String? _mciAlias;
  Process? _proc;

  @override
  bool get isRecording => _recording;

  @override
  Future<void> start() async {
    if (_recording) {
      throw StateError('Voice recording is already in progress.');
    }
    _seq++;
    final sep = Platform.isWindows ? '\\' : '/';
    _tempPath =
        '${Directory.systemTemp.path}${sep}rustdesk_ai_voice_${DateTime.now().millisecondsSinceEpoch}_$_seq.wav';

    if (Platform.isWindows) {
      final alias = 'rd_ai_rec_$_seq';
      _mciAlias = alias;
      _mciExec('open new type waveaudio alias $alias');
      try {
        // Windows MCI 需逐項設定，且不可手動指定 bytespersec（由系統自動計算，否則回傳 MCI error 282/322）
        _mciExec('set $alias bitspersample 16');
        _mciExec('set $alias channels 1');
        _mciExec('set $alias samplespersec 16000');
        _mciExec('set $alias alignment 2');
        _mciExec('record $alias');
      } catch (e) {
        _mciExecIgnore('close $alias');
        _mciAlias = null;
        rethrow;
      }
      _recording = true;
      return;
    }

    if (Platform.isLinux) {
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
      return;
    }

    if (Platform.isMacOS) {
      _proc = await Process.start('ffmpeg', [
        '-y',
        '-loglevel',
        'error',
        '-f',
        'avfoundation',
        '-i',
        ':0',
        '-ar',
        '16000',
        '-ac',
        '1',
        _tempPath!,
      ]);
      _recording = true;
      return;
    }

    throw UnsupportedError('Microphone recording is not supported on this OS.');
  }

  @override
  Future<Uint8List> stop() async {
    if (!_recording) {
      throw StateError('Voice recording is not active.');
    }
    _recording = false;
    final path = _tempPath!;
    try {
      if (Platform.isWindows) {
        final alias = _mciAlias!;
        _mciAlias = null;
        try {
          _mciExec('stop $alias');
          _mciExec('save $alias "$path"');
        } finally {
          _mciExecIgnore('close $alias');
        }
      } else if (_proc != null) {
        final p = _proc!;
        _proc = null;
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
    if (Platform.isWindows && _mciAlias != null) {
      final alias = _mciAlias!;
      _mciAlias = null;
      _mciExecIgnore('stop $alias');
      _mciExecIgnore('close $alias');
    }
    if (_proc != null) {
      final p = _proc!;
      _proc = null;
      p.kill(ProcessSignal.sigkill);
    }
    _cleanupTempFile();
  }

  /// 呼叫 Windows `winmm.dll` 的 `mciSendStringW`，失敗時拋出明確錯誤碼
  void _mciExec(String command) {
    final winmm = DynamicLibrary.open('winmm.dll');
    final sendString =
        winmm.lookupFunction<_MciSendStringWNative, _MciSendStringWDart>(
            'mciSendStringW');
    final cmdPtr = command.toNativeUtf16();
    try {
      final code = sendString(cmdPtr, nullptr, 0, 0);
      if (code != 0) {
        throw StateError('Windows audio capture failed (MCI error $code).');
      }
    } finally {
      calloc.free(cmdPtr);
    }
  }

  /// 清理用 MCI 指令，忽略非零錯誤碼
  void _mciExecIgnore(String command) {
    try {
      _mciExec(command);
    } catch (_) {}
  }

  /// 刪除暫存 WAV 檔，避免留存語音紀錄
  void _cleanupTempFile() {
    final path = _tempPath;
    _tempPath = null;
    if (path != null) {
      try {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}
