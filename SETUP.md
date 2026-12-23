# SETUP.md — AI向けセットアップランブック

**これは AI エージェント（Claude Code / Codex 等）が読んで実行するためのセットアップ手順書。**
ユーザーから「このプロジェクトにE2E環境をセットアップして」と依頼されたら、この手順を上から実行する。
人間向けの背景説明は docs/05-install-to-project.md にある。

## 前提の確認（最初に必ず）

0. スクリプト実行は **PowerShell 7（pwsh）以降**で行う（Windows PowerShell 5.1 は非対応。
   キットの .ps1 は BOM なし UTF-8 のため 5.1 では日本語が誤解釈され構文エラーになる）。
   **macOS でもそのまま同じ .ps1 を使う**（下の「macOS で使う場合」を先に読むこと）
1. 対象 Unity プロジェクトの場所を特定する（`Assets/` と `ProjectSettings/` がある場所）。
   不明ならユーザーに確認する
2. このキットの入手形態を判別する（直下に `install-to-project.ps1` があるかで見分けられる）:
   - **配布キット zip（uapp_e2e-kit-v*.zip）の展開先、または配布リポジトリの clone** →
     直下の `install-to-project.ps1 -ProjectPath <対象>` で一括配置できる
   - **uapp_e2e 開発リポジトリのチェックアウト**（キット開発者のみ。installer は `scripts\` 配下）→
     `scripts\install-to-project.ps1 -ProjectPath <対象>` で同様に配置できる
   - **既に対象プロジェクト内へ展開済み**（`<プロジェクト>/uapp_e2e/` にこのファイルがある）→ ファイル配置は済み。手順3へ

## macOS で使う場合（**Intel / Apple Silicon の両方で実機検証済み**）

**このキットは Windows で開発している。macOS は Intel Mac（x86_64）と Apple Silicon（arm64）の
両方の実機で一通り検証済み**（2026-08-03: 導入 → EditMode → エディタ直結 E2E → Android ビルド →
エミュレーターのデバイス経路 E2E まで、どちらも全パス。**未確認のまま残っている項目は下表に明記**）。
**arm64 固有の差はセットアップ側だけ**で、スクリプトの分岐は追加不要だった（`/opt/homebrew` の
python も `~/.unity/bin` の arm64 版 Unity CLI もそのまま解決される）。arm64 で要る準備は
**AVD のシステムイメージを arm64 版にすること**（`system-images;android-<API>;google_apis;arm64-v8a`。
x86_64 イメージは動かない）と、**Homebrew の python が PEP 668 の「外部管理」なので
`pip install --user --break-system-packages` が要ること**。APK は既定の ARM64＋X86_64 同梱のままでよい。
**ここに書いていない失敗に当たったら、直したうえでキット作者へ報告してほしい。**

まず PowerShell 7 を入れる（macOS には標準では入っていない）:

```bash
brew install powershell   # Homebrew Core。**旧 powershell/tap は 2026-06 に廃止**され動かない
pwsh -v
```

Homebrew は Microsoft のサポート対象外（公式は「Alternate ways」扱い）。
**公式手段は .pkg**（2026 年 5 月リリース以降は Microsoft の署名・公証済みなので、
ダウンロードして開くだけで入る）。サポート対象の macOS は 14 / 15 / 26（PowerShell 7.6 時点）。

以降のコマンドは Windows と同じ。`pwsh` で起動したシェルから `.ps1` を実行する。

**OS で分かれる判断（実体の探し方・プロセスの見方）は `uapp_e2e/scripts/uapp-platform.ps1` に
集約してある。** mac で「見つからない」「動かない」が出たら、まずそこの解決関数を見ること。
ただし**直す場所がそこだけとは限らない** — 実際の開発でも「helper は正しいのに呼び出し側が
使っていない」「呼び出し側のパス組み立てが Windows 前提」といった不具合が出ている。
分かっている前提と既知の差分:

| 項目 | 実装 | 状態 |
|---|---|---|
| Unity エディタ実体 | `/Applications/Unity/Hub/Editor/<版>/Unity.app/Contents/MacOS/Unity` | Intel / Apple Silicon の両方で実測済み。違う場所なら `config/local.json` の `editorRoots` で上書きできる |
| Unity CLI（`unity`） | **PATH → `~/.unity/bin`（公式 install.sh の配置先）の順**で解決 | mac 版は公式スクリプトで入る: `UNITY_CLI_CHANNEL=beta bash -c "$(curl -fsSL https://public-cdn.cloud.unity3d.com/hub/prod/cli/install.sh)"`（`~/.unity/bin` へ配置・sudo 不要。認証は Unity Hub のログインを流用）。**PATH への追記は対話シェルの rc にしか行われない**が、スクリプト側は既定位置へフォールバックするので非対話シェルでもそのまま使える（`unity` コマンドを直接手で叩くときだけ PATH が要る） |
| Python | `python` → `python3` の順で実行ファイルを探す | **mac は `python` が無く `python3` だけ**という構成が普通（Homebrew はそれしか入れない）。文書中の `python …` の例も、その環境では `python3 …` と読み替える |
| Android SDK | `ANDROID_HOME` → `ANDROID_SDK_ROOT` → `~/Library/Android/sdk` | `emulator` は SDK 配下から直接解決する。**`adb` は PATH 経由で使う**が、PATH に無ければ SDK の `platform-tools` を実行時に PATH へ足す（pytest から呼ばれる Python ドライバも裸の `adb` を使うため、実体を差し替えるのではなく PATH を補う）。どちらも見つからなければ明示エラーで止まる |
| エディタが開いているかの判定 | `ps` のコマンドラインから `-projectPath` を読む | Windows の `Get-CimInstance` 相当が無いため。**ウィンドウタイトル由来の推定は mac では効かない** |
| `Temp/UnityLockfile` の排他判定 | **mac では機能しない** | Unix のファイルロックは助言的で、掴まれていても開けてしまう。判定は残り 2 信号で行う |
| `-Editor` の同時実行ガード（TOCTOU 層） | 名前付き Mutex を**ホスト全体スコープ**（`Global\`）で取る。**OS で分岐しない** | **これは mac 固有の差ではない**（Windows も同じ扱い。issue #24 で合意）。排他は 3 層あり、①`playMode ≠ stopped` で中断 / ②`Test-UnityProjectLocked` / ③名前付き Mutex。**③は①の TOCTOU（2 本が同時に `stopped` を読む窓）を塞ぐ補助層**で、実運用の二重実行は①が止める（①はエディタ自身に問い合わせるので OS のセッション概念と無関係）。**接頭辞なしの名前付き Mutex は `Local\`＝セッション単位**という .NET の仕様のため、素の名前だと Unix では `/tmp/.dotnet/shm/session<セッションID>/`（ID は `getsid()` 由来）に置かれ、**別ターミナルの 2 本が別々のロックを取って③が黙って無効になる**（2026-08-03 に mac で実測して修正）。Windows も RDP・簡易ユーザー切り替え・**セッション 0（タスクスケジューラ）**をまたぐと同型。`Global\` の作成に特権は不要で、Windows 11・非昇格での動作も実測済み。変換は `uapp-platform.ps1` の `Get-UappHostMutexName` |
| HTTP プロキシ配下の Unity CLI | `-UnityCliProxyDisable`（環境変数 `UAPP_E2E_UNITY_CLI_PROXY_DISABLE=1` でも可） | **プロキシがあると `-Editor` 系が一切動かないことがある**。CLI が localhost 宛ての Pipeline 通信までプロキシへ流し、プロキシが 503 を返して `unity status` が `unreachable` になる（ブリッジ側は健全）。`NO_PROXY` / `no_proxy` / `UNITY_NOPROXY` / `unity config proxy --bypass` は**いずれも効かない**（CLI の優先順位は コマンドライン引数 > 環境変数 > 保存設定 > OS 設定）。効くのは CLI 公式の `--proxy-disable` だけなので、`run-e2e.ps1` / `run-unity-tests.ps1` / `unity-editor-status.ps1` にオプトインのスイッチを用意してある。**既定はオフ**（プロキシを黙って無効化しない）。有効にすると認証も直結になるので、セッションが切れているときは先に `unity auth login` を通す |
| `publish-kit.ps1` | **Windows 専用** | 配布用の開発スクリプト。導入先では使わない（`verify-all.ps1` は 2026-08-04 に mac 対応済み。こちらも開発用で導入先では使わない） |
| 表示メッセージのパス区切り | Windows 表記（`\`）が残っている箇所がある | 実行には影響しない（実際のパス解決は `/` `\` どちらでも通る） |

**mac での立ち上げ順**（失敗したら次へ進まず、その場で直す）:

1. `pwsh -v` … PowerShell 7 が入っていること
2. `./install-to-project.ps1 -ProjectPath <対象>` … ファイル配置（展開したキットの中で実行する。
   ここで転ぶならパス解決の問題）
3. `cd <対象>` … **installer はカレントディレクトリを変えない**。移動しないと以降の相対パスが全部外れる
4. `./uapp_e2e/scripts/unity-editor-status.ps1` … エディタ検出（`ps` 経路の確認。
   Unity を開いた状態と閉じた状態の両方で見ると確度が上がる）
5. `./uapp_e2e/scripts/run-unity-tests.ps1 -Mode EditMode -NoUnityCli` … Unity 実体の解決と batchmode 起動。
   **`-NoUnityCli` を付ける**（付けないと Unity CLI 経由が優先され、mac で一番不安な
   `Unity.app/Contents/MacOS/Unity` の解決を通らないまま緑になる）
6. エディタ直結 E2E（pytest が再生中のエディタへ直接つながることの確認）。
   **これ自体は Unity のバージョンに依存しない** — 依存するのは自動化の導線だけ:
   - `./uapp_e2e/scripts/run-e2e.ps1 -Editor` … シーンを開く〜Play〜終了まで全自動。
     **Unity CLI と `com.unity.pipeline` を使うので Unity 6 以降**（2022.3 では明示エラーで止まる。
     mac に限らない仕様）
   - CLI が無い / Unity 6 未満なら**手動で同じことができる**: エディタで対象シーンを開いて Play →
     別シェルで `cd uapp_e2e/driver` →
     `$env:UAPP_E2E_EDITOR = "1"; pytest tests; Remove-Item Env:\UAPP_E2E_EDITOR`
     （adb 迂回。adb を直接使うテストは `-k` で除外する）。
     **最後の `Remove-Item` を省かない** — 立てっぱなしのまま同じシェルでデバイス経路へ進むと、
     ドライバが adb の使用を明示エラーで拒否する（実機を誤って検証しないための仕様）

### mac から Unity エディタの状態を調べるなら、先に権限を通す

**ここは人の操作が要る。** 許可ダイアログは AI から見えず押せないので、**AI は人に頼むこと**。
許可されていないと、**エラーではなく「無い」と答えて黙って外れる**ことがある。

**必要な許可**（システム設定 → プライバシーとセキュリティ）:

- **オートメーション** … `System Events` を操作する許可
- **画面収録** … `screencapture` でウィンドウを撮る許可
- **アクセシビリティ** … `System Events` で**ウィンドウを見る／キー入力を送る**なら追加で要る。
  **Unity エディタのプロセスに対しては、許可が通っていても `System Events` のウィンドウ列挙は 0 枚だった**
  （mac の実測。他のアプリでは未確認）。**0 枚を「許可が無い」と読まないこと**。詳細は `docs/ai-loop.md` の
  「OS レベルの UI オートメーション › やること: mac 自身を見る側」
  （未許可時の文言は `osascript is not allowed assistive access. (-1728)` の形になると思われる＝**推測**）

**「誰に許可するか」より「どの経路で呼ぶか」で決まる。** macOS の許可は**呼び出し元のアプリ**に
紐づくので、**AI のシェルから通ったコマンドが、人が Terminal から叩くと未許可**になりうる（逆も同じ）。
だから**許可の一覧を眺めるのではなく、実際に使う経路で 1 回確かめる**:

```bash
# オートメーション: 可視プロセスの名前が返れば通っている
# （**エラーが出るか、アプリ名が返らなければ未許可を疑う**。未許可時は
#  `Not authorized to send Apple events to System Events. (-1743)` の形になると思われる＝推測）
osascript -e 'tell application "System Events" to name of every process whose visible is true'

