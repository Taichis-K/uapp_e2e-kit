# 指定サンプルプロジェクトの APK インストール〜アプリ起動〜pytest 実行を一括で行う。
# プロジェクト固有設定（package/activity/tests/deviceRotation）は <Project>\e2e-config.json から読む。
# 使い方: .\scripts\run-e2e.ps1 [-Project unity-nis|unity-ngui-nis|unity-ngui-legacy] [-SkipInstall] [-PytestArgs "-k xxx"]
#
# -Editor: エディタ直結モード（ビルド・デバイス・adb 不要）。Unity CLI（v1.0.0-beta.3+）と
#   com.unity.pipeline（Unity 6 以降）でエディタを外部制御し、シーンオープン→Game view解像度設定→
#   Play開始→pytest（UAPP_E2E_EDITOR=1）→Play終了 まで人手ゼロで実行する。
#   adb を直接使うテストは明示エラーになるため -PytestArgs "-k ..." で除外する。
#   Unity CLI が無い/Unity 6 未満の場合は従来の手動手順（エディタで Play → UAPP_E2E_EDITOR=1 で pytest）へ。
param(
    [string]$Project = "unity-nis",   # このリポジトリ内のサンプル名（uapp_e2e開発用）
    [string]$ProjectPath,             # 任意の場所のUnityプロジェクト（実プロジェクト導入時はこちら）
    [string]$Apk,
    [string]$DeviceSerial,   # 複数デバイス同時運用時に対象を指定（例: emulator-5554）
    [int]$HostPort = 0,      # adb forward のホスト側ポート（未指定: local.json の bridgePort → 13333）
    [switch]$SkipInstall,
    [string]$JourneyDir,     # ジャーニー記録の出力先（未指定: Builds\journey。docs/07-viewer.md）
    [switch]$NoJourney,      # ジャーニー記録を無効化する
    [switch]$Editor,             # エディタ直結モード（Unity CLI で Play 制御。ヘッダコメント参照）
    # **Play へ入る前の再コンパイル確認を飛ばす**（issue #57）。既定は確認する ―
    # 飛ばすと、C# を直した直後に古いアセンブリで走って偽の緑になる
    [switch]$SkipRecompile,
    [string]$Scene,              # -Editor: 開くシーン（未指定: Build Settings の先頭シーン）
    [string]$EditorResolution,   # -Editor: Game view 解像度 "幅x高さ"（未指定: orientation から 1080x2340/2340x1080）
    # -Editor: エディタが pipeline コマンドに応答するまで待つ上限（秒）。コールドスタート直後は
    # アセットインポート/コンパイルで手が塞がっており、接続済み（unity status=ready）でも
    # 軽いコマンドがタイムアウトする。大規模プロジェクトの初回インポートは分単位になるので延ばせるようにする
    [int]$EditorReadyTimeoutSeconds = 600,
    # -Editor: `unity status`（最初の CLI 呼び出し）を打ち切るまでの秒数。CLI の認証セッションが
    # stale になると無言で 10 分以上ハングするため、必ず時間を区切って原因を示して止める
    [int]$UnityCliProbeSeconds = 60,
    # -Editor: Unity CLI の呼び出しに `--proxy-disable` を付ける（既定オフ）。
    # プロキシ配下では CLI が localhost 宛ての Pipeline 通信までプロキシへ流し、503 で
    # `unity status` が unreachable になる。NO_PROXY / UNITY_NOPROXY / config の bypass は
    # いずれも効かず、このフラグだけが効く（詳細は uapp-platform.ps1 の Get-UappUnityCliGlobalArgs）。
    # 環境変数 UAPP_E2E_UNITY_CLI_PROXY_DISABLE=1 でも同じ。**プロキシ経由が必要な認証・
    # ダウンロードも直結になる**ので、既定では付けない
    [switch]$UnityCliProxyDisable,
    # エディタを開くときの `unity pipeline install` にエージェントスキル（unity-pipeline）を入れさせない（既定オフ＝Unity CLI の既定どおり入れる）。
    # Unity CLI 1.1.0 以上のときだけ `--no-skill` を付ける。環境変数 UAPP_E2E_UNITY_CLI_NO_SKILL=1 でも同じ
    [switch]$UnityCliNoSkill,
    # 導入先の自作テストの実行数が 0 なら失敗にする（既定オフ。導入先フィードバック起点＝
    # 「自作 0 件は緑だが無意味なので失敗と同じ扱いにしたい」。検証ループの門として使う）。
    # 判定はテスト内訳表示と同じ（kit-manifest.json 由来・skip は実行数に数えない）。
    # **判定できない環境では明示エラー**（manifest の無い開発リポジトリ・XML が書けない等。
    # fail-open にすると門のつもりが素通しになる）。
    # 環境変数 UAPP_E2E_REQUIRE_PROJECT_TESTS=1 でも有効化できる（ラッパーから渡しやすくする）
    [switch]$RequireProjectTests,
    # 逆向きの宣言: この実行では導入先の自作テストを**期待しない**（注入運用など、
    # テストをハブ側に置いて対象へ導入しない構成。issue #35-A）。指定すると
    # 「自作テストが 1 件も実行されていません」の注意行を出さない（内訳表示は出す）。
    # 正常な運用で警告が出続けると、本来この警告が拾いたい取りこぼしに鈍感になるため。
    # -RequireProjectTests との同時指定は矛盾なので明示エラーにする
    [switch]$NoProjectTests,
    [string]$PytestArgs = ""
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "uapp-platform.ps1")   # OS 差分の吸収（Windows / macOS。mac は暫定・未検証）
. (Join-UappPath $PSScriptRoot "uapp-pipeline.ps1")   # com.unity.pipeline の層（返事はキットの形＝1.0 の形で読む。docs/design/pipeline-1.0.md）

# -RequireProjectTests は環境変数でも有効化できる（ラッパー・CI から渡しやすくする。
# スイッチ明示が常に優先＝環境変数で無効化はできない）
$requireProjectTests = [bool]$RequireProjectTests -or ($env:UAPP_E2E_REQUIRE_PROJECT_TESTS -eq "1")
# 環境変数で有効化された門と -NoProjectTests がぶつかる形もあるので、**解決後の値**で判定する
# （スイッチ同士だけを見ると、ラッパーが環境変数で門を立てている環境で矛盾を見逃す）
if ($NoProjectTests -and $requireProjectTests) {
    throw ("-NoProjectTests と -RequireProjectTests（または UAPP_E2E_REQUIRE_PROJECT_TESTS=1）は" +
           "同時に指定できません（自作テストを期待しない宣言と、無ければ失敗にする門は矛盾します）")
}

function Get-DeviceFreeBytes {
    <#
      .SYNOPSIS
      デバイスの /data の空き容量（バイト）。取得できなければ 0。
    #>
    param([string[]]$AdbTarget = @())
    try {
        # df の 1K ブロック表示から Available 列を取る（-h だと単位付きで解析が面倒）
        $r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($AdbTarget) + @("shell", "df", "/data")) -TimeoutSeconds 20
        if ($r.TimedOut -or $r.ExitCode -ne 0) { return 0 }
        $line = ($r.Lines | Select-Object -Last 1)
        $columns = ($line -split '\s+') | Where-Object { $_ }
        # Filesystem 1K-blocks Used Available Use% Mounted → 4 列目が Available
        if ($columns.Count -ge 4 -and $columns[3] -match '^\d+$') { return [long]$columns[3] * 1024 }
    } catch { }
    return 0
}

function Format-InstallFailure {
    <#
      .SYNOPSIS
      adb install の失敗を「何が起きて、どう直すか」に翻訳する。

      .NOTES
      生の Failure[...] だけだと、呼び出し元（verify-all 等）の要約では「テスト失敗」に見え、
      コードの回帰を疑って時間を溶かす（2026-07-29 に実際に踏んだ）。
    #>
    param([string]$Output, [int]$ExitCode, [string]$Apk, [string]$Package, [long]$FreeBytes = 0)

    $apkMb = [math]::Round((Get-Item -LiteralPath $Apk).Length / 1MB)
    $freeMb = if ($FreeBytes -gt 0) { [math]::Round($FreeBytes / 1MB) } else { $null }
    $hint = switch -Regex ($Output) {
        # 文言は Android の版で違う（INSTALL_FAILED_INSUFFICIENT_STORAGE のこともあれば、
        # "Requested internal only, but not enough space" の IOException のこともある。両方実測）
        "INSUFFICIENT_STORAGE|not enough space|No space left" {
            "デバイスの空き容量が足りません" + $(if ($freeMb) { "（空き ${freeMb} MB / APK ${apkMb} MB）" }) +
            "。不要なアプリを削除するか（adb uninstall <package>）、AVD のディスクサイズを拡張してください。" +
            "計装アプリを複数のプロジェクト分入れていると起きやすい"
            break
        }
        "UPDATE_INCOMPATIBLE|INCONSISTENT_CERTIFICATES" {
            "同じ package が別の署名で既に入っています（$Package）。" +
            "adb uninstall $Package してから再実行してください"
            break
        }
        "VERSION_DOWNGRADE" {
            "デバイス側の方が新しい版です（$Package）。adb uninstall $Package してから再実行してください"
            break
        }
        "INSTALL_FAILED_NO_MATCHING_ABIS" {
            "APK の ABI がデバイスと合いません（エミュレーターは x86_64、実機は arm64 が普通）。" +
            "ビルド設定のターゲットアーキテクチャを確認してください"
            break
        }
        default { "adb の出力をそのまま確認してください" }
    }
    return "adb install 失敗 (exit=$ExitCode): $hint`n--- adb の出力 ---`n$Output"
}

