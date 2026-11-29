import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show DartPluginRegistrant;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';
import 'package:win32/win32.dart' show WindowsException;

import 'background_sync.dart';
import 'board_controller.dart';
import 'canvas_viewport.dart';
import 'cloud_settings.dart';
import 'cloud_sync.dart';
import 'color_picker.dart';
import 'document.dart';
import 'handwriting.dart';
import 'shape_geometry.dart';
import 'storage.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
  }
  runApp(MyApp(manageWindow: Platform.isWindows, cloudSync: true));
}

/// Started by the Android upload job (BackgroundSync.kt) when the app process
/// is gone: syncs without UI and reports the outcome.
@pragma('vm:entry-point')
Future<void> backgroundSyncMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  var outcome = BackgroundOutcome.retry;
  try {
    outcome = await runBackgroundSync(await DocumentStore.open());
  } catch (error) {
    debugPrint('Background sync failed: $error');
  }
  debugPrint('Background sync: ${outcome.name}');
  await BackgroundSyncChannel.finished(outcome);
}

class MyApp extends StatefulWidget {
  const MyApp({
    super.key,
    this.store,
    this.manageWindow = false,
    this.cloudSync = false,
  });
  final DocumentStore? store;
  final bool manageWindow;
  final bool cloudSync;
  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp>
    with WidgetsBindingObserver, WindowListener {
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  final _navigator = GlobalKey<NavigatorState>();
  DocumentStore? _store;
  DocumentSaveQueue? _saveQueue;
  CloudController? _cloud;
  List<BoardDocument> _documents = [];
  BoardDocument? _opened;

  /// Bumped when the opened board is replaced by a version from the cloud.
  int _generation = 0;
  Timer? _saveTimer;
  String? _loadError;
  bool _loading = true;
  bool _closing = false;
  bool _busy = false;

  /// Whether the Android upload job was queued since the app last resumed.
  bool _uploadJobQueued = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.manageWindow) windowManager.addListener(this);
    _initialize();
  }

  Future<void> _initialize() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      // A background upload job (Android) may still be using the files.
      if (widget.cloudSync) await BackgroundSyncChannel.waitIdle();
      final store = widget.store ?? await DocumentStore.open();
      final documents = await store.loadAll();
      if (!mounted) return;
      setState(() {
        _store = store;
        _saveQueue = DocumentSaveQueue(
          store,
          onStatus: () {
            if (mounted) setState(() {});
          },
          onError: _showError,
        );
        _documents = documents;
        _loading = false;
      });
      if (store.quarantined.isNotEmpty) {
        _showError(
          FormatException(
            '読み込めないファイルを quarantine フォルダへ退避しました: '
            '${store.quarantined.join(', ')}',
          ),
        );
      }
      if (widget.cloudSync && _cloud == null) await _startCloud(store);
    } on FileSystemException catch (error) {
      _startupFailed(error);
    } on FormatException catch (error) {
      _startupFailed(error);
    } on PlatformException catch (error) {
      _startupFailed(error);
    } on MissingPlatformDirectoryException catch (error) {
      _startupFailed(error);
    }
  }

  void _startupFailed(Object error) {
    if (mounted) {
      setState(() {
        _loadError = '$error';
        _loading = false;
      });
    }
  }

  Future<void> _startCloud(DocumentStore store) async {
    final cloud = createCloudController(
      store,
      documents: () => _documents,
      adopt: _adoptRemote,
      flushLocal: _flush,
      launch: (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
    );
    cloud.addListener(_cloudChanged);
    _cloud = cloud;
    BackgroundSyncChannel.handleRequests(_backgroundRequest);
    try {
      await cloud.load();
    } on PlatformException catch (error) {
      _showError('クラウド同期を開始できません: ${error.message}');
    } on FileSystemException catch (error) {
      _showError('クラウド同期を開始できません: ${error.message}');
    }
  }

  void _cloudChanged() {
    if (!mounted) return;
    final copies = _cloud!.takeConflicts();
    if (copies.isNotEmpty) {
      _messenger.currentState?.showSnackBar(
        SnackBar(
          content: Text(
            '別の端末でも編集されていたため、そちらの内容を別のボードとして保存しました: '
            '${copies.join(', ')}',
          ),
          duration: const Duration(seconds: 10),
        ),
      );
    }
    setState(() {});
  }

  /// Stores a board received from the cloud and shows it in place of the
  /// local copy (which the sync engine verified has no unsynced edits).
  BoardDocument _adoptRemote(BoardDocument remote) {
    final queue = _saveQueue!;
    final known = _documents
        .where((d) => d.id == remote.id)
        .fold(queue.revisionOf(remote.id), (r, d) => math.max(r, d.revision));
    final stored = BoardDocument(
      id: remote.id,
      name: remote.name,
      pages: remote.pages,
      updatedAt: remote.updatedAt,
      revision: math.max(remote.revision, known + 1),
    );
    queue.enqueue(stored);
    _documents = [..._documents.where((d) => d.id != stored.id), stored]
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (_opened?.id == stored.id) {
      _opened = stored;
      _generation++;
    }
    _scheduleFlush();
    if (mounted) setState(() {});
    return stored;
  }

  void _showError(Object error) {
    _messenger.currentState?.showSnackBar(
      SnackBar(
        content: Text('操作に失敗しました: $error'),
        duration: const Duration(seconds: 8),
      ),
    );
  }

  void _changed(BoardDocument document) {
    _saveQueue!.enqueue(document);
    _documents = [document, ..._documents.where((d) => d.id != document.id)];
    _scheduleFlush();
    _cloud?.markChanged();
    if (mounted) setState(() {});
  }

  void _scheduleFlush() {
    _saveTimer?.cancel();
    _saveTimer = Timer(
      const Duration(milliseconds: 600),
      () => unawaited(_flush()),
    );
  }

  Future<bool> _flush() async {
    _saveTimer?.cancel();
    return await _saveQueue?.flush() ?? true;
  }

  /// Saves locally and uploads right away (the toolbar save button).
  Future<bool> _saveNow() async {
    if (!await _flush()) return false;
    final cloud = _cloud;
    if (cloud == null || !cloud.connected) return true;
    final uploaded = await cloud.syncNow(pull: false);
    if (!uploaded) _showError('クラウドに送信できません: ${cloud.lastError}');
    return true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _uploadJobQueued = false;
    } else {
      unawaited(_flush());
      // Android may kill the process at any moment once the app is hidden;
      // the job finishes the upload (after reconnecting if offline) even then.
      if (state != AppLifecycleState.inactive &&
          !_uploadJobQueued &&
          (_cloud?.connected ?? false)) {
        _uploadJobQueued = true;
        unawaited(BackgroundSyncChannel.schedule());
      }
    }
    _cloud?.lifecycleChanged(state);
  }

  /// The Android upload job asks the running app to save and upload.
  Future<BackgroundOutcome> _backgroundRequest() async {
    final saved = await _flush();
    final cloud = _cloud;
    if (cloud == null || !cloud.connected) return BackgroundOutcome.done;
    final uploaded = await cloud.syncNow(pull: false);
    return (saved && uploaded) || cloud.needsReconnect
        ? BackgroundOutcome.done
        : BackgroundOutcome.retry;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.manageWindow) windowManager.removeListener(this);
    _saveTimer?.cancel();
    _cloud
      ?..removeListener(_cloudChanged)
      ..dispose();
    super.dispose();
  }

  Future<void> _newBoard() async {
    if (_busy || _closing) return;
    setState(() => _busy = true);
    try {
      final board = BoardDocument.empty();
      _changed(board);
      if (await _flush() && mounted) setState(() => _opened = board);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importBoard() async {
    if (_busy || _closing) return;
    setState(() => _busy = true);
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
        withData: true,
      );
      if (picked == null) return;
      final bytes = picked.files.single.bytes;
      if (bytes == null) throw const FormatException('ファイルの内容を読み込めません。');
      if (bytes.length > maxDocumentBytes) {
        throw const FormatException('256MBを超えるドキュメントは読み込めません。');
      }
      final imported = BoardDocument.decode(utf8.decode(bytes));
      // Import as a copy; never silently overwrite a newer local document.
      final copy = BoardDocument(
        id: newId(),
        name: '${imported.name}（読み込み）',
        pages: imported.pages,
        revision: 0,
        updatedAt: DateTime.now(),
      );
      _changed(copy);
      if (await _flush() && mounted) setState(() => _opened = copy);
    } on FormatException catch (error) {
      _showError(error);
    } on PlatformException catch (error) {
      _showError(error);
    } on FileSystemException catch (error) {
      _showError(error);
    } on WindowsException catch (error) {
      _showError(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void onWindowClose() async {
    if (_closing) return;
    setState(() => _closing = true);
    FocusManager.instance.primaryFocus?.unfocus();
    await WidgetsBinding.instance.endOfFrame;
    var exit = false;
    try {
      exit = _store == null || await _flush() && await _uploadBeforeExit();
    } finally {
      if (exit) {
        await windowManager.destroy();
      } else if (mounted) {
        setState(() => _closing = false);
      }
    }
  }

  /// Returns true when the app may exit: uploads pending changes (bounded by
  /// a timeout) and, if that fails, lets the user retry, exit or keep working.
  Future<bool> _uploadBeforeExit() async {
    final cloud = _cloud;
    if (cloud == null || !cloud.connected) return true;
    while (true) {
      final uploaded = await cloud
          .syncNow(pull: false)
          .timeout(const Duration(seconds: 20), onTimeout: () => false);
      final context = _navigator.currentContext;
      if (uploaded || !cloud.hasPendingUpload || context == null) return true;
      if (!context.mounted) return true;
      final choice = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('クラウドに送信できませんでした'),
          content: Text(
            '${cloud.lastError ?? '時間内に送信が完了しませんでした。'}\n\n'
            '変更はこの端末に保存済みです。終了した場合は次回起動時に自動で送信されます。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop('cancel'),
              child: const Text('アプリに戻る'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop('exit'),
              child: const Text('このまま終了'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop('retry'),
              child: const Text('再試行'),
            ),
          ],
        ),
      );
      if (choice == 'exit') return true;
      if (choice != 'retry') return false;
    }
  }

  String get _saveLabel {
    final queue = _saveQueue!;
    if (queue.lastError != null) return '保存失敗 — 再試行';
    if (queue.isSaving || queue.hasPending) return '保存中…';
    final cloud = _cloud;
    if (cloud == null || !cloud.connected) return '保存済み';
    if (cloud.busy) return 'クラウドと同期中…';
    if (cloud.lastError != null) return '保存済み（クラウド未同期）';
    if (cloud.hasPendingUpload) return '保存済み（クラウド送信待ち）';
    return 'クラウド同期済み';
  }

  void _openSettings() {
    final context = _navigator.currentContext;
    if (context == null || _store == null) return;
    unawaited(
      showCloudSettings(
        context,
        cloud: _cloud,
        localPath: _store!.directory.path,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'IdeaBoard',
    navigatorKey: _navigator,
    scaffoldMessengerKey: _messenger,
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xff6366f1),
        surface: Colors.white,
      ),
      scaffoldBackgroundColor: const Color(0xfff5f6fb),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      dividerTheme: const DividerThemeData(
        color: Color(0xffe8eaf2),
        thickness: 1,
      ),
    ),
    home: _loading
        ? const Scaffold(body: Center(child: CircularProgressIndicator()))
        : _loadError != null
        ? Scaffold(
            appBar: AppBar(title: const Text('IdeaBoard')),
            body: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.error_outline,
                        size: 48,
                        color: Colors.red,
                      ),
                      const SizedBox(height: 16),
                      const Text('保存されたボードを読み込めません。元のファイルは変更していません。'),
                      const SizedBox(height: 12),
                      SelectableText(_loadError!),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: _initialize,
                        child: const Text('再試行'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          )
        : _opened == null
        ? HomePage(
            documents: _documents,
            onNew: _busy || _closing ? null : _newBoard,
            onImport: _busy || _closing ? null : _importBoard,
            onSettings: _openSettings,
            cloudProvider: _cloud?.provider?.label,
            cloudError: _cloud?.lastError != null,
            onOpen: (d) {
              if (!_busy && !_closing) setState(() => _opened = d);
            },
          )
        : CanvasPage(
            key: ValueKey('${_opened!.id}#$_generation'),
            document: _opened!,
            enabled: !_closing,
            onChanged: _changed,
            onError: _showError,
            saveLabel: _saveLabel,
            saveFailed: _saveQueue!.lastError != null,
            onSave: _saveNow,
            onBack: () async {
              if (await _flush() && mounted) setState(() => _opened = null);
            },
          ),
  );
}

