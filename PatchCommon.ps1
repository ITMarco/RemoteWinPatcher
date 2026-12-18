# Shared helpers for PatchTool.ps1 (the window) and PatchWorker.ps1 (does the work for one server).
# Dot-source this file:  . (Join-Path $PSScriptRoot 'PatchCommon.ps1')

$ToolVersion = '0.6.1'

# Started from PowerShell 7, Windows PowerShell inherits its module folders and then fails to load some of
# its own modules (such as the one that protects passwords). Put our own module folder first.
if ($PSVersionTable.PSVersion.Major -lt 6 -and -not $env:PSModulePath.StartsWith("$PSHOME\Modules;", [StringComparison]::OrdinalIgnoreCase)) {
    $env:PSModulePath = "$PSHOME\Modules;$env:PSModulePath"
}

# Windows build number -> OS name and the patch folder under <Root>\Patches
$OsMap = [ordered]@{
    '17763' = @{ Name = 'Windows Server 2019'; Folder = '2019' }
    '20348' = @{ Name = 'Windows Server 2022'; Folder = '2022' }
    '26100' = @{ Name = 'Windows Server 2025'; Folder = '2025' }
}

# Patches for every server, whatever its OS (such as .NET or SQL Server updates): installed after the OS patches
$GenericFolder = 'Generic'
$PatchFolders = @($OsMap.Values | ForEach-Object { $_.Folder }) + $GenericFolder

# States in which someone is (or should be) busy with a server
$ActiveStates = 'Queued', 'Running', 'Rebooting', 'Detecting', 'Enabling'

# Work that changes the server: needs the server's lock, and shares the "Max at once" limit
$LockModes = 'Patch', 'Reboot'

# States in which the tool cannot reach the server over WinRM
$NoRemotingStates = 'NoAccess', 'NoWinRM', 'Unreachable'

# True when an error means "this account may not log on / has no rights", so another account could work.
# Looks at error codes first (they don't depend on the Windows language), then at the text.
function Test-AccessDenied($ErrorRecord) {
    $codes = 5, 1326, 1327, 1328, 1329, 1330, 1331, 1385, 1907, 1909,      # Win32: access denied, logon failures
             -2147024891, -2147023570,                                     # 0x80070005, 0x8007052E
             -2146893044, -2146893042, -2146893039                         # 0x8009030C, 0x8009030E, 0x80090311 (logon denied, no credentials, no logon server)
    $text = ''
    $ex = $ErrorRecord.Exception
    while ($ex) {
        foreach ($name in 'ErrorCode', 'NativeErrorCode', 'HResult') {
            $prop = $ex.PSObject.Properties[$name]
            if ($prop -and $prop.Value -is [int] -and $prop.Value -in $codes) { return $true }
        }
        $text += " $($ex.Message)"
        $ex = $ex.InnerException
    }
    $text += " $($ErrorRecord.ErrorDetails) $($ErrorRecord.FullyQualifiedErrorId)"
    $text -match 'AccessDenied|access is denied|logon failure|user name or password is incorrect|0x80070005|0x8007052e|0x8009030c|0x8009030e|0x80090311|Code="(5|1326)"'
}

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
        WindowsBusyMinutes      = 30                  # "Reboot..." waits this long for Windows' own update work (TiWorker)
        StaleMinutes            = 20                  # no sign of life for this long = "Stale"
        RemovePatchAfterInstall = $true               # delete the copied patch from the server after installing
        MinFreeSpaceGB          = 5                   # free space to keep on the server's drive on top of the patch
        DetectParallel          = 10                  # how many OS detections run at once
        NeverReboot             = @()                 # extra servers the tool must never reboot (see Get-ProtectedServers)
    }
}