# 画面収録: 撮った PNG を画像として読み、**画面の中身が写っているか**を見る
# （ここで確かめるのは画面収録の許可まで。**ウィンドウ単位の撮影**
#  （`screencapture -x -o -l <windowId>`）は docs/ai-loop.md を見て別に 1 回試す）
# （**バイト数で判定しない** ― 未許可でも壁紙とメニューバーだけの画像が返れば
#  サイズは数 MB のままになりうる＝推測）
SHOT=$(mktemp -t uapp-perm-check)                      # **追跡されうるツリーへ置かない**。mktemp が作った実体をそのまま使う
                                                       # （`.png` を付け足すと別のパスになり、mktemp の実体が消し漏れる）
screencapture -x "$SHOT" && echo "$SHOT"               # 拡張子が無くても PNG で書く。**パスを表示して終える**
```

**ここで 1 回止めて、表示されたパスを次のツール呼び出しで画像として読む**（大きさは見ない。画面全体が写っていれば通っている）。
同じブロックで消すと、読む前に無くなる。読んだあとに消す:

```bash
rm -f <表示されたパス>
```

**アクセシビリティにはここで確かめるコマンドを置いていない**（ウィンドウを見る操作そのものが
「無い」と答えて黙って外れるため、通っているかを切り分けられない）。

**上の 2 つは「通っていることの確認」にはなるが、「未許可の検出」はできない。**
TCC の許可を落として対照を取ると以後の検証ができなくなるので、**未許可側は実測していない**
（＝上の 2 つの「思われる」は推測）。**返ってきた値を見て通っていると確かめるためだけに使うこと。**

**`0` や空文字を「出ていない」と読まないこと。** mac のウィンドウ調査は
**エラーではなく「無い」と答えて黙って外れる**。詳しくは `docs/ai-loop.md` の
「OS レベルの UI オートメーション」を読む。

## iOS で使う場合（macOS のみ）

**iOS の実行経路は 0.1.9 からこのキットに含まれている**（シミュレータ・実機とも）。
前提: macOS ＋ Xcode ＋ Unity の iOS Support モジュール。**Windows では動かない**。
**ビルドは各プロジェクトのやり方で行うこと** ― `build-ios.ps1` が面倒を見るのは
**Unity が書き出した `Unity-iPhone.xcodeproj` をそのままビルドする**構成だけで、
**`Unity-iPhone.xcworkspace` を要求する構成は対象外**（CocoaPods ＝ EDM4U が `Podfile` を
書き出すプロジェクトが典型）。対象外の構成で走らせると **Xcode 自身のメッセージ**
（例: `Unable to resolve module dependency: '<依存名>'`）で止まる。
**ただしメッセージで決めないこと** ― 同じ文言は別の原因でも出る。
**判定材料は「Unity の書き出し先に `Podfile` か `Unity-iPhone.xcworkspace` が在るか」**で、
在るならこの構成（＝キットの対象外）、無いなら別の原因なので通常どおり調べる。
その場合の**分担点は「Unity 書き出し」と「xcodebuild」の間**に置く:

- **Unity 書き出しはキットに任せる**のが安全（`build-ios.ps1` は
  `E2EBridge.Editor.BuildEntry.BuildIos*` を呼び、**そこが `UAPP_E2E_BRIDGE` を一時付与する**）。
  書き出された Xcode プロジェクト／workspace を、自分の手順でビルドする
- **Unity 書き出しから自分のパイプラインでやるなら、`UAPP_E2E_BRIDGE` define を自分で付ける**
  （docs/05 のスニペット）。**付けないと計装が入らず、ビルドは通るのに E2E が接続に失敗する**。
  `-Mode ios` の「恒久 define は不要」は**BuildEntry を通す前提**の話なので、ここで食い違う
- 出来た `.app` は `run-ios-e2e.ps1 -App <.app のパス>` へ渡せる。**ただし `-App` は計装の有無を
  検査しない**ので、`.app` の中の `Data/RuntimeInitializeOnLoads.json` に
  `BridgeBootstrap.Init` があることを自分で確かめること
**iOS だけで回す構成なら installer に `-Mode ios` を渡す**（Android の define・AVD・activity を
要求せず、`iosSimulatorPort` と package＝bundle id を必須として検査する。恒久 define は不要）。

### OS エージェント（画面タップ・アラート操作）を使うなら、先に端末側を設定する

**ここは人の操作が要る。** 設定画面は AI から触れないので、**AI は人に頼むこと**。
設定されていないと、**ログにも出力にも何も出ないまま**失敗する（原因が残らない）。

- **iOS 実機**: 設定 → プライバシーとセキュリティ → デベロッパモード（要求されたら）と、
  **設定 → デベロッパ → 「UI オートメーションを有効」を ON**（OFF のときの症状と復旧は下の制約表の行）。
  シミュレータでは不要
- **トークン**は AI の呼び出しをまたいで消える。回収のしかたと 401 の切り分けは
  `docs/ai-loop.md` の「OS レベルの UI オートメーション」
- **mac 側の権限**（オートメーション／画面収録／アクセシビリティ）は
  **Unity エディタの状態を mac から調べるときに要るもの**で、OS エージェントには要らない。
  上の `## macOS で使う場合` を読む

