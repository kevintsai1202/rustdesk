// 自動偵測本機已安裝的 AI Agent 並安全寫入／更新 RustDesk MCP 設定（純 Dart，便於單元測試）
import 'dart:convert';
import 'dart:io';

/// 單一 AI Agent 的 RustDesk MCP 安裝狀態
enum AiAgentMcpStatus {
  /// 尚未寫入 rustdesk MCP 設定
  notInstalled,

  /// 已安裝且 command 路徑與目前執行檔一致
  installed,

  /// 曾安裝但 command 指向舊版或其他目錄的執行檔，需更新
  outdated,
}

/// 設定檔格式（JSON 的 mcpServers 物件，或 TOML 的 [mcp_servers.rustdesk] 區段）
enum AiAgentConfigFormat {
  jsonMcpServers,
  tomlMcpServers,
}

/// 單一支援的 AI Agent 目標定義
class AiAgentTarget {
  /// 唯一識別碼（例如 antigravity / claude-code / codex）
  final String id;

  /// 介面顯示名稱
  final String name;

  /// MCP 設定檔完整路徑
  final String configPath;

  /// 偵測本機是否安裝此 Agent 的目錄或檔案路徑（任一存在即視為已安裝）
  final List<String> detectPaths;

  /// 設定檔格式
  final AiAgentConfigFormat format;

  const AiAgentTarget({
    required this.id,
    required this.name,
    required this.configPath,
    required this.detectPaths,
    required this.format,
  });
}

/// 掃描單一 Agent 後的偵測結果
class AiAgentDetection {
  final AiAgentTarget target;

  /// 本機是否偵測到此 Agent
  final bool detected;

  /// 目前 RustDesk MCP 安裝狀態
  final AiAgentMcpStatus status;

  /// 設定檔中既有 rustdesk MCP 的 command（若未安裝則為 null）
  final String? currentCommand;

  const AiAgentDetection({
    required this.target,
    required this.detected,
    required this.status,
    this.currentCommand,
  });

  /// 是否屬於「新偵測到（未安裝）」或「路徑過期」而需要提醒使用者
  bool get needsAttention =>
      detected &&
      (status == AiAgentMcpStatus.notInstalled ||
          status == AiAgentMcpStatus.outdated);
}

/// 套用單一 Agent 設定的執行結果
class AiMcpApplyItemResult {
  final String agentId;
  final String agentName;
  final bool ok;
  final String message;

  const AiMcpApplyItemResult({
    required this.agentId,
    required this.agentName,
    required this.ok,
    required this.message,
  });
}

/// RustDesk MCP 自動偵測與設定寫入器（支援 6 大 AI Agent，寫入前自動備份 .bak）
class AiMcpInstaller {
  /// 目前執行的 RustDesk 執行檔路徑
  final String executablePath;

  /// 要掃描的 AI Agent 目標清單
  final List<AiAgentTarget> targets;

  /// 是否以大小寫不敏感方式比對路徑（Windows 預設 true）
  final bool caseInsensitivePaths;

  AiMcpInstaller({
    required this.executablePath,
    required this.targets,
    bool? caseInsensitivePaths,
  }) : caseInsensitivePaths = caseInsensitivePaths ?? Platform.isWindows;

  /// 建立使用目前執行檔與本機預設路徑清單的實例
  factory AiMcpInstaller.defaultInstance({String? executablePath}) {
    final exe = executablePath ?? Platform.resolvedExecutable;
    return AiMcpInstaller(
      executablePath: exe,
      targets: buildDefaultTargets(),
    );
  }

