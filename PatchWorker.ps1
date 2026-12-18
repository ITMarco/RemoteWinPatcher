<#
.SYNOPSIS
    Does the work for ONE server: detects the OS, and in Patch mode installs every patch from
    <Root>\Patches\<2019|2022|2025> in name order, reboots and verifies.

.DESCRIPTION
    Normally started in the background by PatchTool.ps1. You can also run it by hand:

        .\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Detect
        .\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Patch -Reboot IfRequired

    Progress goes to <Root>\Status\<SERVER>.json (shown in the window) and to a new log file per run:
    <Root>\Logs\<SERVER>_yyyyMMdd_HHmmss.log
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Server,
    [ValidateSet('Detect', 'Patch', 'EnableWinRM', 'Reboot', 'BusyCheck')][string]$Mode = 'Detect',
    [ValidateSet('Always', 'IfRequired', 'Never')][string]$Reboot = 'IfRequired',
    [switch]$RebootFirst,   # Patch mode: reboot the server first, then patch ("Reboot and retry")
    [switch]$LockTaken,     # the window already took the server's lock
    [string]$LogFile,       # log file of this run (the window creates it when queueing); new one if empty
    [pscredential]$Credential   # other account for the server; by hand: -Credential (Get-Credential)
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PatchCommon.ps1')

$Root = $Root.TrimEnd('\')
$Server = $Server.Trim().ToUpper()
Initialize-ToolFolders $Root          # Status / Logs / Patches folders, in case the window was never started here
$cfg = Get-ToolConfig $Root
$me = Get-UserTag
$account = "$env:USERDOMAIN\$env:USERNAME"
# The window hands over other credentials as "user|password encrypted by Windows for this user on this PC".
# It is removed from the environment right away, so nothing we start inherits it.
$credProblem = ''
if (-not $Credential -and $env:RWP_CREDENTIAL) {
    try {
        $credUser, $credSecret = $env:RWP_CREDENTIAL -split '\|', 2
        $Credential = New-Object System.Management.Automation.PSCredential($credUser, (ConvertTo-SecureString $credSecret))
    } catch { $credProblem = "Could not read the other credentials: $($_.Exception.Message)" }
}
$env:RWP_CREDENTIAL = $null
$auth = @{}                  # added to every command that connects to the server
if ($Credential) { $auth.Credential = $Credential; $account = $Credential.UserName }
$failState = 'Failed'        # state to end in when the run fails; set to NoAccess / NoWinRM / Unreachable when we can't get in
$taskName = 'RemotePatchInstall'
$remoteFolder = $cfg.RemoteFolder
if ($Mode -eq 'BusyCheck') { $LogFile = Get-HistoryLogFile $Root $Server }      # runs often: no log file of its own
if (-not $LogFile) { $LogFile = New-RunLogFile $Root $Server }

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    try { Write-PatchLog $Root $Server $Message $Level -LogFile $LogFile } catch { }
    Write-Verbose $Message
}

function Set-Status([hashtable]$Set) {
    $Set['Heartbeat'] = (Get-Date).ToString('s')
    # A detection / WinRM fix must never overwrite the state of a patch run someone else just started
    if ($Mode -in $LockModes -and -not $ownLock) { return }       # someone else has the lock: leave their status alone
    if ($Mode -notin $LockModes -and (Test-ServerLock $Root $Server)) {
        foreach ($k in 'State', 'Step', 'Owner', 'Heartbeat') { $Set.Remove($k) }
        if (-not $Set.Count) { return }
    }
    try { Update-ServerStatus $Root $Server $Set } catch { Write-Log "Could not update status file: $($_.Exception.Message)" 'WARN' }
}

