<#
    FankhauserLibrary.ps1 - Windows GUI for Fankhauser Audio.

    Uploads large audiobooks over SSH/SCP (bypasses Cloudflare's ~100 MB cap)
    and registers them via /app/library-tool.js (chapters, duration, transcode).

    Why PowerShell (not a rewrite): this is a one-person Windows admin tool.
    Windows already has PowerShell + OpenSSH; the heavy lifting (DB, ffprobe,
    ffmpeg) stays in Node on the server. A C#/Electron/Python client would add
    a second runtime for no gain.

    Requirements (Windows):
      - OpenSSH client (Win10/11). Key-based auth; BatchMode is on, so a
        password prompt will fail fast instead of hanging the GUI.

    Requirements (server, one-time - see README):
      - /app/library-tool.js deployed
      - NOPASSWD sudo rule for: /usr/bin/node /app/library-tool.js *

    Run (preferred):
      double-click FankhauserLibrary.cmd
    Or:
      powershell -STA -ExecutionPolicy Bypass -File .\FankhauserLibrary.ps1

    Logs: %APPDATA%\FankhauserAudio\library.log
    Connection settings: %APPDATA%\FankhauserAudio\library.json
#>

$script:LogDir  = Join-Path $env:APPDATA 'FankhauserAudio'
$script:LogFile = Join-Path $script:LogDir 'library.log'

function Write-LibLog([string]$msg) {
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) {
            New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
        }
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
        if ($script:LogBox) {
            $script:LogBox.AppendText(('[{0}] {1}{2}' -f (Get-Date -Format 'HH:mm:ss'), $msg, [Environment]::NewLine))
        }
    }
    catch { }
}

function Show-StartupError($err) {
    $text = if ($null -eq $err) { 'Unknown startup error.' } else { ($err | Out-String).Trim() }
    Write-LibLog ("STARTUP FAILED: " + $text)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        [System.Windows.Forms.MessageBox]::Show(
            ($text + [Environment]::NewLine + [Environment]::NewLine + 'Log: ' + $script:LogFile),
            'Fankhauser Library failed to start',
            'OK', 'Error') | Out-Null
    }
    catch {
        Write-Host $text
        Write-Host ("Log: " + $script:LogFile)
    }
}

trap {
    Show-StartupError $_
    break
}

Write-LibLog ("starting  PS={0}  STA={1}  file={2}" -f $PSVersionTable.PSVersion, [System.Threading.Thread]::CurrentThread.GetApartmentState(), $PSCommandPath)

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-LibLog 'not STA - relaunching powershell.exe -STA'
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath
    ) -Wait -PassThru
    exit $p.ExitCode
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Server      = 'fankhaudible'
$script:User        = 'fankadmin'
$script:NodePath    = '/usr/bin/node'
$script:IncomingDir = '/home/fankadmin/incoming'
$script:ToolPath    = '/app/library-tool.js'
$script:Books       = @()
$script:RemoteBusy  = $false
$script:ActiveTimer = $null
$script:ActiveJob   = $null
$script:ConfigPath  = Join-Path $env:APPDATA 'FankhauserAudio\library.json'

# ---------- config persist ----------
function Import-LibraryConfig {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { return }
    try {
        $c = Get-Content -LiteralPath $script:ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($c.Server)      { $script:Server      = [string]$c.Server }
        if ($c.User)        { $script:User        = [string]$c.User }
        if ($c.NodePath)    { $script:NodePath    = [string]$c.NodePath }
        if ($c.IncomingDir) { $script:IncomingDir = [string]$c.IncomingDir }
        if ($c.ToolPath)    { $script:ToolPath    = [string]$c.ToolPath }
    }
    catch { }
}

function Export-LibraryConfig {
    Sync-Config
    $dir = Split-Path -Parent $script:ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = (@{
        Server      = $script:Server
        User        = $script:User
        NodePath    = $script:NodePath
        IncomingDir = $script:IncomingDir
        ToolPath    = $script:ToolPath
    } | ConvertTo-Json)
    [System.IO.File]::WriteAllText($script:ConfigPath, $json, (New-Object System.Text.UTF8Encoding $false))
}

Import-LibraryConfig

# ---------- UI helpers ----------
function Set-Status([string]$msg) {
    if ($script:StatusLabel) { $script:StatusLabel.Text = $msg }
    if ($script:Form) { $script:Form.Refresh() }
}

function Append-Log([string]$msg) {
    Write-LibLog $msg
}

function Set-Busy([bool]$busy) {
    $script:RemoteBusy = $busy
    $enabled = -not $busy
    foreach ($b in @(
        $script:BtnRefresh, $script:BtnTest, $script:BtnUpload, $script:BtnRegister,
        $script:BtnDiscard, $script:BtnNewBook, $script:BtnGuess
    )) {
        if ($b) { $b.Enabled = $enabled }
    }
    if ($script:Progress) {
        if ($busy) {
            try { $script:Progress.Style = 'Marquee' } catch { $script:Progress.Style = 'Continuous' }
            $script:Progress.Visible = $true
        }
        else {
            $script:Progress.Visible = $false
            try { $script:Progress.Style = 'Blocks' } catch { }
        }
    }
}

function Reset-RemoteBusyState { Set-Busy $false }

