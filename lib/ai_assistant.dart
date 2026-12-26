import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'ai_health.dart';
import 'ai_preview.dart';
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
    required this.session,
    this.viewport,
    this.onVoiceCommand,
    this.onStopVoiceCommand,
  });

  final BoardController controller;
  final SecretStore secrets;
  final AISession session;

  /// The visible world area; with no selection the request becomes an AI
  /// command for this area.
  final Rect? Function()? viewport;

  /// Records and transcribes a spoken command; returns the reviewed text.
  final Future<String?> Function()? onVoiceCommand;
  final VoidCallback? onStopVoiceCommand;

  @override
  State<AIAssistantPanel> createState() => _AIAssistantPanelState();
}

/// Japanese name of [object]'s kind for review lists.
String objectKindLabel(BoardObject object) => switch (object.kind) {
  ObjectKind.stroke => '手書き線',
  ObjectKind.text => 'テキスト',
  ObjectKind.shape => '図形 (${object.shape.name})',
  ObjectKind.connector => '接続線',
  ObjectKind.image => '画像',
  ObjectKind.group => 'グループ',
  ObjectKind.audio => '音声',
  ObjectKind.aiResult => 'AI結果',
};

/// One-tap structuring requests (§10).
const aiPresets = <(String, String)>[
  (
    'システム構成図',
    '内容をシステム構成図として整理してください。各要素の意味を推定し、同じ役割の要素は同じ図形・大きさにそろえ、'
        'グリッドに整列し、関係する要素を矢印で接続して、文字は図形の中に配置してください。',
  ),
  ('フローチャート', '内容をフローチャートとして整理してください。開始・処理・判断を適切な図形にし、流れの順に整列して矢印で接続してください。'),
  ('マインドマップ', '内容をマインドマップとして整理してください。中心のテーマから関連する項目を放射状に配置し、線で接続してください。'),
  ('整列', '要素の意味は変えずに、大きさ・間隔をそろえて整列し、接続線を整えてください。'),
  ('意味を説明', '各要素が何を表しているかを推定して説明してください。ボードは変更しないでください。'),
];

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
  final _refine = TextEditingController();
  AICancellation? _cancellation;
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
    _refine.dispose();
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
      _error = null;
    });
    widget.session.reject();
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

  /// Runs [action] showing progress; returns whether it succeeded.
  Future<bool> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    var ok = false;
    try {
      await action();
      ok = true;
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
    return ok;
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
    final viewport = request.viewport;
    final context_ = viewport == null
        ? const <BoardObject>[]
        : aiContextObjects(page, viewport, request.selectedIds);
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
                    '${context_.isEmpty ? '' : '画面に表示中の図形・テキスト・接続線${context_.length}個の概要（種類・位置・大きさ・文字）も参考情報として送ります。'}'
                    '${request.previous == null ? '' : '作り直しのため、前回の操作案の内容も送ります。'}'
                    '選択していないページや手書き線、画像・音声のデータは送りません。',
                  ),
                  const SizedBox(height: 12),
                  Text('依頼: ${request.prompt}'),
                  const SizedBox(height: 8),
                  Text(
                    selected.isEmpty
                        ? '選択内容: なし（表示中の範囲へのAIコマンド）'
                        : '選択内容:\n$content',
                  ),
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

  Future<void> _requestProposal({bool refine = false}) async {
    final session = widget.session;
    final selection = Set<String>.of(widget.controller.selection);
    final viewport = widget.viewport?.call();
    if (selection.isEmpty && viewport == null) {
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
    final previous = refine ? session.proposal : null;
    final instruction = refine ? _refine.text.trim() : session.prompt.text;
    if (refine && (previous == null || instruction.isEmpty)) return;
    final request = AIRequest(
      document: widget.controller.document,
      pageId: widget.controller.page.id,
      prompt: refine
          ? '${session.prompt.text.trim()}\n追加の指示: $instruction'
          : instruction,
      selectedIds: selection,
      viewport: viewport,
      previous: previous,
    );
    final confirmed = await _confirmSend(request);
    if (!confirmed || !mounted) return;
    if (widget.controller.document.revision != request.document.revision ||
        widget.controller.page.id != request.pageId ||
        !setEquals(widget.controller.selection, selection)) {
      setState(() => _error = '選択内容が変わりました。もう一度依頼してください。');
      return;
    }
    if (!await _run(_save) || !mounted) return;
    final providerId = _provider.id;
    final model = _model.text.trim();
    final service = _service();
    await session.propose((cancellation) async {
      final stopwatch = Stopwatch()..start();
      try {
        final proposal = await service.propose(request, cancellation);
        _health.recordSuccess(providerId, model, stopwatch.elapsed);
        return proposal;
      } on AIServiceException catch (error) {
        _health.recordFailure(providerId, model, error);
        rethrow;
      } finally {
        service.close();
      }
    });
    if (refine && mounted && session.error == null) _refine.clear();
  }

  Future<void> _voiceCommand() async {
    final record = widget.onVoiceCommand;
    if (record == null) return;
    final text = await record();
    if (text == null) return;
    widget.session.prompt.text = text;
    if (mounted) await _requestProposal();
  }

  Future<void> _preset(String prompt) async {
    widget.session.prompt.text = prompt;
    await _requestProposal();
  }

  String _describe(AIOperation operation) {
    final label = operation.label;
    final object = operation.object;
    final what = object.text.isNotEmpty ? object.text : objectKindLabel(object);
    final body = label ?? what;
    return switch (operation.kind) {
      AIOperationKind.create => '+ $body',
      AIOperationKind.update => '✎ $body',
      AIOperationKind.delete => '− $body',
    };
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

  List<Widget> _proposalView(AIProposal proposal, bool stale, bool noChange) {
    final session = widget.session;
    final busy = _busy || session.busy;
    final applyError = session.applyError;
    final operations = proposal.operations;
    const shown = 50;
    return [
      const Divider(height: 28),
      Text(
        noChange
            ? 'AIは変更を提案しませんでした'
            : stale
            ? 'ボードが変更されたため、この案は適用できません'
            : 'AIが実行する操作',
        style: TextStyle(
          fontWeight: FontWeight.w600,
          color: stale && !noChange ? Colors.red : null,
        ),
      ),
      const SizedBox(height: 6),
      Text(proposal.explanation),
      if (proposal.understanding.isNotEmpty) ...[
        const SizedBox(height: 8),
        const Text('AIの理解', style: TextStyle(fontWeight: FontWeight.w600)),
        for (final item in proposal.understanding.take(20))
          Text(
            '• ${_objectName(item.id)}: ${item.meaning}',
            style: const TextStyle(fontSize: 12),
          ),
      ],
      const SizedBox(height: 8),
      for (var i = 0; i < operations.length && i < shown; i++)
        CheckboxListTile(
          key: ValueKey('ai-op-$i'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: !session.excluded.contains(i),
          onChanged: stale || busy ? null : (_) => session.toggle(i),
          title: Text(
            _describe(operations[i]),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: operations[i].kind == AIOperationKind.delete
                  ? Colors.red.shade700
                  : null,
            ),
          ),
        ),
      if (operations.length > shown)
        Text(
          '他 ${operations.length - shown} 件（まとめて適用されます）',
          style: const TextStyle(fontSize: 12, color: Color(0xff737d93)),
        ),
      if (proposal.replaceableIds.isNotEmpty)
        CheckboxListTile(
          key: const ValueKey('ai-replace-sources'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: proposal.replaceSources,
          onChanged: stale || busy
              ? null
              : (value) => session.setReplaceSources(value ?? false),
          title: Text('元の手書き線${proposal.replaceableIds.length}本を置き換える'),
          subtitle: const Text('元の線は非表示の原本として残り、「手書きに戻す」で復元できます。'),
        ),
      if (!noChange && !stale && applyError != null)
        Text(
          applyError,
          style: const TextStyle(color: Colors.deepOrange, fontSize: 12),
        ),
      const SizedBox(height: 4),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          if (!noChange) ...[
            OutlinedButton.icon(
              key: const ValueKey('ai-preview'),
              onPressed: stale || busy || applyError != null
                  ? null
                  : () => session.showPreview(!session.previewing),
              icon: Icon(
                session.previewing
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              label: Text(session.previewing ? 'プレビューを閉じる' : 'キャンバスでプレビュー'),
            ),
            FilledButton.icon(
              key: const ValueKey('ai-apply'),
              onPressed: stale || busy || applyError != null
                  ? null
                  : session.apply,
              icon: const Icon(Icons.check),
              label: const Text('適用'),
            ),
          ],
          TextButton(
            key: const ValueKey('ai-reject'),
            onPressed: busy ? null : session.reject,
            child: Text(noChange ? '閉じる' : '拒否'),
          ),
        ],
      ),
      if (!stale) ...[
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('ai-refine'),
          controller: _refine,
          enabled: !busy,
          maxLength: 1000,
          decoration: InputDecoration(
            labelText: '追加の指示で作り直す',
            hintText: '例: サーバーは右側に縦に並べて',
            isDense: true,
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: '作り直す',
              onPressed: busy || _apiKey.text.trim().isEmpty
                  ? null
                  : () => _requestProposal(refine: true),
              icon: const Icon(Icons.refresh),
            ),
          ),
        ),
      ],
    ];
  }

  String _objectName(String id) {
    final object = widget.controller.index[id];
    if (object == null) return id;
    final text = object.text.trim();
    return text.isEmpty
        ? objectKindLabel(object)
        : clipAIText(text.replaceAll('\n', ' '), 30);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, widget.session]),
    builder: (context, _) {
      final session = widget.session;
      final selectedCount = widget.controller.selection.length;
      final proposal = session.proposal;
      final stale = session.stale;
      final noChange = proposal != null && proposal.operations.isEmpty;
      final busy = _busy || session.busy;
      final canAsk = !_loading && !busy && _apiKey.text.trim().isNotEmpty;
      final commandMode = selectedCount == 0 && widget.viewport != null;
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
          Text(
            commandMode ? '依頼対象: 表示中の範囲（AIコマンド）' : '依頼対象: 選択中 $selectedCount 個',
          ),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('ai-prompt'),
            controller: session.prompt,
            minLines: 2,
            maxLines: 4,
            maxLength: 4000,
            enabled: !_loading && !busy,
            decoration: InputDecoration(
              labelText: commandMode ? 'AIへの指示（表示中の範囲）' : '選択した図形・文字への依頼',
              hintText: commandMode
                  ? '例: カメラを追加してサーバーに接続'
                  : '例: 選択した手書き線からフローチャートを作成',
              border: const OutlineInputBorder(),
              suffixIcon: widget.onVoiceCommand == null
                  ? null
                  : session.listening
                  ? IconButton(
                      key: const ValueKey('ai-voice-stop'),
                      tooltip: '録音を終了',
                      onPressed: widget.onStopVoiceCommand,
                      icon: const Icon(Icons.stop_circle, color: Colors.red),
                    )
                  : IconButton(
                      key: const ValueKey('ai-voice'),
                      tooltip: '音声で指示',
                      onPressed: canAsk ? _voiceCommand : null,
                      icon: const Icon(Icons.mic_none),
                    ),
            ),
          ),
          if (session.listening)
            const Text(
              '音声コマンドを録音中… 話し終えたら停止ボタンを押してください。',
              style: TextStyle(fontSize: 12, color: Colors.red),
            ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final (label, prompt) in aiPresets)
                ActionChip(
                  label: Text(label),
                  onPressed: canAsk ? () => _preset(prompt) : null,
                ),
            ],
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            key: const ValueKey('ai-request'),
            onPressed: canAsk ? _requestProposal : null,
            icon: const Icon(Icons.auto_awesome),
            label: const Text('確認してAIに依頼'),
          ),
          if (session.busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            const Text(
              'AIが処理中です。キャンバスはそのまま操作できます。',
              style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
            ),
            TextButton.icon(
              onPressed: session.cancel,
              icon: const Icon(Icons.cancel_outlined),
              label: const Text('キャンセル'),
            ),
          ] else if (_busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            TextButton.icon(
              onPressed: () => _cancellation?.cancel(),
              icon: const Icon(Icons.cancel_outlined),
              label: const Text('キャンセル'),
            ),
          ],
          if (proposal != null) ..._proposalView(proposal, stale, noChange),
          if (session.error case final error?) ...[
            const SizedBox(height: 8),
            SelectableText(
              error,
              style: const TextStyle(color: Colors.red, fontSize: 12),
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
