// AI 安全分類、動作批次驗證與快捷鍵正規化模組（借鑑 Opensky ASK-* 安全模型）

/// 動作造成的風險分類，非 none 類別在預設模式下必須經人工審批
enum AiEffect {
  none,
  pay,
  delete,
  send,
  move,
  run,
  agree;

  /// 從模型輸出的字串解析風險等級，未知值回傳 null
  static AiEffect? parse(Object? raw) {
    if (raw is! String) return null;
    for (final v in AiEffect.values) {
      if (v.name == raw) return v;
    }
    return null;
  }

  /// 是否為高風險操作（預設必須跳出人工確認）
  bool get isSensitive => this != AiEffect.none;
}

/// 審批模式：matters（僅敏感操作詢問，預設）、all（每步都問）、never（不詢問）
enum AiReviewMode { matters, all, never }

/// 可讓模型修正一次的計畫錯誤（不包含系統或安全邊界錯誤）
class AiInvalidPlanException implements Exception {
  final String message;
  final String hint;
  AiInvalidPlanException(this.message, [this.hint = '']);

  @override
  String toString() => hint.isEmpty ? message : '$message $hint';
}

/// 特寫（close-up）區域或巢狀縮放錯誤
class AiInvalidCloseupException extends AiInvalidPlanException {
  AiInvalidCloseupException(String hint) : super('Invalid region', hint);
}

/// 單一標準化桌面操作步驟（座標採用 0–1000 比例，執行時再換算為遠端像素）
class AiStep {
  final String action;
  final AiEffect effect;
  final double? x;
  final double? y;
  final double? w;
  final double? h;

  /// 拖曳終點
  final double? toX;
  final double? toY;
  final String? text;
  final int? dy;
  final int? waitMs;

  const AiStep({
    required this.action,
    required this.effect,
    this.x,
    this.y,
    this.w,
    this.h,
    this.toX,
    this.toY,
    this.text,
    this.dy,
    this.waitMs,
  });

  AiStep copyWith({double? x, double? y, double? w, double? h}) => AiStep(
        action: action,
        effect: effect,
        x: x ?? this.x,
        y: y ?? this.y,
        w: w ?? this.w,
        h: h ?? this.h,
        toX: toX,
        toY: toY,
        text: text,
        dy: dy,
        waitMs: waitMs,
      );
}

/// 人工審批請求內容，交由 Flutter UI 顯示預覽並等待使用者確認
class AiApprovalRequest {
  final String sessionId;
  final List<AiStep> steps;
  final String summary;

  /// 請求審批當下的完整畫面（PNG），步驟座標以此為準
  final List<int> screenshot;

  const AiApprovalRequest({
    required this.sessionId,
    required this.steps,
    required this.summary,
    required this.screenshot,
  });
}

/// 審批回呼：回傳 true 表示允許，false 表示使用者拒絕或取消
typedef AiApprovalCallback = Future<bool> Function(AiApprovalRequest request);

/// 單一工具呼叫允許的最大步驟數
const int kAiMaxStepsPerBatch = 8;

/// 支援的遠端操作動作集合
const Set<String> kAiSupportedActions = {
  'move',
  'click',
  'double_click',
  'right_click',
  'drag',
  'scroll',
  'type',
  'paste',
  'press',
  'wait',
};

// 常見按鍵別名對照表（與 Opensky commands.js 一致）
const Map<String, String> _kKeyAliases = {
  'control': 'ctrl',
  'ctl': 'ctrl',
  'cmd': 'primary',
  'command': 'primary',
  'win': 'meta',
  'windows': 'meta',
  'super': 'meta',
  'option': 'alt',
  'opt': 'alt',
  'return': 'enter',
  'esc': 'escape',
  'del': 'delete',
  'bs': 'backspace',
  'spacebar': 'space',
  'arrowup': 'up',
  'arrowdown': 'down',
  'arrowleft': 'left',
  'arrowright': 'right',
  'pgup': 'pageup',
  'pgdn': 'pagedown',
};