  /// 依作業系統組出 6 個預設支援的 AI Agent 目標清單
  static List<AiAgentTarget> buildDefaultTargets({
    Map<String, String>? env,
    bool? isWindows,
    bool? isMacOS,
  }) {
    final e = env ?? Platform.environment;
    final win = isWindows ?? Platform.isWindows;
    final mac = isMacOS ?? Platform.isMacOS;
    final home = win ? (e['USERPROFILE'] ?? '') : (e['HOME'] ?? '');
    final appData = win
        ? (e['APPDATA'] ?? (home.isEmpty ? '' : '$home\\AppData\\Roaming'))
        : (mac
            ? '$home/Library/Application Support'
            : (e['XDG_CONFIG_HOME'] ?? '$home/.config'));
    final sep = win ? '\\' : '/';
    String j(String a, String b) => '$a$sep$b';

    return [
      AiAgentTarget(
        id: 'antigravity',
        name: 'Antigravity',
        configPath: j(j(j(home, '.gemini'), 'antigravity'), 'mcp_config.json'),
        detectPaths: [j(j(home, '.gemini'), 'antigravity')],
        format: AiAgentConfigFormat.jsonMcpServers,
      ),
      AiAgentTarget(
        id: 'claude-code',
        name: 'Claude Code',
        configPath: j(home, '.claude.json'),
        detectPaths: [j(home, '.claude.json'), j(home, '.claude')],
        format: AiAgentConfigFormat.jsonMcpServers,
      ),
      AiAgentTarget(
        id: 'claude-desktop',
        name: 'Claude Desktop',
        configPath: j(j(appData, 'Claude'), 'claude_desktop_config.json'),
        detectPaths: [j(appData, 'Claude')],
        format: AiAgentConfigFormat.jsonMcpServers,
      ),
      AiAgentTarget(
        id: 'cursor',
        name: 'Cursor',
        configPath: j(j(home, '.cursor'), 'mcp.json'),
        detectPaths: [j(home, '.cursor')],
        format: AiAgentConfigFormat.jsonMcpServers,
      ),
      AiAgentTarget(
        id: 'codex',
        name: 'Codex',
        configPath: j(j(home, '.codex'), 'config.toml'),
        detectPaths: [j(home, '.codex')],
        format: AiAgentConfigFormat.tomlMcpServers,
      ),
      AiAgentTarget(
        id: 'windsurf',
        name: 'Windsurf',
        configPath: j(j(j(home, '.codeium'), 'windsurf'), 'mcp_config.json'),
        detectPaths: [j(j(home, '.codeium'), 'windsurf')],
        format: AiAgentConfigFormat.jsonMcpServers,
      ),
    ];
  }

  /// 掃描所有目標，回傳本機安裝狀態與 RustDesk MCP 設定是否最新
  List<AiAgentDetection> scan() {
    return targets.map(_inspectTarget).toList();
  }

  /// 計算「待處理 Agent（新偵測未安裝或路徑過期）」的穩定指紋；空字串代表不需彈窗
  String pendingSignature(List<AiAgentDetection> detections) {
    final items = detections
        .where((d) => d.needsAttention)
        .map((d) => '${d.target.id}:${d.status.name}')
        .toList()
      ..sort();
    return items.join(',');
  }

  /// 判斷啟動時是否應該彈出詢問視窗（僅在有新偵測或過期項目且指紋異於上次處理紀錄時回傳 true）
  bool shouldPromptOnStartup(
    List<AiAgentDetection> detections,
    String lastHandledSignature,
  ) {
    final sig = pendingSignature(detections);
    return sig.isNotEmpty && sig != lastHandledSignature.trim();
  }

  /// 依使用者勾選結果寫入（或選擇性移除）各 Agent 的 RustDesk MCP 設定
  Future<List<AiMcpApplyItemResult>> apply({
    required Set<String> selectedIds,
    bool removeUnselected = false,
  }) async {
    final results = <AiMcpApplyItemResult>[];
    for (final d in scan()) {
      if (!d.detected) continue;
      final id = d.target.id;
      final wantInstall = selectedIds.contains(id);
      if (wantInstall) {
        if (d.status == AiAgentMcpStatus.installed) {
          results.add(AiMcpApplyItemResult(
            agentId: id,
            agentName: d.target.name,
            ok: true,
            message: 'Already up to date',
          ));
          continue;
        }
        results.add(await _writeTarget(d.target));
      } else if (removeUnselected && d.status != AiAgentMcpStatus.notInstalled) {
        results.add(await _removeTarget(d.target));
      }
    }
    return results;
  }

  /// 檢查單一目標是否已安裝於本機，並解析既有設定中的 rustdesk MCP 狀態
  AiAgentDetection _inspectTarget(AiAgentTarget target) {
    final detected = target.detectPaths.any((p) =>
        p.isNotEmpty &&
        (FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound));
    if (!detected) {
      return AiAgentDetection(
        target: target,
        detected: false,
        status: AiAgentMcpStatus.notInstalled,
      );
    }

    final file = File(target.configPath);
    if (!file.existsSync()) {
      return AiAgentDetection(
        target: target,
        detected: true,
        status: AiAgentMcpStatus.notInstalled,
      );
    }

    try {
      final raw = file.readAsStringSync();
      final entry = target.format == AiAgentConfigFormat.jsonMcpServers
          ? _readJsonEntry(raw)
          : _readTomlEntry(raw);
      if (entry == null) {
        return AiAgentDetection(
          target: target,
          detected: true,
          status: AiAgentMcpStatus.notInstalled,
        );
      }
      final upToDate = _pathsMatch(entry.command, executablePath) &&
          entry.args.contains('--mcp');
      return AiAgentDetection(
        target: target,
        detected: true,
        status: upToDate
            ? AiAgentMcpStatus.installed
            : AiAgentMcpStatus.outdated,
        currentCommand: entry.command,
      );
    } catch (_) {
      return AiAgentDetection(
        target: target,
        detected: true,
        status: AiAgentMcpStatus.outdated,
      );
    }
  }