class HomePage extends StatelessWidget {
  const HomePage({
    super.key,
    required this.documents,
    required this.onNew,
    required this.onImport,
    required this.onOpen,
    this.onSettings,
    this.cloudProvider,
    this.cloudError = false,
  });
  final List<BoardDocument> documents;
  final VoidCallback? onNew;
  final VoidCallback? onImport;
  final ValueChanged<BoardDocument> onOpen;
  final VoidCallback? onSettings;
  final String? cloudProvider;
  final bool cloudError;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Row(
        children: [
          Icon(Icons.blur_on, color: Color(0xff6366f1)),
          SizedBox(width: 10),
          Text('IdeaBoard', style: TextStyle(fontWeight: FontWeight.w700)),
        ],
      ),
      actions: [
        if (onSettings != null)
          IconButton(
            tooltip: cloudProvider == null
                ? '保存先とクラウド同期'
                : '$cloudProvider と同期中',
            onPressed: onSettings,
            icon: Icon(
              cloudProvider == null
                  ? Icons.cloud_outlined
                  : cloudError
                  ? Icons.cloud_off
                  : Icons.cloud_done_outlined,
              color: cloudError ? Colors.red : null,
            ),
          ),
        IconButton(
          tooltip: 'JSONを読み込む',
          onPressed: onImport,
          icon: const Icon(Icons.file_open_outlined),
        ),
        const SizedBox(width: 12),
      ],
    ),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1200),
        child: CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(24, 40, 24, 24),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '思いつきを、自由につなごう。',
                      style: Theme.of(context).textTheme.headlineMedium
                          ?.copyWith(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '描く、書く、並べる。アイデアが広がる無限のホワイトボード。',
                      style: TextStyle(color: Color(0xff737d93)),
                    ),
                    const SizedBox(height: 28),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        FilledButton.icon(
                          onPressed: onNew,
                          icon: const Icon(Icons.add),
                          label: const Text('新しいボード'),
                        ),
                        OutlinedButton.icon(
                          onPressed: onImport,
                          icon: const Icon(Icons.file_open_outlined),
                          label: const Text('ボードを読み込む'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 40),
                    Text(
                      '最近のボード',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ],
                ),
              ),
            ),
            if (documents.isEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(48),
                  child: Column(
                    children: [
                      Icon(
                        Icons.draw_outlined,
                        size: 64,
                        color: Color(0xff9da5bd),
                      ),
                      SizedBox(height: 20),
                      Text('最初のアイデアから始めましょう。'),
                      SizedBox(height: 8),
                      Text(
                        cloudProvider == null
                            ? 'ボードはこの端末に自動保存されます。'
                            : 'ボードはこの端末に自動保存され、$cloudProvider と同期されます。',
                      ),
                    ],
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                sliver: SliverLayoutBuilder(
                  builder: (context, constraints) {
                    final count = math.max(
                      1,
                      (constraints.crossAxisExtent / 300).floor(),
                    );
                    return SliverGrid(
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: count,
                        mainAxisExtent: 240,
                        mainAxisSpacing: 16,
                        crossAxisSpacing: 16,
                      ),
                      delegate: SliverChildBuilderDelegate((context, i) {
                        final document = documents[i];
                        return Card(
                          clipBehavior: Clip.antiAlias,
                          elevation: 0,
                          child: InkWell(
                            onTap: () => onOpen(document),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Container(
                                    width: double.infinity,
                                    color: const Color(0xffeef0fb),
                                    child: const Icon(
                                      Icons.dashboard_outlined,
                                      size: 48,
                                      color: Color(0xff8185d9),
                                    ),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.all(16),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        document.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        '${document.pages.length}ページ • '
                                        '${document.updatedAt.toLocal().toString().substring(0, 16)}',
                                        style: const TextStyle(
                                          color: Color(0xff737d93),
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }, childCount: documents.length),
                    );
                  },
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 40)),
          ],
        ),
      ),
    ),
  );
}

