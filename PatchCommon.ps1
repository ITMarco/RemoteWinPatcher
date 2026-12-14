# Shared helpers for PatchTool.ps1 (the window) and PatchWorker.ps1 (does the work for one server).
# Dot-source this file:  . (Join-Path $PSScriptRoot 'PatchCommon.ps1')

$ToolVersion = '0.3'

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

$PatchExtensions = '.msu', '.cab', '.msi', '.exe'

# Name of the example parameter file put in every patch folder (never used as parameters itself)
$ExampleParamsName = 'exampleparams.json'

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
# ---- Logs: one new file per run (<SERVER>_yyyyMMdd_HHmmss.log), never overwritten -----------------
# Actions from the window that are not part of a run (added, removed, ...) go to <SERVER>_history.log.
function Get-HistoryLogFile { param([string]$Root, [string]$Server) Join-Path $Root ("Logs\{0}_history.log" -f $Server.ToUpper()) }

function New-RunLogFile {
    param([string]$Root, [string]$Server)
    $base = Join-Path $Root ("Logs\{0}_{1}" -f $Server.ToUpper(), (Get-Date -Format 'yyyyMMdd_HHmmss'))
    for ($n = 1; $n -lt 100; $n++) {
        $file = if ($n -eq 1) { "$base.log" } else { "$base`_$n.log" }   # two runs in the same second
        try { $fs = [IO.File]::Open($file, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite); $fs.Close(); return $file }
        catch { }
    }
    throw "Could not create a new log file for $Server"
}

# All log files of one server, newest run first, then the history log, then a 0.2-style log.
function Get-ServerLogFiles {
    param([string]$Root, [string]$Server)
    $srv = [regex]::Escape($Server.ToUpper())
    $all = @(Get-ChildItem -LiteralPath (Join-Path $Root 'Logs') -Filter '*.log' -File -ErrorAction SilentlyContinue)
    $runs = @($all | Where-Object { $_.Name -match "^$srv`_\d{8}_\d{6}(_\d+)?\.log$" } | Sort-Object Name -Descending)
    $other = @($all | Where-Object { $_.Name -match "^$srv(_history)?\.log$" } | Sort-Object Name -Descending)
    @($runs) + @($other)
}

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

# ---- Parameter file per patch: <patch name>.json next to the patch (agent.exe -> agent.json) -------
function Get-PatchParamsFile { param($PatchFile) [IO.Path]::ChangeExtension($PatchFile.FullName, '.json') }

# Returns the parameters as an object, $null when there is no .json, or throws when the .json is wrong.
function Read-PatchParams {
    param($PatchFile)
    $file = Get-PatchParamsFile $PatchFile
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { $p = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json }
    catch { throw "$(Split-Path $file -Leaf) is not valid JSON: $($_.Exception.Message)" }
    if ($null -eq $p.PSObject.Properties['Arguments']) { throw "$(Split-Path $file -Leaf) has no ""Arguments"" setting." }
    foreach ($k in 'SuccessExitCodes', 'RebootExitCodes') {
        if ($p.PSObject.Properties[$k] -and @($p.$k | Where-Object { "$_" -notmatch '^-?\d+$' }).Count) { throw "$(Split-Path $file -Leaf): $k must be a list of numbers, like [0, 3010]." }
    }
    $p
}

# Checks a patch before anything is copied. Returns a problem text, or $null when it is fine.
function Test-PatchReady {
    param($PatchFile)
    try { $null = Read-PatchParams $PatchFile } catch { return $_.Exception.Message }
    $null
}

# Recommended silent switches per .exe installer type (used when the .exe has no .json)
$ExeDefaultSwitches = [ordered]@{
    'Inno Setup'         = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    'NSIS'               = '/S'
    'WiX Burn'           = '/quiet /norestart'
    'InstallShield'      = '/s /v"/qn REBOOT=ReallySuppress"'
    'Advanced Installer' = '/exenoui /qn /norestart'
    'Microsoft'          = '/quiet /norestart'
    'Unknown'            = '/quiet /norestart'
}

$script:ExeTypeCache = @{}

# Works out which tool built an .exe installer, from its version info and the first 8 MB of the file.
function Get-ExeInstallerType {
    param($PatchFile)
    $key = '{0}|{1}|{2}' -f $PatchFile.FullName, $PatchFile.Length, $PatchFile.LastWriteTimeUtc.Ticks
    if ($script:ExeTypeCache.ContainsKey($key)) { return $script:ExeTypeCache[$key] }

    $info = ''
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($PatchFile.FullName)
        $info = "$($vi.Comments) $($vi.FileDescription) $($vi.ProductName) $($vi.CompanyName) $($vi.InternalName) $($vi.OriginalFilename)"
    } catch { }
    $bytes = ''
    try {
        $fs = [IO.File]::OpenRead($PatchFile.FullName)
        try {
            $buf = New-Object byte[] ([Math]::Min($fs.Length, 8MB))
            $read = $fs.Read($buf, 0, $buf.Length)
            $bytes = [Text.Encoding]::ASCII.GetString($buf, 0, $read)
        } finally { $fs.Close() }
    } catch { }

    $type = if     ($bytes -match '\.wixburn')                                       { 'WiX Burn' }
            elseif ($bytes -match 'Inno Setup' -or $info -match 'Inno Setup')         { 'Inno Setup' }
            elseif ($bytes -match 'NullsoftInst|Nullsoft\.NSIS|Nullsoft Install')     { 'NSIS' }
            elseif ($bytes -match 'Advanced Installer' -or $info -match 'Advanced Installer') { 'Advanced Installer' }
            elseif ($bytes -match 'InstallShield' -or $info -match 'InstallShield')   { 'InstallShield' }
            elseif ($info -match 'Microsoft')                                          { 'Microsoft' }
            else                                                                      { 'Unknown' }
    $script:ExeTypeCache[$key] = $type
    $type
}