```powershell
# シミュレータ（署名不要）
uapp_e2e\scripts\build-ios.ps1                       # Unity 書き出し → xcodebuild → .app
uapp_e2e\scripts\run-ios-e2e.ps1                     # install → launch → pytest 一括
# 実機（Apple Development 署名が要る。チーム ID は必須 — 付けないと明示エラーで止まる）
uapp_e2e\scripts\build-ios.ps1 -Target device -Team <チームID> -AppId <チーム配下のbundle id>
uapp_e2e\scripts\run-ios-e2e.ps1 -Target device
```

実機の `-Team` / `-AppId` は `uapp_e2e\config\local.json` の `iosTeamId` / `iosDeviceAppId` に
書いておけば省略できる（チーム ID は `security find-identity -v -p codesigning` の `OU=`。
`-AppId` 未指定時は `e2e-config.json` の `package` を使うので、それがチームで登録できる
bundle id ならそのままでよい）。

- ビルドの既定エントリは `E2EBridge.Editor.BuildEntry.BuildIosSimulator` / `BuildIosDevice`
  （自前パイプラインを使うなら `-ExecuteMethod` で明示。**一時変更した設定は finally で復元される**）
- **`e2e-config.json` の `iosSimulatorPort` を必ず設定する**（installer のテンプレには入っている）。
  シミュレータのアプリは**ホストのポート名前空間で直接 LISTEN する**ため、
  `devicePort`・`editorBridgePort`・ホスト側 forward ポートの**どれとも別番号**にする（docs/02）
- adb を使うテストは iOS では明示エラーになる（`run-ios-e2e.ps1` が既知の adb テストを
  自動 deselect する。`-PytestArgs` は空白区切りで分割されるため、除外の追加は `--deselect` で）
