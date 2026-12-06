import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'ai_health.dart';
import 'ai_service.dart';
import 'board_controller.dart';
import 'document.dart';
import 'gemini_ai_service.dart';
import 'openai_ai_service.dart';
import 'remote_ai_service.dart';
import 'secret_store.dart';

class AIAssistantPanel extends StatefulWidget {
  const AIAssistantPanel({
    super.key,
    required this.controller,
    required this.secrets,
  });

  final BoardController controller;
  final SecretStore secrets;

  @override
  State<AIAssistantPanel> createState() => _AIAssistantPanelState();
}

enum _Provider {
  gemini(
    id: 'gemini',
    label: 'Google Gemini',
    apiName: 'Gemini API',
    keyName: 'ai.gemini.apiKey',
    modelName: 'ai.gemini.model',
    defaultModel: GeminiAIService.defaultModel,
    keyUrl: 'https://aistudio.google.com/app/apikey',
    keyLinkLabel: 'Google AI StudioでAPIキーを取得',
    statusUrl: 'https://aistudio.google.com/status',
    note: 'Google Gemini APIに接続します。APIキーが必要です。',
    terms: 'GoogleのAPI利用条件・データ取扱いが適用されます。利用料金が発生する場合があります。',
  ),
  openAI(
    id: 'openai',
    label: 'OpenAI',
    apiName: 'OpenAI API',
    keyName: 'ai.openai.apiKey',
    modelName: 'ai.openai.model',
    defaultModel: OpenAIAIService.defaultModel,
    keyUrl: 'https://platform.openai.com/api-keys',
    keyLinkLabel: 'OpenAI PlatformでAPIキーを取得',
    statusUrl: 'https://status.openai.com',
    note: 'OpenAI APIに接続します。APIキーと従量課金の設定が必要です（ChatGPTの契約とは別です）。',
    terms: 'OpenAIのAPI利用条件・データ取扱いが適用されます。従量課金の利用料金が発生します。',
  );

  const _Provider({
    required this.id,
    required this.label,
    required this.apiName,
    required this.keyName,
    required this.modelName,
    required this.defaultModel,
    required this.keyUrl,
    required this.keyLinkLabel,
    required this.statusUrl,
    required this.note,
    required this.terms,
  });

  final String id;
  final String label;
  final String apiName;
  final String keyName;
  final String modelName;
  final String defaultModel;
  final String keyUrl;
  final String keyLinkLabel;
  final String statusUrl;
  final String note;
  final String terms;

  static _Provider fromId(String? id) =>
      values.firstWhere((p) => p.id == id, orElse: () => gemini);
}

/// Speech-to-text service for the provider chosen in the AI panel, or null
/// when no API key has been saved for it.
Future<AudioTranscriber?> savedTranscriber(SecretStore secrets) async {
  final provider = _Provider.fromId(
    await secrets.read(_AIAssistantPanelState._providerName),
  );
  final key = (await secrets.read(provider.keyName))?.trim() ?? '';
  if (key.isEmpty) return null;
  final model = await secrets.read(provider.modelName) ?? provider.defaultModel;
  return switch (provider) {
    _Provider.gemini => GeminiAIService(
      apiKey: key,
      model: model,
      timeout: const Duration(seconds: 180),
    ),
    _Provider.openAI => OpenAIAIService(apiKey: key, model: model),
  };
}

class _AIAssistantPanelState extends State<AIAssistantPanel> {
  static const _providerName = 'ai.provider';
  final _health = AIHealthMonitor.shared;

