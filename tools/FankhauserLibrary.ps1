<#
    FankhauserLibrary.ps1 - GUI manager for Fankhauser Audio.

    Talks to the server over the built-in Windows OpenSSH client (ssh + scp).
    Lets you: load library state, upload audio files, see registered vs unregistered,
    assign a book to unregistered files, and register them in bulk.

    Requirements on the WINDOWS side:
      - OpenSSH client (ships with Win10/11). Key-based auth strongly recommended
        so ssh/scp don't stop to prompt for a password.

    Requirements on the SERVER side (one-time, see notes at bottom of this file):
      - /app/library-tool.js deployed.
      - A NOPASSWD sudo rule allowing the helper to run as root.

    This is a first working version - run it from a PowerShell console so any
    errors are visible.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# ---------- shared config (edit defaults to taste) ----------
$script:Server      = 'fankhaudible'                 # ssh host/IP (same as your `ssh user@HERE`)
$script:User        = 'fankadmin'
$script:NodePath    = '/usr/bin/node'                # must match `command -v node` on the server
$script:IncomingDir = '/home/fankadmin/incoming'
$script:ToolPath    = '/app/library-tool.js'
$script:Books       = @()
$script:RemoteBusy  = $false
$script:ActiveWorker = $null
$script:ActiveTimer  = $null

# Swallow console Ctrl+C while the GUI is open — otherwise the pipeline stops and
# every button click throws PipelineStoppedException until you restart the script.
function Install-CtrlCHandler {
    [Console]::add_CancelKeyPress({
        param($sender, $e)
        $e.Cancel = $true
        if ($null -eq $script:Form) { return }
        $script:Form.BeginInvoke([Action]{
            Append-Log 'Ctrl+C ignored. Close the window to exit, or wait for the server job to finish.'
            if ($script:RemoteBusy) {
                Set-Status 'Server job still running — watch the log for progress.'
            }
        }) | Out-Null
    })
}

function Reset-RemoteBusyState {
    $script:RemoteBusy = $false
    if ($script:BtnRefresh) { $script:BtnRefresh.Enabled = $true }
    if ($script:BtnUpload)  { $script:BtnUpload.Enabled  = $true }
    if ($script:BtnRegister){ $script:BtnRegister.Enabled = $true }
    if ($script:BtnNewBook) { $script:BtnNewBook.Enabled  = $true }
}

function Register-SafeClickHandler {
    param(
        [System.Windows.Forms.Button]$Button,
        [scriptblock]$Action
    )
    $Button.Add_Click({
        try {
            & $Action
        }
        catch [System.Management.Automation.PipelineStoppedException] {
            Reset-RemoteBusyState
            Append-Log 'Operation interrupted (console Ctrl+C). Try again, or close and reopen the app.'
            Set-Status 'Interrupted — ready.'
        }
    })
}

# ---------- remote helpers ----------
function Invoke-Remote {
    param([string]$RemoteCmd)
    $target = "$($script:User)@$($script:Server)"
    # capture stdout only; helper prints diagnostics to stderr
    $raw = & ssh $target $RemoteCmd 2>$null
    if ($null -eq $raw) { return '' }
    return ($raw -join "`n")
}

function Invoke-RemoteJson {
    param([string]$RemoteCmd)
    $text = Invoke-Remote $RemoteCmd
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "No response from server. Check SSH connectivity, the node path, and the sudo rule."
    }
    try { return ($text | ConvertFrom-Json) }
    catch { throw "Could not parse server response as JSON:`n$text" }
}

