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
    showToast(translate('AI settings saved'));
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
            title: Text(translate('Enable built-in AI command bar')),
            subtitle: Text(
              translate('ai-agent-enable-tip'),
              style: const TextStyle(fontSize: 12),
            ),
            value: _enabled,
            onChanged: _toggleEnabled,
          ),
          if (_enabled) ...[
            const Divider(height: 20),
            Row(
              children: [
                SizedBox(width: 130, child: Text(translate('AI provider'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _providerId,
                    isDense: true,
                    items: [
                      for (final p in kAiProviderPresets)
                        DropdownMenuItem(value: p.id, child: Text(p.label)),
                      DropdownMenuItem(
                        value: 'custom',
                        child: Text(translate('Custom (OpenAI-compatible)')),
                      ),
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
                SizedBox(width: 130, child: Text(translate('Base URL'))),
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
                SizedBox(width: 130, child: Text(translate('Model'))),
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
                SizedBox(width: 130, child: Text(translate('API key'))),
                Expanded(
                  child: TextField(
                    controller: _apiKeyCtrl,
                    obscureText: _obscureKey,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: translate('ai-api-key-hint'),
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
                SizedBox(
                    width: 130, child: Text(translate('Command bar hotkey'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _hotkey,
                    isDense: true,
                    items: [
                      DropdownMenuItem(
                        value: 'ctrl+alt+a',
                        child: Text(translate('Ctrl + Alt + A (default)')),
                      ),
                      const DropdownMenuItem(
                        value: 'ctrl+shift+k',
                        child: Text('Ctrl + Shift + K'),
                      ),
                      const DropdownMenuItem(
                        value: 'alt+shift+a',
                        child: Text('Alt + Shift + A'),
                      ),
                      DropdownMenuItem(
                        value: 'none',
                        child: Text(
                            translate('Disable hotkey (open via button only)')),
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
                SizedBox(
                    width: 130, child: Text(translate('High-risk approval'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _reviewMode,
                    isDense: true,
                    items: [
                      DropdownMenuItem(
                        value: 'matters',
                        child: Text(translate(
                            'Ask on high-risk actions only (default, recommended)')),
                      ),
                      DropdownMenuItem(
                        value: 'all',
                        child: Text(translate(
                            'Ask on every action batch (strictest)')),
                      ),
                      DropdownMenuItem(
                        value: 'never',
                        child: Text(translate(
                            'Never ask (high risk, use with caution)')),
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
                child: Text(
                  translate('ai-review-never-warning'),
                  style: const TextStyle(fontSize: 12, color: Colors.redAccent),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                SizedBox(
                    width: 130, child: Text(translate('Max rounds per task'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _maxRounds,
                    isDense: true,
                    items: [
                      DropdownMenuItem(
                        value: '20',
                        child: Text(translate('20 rounds (default)')),
                      ),
                      DropdownMenuItem(
                        value: '40',
                        child: Text(translate('40 rounds')),
                      ),
                      DropdownMenuItem(
                        value: '60',
                        child: Text(translate('60 rounds')),
                      ),
                      DropdownMenuItem(
                        value: '100',
                        child: Text(translate('100 rounds')),
                      ),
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
              title: Text(translate('Allow background web search')),
              subtitle: Text(
                translate('ai-web-search-tip'),
                style: const TextStyle(fontSize: 12),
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
                  SizedBox(
                    width: 130,
                    child: Text(translate('Search endpoint (optional)')),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _webSearchUrlCtrl,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: translate('ai-web-search-url-hint'),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const Divider(height: 22),
            Text(
              translate('Voice input (STT)'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(width: 130, child: Text(translate('Speech engine'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _sttMode,
                    isDense: true,
                    items: [
                      DropdownMenuItem(
                        value: 'local',
                        child: Text(translate(
                            'Local whisper-server (default, audio stays local)')),
                      ),
                      DropdownMenuItem(
                        value: 'groq',
                        child: Text(translate(
                            'Groq Whisper cloud (whisper-large-v3-turbo)')),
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
                  SizedBox(
                      width: 130, child: Text(translate('Local endpoint'))),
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
                  SizedBox(width: 130, child: Text(translate('Groq API key'))),
                  Expanded(
                    child: TextField(
                      controller: _groqKeyCtrl,
                      obscureText: _obscureGroqKey,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: translate('ai-groq-key-hint'),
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
                SizedBox(
                    width: 130, child: Text(translate('Speech language'))),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _sttLanguage,
                    isDense: true,
                    items: [
                      DropdownMenuItem(
                        value: 'auto',
                        child: Text(translate('Auto-detect')),
                      ),
                      const DropdownMenuItem(
                          value: 'zh', child: Text('中文 (zh)')),
                      const DropdownMenuItem(
                          value: 'en', child: Text('English (en)')),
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
                label: Text(translate('Save AI settings')),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
