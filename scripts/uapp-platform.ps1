# OS 差分の吸収（Windows / macOS）。他のスクリプトから dot-source して使う:
#   . (Join-Path $PSScriptRoot "uapp-platform.ps1")
#
# **mac は Intel Mac（x86_64）と Apple Silicon（arm64）の両方の実機で検証済み
# （2026-08-03。どちらもデバイス経路の E2E まで全パス）**。「OS で分かれる判断」をこの 1 ファイルに集約しているのは、
# mac で動かないときにまずここを読んで直せばよい状態にしておくためで、各スクリプトへ分岐を散らさない。
#
# 分かっている前提（Intel / Apple Silicon の両方で実測済み）:
#   - Unity エディタ実体: <root>/<version>/Unity.app/Contents/MacOS/Unity（Hub 既定は /Applications/Unity/Hub/Editor）
#   - Android SDK 既定: ~/Library/Android/sdk（adb / emulator に .exe は付かない）
#   - Unity CLI（`unity`）: PATH → OS 既定（Windows=%LOCALAPPDATA%\Unity\bin / mac=~/.unity/bin）の順に解決
#   - `Get-CimInstance Win32_Process` は Windows 専用。mac では `ps` からコマンドラインを読む
#   - `robocopy` は Windows 専用。Copy-UappTree で代替する

function Test-UappWindows {
    <#
      .SYNOPSIS
      Windows で動いているか。**PowerShell 5.1 には $IsWindows が無い**ので、無ければ Windows と見なす。
    #>
    if ($null -eq $IsWindows) { return $true }
    return [bool]$IsWindows
}

function Get-UappPathSeparator {
    return [string][System.IO.Path]::DirectorySeparatorChar
}

