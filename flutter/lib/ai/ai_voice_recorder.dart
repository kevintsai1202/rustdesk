// 跨平台桌面麥克風錄音器（零額外套件依賴：Windows 使用內建 PowerShell + Win32 waveIn 共享模式，Linux 用 arecord，macOS 用 ffmpeg）
import 'dart:async';
import 'dart:convert';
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

/// Windows 共享模式 waveIn 錄音腳本（透過 -EncodedCommand 執行，避免 -File 造成 waveInOpen error 11）
String _buildWindowsWaveInScript(String outPath) {
  final escapedPath = outPath.replaceAll("'", "''");
  return '''
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
[StructLayout(LayoutKind.Sequential)]
public struct WAVEFORMATEX {
  public ushort wFormatTag, nChannels;
  public uint nSamplesPerSec, nAvgBytesPerSec;
  public ushort nBlockAlign, wBitsPerSample, cbSize;
}
[StructLayout(LayoutKind.Sequential)]
public struct WAVEHDR {
  public IntPtr lpData;
  public uint dwBufferLength, dwBytesRecorded;
  public IntPtr dwUser;
  public uint dwFlags, dwLoops;
  public IntPtr lpNext, reserved;
}
public class RdWinWaveRec {
  [DllImport("winmm.dll")] public static extern uint waveInOpen(out IntPtr phwi, uint uDeviceID, ref WAVEFORMATEX pwfx, IntPtr cb, IntPtr inst, uint flags);
  [DllImport("winmm.dll")] public static extern uint waveInPrepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);
  [DllImport("winmm.dll")] public static extern uint waveInAddBuffer(IntPtr hwi, IntPtr pwh, uint cbwh);
  [DllImport("winmm.dll")] public static extern uint waveInStart(IntPtr hwi);
  [DllImport("winmm.dll")] public static extern uint waveInStop(IntPtr hwi);
  [DllImport("winmm.dll")] public static extern uint waveInReset(IntPtr hwi);
  [DllImport("winmm.dll")] public static extern uint waveInUnprepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);
  [DllImport("winmm.dll")] public static extern uint waveInClose(IntPtr hwi);

  public static int Run(string outPath, int maxSec) {
    int[] rates = new int[] { 16000, 44100, 48000 };
    IntPtr h = IntPtr.Zero;
    int chosenRate = 16000;
    uint openErr = 1;
    foreach (int rate in rates) {
      WAVEFORMATEX wfx = new WAVEFORMATEX {
        wFormatTag = 1, nChannels = 1, nSamplesPerSec = (uint)rate,
        nAvgBytesPerSec = (uint)(rate * 2), nBlockAlign = 2, wBitsPerSample = 16, cbSize = 0
      };
      openErr = waveInOpen(out h, 0xFFFFFFFF, ref wfx, IntPtr.Zero, IntPtr.Zero, 0);
      if (openErr == 0) { chosenRate = rate; break; }
    }
    if (openErr != 0) {
      Console.Error.WriteLine("WAVEIN_OPEN_ERR:" + openErr);
      return (int)openErr;
    }
    int bufLen = chosenRate * 2 * maxSec;
    IntPtr mem = Marshal.AllocHGlobal(bufLen);
    int hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
    IntPtr hdrPtr = Marshal.AllocHGlobal(hdrSize);
    WAVEHDR hdr = new WAVEHDR { lpData = mem, dwBufferLength = (uint)bufLen };
    Marshal.StructureToPtr(hdr, hdrPtr, false);
    try {
      waveInPrepareHeader(h, hdrPtr, (uint)hdrSize);
      waveInAddBuffer(h, hdrPtr, (uint)hdrSize);
      uint startErr = waveInStart(h);
      if (startErr != 0) {
        Console.Error.WriteLine("WAVEIN_START_ERR:" + startErr);
        return (int)startErr;
      }
      Console.Out.WriteLine("READY:" + chosenRate);
      Console.Out.Flush();
      Console.In.ReadLine();
      waveInStop(h);
      waveInReset(h);
      hdr = (WAVEHDR)Marshal.PtrToStructure(hdrPtr, typeof(WAVEHDR));
      int rec = (int)hdr.dwBytesRecorded;
      byte[] pcm = new byte[rec > 0 ? rec : 0];
      if (rec > 0) Marshal.Copy(mem, pcm, 0, rec);
      File.WriteAllBytes(outPath, pcm);
      return 0;
    } finally {
      waveInUnprepareHeader(h, hdrPtr, (uint)hdrSize);
      waveInClose(h);
      Marshal.FreeHGlobal(hdrPtr);
      Marshal.FreeHGlobal(mem);
    }
  }
}
"@
exit ([RdWinWaveRec]::Run('$escapedPath', 60))
''';
}