function Format-CliArg {
    <#
      .SYNOPSIS
      ネイティブプロセスへ渡す引数 1 個を引用する（末尾の `\` を正しく退避する）。

      .NOTES
      **閉じ引用符の直前の `\` は、引用符そのものをエスケープする**（Windows の引数解釈規則）。
      `"C:\"` は 1 引数として閉じず、後続の引数まで飲み込む（実測: `--project-path "C:\"
      --format json --no-banner` が 1 引数になる）。末尾の `\` だけを倍にすればリテラルの
      `\` 1 個として渡り、**値そのものは変わらない**。

      $projectDir は末尾の `\` を落として正規化してあるが、**ドライブ直下（`C:\`）だけは
      落とせない** — `C:` はドライブ相対（そのドライブのカレントディレクトリ）を指す別物になる。
      `C:\.` のような等価表現でも代用できない: **Unity CLI はプロジェクトパスを正規化せず
      文字列で突き合わせる**ので、実行中のエディタに一致しなくなる
      （実測: `unity status --project-path <プロジェクト>\.` が STATUS_NO_INSTANCES を返す）。
      値を保ったまま安全に渡せるのはこの引用だけなので、パスの引用は必ずここを通す。
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    # `"` の直前の `\` は連続ぶんだけ倍にしてから `\"` で退避し、末尾の `\` も倍にする
    $escaped = [regex]::Replace($Value, '(\\*)"', { param($m) ($m.Groups[1].Value * 2) + '\"' })
    $escaped = [regex]::Replace($escaped, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
    return '"' + $escaped + '"'
}

function Test-UnityProjectLocked {
    <#
      .SYNOPSIS
      エディタがこのプロジェクトを掴んでいるか（真偽値）。**判定できないときは `$true`**（安全側）。

      .NOTES
      **実装は `Get-UappUnityProjectLockState`（uapp-platform.ps1）に 1 つだけ置く**（issue #51）。
      以前はこのファイルと `run-unity-tests.ps1` に**同じロジックが複製**されていた
      （説明文だけが分岐していて、ロジックは同一だった＝機械で確認済み）。
      **`$true` には「占有」と「判定不能」が混ざる**ので、
      **文面を書き分けたい呼び出し側は `Get-UappUnityProjectLockState` を直接使うこと**。
    #>
    param([Parameter(Mandatory)][string]$ProjectDir)
    return ((Get-UappUnityProjectLockState -ProjectDir $ProjectDir).State -ne "unlocked")
}
$root = (Resolve-Path -LiteralPath (Join-UappPath $PSScriptRoot "..")).Path

# Python の実体を先に決める（pytest / ジャーニー生成 / スクショで使う）。
# **mac は `python` が無く `python3` だけ、という構成が普通**なので裸で呼ばない
$script:pythonExe = Get-UappPython
if (-not $script:pythonExe) {
    throw "python が見つかりません（python / python3 のどちらも PATH にありません）"
}

# 対象プロジェクト解決: -ProjectPath 優先 → キット親がUnityプロジェクトならそれ → $root\$Project
if ($ProjectPath) {
    $projectDir = (Resolve-Path -LiteralPath $ProjectPath).Path
}
elseif ((Test-Path -LiteralPath (Join-UappPath $root "..\Assets")) -and (Test-Path -LiteralPath (Join-UappPath $root "..\ProjectSettings"))) {
    $projectDir = (Resolve-Path -LiteralPath (Join-UappPath $root "..")).Path
}
else {
    $projectDir = Join-UappPath $root $Project
    $isRepoSample = $true   # 開発リポジトリのサンプル（Builds を全サンプルで共有する）
}
# **末尾の `\` を落とす**。タブ補完は `unity-nis\` の形を作り、`Resolve-Path` はそれを保つ。
# 付いたまま `"$projectDir"` と引用すると閉じ引用符が `\"` と解釈され、**後続の引数まで
# パスに飲み込まれる**（Windows の引数解釈規則。`Start-Process -ArgumentList` 経由の
# `unity status` / `unity open` が引数エラーで即失敗する）。
# **ドライブ直下（`C:\`）だけは落とせない** — `C:` はドライブ相対を指す別物になるため。
# この 1 ケースは引用側（Format-CliArg）で吸収するので、パスの引用は必ずそこを通すこと
$projectDir = Get-UappNormalizedDir $projectDir
$projectName = Split-Path $projectDir -Leaf

# ジャーニー記録（docs/07-viewer.md）の出力先を固定する:
#   導入先（キット配置）= <uapp_e2e>\Builds\journey ／ 開発リポジトリ = Builds\journey\<サンプル名>
# 記録は追記マージなので毎回同じ場所に蓄積され、viewer/report の場所が常にここに確定する。
# PytestArgs で --journey を明示した場合はそちらが優先される（pytest オプション > 環境変数）
if (-not $NoJourney) {
    if (-not $JourneyDir) {
        $JourneyDir = if ($isRepoSample) { Join-UappPath $root "Builds\journey\$Project" }
                      else { Join-UappPath $root "Builds\journey" }
    }
    # pytest は driver\ から実行するため、相対指定でも壊れないよう絶対パス化しておく
    if (-not [System.IO.Path]::IsPathRooted($JourneyDir)) {
        $JourneyDir = Join-UappPath (Get-Location).Path $JourneyDir
    }
    $JourneyDir = [System.IO.Path]::GetFullPath($JourneyDir)
} else {
    $JourneyDir = $null
}

# --- エージェント開発ダッシュボード連携（任意・別リポジトリ） ---
# **導入されていない環境では申告を変えない**: ダッシュボードのイベントは書かない。
# JUnit XML は従来ダッシュボード連携時だけ出力していたが、テスト内訳の表示
# （導入先の自作 / キット同梱。issue #30）にも使うため常に出力する
$emitHelper = Join-UappPath $PSScriptRoot "emit-status.ps1"
$dashEnabled = $false
# 連携の準備で失敗しても E2E 本体を巻き込まない（ErrorActionPreference="Stop" 下で throw させない）
try {
    if (Test-Path -LiteralPath $emitHelper -PathType Leaf) {
        . $emitHelper
        $dashEnabled = [bool](Get-DashStatusDir -StartPath $root)
    }
} catch {
    $dashEnabled = $false
}
$junitPath = $null

function Enable-JunitOutput {
    <# pytest に渡す --junitxml を組み立てる（件数の記録と内訳表示に使う）。
       出力先は**ターゲットごとに分ける**（同一プロジェクトの並行実行が互いの XML を壊さないため）。
       準備に失敗したら諦めて空配列を返す（テスト実行を止めない。ダッシュボード連携は
       件数なしの exitCode 記録に落ちる＝Send-E2eEvidence の既存フォールバック）。 #>
    param([Parameter(Mandatory)][string]$Tag)

    try {
        $safeTag = ($Tag -replace '[^A-Za-z0-9._-]', '_')
        $script:junitPath = Join-UappPath $root "Builds\e2e-results-$projectName-$safeTag.xml"
        New-Item -ItemType Directory -Force (Split-Path $script:junitPath -Parent) | Out-Null
        Remove-Item -LiteralPath $script:junitPath -ErrorAction SilentlyContinue   # 前回結果を誤読しない
        return @("--junitxml=$script:junitPath")
    } catch {
        $script:junitPath = $null
        return @()
    }
}

function Show-TestBreakdown {
    <# 「N passed」の内訳を「導入先の自作 / キット同梱」で表示する（issue #30・
       導入先フィードバック §27: 同梱テストが増え、合計だけでは導入先のゲームについて
       何も言わない数字になっていた。v0.1.9 時点で自作の割合 18%）。
       **数え方は変えず見せ方だけ**を分ける。同梱の判定は kit-manifest.json
       （installer が書く所有記録）の driver\tests\ 配下エントリを正とする
       ＝配布テスト一覧の新たなハードコードを作らない（installer と自動で追随）。
       manifest が無い開発リポジトリ・XML が無い実行では何も出さない（内訳は補助表示。
       失敗しても本流の結果に影響させない）。
       **戻り値**: 判定できたら内訳（OwnRun / KitRun / OwnSkipped / KitSkipped）、
       判定できなければ $null（-RequireProjectTests の門はこの区別を fail-closed に使う）。 #>
    if (-not $script:junitPath -or -not (Test-Path -LiteralPath $script:junitPath)) { return $null }
    $manifestPath = Join-UappPath $root "kit-manifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath)) { return $null }
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        # 例: "driver\tests\test_client_unit.py" → "test_client_unit"（区切りは両 OS を許容）
        $kitModules = @($manifest.PSObject.Properties.Name |
            ForEach-Object { $_ -replace '\\', '/' } |
            Where-Object { $_ -match '(^|/)driver/tests/[^/]+\.py$' } |
            ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) })
        if (-not $kitModules.Count) { return $null }
        $own = 0; $kit = 0; $ownFailed = 0; $kitFailed = 0; $ownSkipped = 0; $kitSkipped = 0
        $xml = [xml](Get-Content -LiteralPath $script:junitPath -Raw)
        foreach ($case in $xml.SelectNodes("//testcase")) {
            # classname は "tests.test_client_unit" のようなドット区切りモジュールパス
            # （pytest 既定の xunit2。クラス入りなら末尾にクラス名が足される）
            $isKit = $false
            foreach ($part in (("" + $case.classname) -split '\.')) {
                if ($kitModules -contains $part) { $isKit = $true; break }
            }
            $failed = [bool]($case.SelectSingleNode("failure") -or $case.SelectSingleNode("error"))
            # **skip は「実行した」に数えない**（レビュー指摘: 自作が全件 skip でも
            # 「自作 N 件」と出て注意行も出ず、「同梱だけで緑」がすり抜ける）
            $skipped = (-not $failed) -and [bool]$case.SelectSingleNode("skipped")
            if ($isKit) {
                if ($skipped) { $kitSkipped++ } else { $kit++; if ($failed) { $kitFailed++ } }
            } else {
                if ($skipped) { $ownSkipped++ } else { $own++; if ($failed) { $ownFailed++ } }
            }
        }
        if (($own + $kit + $ownSkipped + $kitSkipped) -eq 0) {
            # XML と manifest はあるのに testcase が 0 件＝「実行 0 と判定できた」なので
            # 表示は出さないが、門には数えられた事実を返す（判定不能とは区別する）
            return [pscustomobject]@{ OwnRun = 0; KitRun = 0; OwnSkipped = 0; KitSkipped = 0 }
        }
        $line = "[$projectName] テスト内訳: 導入先の自作 $own 件 / キット同梱 $kit 件"
        if (($ownFailed + $kitFailed) -gt 0) {
            $line += "（失敗: 自作 $ownFailed / 同梱 $kitFailed）"
        }
        if (($ownSkipped + $kitSkipped) -gt 0) {
            $line += "（skip: 自作 $ownSkipped / 同梱 $kitSkipped）"
        }
        Write-Host $line
        if ($own -eq 0 -and -not $script:NoProjectTests) {
            # 数字の水増しで最も危険な形（フィードバック §27 の核心）: 同梱だけで
            # 緑に見えるが、導入先のゲームは 1 件も検証されていない（全件 skip も同じ）。
            # **-NoProjectTests を宣言した実行では出さない**（注入運用では対象へテストを
            # 置かないのが正常で、出し続けると本当の取りこぼしに鈍感になる ― issue #35-A）
            Write-Host ("[$projectName] 注意: 導入先の自作テストが 1 件も実行されていません" +
                        "（この緑はキットの自己検証だけで、ゲームの導線は検証していません）")
        }
        return [pscustomobject]@{ OwnRun = $own; KitRun = $kit
                                  OwnSkipped = $ownSkipped; KitSkipped = $kitSkipped }
    } catch {
        # 内訳は補助表示。読めない XML・壊れた manifest で本流を止めない
        return $null
    }
}

function Get-ProjectTestsGateFailure {
    <# -RequireProjectTests の門（issue #31・導入先フィードバック §28: 「自作 0 件は
       緑だが無意味なので失敗と同じ扱いにしたい」）。失敗理由の文字列を返す（通過なら $null）。
       **判定できない環境では fail-closed**（門のつもりが素通しになるのを防ぐ）。 #>
    param($Breakdown)
    if (-not $script:requireProjectTests) { return $null }
    if ($null -eq $Breakdown) {
        return ("-RequireProjectTests が指定されていますが、自作テストの実行数を判定できません" +
                "（kit-manifest.json と JUnit XML の両方が要ります。導入先レイアウトで使ってください）")
    }
    if ($Breakdown.OwnRun -eq 0) {
        return ("導入先の自作テストが 1 件も実行されていないため失敗にします（-RequireProjectTests）。" +
                "テスト指定（tests / -PytestArgs の -k・--ignore・--deselect）を確認してください")
    }
    return $null
}

function Send-E2eEvidence {
    param([int]$ExitCode, [string]$Mode, [string]$FailureDir)

    if (-not $script:dashEnabled) { return }
    $junitPath = $script:junitPath

    $data = @{ suite = "e2e"; project = $projectName; mode = $Mode; exitCode = $ExitCode }
    if ($junitPath -and (Test-Path -LiteralPath $junitPath)) {
        try {
            $suite = ([xml](Get-Content -LiteralPath $junitPath -Raw)).SelectSingleNode("//testsuite")
            if ($suite) {
                $failed = [int]$suite.failures + [int]$suite.errors
                $data.failed = $failed
                $data.skipped = [int]$suite.skipped
                $data.passed = [int]$suite.tests - $failed - [int]$suite.skipped
                $data.durationSec = [math]::Round([double]$suite.time, 1)
            }
        } catch {
            # 件数が取れなくても exitCode だけで記録する
        }
    }
    if ($JourneyDir -and (Test-Path -LiteralPath (Join-UappPath $JourneyDir "report.html"))) {
        $data.journeyReport = Join-UappPath $JourneyDir "report.html"
    }
    if ($FailureDir -and (Test-Path -LiteralPath $FailureDir)) { $data.failureDir = $FailureDir }
    Send-DashEvent -Kind "evidence.e2e" -StartPath $root -Data $data
}