class CanvasPage extends StatefulWidget {
  const CanvasPage({
    super.key,
    required this.document,
    required this.onChanged,
    required this.onBack,
    required this.onSave,
    required this.onError,
    required this.saveLabel,
    required this.saveFailed,
    this.enabled = true,
    this.recognizer,
  });
  final bool enabled;
  final HandwritingRecognizer? recognizer;
  final BoardDocument document;
  final ValueChanged<BoardDocument> onChanged;
  final Future<void> Function() onBack;
  final Future<bool> Function() onSave;
  final void Function(Object) onError;
  final String saveLabel;
  final bool saveFailed;
  @override
  State<CanvasPage> createState() => _CanvasPageState();
}

class _CanvasPageState extends State<CanvasPage> {
  late final BoardController _board;
  final ViewTransform _view = ViewTransform();
  BoardTool _tool = BoardTool.pen;
  ShapePreset _preset = basicPresets.first;
  DrawStyle _style = const DrawStyle();
  EraserMode _eraserMode = EraserMode.partial;
  bool _snap = false;
  bool _leftPanel = true;
  bool _rightPanel = true;
  bool _fingerDrawing = false;
  int _lastRevision = 0;
  Size _canvasSize = Size.zero;
  final List<String> _pendingInk = [];
  late final HandwritingRecognizer _recognizer =
      widget.recognizer ?? createPlatformRecognizer();

  @override
  void initState() {
    super.initState();
    _board = BoardController(widget.document);
    _lastRevision = widget.document.revision;
    _board.addListener(_changed);
  }