  /// 正規化並比對兩個執行檔路徑（Windows 忽略大小寫並統一斜線）
  bool _pathsMatch(String a, String b) {
    String norm(String p) {
      var s = p.trim().replaceAll('/', '\\');
      while (s.endsWith('\\') && s.length > 3) {
        s = s.substring(0, s.length - 1);
      }
      return caseInsensitivePaths ? s.toLowerCase() : s;
    }

    return norm(a) == norm(b);
  }

  /// 從 JSON 設定檔讀取 `mcpServers.rustdesk` 項目
  ({String command, List<String> args})? _readJsonEntry(String raw) {
    if (raw.trim().isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return null;
    final servers = decoded['mcpServers'];
    if (servers is! Map) return null;
    final entry = servers['rustdesk'];
    if (entry is! Map) return null;
    final cmd = entry['command'];
    if (cmd is! String || cmd.trim().isEmpty) return null;
    final rawArgs = entry['args'];
    final args = rawArgs is List
        ? rawArgs.whereType<String>().toList()
        : const <String>[];
    return (command: cmd, args: args);
  }

  /// 從 TOML 設定檔讀取 `[mcp_servers.rustdesk]` 區段
  ({String command, List<String> args})? _readTomlEntry(String raw) {
    final section = _findTomlSection(raw, 'mcp_servers.rustdesk');
    if (section == null) return null;
    final body = raw.substring(section.bodyStart, section.end);
    final cmdMatch = RegExp(r'''^\s*command\s*=\s*(?:"((?:\\.|[^"\\])*)"|'([^']*)')''',
            multiLine: true)
        .firstMatch(body);
    if (cmdMatch == null) return null;
    final cmd = cmdMatch.group(1) != null
        ? _unescapeTomlBasicString(cmdMatch.group(1)!)
        : (cmdMatch.group(2) ?? '');
    final argsMatch =
        RegExp(r'^\s*args\s*=\s*\[([^\]]*)\]', multiLine: true)
            .firstMatch(body);
    final args = <String>[];
    if (argsMatch != null) {
      final tokenPattern = RegExp(r'"((?:\\.|[^"\\])*)"|' r"'([^']*)'");
      for (final m in tokenPattern.allMatches(argsMatch.group(1) ?? '')) {
        final rawToken = m.group(1) != null
            ? _unescapeTomlBasicString(m.group(1)!)
            : (m.group(2) ?? '');
        args.add(rawToken);
      }
    }
    return (command: cmd, args: args);
  }

  /// 安全寫入或更新單一 Agent 的 RustDesk MCP 設定（寫入前自動建立 .bak 備份）
  Future<AiMcpApplyItemResult> _writeTarget(AiAgentTarget target) async {
    try {
      final file = File(target.configPath);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      final existing = file.existsSync() ? await file.readAsString() : '';
      if (file.existsSync()) {
        await file.copy('${file.path}.bak');
      }

      final updated = target.format == AiAgentConfigFormat.jsonMcpServers
          ? _upsertJsonConfig(existing)
          : _upsertTomlConfig(existing);
      await file.writeAsString(updated);
      return AiMcpApplyItemResult(
        agentId: target.id,
        agentName: target.name,
        ok: true,
        message: 'Installed',
      );
    } catch (e) {
      return AiMcpApplyItemResult(
        agentId: target.id,
        agentName: target.name,
        ok: false,
        message: '$e',
      );
    }
  }

  /// 安全移除單一 Agent 設定檔中的 rustdesk MCP 項目（不影響其他 MCP 設定）
  Future<AiMcpApplyItemResult> _removeTarget(AiAgentTarget target) async {
    try {
      final file = File(target.configPath);
      if (!file.existsSync()) {
        return AiMcpApplyItemResult(
          agentId: target.id,
          agentName: target.name,
          ok: true,
          message: 'Removed',
        );
      }
      final existing = await file.readAsString();
      await file.copy('${file.path}.bak');
      final updated = target.format == AiAgentConfigFormat.jsonMcpServers
          ? _removeJsonConfig(existing)
          : _removeTomlConfig(existing);
      await file.writeAsString(updated);
      return AiMcpApplyItemResult(
        agentId: target.id,
        agentName: target.name,
        ok: true,
        message: 'Removed',
      );
    } catch (e) {
      return AiMcpApplyItemResult(
        agentId: target.id,
        agentName: target.name,
        ok: false,
        message: '$e',
      );
    }
  }

  /// 在 JSON 中僅新增或覆寫 `mcpServers.rustdesk`，完整保留其他欄位
  String _upsertJsonConfig(String existing) {
    final Map<String, dynamic> root;
    if (existing.trim().isEmpty) {
      root = <String, dynamic>{};
    } else {
      final decoded = jsonDecode(existing);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Config root is not a JSON object.');
      }
      root = Map<String, dynamic>.from(decoded);
    }
    final servers = root['mcpServers'] is Map
        ? Map<String, dynamic>.from(root['mcpServers'] as Map)
        : <String, dynamic>{};
    servers['rustdesk'] = {
      'command': executablePath,
      'args': ['--mcp'],
    };
    root['mcpServers'] = servers;
    return '${const JsonEncoder.withIndent('  ').convert(root)}\n';
  }

