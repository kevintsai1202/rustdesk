// 截圖處理：縮圖、特寫裁切與畫面比對，解碼與編碼都不在 UI 執行緒進行
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import '../mcp/mcp_image.dart';
import '../mcp/mcp_utils.dart';
import 'ai_zoom.dart';

/// 上傳圖片的長邊上限（像素）
const int kAiMaxImageSide = 1920;

// 單一像素任一色版差異超過此值才算不同，忽略編碼雜訊
const int _kPixelTolerance = 32;
// 全畫面與動作位置附近，超過此比例的像素不同就視為畫面已改變
const double _kScreenChangeRatio = 0.02;
const double _kTargetChangeRatio = 0.10;
// 動作位置附近的檢查範圍（0–1000 比例的半邊長）
const int _kTargetRadius = 40;

/// 將長邊縮至 [kAiMaxImageSide] 以內，已符合時原樣回傳
Future<List<int>> shrinkAiImage(List<int> png) async {
  final size = pngSize(png);
  if (size == null) throw StateError('Invalid screenshot.');
  final longest = math.max(size.width, size.height);
  if (longest <= kAiMaxImageSide) return png;
  return scaleMcpPng(png, kAiMaxImageSide / longest);
}

/// 在背景 isolate 裁切特寫區域
Future<List<int>> cropAiImage(List<int> png, AiZoomRegion region) =>
    compute(_crop, (png: png, region: region));

List<int> _crop(({List<int> png, AiZoomRegion region}) args) =>
    AiZoomState.cropPng(args.png, args.region);

/// 比對兩張截圖是否有明顯差異；[points] 為動作位置（0–1000 比例），附近採較仔細的檢查
Future<bool> aiScreenChanged(
    List<int> before, List<int> after, List<({double x, double y})> points) {
  if (listEquals(before, after)) return Future.value(false);
  return compute(_changed, (before: before, after: after, points: points));
}

bool _changed(
    ({
      List<int> before,
      List<int> after,
      List<({double x, double y})> points
    }) args) {
  final a = img.decodePng(Uint8List.fromList(args.before));
  final b = img.decodePng(Uint8List.fromList(args.after));
  if (a == null || b == null || a.width != b.width || a.height != b.height) {
    return true;
  }

  // 計算指定範圍內不同像素的比例，[step] 為取樣間隔
  double ratio(int left, int top, int right, int bottom, int step) {
    var total = 0;
    var different = 0;
    for (var y = top; y < bottom; y += step) {
      for (var x = left; x < right; x += step) {
        final p = a.getPixel(x, y);
        final q = b.getPixel(x, y);
        total++;
        if ((p.r - q.r).abs() > _kPixelTolerance ||
            (p.g - q.g).abs() > _kPixelTolerance ||
            (p.b - q.b).abs() > _kPixelTolerance) {
          different++;
        }
      }
    }
    return total == 0 ? 0 : different / total;
  }

  if (ratio(0, 0, a.width, a.height, 4) > _kScreenChangeRatio) return true;
  int scaled(double v, int size) => (v * size / 1000).round().clamp(0, size);
  return args.points.any((p) =>
      ratio(
          scaled(p.x - _kTargetRadius, a.width),
          scaled(p.y - _kTargetRadius, a.height),
          scaled(p.x + _kTargetRadius, a.width),
          scaled(p.y + _kTargetRadius, a.height),
          1) >
      _kTargetChangeRatio);
}
