<#
.SYNOPSIS
    Installs a patch (.msu / .cab / .msi / .exe) on one or more remote Windows servers
    and reboots each server when the install is done. Several servers can be patched at the same time.

.DESCRIPTION
    For each server:
      1. Opens a PowerShell Remoting (WinRM) session.
      2. Copies the patch to a local folder on the server (or uses one already there with -SkipCopy).
      3. Runs the installer as SYSTEM through a temporary scheduled task.
         (wusa.exe refuses to run directly inside a WinRM session, so the scheduled task avoids that problem
          and the "double hop" credential problem.)
      4. Waits for the install to finish and reads the exit code.
      5. Reboots the server when the install succeeded, and waits until it is back online.
      6. Checks that the KB is installed (when the file name contains a KB number).
      7. Cleans up the temporary task and writes a CSV report.

    Each server runs in its own background job. -ThrottleLimit sets how many servers are worked on at the
    same time (default 5). Use -ThrottleLimit 1 to do them one after the other.

.PARAMETER ComputerName
    One or more server names. Example: -ComputerName (Get-Content .\servers.txt)

.PARAMETER PatchPath
    Path to the patch on THIS machine (or a UNC path). The extension may be left off.
    With -SkipCopy: the file name of the patch that is already in -RemoteFolder on each server.

.PARAMETER RemoteFolder
    Folder on the server where the patch is placed. Default: C:\Temp\Patches

.PARAMETER SkipCopy
    The patch is already on the servers in -RemoteFolder; do not copy it.

.PARAMETER InstallArguments
    Silent-install arguments. Required for .exe patches. Optional for the other types (sensible defaults are used).

.PARAMETER Reboot
    Always     : reboot after every successful install (default)
    IfRequired : reboot only when the installer reports a reboot is needed (exit code 3010)
    Never      : do not reboot

.PARAMETER ThrottleLimit
    How many servers are patched at the same time. Default 5. 1 = one after the other.

.PARAMETER StopOnError
    After the first failed server, start no new servers. Servers already running are finished.

.EXAMPLE
    # Short form: PC name(s) first, patch second
    .\Invoke-RemotePatch.ps1 SRV01 D:\Patches\windows10.0-kb5048661-x64.msu

.EXAMPLE
    # All servers in a text file (one name per line), 10 at a time
    .\Invoke-RemotePatch.ps1 -PC (Get-Content .\servers.txt) -Patch D:\Patches\kb5048661.msu -ThrottleLimit 10

.EXAMPLE
    # Patch already copied to C:\Temp\Patches on every server, test first with -WhatIf
    .\Invoke-RemotePatch.ps1 -ComputerName (Get-Content .\servers.txt) -PatchPath kb5048661.msu -SkipCopy -WhatIf

.EXAMPLE
    .\Invoke-RemotePatch.ps1 -ComputerName SRV03 -PatchPath \\fs01\patches\agent.exe -InstallArguments '/quiet /norestart' -Credential (Get-Credential)
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0)][Alias('PC', 'Server', 'ComputerNames')][string[]]$ComputerName,
    [Parameter(Mandatory, Position = 1)][Alias('Patch', 'PatchName')][string]$PatchPath,
    [string]$RemoteFolder = 'C:\Temp\Patches',
    [switch]$SkipCopy,
    [string]$InstallArguments,
    [pscredential]$Credential,
    [ValidateSet('Always', 'IfRequired', 'Never')][string]$Reboot = 'Always',
    [ValidateRange(1, 100)][int]$ThrottleLimit = 5,
    [int]$InstallTimeoutMinutes = 60,
    [int]$RebootTimeoutMinutes = 20,
    [switch]$StopOnError,
    [string]$ReportPath = (Join-Path $PWD "PatchReport_$(Get-Date -Format yyyyMMdd_HHmmss).csv")
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param([string]$Computer, [string]$Message, [string]$Level = 'INFO')
    $color = switch ($Level) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } 'OK' { 'Green' } default { 'Gray' } }
    Write-Host ("{0} [{1,-5}] {2,-15} {3}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Computer, $Message) -ForegroundColor $color
}

# ---- Work out the install command from the file type ----------------------------------------------
# Patch given without an extension? Look for <name>.msu/.cab/.msi/.exe next to it.
if (-not $SkipCopy -and -not [IO.Path]::GetExtension($PatchPath) -and -not (Test-Path -LiteralPath $PatchPath)) {
    $found = @('.msu', '.cab', '.msi', '.exe') | ForEach-Object { "$PatchPath$_" } | Where-Object { Test-Path -LiteralPath $_ }
    if (@($found).Count -eq 1) { $PatchPath = @($found)[0] }
    elseif (@($found).Count -gt 1) { throw "More than one patch matches '$PatchPath': $($found -join ', '). Give the full file name." }
}
if (-not $SkipCopy) {
    if (-not (Test-Path -LiteralPath $PatchPath)) { throw "Patch not found: $PatchPath" }
    $PatchPath = (Resolve-Path -LiteralPath $PatchPath).ProviderPath   # full path: the background jobs start in another folder
}

