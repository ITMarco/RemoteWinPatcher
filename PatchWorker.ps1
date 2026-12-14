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
    [ValidateSet('Detect', 'Patch', 'EnableWinRM')][string]$Mode = 'Detect',
    [ValidateSet('Always', 'IfRequired', 'Never')][string]$Reboot = 'IfRequired',
    [switch]$LockTaken,     # the window already took the server's lock
    [string]$LogFile        # log file of this run (the window creates it when queueing); new one if empty
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PatchCommon.ps1')

$Root = $Root.TrimEnd('\')
$Server = $Server.Trim().ToUpper()
Initialize-ToolFolders $Root          # Status / Logs / Patches folders, in case the window was never started here
$cfg = Get-ToolConfig $Root
$me = Get-UserTag
$taskName = 'RemotePatchInstall'
$remoteFolder = $cfg.RemoteFolder
if (-not $LogFile) { $LogFile = New-RunLogFile $Root $Server }

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    try { Write-PatchLog $Root $Server $Message $Level -LogFile $LogFile } catch { }
    Write-Verbose $Message
}

function Set-Status([hashtable]$Set) {
    $Set['Heartbeat'] = (Get-Date).ToString('s')
    # A detection / WinRM fix must never overwrite the state of a patch run someone else just started
    if ($Mode -ne 'Patch' -and (Test-ServerLock $Root $Server)) {
        foreach ($k in 'State', 'Step', 'Owner', 'Heartbeat') { $Set.Remove($k) }
        if (-not $Set.Count) { return }
    }
    try { Update-ServerStatus $Root $Server $Set } catch { Write-Log "Could not update status file: $($_.Exception.Message)" 'WARN' }
}

function Get-ShortError($err) {
    $m = (($err.Exception.Message -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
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
    try { Test-WSMan -ComputerName $Server -Authentication Default -ErrorAction Stop | Out-Null }
    catch { return [pscustomobject]@{ Ok = $false; State = 'NoWinRM'; Reason = "WinRM answers but refused us: $(Get-ShortError $_)" } }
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
        $cim = New-CimSession -ComputerName $Server -SessionOption (New-CimSessionOption -Protocol Dcom) -OperationTimeoutSec 30 -ErrorAction Stop
        try {
            $r = Invoke-CimMethod -CimSession $cim -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine } -ErrorAction Stop
        } finally { Remove-CimSession $cim -ErrorAction SilentlyContinue }
        if ($r.ReturnValue -eq 0) {
            Write-Log "Started Enable-PSRemoting through WMI/DCOM (process id $($r.ProcessId))."
            return 'WMI/DCOM'
        }
        $problems += "WMI: Win32_Process.Create returned $($r.ReturnValue)"
    } catch { $problems += "WMI/DCOM: $(Get-ShortError $_)" }
    Write-Log "WMI/DCOM did not work ($($problems[-1])). Trying a temporary service over SMB." 'WARN'

    # 2. Temporary service through the Service Control Manager (port 445)
    $svc = 'PatchToolEnableWinRM'
    try {
        & sc.exe "\\$Server" delete $svc 2>&1 | Out-Null       # left-over from an earlier attempt
        $out = & sc.exe "\\$Server" create $svc binPath= "cmd.exe /c $cmdLine" start= demand 2>&1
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
        param($computer, $src, $dst)
        $ErrorActionPreference = 'Stop'
        $s = New-PSSession -ComputerName $computer
        try { Copy-Item -LiteralPath $src -Destination $dst -ToSession $s -Force } finally { Remove-PSSession $s }
    } -ArgumentList $Server, $file.FullName, $remoteFolder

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

function Install-PatchOnServer($session, $patch, $params, [string]$stepText) {
    $fileName = $patch.Name
    $remotePatch = Join-Path $remoteFolder $fileName
    $command = Get-PatchCommand $patch $remotePatch $params
    $exe = $command.Exe; $arguments = $command.Arguments
    $timeoutMinutes = if ($params -and $params.PSObject.Properties['TimeoutMinutes'] -and [int]$params.TimeoutMinutes -gt 0) { [int]$params.TimeoutMinutes } else { [int]$cfg.InstallTimeoutMinutes }
    Write-Log "Running: $exe $arguments   (switches: $($command.Source); timeout $timeoutMinutes min)"

    Invoke-Command -Session $session -ScriptBlock {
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
    } -ArgumentList $remoteFolder, $taskName, $PatchWrapperScript, $exe, $arguments, $timeoutMinutes

    $start = Get-Date
    $deadline = $start.AddMinutes($timeoutMinutes)
    $resultFile = Join-Path $remoteFolder "$taskName.result.json"
    $result = $null
    try {
        while (-not $result) {
            if ((Get-Date) -gt $deadline) { throw "Install of $fileName did not finish within $timeoutMinutes minutes." }
            Start-Sleep -Seconds 15
            $result = Invoke-Command -Session $session -ScriptBlock {
                param($f) if (Test-Path $f) { Get-Content -Raw $f | ConvertFrom-Json }
            } -ArgumentList $resultFile
            if (-not $result) { Set-Status @{ Step = "$stepText - installing ($([int]((Get-Date) - $start).TotalMinutes) min)" } }
        }
    }
    finally {
        Invoke-Command -Session $session -ScriptBlock {
            param($folder, $taskName)
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $folder "$taskName.*"), (Join-Path $folder 'patchjob.json') -Force -ErrorAction SilentlyContinue
        } -ArgumentList $remoteFolder, $taskName -ErrorAction SilentlyContinue
    }
    if ($result.Error) { throw "Installer for $fileName could not start: $($result.Error)" }
    [int]$result.ExitCode
}

