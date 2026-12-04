# GitHub Actions Windows Desktop

## アカウント認証できないのは聞いてないんだが
1. このリポジトリをFork（フォーク）する
2. [Windows Desktopワークフロー](../../actions/workflows/desktop.yml)を開く
3. ワークフローを実行し、ログに表示されたDesktopのURLを開く
4. `x` または `x/` をアドレスバーに入力してセッションを停止する

各ワークフローは `windows-latest` runner 上で 1500×937 の Windows デスクトップを起動し、voxl と localhost.run のSSHトンネル経由でブラウザーから接続します。voxl はWindowsの画面を直接キャプチャし、H.264/WebCodecsで配信します。runner がこの解像度に対応していない場合は、利用可能な近い解像度にフォールバックします。localhost.run URLは前回データの復元前にログへ出るため、ログに「The desktop is ready.」が表示されてからURLを開いてください。通常のワークフローでは、URLにログイン用トークンが含まれます。URLを知っている人はデスクトップにアクセスできるため、Actionsログの閲覧権限に注意してください。`Windows Desktop Password` ワークフローでは、指定したパスワードをブラウザー認証に使用します。

voxlは専用の[Windowsビルドリポジトリ](https://github.com/user2351000/voxl-windows-builds)で一度ビルドした実行ファイルを使うため、各デスクトップ起動時にRustやC++依存関係をビルドしません。上流のベンチマークではnoVNCより高いフレームレートと低い遅延が報告されていますが、実際の体感はrunnerやネットワーク、localhost.runの共有帯域にも左右されます。無料トンネルは一時ドメインと共有帯域を使い、URLの継続性や速度は保証されません。

ブラウザーを起動するワークフローは Chrome のみです。`AI Desktop Apps` ワークフローでは Visual Studio Code for Windows、ChatGPT for Windows、Claude Desktop をインストールしてからデスクトップを起動します。

## voxlで日本語を入力する

起動時間を短くするため、Windowsの日本語言語機能やMicrosoft IMEはインストールしません。日本語はvoxlのClipboard機能から入力・貼り付けてください。クリップボードの内容を送り、貼り付け先で`Ctrl`+`V`を押します。

## デスクトップデータの引き継ぎ

GitHub-hosted runner は毎回新しいWindows環境なので、デスクトップを正常に停止（`x` または `x/`）するか、ワークフロー開始から約5時間30分後に自動停止すると、次回実行用に `Desktop`、`Documents`、`Downloads`、`Pictures`、`Videos`、`Music`、Chromeプロファイル、およびアプリのファイルを暗号化してActions artifactへ保存します。既定では `%LOCALAPPDATA%\Programs`（VS Codeのユーザー単位インストール先など）を保存します。ほかのアプリのインストール先も保存するには、ワークフローの `with:` に `application-dirs: 'C:\Program Files\MyApp;D:\Apps'` のようにセミコロン区切りで指定してください。同じ保存先を次回以降も指定してください。アプリのファイルは復元されますが、Windowsのレジストリ登録、サービス、ドライバーやMicrosoft Storeアプリの登録状態までは復元されないため、これらに依存するアプリは動作しないことがあります。アプリの保存先を増やすとartifactのサイズと保存・復元時間も増えます。

Xのログイン状態を引き継ぐには、Chromeを起動する `Chrome` ワークフローを使ってログインし、デスクトップを正常に停止してください。自動停止はrunnerの6時間制限前に保存処理を実行するためのものです。Actionsの「Confirm desktop files saved」ステップと実行サマリーに保存完了メッセージが表示されたら、保存成功です。手動でワークフローをキャンセルした場合、その回の変更は保存されません。artifactの保持期間は90日です。保存データが競合しないよう、デスクトップのワークフローは同時に複数起動しないでください。

Chromeのプロファイル（ブックマークや設定など）は保存・復元されます。`profile-dir` を指定した場合もその保存先を引き継ぎます。ただし、GitHub-hosted runner は毎回別のWindows環境のため、Windowsの暗号化で保護されたCookieは復元できず、Xなどのサービスには毎回再ログインが必要です。ログイン状態を維持するには、同じWindows環境を使い続けるセルフホストランナーが必要です。

公開リポジトリでもファイルを平文で公開しないよう、暗号化キーの登録が必要です。

1. https://www.luft.co.jp/cgi/randam.phpとかで32ケタの英数字コードを生成する
2. リポジトリの **Settings → Secrets and variables → Actions** で、`WINDOWS_DESKTOP_STATE_ENCRYPTION_KEY` というRepository secretを作り、生成したキーを登録する
3. 以降のデスクトップ起動ワークフローでは、同じSecretが使われます。キーを紛失・変更すると、保存済みデータを復号できません