# Run a remote command off the UI thread; stderr lines are appended to the log in real time.
function Start-RemoteJob {
    param(
        [string]$RemoteCmd,
        [string]$StatusMessage,
        [scriptblock]$OnComplete
    )
    if ($script:RemoteBusy) {
        [System.Windows.Forms.MessageBox]::Show('A server operation is already running. Please wait.', 'Busy', 'OK', 'Information') | Out-Null
        return
    }
    $script:RemoteBusy = $true
    Set-Status $StatusMessage
    $script:BtnRefresh.Enabled = $false
    $script:BtnUpload.Enabled = $false
    $script:BtnRegister.Enabled = $false
    $script:BtnNewBook.Enabled = $false

    $target = "$($script:User)@$($script:Server)"
    $stdoutFile = [System.IO.Path]::GetTempFileName()
    $stderrFile = [System.IO.Path]::GetTempFileName()

    $worker = New-Object System.ComponentModel.BackgroundWorker
    $script:ActiveWorker = $worker
    $worker.WorkerSupportsCancellation = $false
    $worker.add_DoWork({
        param($sender, $e)
        $arg = $e.Argument
        $proc = Start-Process -FilePath 'ssh' -ArgumentList @($arg.Target, $arg.RemoteCmd) `
            -RedirectStandardOutput $arg.StdoutFile -RedirectStandardError $arg.StderrFile `
            -NoNewWindow -PassThru -Wait
        $e.Result = @{
            ExitCode = $proc.ExitCode
            Stdout = (Get-Content -LiteralPath $arg.StdoutFile -Raw -ErrorAction SilentlyContinue)
            Stderr = (Get-Content -LiteralPath $arg.StderrFile -Raw -ErrorAction SilentlyContinue)
        }
    })
    $timer = New-Object System.Windows.Forms.Timer
    $script:ActiveTimer = $timer
    $timer.Interval = 2000
    $stderrPos = 0
    $timer.add_Tick({
        if (-not (Test-Path -LiteralPath $stderrFile)) { return }
        $content = Get-Content -LiteralPath $stderrFile -Raw -ErrorAction SilentlyContinue
        if ($null -eq $content) { return }
        if ($content.Length -gt $stderrPos) {
            $chunk = $content.Substring($stderrPos)
            $stderrPos = $content.Length
            foreach ($line in ($chunk -split "`n")) {
                $t = $line.Trim()
                if ($t) { Append-Log ("  server: " + $t) }
            }
        }
    })
    $worker.add_RunWorkerCompleted({
        param($sender, $e)
        $timer.Stop(); $timer.Dispose()
        $script:ActiveTimer = $null
        $script:ActiveWorker = $null
        try { Remove-Item -LiteralPath $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue } catch {}
        Reset-RemoteBusyState
        if ($e.Error) {
            Set-Status 'Error.'
            Append-Log ("REMOTE FAILED: " + $e.Error.Message)
            [System.Windows.Forms.MessageBox]::Show($e.Error.Message, 'Server error', 'OK', 'Error') | Out-Null
            return
        }
        $result = $e.Result
        if ($result.ExitCode -ne 0) {
            $msg = if ($result.Stderr) { $result.Stderr.Trim() } else { ("ssh exit code " + $result.ExitCode) }
            Set-Status 'Error.'
            Append-Log ("REMOTE FAILED: " + $msg)
            [System.Windows.Forms.MessageBox]::Show($msg, 'Server error', 'OK', 'Error') | Out-Null
            return
        }
        & $OnComplete $result.Stdout
    })
    $timer.Start()
    $worker.RunWorkerAsync(@{ Target = $target; RemoteCmd = $RemoteCmd; StdoutFile = $stdoutFile; StderrFile = $stderrFile })
}

function Set-Status([string]$msg) {
    $script:StatusLabel.Text = $msg
    $script:Form.Refresh()
}