function Wait-ForReboot($bootBefore) {
    $deadline = (Get-Date).AddMinutes($cfg.RebootTimeoutMinutes)
    Start-Sleep -Seconds 45
    while ($true) {
        if ((Get-Date) -gt $deadline) { throw "Server did not come back within $($cfg.RebootTimeoutMinutes) minutes after the reboot." }
        try {
            $s = New-PSSession -ComputerName $Server -ErrorAction Stop
            $bootNow = Invoke-Command -Session $s { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
            if ($bootNow -gt $bootBefore) { return $s }
            Remove-PSSession $s
        } catch { }
        Set-Status @{ Step = 'Rebooting - waiting for the server to come back' }
        Start-Sleep -Seconds 15
    }
}

# ===================================================================================================
$session = $null
$ownLock = $LockTaken.IsPresent
try {
    if ($Mode -eq 'Patch' -and -not $ownLock) {
        if (-not (New-ServerLock $Root $Server)) { throw "Server is locked by $(Get-LockOwner $Root $Server)" }
        $ownLock = $true
    }

    $startState = switch ($Mode) { 'Patch' { 'Running' } 'EnableWinRM' { 'Enabling' } default { 'Detecting' } }
    Set-Status @{ State = $startState; Step = 'Checking WinRM'; Owner = $me }
    if ($Mode -eq 'Patch') { Write-Log "=== Patch started (reboot: $Reboot) on $env:COMPUTERNAME ===" }
    else { Write-Log "=== $Mode started on $env:COMPUTERNAME ===" }

    # ---- Can we reach the server over WinRM? ----------------------------------------------------------
    $reach = Test-WinRMReach
    if (-not $reach.Ok) {
        Write-Log $reach.Reason 'WARN'
        if ($Mode -eq 'Patch') { throw $reach.Reason }
        if ($Mode -eq 'Detect') {
            Set-Status @{ State = $reach.State; Step = $reach.Reason }
            return
        }
        # EnableWinRM
        if ($reach.State -eq 'Unreachable') { throw "$($reach.Reason). WinRM can only be enabled on a server that answers on port 135 (WMI) or 445 (SMB)." }
        Set-Status @{ Step = 'Enabling WinRM' }
        $how = Enable-WinRMRemote
        Set-Status @{ Step = "Enable-PSRemoting started via $how - waiting for WinRM" }
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 10
            $reach = Test-WinRMReach
        } until ($reach.Ok -or (Get-Date) -gt $deadline)
        if (-not $reach.Ok) {
            throw "Enable-PSRemoting was started via $how, but WinRM is still not reachable after 2 minutes: $($reach.Reason). " +
                  'If the server network is set to Public and you are in another subnet, the Windows firewall still blocks it: fix it with a GPO, or set the network to Domain/Private.'
        }
        Write-Log "WinRM is now enabled (via $how)." 'OK'
    } elseif ($Mode -eq 'EnableWinRM') {
        Write-Log 'WinRM already works on this server - nothing to enable.' 'OK'
    }

    Set-Status @{ Step = 'Connecting' }
    $session = New-PSSession -ComputerName $Server
    $info = Get-OsInfo $session
    $os = $OsMap[$info.Build]
    $versionBefore = "$($info.Build).$($info.UBR)"
    $osName = if ($os) { $os.Name } else { $info.Caption }
    $folder = if ($os) { $os.Folder } else { '' }
    Set-Status @{ OS = $osName; Build = $info.Build; Version = $versionBefore; PatchFolder = $folder
                  PendingReboot = [string]$info.PendingReboot; FreeGB = [string]$info.FreeGB }
    Write-Log "Detected: $($info.Caption), version $versionBefore, $($info.FreeGB) GB free, reboot pending: $($info.PendingReboot)"

    if (-not $os) {
        Set-Status @{ State = 'NotSupported'; Step = "No patch folder for build $($info.Build) ($($info.Caption))" }
        Write-Log "OS build $($info.Build) is not 2019/2022/2025: nothing to do." 'WARN'
        return
    }
    if ($Mode -ne 'Patch') {
        Set-Status @{ State = 'Ready'; Step = "Detected (patch folder Patches\$folder)" }
        return
    }

    # ---- Patch mode ------------------------------------------------------------------------------
    $patches = @(Get-PatchSet $Root $folder)
    if (-not $patches.Count) { throw "No patches in Patches\$folder. Put the patch files for $osName there." }
    Write-Log "Patches for ${osName}: $($patches.Name -join ', ')"

    # Check every patch and its .json before anything is copied or installed
    $problems = @($patches | ForEach-Object { Test-PatchReady $_ } | Where-Object { $_ })
    if ($problems) { throw ('Patch folder not ready, nothing was installed: ' + ($problems -join ' | ')) }
    $paramsByName = @{}
    foreach ($p in $patches) {
        $paramsByName[$p.Name] = Read-PatchParams $p
        $c = Get-PatchCommand $p (Join-Path $remoteFolder $p.Name) $paramsByName[$p.Name]
        Write-Log "  $($p.Name): switches '$($c.Switches)' ($($c.Source))"
    }
    Set-Status @{ PatchResults = @() }
    if ($info.PendingReboot) { Write-Log 'Server already had a reboot pending before patching.' 'WARN' }

    $needBytes = if ($cfg.RemovePatchAfterInstall) { ($patches | Measure-Object Length -Maximum).Maximum } else { ($patches | Measure-Object Length -Sum).Sum }
    $needGB = [math]::Round($needBytes * 2 / 1GB + $cfg.MinFreeSpaceGB, 1)
    if ($info.FreeGB -ne $null -and $info.FreeGB -lt $needGB) {
        throw "Not enough free space on the server: $($info.FreeGB) GB free, about $needGB GB needed."
    }

    Invoke-Command -Session $session { param($f) New-Item -ItemType Directory -Path $f -Force | Out-Null } -ArgumentList $remoteFolder

    $results = New-Object System.Collections.Generic.List[string]   # remembered per patch, also in the status file
    $installed = 0; $osInstalled = 0; $installedSinceReboot = 0; $needReboot = $false
    $kbs = @(); $rebootCount = 0; $bootTime = $info.LastBoot; $i = 0
    foreach ($p in $patches) {
        $i++
        $stepText = "Patch $i/$($patches.Count): $($p.Name)"
        $params = $paramsByName[$p.Name]
        $isOsPatch = $p.Extension.ToLower() -in '.msu', '.cab'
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
        $code = Install-PatchOnServer $session $p $params $stepText
        $status = Get-InstallStatus $code $params
        $level = if ($status -eq 'Failed') { 'ERROR' } elseif ($status -like 'Success*') { 'OK' } else { 'WARN' }
        Write-Log ("{0} - {1} (exit code {2} / 0x{3:X8})" -f $stepText, $status, $code, $code) $level
        $results.Add("$($p.Name): $status"); Set-Status @{ PatchResults = @($results) }

        if ($cfg.RemovePatchAfterInstall) {
            Invoke-Command -Session $session { param($f) Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } -ArgumentList (Join-Path $remoteFolder $p.Name)
        }
        if ($status -eq 'Failed') { throw ("{0} failed with exit code {1} (0x{1:X8}). Remaining patches skipped, no reboot." -f $p.Name, $code) }
        if ($status -like 'Success*') { $installed++; $installedSinceReboot++; if ($isOsPatch) { $osInstalled++ } }
        if ($status -in 'SuccessRebootRequired', 'SuccessRebootInitiated') { $needReboot = $true }

        if ($status -eq 'SuccessRebootInitiated') {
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
    if ($doReboot) {
        Set-Status @{ State = 'Rebooting'; Step = 'Rebooting after all patches' }
        Write-Log "All $($patches.Count) patch(es) done - rebooting server."
        Invoke-Command -Session $session { shutdown.exe /r /t 10 /d p:2:17 /c 'Reboot after patch install (RemoteWinPatcher)' }
        Remove-PSSession $session -ErrorAction SilentlyContinue; $session = $null
        $session = Wait-ForReboot $bootTime
        $rebootCount++; $needReboot = $false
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

    $details = "$versionBefore -> $versionAfter; " + (@($results) -join '; ')
    if ($rebootCount) { $details += "; rebooted $rebootCount x" }

    if ($needReboot) {
        $finalState = 'NeedsReboot'; $step = 'Installed - the server still needs a reboot'
        $summary = "INSTALLED, REBOOT NEEDED (reboot option was $Reboot). $details"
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

    Set-Status @{ State = $finalState; Step = $step; Version = $versionAfter; PendingReboot = [string]$after.PendingReboot
                  FreeGB = [string]$after.FreeGB; LastResult = $summary; LastRun = (Get-Date).ToString('s'); PatchResults = @($results) }
    Write-Log "Finished ($finalState): $summary" $(if ($finalState -eq 'Done') { 'OK' } else { 'WARN' })
}
catch {
    $msg = $_.Exception.Message
    Write-Log $msg 'ERROR'
    if ($Mode -eq 'Patch') {
        $done = if ($results -and $results.Count) { " Results so far: $(@($results) -join '; ')" } else { '' }
        Set-Status @{ State = 'Failed'; Step = $msg; LastResult = "FAILED: $msg$done"; LastRun = (Get-Date).ToString('s') }
    } elseif ($Mode -eq 'EnableWinRM') {
        Set-Status @{ State = 'NoWinRM'; Step = "Enable WinRM failed: $msg" }
    } else {
        Set-Status @{ State = 'Failed'; Step = "Detection failed: $msg" }
    }
    $exitCode = 1
}
finally {
    if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
    if ($ownLock) { Remove-ServerLock $Root $Server }
    Write-Log "=== $Mode ended ==="
}
exit $(if ($exitCode) { $exitCode } else { 0 })