function Get-UappHostMutexName {
    <#
      .SYNOPSIS
      「ホスト全体で 1 つ」を意味する名前付き Mutex の名前へ変換する。

      .NOTES
      **素の名前はホスト全体ではない**。**接頭辞を付けないと `Local\`（セッション単位）**に
      なる、というのが .NET の仕様で、OS 固有の設定やマシン固有の事情ではない。
      用途が「全セッション横断の多重起動検知」である以上、`Global\` が正解になる。
      **OS で分岐しない**（issue #24 で Windows 側と合意。2026-08-04）。

      - Unix（.NET）: `Local\` は `/tmp/.dotnet/shm/session<セッションID>/` 配下に、
        `Global\` は `/tmp/.dotnet/shm/global/` に置かれる。セッション ID は `getsid()` 由来なので、
        **素の名前だと別ターミナルから起動した 2 本が別々のロックを取り、排他が黙って無効になる**。
        mac（arm64・pwsh 7.6.4 / .NET 10.0.10）で `setsid` を明示した A/B を実測:
        素の名前は別セッションから取得できてしまい、`Global\` 付きだけが `false` を返す（2026-08-03）。
      - Windows: 仕様は同じ。対話ユーザーの端末同士は同一セッションに入るため素の名前でも
        「たまたま」機能するが、RDP・ユーザーの簡易切り替え・**セッション 0（タスクスケジューラ／
        サービス）**をまたぐと同じ狭窄になる。AI 自律運用ではスケジューラから回す構成があり得るので
        そこは実害になる。**Windows 11・非昇格で実測済み**（issue #24）:
        `Global\` 付きの Mutex 作成は例外なし、保持中に別プロセスから `WaitOne(0)` が `False`。
        **mutex の作成に SeCreateGlobalPrivilege は要らない**（特権が要るのは file-mapping と
        symbolic link の作成のみ）。Store アプリでは global 名前空間が使えないが、
        このキットはターミナルの pwsh 7 前提なので該当しない。仮に拒否されても
        **例外でガードの手前で止まる＝fail-closed** なので方針と整合する。
        RDP／別ユーザー越しの排他だけは未実測で、Microsoft の文書保証に依拠している

      なお `-Editor` の排他はこの Mutex だけではない。**実運用の二重実行は
      `playMode ≠ stopped` の判定（run-e2e.ps1）が止める**（エディタ自身に問い合わせるので
      OS のセッション概念と無関係）。**この Mutex はその判定の TOCTOU
      （2 本が同時に `stopped` を読む窓）を塞ぐ補助層**という位置づけ。
    #>
    param([Parameter(Mandatory)][string]$Name)
    return "Global\$Name"
}

function Test-UappIosSupported {
    <#
      .SYNOPSIS
      iOS 経路（build-ios.ps1 / run-ios-e2e.ps1）が使える OS か。

      .NOTES
      判断基準は「xcodebuild / simctl が存在しうる OS か」＝ macOS。
      呼び出し側に OS 分岐を書かせないための意味ベースの解決関数
      （check-portability の「OS 分岐は uapp-platform.ps1 に集約」規則と整合させる）。
    #>
    return -not (Test-UappWindows)
}

function Get-UappEditorPlayMutexName {
    <#
      .SYNOPSIS
      「このプロジェクトのエディタ Play を操作する」排他 Mutex の名前を返す。

      .NOTES
      run-e2e.ps1 の -Editor と restart-editor-play.ps1 が**同じ名前を共有する**ためのヘルパ。
      名前の組み立てが片方にだけあると、もう片方が別名の Mutex を取って排他が素通りする
      （restart-editor-play が別ターミナルの E2E 実行中に editor_stop してしまう）。
    #>
    param([Parameter(Mandatory)][string]$ProjectDir)
    return Get-UappHostMutexName ("uapp_e2e-editor-" + (($ProjectDir.ToLowerInvariant() -replace "[^a-z0-9]", "-")))
}

function Join-UappPath {
    <#
      .SYNOPSIS
      パスを連結する。**子要素に含まれる `\` と `/` はどちらも区切りとして扱う**。

      .NOTES
      `Join-Path $dir "Library\EditorInstance.json"` は Windows では動くが、
      **mac では `\` が区切りではない**ためファイル名の一部になり、存在しないパスになる
      （エラーにならず「見つからない」として現れるので原因が分かりにくい）。
      既存の記述をそのまま活かせるよう、区切りの解釈だけを差し替える形にしている。

      **絶対パスが子要素に来たら、そこから組み立て直す**（.NET の Path.Combine と同じ）。
      素朴に連結すると `C:\base\D:\root\x` のような**別の有効な場所**が出来てしまい、
      「見つからない」ではなく「違う場所を見ている」形で遅れて発覚する。
      `e2e-config.json` の値のように利用者が書いた文字列が子要素へ来る経路が実在する。
    #>
    param(
        [Parameter(Mandatory, Position = 0)][string]$Base,
        [Parameter(Position = 1, ValueFromRemainingArguments)][string[]]$Parts
    )
    $result = $Base
    foreach ($part in $Parts) {
        if ([string]::IsNullOrEmpty($part)) { continue }
        $native = ConvertTo-UappNativePath $part
        if ([System.IO.Path]::IsPathRooted($native)) { $result = $native; continue }
        foreach ($segment in ($part -split '[\\/]+')) {
            if ($segment -eq "") { continue }
            $result = Join-Path $result $segment
        }
    }
    return $result
}

function ConvertTo-UappNativePath {
    <#
      .SYNOPSIS
      区切りを実行中 OS のものへ揃える（設定値やマニフェストに書かれた相対パス用）。
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    # 置換文字列側で特別扱いされるのは `$` だけ（`\` はそのまま入る）
    return ($Path -replace '[\\/]', (Get-UappPathSeparator))
}

function ConvertTo-UappPathKey {
    <#
      .SYNOPSIS
      比較用に区切りを `/` へ正規化する。**OS をまたいで作られた記録の照合に使う**
      （kit-manifest.json のキーは記録した OS の区切りで入る）。
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return ($Path -replace '\\', '/')
}

function Get-UappNormalizedDir {
    <#
      .SYNOPSIS
      ディレクトリパスの末尾区切りを落とす（Windows のドライブ直下 `C:\` だけは残す）。

      .NOTES
      末尾に区切りが付いたまま引用すると、Windows では閉じ引用符が `\"` と解釈されて
      **後続の引数までパスに飲み込まれる**。`C:` はドライブ相対を指す別物なので落とせない。
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (Test-UappWindows) {
        # **区切りが複数付いていても落とし切らない**（`C:\\` を素の TrimEnd に通すと `C:` に
        # なり、ドライブ相対という別物に化ける）
        # **`+` にする**（`*` だと区切りゼロの `C:`＝ドライブ相対にも一致し、
        # 別の場所（ドライブルート）へ静かに変えてしまう）
        if ($Path -match '^([A-Za-z]:)[\\/]+$') { return ($Matches[1] + '\') }
        return $Path.TrimEnd('\', '/')
    }
    if ($Path -match '^/+$') { return '/' }   # `//` を空文字にしない
    if ($Path -eq '/') { return $Path }
    return $Path.TrimEnd('/')
}

function Get-UappDefaultEditorRoots {
    <#
      .SYNOPSIS
      Unity Hub がエディタを置く既定の場所（config\local.json の editorRoots が無いときの候補）。
    #>
    if (Test-UappWindows) {
        return @("C:\Program Files\Unity\Hub\Editor", "D:\Unity\Hub\Editor")
    }
    return @("/Applications/Unity/Hub/Editor", (Join-UappPath $HOME "Applications/Unity/Hub/Editor"))
}

function Get-UappEditorExecutable {
    <#
      .SYNOPSIS
      エディタルートとバージョンから実行ファイルのパスを組み立てる（存在確認はしない）。

      .NOTES
      **mac は .app バンドルの中の実行ファイルを直接指す**（Windows の Unity.exe に相当）:
        Windows … <root>\<version>\Editor\Unity.exe
        macOS  … <root>/<version>/Unity.app/Contents/MacOS/Unity
    #>
    param(
        [Parameter(Mandatory)][string]$EditorRoot,
        [Parameter(Mandatory)][string]$Version
    )
    if (Test-UappWindows) { return (Join-UappPath $EditorRoot $Version "Editor" "Unity.exe") }
    return (Join-UappPath $EditorRoot $Version "Unity.app/Contents/MacOS/Unity")
}

function Resolve-UappEditor {
    <#
      .SYNOPSIS
      指定バージョンのエディタ実体を探す。見つからなければ $null。
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [string[]]$Roots
    )
    if (-not $Roots -or $Roots.Count -eq 0) { $Roots = Get-UappDefaultEditorRoots }
    foreach ($root in $Roots) {
        if (-not $root) { continue }
        $candidate = Get-UappEditorExecutable -EditorRoot $root -Version $Version
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Get-UappUnityCli {
    <#
      .SYNOPSIS
      Unity CLI（`unity`）の実体。PATH → OS 既定インストール先の順。無ければ $null。

      .NOTES
      既定インストール先は Windows が `%LOCALAPPDATA%\Unity\bin`、mac が `~/.unity/bin`
      （公式 install.sh の配置先）。**インストーラが PATH を足すのは対話シェルの rc だけ**なので、
      AI エージェント等の非対話シェルでは PATH に乗らない。既定位置のフォールバックが無いと
      「インストール済みなのに `-Editor` 系だけ使えない」という分かりにくい欠け方になる。
    #>
    $cli = Get-UappCommandPath "unity"
    if ($cli) { return $cli }
    $candidate = if (Test-UappWindows) { Join-UappPath $env:LOCALAPPDATA "Unity\bin\unity.exe" }
                 else { Join-UappPath $HOME ".unity/bin/unity" }
    if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    return $null
}

# --- Unity CLI の版と `pipeline install` の引数（docs/design/cli-pipeline-install-no-skill.md） ---
function ConvertFrom-UappCliVersionOutput {
    <#
      .SYNOPSIS
      `unity --version --format json` の**標準出力**から版を読む純関数。読めなければ $null。

      .NOTES
      JSON の `data.version` を先に読み（CLI 1.1.0 の形）、だめなら標準出力の空でない最初の行を版として読む
      （素の `--version` の形）。版の形（数字 3 つ ＋ 任意の `-プレリリース`）でなければ $null。
      標準エラーは渡さない（CLI beta.15 が Claude Code の中で標準エラーに案内を出した前例）。
    #>
    param([string]$Stdout)
    if (-not $Stdout) { return $null }
    $cand = $null
    try {
        $j = $Stdout | ConvertFrom-Json -ErrorAction Stop
        if ($j -is [System.Management.Automation.PSCustomObject] -and $j.data -and "$($j.data.version)") { $cand = "$($j.data.version)" }
    } catch { }
    if (-not $cand) { $cand = @($Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1 }
    $cand = "$cand".Trim()
    if ($cand -cmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$') { return $cand }
    return $null
}

$script:UappCliVersionCache = @{}
function Get-UappUnityCliVersion {
    <#
      .SYNOPSIS
      Unity CLI の版（例 `1.1.0`）。読めない・期限切れ・起動できなければ $null。同じ実体の結果は 1 プロセスの中で覚える。

      .NOTES
      `unity <グローバル引数> --version --format json --no-banner` を期限つきで実行し、標準出力だけを
      `ConvertFrom-UappCliVersionOutput` で読む。期限つきの実行は `Get-UappKitTagState`（ls-remote）と同じ形。
    #>
    param([string]$UnityCli, [string[]]$GlobalArgs = @(), [int]$TimeoutSeconds = 15)
    if (-not $UnityCli) { return $null }
    if ($script:UappCliVersionCache.ContainsKey($UnityCli)) { return $script:UappCliVersionCache[$UnityCli] }
    $ver = $null
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($UnityCli)
        foreach ($a in (@($GlobalArgs) + @("--version", "--format", "json", "--no-banner"))) { if ($a) { $psi.ArgumentList.Add($a) } }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardInput = $true
        $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $proc = [System.Diagnostics.Process]::Start($psi)
        try {
            $proc.StandardInput.Close()
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $null = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
                Stop-UappProcessTree -ProcessId $proc.Id
            } else {
                $proc.WaitForExit()
                $ver = ConvertFrom-UappCliVersionOutput -Stdout $outTask.Result
            }
        } finally { $proc.Dispose() }
    } catch { $ver = $null }
    if ($ver) { $script:UappCliVersionCache[$UnityCli] = $ver }   # 読めなかった結果は覚えない（一時的な遅延でずっと付かなくなるのを避ける）
    return $ver
}

function Resolve-UappUnityCliNoSkill {
    <#
      .SYNOPSIS
      `unity pipeline install` にエージェントスキルを入れさせないか（`-UnityCliNoSkill` か環境変数 `UAPP_E2E_UNITY_CLI_NO_SKILL=1`）。
      **既定は入れる**（Unity CLI 1.1.0 の既定に従う）。スイッチが指定されていればそちらが優先。
    #>
    param([switch]$Switch)
    if ($Switch) { return $true }
    return ($env:UAPP_E2E_UNITY_CLI_NO_SKILL -eq "1")
}

function Get-UappPipelineInstallArgs {
    <#
      .SYNOPSIS
      `unity pipeline install` の引数（グローバル引数・`--format`・`--no-banner` は含めない）。
      `-NoSkill` のときだけ、Unity CLI が 1.1.0 以上なら `--no-skill` を足す
      （1.1.0 から pipeline install がエージェントスキルも入れる。**既定は CLI の既定どおり入れる**）。

      .NOTES
      版が読めない（$null）・1.1.0 未満・プレリリースは付けない（古い CLI は知らないオプションで失敗しうる。1.1.0 未満はスキルを入れない）。
      判定は `-ge 0` に固定する（`Compare-UappPipelineVersion` は読めないと $null を返す）。
      パスは素のまま返す（`Start-Process` へ渡すときだけ呼び手が引用する）。
    #>
    param([string]$ProjectDir, [string]$CliVersion, [switch]$NoSkill, [string]$Version)
    $a = @("pipeline", "install", "--project-path", $ProjectDir)
    # -Version は manifest に pipeline が無いときだけ呼び手が渡す（入っているときに付けると上書きする。
    # 無いときに付けないと CLI が最新を入れ、6000.3.10 以前では Safe Mode で止まる。docs/design/pipeline-1.2-cli-1.4.md の方針 3）
    if ($Version) { $a += @("--version", $Version) }
    if ($NoSkill) {
        $c = if ($CliVersion) { Compare-UappPipelineVersion $CliVersion.Trim() "1.1.0" } else { $null }
        if ($null -ne $c -and $c -ge 0) { $a += "--no-skill" }
    }
    return $a   # 要素は常に 4 つ以上なので素の配列で返す（`,` で包むと @() を通したとき二重の配列になる）
}

function Get-UappPipelineInstallVersion([string]$ProjectDir) {
    # `pipeline install` に渡す版。manifest に com.unity.pipeline が無い（none）ときだけ、この Unity の版でキットが入れる版。
    # ある・判定できない（unknown）ときは $null（付けない＝上書きの危険を取らない）
    $s = Get-UappPipelinePackageState -ManifestPath (Join-UappPath $ProjectDir "Packages/manifest.json")
    if ($s.State -eq "none") { return (Get-UappKitPipelineVersion -ProjectDir $ProjectDir) }
    return $null
}

function Get-UappCliBlockedDialog {
    <#
      .SYNOPSIS
      `unity status --format json` の応答（ConvertFrom-UappCliJson の結果）が「ダイアログで止まっている」と言っているなら、
      題名の配列（空の題名を含む）を返す。言っていなければ $null。

      .NOTES
      信号は 2 つ（docs/design/pipeline-1.2-cli-1.4.md の方針 7）: `data.instances[*].blockedBy.reason` が `dialog`（Windows・mac の CLI 1.4.0 で実測）/
      `errors[*].code` が `STATUS_BLOCKED_BY_DIALOG` で始まる（mac は `STATUS_BLOCKED_BY_DIALOG`・Windows の Safe Mode は `STATUS_BLOCKED_BY_DIALOG_SAFE_MODE`）。判定にメッセージは使わない（訳される）。
      **mac のアラートは題名が無い**ので空文字が入りうる（題名で分岐しない）。
    #>
    param($Json)
    if (-not $Json) { return $null }
    $titles = [System.Collections.Generic.List[string]]::new()
    $hit = $false
    $insts = @()
    try { if ($Json.data -and $Json.data.instances) { $insts = @($Json.data.instances) } } catch { }
    foreach ($i in $insts) {
        $b = $i.blockedBy
        if ($b -and "$($b.reason)" -ceq "dialog") {
            $hit = $true
            foreach ($d in @($b.dialogs)) { if ($null -ne $d) { $titles.Add("$($d.title)") } }
        }
    }
    try { foreach ($e in @($Json.errors)) { if ($e -and "$($e.code)".StartsWith("STATUS_BLOCKED_BY_DIALOG", [System.StringComparison]::Ordinal)) { $hit = $true } } } catch { }
    if (-not $hit) { return $null }
    return ,([string[]]$titles.ToArray())   # 題名が 0 件でも「止まっている」を伝えるため空の配列を返す（$null と区別）
}

function Step-UappBlockedDialog {
    <#
      .SYNOPSIS
      接続待ちの 1 回ぶんの `unity status` を数え、止めるべきならメッセージを返す（止めないなら $null）。
      **最初の観測から 20 秒以上・3 回続けて**「ダイアログで止まっている」と報告されたら止める（間に報告の無い回があれば数え直す）。
      run-e2e と run-unity-tests の接続待ち 3 本が使う（docs/design/pipeline-1.2-cli-1.4.md の方針 7）。

      .NOTES
      -State は呼び手が持つハッシュテーブル（@{}。Streak・FirstAt・Stop をここに覚える）。-NowSeconds は試験用（既定は壁時計）。
      止めてよいか（OS × CLI の版）は最初に止める条件がそろったときに 1 回だけ決める。Windows は CLI を起動しない（版を問わず止める）
    #>
    param([Parameter(Mandatory)][hashtable]$State, $Status, [scriptblock]$GetCliVersion, [string]$ProjectDir, [double]$NowSeconds = -1)
    $now = if ($NowSeconds -ge 0) { $NowSeconds } else { [System.Diagnostics.Stopwatch]::GetTimestamp() / [double][System.Diagnostics.Stopwatch]::Frequency }
    $json = if ($Status) { $Status.Json } else { $null }
    $titles = Get-UappCliBlockedDialog $json
    if ($null -eq $titles) { $State.Streak = 0; $State.FirstAt = $null; return $null }
    $State.Streak = [int]$State.Streak + 1
    if ($null -eq $State.FirstAt) { $State.FirstAt = $now }
    if ($State.Streak -lt 3 -or ($now - [double]$State.FirstAt) -lt 20) { return $null }
    if ($null -eq $State.Stop) {
        $State.Stop = if (Test-UappWindows) { $true } else { Test-UappStopOnBlockedDialog $(if ($GetCliVersion) { & $GetCliVersion } else { $null }) }
    }
    if ($State.Stop) { return (Format-UappBlockedDialogMessage $titles $ProjectDir $json) }
    return $null
}

function Test-UappStopOnBlockedDialog([AllowNull()][string]$CliVersion) {
    # ダイアログの観測で接続待ちを止めてよいか。Windows は版を問わない。mac / Linux は CLI 1.4.0 以上だけ
    # （1.2〜1.3 の mac は初回インポートの進捗ウィンドウをダイアログと誤報告しうる＝CLI 1.4.0 の変更履歴）。版が読めなければ止めない
    if (Test-UappWindows) { return $true }
    if (-not $CliVersion) { return $false }
    $c = Compare-UappPipelineVersion $CliVersion.Trim() "1.4.0"
    return ($null -ne $c -and $c -ge 0)
}

function Format-UappBlockedDialogMessage([string[]]$Titles, [string]$ProjectDir, $Json) {
    # `-not @("")` は真になる（要素 1 つの配列は要素で評価される）ので、件数で見る
    $t = if ($null -eq $Titles -or $Titles.Count -eq 0) { "（題名の報告なし）" }
         else { (@($Titles | ForEach-Object { if ($_) { "「$_」" } else { "題名なし（macOS のアラートは題名が無い）" } }) -join "・") }
    $log = Get-UappEditorLogPath
    # CLI の報告（errors の code と message）は観測としてそのまま添える（Windows の Safe Mode はコンパイルエラーの本文が入る。訳されている）
    $reported = @()
    try { foreach ($e in @($Json.errors)) { if ($e -and "$($e.code)") { $m = "$($e.message)"; if ($m.Length -gt 800) { $m = $m.Substring(0, 800) + " …" }; $reported += "$($e.code): $m" } } } catch { }
    $rep = if ($reported.Count -gt 0) { "`n  unity status の報告: " + ($reported -join " / ") } else { "" }
    return ("エディタがダイアログで止まっています（unity status の「ダイアログで止まっている」という報告を 20 秒以上・3 回続けて観測した）: $t。待っても進まないので止めました。" + $rep +
            "`n  候補（断定はしない）: ①コンパイルエラー（Enter Safe Mode?。com.unity.pipeline 1.2.0 × Unity 6000.3.10 以前もこの形）" +
            " ②API Updater やパッケージの確認 ③人の操作待ちの別のダイアログ。" +
            "`n  エディタの画面でダイアログを確かめ、$log を見てください（状態の確かめ方は unity-editor-status.ps1）。プロジェクト: $ProjectDir")
}

function ConvertFrom-UappCliJson {
    <#
      .SYNOPSIS
      Unity CLI の応答（`--format json`）を**標準出力だけから**読む。読めた JSON（オブジェクト）か $null を返す。

      .NOTES
      **標準エラーを連結して読まない**（docs/design/cli-stderr-json.md）。CLI beta.15 は Claude Code の中から呼ぶと
      標準エラーに `<claude-code-hint … />` の 1 行を出し（unity プラグインが入っていないとき）、初回の告知も標準エラーに出る。
      連結して読むと応答全体が JSON にならず、ready のエディタを「未接続」と判定していた。
      CLI は失敗のときも `success:false` の JSON を標準出力に出す（実測 4 通り）ので、標準エラーは判定に要らない
      （証跡・メッセージには呼び手が両方を残す）。**これは `cmd` 以外の呼び出しと、com.unity.pipeline 0.9.1 までの `cmd` の話**。
      0.10 の `cmd` は失敗で標準出力が空になり、文章が標準エラーにだけ出ることがある（ConvertFrom-UappCliCommandResponse が扱う）。
      「読めた」はオブジェクトのときだけ: 空・空白だけは ConvertFrom-Json が例外なしに $null を返し、
      `12` のようなスカラーは読めてしまうため。先頭の BOM は外す（付いていると例外になる）。
    #>
    param([AllowNull()][AllowEmptyString()][string]$Stdout)
    if ([string]::IsNullOrWhiteSpace($Stdout)) { return $null }
    # -NoEnumerate: 要素 1 つの配列 `[{…}]` が展開されてオブジェクトに化けないように
    try { $json = ConvertFrom-Json -InputObject $Stdout.TrimStart([char]0xFEFF) -NoEnumerate -ErrorAction Stop } catch { return $null }
    if ($json -is [System.Management.Automation.PSCustomObject]) { return $json }
    return $null
}

function ConvertFrom-UappCliCommandResponse {
    <#
      .SYNOPSIS
      `unity cmd … --format json` の応答を読み、**包みありの形**（success / command / data / errors / warnings）に揃えて返す。読めなければ $null。

      .NOTES
      **issue #88。** pipeline 0.10 × CLI 1.0.0-beta.16 では、エディタが返した結果から包みが外れて本体だけが返る
      （成功は本体＝旧い `data.result` と同じ・失敗は本体の `success:false` か、標準出力が空で標準エラーに文章）。
      CLI 自身のエラーと 0.9.1 以前は今までどおり包みつき。呼び手の `.success` / `.data.result…` / `.errors[].message` の
      読み方を変えずに済むよう、ここで 0.9.1 の包みの形に揃える。場合分けは docs/design/pipeline-0.10.md の表（番号はそれ）。
      **終了コードが 0 と分かっているときだけ成功にする**（取れない＝$null は成功にしない。偽の緑を作らない）。
      `unity status` など `cmd` でない呼び出しは ConvertFrom-UappCliJson で読む（包みは外れていない）。
    #>
    param([AllowNull()][AllowEmptyString()][string]$Stdout,
          [AllowNull()][AllowEmptyString()][string]$Stderr,
          $ExitCode)
    $out = "$Stdout".TrimStart([char]0xFEFF).Trim()
    $err = "$Stderr".Trim()
    $exit = $null
    if ($null -ne $ExitCode -and "$ExitCode" -match '^-?\d+$') { $exit = [int]"$ExitCode" }
    $exitCodeName = switch ($exit) { 13 { "REMOTE_COMMAND_NOT_FOUND" } 17 { "EDITOR_BUSY" } 18 { "EDITOR_BLOCKED_BY_DIALOG" } 102 { "EDITOR_BUSY" } default { "COMMAND_FAILED" } }
    $fail = {
        param([string]$code, [string]$message)
        [pscustomobject]@{ success = $false; command = "command"; data = $null
                           errors = @([pscustomobject]@{ code = $code; message = $message }); warnings = @() }
    }

    $parsed = $null; $parsedOk = $false
    if ($out) {
        # 1 行に 1 つの JSON（NDJSON）や JSON でない行は読まない（表の 9・10）
        try { $parsed = ConvertFrom-Json -InputObject $out -NoEnumerate -ErrorAction Stop; $parsedOk = $true } catch { return $null }
    }

    if ($parsedOk -and $parsed -is [System.Management.Automation.PSCustomObject]) {
        $names = @($parsed.PSObject.Properties.Name)
        # 1. 包みあり（0.9.1 以前・CLI 自身のエラー）。success / command / data / errors をすべて持ち、command が "command"
        if (($names -ccontains "success") -and ($names -ccontains "command") -and ($names -ccontains "data") -and
            ($names -ccontains "errors") -and ("$($parsed.command)" -ceq "command")) {
            return $parsed
        }
        # 2. 包みの無い失敗の本体（success:false、または空でない error を持つ）
        $bodyError = if ($names -ccontains "error") { "$($parsed.error)".Trim() } else { "" }
        if ((($names -ccontains "success") -and $parsed.success -eq $false) -or $bodyError) {
            $code = if (($names -ccontains "errorCode") -and "$($parsed.errorCode)".Trim()) { "$($parsed.errorCode)" } else { $exitCodeName }
            $parts = @(foreach ($k in @("error", "errorDetails", "message")) { if (($names -ccontains $k) -and "$($parsed.$k)".Trim()) { "$($parsed.$k)" } })
            $msg = if ($parts.Count -gt 0) { $parts -join "`n " } elseif ($err) { $err } else { $out }
            return (& $fail $code $msg)
        }
    }

    if ($parsedOk) {
        if ($null -eq $exit) { return $null }                                 # 8b. 終了コードが分からない
        if ($exit -eq 0) {                                                    # 3・5. 成功（本体・文字列・null など）
            return [pscustomobject]@{ success = $true; command = "command"
                                      data = [pscustomobject]@{ result = $parsed }; errors = @(); warnings = @() }
        }
        return (& $fail $exitCodeName $(if ($err) { $err } else { $out }))  # 4・6. 終了コードが 0 でない
    }

    # 標準出力が空
    if ($null -eq $exit -or $exit -eq 0) { return $null }                    # 8・8b
    return (& $fail $exitCodeName $err)                                       # 7. 標準エラーの文章だけ
}

function Split-UappNativeOutput {
    <#
      .SYNOPSIS
      `& $exe … 2>&1` の出力をパイプで受け、@{ Stdout; Stderr }（どちらも文字列。入力 0 件なら空文字）に分ける。

      .NOTES
      **引数は型なしで受ける**（`[string]` だと束縛の時点で ErrorRecord が文字列に変わり、標準エラーの行も Stdout に入る）。
      順序は各ストリームの中だけ保つ（標準出力と標準エラーの間の順序は受け取った時点で保証されない）。
      復号はパイプを流れる時点で起きるので、呼び手は `[Console]::OutputEncoding` を切り替えた範囲の中でここまで通す。
    #>
    param([Parameter(ValueFromPipeline)]$InputObject)
    begin {
        $out = [System.Collections.Generic.List[string]]::new()
        $err = [System.Collections.Generic.List[string]]::new()
    }
    process {
        if ($null -eq $InputObject) { return }
        if ($InputObject -is [System.Management.Automation.ErrorRecord]) { $err.Add($InputObject.ToString()) }
        else { $out.Add("$InputObject") }
    }
    end { @{ Stdout = ($out -join "`n"); Stderr = ($err -join "`n") } }
}

function Get-UappUnityCliErrorClass {
    <#
      .SYNOPSIS
      Unity CLI の失敗応答を **transient（待てば直る）/ permanent（待っても直らないと分かっている）/
      unknown（分類できない）** に分ける。@{ Class; Reason; Detail } を返す。

      .NOTES
      **issue #38。「待てば直るか」を `timeout` の文字列一致だけで判定していたため、
      `Network error: An error occurred while sending the request.` が「即失敗」に落ちていた**
      （導入先で 3 回連続の失敗。v0.1.11 から同じ実装で、接続が速くなって踏むようになった）。

      判定は**構造化されたエラーの message だけ**で行う（`errors[].message`）。
      生出力には `--timeout` の用法説明などが混ざるので、版差で出たヘルプを「待てば直る」と
      誤読すると、すぐ落ちるべき失敗を延々と待つことになる。
      `errors[].code` は**照合には使っていない** — 観測できているのが汎用の `COMMAND_FAILED`
      だけで、message より細かい区別を与えないため。`Reason` に載せて記録には残す。

      **transient 以外は即失敗させる**（fail-fast を保つ）。「待っても直らないものだけを列挙して
      残りを待つ」逆向きの設計は採らない ― 未知のエラーで待ち時間いっぱい待つことになる。
      **そのかわり transient 以外は必ず原文を証跡へ残す**（呼び出し側の責務）。
      導入先が issue #38 を報告できたのは失敗メッセージに `Network error` がそのまま
      出ていたからで、丸めていたら報告が上がってこなかった。**分類は足すが原文は捨てない**。
      なおこの型は JSON として正しく解釈できるので、「JSON にできなかった応答を残す」
      仕掛けだけでは捕まらない（導入先で実際に証跡が残っていなかった）。

      **`permanent` は「メッセージを変えるため」だけに在る**（挙動は unknown と同じ即失敗＋証跡）。
      レビューで **`permanent` に推測で語を足すと、実物を見ていないエラーの証跡を先回りで
      黙らせるうえ、一過性エラーに同じ語が紛れ込むと待ちを殺す**ことが実験で示された
      （`Pipeline package installed` という案内文が一文付くだけで transient が反転し、
      6 秒で「版が違う」誤診に化ける A/B を確認）。よって**実際に観測した文言だけ**を入れる。

      **`No Pipeline instance found` は transient**（起動直後の 26 秒間、導入先の実測で
      329 回中 328 回これが返り、その後 成功した＝待てば直った）。**ドメインリロード中も同じ
      応答になる**と見られ、ここを permanent にすると **`Network error` で待ちに入った直後、
      次の 1 手で自分の分類に殺される**（レビュー指摘。#38 が想定する機序そのものを潰す）。
      **死んだエディタを待ち続けないための歯止めは、呼び出し側のプロセス生存確認**が持つ
      （このプロセスの有無はドメインリロードでは変わらない＝リロードと死亡を区別できる）。

      **文言がローカライズされるかは環境で割れる**（同じ ja-JP でも）。
      こちらの実測では日本語になった（`要求の送信中にエラーが発生しました。` /
      `対象のコンピューターによって拒否されたため、接続できませんでした。`）が、
      **導入先の ja-JP Windows では `An error occurred while sending the request.` と
      英語のまま**返っている（v0.1.13 の受け入れで実測）。
      こちらの測定は **PowerShell 自身が投げた .NET 例外**、導入先のは
      **Unity CLI が返した文言**という違いがある（**どちらの経路が出したかで変わる**。
      CLI 側のカルチャ設定やサテライトアセンブリの有無が疑わしいが**未確認**）。
      → **接頭辞 `Network error:` と .NET の定型文の両方を残す** ―
      **片方だけならどちらかの環境で必ず落ちる**。接頭辞は広すぎると分かっていて残している。
      取りこぼしたものは unknown として原文が証跡に残るので、**見てから列挙に足す**
      （推測で足さない）。
    #>
    param($Parsed)

    # 層（uapp-pipeline.ps1）が終了コードで分類済みのもの（1.0 の rc 17＝コンパイル中・リロード中）は待てば直る
    if ($Parsed -and $Parsed.PSObject.Properties["Error"] -and $Parsed.Error -and $Parsed.Error.Class -eq "transient") {
        return @{ Class = "transient"; Reason = "pipeline がコンパイル中・リロード中（終了コード）"; Detail = "$($Parsed.Error.Message)" }
    }
    if (-not $Parsed -or -not $Parsed.errors) {
        return @{ Class = "unknown"; Reason = "構造化されたエラーが無い"; Detail = "" }
    }
    $messages = @($Parsed.errors | ForEach-Object { "$($_.message)" })
    $codes    = @($Parsed.errors | ForEach-Object { "$($_.code)" } | Where-Object { $_ })
    $detail   = ($messages -join " / ")

    # 過渡的（＝待てば直る）。**「起動直後だけ」を前提にしない** ―
    # 導入先が踏んだのは接続成立後で、呼び出しの最中にドメインリロードでサーバが落ちた
    # 経路と見られる（`An error occurred while sending the request.` は .NET の
    # 「送信中に接続が切れた」定型文で、「まだ開いていない」ではない）。**これは推定**
    $transient = @(
        "timed out",
        "timeout",
        "An error occurred while sending the request",   # .NET HttpClient の定型文（報告された実物）
        "response ended prematurely",                    # サーバがレスポンス途中で消えた＝リロードの症状
        "was canceled",
        "connection refused",
        "actively refused",
        "connection was closed",
        "transport connection",
        "No Pipeline instance found",                    # 起動直後・リロード中（上の .NOTES 参照）
        "Pipeline インスタンスが見つかりません",           # 同じ応答の日本語（CLI 1.0.0-beta.16・リロード中の実物。code は EDITOR_NOT_RUNNING。docs/design/pipeline-0.10.md）
        # **Pipeline サーバー自身が「まだ受けられない」と言っている状態**（issue #52。実物）:
        #   Pipeline server returned 503 Service Unavailable: Server Busy. The Editor is still
        #   settling after startup (importing assets / compiling scripts), so main-thread commands
        #   are not serviceable yet. Retry shortly, or poll /api/status until it reports 'ready'.
        # **素の "503" では照合しない。** プロキシ配下では**プロキシが 503 を返す**（下の
        # Get-UappUnityCliGlobalArgs の .NOTES）。あちらは `--proxy-disable` を付けるまで
        # 直らない＝**待っても無駄**なので、503 だけを鍵にすると設定ミスを延々と待つことになる。
        # **この 503 は下の AND 判定で見る**（ここへ足すと片方の語だけで通ってしまう）
        "Network error"                                  # Unity CLI の接頭辞。**広すぎるが、
                                                         # 定型文が訳される環境ではこれだけが網**
                                                         # （訳されるかは環境で割れる。上の .NOTES）
    )
    # **Pipeline が「起動直後でまだ受けられない」と言っている 503**（issue #52。実物）:
    #   Pipeline server returned 503 Service Unavailable: Server Busy. The Editor is still
    #   settling after startup (importing assets / compiling scripts), so main-thread commands
    #   are not serviceable yet. Retry shortly, or poll /api/status until it reports 'ready'.
    #
    # **2 語が「同じ 1 通の中に両方ある」ことを条件にする**（AND）。理由は 2 つ:
    #   ①`Server Busy` は一般的な語で、**プロキシが返す恒久的な 503 にも入りうる**。
    #     片方だけで transient にすると、`--proxy-disable` を付けるまで直らない失敗を
    #     既定 600 秒×コマンド数ぶん待つ（この境界がこの追加の主目的）
    #   ②下の OR 判定は**全 message を連結した文字列**を見るので、
    #     `Parameter Validation Failed` と別メッセージの `Server Busy` が混ざると
    #     **transient が permanent を覆う**（codex レビューの指摘。直接評価で再現）
    # 文言が変われば unknown として原文が証跡に残るので、**見てから足す**（この関数の原則）
    #
    # **code `EDITOR_BUSY` だけは code で見る**（code を照合に使わない方針の例外。docs/design/pipeline-0.10.md）。
    # pipeline 0.10 × CLI 1.0.0-beta.16 では起動直後の断りが見出しの無い本文だけになり、上の 2 語の AND に当たらない見込み
    # （pipeline のソースの読み）。code は CLI の変更履歴に記載がある（終了コード 17 = EDITOR_BUSY / 18 = EDITOR_BLOCKED_BY_DIALOG）。
    # 0.10 の包みの無い応答では ConvertFrom-UappCliCommandResponse が終了コード 17 / 102 からこの code を付ける。
    # **`EDITOR_BLOCKED_BY_DIALOG` は transient にしない**（ダイアログは待っても閉じない）。**17・18・102 の実物は未観測**
    if ($codes -ccontains "EDITOR_BUSY") {
        return @{ Class = "transient"; Reason = "transient: EDITOR_BUSY（エディタが読み込み・コンパイル中）"; Detail = $detail }
    }
    foreach ($m in $messages) {
        if (($m -like "*Server Busy*") -and ($m -like "*still settling after startup*")) {
            return @{ Class  = "transient"
                      Reason = "transient: Pipeline が起動直後で受け付けない（503 Server Busy / still settling）"
                      Detail = $detail }
        }
    }

    foreach ($pat in $transient) {
        if ($detail -like "*$pat*") {
            return @{ Class = "transient"; Reason = "transient: $pat"; Detail = $detail }
        }
    }

    # **実際に観測した文言だけ**。`Parameter Validation Failed` は
    # pipeline 0.4 で eval の code が必須の名前付き引数になり位置引数の呼び出しが全滅した
    # ときの実物（run-e2e.ps1 の版差プローブのコメントに記録がある）
    $permanent = @(
        "Parameter Validation Failed"
    )
    foreach ($pat in $permanent) {
        if ($detail -like "*$pat*") {
            return @{ Class = "permanent"; Reason = "permanent: $pat"; Detail = $detail }
        }
    }

    $codeNote = if ($codes.Count) { "（code: $($codes -join ',')）" } else { "" }
    return @{ Class = "unknown"; Reason = "未知のエラー文$codeNote"; Detail = $detail }
}

function Get-UappUnityCliGlobalArgs {
    <#
      .SYNOPSIS
      Unity CLI へ毎回渡す**グローバル引数**（サブコマンドより前に置く）を組み立てる。
      有効化されていなければ空配列を返す。

      .NOTES
      **プロキシ配下では `-Editor` 系が一切動かないこと**がある。CLI が localhost 宛ての
      Pipeline 通信までプロキシへ流し、プロキシが 503 を返すため `unity status` が
      `unreachable` になる（ブリッジ側は健全で、`curl` に Bearer トークンを付ければ 200 が返る）。
      **CLI が受け付けるバイパス指定はどれも効かない** — `NO_PROXY` / `no_proxy` /
      `UNITY_NOPROXY` / `unity config proxy --bypass`（保存設定は環境変数に負ける。
      優先順位はコマンドライン引数 > 環境変数 > 保存設定 > OS 設定）。
      **効くのは CLI 公式の `--proxy-disable` だけ**（0.1.0-beta.6 で追加。
      「1 回の呼び出しについてプロキシ設定をバイパスする」オプション）。
      いずれも mac（1.0.0-beta.3）で陽性対照つきに実測（2026-08-03）。

      **既定では何も足さない。** プロキシを黙って無効化すると、認証やダウンロードが
      通らない環境で原因の分からない失敗になるため、使う側が明示的に有効化する。
    #>
    param([switch]$ProxyDisable)
    $cliArgs = @()
    if ($ProxyDisable) { $cliArgs += "--proxy-disable" }
    return ,$cliArgs   # 空配列がスカラーへ潰れないようにカンマ演算子で包む
}

function Resolve-UappUnityCliProxyDisable {
    <#
      .SYNOPSIS
      `--proxy-disable` を付けるかを、スイッチと環境変数から決める。

      .NOTES
      スクリプトは 1 回の作業で複数本（run-e2e → run-unity-tests 等）呼ばれるので、
      **環境変数 `UAPP_E2E_UNITY_CLI_PROXY_DISABLE=1` で一度に効かせられる**ようにしてある。
      スイッチが指定されていればそちらが優先。
    #>
    param([switch]$Switch)
    if ($Switch) { return $true }
    return ($env:UAPP_E2E_UNITY_CLI_PROXY_DISABLE -eq "1")
}

function Get-UappCommandPath {
    <#
      .SYNOPSIS
      PATH 上の**実行ファイル**の絶対パス（無ければ $null）。

      .NOTES
      **`-CommandType Application` に限定する**。素の `Get-Command` は関数・エイリアス・
      モジュールのコマンドも拾い、`.Source` が実行ファイルではなくモジュール名になる
      （それを `Start-Process -FilePath` に渡すと即失敗する）。`adb` を関数やエイリアスで
      包んでいる利用者は珍しくないので、存在判定にも同じ限定を使うこと。
    #>
    param([Parameter(Mandatory)][string]$Name)
    $cmd = @(Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-UappPython {
    <#
      .SYNOPSIS
      Python の実行ファイル（`python` → `python3` の順）。見つからなければ $null。

      .NOTES
      **mac は `python` が無い構成が普通**（Homebrew は `python3` だけを入れる）。
      裸で `python` を呼ぶと「見つからない」で止まるので、必ずここで解決してから呼ぶ。
    #>
    foreach ($name in @("python", "python3")) {
        $path = Get-UappCommandPath $name
        if ($path) { return $path }
    }
    return $null
}

function Get-UappAndroidSdkRoot {
    <#
      .SYNOPSIS
      Android SDK の場所（最初に見つかった候補）。無ければ $null。
      **ツールを探すときは Get-UappAndroidTool を使う**（候補を順に見るため）。
    #>
    $roots = @(Get-UappAndroidSdkRoots)
    if ($roots.Count -gt 0) { return $roots[0] }
    return $null
}

function Get-UappAndroidSdkRoots {
    <#
      .SYNOPSIS
      Android SDK の候補を優先順に列挙する（実在するものだけ）。
      ANDROID_HOME → ANDROID_SDK_ROOT → OS 既定。

      .NOTES
      **存在確認で例外を出さない**（呼び出し元は $ErrorActionPreference = "Stop"）。
      切断されたドライブや権限の無いディレクトリが先頭候補にあると、
      そこで列挙全体が止まり、後ろにある使える SDK に辿り着けなくなる。
    #>
    $roots = @()
    foreach ($v in @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT)) {
        if ($v -and (Test-Path -LiteralPath $v -ErrorAction SilentlyContinue) -and ($roots -notcontains $v)) { $roots += $v }
    }
    $default = if (Test-UappWindows) { Join-UappPath $env:LOCALAPPDATA "Android/Sdk" }
               else { Join-UappPath $HOME "Library/Android/sdk" }
    if ($default -and (Test-Path -LiteralPath $default -ErrorAction SilentlyContinue) -and ($roots -notcontains $default)) { $roots += $default }
    return $roots
}

function Get-UappAndroidTool {
    <#
      .SYNOPSIS
      SDK 同梱ツールの実体パス（emulator / adb）。見つからなければ $null。

      .NOTES
      **候補ルートを順に見る**。「ANDROID_HOME は古い SDK で platform-tools が無い／
      ANDROID_SDK_ROOT に現行 SDK がある」という環境で、使える adb があるのに
      「見つからない」で止めないため（最初の候補で確定すると実際に止まる）。
    #>
    param([Parameter(Mandatory)][ValidateSet("emulator", "adb")][string]$Name)
    $sub = if ($Name -eq "adb") { "platform-tools" } else { "emulator" }
    $exe = if (Test-UappWindows) { "$Name.exe" } else { $Name }
    foreach ($sdk in (Get-UappAndroidSdkRoots)) {
        $candidate = Join-UappPath $sdk $sub $exe
        if (Test-Path -LiteralPath $candidate -ErrorAction SilentlyContinue) { return $candidate }
    }
    return $null
}

function Get-UappUnityBundledAndroidTool {
    <#
      .SYNOPSIS
      Unity 本体に同梱された Android SDK のツール（adb / emulator）の実体パス。無ければ $null。

      .NOTES
      配置は OS で違う: Windows は `<Editor>\Data\PlaybackEngines\AndroidPlayer\SDK`、
      mac は `Unity.app/Contents/PlaybackEngines/AndroidPlayer/SDK`。$UnityPath は
      Resolve-UappEditor が返す実体（`Unity.exe` / `Unity.app/Contents/MacOS/Unity`）。
      **ビルドだけの環境**（PATH にも ANDROID_* にも adb が無い）で、エミュレーターの稼働判定に使う。
    #>
    param([Parameter(Mandatory)][string]$UnityPath,
          [Parameter(Mandatory)][ValidateSet("emulator", "adb")][string]$Name)
    $sub = if ($Name -eq "adb") { "platform-tools" } else { "emulator" }
    $exe = if (Test-UappWindows) { "$Name.exe" } else { $Name }
    $base = if (Test-UappWindows) { Join-UappPath (Split-Path $UnityPath -Parent) "Data" }
            else { Split-Path (Split-Path $UnityPath -Parent) -Parent }   # …/Contents
    $candidate = Join-UappPath $base "PlaybackEngines" "AndroidPlayer" "SDK" $sub $exe
    if (Test-Path -LiteralPath $candidate -ErrorAction SilentlyContinue) { return $candidate }
    return $null
}

function Get-UappEmulatorProcess {
    <#
      .SYNOPSIS
      Android エミュレーターの実体プロセス（qemu-system-*）を列挙する（Id / Name）。

      .NOTES
      `emulator(.exe)` は起動ラッパーで、実体は `qemu-system-x86_64` / `qemu-system-aarch64`。
      **列挙できないときは例外にする**（空配列を返すと呼び出し側が「動いていない」と解釈し、
      ビルド開始ガードが fail-open になる。Get-UappUnityProcess と同じ理由）。
    #>
    $result = @()
    if (Test-UappWindows) {
        # **ワイルドカード指定なら該当なしはエラーにならない**ので、-ErrorAction Stop で
        # 「列挙そのものの失敗」だけを例外にできる（SilentlyContinue だと失敗が 0 件に化ける）
        foreach ($p in @(Get-Process -Name "qemu-system*" -ErrorAction Stop)) {
            $result += [pscustomobject]@{ Id = [int]$p.Id; Name = $p.ProcessName }
        }
        return $result
    }
    $psExe = Get-UappCommandPath "ps"
    if (-not $psExe) {
        throw [System.InvalidOperationException]::new(
            "ps コマンドが見つからないためエミュレーターのプロセスを列挙できません")
    }
    # **`comm=`（引数を含まない実行ファイル）で判定する**。`command=` の先頭トークンで見ると、
    # 実行ファイルのパスに空白がある（`/Volumes/Android SDK/…/qemu-system-aarch64`）とき
    # 稼働中を捨てて none に化ける（codex レビューが模擬出力で再現）
    $psLines = @(& $psExe -axww -o "pid=,comm=" 2>$null)
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new(
            "ps が失敗しました（終了コード $LASTEXITCODE）。エミュレーターのプロセスを列挙できていません")
    }
    return @(Select-UappQemuProcess -Lines $psLines)
}

function Select-UappQemuProcess {
    <#
      .SYNOPSIS
      `ps -o pid=,comm=` の行から qemu-system-* を選ぶ（Id / Name）。Windows でも対照を取れるよう分離してある。

      .NOTES
      `comm` は実行ファイルのパスだけで引数を含まないので、**パスに空白があってもよい**（行末までが実行ファイル）。
      引数の中の `qemu-system-…`（ログを tail しているだけ等）には当たらない。
      Linux の `comm` は 15 文字に切り詰められる（`qemu-system-x86`）ので、接頭辞で見る。
    #>
    param([string[]]$Lines)
    $result = @()
    foreach ($line in @($Lines)) {
        if ($line -notmatch '^\s*(\d+)\s+(.+?)\s*$') { continue }
        $procId = [int]$Matches[1]
        $comm = $Matches[2]
        if ($comm -notmatch '(^|/)(qemu-system[^/]*)$') { continue }
        $result += [pscustomobject]@{ Id = $procId; Name = $Matches[2] }
    }
    return $result
}

function Invoke-UappAdb {
    <#
      .SYNOPSIS
      adb を**期限つき**で実行し、@{ TimedOut; ExitCode; Lines } を返す。超過したら kill する。

      .NOTES
      `adb devices` / `emu kill` / `kill-server` を同期で呼ぶと、**adb server が接続を受け付けたまま
      応答を返さないとき関数から戻らず**、unknown の返却にも停止待ちの期限判定にも届かない
      （codex レビュー。「接続だけ成立して応答が返らない相手に無言」型 ― `BridgeClient.connect()` と同じ）。
      期限超過は「失敗」として呼び出し側が unknown / 停止未確認に倒す。
      **`$p.Handle` に先に触る**（触らないと WaitForExit 後の ExitCode が null になる PowerShell の癖）。

      期限は呼び出しの性質で決める（2026-09-12・run-e2e の移行時に決めた目安。短い期限で一括移行しない）:
        即応（devices / forward / settings / logcat -c / df）= 20 秒 /
        接続待ち（wait-for-device）・起動待ち（am start -W）= 120 秒 /
        転送（install）= 600 秒 / 証跡（logcat -d）= 60 秒。
      **超過は「応答が無かった」という観測**で、adb server が固まったのかデバイスが応答しないのかは
      この関数では分からない（呼び出し側も断定しない）。
      -StdOutFile を渡すと標準出力をそのファイルへ直接書く（logcat の証跡など。Lines は空）。
      ErrLines は標準エラー（adb install の失敗理由はこちらに出る）。

      **引数は ConvertTo-UappProcessArgument で 1 個ずつ引用してから渡す**（空白を含む APK パスが
      割れるため。2026-09-12 のレビューで実測）。**TimeoutSeconds は 1 秒以上・24 日未満**に丸める
      （0 は「期限なし」ではなく即 kill になり、大きすぎる値は WaitForExit の int オーバーフローで
      例外になる ― どちらも「制限を外すつもり」の入力が事故になる形）。
    #>
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [int]$TimeoutSeconds = 20,
        [string]$StdOutFile
    )
    if ($TimeoutSeconds -lt 1) {
        Write-Warning "Invoke-UappAdb: TimeoutSeconds=$TimeoutSeconds は使えません（0 以下は即 kill になる）。1 秒として続けます"
        $TimeoutSeconds = 1
    }
    $maxSeconds = 2000000   # WaitForExit(ms) が int を超えない範囲（約 23 日）
    if ($TimeoutSeconds -gt $maxSeconds) {
        Write-Warning "Invoke-UappAdb: TimeoutSeconds=$TimeoutSeconds は大きすぎます。$maxSeconds 秒として続けます"
        $TimeoutSeconds = $maxSeconds
    }
    $outFile = if ($StdOutFile) { $StdOutFile } else { [System.IO.Path]::GetTempFileName() }
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $AdbPath -ArgumentList (ConvertTo-UappProcessArgument $ArgumentList) -NoNewWindow -PassThru `
                           -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
            try { $p.Kill() } catch { }
            # **途中までの出力も返す**（期限超過の案内に「出力（途中まで）」と書くのに空だった）
            $partial = if ($StdOutFile) { @() } else { @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue) }
            $errLines = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue)
            return [pscustomobject]@{ TimedOut = $true; ExitCode = $null; Lines = $partial; ErrLines = $errLines }
        }
        $lines = if ($StdOutFile) { @() } else { @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue) }
        $errLines = @(Get-Content -LiteralPath $errFile -ErrorAction SilentlyContinue)
        return [pscustomobject]@{ TimedOut = $false; ExitCode = $p.ExitCode; Lines = $lines; ErrLines = $errLines }
    } finally {
        if (-not $StdOutFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-UappEmulatorState {
    <#
      .SYNOPSIS
      Android エミュレーターの稼働状態を **none / running / unknown の 3 値**で返す
      （State / Serials / ProcessIds / Reason）。

      .DESCRIPTION
      **ビルドを始めてよいのは State が none のときだけ**。unknown は「いない」ではない ―
      adb の失敗・未接続・プロセス列挙の失敗を「いない」に化けさせると、
      **見逃し経路**（adb server が落ちているだけで qemu は動いている等）で
      エミュレーターを動かしたままビルドを始めてしまう。

      信号は 2 つ（`adb devices` の `emulator-N` と、qemu-system-* プロセス）で、
      **どちらかが「いる」なら running / 両方が「いない」と言えて初めて none / それ以外は unknown**。
      adb だけだと、ブート中や adb が死んだ状態のエミュレーターを取りこぼす。

      .NOTES
      なぜ要るか: Unity ビルドはディスク律速で、動いているエミュレーターは同じ HDD の I/O と
      メモリを奪い、ゲスト側も system_server が ANR に落ちる（2026-09-08 / 09-11 に実測）。
      **`build-android.ps1`（手動ビルドの開始拒否）と `verify-all.ps1`（停止確認）の両方が
      この 1 つの判定を使う**。防げるのは「起動したままビルドを始める」事故だけで、
      ビルド途中の起動は防げない。
    #>
    param(
        [string]$AdbPath,    # 解決済みの adb（無ければ PATH → SDK → Unity 同梱 SDK の順に探す）
        [string]$UnityPath   # Unity 本体の実体。あれば同梱 SDK の adb も候補にする（ビルドだけの環境向け）
    )
    $reasons = @()
    $serials = @()
    $adbOk = $false
    $adbExe = $null
    if ($AdbPath) {
        if (Test-Path -LiteralPath $AdbPath -PathType Leaf) { $adbExe = $AdbPath }
        else { $reasons += "指定された adb が存在しない（$AdbPath）" }
    } else {
        $adbExe = Get-UappCommandPath "adb"
        if (-not $adbExe) { $adbExe = Get-UappAndroidTool -Name adb }
        if (-not $adbExe -and $UnityPath) { $adbExe = Get-UappUnityBundledAndroidTool -UnityPath $UnityPath -Name adb }
        if (-not $adbExe) {
            $reasons += "adb が見つからない（PATH・SDK の platform-tools・Unity 同梱 SDK のいずれにも無い）"
        }
    }
    if ($adbExe) {
        # **期限つき**（adb server が応答しないと関数から戻らず、unknown にも停止待ちの期限にも届かない）
        $r = Invoke-UappAdb -AdbPath $adbExe -ArgumentList @("devices") -TimeoutSeconds 20
        $lines = @($r.Lines | ForEach-Object { "$_" })
        if ($r.TimedOut) {
            $reasons += "adb devices が 20 秒以内に応答しない（adb server が固まっている可能性。adb kill-server を試す）"
        } elseif ($r.ExitCode -ne 0) {
            $reasons += "adb devices が終了コード $($r.ExitCode)"
        } elseif (-not @($lines | Where-Object { $_ -match '^List of devices attached' })) {
            $reasons += "adb devices の出力に見出し行が無い（" + (($lines | Select-Object -First 1) -join "") + "）"
        } else {
            $adbOk = $true
            $serials = @($lines | ForEach-Object { if ($_ -match '^(emulator-\d+)\s') { $Matches[1] } })
        }
    }
    $procs = $null
    try { $procs = @(Get-UappEmulatorProcess) }
    catch { $reasons += "エミュレーターのプロセスを列挙できない（$($_.Exception.Message)）" }
    $procIds = @(if ($null -ne $procs) { $procs | ForEach-Object { $_.Id } })
    $state = if ($serials.Count -gt 0 -or $procIds.Count -gt 0) { "running" }
             elseif ($adbOk -and $null -ne $procs) { "none" }
             else { "unknown" }
    return [pscustomobject]@{
        State      = $state
        Serials    = $serials
        ProcessIds = $procIds
        Reason     = ($reasons -join " / ")
    }
}

function Get-UappEditorLogPath {
    <#
      .SYNOPSIS
      Unity エディタのログの置き場（表示用の文字列）。**案内先を間違えると探しようがない**。
    #>
    if (Test-UappWindows) { return "%LOCALAPPDATA%\Unity\Editor\Editor.log" }
    return "~/Library/Logs/Unity/Editor.log"
}

function Initialize-UappAndroidPath {
    <#
      .SYNOPSIS
      `adb` が PATH に無ければ、SDK の platform-tools をこのプロセスの PATH へ前置する。
      追加したディレクトリを返す（何もしなければ $null）。

      .NOTES
      **狙いは子プロセスにも効かせること**。pytest（Python ドライバ）も裸の `adb` を呼ぶので、
      PowerShell 側だけ実体を解決しても Python 側は直らない。環境変数は子へ継承されるため、
      ここで PATH を補えば両方が同じ adb を使う。
      **既に PATH にあるときは何もしない**（利用者が選んだ adb を横取りしない）。
      mac は SDK を入れても platform-tools が PATH に入らないことが多く、ここが無いと
      デバイス経路の最初の adb 呼び出しで止まる。
    #>
    # **実行ファイルに限定して見る**。`adb` という関数やエイリアスが定義されているだけで
    # 「PATH にある」と誤認すると、SDK を足さないまま先へ進んで結局失敗する
    if (Get-UappCommandPath "adb") { return $null }
    $adb = Get-UappAndroidTool -Name adb
    if (-not $adb) { return $null }
    $dir = Split-Path $adb -Parent
    $env:PATH = $dir + [System.IO.Path]::PathSeparator + $env:PATH
    return $dir
}

function Get-UappUnityProcess {
    <#
      .SYNOPSIS
      マシン上の Unity エディタプロセスを列挙する（Id / CommandLine / MainWindowTitle）。

      .NOTES
      **コマンドラインの `-projectPath` が「どのプロジェクトか」を知る唯一の確実な信号**。
      取得方法が OS で違う:
        Windows … Get-CimInstance Win32_Process（Get-Process にコマンドラインは無い）
        macOS  … `ps -axo pid=,command=`（Win32_Process 相当は存在しない）
      **MainWindowTitle は Windows でしか埋まらない**（mac では常に空。ウィンドウタイトルを
      根拠にした推定は mac では効かないが、mac では ps から全プロセスの引数が取れるので
      -projectPath 側の信号で足りる想定）。
    #>
    $result = @()
    if (Test-UappWindows) {
        # **CIM を母集合にする**（pid とコマンドラインを一度に得られる）。
        # Get-Process を先に撮って後から CIM で突き合わせると、2 つのスナップショットの間に
        # **起動したプロセスを取りこぼし、終了したプロセスを「取得不可」として過剰に占有扱い**にする、
        # という非対称が出る。
        # **コマンドラインが取れなかったことは黙って捨てない**（どのプロジェクトのものか
        # 分からないまま無関係扱いにすると見落とし＝fail-open になる）。ウィンドウタイトル由来の
        # 推定は残したいので例外にはせず、`CommandLineAvailable = $false` を立てて
        # 呼び出し側が安全側へ倒せるようにする
        $cimProcs = $null
        try {
            $cimProcs = @(Get-CimInstance Win32_Process -Filter "Name='Unity.exe'" -ErrorAction Stop)
        } catch {
            Write-Warning ("Unity プロセスのコマンドラインを取得できませんでした（$($_.Exception.Message)）。" +
                           "どのプロジェクトのものか判定できません")
        }
        if ($null -ne $cimProcs) {
            foreach ($p in $cimProcs) {
                $procId = [int]$p.ProcessId
                # タイトルは best-effort（取れなくても判定は -projectPath 側で行う）
                $title = (Get-Process -Id $procId -ErrorAction SilentlyContinue).MainWindowTitle
                $result += [pscustomobject]@{
                    Id                   = $procId
                    CommandLine          = $p.CommandLine
                    MainWindowTitle      = $title
                    CommandLineAvailable = [bool]$p.CommandLine
                }
            }
            return $result
        }
        # CIM が丸ごと使えないときだけ Get-Process へ落ちる（全件「コマンドライン不明」）
        foreach ($p in @(Get-Process Unity -ErrorAction SilentlyContinue)) {
            $result += [pscustomobject]@{
                Id                   = [int]$p.Id
                CommandLine          = $null
                MainWindowTitle      = $p.MainWindowTitle
                CommandLineAvailable = $false
            }
        }
        return $result
    }
    # macOS / Linux: ps の出力からエディタ本体だけを拾う。
    # Unity Hub・パッケージマネージャ・自作ラッパーを巻き込まないよう、
    # 実行ファイルが Unity.app の中の Unity 本体であることを条件にする
    # **`ps` は実行ファイルとして解決してから呼ぶ**。PowerShell には `ps` という
    # `Get-Process` の別名があり（Unix では定義されない想定だが、環境によっては profile 等で
    # 定義されうる）、裸で呼ぶと `Get-Process` に `-axww` が渡って例外になる。
    # その例外を下の catch が握り潰すと、**「取得できなかった」が「0 件」に化ける**のが最悪で、
    # 起動途中のエディタを見落として二重起動ガードをすり抜ける
    # **列挙できないときは例外にする**（空配列を返すと呼び出し側が「Unity は動いていない」と
    # 解釈し、排他ガードが fail-open になる。mac はウィンドウタイトル信号が無く lockfile も
    # 弱いので、この経路が落ちると起動途中のエディタを丸ごと見落とす）
    $psExe = Get-UappCommandPath "ps"
    if (-not $psExe) {
        throw [System.InvalidOperationException]::new(
            "ps コマンドが見つからないため Unity プロセスを列挙できません")
    }
    try {
        # **`-ww` を必ず付ける**（幅制限を外す）。macOS の ps は既定でウィンドウ幅に切り詰め、
        # パイプ出力時の挙動は man に書かれていない。切られると **`-projectPath` が消えて**
        # 「どのプロジェクトのエディタか」が分からなくなり、検出漏れ（起動中を closed と誤報・
        # 二重起動ガードのすり抜け）になる。付けて困ることは無いので必ず付ける
        # **終了コードを見る**。ネイティブコマンドの失敗は例外にならないので、
        # catch では拾えず「0 件」に化ける（それがこの関数で一番危ない壊れ方）
        $psLines = @(& $psExe -axww -o "pid=,command=" 2>$null)
        if ($LASTEXITCODE -ne 0) {
            throw [System.InvalidOperationException]::new(
                "ps が失敗しました（終了コード $LASTEXITCODE）。Unity プロセスを列挙できていません")
        }
        foreach ($line in $psLines) {
            if ($line -notmatch '^\s*(\d+)\s+(.+)$') { continue }
            $procId = [int]$Matches[1]
            $cmd = $Matches[2]
            if ($cmd -notmatch 'Unity\.app/Contents/MacOS/Unity(\s|$)') { continue }
            $result += [pscustomobject]@{
                Id                   = $procId
                CommandLine          = $cmd
                MainWindowTitle      = $null   # mac では取得できない
                CommandLineAvailable = $true   # ps から取れている（取れないときは上で例外）
            }
        }
    } catch [System.InvalidOperationException] {
        throw   # 上で作った「列挙できない」はそのまま呼び出し側へ渡す
    } catch {
        # **握り潰したまま 0 件を返さない**（「取れなかった」と「居なかった」は別物）
        throw [System.InvalidOperationException]::new(
            "Unity プロセスの列挙に失敗しました（$($_.Exception.Message)）")
    }
    return $result
}

function Save-UappNativeOutput {
    <#
      .SYNOPSIS
      ネイティブコマンドの標準出力を**バイト列のまま**ファイルへ保存する。終了コードを返す。

      .NOTES
      **`>` でバイナリをリダイレクトしない**。PowerShell の版によっては、ネイティブコマンドの
      標準出力がテキストとして解釈され、**PNG が静かに壊れる**（失敗証跡は壊れて初めて困る）。
      ここでは標準出力ストリームを直接ファイルへコピーするので、版にも OS にも依存しない。

      **期限つき**（2026-09-12・レビュー 2 本の指摘）。この関数が使われるのは
      `adb exec-out screencap`＝**失敗時の証跡収集の 1 本目**で、そこは定義上「端末が重い / ANR」の
      場面。期限が無いと、後続の logcat に付けた期限へ一度も到達せず無言で止まる
      （**`&` で呼ばないので check-portability の adb 規則にも見えなかった**）。
      超過したら kill し、**途中まで書いたファイルは残す**（壊れた PNG も「壊れている」という観測）。
      戻り値は終了コードで、**超過したときは $null**（呼び手が区別できるように）。
    #>
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$OutFile,
        [int]$TimeoutSeconds = 30
    )
    if ($TimeoutSeconds -lt 1) { $TimeoutSeconds = 1 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }   # .NET が正しく引用する（自作の規則を使わない）
    $psi.RedirectStandardOutput = $true
    $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    $fs = [System.IO.File]::Create($OutFile)
    $timedOut = $false
    try {
        # **非同期でコピーして待つ**（同期の CopyTo だと、相手が応答しない間ずっと戻らない）
        $copy = $proc.StandardOutput.BaseStream.CopyToAsync($fs)
        if (-not $copy.Wait($TimeoutSeconds * 1000)) {
            $timedOut = $true
            try { $proc.Kill() } catch { }
            try { $null = $copy.Wait(5000) } catch { }   # kill でストリームが閉じ、コピーは終わる
        }
    } catch {
        $timedOut = $true
        try { $proc.Kill() } catch { }
    } finally {
        $fs.Dispose()
        if (-not $proc.WaitForExit(5000)) { try { $proc.Kill() } catch { } }
    }
    if ($timedOut) {
        Write-Warning "$([System.IO.Path]::GetFileName($Exe)) が $TimeoutSeconds 秒以内に返りませんでした（途中までを $OutFile に残しました）"
        return $null
    }
    return $proc.ExitCode
}

function Stop-UappProcessTree {
    <#
      .SYNOPSIS
      プロセスを**子孫ごと**強制終了する（ウォッチドッグの回収用）。

      .NOTES
      `Stop-Process` は子孫へ再帰しない。ラッパー（pwsh）だけ殺すと、その下で動く実処理
      （xcodebuild / pytest / Unity 等）が孤児化してポートやビルド出力を握り続ける（レビュー指摘）。
        Windows … taskkill /T /F（プロセスツリー終了の標準手段）
        Unix    … ps の親子表（pid,ppid）を辿って子孫を列挙し、子孫から順に SIGKILL
      列挙とキルの間に生まれた孫は取り逃す可能性があるが、ウォッチドッグの回収では
      「実処理の大半を確実に止める」ことが目的で、残骸は次回実行のガードが検出する。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)
    if (Test-UappWindows) {
        # **実体を解決して呼ぶ**（裸で呼ぶと同名の関数・エイリアスへ入りうる。ps で踏んだ型と同じ）。
        # 失敗を黙って正常終了にしない — ツリーが残ると、直したい孤児化がそのまま再発する
        $taskkill = Get-UappCommandPath "taskkill"
        if ($taskkill) {
            & $taskkill /PID $ProcessId /T /F 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { return }
            Write-Warning "taskkill /T が失敗しました（exit=$LASTEXITCODE）。単体 kill にフォールバックします（子孫が残る可能性）"
        } else {
            Write-Warning "taskkill が見つかりません。単体 kill にフォールバックします（子孫が残る可能性）"
        }
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
        return
    }
    $psExe = Get-UappCommandPath "ps"
    if (-not $psExe) {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
        return
    }
    $childrenOf = @{}
    foreach ($line in @(& $psExe -axo "pid=,ppid=" 2>$null)) {
        if ($line -match '^\s*(\d+)\s+(\d+)') {
            $parent = [int]$Matches[2]
            # `@($childrenOf[$parent]) + ...` は初回に `@($null)` を作って null 要素が混入する
            if (-not $childrenOf.ContainsKey($parent)) { $childrenOf[$parent] = @() }
            $childrenOf[$parent] += [int]$Matches[1]
        }
    }
    $all = @()
    $queue = @([int]$ProcessId)
    while ($queue.Count -gt 0) {
        $current = $queue[0]
        $queue = @($queue | Select-Object -Skip 1)
        $all += $current
        if ($childrenOf.ContainsKey($current)) { $queue += $childrenOf[$current] }
    }
    [array]::Reverse($all)   # 子孫から先に止める
    foreach ($procId in $all) { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue }
}

function Measure-UappKitTagRef {
    <#
      .SYNOPSIS
      `git ls-remote --tags` の出力行から、`refs/tags/v<版>` に当たる ref の数（0 か 1）を返す純関数。

      .NOTES
      **大小文字を区別する完全一致**（git の ref は大小文字を区別する。`V0.1.30` や `v0.1.300` を数えない）。
      注釈付きのタグは `refs/tags/v<版>^{}` の行も出るので、`^{}` を外して重複を数えない。
      `ls-remote` にパターンを渡すと git の側でも同じ絞り込みをする（二重の安全）。
      **検出力は合成した行の単体テストで見る** ― 実物の `ls-remote` を通すと、ここの比較を壊しても結果が変わらない
      （docs/design/release-no-post-publish-commits.md）。
    #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Lines, [Parameter(Mandatory)][string]$Version)
    $want = "refs/tags/v$Version"
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($line in @($Lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 2) { continue }
        $ref = $parts[1].Trim()
        if ($ref.EndsWith('^{}', [System.StringComparison]::Ordinal)) { $ref = $ref.Substring(0, $ref.Length - 3) }
        if ($ref -ceq $want) { [void]$found.Add($ref) }
    }
    return $found.Count
}

function Get-UappKitTagState {
    <#
      .SYNOPSIS
      公開リポにタグ `v<版>` があるか（＝その版が公開済みか）を返す。@{ State = present | absent | unknown; Url; Detail }。

      .NOTES
      **開発用**（package-kit / publish-kit が使う。導入先は使わない。置き場が配布物しか無いのでここにある）。
      URL は -KitRepoUrl → クローン（-KitRepo）の origin → 既定（公開リポ）の順。
      **期限つき・対話のプロンプトなし**で `git ls-remote` を叩く。GitHub は存在しないリポにも認証を求めるので、
      プロンプトを無効にしないと Git Credential Manager の画面や SSH のホスト鍵の確認で止まりうる
      （adb の無期限待ちと同じ型）。環境変数は**子プロセスにだけ渡す**（呼び手のプロセスに残さない）。
      期限を超えたら `Stop-UappProcessTree` でツリーごと止める（https では git-remote-https が孫になる）。
      確かめられないときは unknown を返す。**unknown をどう扱うかは呼び手が決める**
      （publish-kit は止める＝公開の最後の門 / package-kit は出力先に zip が無ければ警告して進む）。
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$KitRepo,
        [string]$KitRepoUrl,
        [int]$TimeoutSeconds = 30
    )
    $git = Get-UappCommandPath "git"
    $url = $KitRepoUrl
    $hasRepo = [bool]($KitRepo -and (Test-Path -LiteralPath (Join-UappPath $KitRepo ".git")))
    if (-not $url -and $git -and $hasRepo) {
        $u = & $git -C $KitRepo remote get-url origin 2>$null
        if ($LASTEXITCODE -eq 0 -and $u) { $url = "$u".Trim() }
    }
    if (-not $url) { $url = "https://github.com/Taichis-K/uapp_e2e-kit.git" }
    if (-not $git) { return @{ State = "unknown"; Url = $url; Detail = "git が見つからない" } }

    $psi = [System.Diagnostics.ProcessStartInfo]::new($git)
    # **クローンがあれば、その中で叩く**（`-C`）。クローンのローカル設定（http.sslbackend・credential 等）を効かせる
    # （以前の publish-kit は `git -C <クローン> ls-remote origin` だった。外れると別の設定で通信する＝レビューの指摘）
    $gitArgs = @()
    if ($hasRepo) { $gitArgs += @("-C", $KitRepo) }
    $gitArgs += @("ls-remote", "--tags", $url, "refs/tags/v$Version")
    foreach ($a in $gitArgs) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.Environment["GIT_TERMINAL_PROMPT"] = "0"
    $psi.Environment["GCM_INTERACTIVE"] = "false"
    # 利用者の SSH の設定（core.sshCommand・GIT_SSH_COMMAND）があれば上書きしない（鍵の指定などを消さない）。
    # その場合 SSH のプロンプトは止められない（残る限界）
    $userSsh = "$env:GIT_SSH_COMMAND$env:GIT_SSH"
    if (-not $userSsh) {
        # クローンがあればそのローカル設定ごと、無ければグローバルとシステムの設定を読む
        $cfgArgs = if ($hasRepo) { @("-C", $KitRepo, "config", "--get", "core.sshCommand") } else { @("config", "--get", "core.sshCommand") }
        $userSsh = "$(& $git @cfgArgs 2>$null)"
    }
    if (-not $userSsh) { $psi.Environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes" }
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return @{ State = "unknown"; Url = $url; Detail = "git を起動できない: $($_.Exception.Message)" }
    }
    try {
        $proc.StandardInput.Close()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            Stop-UappProcessTree -ProcessId $proc.Id
            return @{ State = "unknown"; Url = $url; Detail = "$($TimeoutSeconds) 秒で返らない（打ち切った）" }
        }
        $proc.WaitForExit()
        $code = $proc.ExitCode
        $stdout = $outTask.Result
        $stderr = "$($errTask.Result)".Trim()
    } finally { $proc.Dispose() }
    if ($code -ne 0) {
        return @{ State = "unknown"; Url = $url; Detail = "ls-remote が失敗（終了コード $($code)）: $($stderr)" }
    }
    $n = Measure-UappKitTagRef -Lines @($stdout -split "`r?`n") -Version $Version
    if ($n -gt 0) { return @{ State = "present"; Url = $url; Detail = "タグ v$($Version) がある" } }
    return @{ State = "absent"; Url = $url; Detail = "タグ v$($Version) は無い" }
}

function Test-UappPathEqual {
    <#
      .SYNOPSIS
      2 つのパス文字列が同じ場所を指すか（大小文字を区別する。「一致したら殺す」系の判定用）。

      .NOTES
      **全 OS で大小文字を区別する（Ordinal）**。大小文字だけ違う別ディレクトリは
      Unix の case-sensitive ボリュームだけでなく、**Windows でも NTFS のディレクトリ単位
      case-sensitivity（Microsoft 公式仕様。WSL 連携で有効化できる）で共存できる**ため、
      無視して比較するとどの OS でも巻き添えの余地が残る。
      殺す判定は under-match（一致を逃して殺し損ねる）が安全側 — 逃した場合は
      呼び出し側の可視化（UNITY_ORPHAN 等）が拾う。大小文字違いで同じ場所を指す文字列は
      「両辺を同じ構成で組み立てる」呼び出し方をしている限り発生しない。
      逆に**排他ガードの「見つけたら止まる」系は over-match が安全側**なので、
      この関数へ寄せずに従来の -ieq のままでよい（性質が逆）。
    #>
    param(
        [Parameter(Mandatory)][string]$A,
        [Parameter(Mandatory)][string]$B
    )
    return [string]::Equals($A, $B, [System.StringComparison]::Ordinal)
}

function Get-UappUnityProjectLockState {
    <#
      .SYNOPSIS
      エディタがこのプロジェクトを掴んでいるかを **locked / unlocked / unknown** で返す。
      `@{ State; Reason }`。

      .NOTES
      **issue #51。** 従来は `Test-UnityProjectLocked` が真偽値を返し、
      **判定できないときも安全側で `$true`** にしていた（CIM がコマンドラインを取れない /
      プロセス列挙が例外）。**`$true` に「占有」と「判定不能」が混ざる**ので、
      呼び出し側は正しい案内を書けない ―
      実際に issue #50 の修正中、`$true` を根拠に「**3 信号で確認**」と書いてしまった。
      **止めるかどうかの判断は変えない**（`unknown` は安全側で「掴んでいる扱い」）。
      **変わるのは文面だけ。**

      **単一の根拠では判定できない**（2026-07-30 に Unity 6000.3.6f1 で実測）。3 つを合成する:
      1. `-projectPath <対象>` を持つ Unity プロセス … 起動直後から分かる唯一の信号
      2. `Library\EditorInstance.json` の `process_id` の生存 … **ロード完了後**にしか現れず、
         異常終了で古い pid が残る（生存確認が必須）
      3. `Temp\UnityLockfile` の排他オープン … **開いているのに排他オープンできてしまう状態がある**
         （起動途中・モーダルダイアログ待ち。`Enter Safe Mode?` もこれ）。
         ファイルの存在で判定するのも誤り（残骸で永久に「開いています」と言い続ける）
      詳しい内訳を人が見たいときは `scripts\unity-editor-status.ps1`。

      **mac ではロックファイルの信号は当てにならない**（Unix の助言ロックでは
      `FileShare.None` が他プロセスの排他を再現しない）。残る 2 信号で判定する。

      **`-projectPath` の照合は大小文字を区別しない**（`-match`）。
      mac の `unity open` が起動する Unity は **`-projectpath`（小文字 p）** なので、
      **`-cmatch` へ変えると mac で検出が丸ごと抜ける**（mac セッションの指摘）。
    #>
    param([Parameter(Mandatory)][string]$ProjectDir)

    try {
        $target = Get-UappNormalizedDir (Resolve-Path -LiteralPath $ProjectDir).Path
        foreach ($p in (Get-UappUnityProcess)) {   # プロセス列挙の OS 差は uapp-platform.ps1 が吸収する
            $cmd = $p.CommandLine
            # **コマンドラインが取れていない Unity プロセスは「無関係」と断定できない**
            if (-not $p.CommandLineAvailable) {
                return @{ State  = "unknown"
                          Reason = "Unity プロセスのコマンドラインを取得できなかった（権限等）" }
            }
            if (-not $cmd) { continue }
            if ($cmd -match '-projectPath\s+"?([^"]+?)"?(\s+-|\s*$)') {
                $path = $Matches[1].Trim()
                try { $path = Get-UappNormalizedDir (Resolve-Path -LiteralPath $path).Path } catch { }
                # **batchmode でも対象パスが一致すれば占有**
                if ($path -ieq $target) {
                    return @{ State = "locked"; Reason = "-projectPath が対象と一致する Unity プロセスがある" }
                }
                continue
            }
            # **ウィンドウタイトルは実行可否に使わない（が、黙って素通りもしない）**。
            # 止めると同名の別プロジェクトで実行不能になり、止めないと起動途中を見落とす。
            # 代償の小さい後者を選び、**警告だけ出して続行**する（意図的な非対称）
            if ($p.MainWindowTitle -and $p.MainWindowTitle -match '^(.+?)\s+-\s' -and
                $Matches[1] -ieq (Split-Path $target -Leaf)) {
                Write-Warning ("同名のプロジェクトを開いている Unity があります（タイトル: $($p.MainWindowTitle)）。" +
                               "**対象と同じものなら閉じてから再実行**してください" +
                               "（-projectPath を持たない起動のため、同一かどうか確定できません）")
            }
        }
    } catch [System.InvalidOperationException] {
        return @{ State  = "unknown"
                  Reason = "Unity プロセスを列挙できなかった（$($_.Exception.Message)）" }
    } catch { }

    $instanceFile = Join-UappPath $ProjectDir "Library\EditorInstance.json"
    if (Test-Path -LiteralPath $instanceFile) {
        try {
            $editorPid = [int]((Get-Content -LiteralPath $instanceFile -Raw | ConvertFrom-Json).process_id)
            $proc = if ($editorPid) { Get-Process -Id $editorPid -ErrorAction SilentlyContinue } else { $null }
            if ($proc -and $proc.ProcessName -eq "Unity") {
                return @{ State = "locked"; Reason = "EditorInstance.json の process_id が生存している" }
            }
        } catch { }
    }

    $lock = Join-UappPath $ProjectDir "Temp\UnityLockfile"
    if (-not (Test-Path -LiteralPath $lock)) {
        return @{ State = "unlocked"; Reason = "3 信号のどれにも掛からなかった" }
    }
    try {
        $stream = [System.IO.File]::Open($lock, "Open", "ReadWrite", "None")
        $stream.Close()
        return @{ State = "unlocked"; Reason = "ロックファイルを排他オープンできた" }
    } catch {
        return @{ State = "locked"; Reason = "Temp\UnityLockfile を排他オープンできない" }
    }
}

function Get-UappKitTest {
    <#
      .SYNOPSIS
      導入先へ配る「キット所有のテスト」の一覧を返す（`driver\tests\` 配下のファイル名）。

      .NOTES
      **配布経路が 2 つあるので、この一覧は 1 か所に置く**（Get-UappDevOnlyScript と同じ理由）:
        package-kit.ps1 …… zip に入れるとき（分類ガードの基準）
        install-to-project.ps1 … 導入先へ置くとき（所有判定とコピー）
      片方だけに書くと、**もう片方の経路でだけ静かに欠ける**。
      実際に test_gestures_unit.py が installer の列挙から漏れ、
      **zip には入るのに導入先へ 1 度も届かなかった**（0.1.18 のリリース前検査で発見）。
      これは 0.1.17 の test_ugui_legacy.py と**同じ型**で、そのときは
      package-kit 側にだけガードを入れて終わっていた ―
      **直した型は、同じ性質の経路をすべて潰すまでが 1 つの修正**。

      conftest.py もキットが配るが、**installer では既存を尊重して上書きせず、
      manifest の所有にも載せない**ので、呼び出し側で除いて使う。
    #>
    @("conftest.py", "test_journey_unit.py", "test_adb_ui.py", "test_client_unit.py",
      "test_bridge_smoke.py", "test_metrics_unit.py", "test_gestures_unit.py")
}

function Get-UappPipelinePackageState {
    <#
      .SYNOPSIS
      `Packages\manifest.json` に `com.unity.pipeline` があるかを **none / present / unknown** で返す
      （`@{ State; Why }`）。

      .NOTES
      **「測れなかった」を「無い」にしない**（`Get-UappEmulatorState` と同じ理由）。
      unknown になるのは ①ファイルが無い ②読めない・JSON として壊れている
      ③**JSON として読めたが中身が空／`dependencies` が無い**（`"" | ConvertFrom-Json` は
      **例外を投げずに $null を返す**ので、これを catch 頼りにすると「無い」に化ける。
      2026-09-13 の実験レビューが 8 象限で実測）。
      **判定を関数にしてあるのは検証台を作るため** ― 呼び手（uninstall.ps1）の中に埋めると、
      象限を当てるのに実際の撤去が要る（同じプロジェクトを 2 度測れない）。
    #>
    param([Parameter(Mandatory)][string]$ManifestPath)
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        return @{ State = "unknown"; Why = "ファイルが見つかりません" }
    }
    try {
        $manifestText = Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop
        $json = $manifestText | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return @{ State = "unknown"; Why = $_.Exception.Message }
    }
    if ($null -eq $json) { return @{ State = "unknown"; Why = "中身が空です" } }
    # **ルートが配列かは生の文字列で見る**。PowerShell は**1 要素の配列を展開する**ので、
    # `[{...}]` は単一のオブジェクトとして代入され、型の検査では捕まらない（実測 2026-09-13）
    if ($manifestText.TrimStart().StartsWith("[")) {
        return @{ State = "unknown"; Why = "JSON のルートが配列です" }
    }
    # **型まで見る**（codex 2026-09-13）。`{"dependencies":"x"}` / `1` / `true` / 非空配列は
    # **truthy なので素通りし、プロパティ名に無いから none** になっていた ―
    # 「壊れた manifest を『無い』と断定する」を型違いで再生産する形
    if ($json -isnot [System.Management.Automation.PSCustomObject]) {
        return @{ State = "unknown"; Why = "JSON のルートがオブジェクトではありません（$($json.GetType().Name)）" }
    }
    $dep = $json.dependencies
    if ($null -eq $dep) { return @{ State = "unknown"; Why = "dependencies がありません" } }
    if ($dep -isnot [System.Management.Automation.PSCustomObject]) {
        return @{ State = "unknown"; Why = "dependencies がオブジェクトではありません（$($dep.GetType().Name)）" }
    }
    if ($dep.PSObject.Properties.Name -contains "com.unity.pipeline") {
        # 版も返す（キーは JSON では大小文字を区別するので、名前は完全一致で探す。
        # PowerShell のプロパティ参照は区別しないので使わない＝.claude/rules/case-sensitivity.md）
        $prop = @($dep.PSObject.Properties | Where-Object { $_.Name -ceq "com.unity.pipeline" }) | Select-Object -First 1
        return @{ State = "present"; Why = ""; Version = $(if ($prop) { "$($prop.Value)" } else { $null }) }
    }
    return @{ State = "none"; Why = "" }
}

# --- 導入するときに com.unity.pipeline をキットの検証済みの版へ上げる（docs/design/pipeline-upgrade-on-install.md） ---
function Get-UappKitPipelineVersion {
    <#
      .SYNOPSIS
      キットが入れる com.unity.pipeline の版。基準は検証した版（run-e2e の「検証済みの組み合わせ」・SETUP 5a と揃える）。
      **-ProjectDir の Unity が 6000.3.0〜6000.3.10 なら 1.1.0**（docs/design/pipeline-1.2-cli-1.4.md の方針 2）。

      .NOTES
      1.2.0 は 6000.3.11f1 で公開された PanelSettings.renderMode を `#if UNITY_6000_3_OR_NEWER` の中で使うので、
      6000.3.10 以前ではコンパイルできない（Windows で 6000.3.6f1 を実測。mac のセッションも同じ観測を報告）。patch の数だけを見る（a / b / f / p・c1 などの接尾辞は見ない）。
      -ProjectDir なし・ProjectVersion が読めない・6000 未満は基準の版（6000 未満は呼び手が先に弾く）。
    #>
    param([string]$ProjectDir)
    $base = Get-UappKitVerifiedPipelineVersion
    if (-not $ProjectDir) { return $base }
    $ev = Get-UappProjectEditorVersion $ProjectDir
    if ($ev -and $ev -match '^6000\.3\.(\d+)' -and [int]$Matches[1] -lt 11) { return "1.1.0" }
    return $base
}
function Get-UappKitVerifiedPipelineVersion { "1.2.0" }   # verify-all で通した版（上限で下げた版と区別して表示するため）

# ProjectVersion.txt の m_EditorVersion（読めなければ $null）
function Get-UappProjectEditorVersion([string]$ProjectDir) {
    $p = Resolve-UappFsPath (Join-UappPath $ProjectDir "ProjectSettings/ProjectVersion.txt")
    if (-not [System.IO.File]::Exists($p)) { return $null }
    try { $t = [System.IO.File]::ReadAllText($p) } catch { return $null }
    if ($t -match '(?m)^m_EditorVersion:[ \t]*(\S+)') { return $Matches[1] }   # 値が空のとき次の行を拾わないよう改行を越えない
    return $null
}

# 入っている版が、この Unity の版ではコンパイルできない組み合わせか（1.2.0-pre.1 以上 × 上限 1.1.0）。
# @{ Incompatible; Current; Cap; Editor } を返す。版が読めない値（file: / git）は判定しない
function Test-UappPipelineIncompatible([string]$ProjectDir) {
    $cap = Get-UappKitPipelineVersion -ProjectDir $ProjectDir
    $s = Get-UappPipelinePackageState -ManifestPath (Join-UappPath $ProjectDir "Packages/manifest.json")
    $cur = if ($s.State -eq "present") { $s.Version } else { $null }
    $bad = $false
    if ($cur -and $cap -eq "1.1.0") {
        $c = Compare-UappPipelineVersion $cur "1.2.0-pre.1"
        $bad = ($null -ne $c -and $c -ge 0)
    }
    return @{ Incompatible = $bad; Current = $cur; Cap = $cap; Editor = (Get-UappProjectEditorVersion $ProjectDir) }
}

# 相性の悪い組み合わせの案内（installer / 注入 / run-e2e / run-unity-tests で同じ文面）
function Format-UappPipelineIncompatibleMessage($Inc) {
    "com.unity.pipeline $($Inc.Current) は Unity $($Inc.Editor) ではコンパイルできません（1.2.0 は Unity 6000.3.11f1 以降が要る＝PanelSettings.renderMode。" +
    "開くと Enter Safe Mode? で止まります）。Packages/manifest.json の com.unity.pipeline を $($Inc.Cap) に下げるか、Unity を 6000.3.11f1 以降へ上げてください（どちらにするかは利用者の判断。キットは書き換えません）"
}

# 版を比べる（a<b で -1・同じで 0・a>b で 1・版として読めなければ $null）。数字 3 つを数として比べ、
# 同じならプレリリースの無い方が新しい。両方にあれば . で区切り、数字どうしは数・それ以外は文字（区別する）で比べる
function Compare-UappPipelineVersion([string]$A, [string]$B) {
    $re = '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.]+))?$'
    if ($A -notmatch $re) { return $null }; $ma = $Matches.Clone()
    if ($B -notmatch $re) { return $null }; $mb = $Matches.Clone()
    for ($i = 1; $i -le 3; $i++) { $x = [long]$ma[$i]; $y = [long]$mb[$i]; if ($x -ne $y) { return $(if ($x -lt $y) { -1 } else { 1 }) } }
    $pa = $ma[4]; $pb = $mb[4]
    if (-not $pa -and -not $pb) { return 0 }
    if (-not $pa) { return 1 }; if (-not $pb) { return -1 }
    $sa = $pa.Split('.'); $sb = $pb.Split('.')
    for ($i = 0; $i -lt [math]::Min($sa.Count, $sb.Count); $i++) {
        $na = 0L; $nb = 0L
        $ia = [long]::TryParse($sa[$i], [ref]$na); $ib = [long]::TryParse($sb[$i], [ref]$nb)
        if ($ia -and $ib) { if ($na -ne $nb) { return $(if ($na -lt $nb) { -1 } else { 1 }) } ; continue }
        $c = [string]::CompareOrdinal($sa[$i], $sb[$i]); if ($c -ne 0) { return $(if ($c -lt 0) { -1 } else { 1 }) }
    }
    if ($sa.Count -eq $sb.Count) { return 0 }
    return $(if ($sa.Count -lt $sb.Count) { -1 } else { 1 })
}

# Unity 6 以降のプロジェクトか（$true / $false / 読めなければ $null）。ProjectVersion.txt の m_EditorVersion の先頭の数
function Test-UappUnity6Project([string]$ProjectDir) {
    $p = Resolve-UappFsPath (Join-UappPath $ProjectDir "ProjectSettings/ProjectVersion.txt")
    if (-not [System.IO.File]::Exists($p)) { return $null }
    try { $t = [System.IO.File]::ReadAllText($p) } catch { return $null }
    if ($t -match 'm_EditorVersion:\s*(\d+)') { return ([int]$Matches[1] -ge 6000) }
    return $null
}

# 導入先の pipeline の状態（absent / older / same / newer / unparsable / unknown）
function Get-UappPipelineUpgradeState([string]$ProjectDir) {
    $target = Get-UappKitPipelineVersion -ProjectDir $ProjectDir   # この Unity の版でキットが入れる版（6000.3.0〜10 は 1.1.0）
    $s = Get-UappPipelinePackageState -ManifestPath (Join-UappPath $ProjectDir "Packages/manifest.json")
    if ($s.State -eq "unknown") { return @{ State = "unknown"; Current = $null; Target = $target; Why = $s.Why } }
    if ($s.State -eq "none") { return @{ State = "absent"; Current = $null; Target = $target; Why = "" } }
    # キーが大小文字だけ違う（Com.Unity.Pipeline 等）。Unity のキーは区別するので、版が読めない値として触らない（mac の実測で表示が誤っていた）
    if ($null -eq $s.Version) {
        $key = "?"
        try { $key = (@((Get-Content -LiteralPath (Join-UappPath $ProjectDir "Packages/manifest.json") -Raw | ConvertFrom-Json).dependencies.PSObject.Properties | Where-Object { $_.Name -eq "com.unity.pipeline" }) | Select-Object -First 1).Name } catch { }
        if (-not $key) { $key = "?" }
        return @{ State = "unparsable"; Current = $null; Target = $target; Why = "キー '$key' は com.unity.pipeline と大小文字が違う" }
    }
    $c = Compare-UappPipelineVersion $s.Version $target
    $state = if ($null -eq $c) { "unparsable" } elseif ($c -lt 0) { "older" } elseif ($c -eq 0) { "same" } else { "newer" }
    return @{ State = $state; Current = $s.Version; Target = $target; Why = "" }
}

# manifest の com.unity.pipeline の値だけを置き換える（全体を組み直さない＝差分を 1 行に）。ちょうど 1 か所でなければ止める
function Set-UappPipelineVersion([string]$ProjectDir, [string]$From, [string]$To) {
    $p = Resolve-UappFsPath (Join-UappPath $ProjectDir "Packages/manifest.json")
    $bytes = [System.IO.File]::ReadAllBytes($p)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [System.IO.File]::ReadAllText($p)
    $re = '("com\.unity\.pipeline"\s*:\s*")' + [regex]::Escape($From) + '"'
    $n = [regex]::Matches($text, $re).Count
    if ($n -ne 1) { throw "manifest.json の com.unity.pipeline の値 '$From' が $n か所に一致しました（1 か所のときだけ書き換える）: $p" }
    $new = [regex]::Replace($text, $re, ('${1}' + $To.Replace('$', '$$') + '"'))
    [System.IO.File]::WriteAllText($p, $new, [System.Text.UTF8Encoding]::new($bom))
}

# manifest の dependencies の先頭へ 1 行足す（全体を組み直さない＝差分を 1 行に。BOM と改行の形を保つ）。
# 既にキーがあれば（完全一致）何もせず $false。足したら $true。dependencies が無い・読めなければ例外
function Add-UappManifestDependency([string]$ProjectDir, [string]$Name, [string]$Version) {
    $p = Resolve-UappFsPath (Join-UappPath $ProjectDir "Packages/manifest.json")
    if (-not [System.IO.File]::Exists($p)) { throw "Packages/manifest.json がありません: $p" }
    $bytes = [System.IO.File]::ReadAllBytes($p)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [System.IO.File]::ReadAllText($p)
    $json = $text | ConvertFrom-Json
    $props = if ($json.dependencies) { @($json.dependencies.PSObject.Properties) } else { @() }
    if (@($props | Where-Object { $_.Name -ceq $Name }).Count -gt 0) { return $false }
    # **JSON を組み直さずテキストへ 1 行挿す**（ConvertTo-Json は順序・書式・エスケープを変えるので、manifest 全体が差分になる）
    $m = [regex]::Match($text, '"dependencies"\s*:\s*\{')
    if (-not $m.Success) { throw "manifest.json の dependencies を解釈できません: $p" }
    $nl = if ($text -match "`r`n") { "`r`n" } else { "`n" }
    # **既存の要素が無ければカンマを付けない**（`{}` へカンマ付きで挿すと末尾カンマの不正 JSON になる）
    $comma = if ($props.Count -gt 0) { "," } else { "" }
    $entry = $nl + '    "' + $Name + '": "' + $Version + '"' + $comma
    [System.IO.File]::WriteAllText($p, $text.Insert($m.Index + $m.Length, $entry), [System.Text.UTF8Encoding]::new($bom))
    return $true
}

# pipeline を 1.2.0-pre.1 未満から以上へ上げるとき、com.unity.test-framework を manifest に足すか（1.2.0 が依存から外したため）。
# @{ Action = none / add / skip / unknown / case; Version; Why } を返す（docs/design/pipeline-1.2-cli-1.4.md の表 4）
function Get-UappTestFrameworkPlan([string]$ProjectDir, [string]$From, [string]$To) {
    $tf = "com.unity.test-framework"
    $cf = Compare-UappPipelineVersion $From "1.2.0-pre.1"; $ct = Compare-UappPipelineVersion $To "1.2.0-pre.1"
    if ($null -eq $cf -or $null -eq $ct -or $cf -ge 0 -or $ct -lt 0) { return @{ Action = "none"; Version = $null; Why = "1.2.0 をまたがない" } }
    try { $man = Get-Content -LiteralPath (Join-UappPath $ProjectDir "Packages/manifest.json") -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return @{ Action = "unknown"; Version = $null; Why = "manifest.json が読めない" } }
    $names = if ($man.dependencies) { @($man.dependencies.PSObject.Properties.Name) } else { @() }
    if ($names -ccontains $tf) { return @{ Action = "none"; Version = $null; Why = "manifest にある" } }
    $other = @($names | Where-Object { $_ -eq $tf }) | Select-Object -First 1
    if ($other) { return @{ Action = "case"; Version = $null; Why = "manifest のキー '$other' は $tf と大小文字が違う" } }
    $lp = Resolve-UappFsPath (Join-UappPath $ProjectDir "Packages/packages-lock.json")
    if (-not [System.IO.File]::Exists($lp)) { return @{ Action = "unknown"; Version = $null; Why = "packages-lock.json が無い" } }
    try { $lock = [System.IO.File]::ReadAllText($lp) | ConvertFrom-Json -ErrorAction Stop } catch { return @{ Action = "unknown"; Version = $null; Why = "packages-lock.json が読めない" } }
    # 空のファイルは ConvertFrom-Json が例外なしに $null を返す（「無い」に化けさせない）
    if ($lock -isnot [System.Management.Automation.PSCustomObject]) { return @{ Action = "unknown"; Version = $null; Why = "packages-lock.json の中身が空か、オブジェクトではない" } }
    $entry = if ($lock.dependencies) { @($lock.dependencies.PSObject.Properties | Where-Object { $_.Name -ceq $tf }) | Select-Object -First 1 } else { $null }
    if (-not $entry) { return @{ Action = "none"; Version = $null; Why = "packages-lock.json に無い" } }
    $src = "$($entry.Value.source)"; $ver = "$($entry.Value.version)"
    if ($src -cin @("builtin", "registry") -and $ver) { return @{ Action = "add"; Version = $ver; Why = "lock の $tf $ver（source $src）" } }
    return @{ Action = "skip"; Version = $null; Why = "lock の source が '$src'（manifest の行は足さない）" }
}

# 上げるときに人へ見せる注意（ask の文面と yes の出力で同じ）。文字列の配列
function Get-UappPipelineRaiseNotes([string]$From, [string]$To, $Plan) {
    $notes = @()
    $c = Compare-UappPipelineVersion $To "1.2.0-pre.1"
    if ($From -match '^0\.' -and $null -ne $c -and $c -ge 0) {
        $notes += "0.x からの上げ: 0.x の pipeline の設定は引き継がれず、残った EditorPipelineManager.asset は missing script と表示されます（pipeline 1.2.0 の仕様。設定を引き継ぐなら 1.0.x / 1.1.x を経由して上げる）"
    }
    switch ($Plan.Action) {
        "add"     { $notes += "com.unity.test-framework を manifest に 1 行足します（$($Plan.Why)。pipeline 1.2.0 が依存から外したので、足さないとテストの asmdef がコンパイルできなくなる）" }
        "skip"    { $notes += "com.unity.test-framework は足しません（$($Plan.Why)）" }
        "case"    { $notes += "com.unity.test-framework は足しません（$($Plan.Why)。意図を推測しないので、必要なら直してください）" }
        "unknown" { $notes += "com.unity.test-framework を足すか判定できません（$($Plan.Why)）。テストを持つなら、pipeline 1.2.0 は test-framework を依存から外したので manifest に足してください" }
    }
    return $notes
}

# 上げる（書き換え ＋ test-framework ＋ 注意）。installer と注入の両方が使う（docs/design/pipeline-1.2-cli-1.4.md の方針 4）。
# -Plan を渡せば計算し直さない（注入は書く前に記録するため、先に計算して渡す）。@{ Changed; From; To; AddedTestFramework } を返す
function Invoke-UappPipelineRaise([string]$ProjectDir, [string]$From, [string]$To, $Plan) {
    if (-not $Plan) { $Plan = Get-UappTestFrameworkPlan $ProjectDir $From $To }
    # 足す前提（dependencies の { が見つかる）を先に確かめる。pipeline だけ上がって test-framework を足せない中途半端な状態で止めないため
    if ($Plan.Action -eq "add") {
        $mt = $null; try { $mt = [System.IO.File]::ReadAllText((Resolve-UappFsPath (Join-UappPath $ProjectDir "Packages/manifest.json"))) } catch { }
        if (-not $mt -or -not [regex]::IsMatch($mt, '"dependencies"\s*:\s*\{')) { $Plan = @{ Action = "unknown"; Version = $null; Why = "manifest.json の dependencies に 1 行足す場所が見つからない" } }
    }
    Set-UappPipelineVersion $ProjectDir $From $To
    Write-Host "  [OK] com.unity.pipeline を $From → $To に上げた（Packages/manifest.json の 1 行。packages-lock.json は次にエディタを開いたとき Unity が更新する）"
    $added = $null
    $notePlan = $Plan
    if ($Plan.Action -eq "add") {
        if (Add-UappManifestDependency $ProjectDir "com.unity.test-framework" $Plan.Version) {
            $added = $Plan.Version
            Write-Host "  [OK] com.unity.test-framework $added を manifest に足した（$($Plan.Why)。pipeline 1.2.0 が依存から外したので、足さないとテストの asmdef がコンパイルできなくなる）"
        }
        $notePlan = @{ Action = "none" }   # 足したことは上の行で出した（未来形の注意は ask の文面用）
    }
    foreach ($n in (Get-UappPipelineRaiseNotes $From $To $notePlan)) { Write-Host "  [注] $n" }
    return @{ Changed = $true; From = $From; To = $To; AddedTestFramework = $added }
}

# 版の表示（上限で下げた版を「検証した版」と書かない）
function Format-UappPipelineTargetLabel([string]$Target) {
    if ($Target -ceq (Get-UappKitVerifiedPipelineVersion)) { "キットが検証した版 $Target" } else { "この Unity の版でキットが入れる版 $Target（6000.3.11f1 より前の Unity 向け）" }
}

# 実行し直す例を、実際に渡された引数から組み立てる（-PipelineUpgrade は除く。元の引数を落とすと、写した AI が -UiType や -Agents を既定に戻してしまう）
function Format-UappRerunCommand([string]$ScriptPath, [System.Collections.IDictionary]$Bound) {
    $parts = @("& '" + ($ScriptPath -replace "'", "''") + "'")
    foreach ($k in $Bound.Keys) {
        if ($k -eq "PipelineUpgrade") { continue }
        $v = $Bound[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $parts += "-$k" } }
        else { $parts += ("-$k '" + ("$v" -replace "'", "''") + "'") }   # 単引用符で囲む（$ やバッククォートを展開させない）
    }
    return ($parts -join " ")
}

# 導入するときの確認。older なら -PipelineUpgrade に従う（ask は書き換える前に終了コード 4 で止める）。
# 戻り値: @{ Changed = $true/$false; From; To }。$Who は表示用（installer / inject）
function Invoke-UappPipelineUpgradeCheck([string]$ProjectDir, [string]$Mode, [string]$Who, [string]$RerunHint) {
    $none = @{ Changed = $false; From = $null; To = $null }
    $u6 = Test-UappUnity6Project $ProjectDir
    if ($u6 -eq $false) { return $none }   # Unity 6 より前は pipeline を使わない
    if ($null -eq $u6) { Write-Host "  [--] ProjectVersion.txt が読めないので com.unity.pipeline の版は確かめない"; return $none }
    $st = Get-UappPipelineUpgradeState $ProjectDir
    $label = Format-UappPipelineTargetLabel $st.Target
    switch ($st.State) {
        "absent"     { return $none }
        "same"       { Write-Host "  [--] com.unity.pipeline $($st.Current)（$label と同じ）"; return $none }
        "newer"      {
            $inc = Test-UappPipelineIncompatible $ProjectDir
            if ($inc.Incompatible) { Write-Host "  [!!] $(Format-UappPipelineIncompatibleMessage $inc)" }
            else { Write-Host "  [--] com.unity.pipeline $($st.Current)（$label より新しい。触らない）" }
            return $none
        }
        "unparsable" { if ($st.Why) { Write-Host "  [--] Packages/manifest.json の $($st.Why)ので、版を確かめない（触らない）" } else { Write-Host "  [--] com.unity.pipeline の値 '$($st.Current)' は版ではない（file: や git の URL。意図して置いたものとして触らない）" }; return $none }
        "unknown"    { Write-Host "  [--] Packages/manifest.json を読めないので com.unity.pipeline の版は確かめない（$($st.Why)）"; return $none }
    }
    # older
    if ($Mode -eq "no") { Write-Host "  [--] com.unity.pipeline $($st.Current) を上げない（-PipelineUpgrade no）。$label"; return $none }
    $plan = Get-UappTestFrameworkPlan $ProjectDir $st.Current $st.Target
    if ($Mode -eq "yes") { return (Invoke-UappPipelineRaise $ProjectDir $st.Current $st.Target $plan) }
    # ask: 書き換える前に止めて、人に聞く材料を出す
    $locked = [System.IO.File]::Exists((Resolve-UappFsPath (Join-UappPath $ProjectDir "Temp/UnityLockfile")))
    Write-Host ""
    Write-Host "[要確認] com.unity.pipeline が古い: $($st.Current)（$label）。何も書き換えずに止めました（終了コード 4）。"
    Write-Host "  **導入している AI へ**: この内容をユーザーに見せ、上げるかを聞いてから、同じコマンドに -PipelineUpgrade yes（上げる）か no（上げない）を付けて実行し直してください。推奨は上げる。"
    $tfLine = if ($plan.Action -eq "add") { "と、com.unity.test-framework の 1 行（足す）" } else { "" }
    Write-Host "  上げると Packages/manifest.json の com.unity.pipeline の 1 行${tfLine}が変わります（packages-lock.json は次にエディタを開いたとき Unity が更新）。"
    foreach ($n in (Get-UappPipelineRaiseNotes $st.Current $st.Target $plan)) { Write-Host "  [注] $n" }
    Write-Host "  上げないほうがよい場合: 意図して古い版に固定している（他のツールが古い版を前提にしている等）/ 上げたあとに確かめる時間が無い。"
    if ($locked) { Write-Host "  **推奨: いまは上げない** ― エディタがこのプロジェクトを開いている可能性があります（Temp/UnityLockfile がある）。閉じてから yes で実行し直すか、no で進めてください。" }
    if ($RerunHint) { Write-Host "  実行し直す例（元の引数のまま -PipelineUpgrade を足す）: $RerunHint -PipelineUpgrade yes" }
    exit 4
}

# --- com.unity.pipeline のコマンド名（0.8 の名前と 0.9 の「グループ 名前」） -------------
# 0.9.0-exp.1 から名前がグループ付きになり、古い名前は 0.9 のエディタでは Command Not Found になる。
# 入っている版を見て送る名前を切り替える（設計: docs/design/pipeline-0.9.md）。
# キーは 0.8 の名前、値は 0.9 で送る引数（グループと名前は**別の引数**で渡す ― 1 つにすると
# 「No command named 'editor status' … Did you mean 'editor status'?」で落ちる。実測）
$script:UappPipelineGroupedNames = @{
    "editor_status"    = @("editor", "status")
    "editor_play"      = @("editor.playmode", "start")
    "editor_stop"      = @("editor.playmode", "stop")
    "list_open_scenes" = @("scene", "list_open")
    "open_scene"       = @("scene", "open")
    "eval"             = @("script", "eval")
    "eval_file"        = @("script", "eval")   # 0.10 以降は script eval --file（1.0 で eval_file が消えた）。0.9 だけ script eval_file（Get-UappPipelineCommandArgs -Version）
    "recompile"        = @("script", "recompile")
    "recompile_status" = @("script", "recompile_status")
    "run_tests"        = @("test", "run")
}

function Get-UappPipelineVersionStyle {
    # 版の文字列を grouped / legacy / $null（版の形でない）にする。主版・副版の数値で比べる
    # （文字列で比べると 0.10 が 0.9 より小さく並ぶ）
    param([AllowNull()][string]$Version)
    if (-not $Version -or $Version -notmatch '^\s*(\d+)\.(\d+)\.') { return $null }
    $major = [int]$Matches[1]; $minor = [int]$Matches[2]
    if ($major -ge 1 -or $minor -ge 9) { return "grouped" }
    return "legacy"
}

function Read-UappJsonFile {
    # JSON ファイルを読む。無い・読めない・壊れているときは $null（呼び手は次の段へ進む）
    param([Parameter(Mandatory)][string]$Path)
    try {
        $full = Resolve-UappFsPath $Path
        if (-not [System.IO.File]::Exists($full)) { return $null }
        return ([System.IO.File]::ReadAllText($full) | ConvertFrom-Json -ErrorAction Stop)
    } catch { return $null }
}

function Get-UappJsonMember {
    # PSCustomObject のメンバーを**大小文字を区別して**取り出す（ConvertFrom-Json のプロパティ参照は区別しない）
    param($Object, [Parameter(Mandatory)][string]$Name)
    if ($Object -isnot [System.Management.Automation.PSCustomObject]) { return $null }
    foreach ($p in $Object.PSObject.Properties) { if ($p.Name -ceq $Name) { return $p.Value } }
    return $null
}

function Get-UappPipelineCommandStyle {
    <#
      .SYNOPSIS
      このプロジェクトの com.unity.pipeline に送るコマンド名の形式を決める。
      @{ Style = "grouped" | "legacy"; Version; Source; Why } を返す。

      .NOTES
      設計は docs/design/pipeline-0.9.md の「1. 判定は 1 つの関数に置く」。段の順:
      0 環境変数 UAPP_E2E_PIPELINE_STYLE（run-e2e が pytest へ渡す値・検証での強制）
      1 packages-lock.json  2 manifest.json  3 package.json（埋め込み / file:<ディレクトリ>）
      4 ポートファイルの capabilities（pid が生きた Unity で -projectPath が一致するときだけ）
      5 grouped（版なし＝基準の 1.0 として送る。docs/design/pipeline-1.0.md）
      **以前は最後を legacy にしていた**（0.9 に古い名前を送ると「It was renamed」で送り直せたため）。
      1.0 は古い名前を新しい名前へ導かない（送り直せない）ので、0.1.32 から基準の 1.0 に倒す。
      その代わり**版が分からない 0.9** は、`eval --file` が `script eval`（0.9.1 は --file を受けない）で失敗しうる＝残る限界。
      読み方は版でなく形で決める（uapp-pipeline.ps1）ので、版が分からなくても返事の取り違えは起きない
    #>
    param([Parameter(Mandatory)][string]$ProjectDir, [switch]$IgnoreEnv)
    $why = @()
    $projFull = $null
    try { $projFull = Get-UappNormalizedDir (Resolve-Path -LiteralPath $ProjectDir).Path } catch { $projFull = $ProjectDir }

    # 0. 環境変数（小文字のみ。UAPP_E2E_PROJECT_PATH が未設定か対象と一致するときだけ）
    $envStyle = if ($IgnoreEnv) { $null } else { $env:UAPP_E2E_PIPELINE_STYLE }
    if ($envStyle) {
        if ($envStyle -cne "grouped" -and $envStyle -cne "legacy") {
            $why += "環境変数 UAPP_E2E_PIPELINE_STYLE の値 '$envStyle' は grouped / legacy ではないので無視"
        } else {
            $envProj = $env:UAPP_E2E_PROJECT_PATH
            $match = $true
            if ($envProj) {
                $envFull = $envProj
                try { $envFull = Get-UappNormalizedDir (Resolve-Path -LiteralPath $envProj).Path } catch { }
                $match = Test-UappPathEqual -A $envFull -B $projFull
            }
            if ($match) {
                # 版も受け取る（UAPP_E2E_PIPELINE_VERSION。run-e2e が子へ渡す。docs/design/pipeline-1.0.md）
                $envVer = "$env:UAPP_E2E_PIPELINE_VERSION".Trim()
                if ($envVer -match '^\d+\.\d+\.') { return @{ Style = $envStyle; Version = $envVer; Source = "env"; Why = "" } }
                # **形式だけが渡ったときも、版は 1〜4 段で読む**（版を捨てると読み方が基準の 1.0 に倒れる。mac のレビュー 中 1）
                $inner = Get-UappPipelineCommandStyle -ProjectDir $ProjectDir -IgnoreEnv
                return @{ Style = $envStyle; Version = $inner.Version; Source = $(if ($inner.Version) { "env" } else { "env+default" }); Why = $inner.Why }
            }
            $why += "環境変数 UAPP_E2E_PIPELINE_STYLE は別のプロジェクト（UAPP_E2E_PROJECT_PATH）向けなので使わない"
        }
    }

    $pkg = "com.unity.pipeline"
    $packagesDir = Join-UappPath $ProjectDir "Packages"
    $lockVal = $null; $manVal = $null

    # 1. packages-lock.json（エディタが解決した版）
    $lock = Read-UappJsonFile (Join-UappPath $packagesDir "packages-lock.json")
    $lockEntry = Get-UappJsonMember (Get-UappJsonMember $lock "dependencies") $pkg
    if ($lockEntry) {
        $lockVal = "$(Get-UappJsonMember $lockEntry 'version')"
        $s = Get-UappPipelineVersionStyle $lockVal
        if ($s) { return @{ Style = $s; Version = $lockVal; Source = "packages-lock.json"; Why = ($why -join " / ") } }
    }

    # 2. manifest.json（書かれた版）
    $man = Read-UappJsonFile (Join-UappPath $packagesDir "manifest.json")
    $manEntry = Get-UappJsonMember (Get-UappJsonMember $man "dependencies") $pkg
    if ($manEntry -is [string]) {
        $manVal = $manEntry
        $s = Get-UappPipelineVersionStyle $manVal
        if ($s) { return @{ Style = $s; Version = $manVal; Source = "manifest.json"; Why = ($why -join " / ") } }
    }

    # 3. パッケージ本体の package.json（埋め込み / file:<ディレクトリ>）。PackageCache は見ない
    $candidates = @(Join-UappPath $packagesDir "$pkg/package.json")
    foreach ($v in @($lockVal, $manVal)) {
        if ($v -and $v -cmatch '^file:(.+)$' -and $v -notmatch '\.tgz$') {
            $dir = $Matches[1]
            $abs = if ([System.IO.Path]::IsPathRooted($dir)) { $dir } else { Join-UappPath $packagesDir $dir }
            $candidates += (Join-UappPath $abs "package.json")
        }
    }
    foreach ($c in $candidates) {
        $pj = Read-UappJsonFile $c
        $pv = "$(Get-UappJsonMember $pj 'version')"
        $s = Get-UappPipelineVersionStyle $pv
        if ($s) { return @{ Style = $s; Version = $pv; Source = "package.json"; Why = ($why -join " / ") } }
    }

    # 4. ポートファイルの capabilities（今のエディタのものだと確かめられたときだけ）
    $port = Read-UappJsonFile (Join-UappPath $ProjectDir "Library/Pipeline/.unity-pipeline-port")
    if ($port) {
        $caps = @(Get-UappJsonMember $port "capabilities")
        $pidVal = (Get-UappJsonMember $port "pid") -as [int]   # 数値でない壊れたファイルで判定ごと落とさない
        # capability で版を推定する（採取した 3 版で確かめた: 1.0 は tests.camelCase・0.10 は transport.pipelineProtocol・0.9 は commands.obsoleteNames だけ）
        $capVersion = if ($caps -ccontains "tests.camelCase") { "1.0.0" } elseif ($caps -ccontains "transport.pipelineProtocol") { "0.10.0" } elseif ($caps -ccontains "commands.obsoleteNames") { "0.9.0" } else { $null }
        if ($capVersion) {
            $prevWarn = $WarningPreference
            $proc = $null; $listFailed = $false; $listError = ""
            try {
                $WarningPreference = "SilentlyContinue"
                $proc = @(Get-UappUnityProcess | Where-Object { $pidVal -and $_.Id -eq $pidVal }) | Select-Object -First 1
            } catch {
                # **列挙の失敗で判定ごと落とさない**（mac の Get-UappUnityProcess は ps が無い・失敗すると throw する）。
                # 理由を残して 5 段目（legacy＝回復できる向き）へ進む（v0.1.28 の codex・読解レビュー）。
                # 旗で分ける（メッセージが空の例外でも「pid が見つからない」と取り違えない）
                $listFailed = $true; $listError = $_.Exception.Message
            } finally { $WarningPreference = $prevWarn }
            if ($listFailed) {
                $why += "Unity のプロセスを列挙できない（$listError）"
            } elseif (-not $proc) {
                $why += "ポートファイルの pid ($pidVal) の Unity が見つからない"
            } elseif (-not $proc.CommandLineAvailable) {
                $why += "ポートファイルの pid の Unity のコマンドラインが取れない"
            } elseif ($proc.CommandLine -match '-projectPath\s+"?([^"]+?)"?(\s+-|\s*$)') {
                $path = $Matches[1].Trim()
                try { $path = Get-UappNormalizedDir (Resolve-Path -LiteralPath $path).Path } catch { }
                if (Test-UappPathEqual -A $path -B $projFull) {
                    return @{ Style = "grouped"; Version = $capVersion; Source = "port-file"; Why = ($why -join " / ") }
                }
                $why += "ポートファイルの pid の Unity は別のプロジェクト（$path）を開いている"
            } else {
                $why += "ポートファイルの pid の Unity に -projectPath が無い"
            }
        }
    }

    # 5. 既定
    if (-not $lockEntry -and -not $manEntry) { $why += "packages-lock.json / manifest.json に $pkg の版が読めない" }
    elseif (-not $why) { $why += "版の形でない値（$lockVal / $manVal）" }
    # 版が分からないときは基準の 1.0 とみなす（grouped・Version なし。docs/design/pipeline-1.0.md）。0.8 は版が分かれば legacy で送る
    return @{ Style = "grouped"; Version = $null; Source = "default"; Why = ($why -join " / ") }
}

function Get-UappPipelineCommandArgs {
    <#
      .SYNOPSIS
      0.8 の名前を、Style（grouped / legacy）に合わせた送る引数の配列にする。
      **対応表に無い名前は throw する**（黙って古い名前を送ると、0.9 で動かない経路が残ったことに気づけない）
    #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Style, [AllowNull()][string]$Version)
    if (-not $script:UappPipelineGroupedNames.ContainsKey($Name) -or
        -not ($script:UappPipelineGroupedNames.Keys -ccontains $Name)) {
        throw "com.unity.pipeline のコマンド '$Name' は対応表にありません（uapp-platform.ps1 の UappPipelineGroupedNames に足す）"
    }
    # 配列はパイプラインへ展開して返す（`return , @(...)` にすると、呼び手の `@(...)` が入れ子になり
    # `System.Object[]` という 1 つの引数を送ってしまう。呼び手は `@(...)` で受ける）
    # 0.9.x の eval_file だけは script eval_file（0.9.1 の script eval が --file を受けるかは確かでない。docs/design/pipeline-1.0.md）
    # **-Version を渡さない呼び方は以前と同じ送り方**（0.1.31 までの呼び手との互換。2026-11-11 ユーザー指示）
    if ($Style -ceq "grouped" -and $Name -ceq "eval_file" -and (-not $PSBoundParameters.ContainsKey("Version") -or $Version -match '^\s*0\.9\.')) { return @("script", "eval_file") }
    if ($Style -ceq "grouped") { return $script:UappPipelineGroupedNames[$Name] }
    if ($Style -ceq "legacy")  { return $Name }
    throw "Style は grouped / legacy のどちらか: '$Style'"
}

# キーは大小文字を区別する（@{} は区別しない。.claude/rules/case-sensitivity.md）
$script:UappPipelineStyleCache = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
function Get-UappPipelineStyleOnce {
    <#
      .SYNOPSIS
      送るコマンド名の形式（grouped / legacy）を、スクリプトの中で**最初の送信の直前に 1 回だけ**決めて覚える。

      .NOTES
      保持はこのファイルを読み込んだスクリプトのスコープで、プロジェクトごと（`$global:` にすると、
      同じシェルで続けて回したときに別のプロジェクト・別の走行へ漏れる）。
      環境変数で決まったときは 1 行出す（消し忘れた値が黙って判定を上書きしないため）。
      送り直しで新しい名前が通ったら `Set-UappPipelineStyleGrouped` で固定する。
    #>
    param([Parameter(Mandatory)][string]$ProjectDir, [string]$Label = (Split-Path $ProjectDir -Leaf))
    if (-not $script:UappPipelineStyleCache.ContainsKey($ProjectDir)) {
        $st = Get-UappPipelineCommandStyle -ProjectDir $ProjectDir
        $script:UappPipelineStyleCache[$ProjectDir] = $st.Style
        if ($st.Source -eq "env") {
            # **標準エラーへ出す**（unity-editor-status -Json の標準出力に混ざると、受け手の ConvertFrom-Json が壊れる。
            # 受け手は 2>$null で捨てている）
            [Console]::Error.WriteLine("[$Label] コマンド名の形式は環境変数 UAPP_E2E_PIPELINE_STYLE で指定（利用者または run-e2e の受け渡し）: $($st.Style)")
        }
    }
    $script:UappPipelineStyleCache[$ProjectDir]
}

function Set-UappPipelineStyleGrouped {
    param([Parameter(Mandatory)][string]$ProjectDir, [string]$Label = (Split-Path $ProjectDir -Leaf), [string]$CommandName)
    $script:UappPipelineStyleCache[$ProjectDir] = "grouped"
    [Console]::Error.WriteLine("[$Label] エディタの com.unity.pipeline は 0.9 以降の名前を使う（'$CommandName' は改名済み）。新しい名前で送り直します")   # 標準エラー（上と同じ理由）
}

function Test-UappPipelineRenamedResponse {
    <#
      .SYNOPSIS
      0.9 のエディタに古い名前を送ったときの応答（＝新しい名前で送り直してよい）かを返す。

      .NOTES
      **code と本文の両方を見る**（実測: errors[].code が REMOTE_COMMAND_NOT_FOUND、
      message が「… It was renamed: run 'unity command editor status'.」）。
      Command Not Found はエディタが登録にない名前を引いたときの応答で、コマンドは実行されていない
      （0.9.1 の CommandNotFoundException.cs の注記）ので、送り直しても二重実行にならない。
    #>
    param($Parsed)
    if (-not $Parsed -or -not $Parsed.errors) { return $false }
    foreach ($e in @($Parsed.errors)) {
        if ("$($e.code)" -ceq "REMOTE_COMMAND_NOT_FOUND" -and
            "$($e.message)".Contains("It was renamed: run 'unity command ")) { return $true }
    }
    return $false
}

function Stop-UappChildAndFold {
    <#
      .SYNOPSIS
      子プロセスを止め、**終了を待ってから** `<LogPath>.err` を**1 回だけ**畳む。

      .NOTES
      **停止要求の直後に畳むと取りこぼす**（codex 2026-09-13）。`Stop-UappProcessTree` は
      終了を待たないので、Unix では**削除済みの inode へ書き続ける子の最後の stderr が失われる**。
      逆に「畳んでから止めて、また畳む」形にすると二重に追記されうる。
      **止める → 待つ → 1 回畳む**に統一する。`$Proc` が null でも `$LogPath` だけ畳める。
      **待っても終わらなければ畳まない**（警告して `.err` を残し、`$false` を返す）。
    #>
    param(
        [System.Diagnostics.Process]$Proc,
        [string]$LogPath,
        [int]$WaitSeconds = 10
    )
    # 待ち時間は 1 秒以上・ミリ秒換算で int に収まる範囲へ丸める（0 以下や桁あふれで WaitForExit が
    # 例外になり、終わっている子まで「終わらない」扱いになっていた。実験レビュー 2026-09-13）
    if ($WaitSeconds -lt 1) { $WaitSeconds = 1 }
    if ($WaitSeconds -gt 2000000) { $WaitSeconds = 2000000 }
    if ($Proc) {
        try { if (-not $Proc.HasExited) { Stop-UappProcessTree -ProcessId $Proc.Id } } catch { }
        $exited = $false
        try { $exited = $Proc.WaitForExit($WaitSeconds * 1000) } catch { }
        if (-not $exited) {
            # **終わっていない子のログは畳まない**（mac の実測 2026-09-13）。生きている子の `.err` を畳むと、
            # そのあと子が書いた分は移して消したファイルへ行き、**どこにも残らない**（`.err` は作り直されない）。
            # 畳まずに残せば、子が終わったあとに読める（次の起動で消えるまでは）
            try { Write-Warning "子プロセス（PID $($Proc.Id)）が $WaitSeconds 秒で終了しないので、標準エラーは畳まずに残します: $LogPath.err（.log には入りません。次に同じログで起動すると消えます）" } catch { }
            return $false
        }
    }
    if ($LogPath) { return [bool](Merge-UappErrLog -LogPath $LogPath) }
    return $false
}

function Get-UappDevOnlyScript {
    <#
      .SYNOPSIS
      導入先へ配らない「開発専用スクリプト」の一覧を返す。

      .NOTES
      **配布経路が 2 つあるので、この一覧は 1 か所に置く**:
        package-kit.ps1 …… zip を作るとき
        install-to-project.ps1 … 開発リポジトリから直接導入するとき
      片方だけに書くと、**もう片方の経路でだけ未配布のはずのものが導入先へ届く**。
      実際に build-ios.ps1 / run-ios-e2e.ps1 が installer 側の列挙から漏れており、
      「iOS はキットに含まれていない」という文書の断定が開発リポジトリ経由では嘘になっていた
      （2026-08-06 のレビューで発覚）。**しかも docs/06 のリリース前検証は展開した zip から
      実行すると定めているため、この向きの漏れは検証では原理的に捕まらない**。

      **配るスクリプトの側は列挙しない**（v0.1.6 で unity-editor-status.ps1 が
      配布リストから漏れ、キットの文書が案内するコマンドが導入先に存在しない状態になった）。
      除外だけを列挙すれば、配布対象が増えたときは何もしなくても届く。
    #>
    return @(
        # iOS 経路（build-ios.ps1 / run-ios-e2e.ps1）は kit 0.1.9 で統合済み＝配布する
        # （SETUP の iOS 節・スキルの導線・E2EBridge.Editor.BuildEntry の iOS エントリ・
        # oslayer/ の同梱と揃えて解除した。issue #27）
        "install-to-project.ps1", "package-kit.ps1", "publish-kit.ps1", "verify-all.ps1",
        "check-portability.ps1", "check-kit-docs.ps1", "run-mutation.ps1",
        "check-release-evidence.ps1", "new-release-evidence.ps1", "check-platform-helpers.ps1",
        "check-all.ps1"
    )
}

function Test-UappBinaryFile {
    <#
      .SYNOPSIS
      バイナリかどうかを NUL バイトの有無で判定する（拡張子で決めない）。

      .NOTES
      **列挙は必ず漏れる**（実際に `.html`＝viewer.html が漏れていた）。
      NUL の有無なら、新しい種類のファイルが増えても勝手に追随する。
      **先頭だけでなく全体を見る** ― 先頭 8000 バイトだけの判定だと、
      NUL がもっと後ろにあるバイナリを「テキスト」と誤認する。
      残る限界: NUL を 1 つも含まないバイナリはテキスト扱いになる。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    for ($i = 0; $i -lt $bytes.Length; $i++) { if ($bytes[$i] -eq 0) { return $true } }
    return $false
}

function Convert-UappTextToLf {
    <#
      .SYNOPSIS
      配布ツリーのテキストファイルの改行を LF へ揃える（issue #55）。

      .DESCRIPTION
      **配布物の改行が「どの OS で梱包したか」で変わっていた**。Windows は
      `core.autocrlf=true` で作業ツリーが CRLF になるので、そこから梱包すると
      zip の中身が CRLF になる（mac で梱包すれば LF）。

      導入先が Windows でコミットしていると blob は LF なので、
      **mac で installer を回した瞬間にキット所有ファイルが全行差し替えに見える**
      （導入先の実測: 通常 diff 14,504 行 / `--ignore-cr-at-eol` 1,224 行）。
      差分レビューが成立しない。

      .NOTES
      **バイト列のまま CR を落とす**（文字コードを解釈し直すと BOM や不正なバイト列で
      内容が変わる）。**BOM は保たれる** ― md は BOM ありが正、`.ps1` は BOM なしが正、
      という使い分けを壊さない。
      `kit-manifest.json` は元から LF 正規化後のハッシュを取るので、照合は影響を受けない。
    #>
    param([Parameter(Mandatory)][string]$Root)
    $changed = 0
    # **Get-UappTreeFile はフルパスの文字列を返す**（FileInfo ではない）
    foreach ($file in (Get-UappTreeFile -Path $Root)) {
        if (Convert-UappFileToLf -Path $file) { $changed++ }
    }
    return $changed
}

function Convert-UappFileToLf {
    <#
      .SYNOPSIS
      1 ファイルの改行を LF へ揃える。変換したら $true、しなければ $false。

      .NOTES
      **バイト列のまま CR を落とす**（文字コードを解釈し直すと BOM や不正なバイト列で
      内容が変わる）。バイナリは触らない。
      **installer が生成するファイル**（`e2e-config.json` / `kit-manifest.json`）にも要る ―
      どちらも導入先で git 管理されるので、CRLF のままだと
      キット所有ファイルと同じ差分ノイズが出る。
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if (Test-UappBinaryFile -Path $Path) { return $false }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $out = New-Object System.Collections.Generic.List[byte]
    $hit = $false
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -eq 13 -and ($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 10) {
            $hit = $true; continue
        }
        $out.Add($bytes[$i])
    }
    if ($hit) { [System.IO.File]::WriteAllBytes($Path, $out.ToArray()) }
    return $hit
}

function Copy-UappKitDoc05 {
    <#
      .SYNOPSIS
      docs\05-install-to-project.md を「キット同梱の形」に直してコピーする
      （開発リポジトリにしか無い文書へのリンクを、キット内で意味の通る書き方へ置き換える）。

      .NOTES
      **Get-UappDevOnlyScript と同じ理由でここに置く** ― 配布経路が 2 つあるため:
        package-kit.ps1 …… zip を作るとき
        install-to-project.ps1 … 開発リポジトリから直接導入するとき
      **以前は package-kit 側にしか置換が無かった**ので、開発リポジトリ経由で導入すると
      キットには同梱されない `06-release.md` と、キット内では `ai-loop.md` へ改名される
      `04-ai-loop.md` を指すリンクが、そのまま導入先へ届いていた
      （2026-08-25 に docs/06 の項目 2b＝**開発リポジトリ経由の導入も 1 回通す**、で発見。
      **展開 zip からの検証では原理的に捕まらない向き**）。

      置換は**冪等**（既に置換済みの文面は変わらない）なので、zip レイアウトから呼んでも
      内容は変わらない ― その結果、**2 経路の kit-manifest.json のハッシュが一致する**。
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    $text = Get-Content -LiteralPath $Source -Raw
    $text = $text `
        -replace '\[docs/04-ai-loop\.md\]\(04-ai-loop\.md\)', '[docs/ai-loop.md](ai-loop.md)' `
        -replace '\[06-release\.md\]\(06-release\.md\)', '開発リポジトリの docs/06-release.md'
    # **BOM 付きで書く**（md は BOM ありがこのリポジトリの規約）。
    # `Get-Content -Raw` は BOM を落とすので、**明示しないと BOM なしで配られる** ―
    # 実際そうなっていて、**配布物だけ規約から外れていた**（mac が実測して発見）。
    # `utf8BOM` は PowerShell 7 以降。キットは pwsh 7 が前提なので使える
    Set-Content -LiteralPath $Destination -Value $text -NoNewline -Encoding utf8BOM
}

function ConvertTo-UappProcessArgument {
    <#
      .SYNOPSIS
      `Start-Process -ArgumentList` へ渡す前に、引数を 1 個ずつ引用する。

      .NOTES
      **`Start-Process -ArgumentList` は配列を空白で結合するだけで引用しない**ので、
      空白を含む引数（`D:\Proj With Space\app.apk` など）は**そのまま渡すと割れる**。
      規則は Format-CliArg と同じ: `"` の直前の `\` は連続ぶんだけ倍にして `\"` で退避し、
      末尾の `\` も倍にする（.NET の引数文字列の解釈規則は Unix でも同じ）。

      **この関数を作った理由**（2026-09-12・レビュー 2 本が独立に実測）: 同じ規則が
      `Start-UappBackgroundProcess` の中にだけ書かれていて、あとから作った `Invoke-UappAdb` へ
      適用されていなかった。`adb install` の APK パスに空白があると 3 引数に割れ、
      **導入先の Unity プロジェクトのパスに空白があるだけで必ず失敗する**（この開発リポの
      パスには空白が無いので、ここでは絶対に踏めない）。**引用が要る場所は 1 か所にまとめる**。
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ArgumentList)
    $out = foreach ($a in $ArgumentList) {
        $escaped = [regex]::Replace($a, '(\\*)"', { param($m) ($m.Groups[1].Value * 2) + '\"' })
        $escaped = [regex]::Replace($escaped, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
        '"' + $escaped + '"'
    }
    return @($out)
}

function Start-UappBackgroundProcess {
    <#
      .SYNOPSIS
      呼び出し元のコンソールを汚さずにプロセスをバックグラウンド起動し、Process オブジェクトを返す。

      .NOTES
      `Start-Process -WindowStyle Hidden` は **Windows 専用**で、mac / Linux では
      「このエディションではサポートされない」例外で落ちる（pwsh 7.6 で実測）。
      かといって単に外すと、Unix では子プロセスの標準出力が呼び出し元の端末へ混ざる。
      OS ごとに実績のある形へ寄せる:
        Windows … 従来どおり隠しウィンドウ（出力は捨てる。既存の検証済み挙動を変えない）
        Unix    … 標準出力を LogPath へ、標準エラーを LogPath + ".err" へリダイレクト
                  （同じファイルには向けられない仕様のため 2 本になる）
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [Parameter(Mandatory)][string]$LogPath
    )
    $quoted = ConvertTo-UappProcessArgument $ArgumentList
    # **前回の標準エラーは、ここで消す**（2026-09-12・mac の提案）。呼び手の責務にしておくと
    # 「入口で畳む」という誤りを書く動機が残る ― 実際に一度書いて、畳んだ本文が直後の
    # -RedirectStandardOutput の truncate で消えた。**規則で禁じるより、書く理由を無くす**。
    # 呼び手に残るのは「終了後に Merge-UappErrLog で畳む」1 つだけになる
    Remove-Item -LiteralPath ($LogPath + ".err") -Force -ErrorAction SilentlyContinue
    # **作業ファイル（`.err.merging`）も消す**（mac の指摘 2026-09-13）。`Merge-UappErrLog` は残っていた作業ファイルを
    # 畳むので、ここで消さないと**前の走行が中断で残した標準エラーが、今回の走行の `.log` に混ざる**
    # （読み手は走行を見分けられない）。「入口で両方消す／終了後に両方畳む」で揃える
    Remove-Item -LiteralPath ($LogPath + ".err.merging") -Force -ErrorAction SilentlyContinue
    if (Test-UappWindows) {
        return Start-Process -FilePath $FilePath -ArgumentList $quoted -PassThru -WindowStyle Hidden
    }
    return Start-Process -FilePath $FilePath -ArgumentList $quoted -PassThru `
        -RedirectStandardOutput $LogPath -RedirectStandardError ($LogPath + ".err")
}

function Merge-UappErrLog {
    <#
      .SYNOPSIS
      Start-UappBackgroundProcess が分けて書いた <LogPath>.err を <LogPath> の末尾へ畳み、.err を消す。
      畳む中身があったときだけ $true。

      .NOTES
      Unix では標準出力と標準エラーを同じファイルへ向けられない（.NET の仕様）ので 2 本になる。
      **呼び手が .log だけを読むと、子が投げた例外の本文がどこにも現れない** ―
      mac の観測（2026-09-12）: iOS 相が失敗したのに verify-ios-*.log は 5 行で終わっており、
      エラー文は案内もされないまま .err にあった。**子の終了後に必ずこれを通す**。
      Windows 分岐は出力を捨てるので .err は無く、何もしないで $false を返す。

      **起動の前に呼んではいけない**（mac の実測 2026-09-12）。畳んだ本文は `.log` の末尾に入るが、
      次の `Start-UappBackgroundProcess` が `-RedirectStandardOutput` で**その `.log` を truncate する**ので
      消える。**入口の掃除は `Start-UappBackgroundProcess` 自身がやる**ので、
      **呼び手がすることは「子が終わってから畳む」だけ**（2026-09-13 に呼び手側の掃除を撤去した）。
    #>
    param([Parameter(Mandatory)][string]$LogPath)
    $errPath = $LogPath + ".err"
    # **消費は 1 回で確定させる**（codex 2026-09-13）。以前は「読む → 追記 → 削除（失敗は黙殺）」で、
    # **削除に失敗しても true を返していた**ので、もう一度呼ばれると同じ本文を二重に追記した。
    # **先に作業名へ移す**と、移せた回だけが消費した回になる（移せなければ `.err` は手つかずで残る＝情報を失わない）。
    # `Test-Path` も try の中に入れる（外で例外になると呼び手へ漏れる）
    $foldedAny = $false   # catch からも返すので try の外で初期化する
    try {
        $consumed = $errPath + ".merging"
        $name = Split-Path $errPath -Leaf
        # **中断で残った作業ファイルは、読まずに消さない**（移してから削除するまでの間に落ちた回の
        # 標準エラーはここにしか無い。以前は黙って消していた。2026-09-13 の差分読み）。
        # 起動時に `Start-UappBackgroundProcess` が `.err` と一緒に消すので、**ふつうは同じ走行の中で畳みが中断したぶん**。
        # ただしその削除は失敗を黙殺するので、**別の走行のぶんではないと断定しない**（区切り行にもそう書く。mac の指摘）。
        # 時系列どおり `.merging` → `.err` の順に畳む。
        # **先に畳みきってから消す**ので、追記に失敗すれば作業ファイルはそのまま残る。
        # **追記には必ず -ErrorAction Stop を付ける** ― 呼び手の `$ErrorActionPreference` が Continue（verify-all）だと
        # Add-Content の失敗が catch に入らず次の削除へ進み、**本文を .log に入れないまま消していた**（実験レビューが実測 2026-09-13）
        if (Test-Path -LiteralPath $consumed) {
            $stale = [System.IO.File]::ReadAllText($consumed)
            if (-not [string]::IsNullOrWhiteSpace($stale)) {
                Add-Content -LiteralPath $LogPath -Value ("`n--- 標準エラー（畳みが中断して残ったぶん。起動時に消せなかった場合は直前の走行のものの可能性があります。$name.merging より） ---`n" + $stale) -ErrorAction Stop
                $foldedAny = $true
            }
            Complete-UappConsumedErrLog -Path $consumed
        }
        if (-not (Test-Path -LiteralPath $errPath)) { return $foldedAny }
        Move-Item -LiteralPath $errPath -Destination $consumed -Force -ErrorAction Stop
        $text = [System.IO.File]::ReadAllText($consumed)
        $hasText = -not [string]::IsNullOrWhiteSpace($text)
        if ($hasText) {
            Add-Content -LiteralPath $LogPath -Value ("`n--- 標準エラー（$name より。子プロセスの例外はここに出る） ---`n" + $text) -ErrorAction Stop
            $foldedAny = $true
        }
        Complete-UappConsumedErrLog -Path $consumed
        return [bool]$foldedAny
    } catch {
        # **畳めなくても本流を壊さない**。`finally` から呼ばれることがあるので、
        # **警告そのものが例外にならないようにする**（`$WarningPreference = 'Stop'` だと
        # Write-Warning が送出し、本来の結果や例外を上書きする。codex 2026-09-13）
        try { Write-Warning "標準エラーのログを畳めませんでした: $errPath（$_）" } catch { }
        # 途中まで畳めていたらそれを返す（残っていた作業ファイルは入ったのに false、という食い違いを出さない）
        return [bool]$foldedAny
    }
}

function Complete-UappConsumedErrLog {
    <#
      .SYNOPSIS
      畳み終えた作業ファイル（`<log>.err.merging`）を片付ける。消せなければ別名へ退避する。

      .NOTES
      **消せないまま `.merging` の名前で残すと、次の `Merge-UappErrLog` が同じ本文をもう一度畳む**
      （実験レビューが実測 2026-09-13。ウイルス対策ソフト等が一時的に掴んだとき）。
      別名（`.done-<guid>`）へ移せれば二度と拾われない。移すこともできなければ、二重になりうることを警告で残す。
    #>
    param([Parameter(Mandatory)][string]$Path)
    try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop; return } catch { }
    try { Move-Item -LiteralPath $Path -Destination ($Path + ".done-" + [guid]::NewGuid().ToString("N")) -Force -ErrorAction Stop; return } catch { }
    try { Write-Warning "畳み終えた作業ファイルを片付けられませんでした（次に畳むとき同じ本文がもう一度入ります）: $Path" } catch { }
}