function Append-Log([string]$msg) {
    $script:LogBox.AppendText(("[{0}] {1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $msg, [Environment]::NewLine))
}

# ---------- actions ----------
function Refresh-Library {
    Sync-Config
    Start-RemoteJob `
        -RemoteCmd ("sudo $($script:NodePath) $($script:ToolPath) scan $($script:IncomingDir)") `
        -StatusMessage 'Loading from server...' `
        -OnComplete {
            param([string]$Stdout)
            try {
                if ([string]::IsNullOrWhiteSpace($Stdout)) { throw "No response from server." }
                $data = $Stdout | ConvertFrom-Json
                if (-not $data.ok) { throw ("Server error: " + $data.error) }

                $script:Books = @($data.books)

                $script:ColBook.Items.Clear()
                foreach ($b in $script:Books) { [void]$script:ColBook.Items.Add(("{0}  #{1}" -f $b.title, $b.id)) }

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
                    $i = $script:Grid.Rows.Add(
                        $f.name,
                        ("{0} MB" -f $f.sizeMB),
                        'Unregistered',
                        $null,
                        $defaultTitle,
                        1,
                        'pick a book ->'
                    )
                    $row = $script:Grid.Rows[$i]
                    $row.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 248, 225)
                    $row.Tag = [pscustomobject]@{ Status = 'incoming'; FileName = $f.name; TrackId = $null }
                }

                $orphanCount = @($data.orphans).Count
                Set-Status ("Loaded: {0} registered, {1} unregistered, {2} orphan file(s)." -f @($data.registered).Count, @($data.incoming).Count, $orphanCount)
                Append-Log ("Refreshed. {0} books, {1} incoming, {2} registered." -f $script:Books.Count, @($data.incoming).Count, @($data.registered).Count)
                if ($orphanCount -gt 0) { Append-Log ("Note: {0} orphan file(s) in uploads/books with no track row." -f $orphanCount) }
            }
            catch {
                Set-Status 'Error.'
                Append-Log ("REFRESH FAILED: " + $_.Exception.Message)
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Refresh failed', 'OK', 'Error') | Out-Null
            }
        }
}

function Upload-Files {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Multiselect = $true
    $dlg.Filter = 'Audio files|*.m4b;*.m4a;*.mp3;*.aac;*.ogg;*.flac;*.wav|All files|*.*'
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }

    try {
        Invoke-Remote ("mkdir -p {0}" -f $script:IncomingDir) | Out-Null
        $target = "$($script:User)@$($script:Server):$($script:IncomingDir)/"
        foreach ($file in $dlg.FileNames) {
            Set-Status ("Uploading {0} ..." -f [System.IO.Path]::GetFileName($file))
            Append-Log ("scp -> " + [System.IO.Path]::GetFileName($file))
            & scp $file $target
            if ($LASTEXITCODE -ne 0) { Append-Log ("  scp exit code " + $LASTEXITCODE) }
        }
        Set-Status 'Upload complete. Refreshing...'
        Refresh-Library
    }
    catch {
        Append-Log ("UPLOAD FAILED: " + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Upload failed', 'OK', 'Error') | Out-Null
    }
}

function Register-Unregistered {
    Sync-Config
    $batch = New-Object System.Collections.ArrayList
    foreach ($row in $script:Grid.Rows) {
        if ($null -eq $row.Tag) { continue }
        if ($row.Tag.Status -ne 'incoming') { continue }
        $bookCell = [string]$row.Cells['colBook'].Value
        if ([string]::IsNullOrWhiteSpace($bookCell)) { continue }   # untouched - no book assigned
        if ($bookCell -notmatch '#(\d+)\s*$') { continue }
        $bookId = [int]$Matches[1]
        $title  = [string]$row.Cells['colTitle'].Value
        $track  = 1
        [int]::TryParse([string]$row.Cells['colTrack'].Value, [ref]$track) | Out-Null
        [void]$batch.Add(@{ file = $row.Tag.FileName; bookId = $bookId; trackNumber = $track; title = $title })
    }

    if ($batch.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("No unregistered files have a book assigned. Pick a book in the Book column first.", 'Nothing to register', 'OK', 'Information') | Out-Null
        return
    }

    if ([System.Windows.Forms.MessageBox]::Show(
            ("Register {0} file(s)?`n`nLarge stereo m4b files are transcoded on the server (often 15–45 min per book). The window stays responsive; watch the log for ffmpeg progress." -f $batch.Count),
            'Confirm', 'YesNo', 'Question') -ne 'Yes') { return }

    Sync-Config
    $json = @($batch) | ConvertTo-Json -Depth 10 -Compress
    $b64  = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
    $cmd  = "sudo $($script:NodePath) $($script:ToolPath) register $($script:IncomingDir) $b64"

    Start-RemoteJob `
        -RemoteCmd $cmd `
        -StatusMessage ("Registering {0} file(s) — see log for server progress..." -f $batch.Count) `
        -OnComplete {
            param([string]$Stdout)
            try {
                if ([string]::IsNullOrWhiteSpace($Stdout)) { throw "No response from server." }
                $data = $Stdout | ConvertFrom-Json
                if (-not $data.ok) { throw ("Server error: " + $data.error) }

                foreach ($r in @($data.results)) {
                    if ($r.ok) { Append-Log ("OK    {0}  (track {1}, {2} chapters, {3})" -f $r.file, $r.trackId, $r.chapterCount, $r.optimizeAction) }
                    else       { Append-Log ("FAIL  {0}  - {1}" -f $r.file, $r.error) }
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

function New-Book {
    $title = [Microsoft.VisualBasic.Interaction]::InputBox('Book title:', 'New book', '')
    if ([string]::IsNullOrWhiteSpace($title)) { return }
    $author = [Microsoft.VisualBasic.Interaction]::InputBox('Author:', 'New book', 'Unknown')

    try {
        $json = @{ title = $title; author = $author } | ConvertTo-Json -Depth 10 -Compress
        $b64  = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
        $cmd  = "sudo $($script:NodePath) $($script:ToolPath) create-book $b64"
        $data = Invoke-RemoteJson $cmd
        if (-not $data.ok) { throw ("Server error: " + $data.error) }
        Append-Log ("Created book '{0}' (id {1})." -f $title, $data.bookId)
        Refresh-Library
    }
    catch {
        Append-Log ("NEW BOOK FAILED: " + $_.Exception.Message)
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'New book failed', 'OK', 'Error') | Out-Null
    }
}

function Format-Duration([int]$secs) {
    $ts = [TimeSpan]::FromSeconds($secs)
    if ($ts.TotalHours -ge 1) { return ('{0}:{1:D2}:{2:D2}' -f [int]$ts.TotalHours, $ts.Minutes, $ts.Seconds) }
    return ('{0}:{1:D2}' -f $ts.Minutes, $ts.Seconds)
}

# ---------- UI ----------
$script:Form = New-Object System.Windows.Forms.Form
$script:Form.Text = 'Fankhauser Audio - Library Manager'
$script:Form.Size = New-Object System.Drawing.Size(900, 640)
$script:Form.StartPosition = 'CenterScreen'

# top config panel
$top = New-Object System.Windows.Forms.TableLayoutPanel
$top.Dock = 'Top'; $top.Height = 96; $top.ColumnCount = 4; $top.RowCount = 2; $top.Padding = '6,6,6,6'
1..4 | ForEach-Object { [void]$top.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25))) }
[void]$top.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 60)))
[void]$top.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 40)))