  void _changed() {
    if (_lastRevision != _board.document.revision) {
      _lastRevision = _board.document.revision;
      widget.onChanged(_board.document);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _board.removeListener(_changed);
    _board.dispose();
    super.dispose();
  }

  Future<String?> _askText(
    String title,
    String initial, {
    bool multiline = false,
  }) async {
    return showDialog<String>(
      context: context,
      builder: (context) => _TextInputDialog(
        title: title,
        initial: initial,
        multiline: multiline,
      ),
    );
  }

  Future<void> _editText(Offset position, BoardObject? original) async {
    if (original != null && original.kind != ObjectKind.text) {
      await _editLabel(original);
      return;
    }
    final pageId = _board.page.id;
    final layer = original?.layerId ?? _board.activeLayerId;
    if (layer == null) {
      widget.onError(StateError('表示中の編集可能なレイヤーがありません。'));
      return;
    }
    final text = await _askText(
      original == null ? 'テキストを追加' : 'テキストを編集',
      original?.text ?? '',
      multiline: true,
    );
    if (!mounted || !widget.enabled || text == null || text.trim().isEmpty) {
      return;
    }
    if (_board.page.id != pageId) {
      widget.onError(StateError('ページが変更されました。もう一度お試しください。'));
      return;
    }
    final fontSize = original?.width ?? _style.fontSize;
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: fontSize),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: original?.bounds.width ?? 320);
    try {
      if (original != null) {
        _board.replaceObjects([
          original.copyWith(
            text: text,
            bounds: Rect.fromLTWH(
              position.dx,
              position.dy,
              original.bounds.width,
              painter.height + 8,
            ),
          ),
        ]);
      } else {
        _board.addObjects([
          BoardObject(
            id: newId(),
            kind: ObjectKind.text,
            bounds: Rect.fromLTWH(
              position.dx,
              position.dy,
              math.max(40, painter.width + 8),
              painter.height + 8,
            ),
            text: text,
            width: fontSize,
            color: _style.color,
            layerId: layer,
          ),
        ]);
      }
      setState(() => _tool = BoardTool.select);
    } on StateError catch (error) {
      widget.onError(error);
    } on FormatException catch (error) {
      widget.onError(error);
    }
  }

  /// Edits the label shown inside a shape or along a line.
  Future<void> _editLabel(BoardObject original) async {
    final pageId = _board.page.id;
    final text = await _askText('ラベルを編集', original.text, multiline: true);
    if (!mounted || !widget.enabled || text == null) return;
    final current = _board.index[original.id];
    if (_board.page.id != pageId || current == null) {
      widget.onError(StateError('対象の図形が見つかりません。'));
      return;
    }
    _apply([current], (o) => o.copyWith(text: text.trim()));
  }

  void _apply(
    List<BoardObject> objects,
    BoardObject Function(BoardObject) change,
  ) {
    if (objects.isEmpty) return;
    try {
      _board.replaceObjects(objects.map(change).toList());
    } on StateError catch (error) {
      widget.onError(error);
    } on FormatException catch (error) {
      widget.onError(error);
    }
  }

  void _run(VoidCallback action) {
    try {
      action();
    } on StateError catch (error) {
      widget.onError(error);
    } on FormatException catch (error) {
      widget.onError(error);
    }
  }

  List<BoardObject> get _pendingStrokes => [
    for (final id in _pendingInk)
      if (_board.index[id] case final o?
          when o.kind == ObjectKind.stroke && _board.isEditable(o))
        o,
  ];

  /// Recognises the selected strokes (or, with [pending], the strokes just
  /// written with the handwriting tool) and replaces them with text, keeping
  /// the original ink.
  Future<void> _convertHandwriting({bool pending = false}) async {
    final selected = _board.selected;
    final strokes = pending
        ? _pendingStrokes
        : selected.every((o) => o.kind == ObjectKind.stroke)
        ? selected
        : <BoardObject>[];
    if (strokes.isEmpty) {
      widget.onError(StateError('変換する手書きを書くか選択してください。'));
      return;
    }
    final pageId = _board.page.id;
    final candidates = _recognizer.isSupported
        ? _recognizer.recognize(strokes)
        : Future<List<String>>.error(
            StateError('この端末では手書き認識に対応していません。文字を入力してください。'),
          );
    final text = await showHandwritingDialog(
      context,
      strokes: strokes,
      candidates: candidates,
    );
    if (!mounted || !widget.enabled || text == null) return;
    if (_board.page.id != pageId) {
      widget.onError(StateError('ページが変更されました。もう一度お試しください。'));
      return;
    }
    final ids = strokes.map((s) => s.id).toList();
    _run(() {
      _board.convertHandwriting(
        ids,
        recognizedText(strokes, text, strokes.first.layerId),
      );
      // Converted ink must not come back as "pending" after a restore.
      setState(
        pending
            ? _pendingInk.clear
            : () => _pendingInk.removeWhere(ids.contains),
      );
    });
  }

  Future<void> _image() async {
    final pageId = _board.page.id;
    final layer = _board.activeLayerId;
    if (layer == null) {
      widget.onError(StateError('表示中の編集可能なレイヤーがありません。'));
      return;
    }
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
        withData: true,
      );
      if (picked == null || !mounted) return;
      final bytes = picked.files.single.bytes;
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('画像を読み込めません。');
      }
      if (bytes.length > 20 * 1024 * 1024) {
        throw const FormatException('画像は20MB以下にしてください。');
      }
      final frame = await decodeBoardImage(bytes);
      final ratio = frame.image.height / frame.image.width;
      frame.image.dispose();
      if (!mounted || !widget.enabled) return;
      if (_board.page.id != pageId) throw StateError('画像の読み込み中にページが変更されました。');
      final center = _view.toWorld(_canvasSize.center(Offset.zero));
      final size = Size(320, 320 * ratio);
      _board.addObjects([
        BoardObject(
          id: newId(),
          kind: ObjectKind.image,
          bounds: Rect.fromCenter(
            center: center,
            width: size.width,
            height: size.height,
          ),
          layerId: layer,
          data: base64Encode(bytes),
        ),
      ]);
      setState(() => _tool = BoardTool.select);
    } on PlatformException catch (error) {
      widget.onError(error);
    } on StateError catch (error) {
      widget.onError(error);
    } on FormatException catch (error) {
      widget.onError(error);
    } on WindowsException catch (error) {
      widget.onError(error);
    }
  }

  Future<void> _export() async {
    try {
      final bytes = Uint8List.fromList(utf8.encode(_board.document.encode()));
      if (bytes.length > maxDocumentBytes) {
        throw const FormatException(
          '256MBを超えるため書き出せません（読み込み上限と同じ）。画像を減らしてください。',
        );
      }
      final name = _board.document.name.replaceAll(
        RegExp(r'[<>:"/\\|?*\x00-\x1f]'),
        '_',
      );
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'ボードをJSONとして保存',
        fileName: '${name.isEmpty ? 'board' : name}.json',
        type: FileType.custom,
        allowedExtensions: ['json'],
        bytes: bytes,
      );
      if (path == null || !mounted) return;
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('JSONボードを保存しました。')));
      }
    } on FormatException catch (error) {
      widget.onError(error);
    } on PlatformException catch (error) {
      widget.onError(error);
    } on FileSystemException catch (error) {
      widget.onError(error);
    } on WindowsException catch (error) {
      widget.onError(error);
    }
  }

  void _delete() {
    try {
      _board.deleteSelection();
    } on StateError catch (error) {
      widget.onError(error);
    }
  }

  void _zoom(double factor) {
    setState(() => _view.zoomAt(_canvasSize.center(Offset.zero), factor));
  }

  void _fit() {
    final objects = _board.page.objects.where(_board.isVisible);
    if (objects.isEmpty) {
      setState(() {
        _view.scale = 1;
        _view.translation = const Offset(80, 80);
      });
      return;
    }
    var bounds = objects.first.bounds;
    for (final object in objects.skip(1)) {
      bounds = bounds.expandToInclude(object.bounds);
    }
    final padding = math.min(80.0, _canvasSize.shortestSide / 4);
    setState(() {
      _view.scale = math
          .min(
            (_canvasSize.width - padding * 2) / math.max(1, bounds.width),
            (_canvasSize.height - padding * 2) / math.max(1, bounds.height),
          )
          .clamp(0.05, 8.0);
      _view.translation =
          _canvasSize.center(Offset.zero) - bounds.center * _view.scale;
    });
  }

  Future<void> _showPages() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.7,
        child: AnimatedBuilder(
          animation: _board,
          builder: (context, _) => _pagesPanel(compact: true),
        ),
      ),
    );
  }

  Future<void> _showAI() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => const SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(24),
          child: AIConnectionPanel(),
        ),
      ),
    );
  }

  Widget _pagesPanel({bool compact = false}) => SizedBox(
    width: compact ? null : 224,
    child: ListView(
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        _panelHeading('ページ', Icons.add, _board.addPage),
        for (final page in _board.document.pages)
          ListTile(
            dense: true,
            leading: const Icon(Icons.description_outlined, size: 20),
            title: Text(page.name),
            selected: page.id == _board.page.id,
            selectedTileColor: const Color(0xffeef0ff),
            onTap: () {
              _board.switchPage(page.id);
              setState(() {
                _view.scale = 1;
                _view.translation = const Offset(80, 80);
              });
              if (compact) {
                Navigator.pop(context);
              }
            },
          ),
        const Divider(height: 32),
        _panelHeading('レイヤー', Icons.add, _board.addLayer),
        for (final layer in _board.page.layers)
          ListTile(
            dense: true,
            title: Text(layer.name, style: const TextStyle(fontSize: 12)),
            subtitle: layer.id == _board.activeLayerId
                ? const Text(
                    '描画先',
                    style: TextStyle(fontSize: 11, color: Color(0xff6366f1)),
                  )
                : null,
            leading: IconButton(
              tooltip: layer.visible ? 'レイヤーを非表示' : 'レイヤーを表示',
              icon: Icon(
                layer.visible
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 18,
              ),
              onPressed: () =>
                  _board.updateLayer(layer.copyWith(visible: !layer.visible)),
            ),
            trailing: IconButton(
              tooltip: layer.locked ? 'ロックを解除' : 'レイヤーをロック',
              icon: Icon(
                layer.locked ? Icons.lock_outline : Icons.lock_open_outlined,
                size: 18,
              ),
              onPressed: () =>
                  _board.updateLayer(layer.copyWith(locked: !layer.locked)),
            ),
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          ),
      ],
    ),
  );

  Widget _panelHeading(String label, IconData icon, VoidCallback action) =>
      Padding(
        padding: const EdgeInsets.only(left: 16, right: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(
              tooltip: '$labelを追加',
              icon: Icon(icon, size: 18),
              onPressed: action,
            ),
          ],
        ),
      );

  Widget _sectionTitle(String label) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 6),
    child: Text(
      label,
      style: const TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: Color(0xff737d93),
      ),
    ),
  );

  Widget _colorButton(
    String label,
    int? color, {
    required ValueChanged<int?> onChanged,
    bool allowNone = false,
    Key? key,
  }) => OutlinedButton(
    key: key,
    onPressed: () async {
      final choice = await showColorPicker(
        context,
        initial: color,
        title: label,
        allowNone: allowNone,
      );
      if (choice != null && mounted) onChanged(choice.color);
    },
    style: OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 10),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _ColorDot(color),
        const SizedBox(width: 6),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    ),
  );

  Widget _menu<T>({
    required String tooltip,
    required Widget child,
    required List<T> values,
    required Widget Function(T) item,
    required ValueChanged<T> onSelected,
    T? selected,
    Key? key,
  }) => PopupMenuButton<T>(
    key: key,
    tooltip: tooltip,
    initialValue: selected,
    onSelected: onSelected,
    itemBuilder: (context) => [
      for (final value in values)
        PopupMenuItem(value: value, child: item(value)),
    ],
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      child: child,
    ),
  );

  Widget _properties() {
    final selected = _board.selected;
    final single = selected.length == 1 ? selected.single : null;
    final lines = selected.where(isLineObject).toList();
    final closed = selected.where(isClosedShape).toList();
    final texts = selected.where((o) => o.kind == ObjectKind.text).toList();
    final strokable = selected
        .where((o) => o.kind != ObjectKind.text && o.kind != ObjectKind.image)
        .toList();
    final fillable = [...closed, ...texts];
    final labelled = [...closed, ...lines];
    final strokesOnly =
        selected.isNotEmpty &&
        selected.every((o) => o.kind == ObjectKind.stroke);
    final restorable =
        single != null &&
        single.kind == ObjectKind.text &&
        single.sourceIds.any(
          (id) =>
              _board.index[id]?.layerId == BoardController.handwritingLayerId,
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                '選択オブジェクト',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            if (selected.isNotEmpty) ...[
              IconButton(
                tooltip: '複製 (Ctrl+D)',
                onPressed: () => _run(_board.duplicateSelection),
                icon: const Icon(Icons.copy_all_outlined, size: 20),
              ),
              IconButton(
                tooltip: '選択を削除',
                onPressed: _delete,
                icon: const Icon(Icons.delete_outline, size: 20),
              ),
            ],
          ],
        ),
        if (selected.isEmpty)
          const Text(
            '選択ツールでオブジェクトを選んで、移動・変形・スタイル変更ができます。'
            'ダブルクリックで図形にラベルを入力できます。',
            style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
          )
        else ...[
          Text(
            single == null
                ? '${selected.length}件を選択中'
                : single.kind == ObjectKind.shape
                ? _shapeLabel(single.shape)
                : _objectLabel(single.kind),
            style: const TextStyle(fontSize: 12),
          ),
          if (strokesOnly || restorable) ...[
            const SizedBox(height: 8),
            if (strokesOnly)
              FilledButton.tonalIcon(
                key: const ValueKey('convert-handwriting'),
                onPressed: _convertHandwriting,
                icon: const Icon(Icons.text_fields, size: 16),
                label: const Text('文字に変換'),
              ),
            if (restorable)
              OutlinedButton.icon(
                key: const ValueKey('restore-handwriting'),
                onPressed: () =>
                    _run(() => _board.restoreHandwriting(single.id)),
                icon: const Icon(Icons.gesture, size: 16),
                label: const Text('手書きに戻す'),
              ),
          ],
          _sectionTitle('スタイル'),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _colorButton(
                texts.length == selected.length ? '文字色' : '線の色',
                selected.first.color,
                key: const ValueKey('prop-color'),
                onChanged: (c) {
                  setState(() => _style = _style.copyWith(color: c));
                  _apply(selected, (o) => o.copyWith(color: c));
                },
              ),
              if (fillable.isNotEmpty)
                _colorButton(
                  '塗りつぶし',
                  fillable.first.fillColor,
                  allowNone: true,
                  key: const ValueKey('prop-fill'),
                  onChanged: (c) =>
                      _apply(fillable, (o) => o.copyWith(fillColor: c)),
                ),
              if (labelled.isNotEmpty)
                _colorButton(
                  'ラベル色',
                  labelled.first.textColor,
                  onChanged: (c) =>
                      _apply(labelled, (o) => o.copyWith(textColor: c)),
                ),
            ],
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (strokable.isNotEmpty)
                _menu<double>(
                  tooltip: '線幅',
                  values: const [1, 2, 3, 5, 8, 12, 20],
                  selected: strokable.first.width,
                  item: (w) => Text('${w.toStringAsFixed(0)} px'),
                  onSelected: (w) =>
                      _apply(strokable, (o) => o.copyWith(width: w)),
                  child: Text(
                    '線幅 ${strokable.first.width.toStringAsFixed(1)}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              if ([...lines, ...closed].isNotEmpty)
                _menu<LineDash>(
                  tooltip: '線種',
                  values: LineDash.values,
                  selected: [...lines, ...closed].first.dash,
                  item: (d) => _DashPreview(d),
                  onSelected: (d) =>
                      _apply([...lines, ...closed], (o) => o.copyWith(dash: d)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('線種 ', style: TextStyle(fontSize: 12)),
                      _DashPreview([...lines, ...closed].first.dash),
                    ],
                  ),
                ),
              if (texts.isNotEmpty || labelled.isNotEmpty)
                _menu<double>(
                  tooltip: '文字サイズ',
                  values: const [10, 12, 14, 16, 20, 24, 32, 48, 64],
                  item: (s) => Text('${s.toStringAsFixed(0)} pt'),
                  onSelected: (s) => _apply(
                    [...texts, ...labelled],
                    (o) => o.kind == ObjectKind.text
                        ? _refitText(o.copyWith(width: s))
                        : o.copyWith(fontSize: s),
                  ),
                  child: const Text('文字サイズ', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
          if (lines.isNotEmpty)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final start in [true, false])
                  _menu<ArrowHead>(
                    key: ValueKey('prop-${start ? 'start' : 'end'}-head'),
                    tooltip: start ? '始点' : '終点',
                    values: ArrowHead.values,
                    selected: start
                        ? lines.first.startHead
                        : lines.first.endHead,
                    item: (h) => Text(_headLabel(h)),
                    onSelected: (h) => _apply(
                      lines,
                      (o) => start
                          ? o.copyWith(startHead: h)
                          : o.copyWith(endHead: h),
                    ),
                    child: Text(
                      '${start ? '始点' : '終点'}: ${_headLabel(start ? lines.first.startHead : lines.first.endHead)}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                _menu<ShapeKind>(
                  tooltip: '線の種類',
                  values: const [
                    ShapeKind.line,
                    ShapeKind.curve,
                    ShapeKind.elbow,
                  ],
                  item: (k) => Text(_shapeLabel(k)),
                  onSelected: (k) => _apply(lines, (o) {
                    final points = lineControlPoints(o);
                    return withLinePoints(o.copyWith(shape: k), [
                      points.first,
                      if (k == ShapeKind.curve)
                        defaultCurveHandle(points.first, points.last),
                      points.last,
                    ]);
                  }),
                  child: const Text('線の種類', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          if (closed.isNotEmpty)
            _menu<ShapePreset>(
              tooltip: '図形の変更',
              values: [...basicPresets, ...flowchartPresets],
              item: (p) => Row(
                children: [
                  _PresetIcon(p),
                  const SizedBox(width: 8),
                  Text(p.label),
                ],
              ),
              onSelected: (p) =>
                  _apply(closed, (o) => o.copyWith(shape: p.shape)),
              child: const Text('図形の変更', style: TextStyle(fontSize: 12)),
            ),
          _sectionTitle('配置'),
          Wrap(
            children: [
              for (final (order, icon, label) in const [
                (ZOrder.front, Icons.flip_to_front, '最前面へ (Ctrl+Shift+])'),
                (ZOrder.forward, Icons.arrow_upward, '前面へ (Ctrl+])'),
                (ZOrder.backward, Icons.arrow_downward, '背面へ (Ctrl+[)'),
                (ZOrder.back, Icons.flip_to_back, '最背面へ (Ctrl+Shift+[)'),
              ])
                IconButton(
                  tooltip: label,
                  onPressed: () => _run(() => _board.reorderSelection(order)),
                  icon: Icon(icon, size: 20),
                ),
            ],
          ),
          if (selected.length >= 2)
            Wrap(
              children: [
                for (final (mode, icon, label) in const [
                  (AlignMode.left, Icons.align_horizontal_left, '左揃え'),
                  (AlignMode.center, Icons.align_horizontal_center, '左右中央揃え'),
                  (AlignMode.right, Icons.align_horizontal_right, '右揃え'),
                  (AlignMode.top, Icons.align_vertical_top, '上揃え'),
                  (AlignMode.middle, Icons.align_vertical_center, '上下中央揃え'),
                  (AlignMode.bottom, Icons.align_vertical_bottom, '下揃え'),
                ])
                  IconButton(
                    tooltip: label,
                    onPressed: () => _run(() => _board.alignSelection(mode)),
                    icon: Icon(icon, size: 20),
                  ),
                if (selected.length >= 3) ...[
                  IconButton(
                    tooltip: '左右に整列',
                    onPressed: () => _run(
                      () => _board.distributeSelection(horizontal: true),
                    ),
                    icon: const Icon(Icons.horizontal_distribute, size: 20),
                  ),
                  IconButton(
                    tooltip: '上下に整列',
                    onPressed: () => _run(
                      () => _board.distributeSelection(horizontal: false),
                    ),
                    icon: const Icon(Icons.vertical_distribute, size: 20),
                  ),
                ],
              ],
            ),
          if (single != null) ...[
            _sectionTitle('位置とサイズ'),
            Text(
              'X ${single.bounds.left.toStringAsFixed(1)}  '
              'Y ${single.bounds.top.toStringAsFixed(1)}   '
              '${single.bounds.width.toStringAsFixed(1)} × '
              '${single.bounds.height.toStringAsFixed(1)}',
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                OutlinedButton.icon(
                  onPressed: _resizeSelected,
                  icon: const Icon(Icons.open_in_full, size: 16),
                  label: const Text('サイズを編集'),
                ),
                if (single.kind == ObjectKind.text)
                  TextButton.icon(
                    onPressed: () => _editText(single.bounds.topLeft, single),
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('文字を編集'),
                  ),
                if (single.kind == ObjectKind.shape ||
                    single.kind == ObjectKind.connector)
                  TextButton.icon(
                    onPressed: () => _editLabel(single),
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('ラベルを編集'),
                  ),
              ],
            ),
          ],
        ],
      ],
    );
  }

  /// Re-measures a text box after its font size changed.
  BoardObject _refitText(BoardObject text) {
    final painter = TextPainter(
      text: TextSpan(
        text: text.text,
        style: TextStyle(fontSize: text.width),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(320, text.bounds.width));
    final result = text.copyWith(
      bounds: Rect.fromLTWH(
        text.bounds.left,
        text.bounds.top,
        math.max(text.bounds.width, painter.width + 8),
        painter.height + 8,
      ),
    );
    painter.dispose();
    return result;
  }

  Future<void> _resizeSelected() async {
    if (_board.selected.length != 1) return;
    final original = _board.selected.single;
    final result = await _askText(
      'サイズを編集（幅, 高さ）',
      '${original.bounds.width.round()}, ${original.bounds.height.round()}',
    );
    if (!mounted || !widget.enabled || result == null) return;
    final parts = result
        .split(',')
        .map((s) => double.tryParse(s.trim()))
        .toList();
    if (parts.length != 2 ||
        parts.any((n) => n == null || !n.isFinite || n <= 0 || n > 100000)) {
      widget.onError(const FormatException('幅と高さを正の数で入力してください（例: 200, 100）。'));
      return;
    }
    final current = _board.index[original.id];
    if (current == null) return;
    _apply(
      [current],
      (o) => resizeObject(
        o,
        Rect.fromLTWH(o.bounds.left, o.bounds.top, parts[0]!, parts[1]!),
      ),
    );
  }

  Future<void> _showProperties() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: AnimatedBuilder(
            animation: _board,
            builder: (context, _) => _properties(),
          ),
        ),
      ),
    );
  }

  Widget _toolButton(BoardTool tool, IconData icon, String label) => Tooltip(
    message: label,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: IconButton(
        key: ValueKey('tool-${tool.name}'),
        isSelected: _tool == tool,
        selectedIcon: Icon(icon, color: const Color(0xff6366f1)),
        style: IconButton.styleFrom(
          backgroundColor: _tool == tool ? const Color(0xffeef0ff) : null,
        ),
        onPressed: () => setState(() {
          if (tool == BoardTool.pen || tool == BoardTool.handwriting) {
            _board.select({});
          }
          _tool = tool;
        }),
        icon: Icon(icon),
      ),
    ),
  );

  /// Applies a tool-bar style change to the current style and, with the
  /// select tool, to the selection.
  void _setStyle(
    DrawStyle style,
    BoardObject Function(BoardObject)? change, {
    bool Function(BoardObject)? where,
  }) {
    setState(() => _style = style);
    if (change != null && _tool == BoardTool.select) {
      _apply(_board.selected.where(where ?? (_) => true).toList(), change);
    }
  }

  Widget _tools(bool phone) => Container(
    color: Colors.white,
    child: SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _toolButton(BoardTool.select, Icons.near_me_outlined, '選択'),
                  _toolButton(BoardTool.pen, Icons.edit_outlined, 'ペン'),
                  _toolButton(
                    BoardTool.handwriting,
                    Icons.gesture,
                    '手書き文字（書いて文字に変換）',
                  ),
                  _toolButton(BoardTool.eraser, Icons.auto_fix_normal, '消しゴム'),
                  if (_tool == BoardTool.eraser)
                    TextButton(
                      key: const ValueKey('eraser-mode'),
                      onPressed: () => setState(
                        () => _eraserMode = _eraserMode == EraserMode.partial
                            ? EraserMode.object
                            : EraserMode.partial,
                      ),
                      child: Text(
                        _eraserMode == EraserMode.partial ? '部分消去' : 'オブジェクト消去',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  _toolButton(BoardTool.pan, Icons.pan_tool_outlined, '移動'),
                  _toolButton(BoardTool.text, Icons.title, 'テキスト'),
                  Tooltip(
                    message: '図形: ${_preset.label}',
                    child: IconButton(
                      key: const ValueKey('tool-shape'),
                      isSelected: _tool == BoardTool.shape,
                      style: IconButton.styleFrom(
                        backgroundColor: _tool == BoardTool.shape
                            ? const Color(0xffeef0ff)
                            : null,
                      ),
                      onPressed: () => setState(() => _tool = BoardTool.shape),
                      icon: _PresetIcon(_preset),
                    ),
                  ),
                  PopupMenuButton<ShapePreset>(
                    key: const ValueKey('shape-gallery'),
                    tooltip: '図形の一覧',
                    onSelected: (preset) => setState(() {
                      _preset = preset;
                      _tool = BoardTool.shape;
                    }),
                    itemBuilder: (context) => [
                      _ShapeGalleryEntry(selected: _preset),
                    ],
                    child: const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Icon(Icons.expand_more, size: 18),
                    ),
                  ),
                  IconButton(
                    tooltip: '画像を追加',
                    onPressed: _image,
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                  ),
                  const SizedBox(height: 32, child: VerticalDivider(width: 20)),
                  IconButton(
                    key: const ValueKey('style-color'),
                    tooltip: '線・文字の色',
                    onPressed: () async {
                      final choice = await showColorPicker(
                        context,
                        initial: _style.color,
                        title: '線・文字の色',
                      );
                      if (choice?.color case final color? when mounted) {
                        _setStyle(
                          _style.copyWith(color: color),
                          (o) => o.copyWith(color: color),
                        );
                      }
                    },
                    icon: _ColorDot(_style.color, size: 22),
                  ),
                  IconButton(
                    key: const ValueKey('style-fill'),
                    tooltip: '塗りつぶし',
                    onPressed: () async {
                      final choice = await showColorPicker(
                        context,
                        initial: _style.fill ?? 0xffdbeafe,
                        title: '塗りつぶし',
                        allowNone: true,
                      );
                      if (choice != null && mounted) {
                        _setStyle(
                          _style.copyWith(fill: choice.color),
                          (o) => o.copyWith(fillColor: choice.color),
                          where: (o) =>
                              isClosedShape(o) || o.kind == ObjectKind.text,
                        );
                      }
                    },
                    icon: Stack(
                      alignment: Alignment.bottomRight,
                      children: [
                        const Icon(Icons.format_color_fill),
                        _ColorDot(_style.fill, size: 10),
                      ],
                    ),
                  ),
                  _menu<double>(
                    tooltip: '線幅',
                    values: const [1, 2, 3, 5, 8, 12, 20],
                    selected: _style.width,
                    item: (w) => Text('${w.toStringAsFixed(0)} px'),
                    onSelected: (w) => _setStyle(
                      _style.copyWith(width: w),
                      (o) => o.copyWith(width: w),
                      where: (o) =>
                          o.kind != ObjectKind.text &&
                          o.kind != ObjectKind.image,
                    ),
                    child: Text('${_style.width.toStringAsFixed(0)} px'),
                  ),
                  _menu<LineDash>(
                    tooltip: '線種',
                    values: LineDash.values,
                    selected: _style.dash,
                    item: (d) => _DashPreview(d),
                    onSelected: (d) => _setStyle(
                      _style.copyWith(dash: d),
                      (o) => o.copyWith(dash: d),
                      where: (o) =>
                          o.kind == ObjectKind.shape ||
                          o.kind == ObjectKind.connector,
                    ),
                    child: _DashPreview(_style.dash),
                  ),
                  IconButton(
                    key: const ValueKey('snap'),
                    tooltip: _snap ? 'グリッドにスナップ: オン' : 'グリッドにスナップ: オフ',
                    isSelected: _snap,
                    onPressed: () => setState(() => _snap = !_snap),
                    icon: const Icon(Icons.grid_off),
                    selectedIcon: const Icon(
                      Icons.grid_on,
                      color: Color(0xff6366f1),
                    ),
                  ),
                  if (phone)
                    IconButton(
                      tooltip: '選択のプロパティ',
                      onPressed: _showProperties,
                      icon: const Icon(Icons.tune),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final desktop = constraints.maxWidth >= 1100;
      final phone = constraints.maxWidth < 600;
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) widget.onBack();
        },
        child: AbsorbPointer(
          absorbing: !widget.enabled,
          child: Scaffold(
            appBar: AppBar(
              leading: IconButton(
                tooltip: 'ボード一覧へ',
                onPressed: widget.onBack,
                icon: const Icon(Icons.arrow_back),
              ),
              titleSpacing: 0,
              title: TextButton(
                onPressed: () async {
                  final name = await _askText('ボード名', _board.document.name);
                  if (name != null && mounted && widget.enabled) {
                    _board.rename(name);
                  }
                },
                child: Text(
                  _board.document.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    color: Color(0xff27334d),
                  ),
                ),
              ),
              actions: [
                if (!phone)
                  TextButton.icon(
                    onPressed: widget.onSave,
                    icon: Icon(
                      widget.saveFailed
                          ? Icons.error_outline
                          : Icons.cloud_done_outlined,
                      size: 16,
                    ),
                    label: Text(
                      widget.saveLabel,
                      style: TextStyle(
                        fontSize: 12,
                        color: widget.saveFailed
                            ? Colors.red
                            : const Color(0xff737d93),
                      ),
                    ),
                  ),
                IconButton(
                  tooltip: '元に戻す',
                  onPressed: _board.canUndo ? _board.undo : null,
                  icon: const Icon(Icons.undo, size: 20),
                ),
                if (!phone)
                  IconButton(
                    tooltip: 'やり直す',
                    onPressed: _board.canRedo ? _board.redo : null,
                    icon: const Icon(Icons.redo, size: 20),
                  ),
                IconButton(
                  tooltip: 'プロパティ・AIパネル',
                  onPressed: desktop
                      ? () => setState(() => _rightPanel = !_rightPanel)
                      : _showAI,
                  icon: const Icon(Icons.auto_awesome_outlined, size: 20),
                ),
                PopupMenuButton<String>(
                  tooltip: 'ボードメニュー',
                  onSelected: (value) {
                    switch (value) {
                      case 'export':
                        _export();
                      case 'pages':
                        if (desktop) {
                          setState(() => _leftPanel = !_leftPanel);
                        } else {
                          _showPages();
                        }
                      case 'finger':
                        setState(() => _fingerDrawing = !_fingerDrawing);
                      case 'redo':
                        _board.redo();
                      case 'save':
                        widget.onSave();
                      case 'properties':
                        _showProperties();
                    }
                  },
                  itemBuilder: (context) => [
                    const PopupMenuItem(
                      value: 'export',
                      child: Text('JSONとして保存・共有'),
                    ),
                    const PopupMenuItem(
                      value: 'pages',
                      child: Text('ページ・レイヤー'),
                    ),
                    PopupMenuItem(
                      value: 'finger',
                      child: Text(_fingerDrawing ? '指はパン・ズームに使用' : '指で描画・編集する'),
                    ),
                    const PopupMenuItem(
                      value: 'properties',
                      child: Text('選択のプロパティ'),
                    ),
                    PopupMenuItem(
                      value: 'redo',
                      enabled: _board.canRedo,
                      child: const Text('やり直す'),
                    ),
                    PopupMenuItem(value: 'save', child: Text(widget.saveLabel)),
                  ],
                ),
                const SizedBox(width: 4),
              ],
            ),
            body: Column(
              children: [
                const Divider(height: 1),
                Expanded(
                  child: Row(
                    children: [
                      if (desktop && _leftPanel) ...[
                        Material(color: Colors.white, child: _pagesPanel()),
                        const VerticalDivider(width: 1),
                      ],
                      Expanded(
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: LayoutBuilder(
                                builder: (context, size) {
                                  _canvasSize = size.biggest;
                                  return CanvasViewport(
                                    key: ValueKey(_board.page.id),
                                    controller: _board,
                                    tool: _tool,
                                    enabled: widget.enabled,
                                    preset: _preset,
                                    style: _style,
                                    eraserMode: _eraserMode,
                                    snap: _snap,
                                    onStroke: (stroke) => setState(
                                      () => _pendingInk.add(stroke.id),
                                    ),
                                    fingerDrawing: _fingerDrawing,
                                    transform: _view,
                                    onTransform: () => setState(() {}),
                                    onEditText: _editText,
                                    onError: widget.onError,
                                  );
                                },
                              ),
                            ),
                            Positioned(
                              left: 16,
                              top: 16,
                              child: IgnorePointer(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.9),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    '${_board.page.name} • ${_board.page.objects.length}個',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xff737d93),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              right: 16,
                              bottom: 16,
                              child: Material(
                                color: Colors.white,
                                elevation: 2,
                                borderRadius: BorderRadius.circular(12),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      tooltip: '縮小',
                                      onPressed: () => _zoom(1 / 1.2),
                                      icon: const Icon(Icons.remove, size: 18),
                                    ),
                                    Text(
                                      '${(_view.scale * 100).round()}%',
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                    IconButton(
                                      tooltip: '拡大',
                                      onPressed: () => _zoom(1.2),
                                      icon: const Icon(Icons.add, size: 18),
                                    ),
                                    IconButton(
                                      tooltip: '全体を表示',
                                      onPressed: _fit,
                                      icon: const Icon(
                                        Icons.fit_screen,
                                        size: 18,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (_tool == BoardTool.handwriting &&
                                _pendingStrokes.isNotEmpty)
                              Positioned(
                                top: 16,
                                left: 0,
                                right: 0,
                                child: Center(
                                  child: Material(
                                    color: Colors.white,
                                    elevation: 3,
                                    borderRadius: BorderRadius.circular(24),
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          FilledButton.icon(
                                            key: const ValueKey(
                                              'convert-pending',
                                            ),
                                            onPressed: () =>
                                                _convertHandwriting(
                                                  pending: true,
                                                ),
                                            icon: const Icon(
                                              Icons.text_fields,
                                              size: 18,
                                            ),
                                            label: Text(
                                              '文字に変換 (${_pendingStrokes.length}画)',
                                            ),
                                          ),
                                          IconButton(
                                            tooltip: '手書きのまま残す',
                                            onPressed: () =>
                                                setState(_pendingInk.clear),
                                            icon: const Icon(
                                              Icons.close,
                                              size: 18,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (!desktop)
                              Positioned(
                                left: 16,
                                bottom: 16,
                                child: IconButton.filledTonal(
                                  tooltip: 'ページ・レイヤー',
                                  onPressed: _showPages,
                                  icon: const Icon(Icons.layers_outlined),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (desktop && _rightPanel) ...[
                        const VerticalDivider(width: 1),
                        SizedBox(
                          width: 280,
                          child: ColoredBox(
                            color: Colors.white,
                            child: ListView(
                              padding: const EdgeInsets.all(20),
                              children: [
                                _properties(),
                                const Divider(height: 40),
                                const AIConnectionPanel(),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (!phone)
                  Container(
                    color: Colors.white,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 5,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _fingerDrawing ? '指で描画・編集できます • 2本指でパン・ズーム' : '指でパン・ズーム • ペンで描画 • Space＋ドラッグで移動 • Ctrl＋ホイールでズーム',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xff737d93),
                            ),
                          ),
                        ),
                        Text(
                          '${_board.selection.length}件を選択',
                          style: const TextStyle(fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                if (phone && widget.saveFailed)
                  TextButton(
                    onPressed: widget.onSave,
                    child: Text(
                      widget.saveLabel,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),
                _tools(phone),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class AIConnectionPanel extends StatelessWidget {
  const AIConnectionPanel({super.key});
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      const Row(
        children: [
          Icon(Icons.auto_awesome, color: Color(0xff6366f1), size: 22),
          SizedBox(width: 8),
          Text('AI Assistant', style: TextStyle(fontWeight: FontWeight.bold)),
        ],
      ),
      const SizedBox(height: 16),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xfff0f1ff),
          borderRadius: BorderRadius.circular(10),
        ),
        child: const Text(
          'AI連携は未接続です。\n現在は基本キャンバス（Phase 1）をご利用いただけます。',
          style: TextStyle(fontSize: 13),
        ),
      ),
      const SizedBox(height: 16),
      const Text('連携候補', style: TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 8),
      for (final name in [
        'GitHub Copilot',
        'Google Gemini',
        'OpenAI',
        'Anthropic Claude',
      ])
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              const Icon(Icons.link_off, size: 16, color: Color(0xff9da5bd)),
              const SizedBox(width: 8),
              Expanded(child: Text(name, style: const TextStyle(fontSize: 13))),
              const Text(
                '未接続',
                style: TextStyle(fontSize: 11, color: Color(0xff737d93)),
              ),
            ],
          ),
        ),
      const SizedBox(height: 16),
      const Text(
        'AIの変更は操作案として検証し、プレビューと承認後に適用する設計です。元の入力は保持します。',
        style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
      ),
    ],
  );
}

class _TextInputDialog extends StatefulWidget {
  const _TextInputDialog({
    required this.title,
    required this.initial,
    required this.multiline,
  });
  final String title;
  final String initial;
  final bool multiline;
  @override
  State<_TextInputDialog> createState() => _TextInputDialogState();
}

class _TextInputDialogState extends State<_TextInputDialog> {
  late final TextEditingController _input = TextEditingController(
    text: widget.initial,
  );
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 440,
      child: TextField(
        controller: _input,
        autofocus: true,
        minLines: widget.multiline ? 3 : 1,
        maxLines: widget.multiline ? 8 : 1,
        decoration: const InputDecoration(border: OutlineInputBorder()),
        onSubmitted: widget.multiline
            ? null
            : (value) => Navigator.pop(context, value),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('キャンセル'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _input.text),
        child: const Text('適用'),
      ),
    ],
  );
}

String _shapeLabel(ShapeKind kind) => switch (kind) {
  ShapeKind.rectangle => '四角形',
  ShapeKind.ellipse => '楕円',
  ShapeKind.triangle => '二等辺三角形',
  ShapeKind.diamond => 'ひし形',
  ShapeKind.line => '直線',
  ShapeKind.arrow => '矢印',
  ShapeKind.roundedRectangle => '角丸四角形',
  ShapeKind.rightTriangle => '直角三角形',
  ShapeKind.parallelogram => '平行四辺形',
  ShapeKind.trapezoid => '台形',
  ShapeKind.pentagon => '五角形',
  ShapeKind.hexagon => '六角形',
  ShapeKind.octagon => '八角形',
  ShapeKind.star => '星',
  ShapeKind.plus => '十字',
  ShapeKind.cloud => '雲',
  ShapeKind.callout => '吹き出し',
  ShapeKind.cylinder => '円柱（磁気ディスク）',
  ShapeKind.document => '書類',
  ShapeKind.terminator => '端子',
  ShapeKind.predefinedProcess => '定義済み処理',
  ShapeKind.manualInput => '手操作入力',
  ShapeKind.curve => '曲線',
  ShapeKind.elbow => 'カギ線',
};

String _headLabel(ArrowHead head) => switch (head) {
  ArrowHead.none => 'なし',
  ArrowHead.arrow => '矢印',
  ArrowHead.triangle => '三角',
  ArrowHead.circle => '円',
  ArrowHead.diamond => 'ひし形',
};

String _objectLabel(ObjectKind kind) => switch (kind) {
  ObjectKind.stroke => '手書きストローク',
  ObjectKind.text => 'テキスト',
  ObjectKind.shape => '図形',
  ObjectKind.connector => '接続線',
  ObjectKind.image => '画像',
  ObjectKind.group => 'グループ',
  ObjectKind.audio => '音声',
  ObjectKind.aiResult => 'AI結果',
};

/// Colour swatch; a null colour is drawn as "no fill".
class _ColorDot extends StatelessWidget {
  const _ColorDot(this.color, {this.size = 16});
  final int? color;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: color == null ? Colors.white : Color(color!),
      shape: BoxShape.circle,
      border: Border.all(color: const Color(0xffb8c0d4)),
    ),
    child: color == null ? CustomPaint(painter: _NoneSlashPainter()) : null,
  );
}

class _NoneSlashPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) => canvas.drawLine(
    Offset(size.width * 0.2, size.height * 0.8),
    Offset(size.width * 0.8, size.height * 0.2),
    Paint()
      ..color = const Color(0xffe11d48)
      ..strokeWidth = 1.5,
  );

  @override
  bool shouldRepaint(_NoneSlashPainter oldDelegate) => false;
}

class _DashPreview extends StatelessWidget {
  const _DashPreview(this.dash);
  final LineDash dash;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size(48, 14),
    painter: _ObjectPreviewPainter(
      BoardObject(
        id: 'preview',
        kind: ObjectKind.shape,
        shape: ShapeKind.line,
        bounds: const Rect.fromLTWH(2, 7, 44, 0),
        width: 2,
        dash: dash,
        points: const [InkPoint(Offset.zero), InkPoint(Offset(44, 0))],
      ),
    ),
  );
}

/// Small icon of a shape preset, drawn with the real shape renderer.
class _PresetIcon extends StatelessWidget {
  const _PresetIcon(this.preset);
  final ShapePreset preset;
  static const double size = 24;

  @override
  Widget build(BuildContext context) {
    final inset = size * 0.12;
    final area = Rect.fromLTWH(
      inset,
      inset,
      size - inset * 2,
      size - inset * 2,
    );
    final object = preset.isLine
        ? withLinePoints(
            BoardObject(
              id: 'preview',
              kind: ObjectKind.shape,
              shape: preset.shape,
              bounds: Rect.zero,
              width: 1.5,
              startHead: preset.startHead,
              endHead: preset.endHead,
            ),
            [
              area.bottomLeft,
              if (preset.shape == ShapeKind.curve)
                defaultCurveHandle(area.bottomLeft, area.topRight),
              area.topRight,
            ],
          )
        : BoardObject(
            id: 'preview',
            kind: ObjectKind.shape,
            shape: preset.shape,
            bounds: preset.square || preset.shape == ShapeKind.star
                ? area
                : Rect.fromCenter(
                    center: area.center,
                    width: area.width,
                    height: area.height * 0.72,
                  ),
            width: 1.5,
            fillColor: 0x226366f1,
          );
    return CustomPaint(
      size: Size.square(size),
      painter: _ObjectPreviewPainter(object),
    );
  }
}

class _ObjectPreviewPainter extends CustomPainter {
  _ObjectPreviewPainter(this.object);
  final BoardObject object;

  @override
  void paint(Canvas canvas, Size size) =>
      BoardPainter.paintObject(canvas, object, null);

  @override
  bool shouldRepaint(_ObjectPreviewPainter oldDelegate) =>
      oldDelegate.object != object;
}

/// PowerPoint-like grouped shape gallery shown inside a popup menu.
class _ShapeGalleryEntry extends PopupMenuEntry<ShapePreset> {
  const _ShapeGalleryEntry({required this.selected});
  final ShapePreset selected;

  @override
  double get height => 320;

  @override
  bool represents(ShapePreset? value) => false;

  @override
  State<_ShapeGalleryEntry> createState() => _ShapeGalleryEntryState();
}

class _ShapeGalleryEntryState extends State<_ShapeGalleryEntry> {
  @override
  Widget build(BuildContext context) => SizedBox(
    width: 300,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final group in shapePresetGroups.entries) ...[
            Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 4),
              child: Text(
                group.key,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xff737d93),
                ),
              ),
            ),
            Wrap(
              spacing: 2,
              runSpacing: 2,
              children: [
                for (final preset in group.value)
                  Tooltip(
                    message: preset.label,
                    child: InkWell(
                      key: ValueKey('preset-${preset.id}'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => Navigator.pop(context, preset),
                      child: Container(
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(
                          color: preset.id == widget.selected.id
                              ? const Color(0xffeef0ff)
                              : null,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: _PresetIcon(preset),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    ),
  );
}