function Resolve-UappFsPath {
    <#
      .SYNOPSIS
      相対パスを **PowerShell の位置（$PWD）基準**で絶対パスにする。

      .NOTES
      .NET の `System.IO` API は相対パスを **`[Environment]::CurrentDirectory`** で解決するが、
      PowerShell の `Set-Location` はそれを更新しない。相対パスをそのまま .NET へ渡すと
      **別の場所を見て「無い」と判断し、黙って何もしない** ―
      `[ ]` を含むパスで踏んだのと同じ「例外も出ないので成功したと思い込む」クラス（issue #37）。
      **実測**（レビューで発覚）: `$PWD=/usr` / `CurrentDirectory=<repo>` のとき
      `Test-Path -LiteralPath bin` は True、`[IO.Directory]::Exists("bin")` は False。
      .NET へ寄せた関数は、**必ずこれを通してから**渡すこと。
    #>
    param([Parameter(Mandatory)][string]$Path)
    return [System.IO.Path]::GetFullPath($Path, (Get-Location -PSProvider FileSystem).ProviderPath)
}

# --- ディレクトリ操作を .NET へ寄せる理由（下の 4 関数に共通） -----------------
# **PowerShell の FileSystem プロバイダは、パス末尾の要素を親ディレクトリの列挙に対して
# 大小文字を無視して照合し、複数当たっても先頭を無条件に採用する**
# （`FileSystemProvider.GetCorrectCasedPath()` が `Directory.GetFileSystemEntries(親, 要素)` の
# `entries[0]` を採る。`NormalizePath()` から呼ばれるのでプロバイダ経由の操作すべてに効く）。
# 結果として `Remove-Item -LiteralPath <dir> -Recurse` や `Get-ChildItem -LiteralPath <dir>` が
# **大小文字だけ違う隣のディレクトリ**を消したり列挙したりする。**`-LiteralPath` でも防げない**
# （`-LiteralPath` はワイルドカード解釈を止めるだけで、この正規化は通る）。
#   - 一次情報: <https://github.com/PowerShell/PowerShell/issues/13939>
#     （報告は Windows の `fsutil file setCaseSensitiveInfo` 環境で `rmdir hh` が `HH` を消す。
#     ラベルは Area-FileSystem-Provider、**Resolution-No Activity で自動クローズ＝未修正**。
#     原因の特定はメンテナ jborean93 のコメント。**この issue 自身は `-Recurse` にも
#     `-LiteralPath` にも `Get-ChildItem` にも言及していない**）
#   - 実装: `src/System.Management.Automation/namespaces/FileSystemProvider.cs`
# **.NET の API（`Directory.Delete` / `EnumerateFiles` / `GetFileSystemEntries`）は
# 指定どおりの実体を見る**（macOS 26.6 / pwsh 7.6.4 / case-sensitive APFS で両方向とも実測）。
# だからここでは .NET へ寄せる ― **プロバイダ側の問題であって .NET の仕様の問題ではない**。
#
# **どちらが犠牲になるかは親ディレクトリの生の列挙順で先に来た側**で、名前の対によって変わる
# （実測: `Xx`/`xX` と `Cc`/`cC` は誤り、`Bb`/`bB` と `Ee`/`eE` は偶然正しい。作成順には依存しない）。
# **つまり「大文字側が消える」ではないし、名前の対によっては検証が偶然通る**。
#
# **`Remove-Item <dir> -Force`（`-Recurse` なし）も同じ誤解決をする**うえ、隣が非空だと
# 「has children and the Recurse parameter was not specified」の**対話待ちでハングする**
# （`$ErrorActionPreference=Stop` でも抑止されない。実測）。
# **check-portability が機械で拾えるのは `-Recurse` の付いた形まで**なので、
# ディレクトリを消す・列挙する箇所は必ずこの下の関数を使うこと。
#
# **未対処**: `Get-ChildItem` に `-Filter`／glob を渡している箇所（`build-ios.ps1` /
# `run-ios-e2e.ps1` の `*.app` 探索など）は、列挙の意図があるのでそのまま残している。
# 大小文字違いの兄弟ディレクトリがある環境では同じ誤解決を起こしうる。