function Initialize-ToolFolders {
    param([string]$Root)
    foreach ($d in 'Status', 'Logs', 'Patches') { New-Item -ItemType Directory -Force -Path (Join-Path $Root $d) | Out-Null }
    foreach ($f in $PatchFolders) { New-Item -ItemType Directory -Force -Path (Join-Path $Root "Patches\$f") | Out-Null }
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

# ---- Servers the tool must never reboot ------------------------------------------------------------
# A reboot of the computer the tool runs on would kill every patch run started there.
function Get-ShortName([string]$Name) {
    $n = "$Name".Trim().ToUpper()
    if ($n -match '^\d{1,3}(\.\d{1,3}){3}$' -or $n.Contains(':')) { return $n }      # IP address
    $n = ($n -split '\.')[0]
    if ($n.Length -gt 15) { $n.Substring(0, 15) } else { $n }                        # Windows cuts computer names at 15
}

# Remembers that the tool is used on this computer (window and worker both call this)
function Register-ToolHost([string]$Root) {
    $file = Join-Path $Root "Status\$([Environment]::MachineName.ToUpper()).toolhost"
    [IO.File]::WriteAllText($file, "$(Get-UserTag) $((Get-Date).ToString('s'))")
}

# Names of the server that holds the data folder, or nothing when the folder is on this computer
function Get-ShareHost([string]$Root) {
    $path = $Root
    if ($path -match '^([A-Za-z]:)') { $path = [string](Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($Matches[1])'").ProviderName }   # mapped drive
    if ($path -notmatch '^\\\\([^\\?.][^\\]*)\\') { return }
    $name = $Matches[1]
    $name
    try { [System.Net.Dns]::GetHostEntry($name).HostName } catch { }                 # real name behind an alias
}

# Short name -> why it is protected
function Get-ProtectedServers([string]$Root, $Config) {
    $list = [ordered]@{}
    $list[(Get-ShortName ([Environment]::MachineName))] = 'the tool is running on it'
    foreach ($n in @(Get-ShareHost $Root)) { if ($n) { $k = Get-ShortName $n; if (-not $list.Contains($k)) { $list[$k] = "it holds the tool's shared folder" } } }
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $Root 'Status') -Filter '*.toolhost' -File -ErrorAction Stop)) {
        $k = Get-ShortName $f.BaseName; if (-not $list.Contains($k)) { $list[$k] = 'the tool is used on it' }
    }
    foreach ($n in @($Config.NeverReboot)) { if ($n) { $k = Get-ShortName $n; if (-not $list.Contains($k)) { $list[$k] = 'it is in NeverReboot in config.json' } } }
    $list
}

# Why a server may not be rebooted, or '' when it may
function Get-ProtectionReason([string]$Root, $Config, [string[]]$Names) {
    $list = Get-ProtectedServers $Root $Config
    foreach ($n in $Names) { if ($n -and $list.Contains((Get-ShortName $n))) { return [string]$list[(Get-ShortName $n)] } }
    ''
}