  _Provider _provider = _Provider.gemini;
  final _settings = <_Provider, ({String key, String model})>{};
  final _apiKey = TextEditingController();
  final _model = TextEditingController(text: _Provider.gemini.defaultModel);
  final _prompt = TextEditingController();
  AICancellation? _cancellation;
  AIProposal? _proposal;
  bool _loading = true;
  bool _busy = false;
  bool _showKey = false;
  bool _verified = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _cancellation?.cancel();
    _apiKey.dispose();
    _model.dispose();
    _prompt.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final provider = _Provider.fromId(
        await widget.secrets.read(_providerName),
      );
      for (final p in _Provider.values) {
        final key = await widget.secrets.read(p.keyName);
        final model = await widget.secrets.read(p.modelName);
        _settings[p] = (key: key ?? '', model: model ?? p.defaultModel);
      }
      if (!mounted) return;
      setState(() {
        _provider = provider;
        _apiKey.text = _settings[provider]!.key;
        _model.text = _settings[provider]!.model;
        _loading = false;
      });
    } on FileSystemException catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'AI設定を読み込めません: ${error.message}';
        });
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'AI設定を復号できません: ${error.message}';
        });
      }
    }
  }

  Future<void> _save() async {
    final key = _apiKey.text.trim();
    final model = _model.text.trim();
    final provider = _provider;
    if (key.isEmpty) {
      throw AIServiceException('${provider.apiName}キーを入力してください。');
    }
    if (!aiModelNamePattern.hasMatch(model)) {
      throw AIServiceException('${provider.label}のモデル名が不正です。');
    }
    await widget.secrets.write(provider.keyName, key);
    await widget.secrets.write(provider.modelName, model);
    await widget.secrets.write(_providerName, provider.id);
    _settings[provider] = (key: key, model: model);
  }

  void _selectProvider(_Provider provider) {
    if (provider == _provider) return;
    _settings[_provider] = (key: _apiKey.text, model: _model.text);
    final next = _settings[provider] ?? (key: '', model: provider.defaultModel);
    setState(() {
      _provider = provider;
      _apiKey.text = next.key;
      _model.text = next.model;
      _verified = false;
      _showKey = false;
      _proposal = null;
      _error = null;
    });
  }

  Future<void> _connect() async {
    await _run(() async {
      await _save();
      final cancellation = AICancellation();
      _cancellation = cancellation;
      final service = _service();
      try {
        await service.checkConnection(cancellation);
      } finally {
        service.close();
      }
      if (mounted) setState(() => _verified = true);
    });
  }

  RemoteAIService _service() => switch (_provider) {
    _Provider.gemini => GeminiAIService(
      apiKey: _apiKey.text.trim(),
      model: _model.text.trim(),
    ),
    _Provider.openAI => OpenAIAIService(
      apiKey: _apiKey.text.trim(),
      model: _model.text.trim(),
    ),
  };

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on AIServiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on FileSystemException catch (error) {
      if (mounted) setState(() => _error = 'AI設定を保存できません: ${error.message}');
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = 'AI設定を保護できません: ${error.message}');
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = 'AI応答を処理できません: ${error.message}');
    } on StateError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      _cancellation = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmSend(AIRequest request) async {
    final page = request.document.pages.singleWhere(
      (page) => page.id == request.pageId,
    );
    final selected = page.objects
        .where((object) => request.selectedIds.contains(object.id))
        .toList();
    final content = selected
        .map((object) {
          final label = switch (object.kind) {
            ObjectKind.text => 'テキスト: ${object.text}',
            ObjectKind.shape ||
            ObjectKind.connector => '${object.kind.name}: ${object.text}',
            ObjectKind.stroke => '手書き線 (${object.points.length}点)',
            ObjectKind.image => '画像 (画像データは送信しません)',
            ObjectKind.audio => '音声 (音声データは送信しません)',
            _ => object.kind.name,
          };
          return label.length > 180 ? '${label.substring(0, 180)}…' : label;
        })
        .join('\n');
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('${_provider.label}へ送信'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '依頼文、ボード名・ページ名、選択した${selected.length}個のオブジェクト情報を'
                    '${_provider.apiName}へ送信します。図形の位置・色・文字と、選択した手書き線の座標も送ります。'
                    '選択していないページや画像・音声のデータは送りません。',
                  ),
                  const SizedBox(height: 12),
                  Text('依頼: ${request.prompt}'),
                  const SizedBox(height: 8),
                  Text('選択内容:\n$content'),
                  if (_health.latest(_provider.id, _model.text.trim())
                      case final record? when record.isWarning) ...[
                    const SizedBox(height: 12),
                    Text(
                      '⚠ ${_model.text.trim()} の直近の状態: '
                      '${_health.describe(_provider.id, _model.text.trim())}\n'
                      '送信しても時間がかかるか、失敗する可能性があります。',
                      style: const TextStyle(color: Colors.deepOrange),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    _provider.terms,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff737d93),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('キャンセル'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('送信'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _requestProposal() async {
    final selection = Set<String>.of(widget.controller.selection);
    if (selection.isEmpty) {
      setState(() => _error = 'AIに依頼するオブジェクトを選択してください。');
      return;
    }
    if (widget.controller.selected.any(
      (object) =>
          object.kind == ObjectKind.image || object.kind == ObjectKind.audio,
    )) {
      setState(() => _error = '画像・音声はまだAIに送信できません。選択から外してください。');
      return;
    }
    final request = AIRequest(
      document: widget.controller.document,
      pageId: widget.controller.page.id,
      prompt: _prompt.text,
      selectedIds: selection,
    );
    final confirmed = await _confirmSend(request);
    if (!confirmed || !mounted) return;
    if (widget.controller.document.revision != request.document.revision ||
        widget.controller.page.id != request.pageId ||
        !setEquals(widget.controller.selection, selection)) {
      setState(() => _error = '選択内容が変わりました。もう一度依頼してください。');
      return;
    }
    await _run(() async {
      await _save();
      final cancellation = AICancellation();
      _cancellation = cancellation;
      final providerId = _provider.id;
      final model = _model.text.trim();
      final service = _service();
      final stopwatch = Stopwatch()..start();
      final AIProposal proposal;
      try {
        proposal = await service.propose(request, cancellation);
        _health.recordSuccess(providerId, model, stopwatch.elapsed);
      } on AIServiceException catch (error) {
        _health.recordFailure(providerId, model, error);
        rethrow;
      } finally {
        service.close();
      }
      if (proposal.operations.isNotEmpty) proposal.preview(widget.controller);
      if (mounted) setState(() => _proposal = proposal);
    });
  }

  void _applyProposal() {
    final proposal = _proposal;
    if (proposal == null) return;
    try {
      proposal.apply(widget.controller);
      setState(() {
        _proposal = null;
        _error = null;
      });
    } on FormatException catch (error) {
      setState(() => _error = 'AI操作案を適用できません: ${error.message}');
    } on StateError catch (error) {
      setState(() => _error = error.message);
    }
  }

  Widget _healthReport() {
    final model = _model.text.trim();
    final record = _health.latest(_provider.id, model);
    final warning = record?.isWarning ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              record == null
                  ? Icons.help_outline
                  : warning
                  ? Icons.warning_amber_rounded
                  : Icons.check_circle_outline,
              size: 16,
              color: record == null
                  ? const Color(0xff737d93)
                  : warning
                  ? Colors.deepOrange
                  : Colors.green,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '混雑状況: ${_health.describe(_provider.id, model)}',
                style: TextStyle(
                  fontSize: 12,
                  color: warning ? Colors.deepOrange : null,
                ),
              ),
            ),
          ],
        ),
        Text(
          'このアプリから同じモデルへの直近の依頼結果に基づきます。'
          '公式ステータスはモデル単位の混雑を示さないことがあります。'
          '${_provider == _Provider.gemini ? '\n接続テストはキーとモデル名を確認し、生成の確認には混雑しにくい '
                    '${GeminiAIService.connectionTestModel} を使います。' : ''}',
          style: const TextStyle(fontSize: 11, color: Color(0xff737d93)),
        ),
        TextButton.icon(
          onPressed: () => launchUrl(
            Uri.parse(_provider.statusUrl),
            mode: LaunchMode.externalApplication,
          ),
          icon: const Icon(Icons.monitor_heart_outlined, size: 16),
          label: Text('${_provider.label}の公式ステータスを開く'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final selectedCount = widget.controller.selection.length;
      final proposal = _proposal;
      final stale =
          proposal != null &&
          (proposal.documentId != widget.controller.document.id ||
              proposal.pageId != widget.controller.page.id ||
              proposal.baseRevision != widget.controller.document.revision);
      final noChange = proposal != null && proposal.operations.isEmpty;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Row(
            children: [
              Icon(Icons.auto_awesome, color: Color(0xff6366f1), size: 22),
              SizedBox(width: 8),
              Text(
                'AI Assistant',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SegmentedButton<_Provider>(
            segments: [
              for (final p in _Provider.values)
                ButtonSegment(value: p, label: Text(p.label)),
            ],
            selected: {_provider},
            showSelectedIcon: false,
            onSelectionChanged: _loading || _busy
                ? null
                : (value) => _selectProvider(value.single),
          ),
          const SizedBox(height: 8),
          Text(
            '${_provider.note} GitHub Copilotの契約とは別のサービスです。',
            style: const TextStyle(fontSize: 12, color: Color(0xff737d93)),
          ),
          TextButton.icon(
            onPressed: () => launchUrl(
              Uri.parse(_provider.keyUrl),
              mode: LaunchMode.externalApplication,
            ),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: Text(_provider.keyLinkLabel),
          ),
          TextField(
            controller: _apiKey,
            enabled: !_loading && !_busy,
            obscureText: !_showKey,
            decoration: InputDecoration(
              labelText: '${_provider.apiName}キー',
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                tooltip: _showKey ? 'キーを隠す' : 'キーを表示',
                onPressed: () => setState(() => _showKey = !_showKey),
                icon: Icon(
                  _showKey
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                ),
              ),
            ),
            onChanged: (_) => setState(() => _verified = false),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _model,
            enabled: !_loading && !_busy,
            decoration: const InputDecoration(
              labelText: 'モデル',
              isDense: true,
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() => _verified = false),
          ),
          const SizedBox(height: 6),
          _healthReport(),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: _loading || _busy ? null : _connect,
                icon: _busy
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.link),
                label: Text(_verified ? '接続を再確認' : 'キーを保存して接続テスト'),
              ),
              if (_verified)
                const Chip(
                  avatar: Icon(
                    Icons.check_circle,
                    color: Colors.green,
                    size: 18,
                  ),
                  label: Text('接続確認済み'),
                ),
            ],
          ),
          const Divider(height: 28),
          Text('依頼対象: 選択中 $selectedCount 個'),
          const SizedBox(height: 8),
          TextField(
            controller: _prompt,
            minLines: 2,
            maxLines: 4,
            maxLength: 4000,
            enabled: !_loading && !_busy,
            decoration: const InputDecoration(
              labelText: '選択した図形・文字への依頼',
              hintText: '例: 選択した手書き線からフローチャートを作成',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _loading || _busy || _apiKey.text.trim().isEmpty
                ? null
                : _requestProposal,
            icon: const Icon(Icons.auto_awesome),
            label: const Text('確認してAIに依頼'),
          ),
          if (_busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            TextButton.icon(
              onPressed: () => _cancellation?.cancel(),
              icon: const Icon(Icons.cancel_outlined),
              label: const Text('キャンセル'),
            ),
          ],
          if (proposal != null) ...[
            const Divider(height: 28),
            Text(
              noChange
                  ? 'AIは変更を提案しませんでした'
                  : stale
                  ? 'ボードが変更されたため、この案は適用できません'
                  : 'AIの操作案',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: stale && !noChange ? Colors.red : null,
              ),
            ),
            const SizedBox(height: 6),
            Text(proposal.explanation),
            const SizedBox(height: 8),
            for (final operation in proposal.operations.take(8))
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  operation.kind == AIOperationKind.create
                      ? Icons.add_circle_outline
                      : Icons.edit_outlined,
                ),
                title: Text(
                  '${operation.kind == AIOperationKind.create ? '作成' : '更新'}'
                  ' • ${operation.object.kind.name}',
                ),
                subtitle: Text(
                  operation.object.text.isEmpty
                      ? '位置: ${operation.object.bounds.left.toStringAsFixed(0)}, '
                            '${operation.object.bounds.top.toStringAsFixed(0)}'
                      : operation.object.text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (proposal.operations.length > 8)
              Text(
                '他 ${proposal.operations.length - 8} 件',
                style: const TextStyle(fontSize: 12, color: Color(0xff737d93)),
              ),
            if (proposal.replaceableIds.isNotEmpty)
              CheckboxListTile(
                key: const ValueKey('ai-replace-sources'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: proposal.replaceSources,
                onChanged: stale || _busy
                    ? null
                    : (value) => setState(
                        () => _proposal = proposal.withReplaceSources(
                          value ?? false,
                        ),
                      ),
                title: Text('元の手書き線${proposal.replaceableIds.length}本を置き換える'),
                subtitle: const Text('元の線は非表示の原本として残り、「手書きに戻す」で復元できます。'),
              ),
            Wrap(
              spacing: 8,
              children: [
                if (!noChange)
                  FilledButton.icon(
                    onPressed: stale || _busy ? null : _applyProposal,
                    icon: const Icon(Icons.check),
                    label: const Text('この案を適用'),
                  ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _proposal = null),
                  child: Text(noChange ? '閉じる' : '破棄'),
                ),
              ],
            ),
          ],
          if (_error case final error?) ...[
            const SizedBox(height: 8),
            SelectableText(
              error,
              style: const TextStyle(color: Colors.red, fontSize: 12),
            ),
          ],
        ],
      );
    },
  );
}