function Get-ShortError($err) {
    $text = $err.Exception.Message
    # WinRM errors can be XML: keep only the text of the (innermost) message
    if ($text -match '<f:WSManFault') {
        $parts = @([regex]::Matches($text, '(?s)<f:Message>(.*?)</f:Message>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim() } | Where-Object { $_ })
        if ($parts) { $text = [System.Net.WebUtility]::HtmlDecode($parts[0]) }
    }
    $m = (($text -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($m.Length -gt 220) { $m = $m.Substring(0, 220) + '...' }
    $m
}

function Test-Port([int]$Port, [int]$TimeoutMs = 2500) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $client.BeginConnect($Server, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($ar)
        $true
    } catch { $false } finally { $client.Close() }
}

# Quick check: DNS name, WinRM port, and a real WinRM handshake with our account.
function Test-WinRMReach {
    try { [void][System.Net.Dns]::GetHostAddresses($Server) }
    catch { return [pscustomobject]@{ Ok = $false; State = 'Unreachable'; Reason = "Name $Server not found in DNS" } }

    if (-not (Test-Port 5985)) {
        if ((Test-Port 445) -or (Test-Port 135)) {
            return [pscustomobject]@{ Ok = $false; State = 'NoWinRM'; Reason = 'WinRM port 5985 is closed (server itself answers) - use Enable WinRM' }
        }
        return [pscustomobject]@{ Ok = $false; State = 'Unreachable'; Reason = 'No answer on ports 5985, 445 or 135 - server off or firewalled' }
    }
    try { Test-WSMan -ComputerName $Server -Authentication Default @auth -ErrorAction Stop | Out-Null }
    catch {
        if (Test-AccessDenied $_) { return [pscustomobject]@{ Ok = $false; State = 'NoAccess'; Reason = "Access denied for ${account}: $(Get-ShortError $_)" } }
        return [pscustomobject]@{ Ok = $false; State = 'NoWinRM'; Reason = "WinRM answers but the connection failed: $(Get-ShortError $_)" }
    }
    [pscustomobject]@{ Ok = $true; State = ''; Reason = 'WinRM OK' }
}

# Starts Enable-PSRemoting on the server without WinRM: first through WMI (DCOM),
# then through a temporary service (SMB, the way PsExec works). Returns the method used.
function Enable-WinRMRemote {
    $cmd = 'Enable-PSRemoting -Force -SkipNetworkProfileCheck; Set-Service -Name WinRM -StartupType Automatic; Start-Service -Name WinRM'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $cmdLine = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $problems = @()

    # 1. WMI over DCOM (port 135 + dynamic RPC ports)
    try {
        $cim = New-CimSession -ComputerName $Server @auth -SessionOption (New-CimSessionOption -Protocol Dcom) -OperationTimeoutSec 30 -ErrorAction Stop
        try {
            $r = Invoke-CimMethod -CimSession $cim -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine } -ErrorAction Stop
        } finally { Remove-CimSession $cim -ErrorAction SilentlyContinue }
        if ($r.ReturnValue -eq 0) {
            Write-Log "Started Enable-PSRemoting through WMI/DCOM (process id $($r.ProcessId))."
            return 'WMI/DCOM'
        }
        $problems += "WMI: Win32_Process.Create returned $($r.ReturnValue)"
    } catch {
        if (Test-AccessDenied $_) { $script:enableDenied = $true }
        $problems += "WMI/DCOM: $(Get-ShortError $_)"
    }
    # sc.exe can only use our own login, so this way is not possible with other credentials
    if ($Credential) { throw "Could not start Enable-PSRemoting on the server as $account. $($problems -join ' | ')" }
    Write-Log "WMI/DCOM did not work ($($problems[-1])). Trying a temporary service over SMB." 'WARN'

    # 2. Temporary service through the Service Control Manager (port 445)
    $svc = 'PatchToolEnableWinRM'
    try {
        & sc.exe "\\$Server" delete $svc 2>&1 | Out-Null       # left-over from an earlier attempt
        $out = & sc.exe "\\$Server" create $svc binPath= "cmd.exe /c $cmdLine" start= demand 2>&1
        if ($LASTEXITCODE -in 5, 1326) { $script:enableDenied = $true }
        if ($LASTEXITCODE -ne 0) { throw "sc create failed: $((@($out) -join ' ').Trim())" }
        # cmd.exe is not a real service, so 'sc start' reports error 1053 after a while - the command still runs.
        & sc.exe "\\$Server" start $svc 2>&1 | Out-Null
        Write-Log 'Started Enable-PSRemoting through a temporary service (SMB).'
        return 'temporary service (SMB)'
    } catch {
        $problems += "Service/SMB: $(Get-ShortError $_)"
    } finally {
        & sc.exe "\\$Server" delete $svc 2>&1 | Out-Null
    }
    throw ('Could not start Enable-PSRemoting on the server. ' + ($problems -join ' | '))
}

function Get-OsInfo($session) {
    Invoke-Command -Session $session -ScriptBlock {
        param($folder)
        $os = Get-CimInstance Win32_OperatingSystem
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $drive = Split-Path -Qualifier $folder
        $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'"
        [pscustomobject]@{
            Caption       = $os.Caption
            Name          = [string]$os.CSName       # its real name, also when we connected with an alias or IP address
            Build         = [string]$os.BuildNumber
            UBR           = [string]$cv.UBR
            LastBoot      = $os.LastBootUpTime
            FreeGB        = if ($disk) { [math]::Round($disk.FreeSpace / 1GB, 1) } else { $null }
            PendingReboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        }
    } -ArgumentList $remoteFolder
}

function Copy-PatchToServer($session, $file, [string]$stepText) {
    # Copy in a background job so we can keep reporting progress (and stay "alive") during big copies
    $job = Start-Job -ScriptBlock {
        param($computer, $src, $dst, $cred)
        $auth = if ($cred) { @{ Credential = $cred } } else { @{} }
        $ErrorActionPreference = 'Stop'
        $s = New-PSSession -ComputerName $computer @auth
        try { Copy-Item -LiteralPath $src -Destination $dst -ToSession $s -Force } finally { Remove-PSSession $s }
    } -ArgumentList $Server, $file.FullName, $remoteFolder, $Credential

    $remoteFile = Join-Path $remoteFolder $file.Name
    $totalMB = [math]::Round($file.Length / 1MB)
    while ($job.State -in 'Running', 'NotStarted') {
        Start-Sleep -Seconds 10
        try {
            $doneMB = Invoke-Command -Session $session -ScriptBlock {
                param($f) if (Test-Path -LiteralPath $f) { [math]::Round((Get-Item -LiteralPath $f).Length / 1MB) } else { 0 }
            } -ArgumentList $remoteFile
        } catch { $doneMB = '?' }
        Set-Status @{ Step = "$stepText - copying $doneMB of $totalMB MB" }
    }
    try { Receive-Job -Job $job -ErrorAction Stop | Out-Null } finally { Remove-Job -Job $job -Force }

    $remoteSize = Invoke-Command -Session $session -ScriptBlock { param($f) (Get-Item -LiteralPath $f).Length } -ArgumentList $remoteFile
    if ($remoteSize -ne $file.Length) { throw "Copy of $($file.Name) is incomplete ($remoteSize of $($file.Length) bytes)." }
}

# Why this server may not be rebooted, or '' when it may. When this can't be checked, the answer is: not.
function Get-NeverRebootReason {
    try {
        if (-not $script:remoteName) { return 'its real computer name could not be read' }
        Get-ProtectionReason $Root (Get-ToolConfig $Root) @($script:remoteName, $Server)
    } catch { "could not check if this is a patching server: $(Get-ShortError $_)" }
}

function Assert-RebootAllowed {
    $why = Get-NeverRebootReason
    if ($why) { throw "this server is never rebooted by the tool ($why). Reboot it yourself when it suits." }
}

function Get-WindowsBusy { [string](Invoke-Command -Session $script:session -ScriptBlock $WindowsBusyScript -ArgumentList 5 -ErrorAction Stop) }

# Records whether Windows is still working on updates. -Watch: keep checking for a while, also when it is quiet
# now, because that work often starts a few minutes after a patch or a reboot. The check itself is done by the window.
function Update-WindowsBusy([switch]$Watch) {
    try {
        $before = Read-BusyInfo $Root $Server
        $busy = if ($script:session) { Get-WindowsBusy } else { '' }
        $now = Get-Date
        if ([bool]$busy -ne [bool]$before.Busy) {
            Write-Log $(if ($busy) { "Windows is still working on updates ($busy.exe). Better not reboot the server now." } else { 'Windows is no longer working on updates.' })
        }
        $until = if ($busy -or $Watch) { $now.AddMinutes(15) } elseif ($before.WatchUntil) { [datetime]$before.WatchUntil } else { $now }
        if (-not $busy -and $until -le $now) { Remove-BusyInfo $Root $Server; return }
        Write-SharedJson (Get-BusyFile $Root $Server) ([ordered]@{ Server = $Server; Busy = [bool]$busy; Program = $busy; Checked = $now.ToString('s'); WatchUntil = $until.ToString('s'); Owner = $me })
    } catch { Write-Log "Could not check if Windows is still working on updates: $(Get-ShortError $_)" 'WARN' }
}

# Before a reboot: give Windows time to finish its own update work. -OnlyWusa: for the reboot at the end of a patch
# run, where TiWorker may be busy (it finishes during the restart) but a wusa.exe means a patch is still being installed.
function Wait-ForWindowsIdle([switch]$OnlyWusa) {
    $start = Get-Date
    while ($busy = Get-WindowsBusy) {
        if ($OnlyWusa -and $busy -ne 'wusa') { return }
        $minutes = [int][math]::Floor(((Get-Date) - $start).TotalMinutes)
        if ($minutes -ge [int]$cfg.WindowsBusyMinutes) {
            throw "Windows is still working on updates ($busy); waited $minutes minutes. Check the server, and try again later or reboot it yourself."
        }
        if (-not $logged) { $logged = $true; Write-Log "Windows is still working on updates ($busy). Waiting up to $($cfg.WindowsBusyMinutes) minutes before the reboot." 'WARN' }
        Set-Status @{ Step = "Waiting to reboot: Windows is still working on updates ($busy, $minutes min)" }
        Start-Sleep -Seconds 30
    }
}

# The only place in this tool that reboots a server. Refuses servers that must never be rebooted.
function Send-RebootCommand {
    Assert-RebootAllowed
    $code = Invoke-Command -Session $script:session {
        $global:LASTEXITCODE = 0
        shutdown.exe /r /t 10 /d p:2:17 /c 'Reboot by RemoteWinPatcher' 2>&1 | Out-Null
        $LASTEXITCODE
    }
    if ($code -notin 0, 1115, 1190) { throw "the reboot command failed with exit code $code." }     # 1115 / 1190: a reboot was already under way
}

# Does this server still need a reboot? Windows says so in the registry. An .exe or .msi that asked for a reboot
# doesn't always leave a trace there, so an earlier run that still needed one counts too, unless it was rebooted since.
function Test-RebootNeeded($info, $old) {
    if ($info.PendingReboot) { return $true }
    if (-not $old -or -not $old.LastRun -or ($old.PendingReboot -ne 'True' -and $stateBefore -ne 'NeedsReboot')) { return $false }
    $info.LastBoot -lt [datetime]$old.LastRun
}

# Reboots because someone asked for it or the server still needed it, and waits until the server is back
function Restart-OnRequest([string]$why = "on request of $me") {
    Assert-RebootAllowed
    Wait-ForWindowsIdle
    Set-Status @{ State = 'Rebooting'; Step = "Rebooting $why" }
    Write-Log "Rebooting $why."
    Send-RebootCommand
    $script:rebootSent = $true
    Remove-PSSession $script:session -ErrorAction SilentlyContinue; $script:session = $null
    $script:session = Wait-ForReboot $script:info.LastBoot
    Write-Log 'Server is back online.' 'OK'
}

# Connects again after the connection dropped during an install (network problem, or the server is restarting)
function Connect-Again([string]$stepText) {
    if ($script:session) { try { Remove-PSSession $script:session -ErrorAction SilentlyContinue } catch { }; $script:session = $null }
    $until = (Get-Date).AddMinutes($cfg.RebootTimeoutMinutes)
    while ($true) {
        Set-Status @{ Step = "$stepText - connection lost, reconnecting" }
        try { $script:session = New-PSSession -ComputerName $Server @auth -ErrorAction Stop; Write-Log "$stepText - connected again."; return } catch { $why = Get-ShortError $_ }
        if ((Get-Date) -gt $until) { throw "could not connect again within $($cfg.RebootTimeoutMinutes) minutes ($why)" }
        Start-Sleep -Seconds 15
    }
}

# Returns ExitCode ($null when the server restarted before the installer reported one) and Rebooted.
function Install-PatchOnServer($patch, $params, [string]$stepText) {
    $fileName = $patch.Name
    $isWindowsUpdate = $patch.Extension -in '.msu', '.cab'
    $remotePatch = Join-Path $remoteFolder $fileName
    $command = Get-PatchCommand $patch $remotePatch $params
    $exe = $command.Exe; $arguments = $command.Arguments
    $timeoutMinutes = if ($params -and $params.PSObject.Properties['TimeoutMinutes']) { [int]$params.TimeoutMinutes } else { [int]$cfg.InstallTimeoutMinutes }
    Write-Log "Running: $exe $arguments   (switches: $($command.Source); timeout $timeoutMinutes min)"

    # The worker handles the timeout; the task's own limit is only a safety net
    $taskLimit = if ($isWindowsUpdate) { 1440 + $timeoutMinutes } else { $timeoutMinutes + [int]$cfg.RebootTimeoutMinutes + 10 }
    Invoke-Command -Session $script:session -ScriptBlock {
        param($folder, $taskName, $wrapper, $exe, $arguments, $timeoutMin)
        $wrapperFile = Join-Path $folder "$taskName.ps1"
        $resultFile  = Join-Path $folder "$taskName.result.json"
        Remove-Item $resultFile -ErrorAction SilentlyContinue
        Set-Content -Path $wrapperFile -Value $wrapper -Encoding UTF8
        @{ Exe = $exe; Arguments = $arguments; ResultFile = $resultFile } |
            ConvertTo-Json | Set-Content -Path (Join-Path $folder 'patchjob.json') -Encoding UTF8
        $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$wrapperFile`""
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $timeoutMin) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        Start-ScheduledTask -TaskName $taskName
    } -ArgumentList $remoteFolder, $taskName, $PatchWrapperScript, $exe, $arguments, $taskLimit

    $start = Get-Date
    $deadline = $start.AddMinutes($timeoutMinutes)
    $result = $null; $rebooted = $false; $lost = 0; $stillRunning = ''
    $cleanup = $true        # false when the installer may still be running: leave its files alone
    try {
        while (-not $result) {
            Start-Sleep -Seconds 15
            try {
                $poll = Invoke-Command -Session $script:session -ScriptBlock $PollInstallScript -ArgumentList $remoteFolder, $taskName -ErrorAction Stop
                $lost = 0
            } catch {
                $lost++
                Write-Log "$stepText - connection lost: $(Get-ShortError $_)" 'WARN'
                try {
                    if ($lost -gt 5) { throw 'the connection keeps failing' }
                    Connect-Again $stepText
                } catch {
                    $cleanup = $false
                    throw "Lost the connection while $fileName was being installed: $($_.Exception.Message). The install may still finish: check the server before trying again."
                }
                continue
            }
            if ($poll.Boot -gt $script:bootTime.AddSeconds(30)) { $rebooted = $true; $script:bootTime = $poll.Boot }
            if ($poll.Result) {
                # Never call a Windows update finished while wusa or dism is still at work, whatever exit code we got
                if ($isWindowsUpdate -and -not $rebooted) {
                    try { $left = @(Invoke-Command -Session $script:session -ScriptBlock $LeftoverScript -ArgumentList $remoteFolder -ErrorAction Stop | Where-Object { $_ -match '^(wusa|dism)\.exe' }) }
                    catch { continue }      # connection lost: the next round connects again
                    if ($left) {
                        if (-not $stillRunning) { Write-Log "$stepText - the installer returned exit code $($poll.Result.ExitCode), but $($left -join ', ') is still running. Waiting for it." 'WARN' }
                        $stillRunning = $left -join ', '
                        if ((Get-Date) -gt $deadline) {
                            $cleanup = $false
                            throw "Install of ${fileName}: the installer returned exit code $($poll.Result.ExitCode), but $stillRunning was still running after $timeoutMinutes minutes. It was left running. Wait until it is finished and check the server before trying again."
                        }
                        Set-Status @{ Step = "$stepText - waiting for $stillRunning ($([int]((Get-Date) - $start).TotalMinutes) min)" }
                        continue
                    }
                }
                $result = $poll.Result; break
            }
            if ($rebooted) { return [pscustomobject]@{ ExitCode = $null; Rebooted = $true } }

            $elapsed = (Get-Date) - $start
            if ($poll.TaskState -notin 'Running', 'Queued' -and $elapsed.TotalSeconds -gt 60) {
                throw "The installer of $fileName stopped without an exit code (task state: $($poll.TaskState)). It may have been ended by someone or by security software."
            }
            if ((Get-Date) -gt $deadline) {
                $message = "Install of $fileName did not finish within $timeoutMinutes minutes."
                if ($isWindowsUpdate) {
                    $cleanup = $false
                    throw "$message It was left running, because stopping a Windows update halfway can damage Windows. Wait until it is finished before trying again."
                }
                $stopped = @(Invoke-Command -Session $script:session -ScriptBlock $StopInstallerScript -ArgumentList $remoteFolder, $taskName)
                $message += if ($stopped) { " Stopped on the server: $($stopped -join ', ')." } else { ' No running installer was found to stop.' }
                if ($patch.Extension -eq '.msi') { $message += ' Windows Installer may still be rolling back.' }
                throw "$message Most likely it was waiting for input: check the silent switches."
            }
            Set-Status @{ Step = "$stepText - installing ($([int]$elapsed.TotalMinutes) min)" }
        }
    }
    finally {
        if ($cleanup -and $script:session) {
            try {
                Invoke-Command -Session $script:session -ScriptBlock {
                    param($folder, $taskName)
                    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
                    Remove-Item (Join-Path $folder "$taskName.*"), (Join-Path $folder 'patchjob.json') -Force -ErrorAction SilentlyContinue
                } -ArgumentList $remoteFolder, $taskName -ErrorAction SilentlyContinue
            } catch { Write-Log "Could not clean up the helper files on the server: $(Get-ShortError $_)" 'WARN' }
        }
    }
    if ($result.Error) { throw "Installer for $fileName could not start: $($result.Error)" }
    [pscustomobject]@{ ExitCode = [int]$result.ExitCode; Rebooted = $rebooted }
}

function Wait-ForReboot($bootBefore) {
    $deadline = (Get-Date).AddMinutes($cfg.RebootTimeoutMinutes)
    Start-Sleep -Seconds 45
    while ($true) {
        if ((Get-Date) -gt $deadline) { throw "Server did not come back within $($cfg.RebootTimeoutMinutes) minutes after the reboot." }
        try {
            $s = New-PSSession -ComputerName $Server @auth -ErrorAction Stop
            $bootNow = Invoke-Command -Session $s { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
            if ($bootNow -gt $bootBefore.AddSeconds(30)) { return $s }     # margin: the reported boot time can shift a little
            Remove-PSSession $s
        } catch { }
        Set-Status @{ Step = 'Rebooting - waiting for the server to come back' }
        Start-Sleep -Seconds 15
    }
}

# ===================================================================================================
$session = $null

# ---- BusyCheck mode: only looks if Windows is still working on updates; never touches the server's status ----
if ($Mode -eq 'BusyCheck') {
    $exitCode = 0
    try {
        if ($credProblem) { throw $credProblem }
        $session = New-PSSession -ComputerName $Server @auth
        Update-WindowsBusy
    } catch { $exitCode = 1 }      # no connection right now: the window tries again later
    finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
    exit $exitCode
}

$ownLock = $LockTaken.IsPresent
$remoteName = ''
try { Register-ToolHost $Root } catch { Write-Log "Could not register this computer as a patching server: $($_.Exception.Message)" 'WARN' }
try {
    if ($Mode -in $LockModes -and -not $ownLock) {
        if (-not (New-ServerLock $Root $Server)) { throw "Server is locked by $(Get-LockOwner $Root $Server)" }
        $ownLock = $true
    }

    # State before this run, to go back to when a requested reboot is refused
    $old = Read-ServerStatus $Root $Server
    $stateBefore = if (-not $old) { 'New' } elseif ($old.State -in $ActiveStates) { [string]$old.StateBefore } else { [string]$old.State }
    if (-not $stateBefore -or $stateBefore -in $ActiveStates) { $stateBefore = 'Ready' }

    $startState = switch ($Mode) { 'Patch' { 'Running' } 'Reboot' { 'Running' } 'EnableWinRM' { 'Enabling' } default { 'Detecting' } }
    Set-Status @{ State = $startState; Step = 'Checking WinRM'; Owner = $me }
    if ($Mode -eq 'Patch') { Write-Log "=== Patch started (reboot: $Reboot) on $env:COMPUTERNAME as $account ===" }
    else { Write-Log "=== $Mode started on $env:COMPUTERNAME as $account ===" }
    if ($credProblem) { throw $credProblem }

    # ---- Can we reach the server over WinRM? ----------------------------------------------------------
    $reach = Test-WinRMReach
    if (-not $reach.Ok) {
        Write-Log $reach.Reason 'WARN'
        $failState = $reach.State
        if ($Mode -in $LockModes) { throw $reach.Reason }
        if ($Mode -eq 'Detect') {
            Set-Status @{ State = $reach.State; Step = $reach.Reason }
            return
        }
        # EnableWinRM
        if ($reach.State -eq 'Unreachable') { throw "$($reach.Reason). WinRM can only be enabled on a server that answers on port 135 (WMI) or 445 (SMB)." }
        if ($reach.State -eq 'NoAccess') { throw "$($reach.Reason). WinRM is already on; use an account that is a local admin on this server." }
        Set-Status @{ Step = 'Enabling WinRM' }
        $how = Enable-WinRMRemote
        Set-Status @{ Step = "Enable-PSRemoting started via $how - waiting for WinRM" }
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 10
            $reach = Test-WinRMReach
        } until ($reach.Ok -or (Get-Date) -gt $deadline)
        if (-not $reach.Ok) {
            $failState = $reach.State
            throw "Enable-PSRemoting was started via $how, but WinRM is still not reachable after 2 minutes: $($reach.Reason). " +
                  'If the server network is set to Public and you are in another subnet, the Windows firewall still blocks it: fix it with a GPO, or set the network to Domain/Private.'
        }
        $failState = 'Failed'
        Write-Log "WinRM is now enabled (via $how)." 'OK'
    } elseif ($Mode -eq 'EnableWinRM') {
        Write-Log 'WinRM already works on this server - nothing to enable.' 'OK'
    }

    Set-Status @{ Step = 'Connecting' }
    try { $session = New-PSSession -ComputerName $Server @auth }
    catch {
        # The WinRM handshake also works for accounts that are not a local admin; those are refused here
        if (-not (Test-AccessDenied $_)) { throw }
        $failState = 'NoAccess'
        throw "Access denied for ${account}: $(Get-ShortError $_)"
    }
    $info = Get-OsInfo $session
    $remoteName = $info.Name
    $neverReboot = Get-NeverRebootReason
    $os = $OsMap[$info.Build]
    $versionBefore = "$($info.Build).$($info.UBR)"
    $rebootNeeded = Test-RebootNeeded $info $old
    $osName = if ($os) { $os.Name } else { $info.Caption }
    $folder = if ($os) { $os.Folder } else { '' }
    Set-Status @{ OS = $osName; Build = $info.Build; Version = $versionBefore; PatchFolder = $folder
                  PendingReboot = [string]$rebootNeeded; FreeGB = [string]$info.FreeGB; NeverReboot = $neverReboot }
    Write-Log "Detected: $($info.Caption), version $versionBefore, $($info.FreeGB) GB free, reboot needed: $rebootNeeded"

    # ---- Reboot mode: someone chose "Reboot..." -----------------------------------------------------
    if ($Mode -eq 'Reboot') {
        $leftovers = @(Invoke-Command -Session $session -ScriptBlock $LeftoverScript -ArgumentList $remoteFolder)
        if ($leftovers) { throw "an install is still running on the server: $($leftovers -join ', ')." }
        Restart-OnRequest
        $after = Get-OsInfo $session
        $versionAfter = "$($after.Build).$($after.UBR)"
        $versionText = if ($versionAfter -ne $versionBefore) { "version $versionBefore -> $versionAfter" } else { "version $versionAfter" }
        # A patch run that only waited for its reboot is done when the Windows version went up
        $finalState = if (-not $os) { 'NotSupported' } elseif ($stateBefore -eq 'NeedsReboot' -and $versionAfter -ne $versionBefore) { 'Done' } else { 'Ready' }
        $result = "Rebooted $(Get-Date -Format 'yyyy-MM-dd HH:mm') ($versionText)."
        $earlier = "$($old.LastResult)" -replace '^Rebooted \d{4}-.*?\)\.( Before that: )?', ''
        if ($earlier) { $result += " Before that: $earlier" }
        Update-WindowsBusy -Watch
        Set-Status @{ State = $finalState; Step = "Rebooted, the server is back ($versionText)"; Version = $versionAfter
                      PendingReboot = [string]$after.PendingReboot; FreeGB = [string]$after.FreeGB; LastResult = $result }
        Write-Log "Finished ($finalState): $versionText" 'OK'
        return
    }

    if (-not $os) {
        Set-Status @{ State = 'NotSupported'; Step = "No patch folder for build $($info.Build) ($($info.Caption))" }
        Write-Log "OS build $($info.Build) is not 2019/2022/2025: nothing to do." 'WARN'
        return
    }
    if ($Mode -ne 'Patch') {
        Update-WindowsBusy
        Set-Status @{ State = 'Ready'; Step = "Detected (patch folder Patches\$folder)$(if ($Credential) { " as $account" })$(if ($neverReboot) { " - never rebooted: $neverReboot" })" }
        return
    }

    # ---- Patch mode ------------------------------------------------------------------------------
    $patches = @(Get-PatchSet $Root $folder)
    if (-not $patches.Count) { throw "No patches in Patches\$folder or Patches\$GenericFolder. Put the patch files for $osName there." }
    Write-Log "Patches for ${osName}: $(($patches | ForEach-Object { Get-PatchLabel $_ }) -join ', ')"

    # Check every patch and its .json before anything is copied or installed
    $problems = @($patches | ForEach-Object { Test-PatchReady $_ } | Where-Object { $_ })
    foreach ($n in @(Get-DuplicatePatches $patches)) { $problems += "$n is in both Patches\$folder and Patches\$GenericFolder; keep one of them" }
    if ($problems) { throw ('Patch folder not ready, nothing was installed: ' + ($problems -join ' | ')) }
    if ($neverReboot) {
        Write-Log "This server is never rebooted by the tool ($neverReboot). Reboot option $Reboot is ignored." 'WARN'
        $Reboot = 'Never'
    }
    $paramsByName = @{}; $mayRestart = @()
    foreach ($p in $patches) {
        $paramsByName[$p.Name] = Read-PatchParams $p
        $c = Get-PatchCommand $p (Join-Path $remoteFolder $p.Name) $paramsByName[$p.Name]
        Write-Log "  $($p.Name): switches '$($c.Switches)' ($($c.Source))"
        if (-not (Test-NoRestartSwitch $c.Switches)) { $mayRestart += $p.Name }
    }
    if ($neverReboot -and $mayRestart) {
        throw "Nothing was installed: this server must never be rebooted automatically ($neverReboot), and these patches have no 'no restart' switch, so they could restart it themselves: $($mayRestart -join ', '). Install them by hand, or add the switch in their .json."
    }
    # A server that still needs a reboot gets it first: many updates fail or wait until that is done
    $rebootBefore = $rebootNeeded -and $Reboot -ne 'Never' -and -not $RebootFirst
    if ($rebootNeeded -and -not $rebootBefore -and -not $RebootFirst) { Write-Log 'Server still needs a reboot from before, but it may not be rebooted now. Patching without it.' 'WARN' }

    $needBytes = if ($cfg.RemovePatchAfterInstall) { ($patches | Measure-Object Length -Maximum).Maximum } else { ($patches | Measure-Object Length -Sum).Sum }
    $needGB = [math]::Round($needBytes * 2 / 1GB + $cfg.MinFreeSpaceGB, 1)
    if ($info.FreeGB -ne $null -and $info.FreeGB -lt $needGB) {
        throw "Not enough free space on the server: $($info.FreeGB) GB free, about $needGB GB needed."
    }

    $leftovers = @(Invoke-Command -Session $session -ScriptBlock $LeftoverScript -ArgumentList $remoteFolder)
    if ($leftovers) { throw "An earlier install is still running on the server: $($leftovers -join ', '). Nothing was installed; try again when it is finished." }

    # "Reboot and retry", or a server that still needs a reboot: only now, when everything that can be checked beforehand is fine.
    # $versionBefore stays the version from before this reboot, so an update that it completes counts too.
    $bootTime = $info.LastBoot; $rebootCount = 0
    if ($RebootFirst -or $rebootBefore) {
        if ($RebootFirst) { Restart-OnRequest } else { Restart-OnRequest 'before patching, because the server still needed a reboot' }
        $back = Get-OsInfo $session
        if ($back.PendingReboot) { Write-Log 'Windows still says it needs a reboot, right after one. Going on with the patches.' 'WARN' }
        $bootTime = $back.LastBoot; $rebootCount = 1
        Set-Status @{ State = 'Running'; Step = 'Rebooted, installing the patches'; PendingReboot = [string]$back.PendingReboot }
    }

    Invoke-Command -Session $session { param($f) New-Item -ItemType Directory -Path $f -Force | Out-Null } -ArgumentList $remoteFolder

    Set-Status @{ PatchResults = @() }
    $results = New-Object System.Collections.Generic.List[string]   # remembered per patch, also in the status file
    $installed = 0; $osInstalled = 0; $installedSinceReboot = 0; $needReboot = $false
    $kbs = @(); $checks = @(); $i = 0
    foreach ($p in $patches) {
        $i++
        $stepText = "Patch $i/$($patches.Count): $($p.Name)"
        $params = $paramsByName[$p.Name]
        $isOsPatch = $p.Extension.ToLower() -in '.msu', '.cab'
        if ($params -and $params.PSObject.Properties['OnlyIf']) {
            $v = Invoke-Command -Session $session -ScriptBlock $VerifyScript -ArgumentList $params.OnlyIf.File, $params.OnlyIf.Program, $params.OnlyIf.MinVersion
            if (-not $v.Ok) {
                Write-Log "$stepText - skipped, not meant for this server (OnlyIf): $($v.Text)."
                $results.Add("$($p.Name): Skipped ($($v.Text))"); Set-Status @{ PatchResults = @($results) }
                continue
            }
        }
        $kb = if ($p.Name -match '(KB\d{6,8})') { $Matches[1].ToUpper() } else { $null }
        if ($kb) {
            if ($isOsPatch) { $kbs += $kb }
            if (Invoke-Command -Session $session { param($id) [bool](Get-HotFix -Id $id -ErrorAction SilentlyContinue) } -ArgumentList $kb) {
                Write-Log "$stepText - $kb is already installed, skipped."
                $results.Add("$($p.Name): AlreadyInstalled"); Set-Status @{ PatchResults = @($results) }
                continue
            }
        }

        Write-Log "$stepText - copying ($([math]::Round($p.Length / 1MB)) MB)"
        Set-Status @{ Step = "$stepText - copying" }
        Copy-PatchToServer $session $p $stepText

        Write-Log "$stepText - installing"
        Set-Status @{ Step = "$stepText - installing" }
        $run = Install-PatchOnServer $p $params $stepText       # also reconnects $session when the connection drops
        $code = $run.ExitCode
        if ($null -eq $code) {
            # The server restarted during the install and the exit code is lost. Only a listed KB proves it worked.
            if (-not ($kb -and (Invoke-Command -Session $session { param($id) [bool](Get-HotFix -Id $id -ErrorAction SilentlyContinue) } -ArgumentList $kb))) {
                $results.Add("$($p.Name): Unknown (server restarted during the install)"); Set-Status @{ PatchResults = @($results) }
                $needReboot = $false
                throw "The server restarted while $($p.Name) was being installed, so its result is unknown. Remaining patches skipped. Check the server before trying again."
            }
            Write-Log "$stepText - the server restarted during the install; $kb is listed, so it is installed." 'WARN'
            $code = 3010
            $status = 'SuccessRebootRequired'
        } else { $status = Get-InstallStatus $code $params }
        $level = if ($status -eq 'Failed') { 'ERROR' } elseif ($status -like 'Success*') { 'OK' } else { 'WARN' }
        Write-Log ("{0} - {1} (exit code {2} / 0x{3:X8})" -f $stepText, $status, $code, $code) $level
        $resultText = "$($p.Name): $status"
        if ($status -like 'Success*' -or $status -eq 'AlreadyInstalled') {
            if ($params -and $params.PSObject.Properties['Verify']) { $checks += @{ Index = $results.Count; Name = $p.Name; Verify = $params.Verify } }
            elseif (-not $isOsPatch) { $resultText += ' (not verified)' }      # only the installer's word for it
        }
        $results.Add($resultText); Set-Status @{ PatchResults = @($results) }

        if ($cfg.RemovePatchAfterInstall) {
            Invoke-Command -Session $session { param($f) Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } -ArgumentList (Join-Path $remoteFolder $p.Name)
        }
        if ($status -eq 'Failed') { throw ("{0} failed with exit code {1} (0x{1:X8}). Remaining patches skipped, no reboot." -f $p.Name, $code) }
        if ($status -like 'Success*') { $installed++; $installedSinceReboot++; if ($isOsPatch) { $osInstalled++ } }
        if ($status -in 'SuccessRebootRequired', 'SuccessRebootInitiated') { $needReboot = $true }

        if ($run.Rebooted) {
            Write-Log "$stepText - the server already restarted during this install." 'WARN'
            $rebootCount++; $needReboot = $false; $installedSinceReboot = 0
        } elseif ($status -eq 'SuccessRebootInitiated') {
            # The installer restarts the server by itself: wait until it is back, then go on with the next patch
            Write-Log "$stepText - the installer is restarting the server; waiting before the next patch." 'WARN'
            Set-Status @{ State = 'Rebooting'; Step = "$stepText - installer is restarting the server" }
            Remove-PSSession $session -ErrorAction SilentlyContinue; $session = $null
            $session = Wait-ForReboot $bootTime
            $bootTime = Invoke-Command -Session $session { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
            $rebootCount++; $needReboot = $false; $installedSinceReboot = 0
            Write-Log 'Server is back online - continuing with the remaining patches.' 'OK'
            Set-Status @{ State = 'Running'; Step = 'Continuing after restart' }
            Invoke-Command -Session $session { param($f) New-Item -ItemType Directory -Path $f -Force | Out-Null } -ArgumentList $remoteFolder
        }
    }

    # ---- One reboot at the end, after ALL patches of this server -----------------------------------
    $doReboot = switch ($Reboot) {
        'Always'     { $installedSinceReboot -gt 0 }
        'IfRequired' { $needReboot }
        'Never'      { $false }
    }
    # Checked again right before the only reboot command in this tool
    if ($doReboot -and ($why = Get-NeverRebootReason)) {
        $neverReboot = $why; $doReboot = $false
        Write-Log "Reboot NOT done: $why." 'WARN'
    }
    if ($doReboot) {
        Set-Status @{ State = 'Rebooting'; Step = 'Rebooting after all patches' }
        Wait-ForWindowsIdle -OnlyWusa
        Set-Status @{ Step = 'Rebooting after all patches' }
        Write-Log "All $($patches.Count) patch(es) done - rebooting server."
        Send-RebootCommand
        $needReboot = $false
        Remove-PSSession $session -ErrorAction SilentlyContinue; $session = $null
        $session = Wait-ForReboot $bootTime
        $rebootCount++
        Write-Log 'Server is back online.' 'OK'
        Set-Status @{ State = 'Running'; Step = 'Verifying after reboot' }
    }

    # ---- Verify ------------------------------------------------------------------------------------
    # Get-HotFix does not list every update, so a Windows update counts as visible when its KB is
    # listed OR the Windows version (build.UBR) went up. Only when neither is true: NotVisible.
    $after = Get-OsInfo $session
    $versionAfter = "$($after.Build).$($after.UBR)"
    $ubrBefore = 0; $ubrAfter = 0
    [void][int]::TryParse([string]$info.UBR, [ref]$ubrBefore); [void][int]::TryParse([string]$after.UBR, [ref]$ubrAfter)
    $versionUp = ($after.Build -eq $info.Build) -and ($ubrAfter -gt $ubrBefore)
    $kbFound = @($kbs | Where-Object { Invoke-Command -Session $session { param($id) [bool](Get-HotFix -Id $id -ErrorAction SilentlyContinue) } -ArgumentList $_ })
    $kbMissing = @($kbs | Where-Object { $_ -notin $kbFound })

    # The optional Verify check of each patch
    $checkFailed = @()
    foreach ($c in $checks) {
        if ($needReboot) { $results[$c.Index] += ' (not checked yet: reboot first)'; continue }
        $v = Invoke-Command -Session $session -ScriptBlock $VerifyScript -ArgumentList $c.Verify.File, $c.Verify.Program, $c.Verify.MinVersion
        Write-Log "$($c.Name) - check $(if ($v.Ok) { 'OK' } else { 'FAILED' }): $($v.Text)" $(if ($v.Ok) { 'OK' } else { 'WARN' })
        $results[$c.Index] += if ($v.Ok) { " (verified: $($v.Text))" } else { " (CHECK FAILED: $($v.Text))" }
        if (-not $v.Ok) { $checkFailed += "$($c.Name): $($v.Text)" }
    }

    $details = "$versionBefore -> $versionAfter; " + (@($results) -join '; ')
    if ($rebootCount) { $details += "; rebooted $rebootCount x" }
    if ($rebootBefore) { $details += ' (the first time before the patches, because it still needed a reboot)' }

    if ($needReboot) {
        $finalState = 'NeedsReboot'; $step = 'Installed - the server still needs a reboot'
        $summary = "INSTALLED, REBOOT NEEDED (reboot option was $Reboot). $details"
        if ($neverReboot) {
            $step = "Installed - reboot it yourself; never rebooted by the tool: $neverReboot"
            $summary = "INSTALLED, REBOOT IT YOURSELF (never rebooted by the tool: $neverReboot). $details"
        }
    } elseif ($checkFailed) {
        $finalState = 'NotVisible'; $step = 'Installed without errors, but the check failed'
        $summary = "CHECK FAILED: $($checkFailed -join '; '). $details"
    } elseif ($osInstalled -gt 0 -and -not $versionUp -and $kbFound.Count -eq 0) {
        $finalState = 'NotVisible'; $step = 'Installed without errors, but not visible on the server'
        $summary = "NOT VISIBLE: installed without errors, but no KB in Get-HotFix and the version did not change ($versionAfter). Check the server, e.g. DISM /Online /Get-Packages. $details"
    } elseif ($installed -eq 0) {
        $finalState = 'Done'; $step = 'Finished - nothing to install'
        $summary = "Nothing installed. $details"
    } else {
        $finalState = 'Done'; $step = 'Finished'
        $summary = "OK $details"
        if ($kbMissing.Count -and $versionUp) { $summary += " (version went up; $($kbMissing -join ',') not listed by Get-HotFix)" }
    }

    Update-WindowsBusy -Watch
    Set-Status @{ State = $finalState; Step = $step; Version = $versionAfter; PendingReboot = [string]($after.PendingReboot -or $needReboot)
                  FreeGB = [string]$after.FreeGB; LastResult = $summary; LastRun = (Get-Date).ToString('s'); PatchResults = @($results) }
    Write-Log "Finished ($finalState): $summary" $(if ($finalState -eq 'Done') { 'OK' } else { 'WARN' })
}
catch {
    $msg = $_.Exception.Message
    Write-Log $msg 'ERROR'
    if ($Mode -eq 'Patch') {
        if ($needReboot) { $msg += ' REBOOT STILL NEEDED for the patches that were installed before this.'; Set-Status @{ PendingReboot = 'True' } }
        if ($i -or $rebootSent) { Update-WindowsBusy -Watch }       # something was started on the server
        $done = if ($results -and $results.Count) { " Results so far: $(@($results) -join '; ')" } else { '' }
        if ($RebootFirst -and -not $rebootSent) {
            # Nothing happened to the server: keep its state and earlier result
            Set-Status @{ State = $(if ($failState -eq 'Failed') { $stateBefore } else { $failState }); Step = "Not rebooted, not retried: $msg" }
        } else {
            Set-Status @{ State = $failState; Step = $msg; LastResult = "FAILED: $msg$done"; LastRun = (Get-Date).ToString('s') }
        }
    } elseif ($Mode -eq 'Reboot') {
        if ($rebootSent) { Set-Status @{ State = 'Failed'; Step = "Reboot was started, but: $msg" } }
        elseif ($failState -ne 'Failed') { Set-Status @{ State = $failState; Step = "Not rebooted: $msg" } }
        else { Set-Status @{ State = $stateBefore; Step = "Not rebooted: $msg" } }
    } elseif ($Mode -eq 'EnableWinRM') {
        if ($enableDenied -and $failState -eq 'NoWinRM') { $failState = 'NoAccess'; $msg = "Access denied for ${account}. $msg" }
        Set-Status @{ State = $failState; Step = "Enable WinRM failed: $msg" }
    } else {
        Set-Status @{ State = $failState; Step = $(if ($failState -eq 'Failed') { "Detection failed: $msg" } else { $msg }) }
    }
    $exitCode = 1
}
finally {
    if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
    if ($ownLock) {
        Remove-ServerLock $Root $Server
        if (Test-ServerLock $Root $Server) { Write-Log "Could not remove Status\$Server.lock. Use Release stuck server before the next run." 'WARN' }
    }
    Write-Log "=== $Mode ended ==="
}
exit $(if ($exitCode) { $exitCode } else { 0 })