# Do these switches keep the installer from restarting the server by itself?
function Test-NoRestartSwitch([string]$Switches) {
    $Switches -match 'no-?restart|no-?reboot|REBOOT="?R' -and $Switches -notmatch 'force-?restart|force-?reboot|REBOOT="?F'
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

# Reads a file without getting in the way of someone who replaces or deletes it at that moment
function Read-SharedText([string]$File) {
    $fs = [IO.File]::Open($File, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Close() }
}

function Read-ServerStatus {
    param([string]$Root, [string]$Server)
    $file = Get-StatusFile $Root $Server
    for ($i = 0; $i -lt 5; $i++) {
        try {
            if (-not (Test-Path -LiteralPath $file)) { return $null }
            return (Read-SharedText $file | ConvertFrom-Json)
        } catch { Start-Sleep -Milliseconds 200 }   # file is being replaced right now; try again
    }
    $null
}

# Writes to a temp file first and then swaps it in, so readers never see a half-written file.
function Write-ServerStatus { param([string]$Root, $Status) Write-SharedJson (Get-StatusFile $Root $Status.Server) $Status }
function Write-SharedJson([string]$file, $Data) {
    $tmp = '{0}.{1}.{2}.tmp' -f $file, $PID, [guid]::NewGuid().ToString('N').Substring(0, 6)
    [IO.File]::WriteAllText($tmp, ($Data | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false))
    for ($i = 0; $i -lt 10; $i++) {
        try {
            if (Test-Path -LiteralPath $file) { [IO.File]::Replace($tmp, $file, $null, $true) } else { [IO.File]::Move($tmp, $file) }
            return
        } catch { Start-Sleep -Milliseconds 200 }
    }
    try { [IO.File]::Copy($tmp, $file, $true) }
    catch {
        if ($_.Exception.InnerException -isnot [UnauthorizedAccessException]) { throw }
        throw "Your account may not change Status\$(Split-Path $file -Leaf), probably because someone else made it. Everyone who uses the tool needs Modify rights on the whole Status folder, also on files made by others (see Troubleshooting in the README)."
    } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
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

# ---- Is Windows itself still working on updates (wusa.exe, TiWorker.exe)? -------------------------------------
# Kept in its own file (Status\<SERVER>.busy), so a background check can never overwrite the status of a patch run.
# WatchUntil: the window of Owner checks again until then.
function Get-BusyFile { param([string]$Root, [string]$Server) Join-Path $Root ("Status\{0}.busy" -f $Server.ToUpper()) }
function Read-BusyInfo([string]$Root, [string]$Server) {
    $file = Get-BusyFile $Root $Server
    try { if (Test-Path -LiteralPath $file) { Read-SharedText $file | ConvertFrom-Json } } catch { }
}
function Remove-BusyInfo([string]$Root, [string]$Server) { Remove-Item -LiteralPath (Get-BusyFile $Root $Server) -Force -ErrorAction SilentlyContinue }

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
function Remove-ServerLock {
    param([string]$Root, [string]$Server)
    $file = Get-LockFile $Root $Server
    for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $file); $i++) {
        try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 200 }      # someone (or a virus scanner) has it open
    }
}
function Test-ServerLock   { param([string]$Root, [string]$Server) Test-Path -LiteralPath (Get-LockFile $Root $Server) }
function Get-LockOwner {
    param([string]$Root, [string]$Server)
    try { (Read-SharedText (Get-LockFile $Root $Server)).Trim() } catch { 'unknown' }
}

# The patches in one folder, in the order they are installed
function Get-FolderPatches {
    param([string]$Root, [string]$Folder)
    $dir = Join-Path $Root "Patches\$Folder"
    if (-not $Folder -or -not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension.ToLower() -in $PatchExtensions } | Sort-Object Name)
}

# All patches for a server: those of its OS folder first, then the Generic ones
function Get-PatchSet {
    param([string]$Root, [string]$Folder)
    if (-not $Folder) { return @() }
    @(Get-FolderPatches $Root $Folder) + @(Get-FolderPatches $Root $GenericFolder)
}

# Patch name for lists, marked when it comes from the Generic folder
function Get-PatchLabel($PatchFile) { $PatchFile.Name + $(if ($PatchFile.Directory.Name -eq $GenericFolder) { " ($GenericFolder)" }) }

