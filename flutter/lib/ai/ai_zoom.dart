// 遠端畫面特寫放大（Close-up Zoom）狀態管理與座標轉換模組（借鑑 Opensky zoom.js）
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'ai_safety.dart';

/// 單一任務最多允許的特寫次數
const int kAiMaxCloseupsPerRequest = 3;

/// 特寫提示詞（告知模型此為局部放大畫面，座標使用 0–1000）
const String kAiCloseupPrompt =
    'Close-up only. Use 0 to 1000 across this image, starting at its top left. '
    'Ignore earlier coordinates. Answer, give ONE action at a point in this image, '
    'or wait to return to the full screen. Never guess.';

/// 退回全螢幕時的提示詞
const String kAiFullScreenPrompt =
    'Full screen again. Use full-screen coordinates.';

/// 特寫區域定義（以 0–1000 全螢幕比例表示）
class AiZoomRegion {
  final int x;
  final int y;
  final int w;
  final int h;

  const AiZoomRegion({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
  });

  /// 驗證區域是否在 0–1000 內，且寬高介於 10 至 500
  bool get isValid =>
      x >= 0 &&
      y >= 0 &&
      w >= 10 &&
      h >= 10 &&
      w <= 500 &&
      h <= 500 &&
      x + w <= 1000 &&
      y + h <= 1000;
}

/// 單一任務內的特寫狀態機：負責驗證 zoom、裁切 PNG、以及將特寫座標還原回全螢幕
class AiZoomState {
  int _count = 0;
  AiZoomRegion? _activeRegion;

  int get count => _count;
  AiZoomRegion? get activeRegion => _activeRegion;
  bool get inCloseup => _activeRegion != null;

  /// 退出特寫模式（回傳是否原本處於特寫狀態，供外層決定是否附帶全螢幕提示）
  bool exitCloseup() {
    final wasIn = _activeRegion != null;
    _activeRegion = null;
    return wasIn;
  }

  /// 解析模型回傳的 rawSteps：若是 zoom 則回傳區域，否則驗證並還原座標為一般步驟
  ({AiZoomRegion? zoom, List<AiStep>? steps}) resolve(Object? rawSteps) {
    if (rawSteps is List &&
        rawSteps.any((s) => s is Map && s['action'] == 'zoom')) {
      if (_activeRegion != null) {
        throw AiInvalidCloseupException(
          'This already is a close-up. Act at one point in it, or wait to return to the full screen.',
        );
      }
      if (_count >= kAiMaxCloseupsPerRequest) {
        throw AiInvalidCloseupException(
          'There are no close-ups left for this request. Decide from the full screen.',
        );
      }
      if (rawSteps.length != 1 || rawSteps.first is! Map) {
        throw AiInvalidCloseupException(
          'A zoom must come alone in steps with effect none and integer x, y, w, h (w/h between 10 and 500).',
        );
      }
      final step = rawSteps.first as Map;
      final x = aiReadInt(step['x']);
      final y = aiReadInt(step['y']);
      final w = aiReadInt(step['w']);
      final h = aiReadInt(step['h']);
      if (step['effect'] != 'none' ||
          x == null ||
          y == null ||
          w == null ||
          h == null) {
        throw AiInvalidCloseupException(
          'A zoom must use effect none and integer x, y, w, h (w/h between 10 and 500).',
        );
      }
      final region = AiZoomRegion(x: x, y: y, w: w, h: h);
      if (!region.isValid) {
        throw AiInvalidCloseupException(
          'Keep w and h between 10 and 500, and x + w and y + h at most 1000.',
        );
      }
      _count++;
      _activeRegion = region;
      return (zoom: region, steps: null);
    }

    final checked = validateAiSteps(rawSteps);
    final region = _activeRegion;
    if (region == null) return (zoom: null, steps: checked);

    // 特寫畫面僅允許單一步驟，超出時給模型修正機會（延續 #1031 修復經驗）
    if (checked.length != 1) {
      throw AiInvalidPlanException(
        'Unsupported action.',
        'In a close-up, send one action at a point in this image (move, click, double_click, right_click), or wait to return to the full screen.',
      );
    }
    final step = checked.first;
    if (step.action == 'wait') {
      return (zoom: null, steps: [step]);
    }
    if (!['move', 'click', 'double_click', 'right_click']
        .contains(step.action)) {
      throw AiInvalidPlanException(
        'Unsupported action.',
        'In a close-up, send one point action (move, click, double_click, right_click), or wait to return to the full screen.',
      );
    }
    // 將特寫 0–1000 座標還原為全螢幕 0–1000 座標
    final mappedX = region.x + (step.x! * region.w) / 1000.0;
    final mappedY = region.y + (step.y! * region.h) / 1000.0;
    return (zoom: null, steps: [step.copyWith(x: mappedX, y: mappedY)]);
  }

  /// 從全螢幕 PNG 裁切出特寫區域的 PNG 位元組（使用專案既有 image 套件）
  static List<int> cropPng(List<int> fullPngBytes, AiZoomRegion region) {
    final decoded = img.decodePng(Uint8List.fromList(fullPngBytes));
    if (decoded == null) {
      throw StateError('Failed to decode remote PNG screenshot.');
    }
    final left = ((region.x * decoded.width) / 1000).floor().clamp(0, decoded.width - 1);
    final top = ((region.y * decoded.height) / 1000).floor().clamp(0, decoded.height - 1);
    final width = ((region.w * decoded.width) / 1000).ceil().clamp(1, decoded.width - left);
    final height = ((region.h * decoded.height) / 1000).ceil().clamp(1, decoded.height - top);
    final cropped = img.copyCrop(
      decoded,
      x: left,
      y: top,
      width: width,
      height: height,
    );
    return img.encodePng(cropped);
  }
}
