# Shared helpers for PatchTool.ps1 (the window) and PatchWorker.ps1 (does the work for one server).
# Dot-source this file:  . (Join-Path $PSScriptRoot 'PatchCommon.ps1')

$ToolVersion = '0.2'

# Windows build number -> OS name and the patch folder under <Root>\Patches
$OsMap = [ordered]@{
    '17763' = @{ Name = 'Windows Server 2019'; Folder = '2019' }
    '20348' = @{ Name = 'Windows Server 2022'; Folder = '2022' }
    '26100' = @{ Name = 'Windows Server 2025'; Folder = '2025' }
}

# States in which someone is (or should be) busy with a server
$ActiveStates = 'Queued', 'Running', 'Rebooting', 'Detecting', 'Enabling'

# States in which the tool cannot reach the server over WinRM
$NoRemotingStates = 'NoWinRM', 'Unreachable'

$PatchExtensions = '.msu', '.cab', '.msi'

function Get-UserTag { "$env:USERDOMAIN\$env:USERNAME@$env:COMPUTERNAME" }

function Get-DefaultConfig {
    [ordered]@{
        RemoteFolder            = 'C:\Temp\Patches'   # where patches are copied on the server (created if missing)
        MaxParallel             = 5                   # default "Max at once" in the window
        DefaultReboot           = 'IfRequired'        # Always | IfRequired | Never
        InstallTimeoutMinutes   = 90                  # per patch
        RebootTimeoutMinutes    = 30
        StaleMinutes            = 20                  # no sign of life for this long = "Stale"
        RemovePatchAfterInstall = $true               # delete the copied patch from the server after installing
        MinFreeSpaceGB          = 5                   # free space to keep on the server's drive on top of the patch
        DetectParallel          = 10                  # how many OS detections run at once
    }
}

function Initialize-ToolFolders {
    param([string]$Root)
    foreach ($d in 'Status', 'Logs', 'Patches') { New-Item -ItemType Directory -Force -Path (Join-Path $Root $d) | Out-Null }
    foreach ($os in $OsMap.Values) { New-Item -ItemType Directory -Force -Path (Join-Path $Root "Patches\$($os.Folder)") | Out-Null }
    $cfgFile = Join-Path $Root 'config.json'
    if (-not (Test-Path -LiteralPath $cfgFile)) { Get-DefaultConfig | ConvertTo-Json | Set-Content -LiteralPath $cfgFile -Encoding UTF8 }
}