function Register-SafeClickHandler {
    param(
        [System.Windows.Forms.Button]$Button,
        [scriptblock]$Action
    )
    $Button.Add_Click({
        try { & $Action }
        catch [System.Management.Automation.PipelineStoppedException] {
            Reset-RemoteBusyState
            Append-Log 'Operation interrupted (console Ctrl+C). Try again, or close and reopen the app.'
            Set-Status 'Interrupted - ready.'
        }
        catch {
            Append-Log ("ERROR: " + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Error', 'OK', 'Error') | Out-Null
        }
    }.GetNewClosure())
}

function Install-CtrlCHandler {
    [Console]::add_CancelKeyPress({
        param($sender, $e)
        $e.Cancel = $true
        Write-LibLog 'Ctrl+C ignored. Close the window to exit, or wait for the server job to finish.'
    })
}

function Format-Duration([int]$secs) {
    $ts = [TimeSpan]::FromSeconds($secs)
    if ($ts.TotalHours -ge 1) { return ('{0}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0}:{1:D2}' -f $ts.Minutes, $ts.Seconds)
}

function ConvertTo-RemoteQuoted([string]$s) {
    return ("'" + ($s -replace "'", "'\''") + "'")
}

function Get-SshTarget { return "$($script:User)@$($script:Server)" }

function Get-SshArgumentList([string]$RemoteCmd) {
    return @(
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=20',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=120',
        (Get-SshTarget),
        $RemoteCmd
    )
}

function Get-ToolCommand {
    param([string]$Subcommand, [string]$IncomingQuoted)
    $sudo = "sudo -n $($script:NodePath) $($script:ToolPath) $Subcommand"
    if ($PSBoundParameters.ContainsKey('IncomingQuoted') -and $IncomingQuoted) {
        return "$sudo $IncomingQuoted"
    }
    return $sudo
}

function ConvertFrom-ServerJson([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'No response from server. Check SSH connectivity, the node path, and the sudo rule.' }
    $start = $text.IndexOf('{')
    $end = $text.LastIndexOf('}')
    if ($start -lt 0 -or $end -le $start) { throw "Could not parse server response as JSON:`n$text" }
    $slice = $text.Substring($start, $end - $start + 1)
    try { return ($slice | ConvertFrom-Json) }
    catch { throw "Could not parse server response as JSON:`n$text" }
}

function ConvertTo-Utf8NoBomFile([string]$path, [string]$content) {
    [System.IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding $false))
}

function Sync-Config {
    if ($script:TbServer)   { $script:Server      = $script:TbServer.Text.Trim() }
    if ($script:TbUser)     { $script:User        = $script:TbUser.Text.Trim() }
    if ($script:TbNode)     { $script:NodePath    = $script:TbNode.Text.Trim() }
    if ($script:TbIncoming) { $script:IncomingDir = $script:TbIncoming.Text.Trim() }
}

# ---------- remote jobs (ssh/scp as child processes; poll on the UI thread) ----------
# BackgroundWorker cannot run PowerShell scriptblocks: those threads have no Runspace.

function Stop-JobTimer {
    if ($script:ActiveTimer) {
        $script:ActiveTimer.Stop()
        $script:ActiveTimer.Dispose()
        $script:ActiveTimer = $null
    }
}

function Start-JobTimer {
    Stop-JobTimer
    $t = New-Object System.Windows.Forms.Timer
    $t.Interval = 400
    $t.add_Tick({ Receive-ActiveJobTick })
    $script:ActiveTimer = $t
    $t.Start()
}

function Flush-JobStderr($job) {
    if (-not $job) { return }
    if ([string]::IsNullOrEmpty($job.StderrFile)) { return }
    if (-not (Test-Path -LiteralPath $job.StderrFile)) { return }
    $content = Get-Content -LiteralPath $job.StderrFile -Raw -ErrorAction SilentlyContinue
    if ($null -eq $content) { return }
    if ($content.Length -le $job.StderrPos) { return }
    $chunk = $content.Substring($job.StderrPos)
    $job.StderrPos = $content.Length
    foreach ($line in ($chunk -split "`n")) {
        $t = $line.Trim()
        if ($t) { Append-Log ("  server: " + $t) }
    }
}

function Start-UploadProcess($job) {
    $file = $job.Files[$job.Index]
    $name = [System.IO.Path]::GetFileName($file)
    Set-Status ("Uploading {0}/{1}: {2}" -f ($job.Index + 1), $job.Files.Count, $name)
    Append-Log ("Uploading {0}/{1}: {2}" -f ($job.Index + 1), $job.Files.Count, $name)
    $scpArgs = @(
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=20',
        '-o', 'ServerAliveInterval=30',
        $file,
        $job.Target
    )
    $job.Proc = Start-Process -FilePath 'scp' -ArgumentList $scpArgs -NoNewWindow -PassThru
}

function Complete-ActiveJob {
    $job = $script:ActiveJob
    if ($null -eq $job) { return }

    if ($job.Kind -eq 'upload') {
        $code = 0
        if ($job.Proc) { $code = $job.Proc.ExitCode }
        if ($code -ne 0) {
            Stop-JobTimer
            $script:ActiveJob = $null
            Reset-RemoteBusyState
            $name = [System.IO.Path]::GetFileName($job.Files[$job.Index])
            $msg = "scp failed for {0} (exit {1})" -f $name, $code
            Set-Status 'Error.'
            Append-Log ("UPLOAD FAILED: " + $msg)
            [System.Windows.Forms.MessageBox]::Show($msg, 'Upload failed', 'OK', 'Error') | Out-Null
            return
        }
        $job.Index = $job.Index + 1
        if ($job.Index -lt $job.Files.Count) {
            Start-UploadProcess $job
            return
        }
        Stop-JobTimer
        $script:ActiveJob = $null
        Reset-RemoteBusyState
        Append-Log ("Upload complete ({0} file(s))." -f $job.Files.Count)
        if ($job.OnComplete) { & $job.OnComplete }
        return
    }

    Flush-JobStderr $job
    $code = 0
    if ($job.Proc) { $code = $job.Proc.ExitCode }
    $stdout = ''
    $stderr = ''
    if ($job.StdoutFile -and (Test-Path -LiteralPath $job.StdoutFile)) {
        $stdout = Get-Content -LiteralPath $job.StdoutFile -Raw -ErrorAction SilentlyContinue
    }
    if ($job.StderrFile -and (Test-Path -LiteralPath $job.StderrFile)) {
        $stderr = Get-Content -LiteralPath $job.StderrFile -Raw -ErrorAction SilentlyContinue
    }
    $onComplete = $job.OnComplete
    $cleanup = $job.CleanupFiles
    Stop-JobTimer
    $script:ActiveJob = $null
    if ($cleanup) {
        try { Remove-Item -LiteralPath $cleanup -Force -ErrorAction SilentlyContinue } catch { }
    }
    Reset-RemoteBusyState
    if ($code -ne 0) {
        $msg = if ($stderr) { $stderr.Trim() } else { ("ssh exit code " + $code) }
        Set-Status 'Error.'
        Append-Log ("REMOTE FAILED: " + $msg)
        [System.Windows.Forms.MessageBox]::Show($msg, 'Server error', 'OK', 'Error') | Out-Null
        return
    }
    if ($onComplete) { & $onComplete $stdout }
}

function Receive-ActiveJobTick {
    try {
        $job = $script:ActiveJob
        if ($null -eq $job) { return }
        Flush-JobStderr $job
        if ($job.Proc) {
            $job.Proc.Refresh()
            if (-not $job.Proc.HasExited) { return }
        }
        Complete-ActiveJob
    }
    catch {
        Append-Log ("JOB TICK ERROR: " + $_.Exception.Message)
    }
}

function Start-RemoteJob {
    param(
        [string]$RemoteCmd,
        [string]$StatusMessage,
        [string]$StdinText,
        [scriptblock]$OnComplete
    )
    if ($script:RemoteBusy) {
        [System.Windows.Forms.MessageBox]::Show('A server operation is already running. Please wait.', 'Busy', 'OK', 'Information') | Out-Null
        return
    }

    Sync-Config
    Set-Busy $true
    Set-Status $StatusMessage
    Append-Log $StatusMessage

    if (-not [string]::IsNullOrEmpty($StdinText)) {
        $RemoteCmd = "cat | $RemoteCmd"
    }

    $stdoutFile = [System.IO.Path]::GetTempFileName()
    $stderrFile = [System.IO.Path]::GetTempFileName()
    $stdinFile  = $null
    if (-not [string]::IsNullOrEmpty($StdinText)) {
        $stdinFile = [System.IO.Path]::GetTempFileName()
        ConvertTo-Utf8NoBomFile $stdinFile $StdinText
    }

    $sshArgs = Get-SshArgumentList $RemoteCmd
    $psi = @{
        FilePath               = 'ssh'
        ArgumentList           = $sshArgs
        RedirectStandardOutput = $stdoutFile
        RedirectStandardError  = $stderrFile
        NoNewWindow            = $true
        PassThru               = $true
    }
    if ($stdinFile) { $psi.RedirectStandardInput = $stdinFile }
    $proc = Start-Process @psi

    $cleanup = @($stdoutFile, $stderrFile)
    if ($stdinFile) { $cleanup += $stdinFile }

    $script:ActiveJob = @{
        Kind         = 'ssh'
        Proc         = $proc
        StdoutFile   = $stdoutFile
        StderrFile   = $stderrFile
        StderrPos    = 0
        CleanupFiles = $cleanup
        OnComplete   = $OnComplete
    }
    Start-JobTimer
}

function Start-UploadJob {
    param(
        [string[]]$FilePaths,
        [scriptblock]$OnComplete
    )
    if ($script:RemoteBusy) {
        [System.Windows.Forms.MessageBox]::Show('A server operation is already running. Please wait.', 'Busy', 'OK', 'Information') | Out-Null
        return
    }
    if (-not $FilePaths -or $FilePaths.Count -eq 0) { return }

    Sync-Config
    $qInc = ConvertTo-RemoteQuoted $script:IncomingDir
    try {
        $mkdirArgs = Get-SshArgumentList ("mkdir -p {0}" -f $qInc)
        $p = Start-Process -FilePath 'ssh' -ArgumentList $mkdirArgs -NoNewWindow -PassThru -Wait
        if ($p.ExitCode -ne 0) { throw "Could not create incoming dir on server (ssh exit $($p.ExitCode))." }
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Upload failed', 'OK', 'Error') | Out-Null
        return
    }

    Set-Busy $true
    Append-Log ("Uploading {0} file(s) via scp..." -f $FilePaths.Count)

    $script:ActiveJob = @{
        Kind       = 'upload'
        Files      = @($FilePaths)
        Index      = 0
        Target     = ("{0}:{1}/" -f (Get-SshTarget), $script:IncomingDir)
        Proc       = $null
        OnComplete = $OnComplete
        StderrFile = $null
        StderrPos  = 0
    }
    Start-UploadProcess $script:ActiveJob
    Start-JobTimer
}

# ---------- grid helpers ----------
function Format-BookCell($book) {
    return ("{0}  #{1}" -f $book.title, $book.id)
}

function Get-BookIdFromCell([string]$bookCell) {
    if ([string]::IsNullOrWhiteSpace($bookCell)) { return $null }
    if ($bookCell -notmatch '#(\d+)\s*$') { return $null }
    return [int]$Matches[1]
}

function Find-BookGuess([string]$fileName) {
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
    $norm = ($stem -replace '[_\.]+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($norm)) { return $null }

    $hits = New-Object System.Collections.ArrayList
    foreach ($b in @($script:Books)) {
        $t = [string]$b.title
        if ($t.Length -lt 4) { continue }
        if ($norm.IndexOf($t, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            [void]$hits.Add($b); continue
        }
        if ($norm.Length -ge 8 -and $t.IndexOf($norm, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            [void]$hits.Add($b)
        }
    }
    if ($hits.Count -eq 0) { return $null }
    return ($hits | Sort-Object { $_.title.Length } -Descending | Select-Object -First 1)
}

function Get-NextTrackNumber([int]$bookId, $exceptRow) {
    $max = 0
    foreach ($row in $script:Grid.Rows) {
        if ($null -eq $row.Tag) { continue }
        if ($exceptRow -and [object]::ReferenceEquals($row, $exceptRow)) { continue }
        $id = $null
        if ($row.Tag.Status -eq 'registered') {
            $id = Get-BookIdFromCell ([string]$row.Cells['colBook'].Value)
        }
        elseif ($row.Tag.Status -eq 'incoming') {
            $id = Get-BookIdFromCell ([string]$row.Cells['colBook'].Value)
        }
        if ($id -ne $bookId) { continue }
        $n = 0
        [int]::TryParse([string]$row.Cells['colTrack'].Value, [ref]$n) | Out-Null
        if ($n -gt $max) { $max = $n }
    }
    return ($max + 1)
}

function Apply-Filter {
    if (-not $script:FilterBox) { return }
    $f = [string]$script:FilterBox.SelectedItem
    foreach ($row in $script:Grid.Rows) {
        if ($null -eq $row.Tag) { continue }
        $st = [string]$row.Tag.Status
        $show = $true
        if ($f -eq 'Unregistered') { $show = ($st -eq 'incoming') }
        elseif ($f -eq 'Registered') { $show = ($st -eq 'registered') }
        elseif ($f -eq 'Orphans') { $show = ($st -eq 'orphan') }
        $row.Visible = $show
    }
}

function Render-Library($data) {
    $script:Books = @($data.books)

    $script:ColBook.Items.Clear()
    foreach ($b in $script:Books) { [void]$script:ColBook.Items.Add((Format-BookCell $b)) }

    $script:Grid.Rows.Clear()

    foreach ($t in @($data.registered)) {
        $bookDisplay = "{0}  #{1}" -f $t.book_title, $t.book_id
        $info = ("{0} ch" -f $t.chapter_count)
        if ($t.duration_seconds) { $info += (", {0}" -f (Format-Duration $t.duration_seconds)) }
        $i = $script:Grid.Rows.Add(
            [System.IO.Path]::GetFileName($t.file_path),
            '',
            'Registered',
            $bookDisplay,
            $t.title,
            $t.track_number,
            $info
        )
        $row = $script:Grid.Rows[$i]
        $row.ReadOnly = $true
        $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(235, 245, 235)
        $row.Tag = [pscustomobject]@{ Status = 'registered'; FileName = [System.IO.Path]::GetFileName($t.file_path); TrackId = $t.track_id }
    }

    foreach ($f in @($data.incoming)) {
        $defaultTitle = [System.IO.Path]::GetFileNameWithoutExtension($f.name)
        $guess = Find-BookGuess $f.name
        $bookCell = $null
        $info = 'pick a book'
        if ($guess) {
            $bookCell = Format-BookCell $guess
            $info = 'guessed from filename'
        }
        $i = $script:Grid.Rows.Add(
            $f.name,
            ("{0} MB" -f $f.sizeMB),
            'Unregistered',
            $bookCell,
            $defaultTitle,
            1,
            $info
        )
        $row = $script:Grid.Rows[$i]
        $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 248, 225)
        $row.Tag = [pscustomobject]@{ Status = 'incoming'; FileName = $f.name; TrackId = $null }
        if ($guess) {
            $row.Cells['colTrack'].Value = Get-NextTrackNumber ([int]$guess.id) $row
        }
    }

    foreach ($o in @($data.orphans)) {
        $name = [string]$o
        $i = $script:Grid.Rows.Add($name, '', 'Orphan', $null, '', '', 'on disk, no track row')
        $row = $script:Grid.Rows[$i]
        $row.ReadOnly = $true
        $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 235, 235)
        $row.Tag = [pscustomobject]@{ Status = 'orphan'; FileName = $name; TrackId = $null }
    }

    Apply-Filter
    $orphanCount = @($data.orphans).Count
    Set-Status ("Loaded: {0} registered, {1} unregistered, {2} orphan file(s)." -f @($data.registered).Count, @($data.incoming).Count, $orphanCount)
    Append-Log ("Refreshed. {0} books, {1} incoming, {2} registered." -f $script:Books.Count, @($data.incoming).Count, @($data.registered).Count)
    if ($orphanCount -gt 0) { Append-Log ("Note: {0} orphan file(s) in uploads/books with no track row." -f $orphanCount) }
}

function Get-IncomingBatch {
    param([bool]$SelectedOnly)
    $batch = New-Object System.Collections.ArrayList
    $rows = if ($SelectedOnly) { @($script:Grid.SelectedRows) } else { @($script:Grid.Rows) }
    if ($SelectedOnly -and $rows.Count -eq 0 -and $script:Grid.SelectedCells.Count -gt 0) {
        $seen = @{}
        $fromCells = New-Object System.Collections.ArrayList
        foreach ($cell in $script:Grid.SelectedCells) {
            $r = $cell.OwningRow
            if ($seen.ContainsKey($r.Index)) { continue }
            $seen[$r.Index] = $true
            [void]$fromCells.Add($r)
        }
        $rows = @($fromCells)
    }
    foreach ($row in $rows) {
        if ($null -eq $row.Tag) { continue }
        if ($row.Tag.Status -ne 'incoming') { continue }
        $bookId = Get-BookIdFromCell ([string]$row.Cells['colBook'].Value)
        if ($null -eq $bookId) { continue }
        $title = [string]$row.Cells['colTitle'].Value
        $track = 1
        [int]::TryParse([string]$row.Cells['colTrack'].Value, [ref]$track) | Out-Null
        [void]$batch.Add(@{ file = $row.Tag.FileName; bookId = $bookId; trackNumber = $track; title = $title })
    }
    return $batch
}

# ---------- actions ----------
function Refresh-Library {
    Sync-Config
    $qInc = ConvertTo-RemoteQuoted $script:IncomingDir
    Start-RemoteJob `
        -RemoteCmd (Get-ToolCommand 'scan' $qInc) `
        -StatusMessage 'Loading from server...' `
        -OnComplete {
            param([string]$Stdout)
            try { Render-Library (ConvertFrom-ServerJson $Stdout) }
            catch {
                Set-Status 'Error.'
                Append-Log ("REFRESH FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Refresh failed', 'OK', 'Error') | Out-Null
            }
        }
}

function Test-Connection {
    Sync-Config
    Start-RemoteJob `
        -RemoteCmd (Get-ToolCommand 'ping') `
        -StatusMessage 'Testing SSH + sudo + node...' `
        -OnComplete {
            param([string]$Stdout)
            try {
                $data = ConvertFrom-ServerJson $Stdout
                if (-not $data.ok) { throw ("Server error: " + $data.error) }
                $msg = "Connected. Node $($data.node), uploads $($data.uploadRoot)"
                Set-Status $msg
                Append-Log $msg
                Export-LibraryConfig
            }
            catch {
                Set-Status 'Error.'
                Append-Log ("TEST FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Connection test failed', 'OK', 'Error') | Out-Null
            }
        }
}

function Upload-FileList([string[]]$paths) {
    $audio = @('.m4b', '.m4a', '.mp3', '.aac', '.ogg', '.oga', '.flac', '.wav')
    $ok = @()
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $ext = [System.IO.Path]::GetExtension($p).ToLowerInvariant()
        if ($audio -contains $ext) { $ok += $p }
        else { Append-Log ("Skipping non-audio: " + [System.IO.Path]::GetFileName($p)) }
    }
    if ($ok.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('No audio files to upload.', 'Upload', 'OK', 'Information') | Out-Null
        return
    }
    Start-UploadJob -FilePaths $ok -OnComplete { Refresh-Library }
}

function Upload-Files {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Multiselect = $true
    $dlg.Filter = 'Audio files|*.m4b;*.m4a;*.mp3;*.aac;*.ogg;*.flac;*.wav|All files|*.*'
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Upload-FileList @($dlg.FileNames)
}

function Register-Unregistered {
    Sync-Config
    $batch = Get-IncomingBatch -SelectedOnly $false
    if ($batch.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("No unregistered files have a book assigned. Pick a book in the Book column first (or click Guess books).", 'Nothing to register', 'OK', 'Information') | Out-Null
        return
    }

    $msg = "Register {0} file(s)?`n`nLarge stereo m4b files are transcoded on the server (often 15-45 min per book). The window stays responsive; watch the log for ffmpeg progress." -f $batch.Count
    if ([System.Windows.Forms.MessageBox]::Show($msg, 'Confirm', 'YesNo', 'Question') -ne 'Yes') { return }

    $json = @($batch) | ConvertTo-Json -Depth 10 -Compress
    $qInc = ConvertTo-RemoteQuoted $script:IncomingDir
    Start-RemoteJob `
        -RemoteCmd ((Get-ToolCommand 'register' $qInc) + ' -') `
        -StdinText $json `
        -StatusMessage ("Registering {0} file(s) - see log for server progress..." -f $batch.Count) `
        -OnComplete {
            param([string]$Stdout)
            try {
                $data = ConvertFrom-ServerJson $Stdout
                if (-not $data.ok) { throw ("Server error: " + $data.error) }
                foreach ($r in @($data.results)) {
                    if ($r.ok) {
                        $extra = $r.optimizeAction
                        Append-Log ("OK    {0}  (track {1}, {2} chapters, {3})" -f $r.file, $r.trackId, $r.chapterCount, $extra)
                    }
                    else { Append-Log ("FAIL  {0}  - {1}" -f $r.file, $r.error) }
                }
                Set-Status 'Register complete. Refreshing...'
                Refresh-Library
            }
            catch {
                Append-Log ("REGISTER FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Register failed', 'OK', 'Error') | Out-Null
            }
        }
}

function Discard-SelectedIncoming {
    Sync-Config
    $names = New-Object System.Collections.ArrayList
    $seen = @{}
    $source = @($script:Grid.SelectedRows)
    if ($source.Count -eq 0) {
        foreach ($cell in $script:Grid.SelectedCells) {
            $r = $cell.OwningRow
            if ($seen.ContainsKey($r.Index)) { continue }
            $seen[$r.Index] = $true
            $source += $r
        }
    }
    foreach ($row in $source) {
        if ($null -eq $row.Tag) { continue }
        if ($row.Tag.Status -ne 'incoming') { continue }
        [void]$names.Add($row.Tag.FileName)
    }
    if ($names.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('Select one or more Unregistered rows first.', 'Nothing to discard', 'OK', 'Information') | Out-Null
        return
    }
    if ([System.Windows.Forms.MessageBox]::Show(("Delete {0} incoming file(s) from the server? This cannot be undone." -f $names.Count), 'Confirm discard', 'YesNo', 'Warning') -ne 'Yes') { return }

    $json = (@{ files = @($names) } | ConvertTo-Json -Depth 10 -Compress)
    $qInc = ConvertTo-RemoteQuoted $script:IncomingDir
    Start-RemoteJob `
        -RemoteCmd ((Get-ToolCommand 'discard' $qInc) + ' -') `
        -StdinText $json `
        -StatusMessage ("Discarding {0} file(s)..." -f $names.Count) `
        -OnComplete {
            param([string]$Stdout)
            try {
                $data = ConvertFrom-ServerJson $Stdout
                if (-not $data.ok) { throw ("Server error: " + $data.error) }
                foreach ($r in @($data.results)) {
                    if ($r.ok) { Append-Log ("DELETED {0}" -f $r.file) }
                    else { Append-Log ("FAIL    {0} - {1}" -f $r.file, $r.error) }
                }
                Refresh-Library
            }
            catch {
                Append-Log ("DISCARD FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Discard failed', 'OK', 'Error') | Out-Null
            }
        }
}

function New-Book {
    Add-Type -AssemblyName Microsoft.VisualBasic
    $title = [Microsoft.VisualBasic.Interaction]::InputBox('Book title:', 'New book', '')
    if ([string]::IsNullOrWhiteSpace($title)) { return }
    $author = [Microsoft.VisualBasic.Interaction]::InputBox('Author:', 'New book', 'Unknown')

    Sync-Config
    $json = (@{ title = $title; author = $author } | ConvertTo-Json -Depth 10 -Compress)
    Start-RemoteJob `
        -RemoteCmd ((Get-ToolCommand 'create-book') + ' -') `
        -StdinText $json `
        -StatusMessage ("Creating book '{0}'..." -f $title) `
        -OnComplete {
            param([string]$Stdout)
            try {
                $data = ConvertFrom-ServerJson $Stdout
                if (-not $data.ok) { throw ("Server error: " + $data.error) }
                Append-Log ("Created book '{0}' (id {1})." -f $title, $data.bookId)
                Refresh-Library
            }
            catch {
                Append-Log ("NEW BOOK FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'New book failed', 'OK', 'Error') | Out-Null
            }
        }
}

function Guess-Books {
    if ($script:Books.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('Load from server first so book titles are available.', 'Guess books', 'OK', 'Information') | Out-Null
        return
    }
    $n = 0
    foreach ($row in $script:Grid.Rows) {
        if ($null -eq $row.Tag -or $row.Tag.Status -ne 'incoming') { continue }
        if (-not [string]::IsNullOrWhiteSpace([string]$row.Cells['colBook'].Value)) { continue }
        $guess = Find-BookGuess $row.Tag.FileName
        if (-not $guess) { continue }
        $row.Cells['colBook'].Value = Format-BookCell $guess
        $row.Cells['colTrack'].Value = Get-NextTrackNumber ([int]$guess.id) $row
        $row.Cells['colInfo'].Value = 'guessed from filename'
        $n++
    }
    Append-Log ("Guessed books for {0} file(s)." -f $n)
    Set-Status ("Guessed {0} book assignment(s)." -f $n)
}

# ---------- UI ----------
try {
$script:Form = New-Object System.Windows.Forms.Form
$script:Form.Text = 'Fankhauser Audio - Library Manager'
$script:Form.Size = New-Object System.Drawing.Size(1100, 720)
$script:Form.MinimumSize = New-Object System.Drawing.Size(900, 560)
$script:Form.StartPosition = 'CenterScreen'
$script:Form.AllowDrop = $true

$top = New-Object System.Windows.Forms.TableLayoutPanel
$top.Dock = 'Fill'
$top.AutoSize = $true
$top.AutoSizeMode = 'GrowAndShrink'
$top.ColumnCount = 4
$top.RowCount = 2
$top.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 4)
1..4 | ForEach-Object { [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25))) }
[void]$top.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$top.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

function Add-Field($labelText, $value, $col, $rowIdx) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Dock = 'Fill'
    $p.Height = 48
    $p.Margin = New-Object System.Windows.Forms.Padding(4, 2, 4, 2)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $labelText
    $l.Dock = 'Top'
    $l.Height = 18
    $t = New-Object System.Windows.Forms.TextBox
    $t.Text = $value
    $t.Dock = 'Top'
    $p.Controls.Add($t)
    $p.Controls.Add($l)
    $top.Controls.Add($p, $col, $rowIdx)
    return $t
}

$script:TbServer   = Add-Field 'Server (ssh host)' $script:Server      0 0
$script:TbUser     = Add-Field 'User'              $script:User        1 0
$script:TbNode     = Add-Field 'Node path'         $script:NodePath    2 0
$script:TbIncoming = Add-Field 'Incoming dir'      $script:IncomingDir 3 0

$btnRow = New-Object System.Windows.Forms.FlowLayoutPanel
$btnRow.Dock = 'Fill'
$btnRow.AutoSize = $true
$btnRow.AutoSizeMode = 'GrowAndShrink'
$btnRow.WrapContents = $false
$btnRow.Padding = New-Object System.Windows.Forms.Padding(4, 2, 4, 6)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Load from server'
$btnRefresh.AutoSize = $true
$btnRefresh.Margin = New-Object System.Windows.Forms.Padding(3)
$script:BtnRefresh = $btnRefresh

$btnTest = New-Object System.Windows.Forms.Button
$btnTest.Text = 'Test connection'
$btnTest.AutoSize = $true
$btnTest.Margin = New-Object System.Windows.Forms.Padding(3)
$script:BtnTest = $btnTest

$filterLbl = New-Object System.Windows.Forms.Label
$filterLbl.Text = 'Show'
$filterLbl.AutoSize = $true
$filterLbl.Margin = New-Object System.Windows.Forms.Padding(16, 8, 4, 0)
$filterLbl.TextAlign = 'MiddleLeft'

$script:FilterBox = New-Object System.Windows.Forms.ComboBox
$script:FilterBox.DropDownStyle = 'DropDownList'
$script:FilterBox.Width = 140
$script:FilterBox.Margin = New-Object System.Windows.Forms.Padding(3, 6, 3, 3)
[void]$script:FilterBox.Items.AddRange(@('All', 'Unregistered', 'Registered', 'Orphans'))
$script:FilterBox.SelectedIndex = 0

$btnRow.Controls.AddRange(@($btnRefresh, $btnTest, $filterLbl, $script:FilterBox))
$top.Controls.Add($btnRow, 0, 1)
$top.SetColumnSpan($btnRow, 4)

$script:Grid = New-Object System.Windows.Forms.DataGridView
$script:Grid.Dock = 'Fill'
$script:Grid.AllowUserToAddRows = $false
$script:Grid.AllowUserToDeleteRows = $false
$script:Grid.RowHeadersVisible = $false
$script:Grid.SelectionMode = 'CellSelect'
$script:Grid.MultiSelect = $true
$script:Grid.EditMode = 'EditOnEnter'
$script:Grid.AutoSizeColumnsMode = 'Fill'
$script:Grid.AllowDrop = $true

$colFile = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colFile.Name = 'colFile'; $colFile.HeaderText = 'File'; $colFile.ReadOnly = $true; $colFile.FillWeight = 200
$colSize = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colSize.Name = 'colSize'; $colSize.HeaderText = 'Size'; $colSize.ReadOnly = $true; $colSize.FillWeight = 55
$colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colStatus.Name = 'colStatus'; $colStatus.HeaderText = 'Status'; $colStatus.ReadOnly = $true; $colStatus.FillWeight = 80
$script:ColBook = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
$script:ColBook.Name = 'colBook'; $script:ColBook.HeaderText = 'Book'; $script:ColBook.FillWeight = 200; $script:ColBook.FlatStyle = 'Flat'
$colTitle = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colTitle.Name = 'colTitle'; $colTitle.HeaderText = 'Title'; $colTitle.FillWeight = 180
$colTrack = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colTrack.Name = 'colTrack'; $colTrack.HeaderText = 'Track #'; $colTrack.FillWeight = 50
$colInfo = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colInfo.Name = 'colInfo'; $colInfo.HeaderText = 'Info'; $colInfo.ReadOnly = $true; $colInfo.FillWeight = 110

[void]$script:Grid.Columns.Add($colFile)
[void]$script:Grid.Columns.Add($colSize)
[void]$script:Grid.Columns.Add($colStatus)
[void]$script:Grid.Columns.Add($script:ColBook)
[void]$script:Grid.Columns.Add($colTitle)
[void]$script:Grid.Columns.Add($colTrack)
[void]$script:Grid.Columns.Add($colInfo)

$script:Grid.Add_DataError({ param($s, $e) $e.ThrowException = $false })
$script:Grid.Add_CurrentCellDirtyStateChanged({
    if ($script:Grid.IsCurrentCellDirty -and $script:Grid.CurrentCell -and $script:Grid.CurrentCell.OwningColumn.Name -eq 'colBook') {
        $script:Grid.CommitEdit([System.Windows.Forms.DataGridViewDataErrorContexts]::Commit)
    }
})
$script:Grid.Add_CellValueChanged({
    param($s, $e)
    try {
        if ($e.RowIndex -lt 0) { return }
        if ($script:Grid.Columns[$e.ColumnIndex].Name -ne 'colBook') { return }
        $row = $script:Grid.Rows[$e.RowIndex]
        if ($null -eq $row.Tag -or $row.Tag.Status -ne 'incoming') { return }
        $bookId = Get-BookIdFromCell ([string]$row.Cells['colBook'].Value)
        if ($null -eq $bookId) { return }
        $row.Cells['colTrack'].Value = Get-NextTrackNumber $bookId $row
        $row.Cells['colInfo'].Value = 'book assigned'
    }
    catch { }
})

$bottom = New-Object System.Windows.Forms.Panel
$bottom.Dock = 'Fill'
$bottom.Height = 168

$btnUpload = New-Object System.Windows.Forms.Button
$btnUpload.Text = 'Upload file(s)...'; $btnUpload.Location = '8,8'; $btnUpload.Size = '120,28'
$script:BtnUpload = $btnUpload
$btnRegister = New-Object System.Windows.Forms.Button
$btnRegister.Text = 'Register assigned'; $btnRegister.Location = '132,8'; $btnRegister.Size = '140,28'
$script:BtnRegister = $btnRegister
$btnDiscard = New-Object System.Windows.Forms.Button
$btnDiscard.Text = 'Discard selected'; $btnDiscard.Location = '276,8'; $btnDiscard.Size = '130,28'
$script:BtnDiscard = $btnDiscard
$btnNewBook = New-Object System.Windows.Forms.Button
$btnNewBook.Text = 'New book...'; $btnNewBook.Location = '410,8'; $btnNewBook.Size = '100,28'
$script:BtnNewBook = $btnNewBook
$btnGuess = New-Object System.Windows.Forms.Button
$btnGuess.Text = 'Guess books'; $btnGuess.Location = '514,8'; $btnGuess.Size = '110,28'
$script:BtnGuess = $btnGuess

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.Text = 'Ready. Load from server, or drag audio files onto this window.'
$script:StatusLabel.Location = '8,42'; $script:StatusLabel.AutoSize = $true

$script:Progress = New-Object System.Windows.Forms.ProgressBar
$script:Progress.Location = '8,62'; $script:Progress.Size = '1070,12'
$script:Progress.Anchor = 'Top,Left,Right'
$script:Progress.Visible = $false
$script:Progress.Style = 'Continuous'

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true; $script:LogBox.ScrollBars = 'Vertical'; $script:LogBox.ReadOnly = $true
$script:LogBox.Location = '8,80'; $script:LogBox.Size = '1070,80'
$script:LogBox.Anchor = 'Top,Bottom,Left,Right'
$script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 8)

$bottom.Controls.AddRange(@(
    $btnUpload, $btnRegister, $btnDiscard, $btnNewBook, $btnGuess,
    $script:StatusLabel, $script:Progress, $script:LogBox
))

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock = 'Fill'
$root.ColumnCount = 1
$root.RowCount = 3
[void]$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 168)))
$top.Dock = 'Fill'
$script:Grid.Dock = 'Fill'
$bottom.Dock = 'Fill'
$root.Controls.Add($top, 0, 0)
$root.Controls.Add($script:Grid, 0, 1)
$root.Controls.Add($bottom, 0, 2)
$script:Form.Controls.Add($root)