function Add-Field($labelText, $value, $col, $rowIdx) {
    $p = New-Object System.Windows.Forms.Panel; $p.Dock = 'Fill'
    $l = New-Object System.Windows.Forms.Label; $l.Text = $labelText; $l.Dock = 'Top'; $l.Height = 16
    $t = New-Object System.Windows.Forms.TextBox; $t.Text = $value; $t.Dock = 'Top'
    $p.Controls.Add($t); $p.Controls.Add($l)
    $top.Controls.Add($p, $col, $rowIdx)
    return $t
}

$script:TbServer   = Add-Field 'Server (ssh host)' $script:Server      0 0
$script:TbUser     = Add-Field 'User'              $script:User        1 0
$script:TbNode     = Add-Field 'Node path'         $script:NodePath    2 0
$script:TbIncoming = Add-Field 'Incoming dir'      $script:IncomingDir 3 0

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Load from server'; $btnRefresh.Dock = 'Fill'
$script:BtnRefresh = $btnRefresh
$top.Controls.Add($btnRefresh, 0, 1)
$top.SetColumnSpan($btnRefresh, 4)
# (added to the form later, in correct dock order)

# grid
$script:Grid = New-Object System.Windows.Forms.DataGridView
$script:Grid.Dock = 'Fill'
$script:Grid.AllowUserToAddRows = $false
$script:Grid.AllowUserToDeleteRows = $false
$script:Grid.RowHeadersVisible = $false
$script:Grid.SelectionMode = 'CellSelect'
$script:Grid.AutoSizeColumnsMode = 'Fill'

