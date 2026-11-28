# IdeaBoard

[設計書](design/initial_requirement/requirement.md) に基づく、Windows / Android向けの編集可能な無限ホワイトボードです。今回の実装対象は **Phase 1 + AI連携の基盤** です。

## 実装済み

- Homeのボード一覧、新規作成、名称変更、ページ追加・切り替え
- 独自Viewportの無限パン・ズーム、表示範囲の空間インデックス検索
- マウス・ペンによる手書き（筆圧・傾き・入力時刻・デバイスを保持）
- 指によるパン・ピンチズーム。メニューから指での描画・編集に切り替え可能
- 矩形、楕円、三角形、ひし形、直線、矢印、テキスト、画像
- 選択、Shiftによる複数選択、矩形範囲選択、移動、削除、サイズ編集（手書き以外）
- テキストのダブルクリック編集、色変更、レイヤーの表示・ロック
- Undo / Redo、自動保存、JSON読み込み・書き出し
- PC（幅1100以上）、タブレット、スマートフォン向けの適応レイアウト
- AI Serviceインターフェース、キャンセル、JSON操作案検証、読み取り専用プレビュー、明示的適用

## 起動・検証

Flutter SDK（pubspecのDart SDK制約を満たすもの）が必要です。

```powershell
flutter pub get
flutter analyze
flutter test
flutter run -d windows
flutter build windows
# Android SDKを設定し、端末を接続した環境で:
flutter run -d <android-device-id>
flutter build apk
```

FlutterがPATHにない場合は、SDK内の `bin\flutter.bat` を指定してください。
WindowsビルドにはVisual Studioの「C++によるデスクトップ開発」、AndroidにはAndroid SDKが必要です。
Windowsではプラグインのシンボリックリンク作成のため、開発者モード（`ms-settings:developers`）も有効にしてください。
Webは今回の対象外です（ローカル保存にdart:ioを使用）。

## 操作

| 操作 | 動作 |
| --- | --- |
| ペンツール + マウス/ペンのドラッグ | 手書き |
| 選択ツール + クリック/ドラッグ | 選択・移動 |
| Shift + 選択 / 空白からドラッグ | 複数選択 / 範囲選択 |
| 指ドラッグ / 2本指ピンチ | パン / ズーム |
| ホイール / Ctrl + ホイール | スクロール / ズーム |
| Space + ドラッグ / 中ボタンドラッグ | パン |
| Delete / Ctrl + Z / Ctrl + Y | 削除 / Undo / Redo |
| Ctrl + A / Escape | 全選択 / 操作キャンセル・選択解除 |
| テキストをダブルクリック | 文字の編集 |
| 図形ツール + ドラッグ | 図形作成（クリックのみなら既定サイズ） |
| ボードメニュー | JSON共有、ページ・レイヤー、指入力切り替え、プロパティ |

## 保存形式・共有

ボードはアプリケーションサポート領域の `boards` に保存します。変更後600msで自動保存し、一覧へ戻る・アプリの非アクティブ化・Windowsの通常終了時にも保存を実行します。保存失敗は通知し、一覧への遷移やWindows終了を停止して再試行できます。強制終了・電源断では最後の未保存変更が失われる可能性があります。

JSONは `format: ideaboard`, `version: 1` の共通形式です。図形の座標・種類・線幅、文字、ストロークの点列、レイヤー、ページ、Raw Inputへの参照を保存するため、読み込み後も編集できます。画像はBase64で埋め込み、単一ファイルで端末間転送できます。画像は20MBまで、手動読み込みは100MBまでです。大規模なメディアを含む運用は今後バイナリ分離・SQLite差分保存へ拡張する想定です。

保存は一時ファイル→バックアップ→置き換えの順に行い、中断時にはバックアップを読み込めます。不正な保存ファイルは黙って無視せずエラー表示します。Undoは最大100操作で、再起動後の履歴は保持しません。読み込みは新しいIDのコピーとして取り込み、既存ボードを上書きしません。

書き出したJSONをGoogle Drive / OneDrive等に置き、別端末で読み込めます。**自動同期・競合解決・クラウドアカウント接続は未実装**です。SVG / PDF / PNG出力はPhase 4です。

## AI連携の基盤

AIパネルは未接続であることを表示します。GitHub Copilot / Google Gemini / OpenAI / Anthropic Claudeは連携候補であり、認証・外部通信・モデル呼び出しは実装していません。Copilotの課金アカウントがあることと、アプリが任意のAI APIを呼べることは別であり、各サービスの認証方式・利用条件を実接続時に確認する必要があります。秘密鍵はソースやボードJSONへ保存しない設計です。

`lib/ai_service.dart` の `AIService.propose` は不変のドキュメントスナップショットとキャンセルトークンを受け取り、操作案を返します。`AIProposal.fromJson` が受け取る形式は以下です（`object` は `BoardObject.toJson()` の完全な形式）。

```json
{
  "documentId": "document-id",
  "pageId": "page-id",
  "baseRevision": 3,
  "explanation": "図形を整える",
  "operations": [
    {"operation": "create", "object": {}}
  ]
}
```

上記の空の `object` は形式の説明用で、検証には通りません。サポート操作は `create` / `update`。不正な座標、ID、参照、ロック対象、変更済みリビジョンを拒否します。`preview(controller)` はドキュメントを変更せず、`apply(controller)` のみがUndo付きで適用します。手書き・画像・音声をAIで上書きすることは禁止し、変換結果は `sourceIds` で元入力に関連付けます。

OCR・図形認識・音声入力・AI構造化はPhase 2/3で、今回のUIからは実行できません。Group / Audio / AIResult / Connectorは保存モデルの基盤のみです。

## 性能

描画は空間インデックスで可視オブジェクトを抽出し、ドラッグ中の変更はプレビューに留め、終了時に1操作として確定します。画像のデコードは同時2件、最大辺2048px、可視画像数に応じた解像度で行い、デコード済みキャッシュは64MiB以内に制限し、画面外の画像を解放します（保存する原画像は変更しません）。10,000オブジェクトの検索をテストします。20ms以内の応答 / 60fpsは設計目標であり、対象端末の実描画・GPUベンチマークでの達成を保証するものではありません。