- **アプリ外（システムダイアログ等）の操作とOS 層スクショが要るときは
  `run-ios-e2e.ps1 -OsAgent`**: 同梱の `oslayer\`（XCUITest ベースの OS レイヤーエージェント）を
  導入先でビルドして起動する。**実機は「設定 → デベロッパ → UI オートメーションを有効」が必須**
  （下の制約表参照）。**実機ではランナーの bundle id もチーム配下の値が要る** —
  既定の `com.uapp.e2e.osagent.runner` は他チームでは自動署名の App ID を取得できないので、
  `-OsAgentBundleId <値>` か `config\local.json` の `iosOsAgentBundleId` で上書きする。
  疎通・スクショ・タップは実機で実測済み、
  **文字入力（/type）・アラート（/alert）・スワイプ（/swipe）も実機で実測済み**（ほかの操作と、確かめた範囲は下の制約表）

**設計段階で次の制約を織り込んでおく**:

| 制約 | 内容 |
|---|---|
| **アプリの外は、計装だけでは操作できない** | 計装（E2EBridge）は Unity アプリの中で動くので、**外部ブラウザ・システムダイアログ・他アプリは `dump` にも `tap` にも現れない**。**Android にはこのキットの中に逃げ道がある**（`adb` の uiautomator 経由で `ui_tap` / `ui_type`。外部ブラウザでの認証も自動化できる）。**iOS 側の同梱手段は `-OsAgent`（XCUITest ベースの OS レイヤーエージェント）**で、座標タップ・スクショは実機で実測済み。**文字入力（`/type`）・アラート（`/alert`）・スワイプ（`/swipe`）も実機で実測済み**（`/type` はその後、フォーカスを持つ要素が見えないときに 409 で止めるよう変えた＝issue #85。変えたあとも実機では Unity の入力欄に入ることを確かめた）（検索欄に文字が入る／ダイアログのボタンを列挙して押すと消える／ページ送りが起きる。bundleId 省略で 400・非前面で 409 のガードも確認）。**端末の向きの変更（`/orientation`・`os_agent.rotate`）はシミュレータと実機（iPhone 8 / iOS 16）で実測**（自動回転のアプリは追従し、縦固定のアプリは縦のまま＝縦固定はシミュレータだけで確認。**エージェントを止めても向きは残る**ので、回したら戻す。実機では、人が端末を動かすとセンサーの向きに戻る）。**アクセシビリティの要素（検索・待つ・押す・文字を入れる。Safari に開いたページと、アプリに組み込んだ WKWebView の入力欄とボタンで実測）、アプリの状態・起動・終了、ダブルタップ・長押し・ピンチ、ホームボタン・URL を開く、フォーカスの無い `/type` を 409 で止める、はシミュレータで実測**（issue #85。実機（iPhone 8 / iOS 16）でも、ホーム画面の要素の検索・押す、アプリの状態・起動・終了、ジェスチャ、ボタン、URL、`/type` の 409、`device_log` を実測。Safari のページ（インターネット上）の見出しの検索・スクロールしてからのリンクの押下、アプリに組み込んだ WKWebView の要素の入力・押下も実機で実測。**Unity の入力欄への `/type` は実機では入り、シミュレータ（iPhone 16 / iOS 18.6）では 409**（フォーカスの要素が見えない）。**Unity の UI はアクセシビリティに出ないので、要素の操作は Unity の外が対象**）。**テスト中のアプリのログは `device_log`**（iOS では `Debug.Log` が OS のログに出ないので、ブリッジがアプリの中で溜めたものを読む。失敗時は `Builds/failure/ios-app-log.txt`）。**実機の実測値**: 文字入力は Unity の `InputField` に値が入ることを `get` で確認（**タップしてキーボードが出るまで待つこと** ― 出る前に送ると届かない。導入先は 2 秒）／スワイプは `ScrollRect` の `verticalNormalizedPosition` が 0.0 → 0.0737 と動いた／アラートは実在のダイアログを列挙・押下できた（**`available` にはボタン以外のラベルも混じる** ― iOS 26 の位置情報アラートでは「正確な位置情報: オン」というトグルのラベルが**2 回**出た。**一覧から機械的に選ばず、押したいボタン名を自分で決めて渡す**）。**ただしシステムアラートが出ている間、ブリッジは応答しない**（下の行） |
| **→ 設計への影響** | **iOS の E2E は「アプリ内で完結する導線」を基本に組む**。アプリ外は `-OsAgent` で広げられる（**扱える操作と、実機・シミュレータで確かめた範囲は前の行**）。ただし**外部ブラウザでの認証フローを最初から最後まで通した実測は無い**（要素を名前で押す・入力する手段はあるが、アプリ内の認証シートも含め、認証サービスの画面・ダイアログ・リダイレクトを通しては確かめていない）。**Unity の入力欄への `/type` はシミュレータ（iPhone 16 / iOS 18.6）では入らない**（409 で止まる。実機（iPhone 8 / iOS 16）では押して待つと入った）。シミュレータで入力欄に値を入れる手段は同梱していない（ブリッジに値を書き込むコマンドは無い）。シミュレータで入力の導線を通すなら、アプリ側にテスト用の口を用意するか、実機で確かめる。テスト用にアプリ内 WebView やモック認証へ切り替えられるビルド構成を用意しておくと、後で困らない |
| **画面の記録** | Android は `adb screencap` で**画面に出ているものをそのまま**残せる。iOS シミュレータは `simctl` で同じことができる。**iOS 実機は経路が端末で分かれ、2 つの条件は別物**: `-OsAgent`（XCUITest ベース）が使えるかは**次の行の `pairingState`** で決まる（使えれば OS 合成後の画面を撮れる。実機で実測済み。端末側の UI オートメーション有効化が前提）。一方 **`idevicescreenshot` の自動試行は同梱実装では iOS の主版 ≤16 のときだけ**（実測は iOS 16 の 1 台。iOS 17 以降は Apple が経路を変えたため試行しない）。下の行の計装スクショは Unity の描画のみで代替にならない |
| **端末によって使える手段が入れ替わる** | **`-OsAgent`（XCUITest）の可否は `pairingState` で判定する**（`xcrun devicectl list devices` の `pairingState` が `paired` でない端末は XCUITest の宛先にならない。`run-ios-e2e.ps1 -OsAgent` の事前ガードもこれを見る）。`idevicescreenshot` の自動試行条件は前の行のとおり iOS の主版 ≤16（実測では CoreDevice 非対応の iOS 16 端末で使え、対応端末では使えなかった — 各 1 台の実測で、一般化の裏は取れていない）。いずれにせよ**手段が端末で切り替わる前提で組む**。**`pairingState` で止められた端末（表示は `unsupported` とは限らず、CoreDevice が担当しない端末では `pairingState=未登録` になる）でも、go-ios を自分で用意すれば OS エージェントを動かせる** — 手順は同梱の [docs/09-ios16-osagent.md](docs/09-ios16-osagent.md)（iPhone 8 / iOS 16.7.16 で実測。**go-ios はキットに同梱しないので各自で用意する**。**ガードは正しいので外さないこと** — `-showdestinations` に出るようになっても `xcodebuild test` は同じ文言で落ちる、を実測している） |
| **ブリッジは loopback にしか bind しない** | `BridgeHost` は `IPAddress.Loopback` で待ち受ける（外部から到達できない設計）。**同じ Wi-Fi に置いても繋がらない**ので、USB が使えない場面の代替にはならない。iOS は `iproxy`、Android は `adb forward` の**トンネル前提**で組む |
| **端末ログは後から回収できない（ライブのみ）** | Unity の `Debug.Log` は iOS の syslog に出ないので、**`devicectl --console` を繋いでいた間しか残らない**。`log collect --device-udid` は root を要求して拒否される（導入先が実機で実測。**こちらでは未追試**）。**証跡が要る区間は、先に繋いでから操作する** |
| **USB ポートが塞がるときの逃げ道** | 有線ヘッドセット等で**ケーブルを抜くと、ブリッジも OS エージェントもコンソールも同時に失われる**（1 ポート機）。導入先が使えた回避は「**端末側でスクリーンショットを撮ってもらい、ケーブルを戻してから取り出す**」― `afcclient -u <UDID> ls DCIM/100APPLE` と `... get <名前> <保存先>`（libimobiledevice。**キットには同梱しない**）。`devicectl device copy from` の `--domain-type` は`temporary / appDataContainer / appGroupDataContainer / systemCrashLogs` だけで**写真領域に届かない**（導入先が実機で実測。**こちらでは未追試**） |
| **システムアラートが出ている間、ブリッジは応答しない** | **権限ダイアログ等が出ている間、iOS はアプリを非アクティブにする**ので Unity のメインスレッドが進まず、**ブリッジの ping がタイムアウトする**。**アプリは壊れていない** ― OS 層で閉じれば即座に復帰する。ドライバのタイムアウトは「アプリがフリーズ/ANR」も候補に挙げるが、**この経路ではそれが誤り**。アラートが出うる導線（位置情報・通知・ATT・ローカルネットワーク）では、**異常と読む前にシステムアラートを疑う**。閉じるときは **`os_agent.handle_alert("許可しない")` のようにボタン名を指定する** ― **省略すると先頭が押される**ので、確認のつもりの引数なし呼び出しで意図せず許可してしまう。2026-09-10 に導入先が実機で実測（アラート表示中は ping がタイムアウトし、閉じた直後に復帰） |
| **実機で XCUITest を使うなら端末側の設定が要る** | 「設定 → プライバシーとセキュリティ → デベロッパモード」を有効にしたうえで、**「設定 → デベロッパ → UI オートメーションを有効」も ON にする**。**これが無いときの症状が原因を全く示さない** — アプリの install も起動も通り、ランナーも起動して「Automation Running」まで表示されるのに、約 8 秒で `The connection was invalidated` になり、クラッシュレポートすら残らない（2026-08-06 に実測。**即終了する対照テストでも同じように落ちるので、そこで切り分けられる**）。**設定が ON の表示でも同じ症状が出ることがある**（2026-08-07 実測。端末の再起動後に再現し、対照テストすら落ちた）。そのときの**復旧手順は「USB を抜く → 端末を再起動 → ロック解除 → UI オートメーションを OFF→ON → USB を挿す」**（トグルを入れ直すとパスコードを求められる＝表示と実体が食い違いうる。**各手順の寄与は分離できていない**ので、確実に戻すための一続きの手順として実行する） |
| **OS エージェントは長丁場では落ちる前提で組む** | XCUITest ランナーが**約 85 分で終了した**実測がある（テスト自体は failure 扱い）。**落ちてもアプリとブリッジは無事**で、ブリッジ側の操作だけで画面を戻せた。長い検証では**途中で OS 層が使えなくなる前提**にし、必要な時に `-OsAgent` を張り直す |
| **実機で症状が出たときの切り分け** | ①**対照テスト** `xcodebuild test -only-testing:UappOsAgentRunner/UappOsAgent/testTrivial`（落ちれば端末側の前提が欠けている）②**ジェスチャ単体のプローブ** — 環境変数 `TEST_RUNNER_UAPP_OS_AGENT_GESTURE_PROBE=direct`（テストのスレッドから直接）または `=dispatch`（別キューから `main.sync`＝常駐時と同じ経路）を付けて `-only-testing:UappOsAgentRunner/UappOsAgent/testRunAgent` を実行し、ログの `gesture probe: sending / returned / survived` の**どこで途切れるか**を見る（`…_PROBE_GESTURE=tap\|swipe` / `…_PROBE_SECONDS` で調整）③常駐エージェント＋トンネルで単発のコマンド。**①の通過は常駐エージェントの生存を保証しない**（すぐ終わるので短い窓に掛からない）。**ケーブルを挿したまま端末を再起動した直後は症状が再現した**ので、まず上の復旧手順を試すのが早い |
| **ブリッジのスクショの限界** | 計装自身に撮らせる `screenshot` コマンドは全プラットフォームで使えるが、**Unity の描画しか写らない** — WebView・ネイティブダイアログ・ソフトキーボード・広告 SDK のビューは欠ける。**撮る瞬間だけアプリのフレームにコストがかかる**ため既定は無効（`UAPP_E2E_BRIDGE_SCREENSHOT=1` で有効化）。**OS 層のキャプチャが使えないときの代替**であって上位互換ではない |
| **実機は署名が要る** | シミュレータは署名不要だが、**実機は Apple Development 証明書とチーム配下の bundle id が要る**。加えて **iOS のバージョンで配備ツールが変わる**（iOS 17 以降は Xcode の `devicectl`、16 以前は `ideviceinstaller` 等） |
| **実行環境** | iOS のビルド・実行は **macOS でしかできない**（Xcode が要る） |

## 手順

### 1. ファイル配置（installer がある場合）

```powershell
# 配布キット / clone から:              .\install-to-project.ps1 -ProjectPath <対象プロジェクト>
# 開発リポジトリから（キット開発者）:   .\scripts\install-to-project.ps1 -ProjectPath <対象プロジェクト>
```

これで `Assets\uapp_e2e\E2EBridge`・`uapp_e2e\`一式・AIエージェント導線が配置される。

**終了コード 4 で止まったら（または出力に `[要確認] com.unity.pipeline が古い` の行があったら）、com.unity.pipeline の版をユーザーに確認する**（Unity 6 以降のプロジェクトで、
`Packages/manifest.json` の com.unity.pipeline がキットの検証した版より古いとき。**何も書き換えずに止まっている**）。
表示された内容（今の版・上げる先の版・上げないほうがよい場合）をユーザーに見せて上げるかを聞き、
同じコマンドに `-PipelineUpgrade yes`（上げる。**推奨**）か `-PipelineUpgrade no`（上げない）を付けて実行し直す。
上げると manifest の 1 行だけが変わる（`packages-lock.json` は次にエディタを開いたとき Unity が更新する）。
「推奨: いまは上げない」と出たら（エディタが開いている可能性）、閉じてから `yes` で実行し直すか `no` で進める。
同じ版・新しい版・`file:` や git の URL の値には触らない。キットを更新するたびに確かめるので、`no` と答えた場合は次の更新でもう一度聞かれる。
導線は `-Agents claude|codex|both`（既定 both）で選択できる: claude=`.claude\skills\`+`.claude\rules\`、
codex=`.agents\skills\`+`uapp_e2e\AGENTS.md`。後から追加したくなったら該当値で再実行すればよい
（再実行安全・既配置分の自動削除はしない）。
Codex ユーザーでルート `AGENTS.md` が無いプロジェクトは `-RootAgentsMd` を付けると
発見用ポインタも新規作成される（既存の AGENTS.md は変更されない）。

### 2. 環境の自動検出（推測せず、必ず実物から読む）

| 項目 | 取得方法 |
|---|---|
| Unityバージョン | `<プロジェクト>/ProjectSettings/ProjectVersion.txt` の `m_EditorVersion` |
| package（applicationId） | `ProjectSettings/ProjectSettings.asset` の `applicationIdentifier` の Android 値 |
| 画面向き | 同ファイルの `defaultScreenOrientation`（0=Portrait, 4=AutoRotation, 2/3=Landscape系） |
| 入力方式 | 同ファイルの `activeInputHandler`（0=レガシーのみ→**Bothへの変更が必要**、1=NIS、2=Both） |
| NGUI の有無 | `Assets/` 配下に `UICamera.cs` があるか（Glob） |
| NGUIの入力読み | `UICamera.cs`（または入力ラッパー）が `Input.touchCount` を直読み→レガシー構成 |
| インストール済みエディタ | **Windows**: `C:\Program Files\Unity\Hub\Editor\` と `D:\Unity\Hub\Editor\` 等を列挙 / **macOS**: `/Applications/Unity/Hub/Editor/`（実体は `<版>/Unity.app/Contents/MacOS/Unity`）。別の場所に入れている場合は `config/local.json` の `editorRoots` に足す |
| AVD | `emulator -list-avds`。emulator の実体は SDK 配下（**Windows**: `%ANDROID_HOME%\emulator\emulator.exe` / **macOS**: `~/Library/Android/sdk/emulator/emulator`）。SDK は `ANDROID_HOME` → `ANDROID_SDK_ROOT` → OS 既定の順に探し、**目的のツールが実在する候補**を選ぶ |
| カスタムActivity | `Assets/Plugins/Android/AndroidManifest.xml` があれば MAIN/LAUNCHER の activity 名。**Unity 6 系は既定が `UnityPlayerGameActivity`（GameActivity方式）の場合がある** — 初回インストール後に `adb shell cmd package resolve-activity --brief <package>` で実際の値を確認するのが確実 |

### 2.5 構成判定とセットアップ分岐（検出結果からここで決める）

検出した「UIフレームワーク × 入力方式」で以降のセットアップと使用APIが変わる。
判定結果は `uiType` として e2e-config.json に記録する。

| 検出結果 | uiType | セットアップ上の追加作業 | テストで使う操作API |
|---|---|---|---|
| uGUI + New Input System | `ugui-nis` | なし（標準） | `tap / press / pinch`（Touchscreen注入） |
| uGUI + レガシーのみ | `ugui-legacy` | **なし**（Input Handling・EventSystem・パッケージ追加のいずれも不要） | `ugui_tap / ugui_press / ugui_release / ugui_drag`（**`pointer_*` は届かない**）＋実入力検証は adb タップ |
| NGUI + NIS配線済み（入力ラッパーがMouse/EnhancedTouchを読む） | `ngui-nis` | なし | `tap / press / pinch` ＋ `ngui_*` も可 |
| NGUI + レガシー読み（UICameraが`Input.touchCount`直読み） | `ngui-legacy` | **なし**（Input Handling の変更もパッケージ追加も不要になった） | `ngui_tap / ngui_press / ngui_release`（**`pointer_*`は届かない**）＋実入力検証は adb タップ |
| uGUI と NGUI が混在 | `mixed` | 上記の該当分岐を両方適用 | 要素の `ui` フィールド（dump）で使い分け |

判定に自信が持てない場合（入力ラッパーが独自実装等）は、根拠（該当コードの抜粋）を添えて
ユーザーに確認してから進める。

### 3. 設定ファイルの生成

検出結果を反映して作成・編集する:

- `uapp_e2e/e2e-config.json` — package / activity / orientation / tests / devicePort / editorBridgePort / **iosSimulatorPort（iOS を使う場合は必須）** / **uiType（手順2.5の判定結果）** / `editorResolution` / `deviceRotation`
  （**`editorResolution` は UI の設計解像度が既定と違うプロジェクトでは必ず設定する** — 違う解像度で流すと座標決め打ちのテストだけが静かに壊れる）
  （同一デバイスに他の計装アプリが入る可能性があれば devicePort を、複数プロジェクト並行開発の
  可能性があれば editorBridgePort を、それぞれ他と重複しない値に）。
  **editorBridgePort は「ホスト側の forward ポート」（`config/local.json` の `bridgePort`）とも別番号にする** —
  デバイス実行が張った adb forward は実行後も残るので、同じ番号だと次にエディタ直結を回したときに
  接続先を奪われる（installer と run-e2e が検査して警告する）
- `uapp_e2e/config/local.json` — `local.sample.json` をコピーし、検出した AVD 名・エディタルートを記入。
  対象バージョンのエディタが見つからなければ**ユーザーに報告して指示を待つ**（勝手にインストールしない）。
  AVD が列挙できない場合（サンドボックスで Android SDK を読めない等）は推測で埋めず、
  **暫定値を使ったことを明記してユーザーに実在の AVD 名を確認する**

### 4. プロジェクト設定の変更（変更は最小限・すべて可逆）

1. `Packages/manifest.json` に追加（未導入の場合のみ。既存 Newtonsoft DLL があればパッケージは追加しない）:
   - `com.unity.nuget.newtonsoft-json`: "3.2.1"（**必須**）
   - `com.unity.inputsystem`（**任意**。2022.3系: "1.7.0" / Unity 6系: "1.14.0" 以降。
     **そのUnityバージョンに存在する版か注意**）
     - **入れなくても計装はコンパイルでき**、dump / resolve / hittable / `ugui_*` / `ngui_*` は全部動く。
       要るのは `pointer_*`（`tap` / `pinch`）とキー / マウス / パッドの注入を使うときだけ
     - **レガシー Input のプロジェクトには入れないほうがよい** ―
       入れて `activeInputHandler` が 0 のままだと、**GUI でエディタを開いたとき**に
       Input System が「Do you want to enable the backends?」のモーダルを出して**エディタが止まる**
       （batchmode では出ない）。**Yes を押すと 2（Both）に変わってエディタが再起動する**
2. **`activeInputHandler` は変更しない**（0 のままでよい）。0 のままでも `ugui_tap` 系 / `ngui_tap` 系は動く。
   - **変更が要るのは「NIS 経由の入力注入を使いたいとき」だけ** ―
     `pointer_*`（`tap` / `press` / `pinch`）とキー / マウス / パッドの注入がそれに当たる。
     使いたい場合だけ 2（Both）へ（レガシー入力の挙動は変わらない）
   - **0 のままなら**: キー / マウス / パッドの注入は明示エラーになり
     （**パッケージ未導入なら `INPUT_SYSTEM_NOT_PRESENT`、導入済みで 0 なら `INPUT_BACKEND_LEGACY`**。
     直し方が違うので区別している ― 前者はパッケージ追加、後者は Player Settings）、
     **`Input.touchCount` 直読みのピンチは動かせない**（レガシー Input に注入の API が無いため。
     実マルチタッチが要るなら OS 側の手段になる）。
     **UI 操作と、uGUI の経路を通るマルチタッチ**（A を押しながら B をタップ）は
     `ugui_*` / `ngui_*` で行える
   - **EventSystem を `InputSystemUIInputModule` へ替える必要は無い**。
     替えると**計装ビルドと本番ビルドで uGUI の経路が別物になる**ので、勧めない
3. テスト用ビルドへの `UAPP_E2E_BRIDGE` define 付与:
   - 自前ビルドスクリプトがある → そこに define 追加処理を組み込む（docs/05 のスニペット）
   - 無い → Player Settings の Scripting Define Symbols へ追加（本番ビルド前に外す運用をユーザーに確認）
   - **iOS だけで使う場合（installer に `-Mode ios`）はビルドのための付与は不要** —
     `build-ios.ps1` の既定エントリ（BuildEntry）がビルド時に一時付与し、終了時に復元する。
     **例外はエディタ直結**: iOS プラットフォームのまま Play で使うなら iOS ターゲットへの
     付与が要る（エディタはアクティブターゲットの define でコンパイルするため。Windows でも可）。
     その場合、**BuildEntry を通さない本番 iOS ビルドには計装が混入する**ので本番前に外す運用を明確に。**運用に頼らず機械で止める**なら `e2e-config.json` に `"productionGuard": { "devDefine": "<開発版ビルドの目印 define>" }` を書く （`UAPP_E2E_BRIDGE` があるのにその define が無いビルドをプリプロセスで失敗させる。**既定は無効**・外すときは環境変数 `UAPP_E2E_SKIP_PRODUCTION_GUARD=1`。詳細は docs/05）
4. `uapp_e2e/config/local.json` と `uapp_e2e/Builds/` はコミットしない。**ほかに何をコミットするかは導入先が決める**
   （判断材料・自作テストの置き場所・`.gitignore` の例は `uapp_e2e/docs/05-install-to-project.md` の「複数のマシンで使う・コミットの判断材料」）
5. `.claude/rules/uapp-e2e.md` と `uapp_e2e/AGENTS.md` が配置されていることを確認（installer が配置する。
   これらが `uapp_e2e/CLAUDE.md` への参照導線となるため、**プロジェクト本体の CLAUDE.md は書き換えない**。
   既存のルート AGENTS.md への自動追記もしない — 統合はユーザーに提案し判断を仰ぐ）

### 5. 検証（ここまでの成果を必ず実際に動かして確認）

**まず 5a（エディタ再生・数分）で疎通させてから 5b（APKビルド・十数分）へ進む。**
計装のコンパイル・NGUI検出・プロトコル疎通は 5a で全部検証でき、失敗時の切り分けもビルドと分離できる。

#### 5a. エディタ再生で疎通（数分・デバイス/adb 不要）

**Unity CLI がインストール済みで対象が Unity 6 以降なら、1コマンドで完結する**
（シーンオープン→Game view解像度設定→Play開始→pytest→Play終了まで全自動。人手でのPlay操作は不要）。
**先に Unity CLI の版を確かめる**: com.unity.pipeline 0.8.0-exp.1 と 0.9.1-exp.1 は Unity CLI 1.0.0-beta.15 で、
0.9.1-exp.1 と 0.10.0-exp.1 は 1.0.0-beta.16 で検証した（0.10 は 2026-11-04 に Windows と macOS・uGUI のサンプル 1 本のエディタ直結と EditMode、
2026-11-05 に Windows・Unity 6 のサンプル 3 本のエディタ直結・EditMode（テストのある 2 本）・Android のビルドと E2E）。
0.10.0-exp.1 は 1.0.0-beta.17 でも検証した（キット 0.1.31 のリリース検証。Windows と macOS でエディタ直結と EditMode）。
1.0.0-pre.1 は 1.0.0-beta.17 で検証した（キット 0.1.32 のリリース検証。Windows と macOS でエディタ直結と EditMode。1.0 は `script eval_file` が無くなったので、キットは 0.10 以降には `script eval --file` で送る）。
正式版の 1.0.0 は Unity CLI 1.0.0 で検証した（キット 0.1.33 のリリース検証。Windows と macOS でエディタ直結と EditMode）。
Unity CLI 1.0.0 と 1.0.0-pre.1・0.10.0-exp.1 の組み合わせは、macOS・サンプル 1 本でエディタ直結・EditMode・エディタを閉じる処理だけを確かめた（キット 0.1.33 の並行検証）。
1.0.1 は Unity CLI 1.0.1 で検証した（キット 0.1.34 のリリース検証。Windows と macOS でエディタ直結と EditMode。1.0.1 と 1.0.0 のコードの違いは `set_auto_tick` だけで、キットは使っていない）。
**1.0.1 は Unity CLI 1.1.0 でも検証した**（キット 0.1.35 のリリース検証。Windows と macOS でエディタ直結と EditMode）。
**1.2.0 は Unity CLI 1.4.0 で検証した**（キット 0.1.36 のリリース検証。Windows と macOS でエディタ直結と EditMode）。
**1.2.0 は Unity 6000.3.10 以前ではコンパイルできない**（6000.3.11f1 で公開された `PanelSettings.renderMode` を使うため。開くと `Enter Safe Mode?` で止まる）。
そのためキットは、プロジェクトの Unity が **6000.3.0〜6000.3.10 なら 1.1.0** を入れる（1.1.0 は Unity CLI 1.4.0・Unity 6000.3.6f1 で、Windows のエディタ直結と EditMode を確かめた）。
6000.3 以外（6000.0〜6000.2・6000.4 以降）と 6000.3.11f1 以降は 1.2.0（1.2.0 が通ることを確かめたのは 6000.2.10f1 と 6000.3.31f1。6000.0・6000.1・6000.4 以降と 6000.3.11f1 そのものは未実測）。
**1.2.0 は `com.unity.test-framework` を依存から外した**。古い pipeline 経由で test-framework を得ていたプロジェクトは、1.2.0 に上げるとテストの asmdef がコンパイルできなくなる。
installer と注入が pipeline を上げるときは、`Packages/packages-lock.json` にある版で `com.unity.test-framework` を manifest に 1 行足す（足せない・判定できないときは理由を出す）。自分で上げるなら manifest に足しておく。
Unity CLI 1.1.0 から `unity pipeline install` がエージェントのスキル（unity-pipeline）も入れる。**Unity CLI 1.4.0 からは、入る場所がプロジェクトの中**（エージェントごとのフォルダ。例: Claude Code なら `.claude/skills/unity-pipeline/`）になり、`git status` に出る。
キットは CLI の既定に従うので、下の `run-e2e.ps1 -Editor` などをエディタが開いていない状態で実行する（キットが `pipeline install` を呼ぶ）と、スキルが入ることがある（どのクライアントに入るかは CLI が決める。実行しているエージェントと、既に Unity のスキルを持つクライアント＝CLI の変更履歴）。
入れたくなければ `-UnityCliNoSkill`（`run-e2e.ps1` と `run-unity-tests.ps1`）か環境変数 `UAPP_E2E_UNITY_CLI_NO_SKILL=1` を付ける（CLI が 1.1.0 以上のときだけ `--no-skill` を付けて呼ぶ）。
入ったスキルを消すのは、**そのプロジェクトのフォルダで** `unity skill uninstall unity-pipeline`（プロジェクトの中のコピーは、その中で実行したときだけ対象になる。既定でそのスキルを持つ全クライアントが対象）。
スキルとキットの手順が食い違うときの扱いは `CLAUDE.md`（このキットの運用ガイド）の「失敗解析の優先順位」の節にある、`unity cmd` を直接叩くときの段落。
**入る版はキットが決める**（`--version` を付けて呼ぶので、**Unity CLI は 1.4.0 に上げてから実行する**。1.0.x・1.1.0 の CLI が `--version` を受けるかは未実測）: 注入モード（`inject-to-project.ps1`）が足す版と、installer の経路で下の `run-e2e.ps1 -Editor` の初回にキットが `unity pipeline install --version <版>` で入れる版は、どちらも上の規則（1.2.0、6000.3.0〜10 は 1.1.0）。
すでに古い版が入っていれば、installer と注入が手順 1 の確認のうえで上げる。自分で `unity pipeline upgrade` や `unity pipeline install --force` を叩くと最新が入る（6000.3.10 以前では止まる）。
入っている版は `Packages/packages-lock.json` の `com.unity.pipeline` の `version` で見る。
**推奨は pipeline を 1.2.0（6000.3.0〜10 は 1.1.0）に上げ、Unity CLI を 1.4.0 に揃えること**（pipeline 1.2.0 と Unity CLI 1.3.0 以前の組み合わせは未実測）。
pipeline を 1.0.1 のまま使うなら Unity CLI 1.1.0（または 1.0.1）、1.0.0 のままなら Unity CLI 1.0.0、1.0.0-pre.1 のままなら Unity CLI 1.0.0-beta.17（または 1.0.0。上の行）が検証した組み合わせ（Unity CLI 1.4.0 との組み合わせは未実測）。
pipeline を上げずに 0.10 以前のまま使う場合も、検証した組み合わせはこの段落の上の行（Unity CLI 1.0.1 以降との組み合わせ、Unity CLI 1.0.0 と 0.9.1 以前の組み合わせは未実測）。
0.x から 1.2.0 へ上げると、0.x の pipeline の設定は引き継がれず、残った `EditorPipelineManager.asset` は missing script と表示される（pipeline 1.2.0 の仕様。installer と注入は上げるときにこの注意を出す）
（0.8.0-exp.1 と 1.0.0-beta.16 の組み合わせは未実測。
上げなかった場合は `run-e2e.ps1 -Editor` が注意を 1 行出す。注入の対象なら `-Eject` してから `-PipelineUpgrade yes` で注入し直す）:

```powershell
.\uapp_e2e\scripts\run-e2e.ps1 -Editor
# adb を使うテストがある場合は除外: -PytestArgs "--deselect tests/xxx.py::test_yyy"
```

結果に **`test_bridge_ping` の PASSED が含まれていることを確認する**（キット同梱の疎通スモーク。
単体テストだけの「N passed」はブリッジに一度も接続していないので、導入検証の証明にならない。
`test_bridge_ping` が SKIPPED のままなら run-e2e 経由で実行できていない）。
**`-PytestArgs "-k …"` や `--deselect` で絞ると、このスモークごと外れて「passed」だけが残る**ので、
導入検証の一発目は絞り込みなしで（`tests` を個別ファイルに変えずに）実行すること。
エディタが別タスクで Play 中の場合は明示エラーで停止する（排他ガード）。

**エディタと Pipeline（com.unity.pipeline）の状態で、run-e2e の動きが変わる**（どれも run-e2e が自分で判定する）:

| 状態 | run-e2e の動き |
|---|---|
| 最初の `unity status` が応答しない（既定 60 秒。`-UnityCliProbeSeconds` で延ばせる） | その場で止まる。`unity doctor` で状態を見て、認証が切れていれば `unity auth login`（CLI を使わない手動の手順は下） |
| エディタが Pipeline に接続している | そのまま使う |
| このプロジェクトを開いている Unity がいない | 入っている pipeline がこの Unity の版でコンパイルできない組み合わせ（1.2.0 以上 × 6000.3.10 以前）なら、開く前に止まる。そうでなければ `unity pipeline install` を呼ぶ（入っていなければ `Packages/manifest.json` に、上の規則の版を `--version` で指定して追加する。Unity CLI 1.1.0 以上はエージェントのスキルも入る（`-UnityCliNoSkill` で止める）。失敗すればそこで止まる）→ エディタを開き、接続して準備が終わる（ready）まで 600 秒ほど待つ。超えたら止まるので `Editor.log` を見る |
| このプロジェクトが掴まれているのに Pipeline が応答しない | コンパイル中か、ダイアログで止まっている可能性があるので 300 秒ほど待つ（ダイアログなら下の注記のとおり途中で止まる）（応答すればその時点で進む）。待ち終えて掴まれていなければ上の行の動きへ進む。まだ掴まれていれば「エディタは既にこのプロジェクトを開いていますが、Pipeline に接続していません」で止まる（二重起動はしない）＝下の「止まったら」へ |

- 待ち時間は、1 回の確認に最長 60 秒かかるぶん少し延びることがある
- どの待ちでも、`unity status` が「エディタがダイアログで止まっている」（`blockedBy`）と 3 回続けて言えば、待たずに止まる（`Enter Safe Mode?` などは待っても進まないため。Windows では CLI の版を問わず、macOS では Unity CLI 1.4.0 以上のとき。macOS では題名が無いことがあり（Safe Mode などのアラート）、そのときは題名なしと出る）。新しい版の Unity を初めて GUI で開くと「Unity Editor Software Terms」（利用規約への同意）で止まることがある＝ batchmode では出ない。エディタの画面で同意してから実行し直す。メッセージに候補（コンパイルエラー・確認のダイアログ・人の操作待ち）と `Editor.log` の場所が出るので、エディタの画面でダイアログを確かめる
- 「掴まれている」には、エディタが開いているときのほか、同じプロジェクトを batchmode の Unity が掴んでいるときと、Unity のプロセスを判定できないときも入る
- どの経路でも、接続したあとに版差の確認として eval を 1 回送る。失敗すれば理由を出して止まり（版の食い違いなら検証済みの組み合わせもメッセージに出る）、一過性と分かった失敗なら先へ進む

**「Pipeline に接続していません」で止まったら**、`.\uapp_e2e\scripts\unity-editor-status.ps1` で状態を見る
（`state` の読み方は `docs/ai-loop.md` の「内側ループ」）:

- **プロセスの一覧に、`→ このプロジェクト` と付いた batchmode の Unity があれば**（`state` に関わらず）、画面は無いので、
  その Unity の終了を待つ。`build-android.ps1` のビルドなら、そのログ（`uapp_e2e/Builds/build-<プロジェクト>.log`）に
  `[E2EBridge.BuildEntry] result=` の行が出たあと更新が止まっていれば、ビルドは終わっていて終了だけがハングしているので終了させる
  （この行はキットのビルドメソッドが出す。`-ExecuteMethod` で自前のメソッドを使うと出ない）。
  **`（別プロジェクト）` の Unity には触らない**
- **`open` でも「Pipeline 接続: なし」と出る**なら、com.unity.pipeline が入っていないか、エディタがまだ読み込んでいないか、
  CLI がこのエディタを見つけられていない（手動の Play は使えるので `open` と判定される）。`Packages/manifest.json` に com.unity.pipeline があるかを見る:
  - 無ければ、**エディタを閉じて再実行する**（「開いている Unity がいない」の動きで入る）か、エディタの Package Manager で追加する
  - 有れば、パッケージの読み込みとコンパイルのエラーが無いかを `Editor.log` で見る
    （Windows は `%LOCALAPPDATA%\Unity\Editor\Editor.log`、macOS は `~/Library/Logs/Unity/Editor.log`。Console に出るエラーはここにも出る）。
    別のプロジェクトの Unity も動いていると、このファイルがこのプロジェクトのものとは限らない
    （複数の Unity が同時に動くと既定の `Editor.log` は競合する。`docs/ai-loop.md` の「内側ループ」）。
    先頭近くの `COMMAND LINE ARGUMENTS:` の下にある `-projectpath` の値で、どのプロジェクトのログかを確かめる
    （Windows で `-useHub` 付きの起動のときに確認した綴り。ほかの起動のしかたは未確認で `-projectPath` になりうるので、大小文字を区別せずに探す）。
    エラーがあれば先に直す（コンパイルエラーのまま閉じて開き直すと `Enter Safe Mode?` で止まる）。
    無ければ読み込みが終わるのを待ってから再実行し、それでも同じなら、エディタを閉じて再実行する
  - **エディタを閉じる前に**、そのエディタを人が使っていないか、未保存の変更（シーン・プレハブ）が無いかを確かめる
- `starting-or-blocked` なら、起動途中かモーダルダイアログ待ちか、長い import・コンパイル・重い処理でメインスレッドが塞がっている
  （この判定では区別できない）。20〜30 秒あけて状態を見直し、`open` にならなければ画面を確認する。
  画面にダイアログが無ければ、下のプロキシも疑う（状態を見るスクリプトにも `-UnityCliProxyDisable` を付けて測り直す）
- 「Unity CLI: … 秒で応答なし」と出たら、CLI が応答していない（上の表の 1 行目と同じ。`unity doctor` で状態を見て、認証が切れていれば `unity auth login`）
- `unknown` なら、プロセスを列挙できていないので、表示された警告の原因を直してから再実行する
- `closed`、または `open` で「Pipeline 接続: あり」なら、止まったあとに状態が変わっている（エディタが閉じた・読み込みが終わった）ので、そのまま再実行する
- ほかの原因: HTTP プロキシ配下なら `-UnityCliProxyDisable`（上の「macOS で使う場合」の表。Windows でも同じ）。
  macOS では画面ロック中もエディタが応答しない（`docs/ai-loop.md` の「内側ループ」）

Unity CLI が無い / Unity 6 未満の場合は以下の手動手順で行う。

1. コンパイル確認: 対象バージョンの Unity でバッチ起動し `error CS` が無いこと
2. エディタでも `UAPP_E2E_BRIDGE` define が有効なことを確認して Play
   （define をビルドスクリプトでのみ付与する構成では、一時的に Player Settings の
   Scripting Define Symbols へ追加して再コンパイルさせる）
3. ping（ブリッジは `e2e-config.json` の `editorBridgePort` で待ち受け、`BridgeClient()` が同じ値を自動解決する）:
   ```powershell
   cd uapp_e2e\driver
   # **UAPP_E2E_EDITOR=1 を付ける**: この宣言があるときだけ、ドライバは接続先が本当にエディタかを
   # ping の platform で確かめて、違えば止める（デバイス実行が残した adb forward が同じポートを
   # 握っていると、エディタのつもりで端末のアプリの ping を「疎通できた」と表示してしまう）。
   # **使い終わったら必ず消す** — 残ったままデバイス経路へ進むと adb が明示エラーで拒否される
   $env:UAPP_E2E_EDITOR = "1"
   try { python -c "from e2e_driver import BridgeClient; print(BridgeClient().connect().ping())" }
   finally { Remove-Item Env:\UAPP_E2E_EDITOR -ErrorAction SilentlyContinue }
   ```
4. `ping` 応答の `ngui` が手順2の検出と一致することを確認
5. pytest まで流す場合はエディタ直結モード（adb を迂回）で:
   ```powershell
   $env:UAPP_E2E_EDITOR = "1"; pytest tests; Remove-Item Env:\UAPP_E2E_EDITOR
   ```
   `adb.*` を直接呼ぶテスト（`adb.clear_logcat` の例外アサート・adb タップ）はこのモードでは明示エラーになる（例外アサートは `device_log` で書けば回る）。
   その場合は `-k` で除外して流し、除外分は 5b で検証する。
   **サンドボックス環境（Codex 等）で pytest がハング/失敗する場合**: pytest の一時領域が
   ワークスペース外の `%TEMP%` に作られ書き込み拒否されるのが典型原因。
   `--basetemp ..\Builds\pytest-tmp`（`driver\` から実行時。Builds は gitignore 済み）を付けて回避する

#### 5b. APK ビルドで実機/エミュレーター検証（十数分）

**Android を使わない運用（エディタ直結E2Eだけで回す）なら 5b は行わない。**
その場合は 5a の完了をもって導入完了とし、次のように扱う（installer に `-Mode editor` を渡すと
残手順の表示もこの前提になる）:

| 項目 | エディタ専用運用での扱い |
|---|---|
| `UAPP_E2E_BRIDGE` define | **Build Settings で選んでいるプラットフォーム**に付ける（Android のままでも Standalone でもよい。エディタはアクティブなターゲットの define でコンパイルする） |
| `e2e-config.json` の `package` / `activity` | 使わないので空でよい（adb を使わないため） |
| `config\local.json` の `avd` | 不要 |
| 実行コマンド | `uapp_e2e\scripts\run-e2e.ps1 -Editor` と `run-unity-tests.ps1 -Mode EditMode -Editor` |

1. ビルド: `uapp_e2e\scripts\build-android.ps1`（初回はIL2CPPで10分超。**エミュレーターは止めた状態で始める** ―
   動いていると開始を拒否する。AVD とプロジェクトが別ディスクにある等、奪い合いが無い環境なら
   `-AllowRunningEmulator`（または `UAPP_E2E_ALLOW_RUNNING_EMULATOR=1`）で外せる）。
   **Gradle プロジェクトを書き出す構成**（`exportAsGoogleAndroidProject`。APK は後段の gradlew が作る）では、
   自前のメソッドを `-ExecuteMethod` で渡し、`-Output` に書き出し先ディレクトリを渡す（中のファイルの日時と計装の登録簿を検査する）。
   gradlew で作った APK は `run-e2e.ps1 -Apk <APK>` で渡す
2. エミュレーター起動 → `uapp_e2e\scripts\run-e2e.ps1`（テスト未作成なら ping 疎通のみ。
   5a で Player Settings に足した define をビルドスクリプト付与へ戻す場合はここで外す）

   **`run-e2e.ps1` の adb 呼び出しには期限がある**（応答しない adb server に掴まったまま
   無言で止まらないため）。**遅いだけの環境で確定失敗にしないよう、延ばす口を用意してある**:

   | 用途 | 既定 | 変える環境変数 |
   |---|---|---|
   | デバイスの接続待ち（`wait-for-device`） | 120 秒 | `UAPP_E2E_ADB_WAIT_DEVICE_SECONDS` |
   | インストール | 600 秒 | `UAPP_E2E_ADB_INSTALL_SECONDS` |
   | アプリ起動（`am start -W`） | 180 秒 | `UAPP_E2E_ADB_START_SECONDS` |

   **`0` は「制限なし」ではない**（即座に打ち切る）ので、数字でない値や `0` を入れると
   警告を出して既定値で続ける。期限を超えたときのメッセージは**観測したことだけ**を書く
   （adb server とデバイスのどちらが原因かは、その時点では区別できない）。
3. 結果（検出した構成・変更したファイル一覧・疎通結果）をユーザーに報告

### 6. 最初のテスト作成（ユーザーが望む場合）

`e2e-write-test` スキル（`.claude/skills/` および `.agents/skills/` の `e2e-write-test/`）の手順に従う。
**必ず dump で実物の UI 階層を見てから書く。**

## トラブル時

`uapp_e2e/CLAUDE.md` の失敗解析手順と `docs/05-install-to-project.md` のトラブルシューティングを参照。
判断に迷う変更（プロジェクト設定の書き換え等）は実行前にユーザーへ提示すること。

**「キット所有ファイルが大量に改変されている」ように見えるとき**は、照合方法を疑う。
`kit-manifest.json` のハッシュは**テキストの改行を LF に正規化してから**取っているので
（Windows で導入 → commit → mac でチェックアウト、で全件が誤検知になるのを防ぐため）、
**素の `Get-FileHash` / `sha256sum` と直接比べると CRLF を含むファイルは軒並み不一致に見える**。
照合は `install-to-project.ps1 -VerifyManifest` で行う（導入はせず照合のみ。
改変・不在があれば終了コード 1、manifest が無ければ 2）。

**installer は導入先にはコピーされていない**（配布 zip の直下にあり、キットは
`uapp_e2e\` 配下だけを置く）。したがって**展開した zip の側から実行する**:

```powershell
<zip を展開した場所>\install-to-project.ps1 -ProjectPath <このプロジェクト> -VerifyManifest
```

展開先を残していない場合は、`uapp_e2e\VERSION` に書かれている版の zip を取り直して展開する
（**版が違う installer で照合しない** ― 所有ファイルの一覧が変わっていると結果が食い違う）。

導入先で実際に「ほぼ全件が改変されている」と読み違えた例がある（原因は素の SHA256 での
自前照合で、**実際の改変は 0 件**だった）。

**manifest に載るのは、キットが実際に配ったファイルだけ**（v0.1.14 から）。
`uapp_e2e\scripts\` などに導入先が置いた自作ファイルは**載らない**ので、
改変警告にも `-VerifyManifest` の [不在] にもならない。
以前は場所で決めていたため、**自作分が「キット所有」として記録され、
`scripts-local\` へ移した瞬間に「不在」で終了コード 1** になっていた。

**ただし `uninstall.ps1` は今もディレクトリごと消す**（あちらは manifest を見ない）。
導入・更新のたびに installer が「キットが配っていないファイル」を **[情報] で列挙**し、
領域ごとの退避先を案内するので、消えて困るものはそれに従って移す。

**注入モード（`inject-to-project.ps1`）の対象には manifest が無い。**
`-VerifyManifest` はその状態を検出して「注入モードです」と伝え、終了コード 2 で止まる
（**installer を実行してはいけない** ― フル導入になると `-Eject` の前提が崩れる）。

## ライセンスと商標

このキットは **MIT ライセンス**（同梱の `LICENSE`）。計装コード・ドライバ・スクリプトはすべて
このキットの著作物で、有償アセットや伝播性ライセンスのコードは含まない。

- NGUI 連携（`NguiAdapter`）は**リフレクションで型名を参照するだけ**で、NGUI のコードは同梱しない。
  NGUI を使うかどうかは導入先プロジェクトの資産とライセンスに従う
- Unity・Input System・Newtonsoft.Json・Android SDK・Python 等は**再配布していない**。
  それぞれの提供元から導入し、各ライセンス・利用規約に従うこと
- Unity は Unity Technologies、Android は Google LLC、NGUI は各権利者の商標。
  **このキットは Unity Technologies 公式の製品ではなく、提携・承認も受けていない**