/// 將字串編碼為 PowerShell `-EncodedCommand` 所需的 UTF-16LE Base64
String _encodePowerShellUtf16Le(String script) {
  final units = script.codeUnits;
  final bytes = Uint8List(units.length * 2);
  final bd = ByteData.view(bytes.buffer);
  for (var i = 0; i < units.length; i++) {
    bd.setUint16(i * 2, units[i], Endian.little);
  }
  return base64Encode(bytes);
}

/// 桌面端實際麥克風錄音器（支援 Windows / Linux / macOS）
class DesktopAiVoiceRecorder implements AiVoiceRecorder {
  static int _seq = 0;

  bool _recording = false;
  String? _tempPath;
  String? _scriptPath;
  int _sampleRate = 16000;
  Process? _proc;
  final StringBuffer _stderrBuf = StringBuffer();

  @override
  bool get isRecording => _recording;

  @override
  Future<void> start() async {
    if (_recording) {
      throw StateError('Voice recording is already in progress.');
    }
    _seq++;
    _stderrBuf.clear();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final sep = Platform.isWindows ? '\\' : '/';
    _tempPath = '${Directory.systemTemp.path}${sep}rustdesk_ai_voice_${ts}_$_seq.pcm';

    if (Platform.isWindows) {
      final encoded =
          _encodePowerShellUtf16Le(_buildWindowsWaveInScript(_tempPath!));
      final p = await Process.start('powershell.exe', [
        '-STA',
        '-NoProfile',
        '-InputFormat',
        'None',
        '-WindowStyle',
        'Hidden',
        '-EncodedCommand',
        encoded,
      ]);
      _proc = p;
      p.stderr.transform(utf8.decoder).listen(_stderrBuf.write);

      final readyCompleter = Completer<int>();
      p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.startsWith('READY:') && !readyCompleter.isCompleted) {
          final parsed = int.tryParse(line.substring(6).trim()) ?? 16000;
          readyCompleter.complete(parsed);
        }
      }, onDone: () {
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(StateError(
            'Windows audio capture failed (${_stderrBuf.toString().trim()}).',
          ));
        }
      });

      try {
        _sampleRate =
            await readyCompleter.future.timeout(const Duration(seconds: 8));
      } catch (e) {
        await cancel();
        rethrow;
      }
      _recording = true;
      return;
    }

    _tempPath = '${Directory.systemTemp.path}${sep}rustdesk_ai_voice_${ts}_$_seq.wav';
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
    final p = _proc;
    _proc = null;

    try {
      if (Platform.isWindows && p != null) {
        p.stdin.writeln('stop');
        await p.stdin.flush();
        await p.stdin.close();
        await p.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
          p.kill(ProcessSignal.sigkill);
          return -1;
        });
        final file = File(path);
        if (!file.existsSync()) {
          throw StateError('Recorded audio file was not created.');
        }
        final pcm = await file.readAsBytes();
        if (pcm.isEmpty) {
          throw StateError('No audio captured from microphone.');
        }
        return buildPcm16MonoWav(pcm, sampleRate: _sampleRate);
      }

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
      _cleanupTempFiles();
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
    _cleanupTempFiles();
  }

  /// 刪除暫存音訊與腳本檔，避免殘留
  void _cleanupTempFiles() {
    for (final p in [_tempPath, _scriptPath]) {
      if (p != null) {
        try {
          final f = File(p);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
    }
    _tempPath = null;
    _scriptPath = null;
  }
}