function Test-UappDirEmpty {
    <#
      .SYNOPSIS
      ディレクトリが空か（隠し項目も含めて 1 件も無いか）を返す。**存在しなければ $false**。

      .NOTES
      戻り値の意味は「空であることを確かめられた」。非存在を $false にしているのは、
      呼び出し側が「空なら畳む」に使うため（無いものは畳まなくてよい）。
      `Get-ChildItem` で数えないのは上のコメントの理由。隠し項目も含むので `-Force` 相当。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $p = Resolve-UappFsPath $Path
    if (-not [System.IO.Directory]::Exists($p)) { return $false }
    return (@([System.IO.Directory]::GetFileSystemEntries($p)).Count -eq 0)
}

function Test-UappReparsePoint {
    # symlink / ジャンクションか（Unix の symlink にも ReparsePoint が立つ）。判定できなければ $false
    param([Parameter(Mandatory)][string]$Path)
    try { return [bool]([System.IO.File]::GetAttributes($Path) -band [System.IO.FileAttributes]::ReparsePoint) }
    catch { return $false }
}

function Get-UappTreeItemInternal {
    <#
      .SYNOPSIS
      Get-UappTreeFile / Get-UappTreeDirectory の共通実装。

      .NOTES
      **既定はリンクを辿らない**。`SearchOption.AllDirectories` は**ディレクトリの symlink を
      辿る**ため（<https://learn.microsoft.com/en-us/dotnet/api/system.io.searchoption>）、
      これを削除系の列挙に使うと**リンク先の実ファイルを消す**。置き換え前の
      `Get-ChildItem -Recurse`（`-FollowSymlink` なし）は辿らなかったので、既定を合わせないと
      退行になる ― 実際に一度そう書いて外部レビューに指摘された。
      **辿るのは robocopy `/E` に合わせる `Copy-UappTree` だけ**（`-FollowSymlink` で明示）。
      リンクしたディレクトリ**自体**は列挙に含める（その下へ降りないだけ）。
    #>
    param([Parameter(Mandatory)][string]$Path, [ValidateSet("File", "Directory")][string]$Kind,
          [switch]$NoRecurse, [switch]$FollowSymlink)
    $p = Resolve-UappFsPath $Path
    if (-not [System.IO.Directory]::Exists($p)) { return @() }
    if ($NoRecurse) {
        return @(if ($Kind -eq "File") { [System.IO.Directory]::EnumerateFiles($p) }
                 else { [System.IO.Directory]::EnumerateDirectories($p) })
    }
    if ($FollowSymlink) {
        $opt = [System.IO.SearchOption]::AllDirectories
        return @(if ($Kind -eq "File") { [System.IO.Directory]::EnumerateFiles($p, "*", $opt) }
                 else { [System.IO.Directory]::EnumerateDirectories($p, "*", $opt) })
    }
    $out = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($p)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        if ($Kind -eq "File") { foreach ($f in [System.IO.Directory]::EnumerateFiles($d)) { $out.Add($f) } }
        foreach ($sub in [System.IO.Directory]::EnumerateDirectories($d)) {
            if ($Kind -eq "Directory") { $out.Add($sub) }
            if (-not (Test-UappReparsePoint $sub)) { $stack.Push($sub) }
        }
    }
    return @($out)
}