# Command line for a patch on the server. With a .json, its Arguments replace the default switches;
# the patch file itself is always filled in by the tool. Source says where the switches came from.
function Get-PatchCommand {
    param($PatchFile, [string]$RemotePatch, $Params)
    $ext = $PatchFile.Extension.ToLower()
    $useOwn = $null -ne $Params
    $own = if ($useOwn) { [string]$Params.Arguments } else { '' }
    $source = if ($useOwn) { "parameter file $([IO.Path]::GetFileNameWithoutExtension($PatchFile.Name)).json" } else { "default for $ext" }
    switch ($ext) {
        '.msu' { $exe = 'wusa.exe';    $switches = if ($useOwn) { $own } else { '/quiet /norestart' }
                 $arguments = "`"$RemotePatch`" $switches" }
        '.cab' { $exe = 'dism.exe';    $switches = if ($useOwn) { $own } else { '/Quiet /NoRestart' }
                 $arguments = "/Online /Add-Package /PackagePath:`"$RemotePatch`" $switches" }
        '.msi' { $exe = 'msiexec.exe'; $switches = if ($useOwn) { $own } else { "/qn /norestart /l*v `"$RemotePatch.log`"" }
                 $arguments = "/i `"$RemotePatch`" $switches" }
        '.exe' {
            $exe = $RemotePatch
            if ($useOwn) { $switches = $own }
            else {
                $type = Get-ExeInstallerType $PatchFile
                $switches = $ExeDefaultSwitches[$type]
                $source = if ($type -eq 'Unknown') { 'default (installer type not recognised - add a .json if this is wrong)' } else { "default for $type installer" }
            }
            $arguments = $switches
        }
    }
    [pscustomobject]@{ Exe = $exe; Arguments = ([string]$arguments).Trim(); Switches = ([string]$switches).Trim(); Source = $source }
}

function Get-ExampleParamsJson {
@'
{
    "_help": "Copy this file next to a patch and give it the patch's name with .json, for example agent.exe -> agent.json. Required for .exe patches, optional for .msu/.cab/.msi. Arguments REPLACE the default silent switches; the tool adds the patch file itself. Remove the lines you don't need.",
    "_examples": "exe: /quiet /norestart  or  /S  or  /VERYSILENT /NORESTART   |   msi: /qn /norestart MYPROPERTY=1   |   msu: /quiet /norestart",
    "Arguments": "/quiet /norestart",
    "SuccessExitCodes": [0],
    "RebootExitCodes": [3010, 1641],
    "TimeoutMinutes": 60
}
'@
}

# Puts exampleparams.json in every OS patch folder where it is missing. Returns the files it created.
function New-ExampleParamsFiles {
    param([string]$Root)
    foreach ($os in $OsMap.Values) {
        $dir = Join-Path $Root "Patches\$($os.Folder)"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $file = Join-Path $dir $ExampleParamsName
        if (-not (Test-Path -LiteralPath $file)) {
            [IO.File]::WriteAllText($file, (Get-ExampleParamsJson), (New-Object Text.UTF8Encoding $false))
            $file
        }
    }
}

function Write-PatchLog {
    param([string]$Root, [string]$Server, [string]$Message, [string]$Level = 'INFO', [string]$LogFile)
    if (-not $LogFile) { $LogFile = Get-HistoryLogFile $Root $Server }
    $line = '{0} [{1,-5}] {2,-12} {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $env:USERNAME, $Message
    for ($i = 0; $i -lt 5; $i++) {
        try { [IO.File]::AppendAllText($LogFile, $line + "`r`n", (New-Object Text.UTF8Encoding $false)); return }   # always appends
        catch { Start-Sleep -Milliseconds 150 }
    }
}

# Exit code -> result. Codes from the patch's .json (SuccessExitCodes / RebootExitCodes) win.
function Get-InstallStatus {
    param([int]$ExitCode, $Params)
    if ($Params) {
        if ($Params.PSObject.Properties['RebootExitCodes'] -and @($Params.RebootExitCodes | ForEach-Object { [int]$_ }) -contains $ExitCode) {
            return $(if ($ExitCode -eq 1641) { 'SuccessRebootInitiated' } else { 'SuccessRebootRequired' })
        }
        if ($Params.PSObject.Properties['SuccessExitCodes'] -and @($Params.SuccessExitCodes | ForEach-Object { [int]$_ }) -contains $ExitCode) {
            return 'Success'
        }
    }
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
