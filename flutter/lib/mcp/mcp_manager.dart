import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:window_manager/window_manager.dart';

import 'package:flutter_hbb/ai/ai_host.dart';
import 'mcp_backend.dart';
import 'mcp_dispatcher.dart';
import 'mcp_input.dart';
import 'mcp_utils.dart';

/// Requests from `rustdesk --mcp` processes, relayed by the native listener.
const String _kMcpRequestEvent = 'mcp_request';

class McpServerManager {
  McpServerManager._();
  static final McpServerManager instance = McpServerManager._();

  RustDeskMcpBackend? _backend;
  McpDispatcher? _dispatcher;
  final _operations = McpOperationQueue();
  String? lastError;
  bool _listening = false;

  bool get running => _listening;

  /// Shared backend used by both external MCP (`--mcp`) and built-in AI.
  RustDeskMcpBackend? get backend => _backend;

  /// The entry an MCP client needs to start this RustDesk over stdio.
  Map<String, dynamic> clientConfig() => {
        'mcpServers': {
          'rustdesk': {
            'command': Platform.resolvedExecutable,
            'args': ['--mcp'],
          }
        }
      };

  Future<void> sync() async {
    await _run(_sync);
  }

  Future<String?> _run(Future<void> Function() operation) =>
      _operations.run(() async {
        try {
          await operation();
          lastError = null;
        } catch (e) {
          lastError = '$e';
          debugPrint('Failed to update MCP server: $e');
        }
        return lastError;
      });

  Future<void> _sync() async {
    final incomingOnly = bind.isIncomingOnly();
    final mcpEnabled =
        mainGetLocalBoolOptionSync(kOptionEnableMcpServer) && !incomingOnly;
    final aiEnabled =
        mainGetLocalBoolOptionSync(kOptionEnableAiAgent) && !incomingOnly;
    if (!mcpEnabled && !aiEnabled) {
      await _stop();
      return;
    }
    _backend ??= RustDeskMcpBackend(approveConnect: _askUser);
    if (!mcpEnabled) {
      await _stopMcpListener();
      return;
    }
    if (_dispatcher != null) return;
    _dispatcher = McpDispatcher(_backend!);
    platformFFI.registerEventHandler(
        _kMcpRequestEvent, _kMcpRequestEvent, _onRequest);
    final error = await bind.mainStartMcpServer();
    if (error.isNotEmpty) {
      await _stopMcpListener();
      if (!aiEnabled) await _stop();
      throw error;
    }
    _listening = true;
  }

  Future<void> _onRequest(Map<String, dynamic> evt) async {
    final dispatcher = _dispatcher;
    final client = evt['client'];
    final body = evt['body'];
    if (dispatcher == null || client is! int || body is! String) return;
    final reply = await dispatcher.handleRaw(body);
    if (reply != null) await bind.mainMcpReply(client: client, body: reply);
  }

  /// The user took a session back from the agent in its window.
  Future<void> onControlTakenOver(String sessionId, String grantId) async {
    AiHostManager.instance.controller.onControlTakenOver(sessionId);
    await _backend?.takeOver(sessionId, grantId);
  }

  Future<void> _stopMcpListener() async {
    if (_dispatcher == null) return;
    _dispatcher = null;
    _listening = false;
    platformFFI.unregisterEventHandler(_kMcpRequestEvent, _kMcpRequestEvent);
    await bind.mainStopMcpServer();
  }

  Future<void> _stop() async {
    AiHostManager.instance.controller.stopAll();
    if (_dispatcher == null && _backend == null) return;
    final backend = _backend;
    _backend = null;
    try {
      await _stopMcpListener();
    } finally {
      await backend?.stop();
    }
  }

  Future<bool?> _askUser(String peerId) async {
    final context = globalKey.currentContext;
    if (context == null) return false;
    // A dialog in a hidden, minimized or covered window would never be seen.
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
    // Closing the main window took it off the list of windows that keep RustDesk
    // running.
    await rustDeskWinManager.registerActiveWindow(kWindowMainId);
    await RdPlatformChannel.instance.raiseWindow();
    final shown = Stopwatch()..start();
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(translate('MCP connection request')),
        content: Text(translate(
            'An MCP client wants to connect to {$peerId} and take initial control. Your input is blocked until you take over. Allow?')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate('Cancel'))),
          TextButton(
              onPressed: () {
                if (shown.elapsed < mcpApprovalDelay) return;
                Navigator.of(ctx).pop(true);
              },
              child: Text(translate('OK'))),
        ],
      ),
    );
    // Remove this dialog only, even if other routes were pushed above it.
    final allowed = await navigator
        .push(route)
        .then<bool?>((allowed) => allowed ?? false)
        .timeout(const Duration(seconds: 60), onTimeout: () {
      if (route.isActive) navigator.removeRoute(route);
      return null;
    });
    return allowed;
  }
}