  /// 從 JSON 中僅移除 `mcpServers.rustdesk`
  String _removeJsonConfig(String existing) {
    if (existing.trim().isEmpty) return existing;
    final decoded = jsonDecode(existing);
    if (decoded is! Map<String, dynamic>) return existing;
    final root = Map<String, dynamic>.from(decoded);
    if (root['mcpServers'] is Map) {
      final servers = Map<String, dynamic>.from(root['mcpServers'] as Map);
      servers.remove('rustdesk');
      root['mcpServers'] = servers;
    }
    return '${const JsonEncoder.withIndent('  ').convert(root)}\n';
  }

  /// 在 TOML 中新增或替換 `[mcp_servers.rustdesk]` 區段，不破壞其餘區段
  String _upsertTomlConfig(String existing) {
    final escapedExe = executablePath.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final block = '[mcp_servers.rustdesk]\n'
        'command = "$escapedExe"\n'
        'args = ["--mcp"]\n';
    final section = _findTomlSection(existing, 'mcp_servers.rustdesk');
    if (section != null) {
      final before = existing.substring(0, section.headerStart);
      final after = existing.substring(section.end);
      final sep = after.isEmpty || after.startsWith('\n') ? '' : '\n';
      return '$before$block$sep$after';
    }
    if (existing.trim().isEmpty) return block;
    final trimmedRight = existing.trimRight();
    return '$trimmedRight\n\n$block';
  }

  /// 從 TOML 中移除 `[mcp_servers.rustdesk]` 區段
  String _removeTomlConfig(String existing) {
    final section = _findTomlSection(existing, 'mcp_servers.rustdesk');
    if (section == null) return existing;
    final before = existing.substring(0, section.headerStart).trimRight();
    final after = existing.substring(section.end).trimLeft();
    if (before.isEmpty) return after;
    if (after.isEmpty) return '$before\n';
    return '$before\n\n$after';
  }

  /// 定位指定 TOML 區段標頭與範圍（直到下一個 `[section]` 或檔尾）
  ({int headerStart, int bodyStart, int end})? _findTomlSection(
    String raw,
    String sectionName,
  ) {
    final headerPattern = RegExp(
      '^\\s*\\[${RegExp.escape(sectionName)}\\]\\s*(?:#.*)?\$',
      multiLine: true,
    );
    final match = headerPattern.firstMatch(raw);
    if (match == null) return null;
    final bodyStart = match.end;
    final nextHeader =
        RegExp(r'^\s*\[[^\]]+\]', multiLine: true).firstMatch(raw.substring(bodyStart));
    final end = nextHeader == null ? raw.length : bodyStart + nextHeader.start;
    return (headerStart: match.start, bodyStart: bodyStart, end: end);
  }

  /// 反轉義 TOML 基本字串中的反斜線與雙引號
  String _unescapeTomlBasicString(String s) =>
      s.replaceAll(r'\"', '"').replaceAll(r'\\', '\\');
}