# Both folders are copied to the same folder on the server, so a name may be used only once
function Get-DuplicatePatches($Patches) { @($Patches | Group-Object Name | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name }) }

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
    $name = Split-Path $file -Leaf
    if ($p.Arguments -isnot [string]) { throw "${name}: Arguments must be text between quotes, like ""/S /norestart""." }
    $known = 'Arguments', 'SuccessExitCodes', 'RebootExitCodes', 'TimeoutMinutes', 'Verify', 'OnlyIf'
    $unknown = @($p.PSObject.Properties.Name | Where-Object { $_ -notin $known -and $_ -notlike '_*' })     # _help and other _names are comments
    if ($unknown) { throw "${name}: unknown setting $($unknown -join ', '). Known settings: $($known -join ', ')." }
    if ($p.PSObject.Properties['TimeoutMinutes'] -and ("$($p.TimeoutMinutes)" -notmatch '^\d{1,4}$' -or [int]$p.TimeoutMinutes -lt 1 -or [int]$p.TimeoutMinutes -gt 1440)) {
        throw "${name}: TimeoutMinutes must be a whole number from 1 to 1440."
    }
    foreach ($check in 'Verify', 'OnlyIf') {
        if (-not $p.PSObject.Properties[$check]) { continue }
        $v = $p.$check
        $vHelp = $check + ' needs a File or a Program, and optionally a MinVersion, like { "Program": "My Agent*", "MinVersion": "5.2" }'
        if ($v -isnot [System.Management.Automation.PSCustomObject]) { throw "${name}: $vHelp." }
        $vUnknown = @($v.PSObject.Properties.Name | Where-Object { $_ -notin 'File', 'Program', 'MinVersion' })
        if ($vUnknown) { throw "${name}: unknown $check setting $($vUnknown -join ', '). $vHelp." }
        if ([bool]$v.File -eq [bool]$v.Program) { throw "${name}: $vHelp." }
        if ($v.MinVersion -and "$($v.MinVersion)" -notmatch '^\d+(\.\d+){1,3}$') { throw "${name}: MinVersion must look like ""5.2"" or ""5.2.0.1""." }
    }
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
    "_help": "Copy this file next to a patch and give it the patch's name with .json, for example agent.exe -> agent.json. Arguments REPLACE the default silent switches; the tool adds the patch file itself. Remove the lines you don't need.",
    "_examples": "exe: /quiet /norestart  or  /S  or  /VERYSILENT /NORESTART   |   msi: /qn /norestart MYPROPERTY=1   |   msu: /quiet /norestart",
    "_verify": "Optional check after the install. Add one of these lines:  \"Verify\": { \"Program\": \"My Agent*\", \"MinVersion\": \"5.2\" }   or   \"Verify\": { \"File\": \"C:\\\\Program Files\\\\Agent\\\\agent.exe\" }",
    "_onlyif": "Optional: only install on servers that have this program or file; other servers skip the patch. Example:  \"OnlyIf\": { \"Program\": \"Microsoft SQL Server 2019 (64-bit)\" }",
    "Arguments": "/quiet /norestart",
    "SuccessExitCodes": [0],
    "RebootExitCodes": [3010, 1641],
    "TimeoutMinutes": 60
}
'@
}