$patchFile = Split-Path $PatchPath -Leaf
$remotePatch = Join-Path $RemoteFolder $patchFile
$kb = if ($patchFile -match '(KB\d{6,8})') { $Matches[1].ToUpper() } else { $null }

switch ([IO.Path]::GetExtension($patchFile).ToLower()) {
    '.msu' { $exe = 'wusa.exe';    $arguments = "`"$remotePatch`" /quiet /norestart" }
    '.cab' { $exe = 'dism.exe';    $arguments = "/Online /Add-Package /PackagePath:`"$remotePatch`" /Quiet /NoRestart" }
    '.msi' { $exe = 'msiexec.exe'; $arguments = "/i `"$remotePatch`" /qn /norestart /l*v `"$remotePatch.log`"" }
    '.exe' {
        if (-not $InstallArguments) { throw 'For an .exe patch, give its silent-install switches with -InstallArguments (for example "/quiet /norestart").' }
        $exe = $remotePatch; $arguments = ''
    }
    default { throw "Unsupported patch type: $patchFile (use .msu, .cab, .msi or .exe)" }
}
if ($InstallArguments) {
    if ([IO.Path]::GetExtension($patchFile) -eq '.msi') { $arguments = "/i `"$remotePatch`" $InstallArguments" }
    elseif ([IO.Path]::GetExtension($patchFile) -eq '.exe') { $arguments = $InstallArguments }
    else { $arguments = "$arguments $InstallArguments" }
}

# Wrapper that runs on the server as SYSTEM. It reads its job from a JSON file next to it
# and writes the exit code to a result file that we poll.
$wrapperScript = @'
$job = Get-Content -Raw -Path (Join-Path $PSScriptRoot 'patchjob.json') | ConvertFrom-Json
$result = @{ ExitCode = -1; Error = $null }
try {
    if ($job.Arguments) {
        $p = Start-Process -FilePath $job.Exe -ArgumentList $job.Arguments -Wait -PassThru -WindowStyle Hidden
    } else {
        $p = Start-Process -FilePath $job.Exe -Wait -PassThru -WindowStyle Hidden
    }
    $result.ExitCode = $p.ExitCode
} catch {
    $result.Error = $_.Exception.Message
}
$result.Finished = (Get-Date).ToString('s')
$result | ConvertTo-Json | Set-Content -Path $job.ResultFile -Encoding UTF8
'@

# Settings handed to every server job
$cfg = @{
    PatchPath = $PatchPath; PatchFile = $patchFile; RemoteFolder = $RemoteFolder; RemotePatch = $remotePatch
    SkipCopy = [bool]$SkipCopy; Exe = $exe; Arguments = $arguments; Kb = $kb; Reboot = $Reboot
    InstallTimeoutMinutes = $InstallTimeoutMinutes; RebootTimeoutMinutes = $RebootTimeoutMinutes
    Wrapper = $wrapperScript; TaskName = 'RemotePatchInstall'
}

# ---- The work for ONE server. Runs in its own background job. --------------------------------------
$serverScript = {
    param([string]$computer, [hashtable]$cfg, [pscredential]$Credential)

    $ErrorActionPreference = 'Stop'

    function Write-Log {
        param([string]$Computer, [string]$Message, [string]$Level = 'INFO')
        $color = switch ($Level) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } 'OK' { 'Green' } default { 'Gray' } }
        Write-Host ("{0} [{1,-5}] {2,-15} {3}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Computer, $Message) -ForegroundColor $color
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

    $sessionParams = @{}
    if ($Credential) { $sessionParams.Credential = $Credential }
    $taskName = $cfg.TaskName
    $row = [ordered]@{
        Computer = $computer; Status = 'NotStarted'; ExitCode = $null; Rebooted = $false
        KBVerified = $null; PendingRebootBefore = $null; Message = ''; Started = (Get-Date).ToString('s'); Finished = $null
    }
    $session = $null

    try {
        # 1. Connect
        Write-Log $computer 'Connecting (WinRM)...'
        $session = New-PSSession -ComputerName $computer @sessionParams

        # 2. Prepare folder, check for a pending reboot
        $pending = Invoke-Command -Session $session -ScriptBlock {
            param($folder)
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        } -ArgumentList $cfg.RemoteFolder
        $row.PendingRebootBefore = $pending
        if ($pending) { Write-Log $computer 'Server already had a reboot pending before the install.' 'WARN' }

        # 3. Copy the patch
        if ($cfg.SkipCopy) {
            if (-not (Invoke-Command -Session $session { param($p) Test-Path -LiteralPath $p } -ArgumentList $cfg.RemotePatch)) {
                throw "Patch not found on server: $($cfg.RemotePatch)"
            }
            Write-Log $computer "Using patch already on server: $($cfg.RemotePatch)"
        } else {
            Write-Log $computer "Copying patch to $($cfg.RemotePatch) ..."
            Copy-Item -LiteralPath $cfg.PatchPath -Destination $cfg.RemoteFolder -ToSession $session -Force
            Write-Log $computer 'Copy done.'
        }

        # 4. Start the install as SYSTEM through a scheduled task
        Write-Log $computer 'Starting install...'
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
        } -ArgumentList $cfg.RemoteFolder, $taskName, $cfg.Wrapper, $cfg.Exe, $cfg.Arguments, $cfg.InstallTimeoutMinutes

        # 5. Wait for the result
        $deadline = (Get-Date).AddMinutes($cfg.InstallTimeoutMinutes)
        $resultFile = Join-Path $cfg.RemoteFolder "$taskName.result.json"
        $result = $null
        $checks = 0
        while (-not $result) {
            if ((Get-Date) -gt $deadline) { throw "Install did not finish within $($cfg.InstallTimeoutMinutes) minutes." }
            Start-Sleep -Seconds 15
            $result = Invoke-Command -Session $session -ScriptBlock {
                param($f) if (Test-Path $f) { Get-Content -Raw $f | ConvertFrom-Json }
            } -ArgumentList $resultFile
            $checks++
            if (-not $result -and $checks % 4 -eq 0) { Write-Log $computer "Still installing... ($([int]($checks / 4)) min)" }
        }

        if ($result.Error) { throw "Installer could not start: $($result.Error)" }
        $row.ExitCode = [int]$result.ExitCode
        $row.Status = Get-InstallStatus $row.ExitCode
        $level = if ($row.Status -eq 'Failed') { 'ERROR' } elseif ($row.Status -like 'Success*') { 'OK' } else { 'WARN' }
        Write-Log $computer ("Install finished: {0} (exit code {1} / 0x{2:X8})" -f $row.Status, $row.ExitCode, $row.ExitCode) $level

        # Remove the temporary task and wrapper files (the patch file itself is left in place)
        Invoke-Command -Session $session -ScriptBlock {
            param($folder, $taskName)
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $folder "$taskName.*"), (Join-Path $folder 'patchjob.json') -Force -ErrorAction SilentlyContinue
        } -ArgumentList $cfg.RemoteFolder, $taskName

        if ($row.Status -eq 'Failed') { throw "Install failed with exit code $($row.ExitCode)." }

        # 6. Reboot
        $doReboot = switch ($cfg.Reboot) {
            'Always'     { $row.Status -in 'Success', 'SuccessRebootRequired' }
            'IfRequired' { $row.Status -eq 'SuccessRebootRequired' }
            'Never'      { $false }
        }
        if ($row.Status -eq 'SuccessRebootInitiated') { $doReboot = $true }  # installer already started a reboot

        if ($doReboot) {
            $bootBefore = Invoke-Command -Session $session { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
            if ($row.Status -ne 'SuccessRebootInitiated') {
                Write-Log $computer 'Rebooting...'
                Invoke-Command -Session $session { shutdown.exe /r /t 10 /d p:2:17 /c 'Reboot after patch install' }
            }
            Remove-PSSession $session -ErrorAction SilentlyContinue; $session = $null

            $deadline = (Get-Date).AddMinutes($cfg.RebootTimeoutMinutes)
            Start-Sleep -Seconds 60
            while (-not $session) {
                if ((Get-Date) -gt $deadline) { throw "Server did not come back within $($cfg.RebootTimeoutMinutes) minutes after reboot." }
                try {
                    $s = New-PSSession -ComputerName $computer @sessionParams -ErrorAction Stop
                    $bootNow = Invoke-Command -Session $s { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime }
                    if ($bootNow -gt $bootBefore) { $session = $s } else { Remove-PSSession $s; Start-Sleep -Seconds 15 }
                } catch {
                    Write-Log $computer 'Waiting for server to come back...'
                    Start-Sleep -Seconds 20
                }
            }
            $row.Rebooted = $true
            Write-Log $computer 'Server is back online.' 'OK'
        }

        # 7. Verify the KB
        if ($cfg.Kb) {
            $row.KBVerified = [bool](Invoke-Command -Session $session { param($id) Get-HotFix -Id $id -ErrorAction SilentlyContinue } -ArgumentList $cfg.Kb)
            $level = if ($row.KBVerified) { 'OK' } else { 'WARN' }
            Write-Log $computer "$($cfg.Kb) installed: $($row.KBVerified)" $level
        }
        Write-Log $computer 'Done.' 'OK'
    }
    catch {
        if ($row.Status -in 'NotStarted', 'Success', 'SuccessRebootRequired', 'SuccessRebootInitiated') { $row.Status = 'Error' }
        $row.Message = $_.Exception.Message
        Write-Log $computer $row.Message 'ERROR'
    }
    finally {
        if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
        $row.Finished = (Get-Date).ToString('s')
    }
    [pscustomobject]$row
}

# ---- Run the servers, at most $ThrottleLimit at the same time ---------------------------------------
$servers = @($ComputerName | ForEach-Object { $_ -split '[,;\s]+' } | Where-Object { $_ } | Select-Object -Unique)
$queue   = New-Object System.Collections.Queue (, $servers)
$results = [ordered]@{}
$running = @{}            # job id -> computer name
$stopLaunching = $false
$reportFields = 'Computer', 'Status', 'ExitCode', 'Rebooted', 'KBVerified', 'PendingRebootBefore', 'Message', 'Started', 'Finished'

Write-Host ''
Write-Host "Patch      : $patchFile $(if ($kb) { "($kb)" })"
Write-Host "Command    : $exe $arguments"
Write-Host "Servers    : $($servers.Count)   At the same time: $ThrottleLimit   Reboot: $Reboot"
Write-Host ''

try {
    while ($queue.Count -or $running.Count) {
        # Start new jobs up to the throttle limit
        while (-not $stopLaunching -and $queue.Count -and $running.Count -lt $ThrottleLimit) {
            $computer = $queue.Dequeue()
            if (-not $PSCmdlet.ShouldProcess($computer, "Install $patchFile and reboot ($Reboot)")) {
                $results[$computer] = [pscustomobject]@{ Computer = $computer; Status = 'Skipped (WhatIf)' }
                continue
            }
            $job = Start-Job -Name "Patch_$computer" -ScriptBlock $serverScript -ArgumentList $computer, $cfg, $Credential
            $running[$job.Id] = $computer
            Write-Log $computer "Started ($($running.Count) running, $($queue.Count) waiting)"
        }

        if (-not $running.Count) { break }
        Start-Sleep -Seconds 5

        # Show progress and collect finished jobs
        foreach ($id in @($running.Keys)) {
            $job = Get-Job -Id $id
            $finished = $job.State -notin 'Running', 'NotStarted'
            $output = Receive-Job -Job $job -ErrorAction Continue     # shows the job's log lines
            foreach ($o in $output) {
                if ($o.PSObject.Properties['Status']) { $results[$running[$id]] = $o | Select-Object $reportFields }
            }
            if ($finished) {
                $computer = $running[$id]
                if (-not $results.Contains($computer)) {
                    $reason = $job.ChildJobs[0].JobStateInfo.Reason
                    $results[$computer] = [pscustomobject]@{ Computer = $computer; Status = 'Error'; Message = "Job $($job.State): $reason" }
                    Write-Log $computer "Job $($job.State): $reason" 'ERROR'
                }
                Remove-Job -Job $job -Force -WhatIf:$false
                $running.Remove($id)

                if ($StopOnError -and -not $stopLaunching -and $results[$computer].Status -in 'Error', 'Failed') {
                    $stopLaunching = $true
                    Write-Log $computer "Failed and -StopOnError is set: no new servers are started; $($running.Count) running server(s) will finish." 'ERROR'
                }
            }
        }
    }
}
finally {
    # Ctrl+C: stop the local jobs. An install already started on a server keeps running there as a scheduled task.
    foreach ($id in @($running.Keys)) {
        Write-Log $running[$id] 'Interrupted: local job stopped. Check this server by hand.' 'WARN'
        $results[$running[$id]] = [pscustomobject]@{ Computer = $running[$id]; Status = 'Interrupted' }
        Stop-Job -Id $id -ErrorAction SilentlyContinue -WhatIf:$false
        Remove-Job -Id $id -Force -ErrorAction SilentlyContinue -WhatIf:$false
    }
    while ($queue.Count) {
        $c = $queue.Dequeue()
        $results[$c] = [pscustomobject]@{ Computer = $c; Status = 'NotStarted'; Message = 'Not started (stopped earlier)' }
    }

    $report = @($results.Values | Select-Object $reportFields)
    $report | Export-Csv -Path $ReportPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false
    Write-Host ''
    $report | Format-Table Computer, Status, ExitCode, Rebooted, KBVerified, Message -AutoSize | Out-Host
    Write-Host "Report saved to $ReportPath"
}