# 設定解決。
#
# **`-ProjectPath` が明示されたときは、対象の配下だけを見る**（issue #39）。
# 注入モードは「キットは 1 か所（ハブ）に置き、対象へ一時的に貸し出す」運用なので、
# 以前は `$root\e2e-config.json`（＝ハブ）を第 1 候補にしており、**ハブがフル導入済みだと
# 必ずヒットして、台帳が対象へ割り当てた `editorBridgePort` が無視されていた**
# （導入先が報告・こちらでも A/B で再現）。
#
# **直るのはこのスクリプトが読む値だけ**（`editorBridgePort` / `devicePort` / `package` /
# `activity` / `tests`）。`uiType` は **run-e2e が読んでいない** ― 使うのは
# `driver/e2e_driver/journey.py` で、**探索の起点がジャーニーの出力先（キット側）**なので、
# 注入モードでは**いまもハブの e2e-config.json を読む**（レビューで判明・別 issue）。
# `package` / `activity` を使うのはデバイス経路だけで、注入モードが書く config では空。
#
# **`tests` は対象の設定から読むが、pytest はハブの `driver\` から起動する**（非対称）。
# 注入モードは `tests = "tests"` を書くので一致するが、**フル導入済みの対象を
# `-ProjectPath` で回すと、対象が独自に設定した `tests`（例 `tests/mytests`）が
# ハブ側で解決される**。テスト内訳と `-RequireProjectTests` の門もハブ基準のまま
# （こちらは従来どおりで整合）。レビューで指摘された既知の非対称。
#
# **キット側（`$root`）へフォールバックしない**のが要点。一度フォールバックを残したが、
# 「対象に設定が無い」ときに**黙ってハブの設定で走る**という同じ事故が残っていた
# （レビューが実測。`-ProjectPath` 指定時に `$root` 候補が正解になるケースは、
# 導入先レイアウト・開発リポのサンプル・両方にある場合のいずれでも現れない）。
# **エディタ経路では偽の緑にならない** ― `UAPP_E2E_PROJECT_PATH` を渡しており、
# ドライバが ping の `project` と照合して `WrongBridgeTargetError` で止める（導入先が実測）。
# **ただしこの保護は `UAPP_E2E_EDITOR=1` を宣言した接続にしか効かない**（CLAUDE.md の約束）。
# **デバイス経路には接続先ガードが無い**ので、そこで取り違えると
# 「`-ProjectPath` に clone と書いたのにハブのアプリを検証する」＝本物の偽の緑になる。
# つまりデバイス経路では、**この解決順が唯一の防壁**。
#
# `-ProjectPath` を付けない通常実行（自プロジェクト・開発リポのサンプル）の順序は変えない。
if ($ProjectPath) {
    # 導入配置（<clone>\uapp_e2e\e2e-config.json）→ 注入配置・サンプル配置（<clone>\e2e-config.json）
    $configCandidates = @((Join-UappPath $projectDir "uapp_e2e\e2e-config.json"),
                          (Join-UappPath $projectDir "e2e-config.json"))
} else {
    $configCandidates = @((Join-UappPath $root "e2e-config.json"),
                          (Join-UappPath $projectDir "e2e-config.json"))
}
$configPath = $configCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $configPath) {
    throw ("e2e-config.json が見つかりません。探した場所: " + ($configCandidates -join " / ") +
           $(if ($ProjectPath) {
               "。**-ProjectPath を指定した実行では、対象の配下だけを見る**" +
               "（キット側の設定へは落とさない ― 落とすと対象ではなくキット側のアプリ／ポートで走る）"
             } else { "" }))
}
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
# **どの設定を読んだかを 1 行出す**（issue #39）。注入モードでは「対象を指定したのに
# ハブの設定で走る」ことが起こりえた ― **表示があれば読み違いの余地が無い**
# （導入先の自作ラッパーは出していた）。接続先ポートは下で決まるのでそこでも出す
Write-Host "[$projectName] 対象: $projectDir"
Write-Host "[$projectName] 設定: $configPath"
if ($Editor) {
    # **接続先を先に出す**（issue #39）。注入モードで「対象を指定したのにハブのポートへ繋ぐ」が
    # 起きたとき、**接続失敗のメッセージだけでは真因（設定解決順）に辿り着けなかった**。
    # **途中で落ちても見えるよう、設定を読んだ直後に出す** ― 実際に一度、エディタ準備の
    # あとに置いて「落ちると出ない」状態を作った。
    #
    # **「既定 13333」と断定しない**。設定に `editorBridgePort` が無いとき、こちらは
    # 環境変数を立てないので、**ドライバが pytest の CWD（キット側の driver\）から
    # 祖先を遡って e2e-config.json を探す** ― フル導入済みのハブでは**ハブの値**が使われる
    # （レビューが実測。表示だけ 13333 と出して実際は違う、という一番避けたい形だった）。
    # `-ProjectPath` 指定時は下で明示的に立てるので、そちらは決定値を出せる
    $portShown = if ($env:UAPP_E2E_BRIDGE_PORT) {
                     "$($env:UAPP_E2E_BRIDGE_PORT)（環境変数 UAPP_E2E_BRIDGE_PORT。設定より優先）"
                 } elseif ($config.editorBridgePort) {
                     "$($config.editorBridgePort)（上の設定の editorBridgePort）"
                 } elseif ($ProjectPath) {
                     "13333（上の設定に editorBridgePort が無いため既定。-ProjectPath 指定なので明示的に固定する）"
                 } else {
                     "未指定（設定にも環境変数にも無し → ドライバが driver\ から上位探索し、" +
                     "見つからなければ 13333）"
                 }
    Write-Host "[$projectName] エディタ接続先ポート: $portShown"
}
$package = $config.package
$activity = $config.activity
# デバイス内で待ち受けるポート（e2e-config.json の devicePort、未指定は 13333）。
# 同一デバイスに計装アプリが複数ある場合はアプリごとに別ポートを割り当てる
$devicePort = if ($config.devicePort) { [int]$config.devicePort } else { 13333 }