# Puts exampleparams.json in every patch folder where it is missing. Returns the files it created.
function New-ExampleParamsFiles {
    param([string]$Root)
    foreach ($f in $PatchFolders) {
        $dir = Join-Path $Root "Patches\$f"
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
    $start = @{ FilePath = $job.Exe; Wait = $true; PassThru = $true; WindowStyle = 'Hidden' }
    if ("$($job.Arguments)".Trim()) { $start.ArgumentList = $job.Arguments }
    $p = Start-Process @start
    $result.ExitCode = $p.ExitCode
} catch {
    $result.Error = $_.Exception.Message
}
$result.Finished = (Get-Date).ToString('s')
$result | ConvertTo-Json | Set-Content -Path "$($job.ResultFile).tmp" -Encoding UTF8
Move-Item -Path "$($job.ResultFile).tmp" -Destination $job.ResultFile -Force      # never a half-written result
'@

# ---- Script blocks that run on the server -----------------------------------------------------------

# How is the install doing? The task state is read before the result, so a finished task always has its result.
$PollInstallScript = {
    param($folder, $taskName)
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $state = if ($task) { [string]$task.State } else { 'Missing' }
    $file = Join-Path $folder "$taskName.result.json"
    [pscustomobject]@{
        TaskState = $state
        Boot      = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        Result    = $(if (Test-Path $file) { Get-Content -Raw $file | ConvertFrom-Json })
    }
}

# Is Windows still working on updates? Returns the program that is busy, or ''.
# wusa.exe only runs while it installs something, so that always counts. TiWorker.exe can stay
# open for minutes without doing anything, so look at what it does during a few seconds: processor time (in 100 ns) and disk operations.
$WindowsBusyScript = {
    param($seconds)
    function Get-Work {
        $p = @(Get-CimInstance Win32_Process -Filter "Name='TiWorker.exe'")
        if (-not $p.Count) { return }
        $cpu = 0; $disk = 0
        foreach ($x in $p) { $cpu += $x.KernelModeTime + $x.UserModeTime; $disk += $x.ReadOperationCount + $x.WriteOperationCount }
        [pscustomobject]@{ Ids = (@($p | ForEach-Object { $_.ProcessId } | Sort-Object) -join ','); Cpu = $cpu; Disk = $disk }
    }
    if (Get-CimInstance Win32_Process -Filter "Name='wusa.exe'") { return 'wusa' }
    $before = Get-Work
    if (-not $before) { return '' }
    Start-Sleep -Seconds $seconds
    $after = Get-Work
    if (-not $after) { return '' }
    if ($after.Ids -ne $before.Ids -or $after.Cpu - $before.Cpu -ge 1000000 -or $after.Disk - $before.Disk -ge 10) { 'TiWorker' } else { '' }
}

# Installers of an earlier run that are still busy (programs started from, or with a file in, the patch folder),
# and any wusa.exe: whoever started it, Windows installs only one update at a time
$LeftoverScript = {
    param($folder)
    $prefix = $folder.TrimEnd('\') + '\'
    Get-CimInstance Win32_Process | Where-Object {
        $_.Name -eq 'wusa.exe' -or
        ("$($_.ExecutablePath)".StartsWith($prefix, 'OrdinalIgnoreCase')) -or
        ($_.Name -in 'dism.exe', 'msiexec.exe', 'powershell.exe' -and "$($_.CommandLine)".IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    } | ForEach-Object { "$($_.Name) (process $($_.ProcessId))" }
}

# Stops a hung installer: our wrapper and every process started below it. Returns what was stopped.
$StopInstallerScript = {
    param($folder, $taskName)
    $wrapper = Join-Path $folder "$taskName.ps1"
    $all = @(Get-CimInstance Win32_Process)
    $roots = @($all | Where-Object { $_.Name -eq 'powershell.exe' -and "$($_.CommandLine)".IndexOf($wrapper, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    $children = New-Object System.Collections.ArrayList
    $todo = New-Object System.Collections.Queue
    foreach ($r in $roots) { $todo.Enqueue($r) }
    while ($todo.Count) {
        $parent = $todo.Dequeue()
        foreach ($c in $all) {
            # CreationDate guards against a process id that was reused
            if ($c.ParentProcessId -eq $parent.ProcessId -and $c.ProcessId -ne $parent.ProcessId -and $c.CreationDate -ge $parent.CreationDate) { [void]$children.Add($c); $todo.Enqueue($c) }
        }
    }
    foreach ($x in @($roots) + @($children)) { Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue }
    $children | Where-Object { $_.Name -ne 'conhost.exe' } | ForEach-Object { $_.Name }
}

# The optional Verify and OnlyIf checks of a patch: a file, or a program in the list of installed programs
$VerifyScript = {
    param($file, $program, $minVersion)
    function ConvertTo-Version([string]$Text) {
        if ($Text -notmatch '^\s*(\d+(\.\d+){0,3})') { return $null }
        $n = @($Matches[1] -split '\.') + '0', '0', '0', '0'
        [version]($n[0..3] -join '.')
    }
    if ($file) {
        $path = [Environment]::ExpandEnvironmentVariables($file)
        if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ Ok = $false; Text = "file $path not found" } }
        $what = Split-Path $path -Leaf
        $i = (Get-Item -LiteralPath $path).VersionInfo
        $versions = @('{0}.{1}.{2}.{3}' -f $i.FileMajorPart, $i.FileMinorPart, $i.FileBuildPart, $i.FilePrivatePart)
    } else {
        $found = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
                   Where-Object { $_.DisplayName -like $program })
        if (-not $found.Count) { return [pscustomobject]@{ Ok = $false; Text = "program '$program' is not installed" } }
        $what = [string]$found[0].DisplayName
        $versions = @($found | ForEach-Object { [string]$_.DisplayVersion })
    }
    if (-not $minVersion) { return [pscustomobject]@{ Ok = $true; Text = "$what found" } }
    $best = $versions | Sort-Object { ConvertTo-Version $_ } -Descending | Select-Object -First 1
    $bestVersion = ConvertTo-Version $best
    [pscustomobject]@{ Ok = ($null -ne $bestVersion -and $bestVersion -ge (ConvertTo-Version $minVersion)); Text = "$what version $best, needs $minVersion or newer" }
}