function Get-UappTreeFile {
    <#
      .SYNOPSIS
      ディレクトリ配下のファイルの**フルパス文字列**を返す（既定は再帰・**リンクを辿らない**）。
      無ければ空配列。
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$NoRecurse, [switch]$FollowSymlink)
    return Get-UappTreeItemInternal -Path $Path -Kind File -NoRecurse:$NoRecurse -FollowSymlink:$FollowSymlink
}

function Get-UappTreeDirectory {
    <#
      .SYNOPSIS
      ディレクトリ配下のディレクトリの**フルパス文字列**を返す（既定は再帰・**リンクを辿らない**）。
      無ければ空配列。
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$NoRecurse, [switch]$FollowSymlink)
    return Get-UappTreeItemInternal -Path $Path -Kind Directory -NoRecurse:$NoRecurse -FollowSymlink:$FollowSymlink
}

function Get-UappTreeEntry {
    <#
      .SYNOPSIS
      ディレクトリ直下の項目（ファイル・ディレクトリ）の**フルパス文字列**を返す。無ければ空配列。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $p = Resolve-UappFsPath $Path
    if (-not [System.IO.Directory]::Exists($p)) { return @() }
    return @([System.IO.Directory]::GetFileSystemEntries($p))
}

function Remove-UappTree {
    <#
      .SYNOPSIS
      ファイル／ディレクトリを削除する（ディレクトリは再帰）。**無ければ何もしない**（冪等）。

      .NOTES
      `Remove-Item -Recurse` を使わない理由は上のコメント。

      **`Remove-Item -Recurse -Force` との差**（レビューで突き合わせ・実測）:
      存在しないパスは例外にせず何もしない（`Remove-Item` は ItemNotFoundException）。
      それ以外 ― ファイル対象／ディレクトリへの symlink（リンクだけ消えて先は残る）／
      ツリー内部の symlink を辿らない／末尾の区切り／Unix の 444 ファイル ― は同じ挙動。
      **「無いから何もしない」と「パスを間違えたから何もしない」が表示上は同じ**なので、
      消えたことを確かめたい呼び出し側は事前に `Test-Path` を取ること。

      **Windows の読み取り専用**: `Directory.Delete` は読み取り専用ファイルで失敗する
      （`Remove-Item -Force` は落としてくれる）。揃えるため Windows でだけ先に落とすが、
      **落とすのは ReadOnly だけ**（`FileAttributes.Normal` を代入すると Hidden / System まで
      落ち、削除が途中で失敗したときに**属性だけ書き換わったファイルが対象に残る**）。
      **この分岐は Windows でのみ実行されるため mac では未検証**。
    #>
    param([Parameter(Mandatory)][string]$Path)
    $p = Resolve-UappFsPath $Path
    if ([System.IO.File]::Exists($p)) {
        Clear-UappReadOnly $p
        [System.IO.File]::Delete($p)
        return
    }
    if (-not [System.IO.Directory]::Exists($p)) { return }
    if (Test-UappWindows) {
        # 読み取り専用が 1 つでも残っていると Directory.Delete が途中で落ちる
        # （git の pack ファイル等で実際に起きる）。落とせないものは無視して本体へ進み、
        # 本当に消せなければ Directory.Delete 側の例外で分かる
        foreach ($f in (Get-UappTreeFile $p)) { Clear-UappReadOnly $f }
    }
    [System.IO.Directory]::Delete($p, $true)
}