// 特殊按鍵轉換為 RustDesk MCP 使用的 VK_* 名稱
const Map<String, String> _kRustDeskVkMap = {
  'enter': 'VK_RETURN',
  'tab': 'VK_TAB',
  'space': 'VK_SPACE',
  'escape': 'VK_ESCAPE',
  'backspace': 'VK_BACK',
  'delete': 'VK_DELETE',
  'home': 'VK_HOME',
  'end': 'VK_END',
  'left': 'VK_LEFT',
  'right': 'VK_RIGHT',
  'up': 'VK_UP',
  'down': 'VK_DOWN',
  'pageup': 'VK_PRIOR',
  'pagedown': 'VK_NEXT',
  'meta': 'Meta',
};

final RegExp _kChordPattern = RegExp(
  r'^(?:(?:primary|ctrl|alt|shift|meta)\+){0,4}(?:[a-z0-9,./=\[\]-]|space|enter|tab|escape|backspace|delete|home|end|left|right|up|down|pageup|pagedown|f[1-9]|f1[0-2]|meta)$',
);

/// 將模型輸出的快捷鍵字串正規化（例如 "Command + L" -> "primary+l"）
String normalizeShortcut(String raw) {
  return raw
      .toLowerCase()
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'\s*\+\s*'), '+')
      .split('+')
      .map((part) => _kKeyAliases[part] ?? part)
      .join('+');
}

/// 將正規化快捷鍵拆成 RustDesk `pressKey` 所需的 (vkKey, modifiers)
({String key, List<String> modifiers}) toRustDeskKey(
  String normalized, {
  bool isMacRemote = false,
}) {
  final parts = normalized.split('+');
  final rawKey = parts.last;
  final modifiers = <String>[];
  for (final mod in parts.sublist(0, parts.length - 1)) {
    if (mod == 'primary') {
      modifiers.add(isMacRemote ? 'command' : 'ctrl');
    } else if (mod == 'meta') {
      modifiers.add('command');
    } else {
      modifiers.add(mod);
    }
  }
  final vk = _kRustDeskVkMap[rawKey] ??
      (RegExp(r'^(?:[a-z0-9]|f\d+)$').hasMatch(rawKey)
          ? 'VK_${rawKey.toUpperCase()}'
          : rawKey);
  return (key: vk, modifiers: modifiers);
}

/// 讀取整數，並接受部分模型輸出的 100.0 這類寫法
int? aiReadInt(Object? raw) =>
    raw is num && raw.isFinite && raw == raw.roundToDouble()
        ? raw.toInt()
        : null;

/// 驗證整個動作批次，全部通過才回傳標準化後的 [AiStep] 清單
List<AiStep> validateAiSteps(Object? rawSteps) {
  if (rawSteps is! List ||
      rawSteps.isEmpty ||
      rawSteps.length > kAiMaxStepsPerBatch) {
    throw AiInvalidPlanException(
      'Expected 1–$kAiMaxStepsPerBatch actions.',
      'Send a steps array with 1 to $kAiMaxStepsPerBatch steps.',
    );
  }
  final out = <AiStep>[];
  for (final item in rawSteps) {
    if (item is! Map) {
      throw AiInvalidPlanException('Invalid step object.');
    }
    final action = item['action'];
    if (action is! String || !kAiSupportedActions.contains(action)) {
      throw AiInvalidPlanException(
        'Unsupported action.',
        'Use only the actions listed in the desktop tool.',
      );
    }
    final effect = AiEffect.parse(item['effect']);
    if (effect == null) {
      throw AiInvalidPlanException(
        'Missing or invalid effect.',
        'Give every step an effect: none, pay, delete, send, move, run, or agree.',
      );
    }

    double? readCoord(Object? v) =>
        (v is num && v.isFinite && v >= 0 && v <= 1000) ? v.toDouble() : null;

    double? x;
    double? y;
    if (['move', 'click', 'double_click', 'right_click', 'drag', 'scroll']
            .contains(action) ||
        item['x'] != null ||
        item['y'] != null) {
      x = readCoord(item['x']);
      y = readCoord(item['y']);
      if (x == null || y == null) {
        throw AiInvalidPlanException(
          'Invalid position.',
          'Give x and y from 0 to 1000 on the latest image.',
        );
      }
    }

    double? toX;
    double? toY;
    if (action == 'drag') {
      toX = readCoord(item['to_x']);
      toY = readCoord(item['to_y']);
      if (toX == null || toY == null) {
        throw AiInvalidPlanException(
          'Invalid drag end.',
          'Give to_x and to_y from 0 to 1000 on the latest image.',
        );
      }
    }

    String? text;
    if (['type', 'paste', 'press'].contains(action)) {
      // 相容部分模型在 press 動作使用 key 別名代替 text
      final rawText =
          item['text'] ?? (action == 'press' ? item['key'] : null);
      if (rawText is! String || rawText.isEmpty || rawText.length > 5000) {
        throw AiInvalidPlanException(
          'Invalid text.',
          'type, paste and press need non-empty text up to 5000 characters.',
        );
      }
      if (action == 'press') {
        final norm = normalizeShortcut(rawText);
        if (!_kChordPattern.hasMatch(norm)) {
          throw AiInvalidPlanException(
            'Unsupported shortcut.',
            'Use one key or chord such as enter, tab, primary+l or primary+c.',
          );
        }
        text = norm;
      } else {
        text = rawText;
      }
    }

    int? dy;
    if (action == 'scroll') {
      final rawDy = aiReadInt(item['dy']);
      if (rawDy == null || rawDy.abs() > 3000 || rawDy == 0) {
        throw AiInvalidPlanException(
          'Invalid scroll amount.',
          'Give dy as a non-zero integer from -3000 to 3000.',
        );
      }
      dy = rawDy;
    }

    int? waitMs;
    if (action == 'wait') {
      final rawSec = item['seconds'];
      final sec = (rawSec is num && rawSec.isFinite) ? rawSec.toDouble() : 1.0;
      waitMs = (sec.clamp(0.1, 10.0) * 1000).round();
    }

    out.add(AiStep(
      action: action,
      effect: effect,
      x: x,
      y: y,
      toX: toX,
      toY: toY,
      text: text,
      dy: dy,
      waitMs: waitMs,
    ));
  }
  return out;
}