# --- エディタ直結モード（-Editor。ここで完結して adb フローには進まない） ---
if ($Editor) {
    # Unity CLI の解決: PATH → 既定インストール先（OS 差は uapp-platform.ps1）。
    # 無ければ手動手順を案内して失敗
    $unityCli = Get-UappUnityCli
    if (-not $unityCli) {
        throw ("-Editor には Unity CLI が必要です（https://docs.unity.com/en-us/unity-cli）。" +
               "CLI を使わない場合の手動手順: エディタで対象シーンを開いて Play →" +
               " `$env:UAPP_E2E_EDITOR='1' で pytest を実行")
    }
    # **CLI のグローバル引数は 1 か所で決めて全呼び出しへ渡す**（一部の呼び出しにだけ付くと、
    # 「status は通るのに pipeline install で落ちる」ような分かりにくい欠け方になる）。
    # check-portability.ps1 が「$unityCli を @cliGlobalArgs 無しで呼んでいないか」を検査する
    $cliProxyDisable = Resolve-UappUnityCliProxyDisable -Switch:$UnityCliProxyDisable
    $cliGlobalArgs = Get-UappUnityCliGlobalArgs -ProxyDisable:$cliProxyDisable
    # 子プロセスへの伝達は pytest 直前で行う（**確実に後始末できる位置でだけ環境変数を触る**。
    # ここで立てると、pytest 到達前の例外で呼び出し元のシェルに残る）
    if ($cliGlobalArgs.Count -gt 0) {
        Write-Host "[$projectName] Unity CLI へ渡すグローバル引数: $($cliGlobalArgs -join ' ')"
    }

    # com.unity.pipeline は Unity 6 以降のみ
    $projVer = (Get-Content -LiteralPath (Join-UappPath $projectDir "ProjectSettings\ProjectVersion.txt") -TotalCount 1) -replace "m_EditorVersion:\s*", ""
    if ([int]($projVer -split "\.")[0] -lt 6000) {
        throw ("-Editor は Unity 6 以降のみ対応（com.unity.pipeline の要件。このプロジェクト: $projVer）。" +
               "手動手順: エディタで Play → `$env:UAPP_E2E_EDITOR='1' で pytest")
    }

    function Save-CliRawEvidence {
        <#
          .SYNOPSIS
          JSON にできなかった CLI 応答を生のまま証跡へ残す（issue #32）。

          .NOTES
          症状は ConvertFrom-Json の無関係なエラーに化けるため（文字化けで閉じ引用符が
          食われる・版差でヘルプが混ざる等）、生の応答が無いと原因に辿れない。
          **保存は補助であり本流を壊さない** — 書き込み失敗（権限・ロック・容量）は
          警告に留め、元の失敗メッセージ・戻り値をそのまま生かす（$ErrorActionPreference=Stop
          の下で裸に書くと、保存側の例外が本来の CLI エラーを置き換える）。
        #>
        param([string]$Label, [string]$Raw, [string]$Reason)
        if (-not "$Raw".Trim()) { return }
        try {
            $rawDir = Join-UappPath $root "Builds\failure"
            New-Item -ItemType Directory -Force $rawDir | Out-Null
            $rawFile = Join-UappPath $rawDir "unity-cli-raw.txt"
            $head = if ($Reason) { "=== unity $Label ($(Get-Date -Format o)) [$Reason] ===" }
                    else         { "=== unity $Label ($(Get-Date -Format o)) ===" }
            $body = "$head`r`n$Raw"
            # **この実行の最初の 1 回だけ切り詰め、以後は追記**（issue #38）。
            # 1 回の走行で**別々の呼び出し**（版差プローブ / 本コマンド / finally の editor_stop）が
            # それぞれ記録しうるので、毎回上書きだと最後の 1 件しか残らない。
            # 逆に追記だけにすると**前回の走行と混ざる**ので、先頭で 1 回消す。
            # （再試行の途中経過ではない ― transient は記録せず、記録するものは再試行しない）
            if ($script:rawEvidenceStarted) { Add-Content -LiteralPath $rawFile -Value $body -Encoding utf8 }
            else { Set-Content -LiteralPath $rawFile -Value $body -Encoding utf8; $script:rawEvidenceStarted = $true }
            $why = if ($Reason) { "CLI エラーを分類できなかったため" } else { "CLI 応答を JSON にできなかったため" }
            Write-Host "[$projectName] $why、生の応答を保存: $rawFile"
        } catch {
            Write-Warning "CLI 生応答の保存に失敗（本来の失敗はこの後に出る）: $_"
        }
    }

    function Invoke-UnityCliStatus {
        <#
          .SYNOPSIS
          `unity status` を時間制限つきで叩き、@{ TimedOut; Json; Raw } を返す。

          .NOTES
          Unity CLI は認証セッションが stale になると**無言で 10 分以上ハングする**（導入先で実測）。
          `& $unityCli` で直に呼ぶと打ち切れず、利用者からは「何も起きない」ようにしか見えないので、
          **エディタの状態を見る呼び出しだけは必ず時間を区切る**（ここが一番最初の CLI 呼び出し）。
          パスは明示的に引用する（`-ArgumentList` の配列は空白結合されるため、空白入りのパスが割れる）。
        #>
        param([int]$TimeoutSeconds = 60, [string]$WaitMessage)
        $outFile = [System.IO.Path]::GetTempFileName()
        $errFile = [System.IO.Path]::GetTempFileName()
        try {
            $process = Start-Process -FilePath $unityCli -PassThru -NoNewWindow `
                -ArgumentList (@($cliGlobalArgs) + @("status", "--project-path", (Format-CliArg $projectDir), "--format", "json", "--no-banner")) `
                -RedirectStandardOutput $outFile -RedirectStandardError $errFile
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $announced = $false
            while (-not $process.HasExited -and $sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
                if ($WaitMessage -and $sw.Elapsed.TotalSeconds -ge 5 -and -not $announced) {
                    Write-Host $WaitMessage
                    $announced = $true
                }
                Start-Sleep -Milliseconds 500
            }
            if (-not $process.HasExited) {
                try { $process.Kill() } catch {}
                $process.WaitForExit(10000) | Out-Null
                return @{ TimedOut = $true; Json = $null; Raw = "" }
            }
            $stdout = "$(Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue)"
            $raw = $stdout + "$(Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)"
            # **JSON は標準出力だけから読む**（標準エラーの行で壊れる。docs/design/cli-stderr-json.md）。$raw は証跡用
            $json = ConvertFrom-UappCliJson -Stdout $stdout
            if (-not $json) { Save-CliRawEvidence -Label "status" -Raw $raw }
            return @{ TimedOut = $false; Json = $json; Raw = $raw }
        } finally {
            Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
        }
    }

    function Test-CliConnected {
        # `unity status` が「このプロジェクトを開いたエディタが居る」と言っているか
        param($Status)
        [bool]($Status -and $Status.Json -and $Status.Json.success -and $Status.Json.data.count -ge 1)
    }

    # 送るコマンド名の形式（grouped / legacy）。最初の送信の直前に 1 回だけ決める（docs/design/pipeline-0.9.md）
    function Get-PipelineStyle { Get-UappPipelineStyleOnce -ProjectDir $projectDir -Label $projectName }
    # eval_file の送り方は版で変わる（0.10 以降は script eval --file・0.9 は script eval_file。docs/design/pipeline-1.0.md）
    # 分からない結果は覚えない（エディタの起動・pipeline install のあとで読み直す）＝層の Get-UappPipelineVersionForSend
    function Get-PipelineVersionOnce { Get-UappPipelineVersionForSend -ProjectDir $projectDir }

    function Invoke-UnityCli {
        <#
          .SYNOPSIS
          pipeline コマンドを叩く。**タイムアウトは待って再試行する**（`-AllowFail` を除く）。

          .NOTES
          タイムアウトは「失敗」ではなく「エディタがまだ手空きでない」。コールドスタート直後は
          アセットインポートとコンパイルで塞がっており、**軽い eval は通るのに editor_status
          （EditorApplication の状態を集める）はまだ返らない**状態が実在する（導入先で実測）。
          そのため疎通プローブ 1 か所だけを再試行しても、その直後の呼び出しが同じ理由で落ちた。
          再試行はコマンド共通の関心事なので、**呼び出し側ではなくここに置く**
          （open_scene / editor_play / list_open_scenes も同じ危険を持つ）。

          `--timeout` を伸ばす対処は採らない。伸ばすと「本当に固まっている」と区別できなくなる。
          **タイムアウト以外の失敗は再試行せず即座に上げる**（版差・実エラーの切り分けを保つ）。
          `-AllowFail` の呼び出しは再試行しない — 失敗を織り込んで呼び手が分岐するためのもので、
          待つかどうかも呼び手が決める。

          **再試行してよいのは「二度実行しても害が無い」コマンドだけ**。
          クライアント側のタイムアウトは「実行されなかった」ことを保証しない（サーバーは
          メインスレッド待ちのまま残り、手が空いた時点で実行する）ため、再試行は重複実行に
          なりうる。下の一覧は com.unity.pipeline の実装で確認したもの
          （editor_play / editor_stop は現在の状態を見て何もしない・status 系は読み取りのみ・
          このスクリプトが渡す eval / eval_file は「有効シーンを読む」「Game view 解像度を
          設定する」だけ）。**一覧に無いコマンドは待たずに落とす**。
          たとえば editor_pause はトグルなので二度実行すると状態が反転する。
          **open_scene もあえて外す**: 1 回目が実行されたあとに（sceneOpened のコールバック等で）
          シーンが dirty になっていると、2 回目の OpenSceneMode.Single が
          その未保存変更を捨てる — 事前の dirty 検査は再試行の前には効かない。
          なお editor_status が同じ待機を通るので、そこを抜けた時点でエディタは手空きであり、
          外したことで v0.1.5 以前より悪くなる経路は無い。
        #>
        param([string[]]$CliArgs, [switch]$AllowFail)
        $retrySafe = @("pipeline", "editor_status", "list_open_scenes", "editor_play", "editor_stop",
                       "eval", "eval_file", "screenshot")
        # cmd 系は常に対象プロジェクトへスコープする（複数エディタ起動時に別プロジェクトを操作・停止しない）。
        # **コマンド名は pipeline の版で形が変わる**（0.9 から「グループ 名前」。docs/design/pipeline-0.9.md）。
        # 呼び手は 0.8 の名前で書き、ここで変換する。$retrySafe の照合は変換前の 0.8 の名前で行う
        $isCmd = ($CliArgs[0] -eq "cmd")
        $cmdRest = @()
        # 版は 1 回の呼び出しで 1 回だけ取る（送り方と読み方で食い違わないように。mac のレビュー 低 2）
        $callVer = if ($isCmd) { Get-PipelineVersionOnce } else { $null }
        if ($isCmd) {
            $cmdName = $CliArgs[1]
            if ($CliArgs.Count -gt 2) { $cmdRest = @($CliArgs[2..($CliArgs.Count - 1)]) }
            $CliArgs = @("cmd", "--project-path", $projectDir) +
                       @(Get-UappPipelineCommandArgs -Name $cmdName -Style (Get-PipelineStyle) -Version $callVer) + $cmdRest
        } else {
            $cmdName = $CliArgs[0]
        }
        $resent = $false
        $label = ($CliArgs | Where-Object { $_ -notmatch "^-" -and $_ -ne $projectDir }) -join " "
        $wait = [System.Diagnostics.Stopwatch]::StartNew()
        $notified = $false
        $nextLivenessCheck = 0    # 生存確認の次回時刻（秒）。初回の待機で 1 回、以後 15 秒ごと
        while ($true) {
            # **CLI の出力（UTF-8）をコンソール符号化で復号しない**（run-unity-tests.ps1 の
            # Invoke-Pipeline と同じ理由: cp932 だとマルチバイトの後続バイトが `"` を飲み込み
            # JSON が壊れる。dump の日本語 UI 名・日本語テスト名で発症する）
            $prevEnc = [Console]::OutputEncoding
            try {
                [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
                $split = & $unityCli @cliGlobalArgs @CliArgs --format json --no-banner 2>&1 | Split-UappNativeOutput
                $exitCode = $LASTEXITCODE   # 直後に控える（下の finally は外部コマンドを呼ばないが、読む位置を固定する）
            } finally { [Console]::OutputEncoding = $prevEnc }
            # **JSON は標準出力だけから読む**（上と同じ理由）。$raw は証跡・メッセージ用に両方を残す
            $raw = $split.Stdout + "`n" + $split.Stderr
            # **cmd の応答は、pipeline 0.10 の包みの無い形も包みありの形に揃える**（issue #88。docs/design/pipeline-0.10.md）。
            # cmd でない呼び出し（pipeline install 等）は包みが外れていないので従来どおり
            # **cmd の返事は層がキットの形（1.0 の形）に直す**。中身は .Value で読む（docs/design/pipeline-1.0.md）
            $parsed = if ($isCmd) { ConvertTo-UappPipelineCompat (ConvertFrom-UappPipelineResponse -Op (ConvertTo-UappPipelineOp $cmdName) -Version $callVer -Stdout $split.Stdout -Stderr $split.Stderr -ExitCode $exitCode) }
                      else { ConvertFrom-UappCliJson -Stdout $split.Stdout }
            if ($parsed -and $parsed.success) {
                if ($notified) {
                    Write-Host "[$projectName] $label が応答（待機 $([int]$wait.Elapsed.TotalSeconds) 秒）"
                }
                return $parsed
            }
            # **0.9 のエディタに古い名前を送ったときは、新しい名前で 1 回だけ送り直す**
            # （Command Not Found はコマンドが実行されていない応答なので二重実行にならない。
            # 証跡の保存と break の判定より前・-AllowFail に関係なく。以後このスクリプトでは grouped に固定）
            if ($isCmd -and -not $resent -and (Test-UappPipelineRenamedResponse -Parsed $parsed)) {
                $resent = $true
                Set-UappPipelineStyleGrouped -ProjectDir $projectDir -Label $projectName -CommandName $cmdName
                $CliArgs = @("cmd", "--project-path", $projectDir) +
                           @(Get-UappPipelineCommandArgs -Name $cmdName -Style "grouped" -Version $(if ($callVer) { $callVer } else { "0.9.0" })) + $cmdRest   # 改名の返事は 0.9 / 0.10 からしか来ない＝eval_file は script eval_file（mac のレビュー 中 1）
                $label = ($CliArgs | Where-Object { $_ -notmatch "^-" -and $_ -ne $projectDir }) -join " "
                continue
            }
            $detail = if ($parsed.errors) { ($parsed.errors | ForEach-Object { $_.message }) -join " / " } else { $raw }
            # **判定は Get-UappUnityCliErrorClass に集約する**（issue #38。版差プローブ側と
            # 同じ関数を使う ― 以前は 2 箇所に別々の文字列一致があり、片方だけ直る形だった）。
            # 生出力ではなく構造化されたエラーだけを見るのは従来どおり
            $errClass = Get-UappUnityCliErrorClass -Parsed $parsed
            # **transient 以外は原文を残してから落とす**。この型は JSON として正しく解釈できるので、
            # 「JSON にできなかった応答を残す」経路（下の $parsed が null のとき）では捕まらない
            # ― 導入先が issue #38 を報告できたのは失敗メッセージが読めたからで、証跡としては
            # 残っていなかった。**$parsed が null のときは下の経路が同じ応答を残す**ので二重に書かない
            # **`-AllowFail` の呼び出しでは書かない**。失敗を織り込んでいる呼び出し
            # （finally の editor_stop 等）で書くと、**テストが全件緑の走行でも証跡ファイルが
            # 生成されて「生の応答を保存」と表示される**（誤解を招く）。
            # 失敗を throw へ変える呼び出し側（版差プローブ）は、自分で記録する
            if ($parsed -and -not $AllowFail -and $errClass.Class -ne "transient") {
                Save-CliRawEvidence -Label ($CliArgs -join ' ') -Raw $raw -Reason $errClass.Reason
            }
            if ($AllowFail -or $errClass.Class -ne "transient" -or $retrySafe -notcontains $cmdName) { break }
            if ($wait.Elapsed.TotalSeconds -ge $EditorReadyTimeoutSeconds) {
                throw ("エディタが $([int]$wait.Elapsed.TotalSeconds) 秒たっても '$label' に応答しません" +
                       "（$($errClass.Reason)）: $detail。" +
                       "エディタ側でインポート/コンパイルが終わらない、または Console でエラーが出ていないか確認する" +
                       "（待ち時間は -EditorReadyTimeoutSeconds で延ばせる）")
            }
            # **待つ前に、待つ相手が生きているかを確かめる**（レビュー指摘）。
            # 接続層の transient（接続拒否・送信中の切断）は**一過性の瞬断とエディタの死亡を
            # 区別しない**ので、生存を見ないと**死んだエディタを既定 600 秒×コマンド数ぶん待つ**
            # ことになる（修正前は数秒で落ちていた＝退行）。
            # **プロセスの有無で見る**のが要点 ― ドメインリロード中でもプロセスは生きているので、
            # 「リロード（待つべき）」と「死亡（待っても無駄）」を分けられる。
            # `unity status` はリロード中に応答しなくなるので生存判定には使わない。
            # `Test-UnityProjectLocked` は**判定できないときに「掴んでいる」へ倒す**ので、
            # ここでは「待ち続ける」側＝安全側に倒れる（誤って早期に落とさない）。
            #
            # **毎周は呼ばない**（3 秒間隔・既定 600 秒 ＝ 最大約 200 回になる）。Windows では
            # 1 回ごとに Win32_Process の全列挙が走るうえ、**同関数は警告を出す経路を持つ**ので
            # 同じ警告が何十回も流れる。15 秒に 1 回で、死亡の検出は十分に速い。
            # 警告自体は**起動時に一度出ている**ので、ここでは抑止する
            # （待機中の「閉じてから再実行してください」は文脈に合わず誤誘導になる）
            if ($wait.Elapsed.TotalSeconds -ge $nextLivenessCheck) {
                $nextLivenessCheck = $wait.Elapsed.TotalSeconds + 15
                if (-not (Test-UnityProjectLocked -ProjectDir $projectDir -WarningAction SilentlyContinue)) {
                    throw ("このプロジェクトの Unity プロセスが見つかりません" +
                           "（'$label' は $($errClass.Reason)）。クラッシュしたか、外部から終了された" +
                           "可能性があります: $detail")
                }
            }
            if (-not $notified) {
                # **観測した分類をそのまま出す**。以前は「インポート/コンパイル中の可能性」と
                # 原因を断定していたが、接続断（`Network error` 等）のときは誤りになる。
                # 長く待つ経路に入ったとき、人が「何を待っているか」を判断できる材料を出す
                Write-Host ("[$projectName] '$label' が待てば直るはずのエラーで失敗（$($errClass.Reason)）。" +
                            "最大 $EditorReadyTimeoutSeconds 秒待ちます... 詳細: $detail")
                $notified = $true
            }
            Start-Sleep -Seconds 3
        }
        # JSON にできなかった応答は生のまま証跡に残す（issue #32。status 側は
        # Invoke-UnityCliStatus が同じヘルパで保存する — 導入先は自作側に同じ仕掛けを
        # 入れて文字化けの原因へ到達した）
        if (-not $parsed) { Save-CliRawEvidence -Label ($CliArgs -join ' ') -Raw $raw }
        if (-not $AllowFail -and (-not $parsed -or -not $parsed.success)) {
            throw "unity $($CliArgs -join ' ') が失敗: $raw"
        }
        $parsed
    }

    # 同一プロジェクトへの -Editor 同時実行を防ぐプロセス間ロック（TOCTOU対策:
    # 2プロセスが同時に playMode=stopped を見て両方進むと、片方の editor_stop が他方の Play を落とす）
    # **名前はホスト全体スコープへ変換する**。素の名前だと Unix では
    # `/tmp/.dotnet/shm/session<ID>/` に隔離され、**別ターミナルからの同時実行を素通しする**
    # （＝このガードが黙って無効になる。mac で実測）。変換は Get-UappHostMutexName に集約。
    # 名前の組み立ては restart-editor-play.ps1 と共有する（片方だけ別名だと排他が素通りする）
    $mutexName = Get-UappEditorPlayMutexName $projectDir
    $editorMutex = New-Object System.Threading.Mutex($false, $mutexName)
    $mutexAcquired = $false
    try { $mutexAcquired = $editorMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $mutexAcquired = $true }
    if (-not $mutexAcquired) {
        throw "このプロジェクトへの -Editor 実行が別プロセスで進行中です。完了を待って再実行"
    }
    # 子（pytest→restart-editor-play.ps1）への「同一実行単位」の証明は、**この実行だけが
    # 保持するリース mutex**で行う（実行ごとのランダム名・保持は下の finally まで）。
    # PID 方式は不成立だった（4 周目レビュー指摘: `.\scripts\run-e2e.ps1` はシェル内で動くため
    # $PID は対話シェルの PID。実行が終わってもシェルは生き続け、stale トークンが素通りする）
    # **他プロジェクトのエディタが開いていたら警告する**（issue #36。弾きはしない）。
    # -Editor の排他はプロジェクト単位の mutex なので、別 clone の Play とは競合しない。
    # 同一マシン・同一開発サーバーへの 2 本同時実行は clone が多い運用ほど現実に起き、
    # 導入先では相手側が起動エラーのループに入って約 5 分を失っている。
    # **弾かない理由**: 他プロジェクトのエディタは無関係な作業者のものでもありうる
    # （こちらの都合で止める筋合いはない）。判定できるのは「起動しているか」までで、
    # Play 中かどうかは他プロジェクトへ CLI を投げないと分からない＝越権なので踏み込まない。
    # **プロジェクトの特定は unity-editor-status.ps1 に一本化する**（同じ推定を 2 か所へ
    # 書くと、片方だけ直して判定がずれる）
    try {
        $statusScript = Join-UappPath $PSScriptRoot "unity-editor-status.ps1"
        if (Test-Path -LiteralPath $statusScript) {
            $pwshExe = (Get-Process -Id $PID).Path
            $statusJson = & $pwshExe -NoProfile -File $statusScript -ProjectPath $projectDir -Json 2>$null | Out-String
            # **同名 clone を取りこぼさない**: -projectPath が取れない GUI 起動では
            # unity-editor-status がウィンドウタイトルの**名前だけ**で isTarget を立てる
            # （evidence=windowTitle）。clone は末尾名が同じになりがちで、まさに今回
            # 警告したい構成が「対象」に化けて落ちる。パス一致で確かめられたものだけを
            # 自分のものとみなし、名前一致どまりは「かもしれない」として出す
            $others = @(($statusJson | ConvertFrom-Json).processes |
                        Where-Object { -not $_.batchmode -and
                                       -not ($_.isTarget -and $_.evidence -eq "commandLine") } |
                        ForEach-Object {
                            if ($_.projectPath) { $_.projectPath }
                            elseif ($_.project) { "$($_.project)（パス不明・同名の別 clone かもしれない）" }
                        } | Where-Object { $_ } | Select-Object -Unique)
            if ($others.Count -gt 0) {
                Write-Host ("[$projectName] 注意: 別プロジェクトの Unity エディタが起動しています（" +
                            ($others -join " / ") + "）。同一マシンで E2E を並行させると、" +
                            "共有リソース（開発サーバー・デバイス・ポート）の取り合いで" +
                            "相手側が不安定になることがあります")
            }
        }
    } catch {
        # 検出は補助。失敗しても本流は止めない
        Write-Warning "他プロジェクトのエディタ検出に失敗（無視して続行）: $_"
    }
    $sessionMutexName = Get-UappHostMutexName ("uapp_e2e-editor-session-" + [guid]::NewGuid().ToString("n"))
    $sessionMutex = New-Object System.Threading.Mutex($true, $sessionMutexName)
    try {

    # エディタが Pipeline 接続済みかを確認。未接続なら pipeline install → エディタ起動 → 接続待ち
    # ドメインリロード直後などは status が一瞬応答しない。1 回の失敗で「未接続」と決めない
    # （決めるとエディタを起動しにいく／下のロックファイル判定で無用に止まる）
    # ダイアログ（Enter Safe Mode? など）で止まったエディタは待っても進まない。unity status の blockedBy を
    # 最初の観測から 20 秒以上・3 回続けて観測したら止める（3 本の待ちすべて。Windows か CLI 1.4.0 以上だけ。docs/design/pipeline-1.2-cli-1.4.md の方針 7）
    $dialogState = @{ Streak = 0; FirstAt = $null; Stop = $null }
    function Step-BlockedDialog($Status) {
        $m = Step-UappBlockedDialog -State $dialogState -Status $Status -ProjectDir $projectDir `
            -GetCliVersion { Get-UappUnityCliVersion -UnityCli $unityCli -GlobalArgs $cliGlobalArgs }
        if ($m) { throw $m }
    }
    $status = $null
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        if ($attempt -gt 0) { Start-Sleep -Seconds 3 }
        $status = Invoke-UnityCliStatus -TimeoutSeconds $UnityCliProbeSeconds `
            -WaitMessage "[$projectName] Unity CLI の応答を待っています（unity status）..."
        if (Test-CliConnected -Status $status) { break }
        Step-BlockedDialog $status
        if ($status.TimedOut) {
            # CLI 自体が壊れている（認証セッション stale 等）。-Editor は CLI 経由でしか
            # 成立しないので、黙って待ち続けずに原因と代替手段を示して止める
            throw ("Unity CLI が $UnityCliProbeSeconds 秒応答しません（unity status）。" +
                   "'unity doctor' で状態を確認し、認証セッションが切れているなら 'unity auth login' で復帰させてください。" +
                   "CLI を使わない手順: エディタで対象シーンを開いて Play → `$env:UAPP_E2E_EDITOR='1' で pytest" +
                   "（待ち時間は -UnityCliProbeSeconds で延ばせる）")
        }
    }
    # エディタが動いている（ロックファイルがある）のに応答しない理由の大半は
    # **コンパイル/ドメインリロード中**。C# を直した直後に叩くのは日常なので、腰を据えて待つ
    if (-not (Test-CliConnected -Status $status) -and (Test-UnityProjectLocked -ProjectDir $projectDir)) {
        Write-Host "[$projectName] エディタは起動中だが Pipeline が応答しない（コンパイル中か、ダイアログで止まっている可能性。ダイアログなら途中で止める）。最大 300 秒待ちます..."
        $wait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($wait.Elapsed.TotalSeconds -lt 300) {
            Start-Sleep -Seconds 3
            $status = Invoke-UnityCliStatus -TimeoutSeconds $UnityCliProbeSeconds
            if (Test-CliConnected -Status $status) { break }
            Step-BlockedDialog $status
        }
        Write-Host "[$projectName] 待機 $([int]$wait.Elapsed.TotalSeconds) 秒"
    }
    if (-not (Test-CliConnected -Status $status)) {
        # **既に開いているプロジェクトを二重に開かない**。Unity は開いている間 Temp\UnityLockfile を作る。
        # status が一時的に応答しないだけで `unity open` すると、利用者の画面に
        # 「プロジェクトは既に開かれています」ダイアログが出て操作を奪う
        if (Test-UnityProjectLocked -ProjectDir $projectDir) {
            throw ("エディタは既にこのプロジェクトを開いていますが、Pipeline に接続していません: $projectDir。" +
                   "二重起動はしません。エディタ側で com.unity.pipeline が入っているか（Package Manager）、" +
                   "接続が生きているか（unity status）を確認してください")
        }
        # この Unity の版ではコンパイルできない pipeline が入っているなら、開く前に止める（開くと Enter Safe Mode? で止まる）
        $inc = Test-UappPipelineIncompatible $projectDir
        if ($inc.Incompatible) { throw (Format-UappPipelineIncompatibleMessage $inc) }
        Write-Host "[$projectName] エディタ未接続。Pipeline パッケージを確認してエディタを起動します..."
        # 注意: 未導入の場合 Packages\manifest.json に com.unity.pipeline が追加される（VCS差分になる）。
        # 未導入のときだけ、この Unity の版でキットが入れる版を --version で渡す（渡さないと CLI が最新を入れる。docs/design/pipeline-1.2-cli-1.4.md の方針 3）
        # -UnityCliNoSkill のときだけ、CLI 1.1.0 以上に --no-skill を付ける（既定は CLI の既定どおりスキルを入れる。docs/design/cli-pipeline-install-no-skill.md）
        $noSkill = Resolve-UappUnityCliNoSkill -Switch:$UnityCliNoSkill
        $cliVer = if ($noSkill) { Get-UappUnityCliVersion -UnityCli $unityCli -GlobalArgs $cliGlobalArgs } else { $null }
        $null = Invoke-UnityCli (Get-UappPipelineInstallArgs -ProjectDir $projectDir -CliVersion $cliVer -NoSkill:$noSkill -Version (Get-UappPipelineInstallVersion $projectDir))
        # **パスは引用する**（-ArgumentList の配列は空白結合されるため、空白入りのパスが割れる）
        Start-Process -FilePath $unityCli -ArgumentList (@($cliGlobalArgs) + @("open", (Format-CliArg $projectDir))) | Out-Null
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            Start-Sleep -Seconds 5
            $status = Invoke-UnityCliStatus -TimeoutSeconds $UnityCliProbeSeconds
            if ((Test-CliConnected -Status $status) -and $status.Json.data.instances[0].state -eq "ready") { break }
            Step-BlockedDialog $status
            if ($sw.Elapsed.TotalSeconds -gt 600) { throw "エディタの Pipeline 接続待ちがタイムアウト（600秒）。Editor.log を確認（macOS なら画面ロック中でもこうなる。docs/ai-loop.md）" }
        }
        Write-Host "[$projectName] エディタ接続完了（$([int]$sw.Elapsed.TotalSeconds)秒）"
    }
    # 導入のときに上げなかった（または導入より前からの）古い com.unity.pipeline のまま動いていることを見えるようにする（止めない）
    $pipeState = Get-UappPipelineUpgradeState $projectDir
    if ($pipeState.State -eq "older") {
        Write-Host ("[$projectName] 注意: com.unity.pipeline $($pipeState.Current) は$(Format-UappPipelineTargetLabel $pipeState.Target)より古い。" +
                    $(if ([System.IO.File]::Exists((Resolve-UappFsPath (Join-UappPath $projectDir "uapp_e2e-inject.json")))) { "上げるなら inject-to-project.ps1 で -Eject してから -PipelineUpgrade yes で注入し直す" } else { "上げるなら install-to-project.ps1 を -PipelineUpgrade yes で実行し直す" }))
    }

    # 版差の早期検出: Unity CLI と com.unity.pipeline の組み合わせが変わると、後続の失敗が
    # 「400 Bad Request: Parameter Validation Failed」のような読み解きにくい形で出る
    # （実例: pipeline 0.4 で eval の code が必須の名前付き引数になり、位置引数の呼び出しが全滅した）。
    # 一番単純な eval を叩いて、ここで切り分けを終わらせる。
    #
    # **これは版差の検出であって「準備完了」の判定ではない**。
    # プローブが 1 回で通っても、エディタが手空きとは限らない（軽い eval は通るのに
    # editor_status はまだ返らない状態が実在する）。準備完了の待機は Invoke-UnityCli が
    # コマンドごとに行うので、ここで待つ必要はない — タイムアウトは版差でなく手空きでないだけなので
    # 素通しし、後続の呼び出し（同関数が待って再試行する）に判断を委ねる
    $probe = Invoke-UnityCli @("cmd", "eval", "--code", 'return "ok";') -AllowFail
    # **同じ分類器を使う**（issue #38）。ここが文字列一致のままだと、一過性の接続エラーを
    # 「バージョンが想定と異なります」と誤診し、**原因から最も遠い場所**（CLI とパッケージの版）を
    # 調べさせることになる。導入先の報告で実害が確認されている
    # **応答が無い / JSON にできなかった場合も分類器へ通す**（`$probe` が $null なら unknown）。
    # 通さないと「分類: 」が空のまま出て、次の人が「分類器が動いていないのか」で迷う（実測で確認）
    $probeClass = if ($probe -and $probe.success) { $null } else { Get-UappUnityCliErrorClass -Parsed $probe }
    if ($probeClass.Class -ne "transient" -and (-not $probe -or -not $probe.success -or "$($probe.Value)" -ne "ok")) {
        $detail = if ($probe.errors) { ($probe.errors | ForEach-Object { $_.message }) -join " / " } else { "応答なし" }
        # **分類の答えを捨てない**（レビュー指摘）。以前はここが「何が起きても版差」と断定しており、
        # 一過性エラーでも**原因から最も遠い場所**（CLI とパッケージの版）を調べさせていた。
        # 版差だと言い切ってよいのは、実際に版差で観測した文言（Parameter Validation Failed）のときだけ
        # **$probeClass が $null ＝ eval は成功したのに結果が "ok" でない**＝応答の形が違う。
        # これは版差そのものなので、従来どおり版を疑う文面でよい
        if ($null -eq $probeClass -or $probeClass.Class -eq "permanent") {
            throw ("Unity CLI / com.unity.pipeline のバージョンが想定と異なります（eval の疎通に失敗: $detail）。" +
                   "'unity --version' と <プロジェクト>\Packages\manifest.json の com.unity.pipeline を確認する。" +
                   "検証済みの組み合わせ: unity-cli 1.4.0 / com.unity.pipeline 1.2.0（キット 0.1.36 のリリース検証。Windows と macOS でエディタ直結と EditMode。1.2.0 は Unity 6000.3.10 以前ではコンパイルできないので、キットはその Unity には 1.1.0 を入れる）、" +
                   "unity-cli 1.4.0 / com.unity.pipeline 1.1.0（キット 0.1.36。Unity 6000.3.6f1・Windows でエディタ直結と EditMode）、" +
                   "unity-cli 1.1.0 / com.unity.pipeline 1.0.1（キット 0.1.35 のリリース検証。Windows と macOS でエディタ直結と EditMode。1.1.0 は pipeline install がエージェントのスキルも入れる＝-UnityCliNoSkill で止める）、" +
                   "unity-cli 1.0.1 / com.unity.pipeline 1.0.1（キット 0.1.34 のリリース検証。Windows と macOS でエディタ直結と EditMode）、" +
                   "unity-cli 1.0.0 / com.unity.pipeline 1.0.0（キット 0.1.33 のリリース検証。Windows と macOS でエディタ直結と EditMode）、" +
                   "unity-cli 1.0.0-beta.17 / com.unity.pipeline 1.0.0-pre.1（キット 0.1.32 のリリース検証。Windows と macOS でエディタ直結と EditMode。1.0 で script eval_file が消えたので eval は script eval --file で送る）、" +
                   "unity-cli 1.0.0-beta.17 / com.unity.pipeline 0.10.0-exp.1（キット 0.1.31 のリリース検証。Windows と macOS でエディタ直結と EditMode）、" +
                   "unity-cli 1.0.0-beta.16 / com.unity.pipeline 0.9.1-exp.1・0.10.0-exp.1" +
                   "（0.10 は unity cmd の応答から包みが外れ、キットは両方の形を読む。2026-11-04 に Windows と macOS・uGUI のサンプル 1 本でエディタ直結と EditMode、2026-11-05 に Windows・Unity 6 のサンプル 3 本でエディタ直結・EditMode（テストのある 2 本）・Android のビルドと E2E）、" +
                   "unity-cli 1.0.0-beta.15 / com.unity.pipeline 0.8.0-exp.1・0.9.1-exp.1" +
                   "（0.9 からコマンド名がグループ付きになり、キットは版を見て送る名前を切り替える。2026-11-02）、" +
                   "unity-cli 1.0.0-beta.13 / com.unity.pipeline 0.8.0-exp.1（3 サンプルともエディタ直結で実走。2026-10-15）。" +
                   "過去に通った組み合わせ: unity-cli 1.0.0-beta.11 / com.unity.pipeline 0.7.0-exp.1、" +
                   "unity-cli 1.0.0-beta.3 または 1.0.0-beta.5 / com.unity.pipeline 0.4.0-exp.1・0.5.0-exp.1。" +
                   "1.0.1 より新しい版は未検証（レジストリの最新はそれより新しいことがある）")
        }
        # **ここで記録する** ― プローブは `-AllowFail` なので Invoke-UnityCli 側では書かれない
        # （書かせると、後始末の editor_stop でも書かれて緑の走行に証跡が出てしまう）。
        # ここは失敗を throw へ変える場所なので、原文が要る
        if ($probeClass -and $probeClass.Class -ne "transient") {
            Save-CliRawEvidence -Label "cmd eval（疎通プローブ）" -Raw $detail -Reason $probeClass.Reason
        }
        throw ("エディタへの疎通プローブ（eval）に失敗しました: $detail。" +
               "版差の可能性もあるが断定できない（分類: $($probeClass.Reason)）。" +
               "エディタの Console にエラーが出ていないか、'unity --version' と " +
               "<プロジェクト>\Packages\manifest.json の com.unity.pipeline を確認する")
    }

    # 排他ガード: stopped 以外（playing / paused）は他タスク/他セッションが使用中とみなしてフェイルファスト
    # （paused も既存 Play セッション。ここを通すと finally の editor_stop で他者の Play を強制終了してしまう）
    $es = Invoke-UnityCli @("cmd", "editor_status")
    $playMode = $es.Value.playMode
    if ($playMode -ne "stopped") {
        throw ("エディタは既に Play セッション中です（playMode=$playMode。他タスク/他セッションが使用中の可能性）。" +
               "意図的に奪う場合は 'unity cmd $((Get-UappPipelineCommandArgs -Name editor_stop -Style (Get-PipelineStyle)) -join ' ')' 後に再実行")
    }

    # **Play へ入る前にコンパイルを最新にする**（issue #57）。
    # ここを通さないと、E2EBridge の C# を直した直後でも**既に起動しているエディタが持つ
    # 古いアセンブリのまま走る** ― 「直した → エディタ直結で確認 → 緑」という自然な流れで
    # 偽の緑になる（実際にこの A/B で踏んだ。修正前へ戻したのにテストが通った）。
    # **実装は run-unity-tests.ps1 に 1 つだけ**（#16・#38 で 2 度焼かれた繊細な待ち方を複製しない）。
    # `-SkipRecompile` で飛ばせる（コンパイルが重いプロジェクトで、直前に確認済みのとき）
    if (-not $SkipRecompile) {
        # **`$LASTEXITCODE` だけを見てはいけない**（mac の指摘）。子スクリプトは
        # コンパイルエラーを `throw` で落とすので、`$ErrorActionPreference = "Stop"` の下では
        # **例外がそのまま親へ伝播して、次の行に到達しない** ―
        # 中断は正しく効くのに、**`-SkipRecompile` の案内だけが利用者に届かなかった**。
        # `try/catch` と終了コードの**両方**を見る（子が exit で落ちる経路も残っているため）
        $recompileFailure = $null
        try {
            & (Join-UappPath $PSScriptRoot "run-unity-tests.ps1") -ProjectPath $projectDir `
                -Editor -RecompileOnly -UnityCliProxyDisable:$UnityCliProxyDisable -UnityCliNoSkill:$UnityCliNoSkill
            if ($LASTEXITCODE -ne 0) { $recompileFailure = "exit=$LASTEXITCODE" }
        }
        catch { $recompileFailure = $_.Exception.Message }
        if ($recompileFailure) {
            throw ("コンパイルが最新であることを確認できませんでした: $recompileFailure" +
                   [Environment]::NewLine +
                   "古い計装のまま E2E を通すと**偽の緑**になるので中断します。" +
                   "上のエラーを解消するか、確認済みなら -SkipRecompile を付けてください")
        }
    }

    # シーン: 未指定なら Build Settings の先頭有効シーン
    # eval の C# コードは **--code で渡す**。com.unity.pipeline の CodeEvalCommand は
    # code を必須の名前付き引数として宣言しており（[CliArg("code", Required = true)]）、
    # 位置引数で渡すと 400 Parameter Validation Failed になる（0.4.0-exp.1 で実測）
    if (-not $Scene) {
        $r = Invoke-UnityCli @("cmd", "eval", "--code",
            'foreach (var s in UnityEditor.EditorBuildSettings.scenes) { if (s.enabled) return s.path; } return "";')
        $Scene = $r.Value
    }
    if ($Scene) {
        # open_scene は現在の全シーンを閉じる（OpenSceneMode.Single）ため、未保存変更を黙って捨てない:
        # 対象シーンが既にアクティブなら開き直さない。別シーンを開く必要があり dirty があれば中断する
        $openScenes = @((Invoke-UnityCli @("cmd", "list_open_scenes")).Value)   # キットの形: シーンのレコードの配列
        $activeScene = $openScenes | Where-Object { $_.isActive } | Select-Object -First 1
        if ($activeScene -and $activeScene.path -eq $Scene) {
            Write-Host "[$projectName] シーン: $Scene（既に開いている）"
        } else {
            # **isDirty を判定できない要素があれば止める**（close-editor と同じ。返事の形を取り違えたまま open_scene を送ると、未保存の変更を捨てる）
            $unknownDirty = @($openScenes | Where-Object { $null -eq $_ -or $null -eq $_.PSObject.Properties["isDirty"] })
            if ($openScenes.Count -eq 0 -or $unknownDirty.Count -gt 0) {
                throw ("開いているシーンの未保存状態を判定できません（$($unknownDirty.Count) 件・シーン $($openScenes.Count) 件）。" +
                       "確認できないまま open_scene を送ると未保存の変更を捨てうるので中断します")
            }
            $dirty = @($openScenes | Where-Object { $_.isDirty } | ForEach-Object { $_.path })
            if ($dirty.Count -gt 0) {
                throw ("未保存のシーン変更があるため中断: $($dirty -join ', ')。" +
                       "エディタで保存または破棄してから再実行（open_scene は現在のシーンを閉じるため）")
            }
            $null = Invoke-UnityCli @("cmd", "open_scene", "--path", $Scene)
            Write-Host "[$projectName] シーン: $Scene"
        }
    }

    # Game view 解像度: 実機と同等のアンカー配置にする（不一致だと UI が画面外に落ちて NOTHING_HIT になる）
    # 解像度の優先順位: -EditorResolution 引数 > e2e-config.json の editorResolution > orientation 由来。
    # **UI の設計解像度が orientation 既定と違うプロジェクトは editorResolution を設定する**
    # （導入先実測: 900x1600 設計のところへ既定 1080x2340 で流すと、座標決め打ちのテストだけが
    # 静かに壊れる — 大半の要素は取れてしまうので気づきにくい。毎回 -EditorResolution を
    # 付ける運用は忘れるため、git 管理の設定に置けるようにする）
    if (-not $EditorResolution -and $config.editorResolution) {
        $EditorResolution = "$($config.editorResolution)"
    }
    if (-not $EditorResolution) {
        $EditorResolution = if ($config.orientation -eq "landscape") { "2340x1080" } else { "1080x2340" }
    }
    # **数値であることを検証してから C# へ埋める**。ここは文字列連結でコードを組み立てているので、
    # 検証せずに通すと値の中身がそのままコードになる（`-EditorResolution '1080x2340);…//'` で
    # 任意の文を差し込めてしまい、「eval に渡すのは固定コードだから再試行しても安全」という
    # Invoke-UnityCli の前提も崩れる）。打ち間違いをその場で弾ける利点もある
    if ($EditorResolution -notmatch '^\s*(\d+)\s*[xX]\s*(\d+)\s*$') {
        throw "-EditorResolution は '幅x高さ'（例: 1080x2340）で指定してください: '$EditorResolution'"
    }
    $wh = @([int]$Matches[1], [int]$Matches[2])
    if ($wh[0] -le 0 -or $wh[1] -le 0) { throw "-EditorResolution の幅・高さは 1 以上: '$EditorResolution'" }
    # C#文字列リテラルの二重引用符はコマンドライン経由で壊れやすいため eval_file（一時ファイル）で渡す。
    # 置き場所は TEMP でなく Builds\ 配下（gitignore 済み）: サンドボックス環境では TEMP が
    # 8.3 短縮パス（C:\Users\XXXXXX~1.YYY\...）で渡り、その形のパスは Move-Item / Remove-Item が
    # -ErrorAction SilentlyContinue でも抑止されない失敗になる（導入先で実測）
    $evalTmpDir = Join-UappPath $root "Builds\tmp"
    New-Item -ItemType Directory -Force $evalTmpDir | Out-Null
    $evalTmp = Join-UappPath $evalTmpDir ("uapp_e2e-eval-" + [System.IO.Path]::GetRandomFileName() + ".cs")
    try {
        [System.IO.File]::WriteAllText($evalTmp,
            "UnityEditor.PlayModeWindow.SetCustomRenderingResolution($($wh[0]), $($wh[1]), `"uapp_e2e E2E`");`nreturn `"ok`";`n")
        $null = Invoke-UnityCli @("cmd", "eval_file", "--file", $evalTmp)
    } finally {
        Remove-Item -LiteralPath $evalTmp -ErrorAction SilentlyContinue
    }
    Write-Host "[$projectName] Game view 解像度: $EditorResolution / Play 開始..."

    $null = Invoke-UnityCli @("cmd", "editor_play")
    if ($JourneyDir) { Write-Host "[$projectName] ジャーニー記録: $JourneyDir（Game view を Unity CLI で撮影）" }

    # **子プロセス（pytest → Python ドライバ）も同じ Unity CLI を叩く**（ジャーニー/失敗時の
    # スクリーンショットは `unity eval` で撮る）。ここで伝えないと**画像だけが静かに欠落する**。
    # 元の値は下の finally で必ず戻す（戻さないと、同じシェルで次にスイッチ無しで実行した
    # スクリプトにも --proxy-disable が付き、プロキシ経由が要る認証・ダウンロードが壊れる）
    $savedCliProxyEnv = $env:UAPP_E2E_UNITY_CLI_PROXY_DISABLE
    # **接続先ポートを明示的に渡す**。ドライバの `resolve_port` は pytest の CWD（driver\）から
    # 上位へ e2e-config.json を探すが、**この開発リポジトリは設定をプロジェクト直下
    # （unity-nis\e2e-config.json 等）に置く配置**なので driver\ からは見つからず、
    # 既定 13333 に落ちる。導入先レイアウト（uapp_e2e\e2e-config.json）では見つかるため
    # 差が出にくいが、**開発リポジトリでは editorBridgePort を変えても効かない**という
    # 分かりにくい形で現れる（issue #25 の A を入れたときに実測して発覚）
    # **呼び出し元が既に設定していれば尊重する**。ドライバの解決順は
    # 明示引数 > 環境変数 > e2e-config.json なので、ここで無条件に上書きすると
    # 「環境変数で別ポートを指したのに設定ファイルの値で接続しにいく」という
    # 契約違反になる（docs/02 のポート設計）。元の値は finally で必ず戻す
    $savedBridgePort = $env:UAPP_E2E_BRIDGE_PORT
    $savedPipelineStyle = $env:UAPP_E2E_PIPELINE_STYLE   # 下の finally で立てる前の値へ戻す
    $savedPipelineVersion = $env:UAPP_E2E_PIPELINE_VERSION
    $savedProjectPathEnv = $env:UAPP_E2E_PROJECT_PATH    # 同上（STYLE だけ戻すと、STYLE の絞り込みが外れて別のプロジェクトにも効く）
    # **例外を投げうる処理は環境変数を触る前に済ませる**。設定と try の間で throw すると
    # 呼び出し元のシェルに残る（不正な editorBridgePort での [int] 変換、Push-Location の失敗。
    # 4 周目のレビュー指摘）
    $editorPortToPass = $null
    if (-not $savedBridgePort -and $config.editorBridgePort) {
        $editorPortToPass = [int]$config.editorBridgePort
    }
    elseif (-not $savedBridgePort -and $ProjectPath) {
        # **`-ProjectPath` 指定時は、設定に無くても必ず立てる**（issue #39）。
        # 立てないとドライバが CWD（キット側の driver\）から上位探索し、
        # **フル導入済みのハブの e2e-config.json を拾う**（レビューが実測）。
        # 対象を明示した実行でキット側の値へ落ちるのは、注入運用では常に事故
        $editorPortToPass = 13333
    }
    Push-Location (Join-UappPath $root "driver")
    try {
        # **環境変数は try の中でだけ触る**（下の finally が必ず戻す）
        $env:UAPP_E2E_EDITOR = "1"
        # このプロセスが保持している editor-play mutex の名前を子（pytest→テストが呼ぶ
        # restart-editor-play.ps1）へ渡す。無いと、テスト中の Play 再起動が親の保持する
        # mutex に阻まれて必ず中断する（＝Play またぎテストという本来用途が成立しない）。
        # リース mutex の名前も渡す: 子は「名前一致＋リースがまだ保持されている」ときだけ
        # 素通しする（この実行が終われば finally でリースが手放されるので、残った子が
        # 次の実行の排他を stale トークンで素通りすることはない）
        $env:UAPP_E2E_EDITOR_LOCK = $mutexName
        $env:UAPP_E2E_EDITOR_LOCK_SESSION = $sessionMutexName
        if ($cliProxyDisable) { $env:UAPP_E2E_UNITY_CLI_PROXY_DISABLE = "1" }
        if ($editorPortToPass) { $env:UAPP_E2E_BRIDGE_PORT = $editorPortToPass }
        # ジャーニーのスクリーンショットは adb ではなく Unity CLI の screenshot で撮る
        # （エディタ直結で adb を使うと実機を検証してしまうため、経路自体を分けている）。
        # 複数エディタが起動していても宛先を誤らないよう、対象プロジェクトも渡す
        $env:UAPP_E2E_UNITY_CLI = $unityCli
        $env:UAPP_E2E_PROJECT_PATH = $projectDir
        # **コマンド名の形式も渡す**（ドライバの editor_screenshot と、pytest から呼ばれる
        # restart-editor-play が同じ形式で送る。docs/design/pipeline-0.9.md）。終わったら立てる前の値へ戻す
        $env:UAPP_E2E_PIPELINE_STYLE = Get-PipelineStyle
        # **版も渡す**（子の層が送り方と読み方を決める。docs/design/pipeline-1.0.md）。分からなければ渡さない＝子は 1.0 とみなす
        $pv = Get-PipelineVersionOnce
        if ($pv) { $env:UAPP_E2E_PIPELINE_VERSION = $pv } else { Remove-Item -LiteralPath Env:\UAPP_E2E_PIPELINE_VERSION -ErrorAction SilentlyContinue }
        if ($JourneyDir) { $env:UAPP_E2E_JOURNEY_DIR = $JourneyDir }
        # **どの設定で走ったかをジャーニーへ残す**（issue #41）。serve は既定では
        # journey ディレクトリから祖先を遡って設定を探すが、注入モードでは出力先が
        # キット側なので**対象ではなくハブの設定**を拾う（uiType もポートも）
        $env:UAPP_E2E_CONFIG_PATH = $configPath
        # @(...) で必ず配列にする: 1要素の戻り値はスカラー文字列に化け、@splat が1文字ずつ展開される
        $junitArgs = @(Enable-JunitOutput -Tag "editor")
        if ($PytestArgs) {
            & $script:pythonExe -m pytest $config.tests @($PytestArgs -split " ") @junitArgs -v
        } else {
            & $script:pythonExe -m pytest $config.tests @junitArgs -v
        }
        $exit = $LASTEXITCODE
        # 失敗証跡: エディタ直結でも「AI が読める画像」を残す（Play を止める前に撮る）。
        # これが無いと -Editor の失敗時に「Console と Editor.log を見ろ」しか言えず、
        # AI から見える証跡がゼロになる
        if ($exit -ne 0) {
            $editorFailureDir = Join-UappPath $root "Builds\failure"
            New-Item -ItemType Directory -Force $editorFailureDir | Out-Null
            $shot = Join-UappPath $editorFailureDir "screen.png"
            & $script:pythonExe -c "from e2e_driver import editor_screenshot as es; import sys; sys.exit(0 if es.capture(sys.argv[1]) else 1)" $shot
            if ($LASTEXITCODE -eq 0) { Write-Host "失敗時のスクリーンショット: $shot" }
        }
        if ($JourneyDir -and (Test-Path -LiteralPath (Join-UappPath $JourneyDir "journey.json"))) {
            & $script:pythonExe -m e2e_driver.journey $JourneyDir
            if ($LASTEXITCODE -eq 0) { Write-Host "ジャーニーレポート: $(Join-UappPath $JourneyDir 'report.html')" }
        }
    } finally {
        Pop-Location
        Remove-Item -LiteralPath Env:\UAPP_E2E_EDITOR -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath Env:\UAPP_E2E_EDITOR_LOCK -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath Env:\UAPP_E2E_EDITOR_LOCK_SESSION -ErrorAction SilentlyContinue
        if ($savedCliProxyEnv) { $env:UAPP_E2E_UNITY_CLI_PROXY_DISABLE = $savedCliProxyEnv }
        else { Remove-Item -LiteralPath Env:\UAPP_E2E_UNITY_CLI_PROXY_DISABLE -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath Env:\UAPP_E2E_JOURNEY_DIR -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath Env:\UAPP_E2E_CONFIG_PATH -ErrorAction SilentlyContinue
        # 設定した分は全部消す（消し漏れると、次に手で pytest を回したときに
        # 古いプロジェクトのエディタへスクリーンショットを撮りに行く）
        Remove-Item -LiteralPath Env:\UAPP_E2E_UNITY_CLI -ErrorAction SilentlyContinue
        if ($savedProjectPathEnv) { $env:UAPP_E2E_PROJECT_PATH = $savedProjectPathEnv }
        else { Remove-Item -LiteralPath Env:\UAPP_E2E_PROJECT_PATH -ErrorAction SilentlyContinue }
        if ($savedPipelineStyle) { $env:UAPP_E2E_PIPELINE_STYLE = $savedPipelineStyle }
        else { Remove-Item -LiteralPath Env:\UAPP_E2E_PIPELINE_STYLE -ErrorAction SilentlyContinue }
        if ($savedPipelineVersion) { $env:UAPP_E2E_PIPELINE_VERSION = $savedPipelineVersion }
        else { Remove-Item -LiteralPath Env:\UAPP_E2E_PIPELINE_VERSION -ErrorAction SilentlyContinue }
        # **消すのではなく元の値へ戻す**（呼び出し元が設定していた値を奪わない）
        if ($savedBridgePort) { $env:UAPP_E2E_BRIDGE_PORT = $savedBridgePort }
        else { Remove-Item -LiteralPath Env:\UAPP_E2E_BRIDGE_PORT -ErrorAction SilentlyContinue }
        # Play は必ず終了させる（次のタスクのために排他資源を解放）
        $null = Invoke-UnityCli @("cmd", "editor_stop") -AllowFail
    }

    } finally {
        # 途中の throw でもプロセス間ロックを確実に解放する（Play/シーン操作前の失敗を含む）
        $sessionMutex.ReleaseMutex()
        $sessionMutex.Dispose()
        $editorMutex.ReleaseMutex()
        $editorMutex.Dispose()
    }

    $breakdown = Show-TestBreakdown
    $gateFailure = Get-ProjectTestsGateFailure $breakdown
    $finalExit = $exit
    if ($gateFailure -and $finalExit -eq 0) { $finalExit = 1 }
    Send-E2eEvidence -ExitCode $finalExit -Mode "editor"
    if ($exit -ne 0) {
        $shot = Join-UappPath $root "Builds\failure\screen.png"
        $editorLog = Get-UappEditorLogPath   # 置き場は OS で違う（分岐は uapp-platform.ps1 側）
        Write-Host ("失敗解析: " + $(if (Test-Path -LiteralPath $shot) { "$shot（画像として読む） → " } else { "" }) +
                    "エディタの Console と Editor.log（$editorLog）を確認")
        exit $exit
    }
    if ($gateFailure) {
        # **最後に出す**（導入先フィードバック §28: 途中の注意行は pytest の warnings に埋もれる）
        Write-Host "[$projectName] $gateFailure"
        exit $finalExit
    }
    Write-Host "[$projectName] E2E テスト成功（エディタ直結）。"
    exit 0
}

if (-not $Apk) { $Apk = Join-UappPath $root "Builds\$projectName.apk" }

# adb が PATH に無ければ SDK の platform-tools を PATH へ足す（子プロセスの pytest にも効く）。
# **mac は SDK を入れても platform-tools が PATH に入らないことが多い**
$adbPathAdded = Initialize-UappAndroidPath
if ($adbPathAdded) { Write-Host "adb を PATH に追加しました: $adbPathAdded" }
# **解決した実体を保持して、以降は `Invoke-UappAdb`（期限つき）へ渡す**。
# PATH に足すだけでは足りない（`adb` という関数やエイリアスが定義されていると、
# 存在判定は実行ファイルを見つけるのに、実際の呼び出しはそちらへ入って失敗する）。
# PATH への追加は**子プロセスの Python ドライバ用**として引き続き必要
$script:adbExe = Get-UappCommandPath "adb"
if (-not $script:adbExe) {
    throw ("adb が見つかりません。Android SDK Platform-Tools を導入して PATH に追加するか、" +
           "ANDROID_HOME / ANDROID_SDK_ROOT を設定してください")
}

# 対象デバイス指定（複数AVD同時運用対応）。未指定なら adb 既定（1台接続時のみ有効）
$adbTarget = @()
if ($DeviceSerial) { $adbTarget = @("-s", $DeviceSerial) }

# adbデーモン再起動直後は device offline で各コマンドが黙って失敗するため、
# 接続を待った上で全stepのexit codeを検証する。
# **adb は全部 Invoke-UappAdb（期限つき）で呼ぶ**（2026-09-12）。同期で呼ぶと、応答しない adb server に
# 掴まったとき何分でも無言になる（wait-for-device はデバイスが居なければ永久に待つ。実際に verify-all が
# 約 29 分止まった記録がある）。期限は呼び出しの性質ごと（Invoke-UappAdb の .NOTES）。
# 超過は「応答が無かった」という観測で、adb server とデバイスのどちらが原因かはここでは断定しない
function Get-AdbTimeoutFromEnv {
    <#
      .SYNOPSIS
      環境変数から adb の期限（秒）を読む。読めない値は**警告して既定へ戻す**。

      .NOTES
      **0 は「期限なし」ではなく即 kill**（`WaitForExit(0)`）。数字でない値を黙って捨てると
      「延ばしたつもりが効いていない」まま進む。**逃げ道の設定が事故にならないようにする**
      （2026-09-12 のレビューが実測で指摘）。
    #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$Default)
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    if ($raw -notmatch '^\d+$') {
        Write-Warning "$Name='$raw' は数字ではありません。既定の $Default 秒を使います"
        return $Default
    }
    $v = [int64]$raw
    if ($v -lt 1 -or $v -gt 2000000) {
        Write-Warning "$Name=$v は範囲外です（1〜2000000 秒）。既定の $Default 秒を使います"
        return $Default
    }
    return [int]$v
}
$adbWaitDeviceSeconds = Get-AdbTimeoutFromEnv -Name "UAPP_E2E_ADB_WAIT_DEVICE_SECONDS" -Default 120
$adbInstallSeconds    = Get-AdbTimeoutFromEnv -Name "UAPP_E2E_ADB_INSTALL_SECONDS"     -Default 600
# **`am start -W` は 180 秒**（移行前は無期限）。ゲストが重いと起動が遅れて通る回が実在するので、
# 120 秒だと「遅いが通っていた」を確定失敗に変えうる（レビュー指摘）。逃げ道も用意する
$adbStartSeconds      = Get-AdbTimeoutFromEnv -Name "UAPP_E2E_ADB_START_SECONDS"       -Default 180
$r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + @("wait-for-device")) -TimeoutSeconds $adbWaitDeviceSeconds
if ($r.TimedOut) {
    throw ("adb wait-for-device が $adbWaitDeviceSeconds 秒以内に返りませんでした（デバイスが接続されていない / " +
           "adb server が応答していない、のどちらかは未判定）。adb devices で確認し、一覧が空か固まるなら " +
           "adb kill-server のあと再実行。待ち時間は UAPP_E2E_ADB_WAIT_DEVICE_SECONDS で変えられます")
}
if ($r.ExitCode -ne 0) { throw "デバイスが接続されていません (adb devices で確認。exit=$($r.ExitCode))" }

if (-not $SkipInstall) {
    if (-not (Test-Path -LiteralPath $Apk)) { throw "APK がありません: $Apk （先に build-android.ps1 -Project $projectName を実行。APK を後段の gradlew 等で作る構成なら、その APK を -Apk で渡す）" }
    $apkBytes = (Get-Item -LiteralPath $Apk).Length
    Write-Host "[$projectName] インストール中: $Apk （$([math]::Round($apkBytes / 1MB)) MB）"

    # 入れてみて失敗するより先に空きを見る。計装アプリを複数並べると普通に足りなくなり、
    # そのときの adb のメッセージは「テストが失敗した」ようにしか見えない（実際に嵌まった）
    $freeBytes = Get-DeviceFreeBytes -AdbTarget $adbTarget
    if ($freeBytes -gt 0 -and $freeBytes -lt ($apkBytes * 2.5)) {
        Write-Warning ("デバイスの空き容量が少なくなっています（空き $([math]::Round($freeBytes / 1MB)) MB / " +
                       "APK $([math]::Round($apkBytes / 1MB)) MB）。インストールに失敗する可能性があります。" +
                       "不要なアプリを削除するか、AVD のディスクを拡張してください")
    }

    # install の出力は捨てない。失敗理由（ストレージ不足・署名不一致等）が全部ここに出る
    # （adb は失敗理由を標準エラーに出すので ErrLines も繋ぐ）
    $r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + @("install", "-r", "-g", $Apk)) -TimeoutSeconds $adbInstallSeconds
    $installOutput = ((@($r.Lines) + @($r.ErrLines)) -join "`n").Trim()
    if ($r.TimedOut) {
        throw ("adb install が $adbInstallSeconds 秒以内に終わりませんでした（APK $([math]::Round($apkBytes / 1MB)) MB）。" +
               "ゲストの負荷（adb shell uptime）と adb server の応答を確認してください。" +
               "待ち時間は UAPP_E2E_ADB_INSTALL_SECONDS で変えられます`n--- adb の出力（途中まで） ---`n$installOutput")
    }
    if ($r.ExitCode -ne 0) {
        throw (Format-InstallFailure -Output $installOutput -ExitCode $r.ExitCode -Apk $Apk `
                                     -Package $package -FreeBytes $freeBytes)
    }
}

# 縦横両対応アプリの初期向き指定（e2e-config.json の deviceRotation: 0=縦 1=横(左) 2=逆縦 3=横(右)）
if ($null -ne $config.deviceRotation) {
    foreach ($kv in @(@("accelerometer_rotation", "0"), @("user_rotation", "$($config.deviceRotation)"))) {
        $r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + @("shell", "settings", "put", "system") + $kv) -TimeoutSeconds 20
        if ($r.TimedOut) { Write-Warning "adb shell settings put $($kv[0]) が 20 秒以内に返りませんでした（回転の固定は未確認のまま続行）" }
    }
    Write-Host "[$projectName] デバイス回転を固定: $($config.deviceRotation)"
}

# ホスト側ポート解決: -HostPort 引数 → config\local.json の bridgePort → 13333
# 複数ターゲット同時運用時はターゲットごとに別ポートを指定すること
if ($HostPort -eq 0) {
    $HostPort = 13333
    $localConfigPath = Join-UappPath $root "config\local.json"
    if (Test-Path -LiteralPath $localConfigPath) {
        $local = Get-Content -LiteralPath $localConfigPath -Raw | ConvertFrom-Json
        if ($local.bridgePort) { $HostPort = $local.bridgePort }
    }
}
# **ホスト側ポートが editorBridgePort と同じなら、この forward はエディタ直結の接続先を奪う**。
# ここは `$HostPort` が確定した後なので誤検知が無い（installer 側は local.json が
# 未作成のことがあり仮判定にしかならない）。**並行実行に限らない** — forward は実行後も
# 残るので、このあとエディタ直結を回すだけで踏む。ドライバ側の WrongBridgeTargetError が
# 最終的には止めるが、**踏む前にここで気づける**ようにしておく（issue #25）
$editorBridgePort = if ($config.editorBridgePort) { [int]$config.editorBridgePort } else { 0 }
if ($editorBridgePort -eq $HostPort) {
    Write-Warning ("ホスト側の forward ポートと e2e-config.json の editorBridgePort が同じ値です（$HostPort）。" +
                   "この forward は実行後も残り、次にエディタ直結（-Editor / UAPP_E2E_EDITOR=1）を回すと" +
                   "接続先を奪います。editorBridgePort をずらすか、-HostPort で別の番号を使ってください")
}
$r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + @("forward", "tcp:$HostPort", "tcp:$devicePort")) -TimeoutSeconds 20
if ($r.TimedOut) { throw "adb forward が 20 秒以内に返りませんでした（adb server の応答を確認。adb kill-server のあと再実行）" }
if ($r.ExitCode -ne 0) { throw "adb forward 失敗 (exit=$($r.ExitCode))。ポート $HostPort が他ターゲットと重複していないか確認`n$($r.ErrLines -join "`n")" }
$r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + @("logcat", "-c")) -TimeoutSeconds 20
if ($r.TimedOut) { Write-Warning "adb logcat -c が 20 秒以内に返りませんでした（前回のログが残ったまま続行）" }
# -S: 起動前に対象プロセスを確実にkill（前回実行の状態残留を防ぐ） / -W: 起動完了まで待つ
# -a MAIN -c LAUNCHER: ランチャー起動と同じ Intent にする（action 無しだと起動直後に
#   自ら閉じるカスタムActivityがある。実プロジェクト導入試験で実証）
# --ei uapp_e2e_port: ブリッジの待ち受けポートをアプリに伝える（BridgeHost が Intent extra から読む）
$r = Invoke-UappAdb -AdbPath $script:adbExe -TimeoutSeconds $adbStartSeconds -ArgumentList (@($adbTarget) + @(
        "shell", "am", "start", "-S", "-W", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
        "--ei", "uapp_e2e_port", "$devicePort", "-n", "$package/$activity"))
if ($r.TimedOut) {
    throw ("アプリ起動（am start -W）が $adbStartSeconds 秒以内に返りませんでした。ゲストの負荷（adb shell uptime）と " +
           "画面のダイアログ（dumpsys window の mCurrentFocus）を確認してください。" +
           "待ち時間は UAPP_E2E_ADB_START_SECONDS で変えられます")
}
if ($r.ExitCode -ne 0) { throw "アプリ起動失敗 (exit=$($r.ExitCode))`n$((@($r.Lines) + @($r.ErrLines)) -join "`n")" }
Write-Host "[$projectName] アプリ起動（$(if ($DeviceSerial) { $DeviceSerial } else { '既定デバイス' }) / port $HostPort）。テストを実行します..."
if ($JourneyDir) { Write-Host "[$projectName] ジャーニー記録: $JourneyDir" }

# pytest へ渡す環境変数は、この直後の try/finally で必ず消せる位置でだけ設定する
#（起動失敗で throw する箇所より前に置くと、呼び出し元のシェルに残る。残った
#  UAPP_E2E_BRIDGE_PORT は、次に手で pytest を回したときに疎通スモークを
#  「run-e2e 経由」と誤認させ、待受のいないポートへ接続しにいく）
$env:UAPP_E2E_BRIDGE_PORT = $HostPort
$env:UAPP_E2E_PACKAGE = $package
$env:UAPP_E2E_DEVICE_PORT = $devicePort
if ($DeviceSerial) { $env:UAPP_E2E_DEVICE_SERIAL = $DeviceSerial }
if ($JourneyDir) { $env:UAPP_E2E_JOURNEY_DIR = $JourneyDir }
$env:UAPP_E2E_CONFIG_PATH = $configPath   # issue #41（上と同じ理由）
Push-Location (Join-UappPath $root "driver")
try {
    # ターゲット（デバイス・ホスト側ポート）ごとに XML を分ける＝並行実行が互いを壊さない。
    # @(...) は必須（1要素の戻り値がスカラー化すると @splat が1文字ずつ展開される）
    $junitArgs = @(Enable-JunitOutput -Tag ("device-" + $(if ($DeviceSerial) { "$DeviceSerial-" } else { "" }) + $HostPort))
    if ($PytestArgs) {
        & $script:pythonExe -m pytest $config.tests @($PytestArgs -split " ") @junitArgs -v
    } else {
        & $script:pythonExe -m pytest $config.tests @junitArgs -v
    }
    $exit = $LASTEXITCODE
    # ジャーニーが記録されていれば自己完結レポートを更新する（失敗時も解析に使うため生成する）。
    # journey フィクスチャを使うテストが無かった実行では journey.json が無いのでスキップ
    if ($JourneyDir -and (Test-Path -LiteralPath (Join-UappPath $JourneyDir "journey.json"))) {
        & $script:pythonExe -m e2e_driver.journey $JourneyDir
        if ($LASTEXITCODE -eq 0) {
            Write-Host "ジャーニーレポート: $(Join-UappPath $JourneyDir 'report.html')"
        } else {
            Write-Warning "ジャーニーレポート生成に失敗（テスト結果には影響しない）: $JourneyDir"
        }
    }
} finally {
    Pop-Location
    Remove-Item -LiteralPath Env:\UAPP_E2E_PACKAGE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:\UAPP_E2E_BRIDGE_PORT -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:\UAPP_E2E_DEVICE_PORT -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:\UAPP_E2E_DEVICE_SERIAL -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:\UAPP_E2E_JOURNEY_DIR -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:\UAPP_E2E_CONFIG_PATH -ErrorAction SilentlyContinue
}

$breakdown = Show-TestBreakdown
$gateFailure = Get-ProjectTestsGateFailure $breakdown
if ($exit -ne 0) {
    # 失敗時はAIが読める証跡を残す
    $evidence = Join-UappPath $root "Builds\failure"
    New-Item -ItemType Directory -Force $evidence | Out-Null
    # **PNG は `>` で保存しない**（版によってはテキスト変換されて壊れる）。
    # 標準出力をバイト列のままファイルへ落とす
    # **証跡収集の 1 本目こそ期限が要る**（ここへ来るのは端末が重い / ANR のとき）。
    # 超過しても続ける ― 残りの証跡（logcat）のほうが原因に近いことが多い
    $shot = Save-UappNativeOutput -Exe $script:adbExe -Arguments (@($adbTarget) + @("exec-out", "screencap", "-p")) `
                                  -OutFile (Join-UappPath $evidence "screen.png") -TimeoutSeconds 60
    if ($null -eq $shot) { Write-Warning "screencap が 60 秒以内に返りませんでした（screen.png は途中までの可能性）" }
    foreach ($lc in @(@{ Args = @("logcat", "-d", "-s", "Unity:*"); File = "unity-logcat.txt" },
                      @{ Args = @("logcat", "-d", "-b", "crash");    File = "crash.txt" })) {
        $r = Invoke-UappAdb -AdbPath $script:adbExe -ArgumentList (@($adbTarget) + $lc.Args) -TimeoutSeconds 60 `
                            -StdOutFile (Join-UappPath $evidence $lc.File)
        if ($r.TimedOut) { Write-Warning "adb $($lc.Args -join ' ') が 60 秒以内に返りませんでした（$($lc.File) は途中までです）" }
    }
    Write-Host "失敗時の証跡を保存: $evidence （screen.png / unity-logcat.txt / crash.txt）"
    Send-E2eEvidence -ExitCode $exit -Mode "device" -FailureDir $evidence
    exit $exit
}
if ($gateFailure) {
    Send-E2eEvidence -ExitCode 1 -Mode "device"
    # **最後に出す**（導入先フィードバック §28: 途中の注意行は pytest の warnings に埋もれる）
    Write-Host "[$projectName] $gateFailure"
    exit 1
}
Send-E2eEvidence -ExitCode $exit -Mode "device"
Write-Host "[$projectName] E2E テスト成功。"



