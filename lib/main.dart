import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';
import 'package:win32/win32.dart' show WindowsException;

import 'board_controller.dart';
import 'canvas_viewport.dart';
import 'document.dart';
import 'storage.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
  }
  runApp(MyApp(manageWindow: Platform.isWindows));
}

class MyApp extends StatefulWidget {
  const MyApp({super.key, this.store, this.manageWindow = false});
  final DocumentStore? store;
  final bool manageWindow;
  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp>
    with WidgetsBindingObserver, WindowListener {
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  DocumentStore? _store;
  DocumentSaveQueue? _saveQueue;
  List<BoardDocument> _documents = [];
  BoardDocument? _opened;
  Timer? _saveTimer;
  String? _loadError;
  bool _loading = true;
  bool _closing = false;
  bool _busy = false;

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
    _saveTimer?.cancel();
    _saveTimer = Timer(
      const Duration(milliseconds: 600),
      () => unawaited(_flush()),
    );
    if (mounted) setState(() {});
  }

  Future<bool> _flush() async {
    _saveTimer?.cancel();
    return await _saveQueue?.flush() ?? true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_flush());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.manageWindow) windowManager.removeListener(this);
    _saveTimer?.cancel();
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
    if (_store == null || await _flush()) {
      await windowManager.destroy();
    } else {
      if (mounted) setState(() => _closing = false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'IdeaBoard',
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
            onOpen: (d) {
              if (!_busy && !_closing) setState(() => _opened = d);
            },
          )
        : CanvasPage(
            key: ValueKey(_opened!.id),
            document: _opened!,
            enabled: !_closing,
            onChanged: _changed,
            onError: _showError,
            saveLabel: _saveQueue!.lastError != null
                ? '保存失敗 — 再試行'
                : _saveQueue!.isSaving || _saveQueue!.hasPending
                ? '保存中…'
                : '保存済み',
            saveFailed: _saveQueue!.lastError != null,
            onSave: _flush,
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
  });
  final List<BoardDocument> documents;
  final VoidCallback? onNew;
  final VoidCallback? onImport;
  final ValueChanged<BoardDocument> onOpen;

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
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(48),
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
                      Text('ボードはこの端末に自動保存されます。'),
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
  });
  final bool enabled;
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
  ShapeKind _shape = ShapeKind.rectangle;
  int _color = 0xff27334d;
  double _penWidth = 3;
  bool _leftPanel = true;
  bool _rightPanel = false;
  bool _fingerDrawing = false;
  int _lastRevision = 0;
  Size _canvasSize = Size.zero;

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
    final fontSize = original?.width ?? 22;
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
            color: _color,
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
        const Divider(height: 32),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: Text('オブジェクト', style: TextStyle(fontWeight: FontWeight.w600)),
        ),
        ..._board.page.objects.reversed
            .take(100)
            .map(
              (o) => ListTile(
                dense: true,
                leading: Icon(_objectIcon(o.kind), size: 18),
                selected: _board.selection.contains(o.id),
                title: Text(
                  o.kind == ObjectKind.text ? o.text : _objectLabel(o.kind),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
                onTap: _board.isEditable(o)
                    ? () {
                        _board.select({o.id});
                        setState(
                          () => _view.translation =
                              _canvasSize.center(Offset.zero) -
                              o.bounds.center * _view.scale,
                        );
                      }
                    : null,
              ),
            ),
        if (_board.page.objects.length > 100)
          const Padding(padding: EdgeInsets.all(16), child: Text('最新100件を表示中')),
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

  Widget _properties() => Column(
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
          if (_board.selection.isNotEmpty)
            IconButton(
              tooltip: '選択を削除',
              onPressed: _delete,
              icon: const Icon(Icons.delete_outline, size: 20),
            ),
        ],
      ),
      const SizedBox(height: 8),
      if (_board.selection.isEmpty)
        const Text(
          '選択ツールでオブジェクトを選んで、移動・編集できます。',
          style: TextStyle(fontSize: 12, color: Color(0xff737d93)),
        )
      else ...[
        Text('${_board.selection.length}件を選択中'),
        if (_board.selected.length == 1) ...[
          const SizedBox(height: 12),
          Text(_objectLabel(_board.selected.single.kind)),
          const SizedBox(height: 6),
          Text(
            'X ${_board.selected.single.bounds.left.toStringAsFixed(1)}  '
            'Y ${_board.selected.single.bounds.top.toStringAsFixed(1)}',
            style: const TextStyle(fontSize: 12),
          ),
          Text(
            '${_board.selected.single.bounds.width.toStringAsFixed(1)} × '
            '${_board.selected.single.bounds.height.toStringAsFixed(1)}',
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _resizeSelected,
            icon: const Icon(Icons.open_in_full, size: 16),
            label: const Text('サイズを編集'),
          ),
          if (_board.selected.single.kind == ObjectKind.text)
            TextButton.icon(
              onPressed: () => _editText(
                _board.selected.single.bounds.topLeft,
                _board.selected.single,
              ),
              icon: const Icon(Icons.edit_outlined, size: 16),
              label: const Text('文字を編集'),
            ),
        ],
      ],
    ],
  );

  Future<void> _resizeSelected() async {
    if (_board.selected.length != 1) return;
    final original = _board.selected.single;
    if (original.kind == ObjectKind.stroke) {
      widget.onError(StateError('元の手書きデータを保持するため、ストロークのサイズ編集は未対応です。'));
      return;
    }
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
    final width = parts[0]!;
    final height = parts[1]!;
    final bounds = Rect.fromLTWH(
      original.bounds.left,
      original.bounds.top,
      width,
      height,
    );
    // Keep the signed endpoints of a line in sync with its new bounding box.
    final points = original.points
        .map(
          (p) => InkPoint(
            Offset(
              original.bounds.width == 0
                  ? 0
                  : p.position.dx * width / original.bounds.width,
              original.bounds.height == 0
                  ? 0
                  : p.position.dy * height / original.bounds.height,
            ),
            pressure: p.pressure,
            tilt: p.tilt,
            timestamp: p.timestamp,
            device: p.device,
          ),
        )
        .toList();
    try {
      _board.replaceObjects([
        BoardObject(
          id: original.id,
          kind: original.kind,
          bounds: bounds,
          layerId: original.layerId,
          color: original.color,
          width: original.width,
          text: original.text,
          shape: original.shape,
          points: points,
          data: original.data,
          sourceIds: original.sourceIds,
          childIds: original.childIds,
        ),
      ]);
    } on StateError catch (error) {
      widget.onError(error);
    }
  }

  Future<void> _showProperties() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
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
        onPressed: () => setState(() => _tool = tool),
        icon: Icon(icon),
      ),
    ),
  );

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
                  _toolButton(BoardTool.eraser, Icons.auto_fix_normal, '消しゴム'),
                  _toolButton(BoardTool.pan, Icons.pan_tool_outlined, '移動'),
                  _toolButton(BoardTool.text, Icons.title, 'テキスト'),
                  _toolButton(BoardTool.shape, Icons.crop_square, '図形'),
                  IconButton(
                    tooltip: '画像を追加',
                    onPressed: _image,
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                  ),
                  const SizedBox(width: 12),
                  PopupMenuButton<ShapeKind>(
                    tooltip: '図形の種類',
                    initialValue: _shape,
                    onSelected: (value) => setState(() {
                      _shape = value;
                      _tool = BoardTool.shape;
                    }),
                    itemBuilder: (context) => ShapeKind.values
                        .map(
                          (s) => PopupMenuItem(
                            value: s,
                            child: Text(_shapeLabel(s)),
                          ),
                        )
                        .toList(),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          Text(_shapeLabel(_shape)),
                          const Icon(Icons.expand_more, size: 16),
                        ],
                      ),
                    ),
                  ),
                  PopupMenuButton<int>(
                    tooltip: '色',
                    onSelected: (value) {
                      setState(() => _color = value);
                      if (_board.selected.isNotEmpty &&
                          _tool == BoardTool.select) {
                        _board.replaceObjects(
                          _board.selected
                              .map((o) => o.copyWith(color: value))
                              .toList(),
                        );
                      }
                    },
                    itemBuilder: (context) =>
                        const [
                              0xff27334d,
                              0xff6366f1,
                              0xffe65e78,
                              0xff2a9d8f,
                              0xffe8a333,
                            ]
                            .map(
                              (color) => PopupMenuItem(
                                value: color,
                                child: Icon(Icons.circle, color: Color(color)),
                              ),
                            )
                            .toList(),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Icon(Icons.circle, color: Color(_color), size: 24),
                    ),
                  ),
                  PopupMenuButton<double>(
                    tooltip: '線幅',
                    onSelected: (value) => setState(() => _penWidth = value),
                    itemBuilder: (context) => [1.5, 3.0, 5.0, 8.0]
                        .map(
                          (w) => PopupMenuItem(
                            value: w,
                            child: Text('${w.toStringAsFixed(1)} px'),
                          ),
                        )
                        .toList(),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text('${_penWidth.toStringAsFixed(1)} px'),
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
                  tooltip: 'AIアシスタント',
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
                                    shape: _shape,
                                    color: _color,
                                    penWidth: _penWidth,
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
                                const AIConnectionPanel(),
                                const Divider(height: 40),
                                _properties(),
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
  ShapeKind.rectangle => '矩形',
  ShapeKind.ellipse => '楕円',
  ShapeKind.triangle => '三角形',
  ShapeKind.diamond => 'ひし形',
  ShapeKind.line => '直線',
  ShapeKind.arrow => '矢印',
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

IconData _objectIcon(ObjectKind kind) => switch (kind) {
  ObjectKind.stroke => Icons.edit_outlined,
  ObjectKind.text => Icons.title,
  ObjectKind.shape => Icons.crop_square,
  ObjectKind.connector => Icons.arrow_forward,
  ObjectKind.image => Icons.image_outlined,
  ObjectKind.group => Icons.workspaces_outline,
  ObjectKind.audio => Icons.mic_none,
  ObjectKind.aiResult => Icons.auto_awesome_outlined,
};