// 終端機把 Ctrl+M、Ctrl+J 當成 Enter
const Set<String> _kEnterChords = {
  'ctrl+m',
  'ctrl+j',
  'primary+m',
  'primary+j',
};

/// 審批採用的風險分類：模型標示只能提高風險，標成 none 時改由本機規則判斷
AiEffect approvalEffect(AiStep step) {
  if (step.effect.isSensitive) return step.effect;
  final text = step.text ?? '';
  if (step.action == 'type' || step.action == 'paste') {
    // 換行會被當成 Enter 送出，貼到終端機時也可能立即執行
    return text.contains(RegExp(r'[\r\n]')) ? AiEffect.run : AiEffect.none;
  }
  if (step.action == 'press') {
    final parts = text.split('+');
    if (parts.last == 'delete') return AiEffect.delete;
    if (parts.last == 'enter' ||
        parts.contains('meta') ||
        (parts.last == 'f4' && parts.contains('alt')) ||
        _kEnterChords.contains(text)) {
      return AiEffect.run;
    }
  }
  return AiEffect.none;
}

/// 判斷該批次動作依目前審批模式是否需要人工確認
bool requiresApproval(List<AiStep> steps, AiReviewMode mode) {
  if (mode == AiReviewMode.never) return false;
  if (mode == AiReviewMode.all) return true;
  return steps.any((s) => approvalEffect(s).isSensitive);
}

/// 將換行標示為 ⏎，讓使用者看得出會送出 Enter
String _showLineBreaks(String text) =>
    text.replaceAll(RegExp(r'\r\n|\r|\n'), '⏎');

/// 產生給使用者審批對話框的人類可讀摘要
String describeStepsForApproval(List<AiStep> steps) {
  return steps.map((s) {
    final effect = approvalEffect(s);
    final tag = effect.isSensitive ? '[${effect.name.toUpperCase()}] ' : '';
    switch (s.action) {
      case 'type':
        return '${tag}Type "${_showLineBreaks(s.text!)}"';
      case 'paste':
        return '${tag}Paste "${_showLineBreaks(s.text!)}"';
      case 'drag':
        return '${tag}Drag (${s.x?.round()}, ${s.y?.round()}) to '
            '(${s.toX?.round()}, ${s.toY?.round()})';
      case 'press':
        return '${tag}Press ${s.text}';
      case 'scroll':
        return '${tag}Scroll ${(s.dy ?? 0) > 0 ? 'down' : 'up'} (${s.dy})';
      case 'wait':
        return '${tag}Wait ${((s.waitMs ?? 1000) / 1000).toStringAsFixed(1)}s';
      default:
        return '$tag${s.action} at (${s.x?.round()}, ${s.y?.round()})';
    }
  }).join('\n');
}