$colFile = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colFile.Name = 'colFile'; $colFile.HeaderText = 'File'; $colFile.ReadOnly = $true; $colFile.FillWeight = 200
$colSize = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colSize.Name = 'colSize'; $colSize.HeaderText = 'Size'; $colSize.ReadOnly = $true; $colSize.FillWeight = 60
$colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colStatus.Name = 'colStatus'; $colStatus.HeaderText = 'Status'; $colStatus.ReadOnly = $true; $colStatus.FillWeight = 80
$script:ColBook = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
$script:ColBook.Name = 'colBook'; $script:ColBook.HeaderText = 'Book'; $script:ColBook.FillWeight = 200; $script:ColBook.FlatStyle = 'Flat'
$colTitle = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colTitle.Name = 'colTitle'; $colTitle.HeaderText = 'Title'; $colTitle.FillWeight = 180
$colTrack = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colTrack.Name = 'colTrack'; $colTrack.HeaderText = 'Track #'; $colTrack.FillWeight = 50
$colInfo = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colInfo.Name = 'colInfo'; $colInfo.HeaderText = 'Info'; $colInfo.ReadOnly = $true; $colInfo.FillWeight = 90

[void]$script:Grid.Columns.Add($colFile)
[void]$script:Grid.Columns.Add($colSize)
[void]$script:Grid.Columns.Add($colStatus)
[void]$script:Grid.Columns.Add($script:ColBook)
[void]$script:Grid.Columns.Add($colTitle)
[void]$script:Grid.Columns.Add($colTrack)
[void]$script:Grid.Columns.Add($colInfo)

# swallow combo-box "value not in list" noise
$script:Grid.Add_DataError({ param($s,$e) $e.ThrowException = $false })

# (added to the form later, in correct dock order)

# bottom: buttons + status + log
$bottom = New-Object System.Windows.Forms.Panel
$bottom.Dock = 'Bottom'; $bottom.Height = 150

$btnUpload = New-Object System.Windows.Forms.Button
$btnUpload.Text = 'Upload file(s)...'; $btnUpload.Location = '8,8'; $btnUpload.Size = '120,28'
$script:BtnUpload = $btnUpload
$btnRegister = New-Object System.Windows.Forms.Button
$btnRegister.Text = 'Register all unregistered'; $btnRegister.Location = '136,8'; $btnRegister.Size = '170,28'
$script:BtnRegister = $btnRegister
$btnNewBook = New-Object System.Windows.Forms.Button
$btnNewBook.Text = 'New book...'; $btnNewBook.Location = '314,8'; $btnNewBook.Size = '100,28'
$script:BtnNewBook = $btnNewBook

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.Text = 'Ready.'; $script:StatusLabel.Location = '8,44'; $script:StatusLabel.AutoSize = $true

$script:LogBox = New-Object System.Windows.Forms.TextBox
$script:LogBox.Multiline = $true; $script:LogBox.ScrollBars = 'Vertical'; $script:LogBox.ReadOnly = $true
$script:LogBox.Location = '8,68'; $script:LogBox.Size = '864,74'
$script:LogBox.Anchor = 'Top,Left,Right'
$script:LogBox.Font = New-Object System.Drawing.Font('Consolas', 8)

$bottom.Controls.AddRange(@($btnUpload, $btnRegister, $btnNewBook, $script:StatusLabel, $script:LogBox))

# Add to the form in dock order: Fill control FIRST (back of z-order), then the edges.
$script:Form.Controls.Add($script:Grid)
$script:Form.Controls.Add($top)
$script:Form.Controls.Add($bottom)

# wire config textboxes back to script vars before each action
function Sync-Config {
    $script:Server      = $script:TbServer.Text.Trim()
    $script:User        = $script:TbUser.Text.Trim()
    $script:NodePath    = $script:TbNode.Text.Trim()
    $script:IncomingDir = $script:TbIncoming.Text.Trim()
}

Install-CtrlCHandler
$script:Form.Add_FormClosing({
    param($sender, $e)
    if ($script:RemoteBusy) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "A server operation is still running (register/scan may take a long time).`n`nClose anyway? The server job will keep running in the background.",
            'Job in progress', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { $e.Cancel = $true }
    }
})

Register-SafeClickHandler $btnRefresh  { Refresh-Library }
Register-SafeClickHandler $btnUpload   { Sync-Config; Upload-Files }
Register-SafeClickHandler $btnRegister { Register-Unregistered }
Register-SafeClickHandler $btnNewBook  { Sync-Config; New-Book }

[void]$script:Form.ShowDialog()
