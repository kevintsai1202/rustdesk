// AI Agent MCP 自動偵測與設定寫入器單元測試（涵蓋 JSON / TOML、備份、過期偵測、重彈條件與移除）
import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/ai/ai_mcp_installer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('rustdesk_mcp_installer_test_');
  });

  tearDown(() {
    if (tmp.existsSync()) {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  List<AiAgentTarget> targetsIn(Directory root) =>
      AiMcpInstaller.buildDefaultTargets(
        env: {
          'USERPROFILE': root.path,
          'APPDATA': '${root.path}\\AppData\\Roaming',
        },
        isWindows: true,
        isMacOS: false,
      );

  test('JSON 安裝：僅寫入 rustdesk 並完整保留既有 MCP 與建立 .bak 備份', () async {
    final agyDir = Directory('${tmp.path}\\.gemini\\antigravity')
      ..createSync(recursive: true);
    final cfgFile = File('${agyDir.path}\\mcp_config.json');
    cfgFile.writeAsStringSync(jsonEncode({
      'mcpServers': {
        'other-tool': {
          'command': 'C:\\tools\\other.exe',
          'args': ['serve'],
        },
      },
    }));

    const exe = r'D:\RustDeskAI\build-1\rustdesk.exe';
    final installer = AiMcpInstaller(
      executablePath: exe,
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );

    final before = installer.scan();
    final agy = before.firstWhere((d) => d.target.id == 'antigravity');
    expect(agy.detected, isTrue);
    expect(agy.status, AiAgentMcpStatus.notInstalled);

    final results = await installer.apply(selectedIds: {'antigravity'});
    expect(results.single.ok, isTrue);
    expect(File('${cfgFile.path}.bak').existsSync(), isTrue);

    final written = jsonDecode(cfgFile.readAsStringSync()) as Map;
    final servers = written['mcpServers'] as Map;
    expect(servers['other-tool']['command'], 'C:\\tools\\other.exe');
    expect(servers['rustdesk']['command'], exe);
    expect(servers['rustdesk']['args'], ['--mcp']);

    // 再次掃描應為已安裝且不需彈窗
    final after = installer.scan();
    final agyAfter = after.firstWhere((d) => d.target.id == 'antigravity');
    expect(agyAfter.status, AiAgentMcpStatus.installed);
    expect(installer.pendingSignature(after), isEmpty);
  });

  test('TOML（Codex）安裝、保留其他區段與路徑過期自動更新', () async {
    final codexDir = Directory('${tmp.path}\\.codex')
      ..createSync(recursive: true);
    final cfgFile = File('${codexDir.path}\\config.toml');
    cfgFile.writeAsStringSync(
      'model = "o3"\n\n[mcp_servers.other]\ncommand = "other"\nargs = []\n',
    );

    const oldExe = r'D:\RustDeskAI\build-old\rustdesk.exe';
    const newExe = r'D:\RustDeskAI\build-new\rustdesk.exe';

    final oldInstaller = AiMcpInstaller(
      executablePath: oldExe,
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );
    await oldInstaller.apply(selectedIds: {'codex'});
    expect(
      oldInstaller
          .scan()
          .firstWhere((d) => d.target.id == 'codex')
          .status,
      AiAgentMcpStatus.installed,
    );

    // 執行檔搬到新目錄後，應偵測為路徑過期
    final newInstaller = AiMcpInstaller(
      executablePath: newExe,
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );
    final outdated = newInstaller.scan().firstWhere((d) => d.target.id == 'codex');
    expect(outdated.status, AiAgentMcpStatus.outdated);
    expect(outdated.currentCommand, oldExe);

    await newInstaller.apply(selectedIds: {'codex'});
    final raw = cfgFile.readAsStringSync();
    expect(raw, contains('model = "o3"'));
    expect(raw, contains('[mcp_servers.other]'));
    expect(raw, contains('[mcp_servers.rustdesk]'));
    expect(
      newInstaller
          .scan()
          .firstWhere((d) => d.target.id == 'codex')
          .status,
      AiAgentMcpStatus.installed,
    );
  });

  test('啟動重彈規則：略過後同狀態不再彈；發現新 Agent 或路徑過期時再次彈出', () async {
    Directory('${tmp.path}\\.cursor').createSync(recursive: true);
    const exe1 = r'D:\RustDeskAI\build-1\rustdesk.exe';
    const exe2 = r'D:\RustDeskAI\build-2\rustdesk.exe';

    final installer1 = AiMcpInstaller(
      executablePath: exe1,
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );
    final scan1 = installer1.scan();
    expect(installer1.shouldPromptOnStartup(scan1, ''), isTrue);

    // 使用者略過並記下指紋後，同狀態不再彈出
    final handledSig = installer1.pendingSignature(scan1);
    expect(installer1.shouldPromptOnStartup(scan1, handledSig), isFalse);

    // 新安裝了 Windsurf → 應該再次彈出
    Directory('${tmp.path}\\.codeium\\windsurf').createSync(recursive: true);
    final scan2 = installer1.scan();
    expect(installer1.shouldPromptOnStartup(scan2, handledSig), isTrue);

    // 全部安裝完後不再彈出；但執行檔搬移後路徑過期 → 再次彈出
    await installer1.apply(selectedIds: {'cursor', 'windsurf'});
    final installedSig = installer1.pendingSignature(installer1.scan());
    expect(installedSig, isEmpty);

    final installer2 = AiMcpInstaller(
      executablePath: exe2,
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );
    expect(
      installer2.shouldPromptOnStartup(installer2.scan(), installedSig),
      isTrue,
    );
  });

  test('取消勾選（removeUnselected）僅移除 rustdesk 而不影響其他設定', () async {
    final claudeDir = Directory('${tmp.path}\\AppData\\Roaming\\Claude')
      ..createSync(recursive: true);
    final cfgFile = File('${claudeDir.path}\\claude_desktop_config.json');
    cfgFile.writeAsStringSync(jsonEncode({
      'mcpServers': {
        'keep-me': {'command': 'keep.exe', 'args': []},
      },
    }));

    final installer = AiMcpInstaller(
      executablePath: r'D:\RustDeskAI\rustdesk.exe',
      targets: targetsIn(tmp),
      caseInsensitivePaths: true,
    );
    await installer.apply(selectedIds: {'claude-desktop'});
    await installer.apply(selectedIds: <String>{}, removeUnselected: true);

    final decoded = jsonDecode(cfgFile.readAsStringSync()) as Map;
    final servers = decoded['mcpServers'] as Map;
    expect(servers.containsKey('rustdesk'), isFalse);
    expect(servers.containsKey('keep-me'), isTrue);
  });
}
