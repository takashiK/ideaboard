import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'cloud_auth.dart';
import 'cloud_sync.dart';

Future<void> showCloudSettings(
  BuildContext context, {
  required CloudController? cloud,
  required String localPath,
}) => showDialog<void>(
  context: context,
  builder: (context) => CloudSettingsDialog(cloud: cloud, localPath: localPath),
);

String formatSyncTime(DateTime time) {
  final local = time.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}/${two(local.month)}/${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

class CloudSettingsDialog extends StatefulWidget {
  const CloudSettingsDialog({
    super.key,
    required this.cloud,
    required this.localPath,
  });
  final CloudController? cloud;
  final String localPath;

  @override
  State<CloudSettingsDialog> createState() => _CloudSettingsDialogState();
}

class _CloudSettingsDialogState extends State<CloudSettingsDialog> {
  final _ids = {
    for (final provider in CloudProvider.values)
      provider: TextEditingController(),
  };
  final _secret = TextEditingController();
  bool _working = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    final cloud = widget.cloud;
    if (cloud == null) return;
    for (final provider in CloudProvider.values) {
      _ids[provider]!.text = cloud.clientId(provider);
    }
    unawaited(cloud.googleSecret().then((s) => _secret.text = s));
  }

  @override
  void dispose() {
    for (final controller in _ids.values) {
      controller.dispose();
    }
    _secret.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _working = true;
      _message = null;
    });
    try {
      await action();
    } on OAuthException catch (error) {
      _message = error.message;
    } on SocketException catch (error) {
      _message = 'サインイン用の待ち受けを開始できません: ${error.message}';
    } on FileSystemException catch (error) {
      _message = '設定を保存できません: ${error.message}';
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cloud = widget.cloud;
    return AlertDialog(
      title: const Text('保存先とクラウド同期'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: cloud == null
              ? _local(context)
              : ListenableBuilder(
                  listenable: cloud,
                  builder: (context, _) => Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _local(context),
                      const Divider(height: 32),
                      if (cloud.provider case final provider?)
                        ..._connected(cloud, provider)
                      else
                        ..._providers(cloud),
                      if (_message case final message?) ...[
                        const SizedBox(height: 12),
                        Text(
                          message,
                          style: const TextStyle(color: Colors.red),
                        ),
                      ],
                    ],
                  ),
                ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('閉じる'),
        ),
      ],
    );
  }

  Widget _local(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('この端末の保存先', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 6),
      SelectableText(widget.localPath),
      const SizedBox(height: 6),
      const Text(
        '編集内容は常にこの端末へ自動保存されます。クラウドに接続すると、同じアカウントで接続した'
        'Windows / Android 端末間でボードを共有できます。',
        style: TextStyle(color: Color(0xff737d93), fontSize: 12),
      ),
      if (Platform.isWindows)
        TextButton.icon(
          onPressed: () => unawaited(
            Process.run('explorer', [widget.localPath]).then((_) {}),
          ),
          icon: const Icon(Icons.folder_open_outlined),
          label: const Text('フォルダを開く'),
        ),
    ],
  );

  List<Widget> _connected(CloudController cloud, CloudProvider provider) => [
    Row(
      children: [
        Icon(
          cloud.lastError == null ? Icons.cloud_done_outlined : Icons.cloud_off,
          color: cloud.lastError == null ? Colors.green : Colors.red,
        ),
        const SizedBox(width: 8),
        Text(
          '${provider.label} に接続中',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ],
    ),
    const SizedBox(height: 8),
    Text(
      provider == CloudProvider.oneDrive
          ? '保存先: OneDrive の「アプリ」フォルダ内'
          : '保存先: Google ドライブの「IdeaBoard」フォルダ',
    ),
    Text(
      cloud.busy
          ? '同期中…'
          : cloud.lastSync == null
          ? 'まだ同期していません'
          : '最終同期: ${formatSyncTime(cloud.lastSync!)}',
    ),
    if (cloud.hasPendingUpload) const Text('送信待ちの変更があります'),
    if (cloud.lastError case final error?)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text('同期エラー: $error', style: const TextStyle(color: Colors.red)),
      ),
    const SizedBox(height: 12),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        FilledButton.icon(
          onPressed: _working || cloud.busy
              ? null
              : () => _run(() => cloud.syncNow()),
          icon: const Icon(Icons.sync),
          label: const Text('今すぐ同期'),
        ),
        if (cloud.needsReconnect)
          OutlinedButton.icon(
            onPressed: _working
                ? null
                : () => _run(
                    () => cloud.connect(
                      provider,
                      clientId: _ids[provider]!.text,
                      clientSecret: _secret.text,
                    ),
                  ),
            icon: const Icon(Icons.login),
            label: const Text('再接続'),
          ),
        OutlinedButton.icon(
          onPressed: _working ? null : () => _run(cloud.disconnect),
          icon: const Icon(Icons.link_off),
          label: const Text('切断'),
        ),
      ],
    ),
    const SizedBox(height: 8),
    const Text(
      '切断してもこの端末とクラウド上のボードは削除されません。',
      style: TextStyle(color: Color(0xff737d93), fontSize: 12),
    ),
  ];

  List<Widget> _providers(CloudController cloud) => [
    const Text('クラウドに接続', style: TextStyle(fontWeight: FontWeight.w600)),
    const SizedBox(height: 4),
    const Text(
      'ブラウザでサインインします。編集の数秒後・アプリを閉じるとき・バックグラウンドに'
      '移るときに送信し、起動時・復帰時・2分ごとに他の端末の変更を取り込みます。',
      style: TextStyle(color: Color(0xff737d93), fontSize: 12),
    ),
    for (final provider in CloudProvider.values) ...[
      const SizedBox(height: 16),
      Text(provider.label, style: const TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      TextField(
        controller: _ids[provider],
        decoration: InputDecoration(
          labelText: provider == CloudProvider.oneDrive
              ? 'アプリケーション (クライアント) ID'
              : 'OAuth クライアント ID（デスクトップ アプリ）',
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
      if (provider == CloudProvider.googleDrive) ...[
        const SizedBox(height: 8),
        TextField(
          controller: _secret,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'クライアント シークレット',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
      ],
      const SizedBox(height: 8),
      FilledButton.tonalIcon(
        onPressed: _working
            ? null
            : () => _run(
                () => cloud.connect(
                  provider,
                  clientId: _ids[provider]!.text,
                  clientSecret: provider == CloudProvider.googleDrive
                      ? _secret.text
                      : null,
                ),
              ),
        icon: _working
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.cloud_outlined),
        label: Text('${provider.label} に接続'),
      ),
    ],
  ];
}