function Clear-UappReadOnly {
    # 読み取り専用属性**だけ**を落とす（Windows 用。他の属性は保つ）。失敗は無視する
    param([Parameter(Mandatory)][string]$Path)
    try {
        $attr = [System.IO.File]::GetAttributes($Path)
        if ($attr -band [System.IO.FileAttributes]::ReadOnly) {
            [System.IO.File]::SetAttributes($Path, ($attr -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
    } catch { }
}

function Copy-UappTree {
    <#
      .SYNOPSIS
      ディレクトリを再帰コピーする（robocopy /E の代替。**robocopy は Windows 専用**）。

      .NOTES
      robocopy と同じく「宛先にある余分なファイルは消さない」追加型。
      失敗したら例外を投げる（呼び出し元は $ErrorActionPreference = "Stop" 前提）。

      **robocopy /E に合わせるために要るもの**（外すと静かに欠ける）:
      - 隠し項目も列挙する。**Unix では `.` で始まる名前が隠し扱い**なので、
        落とすと mac でドットファイルが無言で配布から落ちる
      - ディレクトリのシンボリックリンクの先も辿る（robocopy は `/SL` を付けない限り辿る）。
        辿らないとリンク配下が丸ごと欠落する
      - 空ディレクトリも作る … `/E` は空ディレクトリを含める契約

      列挙は **`Get-UappTreeDirectory` / `Get-UappTreeFile` に `-FollowSymlink` を付けて**行う
      （**この関数だけが辿る**。既定は辿らない ― 削除系の列挙が辿るとリンク先を消すため）。
      `Get-ChildItem -LiteralPath <dir>` は**大小文字だけ違う隣のディレクトリを列挙する**
      ことがあり、**返る `FullName` もそちら側**なので、コピー元を丸ごと取り違える
      （上のコメントの理由。実測で「隣の中身だけがコピーされる」ことを確認）。
      .NET の列挙は隠し項目を含み、ディレクトリの symlink も辿る（robocopy と同じ契約）
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [string[]]$ExcludeDirectory = @()
    )
    if (-not (Test-Path -LiteralPath $Source)) { throw "コピー元がありません: $Source" }
    $srcRoot = (Resolve-Path -LiteralPath $Source).Path
    New-Item -ItemType Directory -Force $Destination | Out-Null

    # 空ディレクトリを含めて構造を先に作る（除外ディレクトリ自身とその配下は作らない）
    foreach ($dir in (Get-UappTreeDirectory $srcRoot -FollowSymlink)) {
        $relDir = $dir.Substring($srcRoot.Length).TrimStart('\', '/')
        if ($ExcludeDirectory.Count -gt 0) {
            $segments = @($relDir -split '[\\/]+')
            if (@($segments | Where-Object { $ExcludeDirectory -contains $_ }).Count -gt 0) { continue }
        }
        $destDir = Join-UappPath $Destination $relDir
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force $destDir | Out-Null }
    }

    foreach ($file in (Get-UappTreeFile $srcRoot -FollowSymlink)) {
        $rel = $file.Substring($srcRoot.Length).TrimStart('\', '/')
        if ($ExcludeDirectory.Count -gt 0) {
            # 除外はディレクトリ名の一致で見る（相対パスの最後の要素＝ファイル名は対象外）
            $dirSegments = @($rel -split '[\\/]+')
            if ($dirSegments.Count -gt 1) {
                $dirSegments = $dirSegments[0..($dirSegments.Count - 2)]
                if (@($dirSegments | Where-Object { $ExcludeDirectory -contains $_ }).Count -gt 0) { continue }
            }
        }
        $dest = Join-UappPath $Destination $rel
        $destDir = Split-Path $dest -Parent
        if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Force $destDir | Out-Null
        }
        Copy-Item -LiteralPath $file -Destination $dest -Force
    }
}

<#
.SYNOPSIS
  Unity のプロセスが**モーダルダイアログで止まっていないか**を判定する。

.DESCRIPTION
  **測っているのは「無効化された可視ウィンドウがあるか」だけ**で、モーダルの有無そのものではない。
  モーダルダイアログは表示されている間オーナーを無効化する（EnableWindow(owner, FALSE)）ので
  強い手がかりになるが、**同じ状態は長時間処理の UI ロックでも作れる**
  （レビューで `$form.Enabled = $false` だけの対照を作られ、blocked=$true になることを実測された。
  `EditorUtility.DisplayProgressBar` が該当するかは**未検証**）。だから返り値の名前も
  `disabledWindowExists` にしてあり、**呼び手は「止まっている」と断定しないこと**。
  ウィンドウのタイトルでは判定しない ―
  **ダイアログの文言は Unity の版・言語・出どころで変わる**ので、名前で当てにいくと必ず取りこぼす。

  この判定が要る理由（2026-09-08 に実測）:
  `com.unity.inputsystem` が入っていて activeInputHandler が 0 のプロジェクトを **GUI で開くと**、
  Input System が「Do you want to enable the backends?」の Warning ダイアログを出して止まることがある
  （パッケージ実装 InputSystem.cs の ShowRestartWarning）。**毎回出るとは限らない** ―
  条件は `!newInputBackendsCheckedAsEnabled && !newSystemBackendsEnabled && !Application.isBatchMode` で、
  **フラグを立てる行は if の外にある**ので batchmode を 1 回通すだけでも立つ。
  2026-09-08 の実測でも、1 度目の GUI 起動では出て、2 度目では出なかった（**出る条件は確定していない**）。このとき **Unity CLI の `unity status` は `ready` を返す**が、
  メインスレッドはコマンドを処理できないので、ブリッジは接続だけ成立して応答が返らない。
  ＝**「pipeline が ready」は「コマンドを実行できる」の根拠にならない**（issue #20 と同じ型）。

.OUTPUTS
  determinable / disabledWindowExists / windows（見えているトップレベルウィンドウのタイトル）を持つオブジェクト。
  **判定できない環境では determinable=$false を返す**（$false を「止まっていない」と読ませないため）。
  macOS は未実装 ― CGWindowList は Unity のウィンドウ名を空で返し、System Events は
  ウィンドウ数 0 を返す（2026-08-26 に実測）ので、**同じやり方は成立しない**。
#>
function Test-UappEditorModalBlocked {
    param([Parameter(Mandatory)][int]$ProcessId)

    if (-not $IsWindows) {
        return [pscustomobject]@{ determinable = $false; disabledWindowExists = $false; windows = @()
                                  reason = "この OS ではウィンドウ列挙による判定を実装していない" }
    }

    if (-not ('UappWin32' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class UappWin32 {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder s, int n);
}
'@
    }

    $found = New-Object System.Collections.ArrayList
    $callback = [UappWin32+EnumProc]{
        param($hWnd, $lParam)
        # **$pid は PowerShell の読み取り専用の自動変数**なので使えない（代入で例外になる）
        $ownerPid = 0
        [void][UappWin32]::GetWindowThreadProcessId($hWnd, [ref]$ownerPid)
        if ($ownerPid -eq $ProcessId -and [UappWin32]::IsWindowVisible($hWnd)) {
            $sb = New-Object System.Text.StringBuilder 512
            [void][UappWin32]::GetWindowTextW($hWnd, $sb, 512)
            $title = $sb.ToString()
            if (-not [string]::IsNullOrWhiteSpace($title)) {
                [void]$found.Add([pscustomobject]@{
                    title   = $title
                    enabled = [UappWin32]::IsWindowEnabled($hWnd)
                })
            }
        }
        return $true
    }

    try {
        if (-not [UappWin32]::EnumWindows($callback, [IntPtr]::Zero)) {
            return [pscustomobject]@{ determinable = $false; disabledWindowExists = $false; windows = @()
                                      reason = "ウィンドウ列挙に失敗した" }
        }
    } catch {
        return [pscustomobject]@{ determinable = $false; disabledWindowExists = $false; windows = @()
                                  reason = "ウィンドウ列挙で例外: $($_.Exception.Message)" }
    }

    # **無効化されたウィンドウが 1 枚でもあれば、それを止めているモーダルが居る**
    # **ウィンドウが 1 枚も見えないなら「無い」ではなく「判定できない」**。
    # 起動途中でメインウィンドウが未生成の Unity や、別のウィンドウステーション
    #（タスクスケジューラのセッション 0 など）では常に 0 枚になる ―
    # そこで $false を返すと、**観測していないことを「観測してなかった」と報告する**ことになる
    if ($found.Count -eq 0) {
        return [pscustomobject]@{ determinable = $false; disabledWindowExists = $false; windows = @()
                                  reason = "可視ウィンドウが 1 枚も見えない（起動途中か、別のウィンドウステーション）" }
    }

    $disabled = @($found | Where-Object { -not $_.enabled })
    return [pscustomobject]@{
        determinable = $true
        disabledWindowExists = [bool]($disabled.Count -gt 0)
        windows      = @($found | ForEach-Object { $_.title })
        reason       = $(if ($disabled.Count -gt 0) {
                            "無効化されたウィンドウ: " + (($disabled | ForEach-Object { $_.title }) -join " / ")
                        } else { "無効化されたウィンドウは無い" })
    }
}