function Get-ToolConfig {
    param([string]$Root)
    $cfg = Get-DefaultConfig
    $file = Join-Path $Root 'config.json'
    if (Test-Path -LiteralPath $file) {
        $json = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
        foreach ($p in $json.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
    }
    [pscustomobject]$cfg
}

function Get-StatusFile { param([string]$Root, [string]$Server) Join-Path $Root ("Status\{0}.json" -f $Server.ToUpper()) }
function Get-LockFile   { param([string]$Root, [string]$Server) Join-Path $Root ("Status\{0}.lock" -f $Server.ToUpper()) }
function Get-LogFile    { param([string]$Root, [string]$Server) Join-Path $Root ("Logs\{0}.log" -f $Server.ToUpper()) }

function New-ServerStatus {
    param([string]$Server)
    [pscustomobject][ordered]@{
        Server = $Server.ToUpper(); OS = ''; Build = ''; Version = ''; PatchFolder = ''
        State = 'New'; Step = 'Added'; Owner = ''; Heartbeat = ''; LastUpdate = (Get-Date).ToString('s')
        LastResult = ''; LastRun = ''; PendingReboot = ''; FreeGB = ''
        AddedBy = (Get-UserTag); AddedAt = (Get-Date).ToString('s')
    }
}

function Read-ServerStatus {
    param([string]$Root, [string]$Server)
    $file = Get-StatusFile $Root $Server
    for ($i = 0; $i -lt 5; $i++) {
        try {
            if (-not (Test-Path -LiteralPath $file)) { return $null }
            return ([IO.File]::ReadAllText($file) | ConvertFrom-Json)
        } catch { Start-Sleep -Milliseconds 200 }   # file is being replaced right now; try again
    }
    $null
}

# Writes to a temp file first and then swaps it in, so readers never see a half-written file.
function Write-ServerStatus {
    param([string]$Root, $Status)
    $file = Get-StatusFile $Root $Status.Server
    $tmp = '{0}.{1}.{2}.tmp' -f $file, $PID, [guid]::NewGuid().ToString('N').Substring(0, 6)
    [IO.File]::WriteAllText($tmp, ($Status | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    for ($i = 0; $i -lt 10; $i++) {
        try {
            if (Test-Path -LiteralPath $file) { [IO.File]::Replace($tmp, $file, $null) } else { [IO.File]::Move($tmp, $file) }
            return
        } catch { Start-Sleep -Milliseconds 200 }
    }
    try { [IO.File]::Copy($tmp, $file, $true) } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

function Update-ServerStatus {
    param([string]$Root, [string]$Server, [hashtable]$Set)
    $s = Read-ServerStatus $Root $Server
    if (-not $s) { $s = New-ServerStatus $Server }
    $h = [ordered]@{}
    foreach ($p in $s.PSObject.Properties) { $h[$p.Name] = $p.Value }
    foreach ($k in $Set.Keys) { $h[$k] = $Set[$k] }
    $h['LastUpdate'] = (Get-Date).ToString('s')
    Write-ServerStatus $Root ([pscustomobject]$h)
}

function Get-AllServerStatus {
    param([string]$Root)
    Get-ChildItem -LiteralPath (Join-Path $Root 'Status') -Filter '*.json' -File -ErrorAction SilentlyContinue |
        ForEach-Object { Read-ServerStatus $Root $_.BaseName } | Where-Object { $_ -and $_.Server }
}

# ---- Lock: one file per server. Creating it is atomic, so only one person can get it. ---------------
function New-ServerLock {
    param([string]$Root, [string]$Server)
    try {
        $fs = [IO.File]::Open((Get-LockFile $Root $Server), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        $bytes = [Text.Encoding]::UTF8.GetBytes("$(Get-UserTag) $((Get-Date).ToString('s'))")
        $fs.Write($bytes, 0, $bytes.Length); $fs.Close()
        $true
    } catch { $false }
}
function Remove-ServerLock { param([string]$Root, [string]$Server) Remove-Item -LiteralPath (Get-LockFile $Root $Server) -Force -ErrorAction SilentlyContinue }
function Test-ServerLock   { param([string]$Root, [string]$Server) Test-Path -LiteralPath (Get-LockFile $Root $Server) }
function Get-LockOwner {
    param([string]$Root, [string]$Server)
    try { (Get-Content -LiteralPath (Get-LockFile $Root $Server) -Raw).Trim() } catch { 'unknown' }
}

function Get-PatchSet {
    param([string]$Root, [string]$Folder)
    $dir = Join-Path $Root "Patches\$Folder"
    if (-not $Folder -or -not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension.ToLower() -in $PatchExtensions } | Sort-Object Name)
}

function Write-PatchLog {
    param([string]$Root, [string]$Server, [string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1,-5}] {2,-12} {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $env:USERNAME, $Message
    for ($i = 0; $i -lt 5; $i++) {
        try { [IO.File]::AppendAllText((Get-LogFile $Root $Server), $line + "`r`n", (New-Object Text.UTF8Encoding $false)); return }
        catch { Start-Sleep -Milliseconds 150 }
    }
}

function Get-InstallStatus {
    param([int]$ExitCode)
    switch ($ExitCode) {
        0           { 'Success' }
        3010        { 'SuccessRebootRequired' }
        1641        { 'SuccessRebootInitiated' }
        2359302     { 'AlreadyInstalled' }   # 0x00240006 WU_S_ALREADY_INSTALLED (wusa)
        1638        { 'AlreadyInstalled' }   # MSI: same or newer version installed
        -2145124329 { 'NotApplicable' }      # 0x80240017 WU_E_NOT_APPLICABLE (wusa)
        -2146497506 { 'NotApplicable' }      # 0x800F081E CBS_E_NOT_APPLICABLE (dism)
        default     { 'Failed' }
    }
}

# Runs on the server as SYSTEM (through a scheduled task). Reads patchjob.json next to it and
# writes the installer's exit code to a result file that the worker polls.
$PatchWrapperScript = @'
$job = Get-Content -Raw -Path (Join-Path $PSScriptRoot 'patchjob.json') | ConvertFrom-Json
$result = @{ ExitCode = -1; Error = $null }
try {
    $p = Start-Process -FilePath $job.Exe -ArgumentList $job.Arguments -Wait -PassThru -WindowStyle Hidden
    $result.ExitCode = $p.ExitCode
} catch {
    $result.Error = $_.Exception.Message
}
$result.Finished = (Get-Date).ToString('s')
$result | ConvertTo-Json | Set-Content -Path $job.ResultFile -Encoding UTF8
'@
