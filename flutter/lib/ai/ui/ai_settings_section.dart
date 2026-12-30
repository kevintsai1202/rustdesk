// 設定頁內建 AI 控制設定區塊：啟用開關、Provider 預設、Base URL、Model、加密 API Key 與審批層級
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mcp/mcp_manager.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import '../ai_provider.dart';

/// 掛入設定頁「一般」分頁的內建 AI 設定卡片
class AiSettingsSection extends StatefulWidget {
  const AiSettingsSection({Key? key}) : super(key: key);

  @override
  State<AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends State<AiSettingsSection> {
  late bool _enabled;
  late String _providerId;
  late String _reviewMode;
  late String _maxRounds;
  late bool _enableWebSearch;
  late String _sttMode;
  late String _sttLanguage;
  late String _hotkey;
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _webSearchUrlCtrl;
  late final TextEditingController _sttUrlCtrl;
  late final TextEditingController _groqKeyCtrl;

  /// 是否遮罩顯示 API Key 與 Groq Key
  bool _obscureKey = true;
  bool _obscureGroqKey = true;

  @override
  void initState() {
    super.initState();
    _enabled = mainGetLocalBoolOptionSync(kOptionEnableAiAgent);
    final savedProvider = bind.mainGetLocalOption(key: kOptionAiProvider).trim();
    _providerId = savedProvider.isEmpty ? 'ollama' : savedProvider;
    final savedReview = bind.mainGetLocalOption(key: kOptionAiReviewMode).trim();
    _reviewMode = savedReview.isEmpty ? 'matters' : savedReview;
    final savedMaxRounds =
        bind.mainGetLocalOption(key: kOptionAiMaxRounds).trim();
    _maxRounds = const {'20', '40', '60', '100'}.contains(savedMaxRounds)
        ? savedMaxRounds
        : '20';
    final savedWebSearch =
        bind.mainGetLocalOption(key: kOptionAiEnableWebSearch).trim();
    _enableWebSearch = savedWebSearch != 'N';
    final savedSttMode = bind.mainGetLocalOption(key: kOptionAiSttMode).trim();
    _sttMode = savedSttMode == 'groq' ? 'groq' : 'local';
    final savedSttLang =
        bind.mainGetLocalOption(key: kOptionAiSttLanguage).trim();
    _sttLanguage = savedSttLang.isEmpty ? 'auto' : savedSttLang;
    final savedHotkey = bind.mainGetLocalOption(key: kOptionAiHotkey).trim();
    _hotkey = savedHotkey.isEmpty ? 'ctrl+alt+a' : savedHotkey;

    final preset = _findPreset(_providerId);
    final savedBaseUrl = bind.mainGetLocalOption(key: kOptionAiBaseUrl).trim();
    final savedModel = bind.mainGetLocalOption(key: kOptionAiModel).trim();
    final savedKey = bind.mainGetLocalOption(key: kOptionAiApiKey);
    final savedWebSearchUrl =
        bind.mainGetLocalOption(key: kOptionAiWebSearchUrl).trim();
    final savedSttUrl =
        bind.mainGetLocalOption(key: kOptionAiSttLocalUrl).trim();
    final savedGroqKey = bind.mainGetLocalOption(key: kOptionAiGroqKey);

    _baseUrlCtrl = TextEditingController(
      text: savedBaseUrl.isEmpty ? (preset?.baseUrl ?? '') : savedBaseUrl,
    );
    _modelCtrl = TextEditingController(
      text: savedModel.isEmpty ? (preset?.defaultModel ?? '') : savedModel,
    );
    _apiKeyCtrl = TextEditingController(text: savedKey);
    _webSearchUrlCtrl = TextEditingController(text: savedWebSearchUrl);
    _sttUrlCtrl = TextEditingController(
      text: savedSttUrl.isEmpty
          ? 'http://127.0.0.1:8178/inference'
          : savedSttUrl,
    );
    _groqKeyCtrl = TextEditingController(text: savedGroqKey);
  }

  @override
  void dispose() {
    _baseUrlCtrl.dispose();
    _modelCtrl.dispose();
    _apiKeyCtrl.dispose();
    _webSearchUrlCtrl.dispose();
    _sttUrlCtrl.dispose();
    _groqKeyCtrl.dispose();
    super.dispose();
  }

  /// 依 ID 尋找內建 Provider 預設值
  AiProviderPreset? _findPreset(String id) {
    for (final p in kAiProviderPresets) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// 切換內建 AI 啟用開關並同步主視窗共用 backend 生命週期
  Future<void> _toggleEnabled(bool value) async {
    await bind.mainSetLocalOption(
      key: kOptionEnableAiAgent,
      value: value ? 'Y' : '',
    );
    await McpServerManager.instance.sync();
    if (mounted) {
      setState(() => _enabled = value);
    }
  }

  /// 切換 Provider 預設並自動帶入對應的 Base URL 與預設模型
  Future<void> _selectProvider(String id) async {
    final preset = _findPreset(id);
    setState(() {
      _providerId = id;
      if (preset != null) {
        _baseUrlCtrl.text = preset.baseUrl;
        _modelCtrl.text = preset.defaultModel;
      }
    });
    await bind.mainSetLocalOption(key: kOptionAiProvider, value: id);
    if (preset != null) {
      await bind.mainSetLocalOption(
          key: kOptionAiBaseUrl, value: preset.baseUrl);
      await bind.mainSetLocalOption(
          key: kOptionAiModel, value: preset.defaultModel);
    }
  }

  /// 儲存目前輸入的 Base URL / Model / API Key 與語音辨識設定（金鑰皆於 Rust 端自動加密）
  Future<void> _saveConnectionFields() async {
    await bind.mainSetLocalOption(
        key: kOptionAiBaseUrl, value: _baseUrlCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiModel, value: _modelCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiApiKey, value: _apiKeyCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiMaxRounds, value: _maxRounds);
    await bind.mainSetLocalOption(
        key: kOptionAiEnableWebSearch, value: _enableWebSearch ? 'Y' : 'N');
    await bind.mainSetLocalOption(
        key: kOptionAiWebSearchUrl, value: _webSearchUrlCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiSttMode, value: _sttMode);
    await bind.mainSetLocalOption(
        key: kOptionAiSttLocalUrl, value: _sttUrlCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiGroqKey, value: _groqKeyCtrl.text.trim());
    await bind.mainSetLocalOption(
        key: kOptionAiSttLanguage, value: _sttLanguage);
    await bind.mainSetLocalOption(key: kOptionAiHotkey, value: _hotkey);
    showToast('AI 與語音設定已儲存');
  }

  /// 儲存高風險動作審批層級
  Future<void> _selectReviewMode(String mode) async {
    setState(() => _reviewMode = mode);
    await bind.mainSetLocalOption(key: kOptionAiReviewMode, value: mode);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('啟用內建 AI 指令列'),
            subtitle: const Text(
              '啟用後可透過遠端工具列按鈕、右下角按鈕或快捷鍵操控遠端；遠端畫面截圖將傳送至下方所選模型服務。',
              style: TextStyle(fontSize: 12),
            ),
            value: _enabled,
            onChanged: _toggleEnabled,
          ),
          if (_enabled) ...[
            const Divider(height: 20),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('AI Provider')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _providerId,
                    isDense: true,
                    items: [
                      for (final p in kAiProviderPresets)
                        DropdownMenuItem(value: p.id, child: Text(p.label)),
                      const DropdownMenuItem(
                          value: 'custom', child: Text('Custom (OpenAI-compatible)')),
                    ],
                    onChanged: (v) {
                      if (v != null) _selectProvider(v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('Base URL')),
                Expanded(
                  child: TextField(
                    controller: _baseUrlCtrl,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: 'http://127.0.0.1:11434/v1',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('Model')),
                Expanded(
                  child: TextField(
                    controller: _modelCtrl,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: 'qwen3-vl:2b-instruct / gpt-4o',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('API Key')),
                Expanded(
                  child: TextField(
                    controller: _apiKeyCtrl,
                    obscureText: _obscureKey,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '本機 Ollama 可留空；雲端 API 金鑰將加密儲存',
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscureKey ? Icons.visibility : Icons.visibility_off,
                          size: 18,
                        ),
                        onPressed: () =>
                            setState(() => _obscureKey = !_obscureKey),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('指令列熱鍵')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _hotkey,
                    isDense: true,
                    items: const [
                      DropdownMenuItem(
                        value: 'ctrl+alt+a',
                        child: Text('Ctrl + Alt + A（預設）'),
                      ),
                      DropdownMenuItem(
                        value: 'ctrl+shift+k',
                        child: Text('Ctrl + Shift + K'),
                      ),
                      DropdownMenuItem(
                        value: 'alt+shift+a',
                        child: Text('Alt + Shift + A'),
                      ),
                      DropdownMenuItem(
                        value: 'none',
                        child: Text('停用熱鍵（僅點按鈕開啟）'),
                      ),
                    ],
                    onChanged: (v) async {
                      if (v == null) return;
                      setState(() => _hotkey = v);
                      await bind.mainSetLocalOption(
                          key: kOptionAiHotkey, value: v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('高風險審批')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _reviewMode,
                    isDense: true,
                    items: const [
                      DropdownMenuItem(
                        value: 'matters',
                        child: Text('僅高風險動作詢問（預設，推薦）'),
                      ),
                      DropdownMenuItem(
                        value: 'all',
                        child: Text('每批動作皆詢問（最嚴格）'),
                      ),
                      DropdownMenuItem(
                        value: 'never',
                        child: Text('永不詢問（高風險，請謹慎使用）'),
                      ),
                    ],
                    onChanged: (v) {
                      if (v != null) _selectReviewMode(v);
                    },
                  ),
                ),
              ],
            ),
            if (_reviewMode == 'never') ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.red.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.redAccent.withOpacity(0.5)),
                ),
                child: const Text(
                  '警告：選擇「永不詢問」後，AI 將在未經確認下直接執行 Enter、刪除、快捷鍵等敏感操作。',
                  style: TextStyle(fontSize: 12, color: Colors.redAccent),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('單次最大輪數')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _maxRounds,
                    isDense: true,
                    items: const [
                      DropdownMenuItem(value: '20', child: Text('20 輪（預設）')),
                      DropdownMenuItem(value: '40', child: Text('40 輪')),
                      DropdownMenuItem(value: '60', child: Text('60 輪')),
                      DropdownMenuItem(value: '100', child: Text('100 輪')),
                    ],
                    onChanged: (v) async {
                      if (v == null) return;
                      setState(() => _maxRounds = v);
                      await bind.mainSetLocalOption(
                          key: kOptionAiMaxRounds, value: v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('允許 AI 背景上網查資料'),
              subtitle: const Text(
                '遇到不熟的錯誤訊息或步驟時，AI 可在背景使用 DuckDuckGo 或自訂搜尋端點查詢，不干擾遠端畫面。',
                style: TextStyle(fontSize: 12),
              ),
              value: _enableWebSearch,
              onChanged: (v) async {
                setState(() => _enableWebSearch = v);
                await bind.mainSetLocalOption(
                  key: kOptionAiEnableWebSearch,
                  value: v ? 'Y' : 'N',
                );
              },
            ),
            if (_enableWebSearch) ...[
              const SizedBox(height: 4),
              Row(
                children: [
                  const SizedBox(width: 110, child: Text('搜尋端點（選填）')),
                  Expanded(
                    child: TextField(
                      controller: _webSearchUrlCtrl,
                      decoration: const InputDecoration(
                        isDense: true,
                        hintText: '留空預設使用 DuckDuckGo；可填自架 SearXNG URL',
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const Divider(height: 22),
            const Text(
              '語音輸入（STT）',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('語音引擎')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _sttMode,
                    isDense: true,
                    items: const [
                      DropdownMenuItem(
                        value: 'local',
                        child: Text('本機 whisper-server（預設，錄音不出本機）'),
                      ),
                      DropdownMenuItem(
                        value: 'groq',
                        child: Text('Groq Whisper 雲端（whisper-large-v3-turbo）'),
                      ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _sttMode = v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (_sttMode == 'local')
              Row(
                children: [
                  const SizedBox(width: 110, child: Text('本機端點')),
                  Expanded(
                    child: TextField(
                      controller: _sttUrlCtrl,
                      decoration: const InputDecoration(
                        isDense: true,
                        hintText: 'http://127.0.0.1:8178/inference',
                      ),
                    ),
                  ),
                ],
              )
            else ...[
              Row(
                children: [
                  const SizedBox(width: 110, child: Text('Groq API Key')),
                  Expanded(
                    child: TextField(
                      controller: _groqKeyCtrl,
                      obscureText: _obscureGroqKey,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: 'gsk_...（將加密儲存，錄音將傳送至 Groq）',
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscureGroqKey
                                ? Icons.visibility
                                : Icons.visibility_off,
                            size: 18,
                          ),
                          onPressed: () => setState(
                              () => _obscureGroqKey = !_obscureGroqKey),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(width: 110, child: Text('辨識語言')),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _sttLanguage,
                    isDense: true,
                    items: const [
                      DropdownMenuItem(value: 'auto', child: Text('自動偵測')),
                      DropdownMenuItem(value: 'zh', child: Text('中文（zh）')),
                      DropdownMenuItem(value: 'en', child: Text('English（en）')),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _sttLanguage = v);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: ElevatedButton.icon(
                onPressed: _saveConnectionFields,
                icon: const Icon(Icons.save, size: 16),
                label: const Text('儲存 AI 設定'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
