# StorageScope

「システムデータ」の中身を、実際のフォルダから調べるmacOSストレージアナライザー。macOS 14以降に対応し、SwiftUIの画面にAppKitのファイル選択・Finder連携・ゴミ箱操作、POSIXの走査を組み合わせています。ネットワーク通信・外部依存はありません。

## 使い方

1. `SimpleStorageUtil.xcodeproj` をXcodeで開き、`SimpleStorageUtil` スキームをMy Macで実行します。このリポジトリの新形式 `.xcproj` はXcode 27.2で検証しています。
2. 「ホームフォルダ」「Mac全体」または「フォルダを選択」から解析を開始します。Mac全体は起動ディスクの `/System/Volumes/Data` を対象にします。外付けドライブは個別に選択してください。
3. マップのクリックで詳細、ダブルクリックでフォルダの中へ移動します。マップ上のフォルダメニューやツールバーの戻るボタンで上の階層に戻れます。一覧には隠し項目も表示し、ツールバーの検索欄で名前・パスを絞り込めます。
4. 「大きなファイル」はサイズ上位2,000件を表示・検索します。「システムデータの内訳」はLibraryのキャッシュ、ログ、アプリデータ、開発データ、バックアップを含むApplication Supportなどの候補へ案内します。
5. Finderで内容を確認し、不要なユーザーファイルは確認ダイアログからゴミ箱へ移動できます。ゴミ箱を空にする操作はアプリでは行いません。

「Mac全体」を選ぶと、解析前にアクセス案内が表示されます。サイドバーの「アクセスを許可…」からも開けます。

- 特定のフォルダだけを解析する場合は「フォルダを選んで解析…」で選択します。macOSからアクセス確認が表示された場合は、内容を確認して許可してください。
- Libraryなど保護されたデータを調べる場合は「設定を開く」から「プライバシーとセキュリティ → フルディスクアクセス」を開きます。「このアプリをFinderで表示」で現在実行しているアプリを特定し、そのStorageScopeを追加・有効化します。
- アプリ起動後、初めてアクセス拒否を検出したスキャンの完了時にも案内を表示します。拒否されたパスを選び直して個別に分析できます。全件は解析結果の「詳細」で確認できます。
- 許可後は「現在の対象を再スキャン」します。拒否が続く場合やmacOSから求められた場合は、アプリを終了して開き直してください。許可せずに、読み取れる範囲だけを分析する選択肢もあります。

設定画面を開いただけで「許可済み」とは判定しません。通常のファイル権限やmacOSの保護により、フルディスクアクセスを許可しても読めない場所は残る場合があります。自動的な権限変更や管理者権限への昇格は行いません。macOSの標準確認ダイアログには、Desktop・Documents・Downloads・外付けドライブ・ネットワークドライブ・他アプリのデータそれぞれの使用理由を表示します。

UIはSwiftUI標準の`NavigationSplitView`、サイドバー`List`、`Table`、`inspector`、`Form`、`GroupBox`、`Gauge`、`searchable`を使用します。サイドバーとインスペクタは標準操作で開閉・幅変更できます。最新SDKでビルドしたmacOS 26以降では標準のナビゲーションやツールバーがLiquid Glassに対応し、スキャン開始ボタンには標準の`glassProminent`を使用します。macOS 14・15では標準の`borderedProminent`に切り替わります。独自描画は面積比を表す容量マップに限定し、データ表示部分にガラス効果を重ねません。方針は[AppleのLiquid Glass移行ガイド](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)に沿っています。

## ビルドと検証

```sh
xcodebuild -project SimpleStorageUtil.xcodeproj \
  -scheme SimpleStorageUtil -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath /tmp/StorageScopeDerived \
  CODE_SIGNING_ALLOWED=NO build

bash Tests/run-tests.sh
```

制限された実行環境でXcode 27のSwiftUIマクロサーバーが `sandbox_apply` で失敗する場合、ビルドコマンドに `OTHER_SWIFT_FLAGS='$(inherited) -Xfrontend -disable-sandbox'` を追加できます。通常のXcode操作には不要です。アプリのmacOSアクセス制限を解除する設定ではありません。

Testsは一時ディレクトリ内に実ファイルを作り、割当容量、ハードリンク、隠し項目、シンボリックリンク、疎ファイル、アクセス拒否、深い階層、キャンセル、画面用状態、整理対象の判定を検証します。ユーザーのファイルをゴミ箱へ移動するテストは実行しません。Debugビルドは `--scan /absolute/path` で指定フォルダを解析して起動することもできます。

## 集計の意味と制限

- `fstatat` / `openat` / `readdir` をバックグラウンドTaskで実行します。ファイル内容は読みません。進捗通知は約150msに1回、キャンセル時は読み取れた部分の結果を残します。
- ディスク上のサイズは `st_blocks × 512`。同一デバイス・inodeのハードリンクは割当容量を一度だけ計上します。論理サイズは各パスの長さなので、両者は異なります。
- シンボリックリンクを追わず、マウントされた別ボリュームを跨ぎません。開いたディレクトリのinodeを再確認し、走査中の差し替えを検出します。
- 1回の解析は最大500,000項目・128階層です。上限に達した部分は未集計として明示されます。エラーは2,000件まで個別表示し、それ以降の件数も示します。巨大なツリーはフォルダを絞って解析できます。
- APFSクローンの共有ブロックやスナップショット、削除可能領域を分解しません。表示値は実際に解放できる容量の保証ではありません。上部の容量はボリューム全体、下部の解析値は選択範囲で、設定アプリの分類とは一致しません。
- ゴミ箱操作はホーム配下のDesktop、Documents、Downloads、Movies、Music、Pictures、Library/Caches、Library/Logsの**子項目**に限定します。対象ルート、システム、アプリのデータベース、シンボリックリンク、検出できたiCloud項目はFinderでの確認を案内します。移動直前にパスとinodeを再確認します。
- ファイルシステム全体を調べる用途のためApp Sandboxは無効です。macOSのTCC・フルディスクアクセス・通常のファイル権限はそのまま適用されます。現状はローカル実行用で、Developer ID署名・公証・配布用パッケージは含みません。

PrivacyInfo.xcprivacyには、ユーザーに表示する更新日時とディスク容量の利用目的を宣言しています。利用理由は[AppleのAPI利用理由一覧](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons)、アクセス設計は[Appleのファイルアクセス保護の説明](https://support.apple.com/guide/security/secddd1d86a6/web)を参照しています。

## 構成

- `StorageScanner.swift` — POSIX走査・容量集計・キャンセル
- `StorageStore.swift` — 状態管理・検索・探索・AppKit操作
- `ContentView.swift` / `Theme.swift` — 日本語の画面・詳細
- `AccessGuideView.swift` — 権限の説明・設定手順・フォルダ単位の許可・再試行
- `StorageMapView.swift` — 面積比を維持した容量マップ
- `Scripts/generate-icon.swift` — ベクター描画による再現可能なアイコン生成
