import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'ai_service.dart';
import 'board_controller.dart';
import 'document.dart';
import 'gemini_ai_service.dart';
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

class _AIAssistantPanelState extends State<AIAssistantPanel> {
  static const _apiKeyName = 'ai.gemini.apiKey';
  static const _modelName = 'ai.gemini.model';
  static const _defaultModel = 'gemini-3.8-flash';

  final _apiKey = TextEditingController();
  final _model = TextEditingController(text: _defaultModel);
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
      final values = await Future.wait([
        widget.secrets.read(_apiKeyName),
        widget.secrets.read(_modelName),
      ]);
      if (!mounted) return;
      setState(() {
        _apiKey.text = values[0] ?? '';
        _model.text = values[1] ?? _defaultModel;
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
    if (key.isEmpty) throw const AIServiceException('Gemini APIキーを入力してください。');
    if (!RegExp(r'^[a-zA-Z0-9._-]{1,100}$').hasMatch(model)) {
      throw const AIServiceException('Geminiモデル名が不正です。');
    }
    await widget.secrets.write(_apiKeyName, key);
    await widget.secrets.write(_modelName, model);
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

  GeminiAIService _service() =>
      GeminiAIService(apiKey: _apiKey.text.trim(), model: _model.text.trim());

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
            title: const Text('Google Geminiへ送信'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '依頼文、ボード名・ページ名、選択した${selected.length}個のオブジェクト情報を'
                    'Gemini APIへ送信します。図形の位置・色・文字と、選択した手書き線の座標も送ります。'
                    '選択していないページや画像・音声のデータは送りません。',
                  ),
                  const SizedBox(height: 12),
                  Text('依頼: ${request.prompt}'),
                  const SizedBox(height: 8),
                  Text('選択内容:\n$content'),
                  const SizedBox(height: 12),
                  const Text(
                    'GoogleのAPI利用条件・データ取扱いが適用されます。利用料金が発生する場合があります。',
                    style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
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
      final service = _service();
      final AIProposal proposal;
      try {
        proposal = await service.propose(request, cancellation);
      } finally {
        service.close();
      }
      proposal.preview(widget.controller);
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
          const Text(
            'Google Gemini APIに接続します。APIキーが必要です。GitHub Copilotの契約とは別のサービスです。',
            style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
          ),
          TextButton.icon(
            onPressed: () => launchUrl(
              Uri.https('aistudio.google.com', '/app/apikey'),
              mode: LaunchMode.externalApplication,
            ),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('Google AI StudioでAPIキーを取得'),
          ),
          TextField(
            controller: _apiKey,
            enabled: !_loading && !_busy,
            obscureText: !_showKey,
            decoration: InputDecoration(
              labelText: 'Gemini APIキー',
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
              stale ? 'ボードが変更されたため、この案は適用できません' : 'AIの操作案',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: stale ? Colors.red : null,
              ),
            ),
            const SizedBox(height: 6),
            Text(proposal.explanation),
            const SizedBox(height: 8),
            for (final operation in proposal.operations)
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
            Wrap(
              spacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: stale || _busy ? null : _applyProposal,
                  icon: const Icon(Icons.check),
                  label: const Text('この案を適用'),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _proposal = null),
                  child: const Text('破棄'),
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