function Handle-FileDrop($e) {
    if (-not $e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { return }
    $files = @($e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop))
    Upload-FileList $files
}

$dragOver = {
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' }
    else { $e.Effect = 'None' }
}
$script:Form.Add_DragEnter($dragOver)
$script:Grid.Add_DragEnter($dragOver)
$script:Form.Add_DragDrop({ param($s, $e) Handle-FileDrop $e })
$script:Grid.Add_DragDrop({ param($s, $e) Handle-FileDrop $e })

$script:FilterBox.Add_SelectedIndexChanged({ Apply-Filter })

try { Install-CtrlCHandler } catch { }

$script:Form.Add_FormClosing({
    param($sender, $e)
    try { Export-LibraryConfig } catch { }
    if ($script:RemoteBusy) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "A server operation is still running (register/scan may take a long time).`n`nClose anyway? The server job will keep running in the background.",
            'Job in progress', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { $e.Cancel = $true }
        else { Stop-JobTimer; $script:ActiveJob = $null }
    }
})

Register-SafeClickHandler $btnRefresh  { Refresh-Library }
Register-SafeClickHandler $btnTest     { Test-Connection }
Register-SafeClickHandler $btnUpload   { Sync-Config; Upload-Files }
Register-SafeClickHandler $btnRegister { Register-Unregistered }
Register-SafeClickHandler $btnDiscard  { Discard-SelectedIncoming }
Register-SafeClickHandler $btnNewBook  { New-Book }
Register-SafeClickHandler $btnGuess    { Guess-Books }

Append-Log 'Ready. Connection settings persist in %APPDATA%\FankhauserAudio\library.json'
$script:Form.Add_Shown({ Write-LibLog 'window shown' })
Write-LibLog 'showing window'
[void]$script:Form.ShowDialog()
Write-LibLog 'window closed'
}
catch {
    Show-StartupError $_
    exit 1
}
