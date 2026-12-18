<#
.SYNOPSIS
    RemoteWinPatcher - window to patch Windows Server 2019 / 2022 / 2025 with the right patch per OS.

.DESCRIPTION
    Put this folder on a file share that all admins can reach, and start it with Start-PatchTool.cmd.
    Everyone who opens the tool sees the same server list and live status (read from <Root>\Status).
    Patch runs are background processes on the PC of the person who started them; they keep running
    if the window is closed. A lock file per server makes sure only one person patches a server at a time.

.PARAMETER Root
    Data folder with Status, Logs, Patches and config.json. Default: the folder this script is in.
#>
[CmdletBinding()]
param([string]$Root)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# Folder this script is in. $PSScriptRoot can be empty depending on how the script is started
# (PowerShell ISE, pasted into a console, ...), so fall back to other ways of finding it.
$toolDir = $PSScriptRoot
if (-not $toolDir -and $MyInvocation.MyCommand.Path) { $toolDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $toolDir -and $psISE -and $psISE.CurrentFile.FullPath) { $toolDir = Split-Path -Parent $psISE.CurrentFile.FullPath }
if (-not $toolDir) { $toolDir = (Get-Location).ProviderPath }
if (-not $Root) { $Root = $toolDir }

try {
    if (-not (Test-Path -LiteralPath (Join-Path $toolDir 'PatchCommon.ps1'))) {
        throw "PatchCommon.ps1 not found in '$toolDir'. Keep all files of the tool together in one folder and start it with Start-PatchTool.cmd."
    }
    . (Join-Path $toolDir 'PatchCommon.ps1')
    $Root = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')
    Initialize-ToolFolders $Root
    $cfg = Get-ToolConfig $Root
    try { Register-ToolHost $Root } catch { }        # this computer is never rebooted by anyone's tool
} catch {
    [System.Windows.MessageBox]::Show("Could not start the RemoteWinPatcher:`n`n$($_.Exception.Message)", 'RemoteWinPatcher', 'OK', 'Error') | Out-Null
    exit 1
}

$me = Get-UserTag
$workerScript = Join-Path $toolDir 'PatchWorker.ps1'

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RemoteWinPatcher" Height="780" Width="1320" MinHeight="500" MinWidth="950"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13" Background="#F4F5F7">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="Margin" Value="0,0,6,6"/>
      <Setter Property="MinWidth" Value="80"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="12">
    <Grid DockPanel.Dock="Top" Margin="0,0,0,10">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel>
        <TextBlock Text="RemoteWinPatcher" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock x:Name="lblRoot" Foreground="#666666"/>
      </StackPanel>
      <TextBlock x:Name="lblUser" Grid.Column="1" VerticalAlignment="Center" Foreground="#666666"/>
    </Grid>

    <Grid DockPanel.Dock="Top" Margin="0,0,0,4">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <TextBlock Text="Add servers:" VerticalAlignment="Center" Margin="0,0,8,6"/>
      <TextBox x:Name="txtAdd" Grid.Column="1" Padding="4" Margin="0,0,6,6" VerticalContentAlignment="Center"
               ToolTip="One or more server names, separated by comma, semicolon, space or new line. Press Enter to add. The OS is detected right away."/>
      <Button x:Name="btnAdd" Grid.Column="2" Content="Add"/>
      <Button x:Name="btnImport" Grid.Column="3" Content="Import list..." Margin="0,0,0,6"/>
    </Grid>

    <WrapPanel DockPanel.Dock="Top" Margin="0,0,0,4">
      <Button x:Name="btnPatch" Content="Patch selected" FontWeight="SemiBold"/>
      <TextBlock Text="Reboot:" VerticalAlignment="Center" Margin="6,0,4,6"/>
      <ComboBox x:Name="cmbReboot" Width="105" Margin="0,0,10,6" VerticalContentAlignment="Center">
        <ComboBoxItem Content="Always"/>
        <ComboBoxItem Content="IfRequired"/>
        <ComboBoxItem Content="Never"/>
      </ComboBox>
      <TextBlock Text="Max at once:" VerticalAlignment="Center" Margin="0,0,4,6"/>
      <TextBox x:Name="txtMax" Width="40" Margin="0,0,16,6" VerticalContentAlignment="Center" HorizontalContentAlignment="Center"/>
      <Button x:Name="btnDetect" Content="Detect OS"/>
      <Button x:Name="btnWinRM" Content="Enable WinRM"/>
      <Button x:Name="btnCancel" Content="Cancel queued"/>
      <Button x:Name="btnUnlock" Content="Release stuck server"/>
      <Button x:Name="btnRemove" Content="Remove"/>
      <Button x:Name="btnOpenPatches" Content="Open patch folder"/>
      <Button x:Name="btnExampleParams" Content="Create example params" ToolTip="Puts a new exampleparams.json in every patch folder where it is missing"/>
      <Button x:Name="btnProblems" Content="Access problems..." ToolTip="List of servers that could not be reached or refused the account, to copy and use with another account"/>
      <Button x:Name="btnHelp" Content="Help"/>
    </WrapPanel>

    <StatusBar DockPanel.Dock="Bottom" Background="Transparent" Margin="0,6,0,0">
      <TextBlock x:Name="txtStatusBar"/>
    </StatusBar>

    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="2*"/>
        <RowDefinition Height="8"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>
      <DataGrid x:Name="grid" AutoGenerateColumns="False" IsReadOnly="True" SelectionMode="Extended"
                CanUserAddRows="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal"
                HorizontalGridLinesBrush="#E5E5E5" Background="White" BorderBrush="#D0D0D0" RowHeight="26">
        <DataGrid.ContextMenu>
          <ContextMenu>
            <MenuItem x:Name="mnuPatchNow" Header="Patch now (don't wait for a free slot)..."/>
            <Separator/>
            <MenuItem x:Name="mnuCred" Header="Use other credentials..."/>
            <MenuItem x:Name="mnuForget" Header="Use my own account again"/>
            <Separator/>
            <MenuItem x:Name="mnuCopy" Header="Copy server names"/>
            <Separator/>
            <MenuItem x:Name="mnuReboot" Header="Reboot..."/>
            <MenuItem x:Name="mnuRetry" Header="Reboot and retry..."/>
          </ContextMenu>
        </DataGrid.ContextMenu>
        <DataGrid.RowStyle>
          <Style TargetType="DataGridRow">
            <Style.Triggers>
              <DataTrigger Binding="{Binding State}" Value="Running"><Setter Property="Background" Value="#FFF4CE"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Rebooting"><Setter Property="Background" Value="#FFE7B8"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Detecting"><Setter Property="Background" Value="#FFF9E6"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Enabling"><Setter Property="Background" Value="#FFF9E6"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="NoAccess"><Setter Property="Background" Value="#F8C9DC"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="NoWinRM"><Setter Property="Background" Value="#FDDDBF"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Unreachable"><Setter Property="Background" Value="#E8D9F2"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Queued"><Setter Property="Background" Value="#E6F0FF"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Done"><Setter Property="Background" Value="#E3F4E5"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="NotVisible"><Setter Property="Background" Value="#F7E98E"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="NeedsReboot"><Setter Property="Background" Value="#CFE8F7"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Failed"><Setter Property="Background" Value="#FBE0DE"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Stale"><Setter Property="Background" Value="#F6C9C4"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="NotSupported"><Setter Property="Background" Value="#EEEEEE"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Cancelled"><Setter Property="Background" Value="#EEEEEE"/></DataTrigger>
              <DataTrigger Binding="{Binding State}" Value="Released"><Setter Property="Background" Value="#EEEEEE"/></DataTrigger>
            </Style.Triggers>
          </Style>
        </DataGrid.RowStyle>
        <DataGrid.Columns>
          <DataGridTextColumn Header="Server" Binding="{Binding Server}" Width="130" FontWeight="SemiBold"/>
          <DataGridTextColumn Header="OS" Binding="{Binding OS}" Width="155"/>
          <DataGridTextColumn Header="Account" Binding="{Binding Account}" Width="125"/>
          <DataGridTextColumn Header="Version" Binding="{Binding Version}" Width="95"/>
          <DataGridTextColumn Header="State" Binding="{Binding State}" Width="90"/>
          <DataGridTextColumn Header="Reboot needed" Binding="{Binding RebootNeeded}" Width="100"/>
          <DataGridTextColumn Header="Current step" Binding="{Binding Step}" Width="2*">
            <DataGridTextColumn.ElementStyle>
              <Style TargetType="TextBlock"><Setter Property="ToolTip" Value="{Binding Step}"/></Style>
            </DataGridTextColumn.ElementStyle>
          </DataGridTextColumn>
          <DataGridTextColumn Header="Last result" Binding="{Binding LastResult}" Width="2*">
            <DataGridTextColumn.ElementStyle>
              <Style TargetType="TextBlock"><Setter Property="ToolTip" Value="{Binding LastResult}"/></Style>
            </DataGridTextColumn.ElementStyle>
          </DataGridTextColumn>
          <DataGridTextColumn Header="By" Binding="{Binding Owner}" Width="90"/>
          <DataGridTextColumn Header="Updated" Binding="{Binding Updated}" Width="95"/>
        </DataGrid.Columns>
      </DataGrid>
      <GridSplitter Grid.Row="1" Height="8" HorizontalAlignment="Stretch" Background="Transparent"/>
      <Grid Grid.Row="2">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="3*"/>
          <ColumnDefinition Width="10"/>
          <ColumnDefinition Width="2*"/>
        </Grid.ColumnDefinitions>
        <DockPanel>
          <DockPanel DockPanel.Dock="Top" Margin="0,0,0,4">
            <ComboBox x:Name="cmbLogs" DockPanel.Dock="Right" Width="290" IsEnabled="False"
                      ToolTip="Log files of this server: one per run, newest first"/>
            <TextBlock x:Name="lblLog" Text="Log (select one server)" FontWeight="SemiBold" VerticalAlignment="Center"/>
          </DockPanel>
          <TextBox x:Name="txtLog" IsReadOnly="True" FontFamily="Consolas" FontSize="12" Background="White"
                   VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" TextWrapping="NoWrap"/>
        </DockPanel>
        <DockPanel Grid.Column="2">
          <TextBlock DockPanel.Dock="Top" Text="Patch library (installed in name order)" FontWeight="SemiBold" Margin="0,0,0,4"/>
          <TextBox x:Name="txtLibrary" IsReadOnly="True" FontFamily="Consolas" FontSize="12" Background="White"
                   VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" TextWrapping="NoWrap"/>
        </DockPanel>
      </Grid>
    </Grid>
  </DockPanel>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'lblRoot', 'lblUser', 'txtAdd', 'btnAdd', 'btnImport', 'btnPatch', 'cmbReboot', 'txtMax', 'btnDetect', 'btnWinRM',
               'btnCancel', 'btnUnlock', 'btnRemove', 'btnOpenPatches', 'btnExampleParams', 'btnProblems', 'btnHelp', 'cmbLogs',
               'txtStatusBar', 'grid', 'lblLog', 'txtLog', 'txtLibrary', 'mnuPatchNow', 'mnuCred', 'mnuForget', 'mnuCopy', 'mnuReboot', 'mnuRetry') {
    $ui[$n] = $window.FindName($n)
}

# ---- Data behind the grid --------------------------------------------------------------------------
$table = New-Object System.Data.DataTable 'Servers'
foreach ($c in 'Server', 'Account', 'OS', 'Version', 'State', 'RebootNeeded', 'Step', 'LastResult', 'Owner', 'Updated') { [void]$table.Columns.Add($c, [string]) }
$table.PrimaryKey = @($table.Columns['Server'])
$table.DefaultView.Sort = 'Server ASC'
$ui.grid.ItemsSource = $table.DefaultView

$script:Queue = New-Object System.Collections.ArrayList     # items: Server, Mode (Patch/Detect), Reboot
$script:Workers = @{}                                      # server -> @{ Process; Mode }
$script:StatusCache = @{}
$script:BusyInfo = @{}          # server -> is Windows itself still working on updates (Status\<SERVER>.busy)
$script:BusyChecks = @{}        # server -> background check of that; apart from Workers, so it never blocks a server
$script:Credentials = @{}       # server -> other credentials; only in memory, gone when the window closes
$script:CredTrials = New-Object System.Collections.ArrayList   # credentials being tried on one server before they are used on more; one entry per group
$script:LastQueueHeartbeat = Get-Date
$script:LibraryRefreshed = [datetime]::MinValue
$script:LogShown = @{ Server = ''; File = ''; Length = -1; Count = -1 }
$script:LogPicked = $false      # the user picked an older log file in the list
$script:Updating = $false       # the code is filling the log list (ignore its change events)

# ---- Helpers ---------------------------------------------------------------------------------------
function Show-Message([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information', [string]$Default = 'None') {
    [System.Windows.MessageBox]::Show($window, $Text, 'RemoteWinPatcher', $Buttons, $Icon, $Default)
}

function Invoke-Safe([scriptblock]$Action) {
    try { & $Action } catch { Show-Message "Something went wrong:`n`n$($_.Exception.Message)" 'OK' 'Error' | Out-Null }
}

function Get-SelectedServers { @($ui.grid.SelectedItems | ForEach-Object { [string]$_.Row['Server'] }) }

function Get-Now { (Get-Date).ToString('s') }

function Test-Stale($s) {
    if (-not $s -or $s.State -notin $ActiveStates) { return $false }
    if (-not $s.Heartbeat) { return $true }
    ((Get-Date) - [datetime]$s.Heartbeat).TotalMinutes -gt $cfg.StaleMinutes
}

function Test-MineBusy([string]$Server) {
    $script:Workers.ContainsKey($Server) -or @($script:Queue | Where-Object { $_.Server -eq $Server }).Count -gt 0
}

# A lock of my own that nothing belongs to any more, for example because this PC restarted during a run.
# When in doubt the answer is no: then it has to be released with "Release stuck server".
function Test-OrphanLock([string]$Server) {
    if (Test-MineBusy $Server) { return $false }
    if ((Get-LockOwner $Root $Server) -notmatch "^$([regex]::Escape($me)) (\S+)$") { return $false }
    $since = [datetime]$Matches[1]
    if (((Get-Date) - $since).TotalSeconds -lt 60) { return $false }
    $s = Read-ServerStatus $Root $Server
    if ($s -and $s.State -eq 'Queued' -and -not (Test-Stale $s)) { return $false }      # waiting in another window of mine
    try { $running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop) } catch { return $false }
    # A worker starts after its lock was made, and never in session 0 (services). One that was started as
    # administrator doesn't show its command line, so in that case we can't tell and keep the lock.
    $running = @($running | Where-Object { $_.SessionId -ne 0 -and $_.CreationDate -ge $since })
    -not @($running | Where-Object { -not $_.CommandLine -or $_.CommandLine -match "PatchWorker\.ps1.* -Server ""?$([regex]::Escape($Server))""?( |$)" }).Count
}

function Clear-OrphanLock([string]$Server) {
    if (-not (Test-ServerLock $Root $Server) -or -not (Test-OrphanLock $Server)) { return }
    $owner = Get-LockOwner $Root $Server
    Remove-ServerLock $Root $Server
    Write-PatchLog $Root $Server "Removed a lock that was left behind ($owner); no run belonged to it any more" 'WARN'
}

# "SRV01 (locked by ...)", with what to do when nobody seems to be working on it
function Get-LockText([string]$Server) {
    $s = Read-ServerStatus $Root $Server
    $tip = if (-not $s -or $s.State -notin $ActiveStates -or (Test-Stale $s)) { '. Nobody seems to be working on it: if you are sure, select it and click Release stuck server' } else { '' }
    "$Server (locked by $(Get-LockOwner $Root $Server))$tip"
}

function Format-Time([string]$Value) {
    if (-not $Value) { return '' }
    $t = [datetime]$Value
    if ($t.Date -eq (Get-Date).Date) { $t.ToString('HH:mm:ss') } else { $t.ToString('dd-MM HH:mm') }
}

function Start-Worker([string]$Server, [string]$Mode, [string]$Reboot = 'IfRequired', [string]$LogFile, [bool]$RebootFirst) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                 '-File', "`"$workerScript`"", '-Root', "`"$Root`"", '-Server', $Server, '-Mode', $Mode, '-Reboot', $Reboot)
    if ($Mode -in $LockModes) { $argList += '-LockTaken' }
    if ($RebootFirst) { $argList += '-RebootFirst' }
    if ($LogFile) { $argList += @('-LogFile', "`"$LogFile`"") }
    # Other credentials go to the worker through its environment, with the password encrypted by Windows (DPAPI)
    $cred = $script:Credentials[$Server]
    if ($cred) { $env:RWP_CREDENTIAL = "$($cred.UserName)|$(ConvertFrom-SecureString $cred.Password)" }
    try { $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru }
    finally { $env:RWP_CREDENTIAL = $null }
    $null = $p.Handle        # keeps the exit code readable after the process ends
    $list = if ($Mode -eq 'BusyCheck') { $script:BusyChecks } else { $script:Workers }
    $list[$Server] = @{ Process = $p; Mode = $Mode; LogFile = $LogFile }
}

# ---- Other credentials -----------------------------------------------------------------------------
# They are tried on ONE server first. A wrong password tried on many servers at once could lock the account.
function Start-CredentialTrial([string[]]$Servers, $Credential) {
    foreach ($t in @($script:CredTrials)) { $t.Left = @($t.Left | Where-Object { $_ -notin $Servers }) }    # entered again: the newest wins
    $left = @($Servers)
    while ($left.Count) {
        $first = $left[0]; $left = @($left | Select-Object -Skip 1)
        if ((Test-MineBusy $first) -or (Test-ServerLock $Root $first)) { continue }
        $script:Credentials[$first] = $Credential
        [void]$script:CredTrials.Add(@{ Current = $first; Left = $left; Credential = $Credential })
        Request-Detect $first | Out-Null
        return
    }
}

# When the trial server is done: use the credentials on the other servers, or ask first when they were refused
function Update-CredentialTrial {
    foreach ($t in @($script:CredTrials)) {
        # Still there? A question to the user lets the timer run this function again meanwhile.
        if (-not $script:CredTrials.Contains($t) -or (Test-MineBusy $t.Current)) { continue }
        $script:CredTrials.Remove($t)
        Complete-CredentialTrial $t
    }
}

function Complete-CredentialTrial($t) {
    $s = Read-ServerStatus $Root $t.Current
    $state = if ($s) { [string]$s.State } else { 'Cancelled' }
    if ($state -eq 'NoAccess') { $script:Credentials.Remove($t.Current) }
    if (-not $t.Left.Count -or $state -eq 'Cancelled') { return }
    if ($state -in 'Ready', 'NotSupported') {
        foreach ($srv in $t.Left) {
            if ((Test-MineBusy $srv) -or (Test-ServerLock $Root $srv)) { continue }
            $script:Credentials[$srv] = $t.Credential
            Request-Detect $srv | Out-Null
        }
        return
    }
    if ($state -eq 'NoAccess') {
        $answer = Show-Message ("$($t.Credential.UserName) was refused on $($t.Current).`n`n$($s.Step)`n`nTry the next server anyway? Still to do: $($t.Left -join ', ')`n`nChoose No if the password may be wrong: repeated attempts can lock the account.") 'YesNo' 'Warning'
        if ([string]$answer -ne 'Yes') { return }
    }
    Start-CredentialTrial $t.Left $t.Credential      # this server could not test the password: try the next one
}

function New-CredentialWindow([string[]]$Servers) {
    [xml]$x = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Use other credentials" Width="460" SizeToContent="Height" ResizeMode="NoResize" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="#F4F5F7">
  <StackPanel Margin="16">
    <TextBlock x:Name="lblFor" TextWrapping="Wrap" Margin="0,0,0,12"/>
    <TextBlock Text="Account (DOMAIN\account or account@domain)" Margin="0,0,0,4"/>
    <TextBox x:Name="txtUser" Padding="4" Margin="0,0,0,10"/>
    <TextBlock Text="Password" Margin="0,0,0,4"/>
    <PasswordBox x:Name="txtPassword" Padding="4" Margin="0,0,0,10"/>
    <TextBlock TextWrapping="Wrap" Foreground="#666666" Margin="0,0,0,14"
               Text="Used for checking, patching and Enable WinRM on these servers until you close RemoteWinPatcher. The password is not saved or logged."/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="btnOk" Content="Use and check" IsDefault="True" IsEnabled="False" Padding="12,5" Margin="0,0,6,0"/>
      <Button Content="Cancel" IsCancel="True" Padding="12,5" MinWidth="80"/>
    </StackPanel>
  </StackPanel>
</Window>
"@
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    $script:CredUi = @{ Window = $w }
    foreach ($n in 'lblFor', 'txtUser', 'txtPassword', 'btnOk') { $script:CredUi[$n] = $w.FindName($n) }
    $names = if ($Servers.Count -gt 8) { "$(($Servers | Select-Object -First 8) -join ', ') and $($Servers.Count - 8) more" } else { $Servers -join ', ' }
    $script:CredUi.lblFor.Text = "For: $names" + $(if ($Servers.Count -gt 1) { "`nTried on one server first, then on the others." } else { '' })
    $check = { $script:CredUi.btnOk.IsEnabled = [bool]$script:CredUi.txtUser.Text.Trim() -and $script:CredUi.txtPassword.SecurePassword.Length -gt 0 }
    $script:CredUi.txtUser.Add_TextChanged($check)
    $script:CredUi.txtPassword.Add_PasswordChanged($check)
    $script:CredUi.btnOk.Add_Click({ $script:CredUi.Window.DialogResult = $true })
    [void]$script:CredUi.txtUser.Focus()
    $w
}

# ---- Queue: start background workers while there are free slots ------------------------------------
function Invoke-QueueStep {
    # Workers that ended
    foreach ($srv in @($script:Workers.Keys)) {
        $w = $script:Workers[$srv]
        if (-not $w.Process.HasExited) { continue }
        $script:Workers.Remove($srv)
        $s = Read-ServerStatus $Root $srv
        if ($s -and $s.State -in $ActiveStates -and $s.Owner -eq $me) {
            # The worker died without writing its final state
            if ($w.Mode -in $LockModes) { Remove-ServerLock $Root $srv }
            Update-ServerStatus $Root $srv @{ State = 'Failed'; Step = "Worker stopped unexpectedly (exit code $($w.Process.ExitCode))"; LastResult = 'FAILED: worker stopped' }
            Write-PatchLog $Root $srv "Worker stopped unexpectedly (exit code $($w.Process.ExitCode))" 'ERROR' -LogFile $w.LogFile
        }
    }

    Update-CredentialTrial

    $max = 0
    if (-not [int]::TryParse($ui.txtMax.Text, [ref]$max) -or $max -lt 1) { $max = 1 }
    $notStarted = @()
    # "Patch now" servers go first and don't wait for a free slot. They do count, so ordinary ones wait a bit longer.
    foreach ($item in @($script:Queue | Where-Object { $_.Priority }) + @($script:Queue | Where-Object { -not $_.Priority })) {
        $limit = if ($item.Mode -in $LockModes) { $max } else { [int]$cfg.DetectParallel }
        # Patch runs and reboots share one limit; checks (Detect / EnableWinRM) share another
        $busy = @($script:Workers.Values | Where-Object { ($_.Mode -in $LockModes) -eq ($item.Mode -in $LockModes) }).Count
        if ($busy -ge $limit -and -not $item.Priority) { continue }
        $script:Queue.Remove($item)
        try {
            if ($item.Mode -in $LockModes) {
                Update-ServerStatus $Root $item.Server @{ State = 'Running'; Step = 'Starting'; Owner = $me; Heartbeat = (Get-Now) }
            }
            Start-Worker $item.Server $item.Mode $item.Reboot $item.LogFile ([bool]$item.RebootFirst)
        } catch {
            # Never leave a lock behind without a run that belongs to it
            $why = $_.Exception.Message
            if ($item.Mode -in $LockModes) { Remove-ServerLock $Root $item.Server }
            try { Update-ServerStatus $Root $item.Server @{ State = 'Failed'; Step = "Could not be started: $why" } } catch { }
            Write-PatchLog $Root $item.Server "Could not be started: $why" 'ERROR' -LogFile $item.LogFile
            $notStarted += "$($item.Server): $why"
        }
    }
    if ($notStarted) { Show-Message ("Not started:`n" + ($notStarted -join "`n")) 'OK' 'Error' | Out-Null }

    # Keep queued servers "alive" so others don't see them as stale
    if (((Get-Date) - $script:LastQueueHeartbeat).TotalSeconds -ge 60) {
        foreach ($item in @($script:Queue)) { Update-ServerStatus $Root $item.Server @{ Heartbeat = (Get-Now) } }
        $script:LastQueueHeartbeat = Get-Date
    }
}

# Servers you patched or rebooted: look every 3 minutes if Windows itself is still working on updates, until it
# has been quiet for a while (WatchUntil). Uses the same limit as the other checks (DetectParallel).
function Start-BusyChecks {
    foreach ($srv in @($script:BusyChecks.Keys)) { if ($script:BusyChecks[$srv].Process.HasExited) { $script:BusyChecks[$srv].Process = $null } }
    foreach ($srv in @($script:BusyInfo.Keys)) {
        $b = $script:BusyInfo[$srv]; $s = $script:StatusCache[$srv]; $now = Get-Date
        if ($b.Owner -ne $me -or [datetime]$b.WatchUntil -lt $now -or ($now - [datetime]$b.Checked).TotalMinutes -lt 3) { continue }
        if (-not $s -or $s.State -in $ActiveStates -or (Test-MineBusy $srv) -or (Test-ServerLock $Root $srv)) { continue }
        $last = $script:BusyChecks[$srv]
        if ($last -and ($last.Process -or ($now - $last.Started).TotalMinutes -lt 3)) { continue }
        if (@($script:BusyChecks.Values | Where-Object { $_.Process }).Count -ge [int]$cfg.DetectParallel) { break }
        Start-Worker $srv 'BusyCheck'
        $script:BusyChecks[$srv].Started = $now
    }
}

function Test-NeedsReboot($s) { $s -and ($s.PendingReboot -eq 'True' -or $s.State -eq 'NeedsReboot') }

# ---- Refresh the grid from the shared status files --------------------------------------------------
function Update-Grid {
    $seen = @{}
    $counts = @{}
    $script:BusyInfo = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $Root 'Status') -Filter '*.busy' -File -ErrorAction SilentlyContinue)) {
        $b = Read-BusyInfo $Root $f.BaseName
        if ($b -and $b.Checked -and $b.WatchUntil) { $script:BusyInfo[$f.BaseName] = $b }
    }
    foreach ($s in @(Get-AllServerStatus $Root)) {
        $srv = [string]$s.Server
        $seen[$srv] = $true
        $script:StatusCache[$srv] = $s
        $state = if (Test-Stale $s) { 'Stale' } else { [string]$s.State }
        $counts[$state] = 1 + [int]$counts[$state]
        $step = [string]$s.Step
        if ($state -notin $ActiveStates -and $script:BusyInfo[$srv].Busy) {
            $step = "Windows still busy with updates ($($script:BusyInfo[$srv].Program), $(Format-Time $script:BusyInfo[$srv].Checked)) - $step"
            $counts['WindowsBusy'] = 1 + [int]$counts['WindowsBusy']
        }
        $needs = Test-NeedsReboot $s
        if ($needs) { $counts['RebootNeeded'] = 1 + [int]$counts['RebootNeeded'] }
        $owner = if ($s.Owner) { (([string]$s.Owner) -split '@')[0] -replace '^.*\\', '' } else { '' }
        $values = @{ Account = $(if ($script:Credentials.ContainsKey($srv)) { $script:Credentials[$srv].UserName } else { '(logged-on user)' })
                     OS = $s.OS; Version = $s.Version; State = $state; RebootNeeded = $(if ($needs) { 'Yes' } else { '' }); Step = $step; LastResult = $s.LastResult
                     Owner = $owner; Updated = (Format-Time $s.LastUpdate) }
        $row = $table.Rows.Find($srv)
        if (-not $row) {
            $row = $table.NewRow(); $row['Server'] = $srv
            foreach ($k in $values.Keys) { $row[$k] = [string]$values[$k] }
            $table.Rows.Add($row)
        } else {
            foreach ($k in $values.Keys) { $v = [string]$values[$k]; if ([string]$row[$k] -ne $v) { $row[$k] = $v } }
        }
    }
    foreach ($row in @($table.Rows)) { if (-not $seen.ContainsKey([string]$row['Server'])) { $row.Delete() } }
    $table.AcceptChanges()

    $parts = @("$($seen.Count) servers")
    foreach ($k in 'Running', 'Rebooting', 'Queued', 'Done', 'NotVisible', 'NeedsReboot', 'Failed', 'Stale', 'NoAccess', 'NoWinRM', 'Unreachable') { if ($counts[$k]) { $parts += "$k`: $($counts[$k])" } }
    if ($counts['RebootNeeded']) { $parts += "Reboot needed: $($counts['RebootNeeded'])" }
    if ($counts['WindowsBusy']) { $parts += "Windows still busy: $($counts['WindowsBusy'])" }
    $myPatch = @($script:Workers.Values | Where-Object { $_.Mode -in $LockModes }).Count
    $myQueue = @($script:Queue | Where-Object { $_.Mode -in $LockModes }).Count
    $parts += "Yours: $myPatch running, $myQueue waiting"
    $ui.txtStatusBar.Text = ($parts -join '   |   ') + "   |   refreshed $(Get-Date -Format HH:mm:ss)"
}

# Shows the log of the selected server. The list holds all its log files (one per run, newest first);
# the newest is shown unless you picked an older one.
function Update-LogPanel([switch]$Force) {
    $sel = @(Get-SelectedServers)
    if ($sel.Count -ne 1) {
        if ($script:LogShown.Server -or $Force) {
            $ui.txtLog.Text = ''; $ui.lblLog.Text = 'Log (select one server)'
            $script:Updating = $true; $ui.cmbLogs.ItemsSource = $null; $ui.cmbLogs.IsEnabled = $false; $script:Updating = $false
            $script:LogShown = @{ Server = ''; File = ''; Length = -1; Count = -1 }
        }
        return
    }
    $srv = $sel[0]
    $names = @(Get-ServerLogFiles $Root $srv | ForEach-Object { $_.Name })
    if ($Force -or $script:LogShown.Server -ne $srv -or $script:LogShown.Count -ne $names.Count) {
        $current = [string]$ui.cmbLogs.SelectedItem
        $keep = $script:LogPicked -and $script:LogShown.Server -eq $srv -and $current -in $names
        if (-not $keep) { $script:LogPicked = $false }
        $script:Updating = $true
        $ui.cmbLogs.ItemsSource = $names
        $ui.cmbLogs.SelectedItem = if ($keep) { $current } elseif ($names.Count) { $names[0] } else { $null }
        $ui.cmbLogs.IsEnabled = $names.Count -gt 0
        $script:Updating = $false
        $Force = $true
    }
    $name = [string]$ui.cmbLogs.SelectedItem
    $file = if ($name) { Join-Path $Root "Logs\$name" } else { '' }
    $len = if ($file -and (Test-Path -LiteralPath $file)) { (Get-Item -LiteralPath $file).Length } else { 0 }
    if (-not $Force -and $script:LogShown.File -eq $file -and $script:LogShown.Length -eq $len) { return }
    $text = '(no log yet)'
    if ($len) { try { $text = (Get-Content -LiteralPath $file -Tail 400) -join "`r`n" } catch { return } }
    $ui.txtLog.Text = $text
    $ui.txtLog.ScrollToEnd()
    $ui.lblLog.Text = "Log - $srv"
    $script:LogShown = @{ Server = $srv; File = $file; Length = $len; Count = $names.Count }
}

# Switches a patch will get, and where they come from (its .json, or the default for its type)
function Get-PatchSwitchText($PatchFile) {
    try {
        $params = Read-PatchParams $PatchFile
        $c = Get-PatchCommand $PatchFile (Join-Path $cfg.RemoteFolder $PatchFile.Name) $params
        $only = if ($params -and $params.PSObject.Properties['OnlyIf']) { "   only if: $($params.OnlyIf.File)$($params.OnlyIf.Program) $($params.OnlyIf.MinVersion)".TrimEnd() } else { '' }
        $check = if ($params -and $params.PSObject.Properties['Verify']) { "   check: $($params.Verify.File)$($params.Verify.Program) $($params.Verify.MinVersion)".TrimEnd() }
                 elseif ($PatchFile.Extension -in '.exe', '.msi') { '   no check after install' } else { '' }
        "$($c.Switches)   [$($c.Source)]$only$check"
    } catch { "!! $($_.Exception.Message)" }
}

function Update-Library {
    $sb = New-Object System.Text.StringBuilder
    $sections = [ordered]@{}
    foreach ($os in $OsMap.Values) { $sections[$os.Folder] = $os.Name }
    $sections[$GenericFolder] = 'All servers, after the OS patches'
    foreach ($folder in $sections.Keys) {
        $files = @(Get-FolderPatches $Root $folder)
        [void]$sb.AppendLine(('{0}   (Patches\{1})' -f $sections[$folder], $folder))
        if (-not $files.Count) { [void]$sb.AppendLine('   - no patches -') }
        $i = 0
        foreach ($f in $files) {
            $i++
            [void]$sb.AppendLine(('   {0}. {1}  ({2:N0} MB)' -f $i, $f.Name, ($f.Length / 1MB)))
            [void]$sb.AppendLine('        switches: ' + (Get-PatchSwitchText $f))
        }
        [void]$sb.AppendLine()
    }
    $ui.txtLibrary.Text = $sb.ToString().TrimEnd()
    $script:LibraryRefreshed = Get-Date
}

# ---- Actions ---------------------------------------------------------------------------------------
function Add-Servers([string[]]$Text) {
    $names = @($Text | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object { $_ -split '[,;\s]+' } |
               ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ } | Select-Object -Unique)
    if (-not $names.Count) { return }
    $bad = @(); $exists = @(); $added = @(); $recheck = @()
    foreach ($n in $names) {
        if ($n -notmatch '^[A-Z0-9][A-Z0-9.\-_]*$') { $bad += $n; continue }
        if (Test-Path -LiteralPath (Get-StatusFile $Root $n)) {
            # Not reachable last time: check again, now with the account of whoever adds it
            $s = Read-ServerStatus $Root $n
            if ($s -and $s.State -in $NoRemotingStates) { $recheck += $n } else { $exists += $n }
            continue
        }
        Write-ServerStatus $Root (New-ServerStatus $n)
        Write-PatchLog $Root $n "Server added by $me"
        $added += $n
    }
    foreach ($n in $added + $recheck) { Request-Detect $n | Out-Null }   # find out the OS right away
    Update-Grid
    $msg = @()
    if ($recheck) { $msg += "Already in the list, now checked again with your account: $($recheck -join ', ')" }
    if ($exists) { $msg += "Already in the list: $($exists -join ', ')" }
    if ($bad) { $msg += "Not a valid server name: $($bad -join ', ')" }
    if ($msg) { Show-Message ($msg -join "`n") 'OK' $(if ($exists -or $bad) { 'Warning' } else { 'Information' }) | Out-Null }
}

# Queues a background check: Detect (WinRM check + OS) or EnableWinRM. Returns a reason when skipped.
function Request-Detect([string]$Server, [string]$Mode = 'Detect') {
    if (Test-MineBusy $Server) { return "$Server (already busy in your tool)" }
    Clear-OrphanLock $Server
    if (Test-ServerLock $Root $Server) { return (Get-LockText $Server) }
    if ($Mode -eq 'EnableWinRM') { $state = 'Enabling'; $step = 'Waiting to enable WinRM' }
    else { $state = 'Detecting'; $step = 'Waiting for WinRM check and OS detection' }
    Update-ServerStatus $Root $Server @{ State = $state; Step = $step; Owner = $me; Heartbeat = (Get-Now) }
    [void]$script:Queue.Add([pscustomobject]@{ Server = $Server; Mode = $Mode; Reboot = 'Never' })
    $null
}

$ui.btnWinRM.Add_Click({ Invoke-Safe {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select the servers to enable WinRM on.' | Out-Null; return }
    $answer = Show-Message ("Enable WinRM on {0} server(s)?`n`n{1}`n`nThis runs Enable-PSRemoting on each server, through WMI (DCOM) or, if that is blocked, through a temporary service (SMB). Servers where WinRM already works are only checked." -f $sel.Count, ($sel -join ', ')) 'YesNo' 'Question'
    if ([string]$answer -ne 'Yes') { return }
    $skipped = @($sel | ForEach-Object { Request-Detect $_ 'EnableWinRM' } | Where-Object { $_ })
    Invoke-QueueStep; Update-Grid
    if ($skipped) { Show-Message ("Skipped:`n" + ($skipped -join "`n")) 'OK' 'Warning' | Out-Null }
} })

$ui.btnAdd.Add_Click({ Invoke-Safe { Add-Servers @($ui.txtAdd.Text); $ui.txtAdd.Text = '' } })
$ui.txtAdd.Add_KeyDown({ if ($_.Key -eq 'Return') { Invoke-Safe { Add-Servers @($ui.txtAdd.Text); $ui.txtAdd.Text = '' } } })

# The box has one line: turn a pasted list (one name per line, or Excel cells) into names with spaces
[System.Windows.DataObject]::AddPastingHandler($ui.txtAdd, [System.Windows.DataObjectPastingEventHandler]{
    param($source, $e)
    $text = [string]$e.DataObject.GetData([System.Windows.DataFormats]::UnicodeText)
    if ($text -match '[\r\n\t]') {
        $data = New-Object System.Windows.DataObject
        $data.SetData([System.Windows.DataFormats]::UnicodeText, ($text -replace '[\r\n\t]+', ' ').Trim())
        $e.DataObject = $data
    }
})

$ui.btnImport.Add_Click({ Invoke-Safe {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Import server list (one name per line, or comma separated)'
    $dlg.Filter = 'Text or CSV files|*.txt;*.csv|All files|*.*'
    if ($dlg.ShowDialog($window)) { Add-Servers @(Get-Content -LiteralPath $dlg.FileName) }
} })

$ui.btnDetect.Add_Click({ Invoke-Safe {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select one or more servers first.' | Out-Null; return }
    $skipped = @($sel | ForEach-Object { Request-Detect $_ } | Where-Object { $_ })
    Invoke-QueueStep; Update-Grid
    if ($skipped) { Show-Message ("Not detected:`n" + ($skipped -join "`n")) 'OK' 'Warning' | Out-Null }
} })

# $Now = "Patch now": start at once, also when all slots are taken
function Request-Patch([bool]$Now) {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select one or more servers first.' | Out-Null; return }
    $reboot = [string]$ui.cmbReboot.Text

    # Summary per patch folder: which servers get which patches, with which switches
    $byFolder = [ordered]@{}
    foreach ($srv in $sel) {
        $s = $script:StatusCache[$srv]
        $folder = if ($s) { [string]$s.PatchFolder } else { '' }
        if (-not $byFolder.Contains($folder)) { $byFolder[$folder] = @() }
        $byFolder[$folder] += $srv
    }
    $lines = @()
    $blocked = $false
    foreach ($folder in $byFolder.Keys) {
        if (-not $folder) { $lines += "OS not detected yet (detected first, then patched): $($byFolder[$folder] -join ', ')"; $lines += ''; continue }
        $osName = ($OsMap.Values | Where-Object { $_.Folder -eq $folder } | Select-Object -First 1).Name
        $lines += "$osName (Patches\$folder): $($byFolder[$folder] -join ', ')"
        $files = @(Get-PatchSet $Root $folder)
        if (-not $files.Count) { $lines += '   NO PATCHES in this folder or in Patches\$GenericFolder - these servers will fail' }
        $i = 0
        foreach ($f in $files) {
            $i++
            $problem = Test-PatchReady $f
            if ($problem) { $blocked = $true; $lines += "   $i. $(Get-PatchLabel $f)   !! $problem" }
            else { $lines += "   $i. $(Get-PatchLabel $f)   $(Get-PatchSwitchText $f)" }
        }
        foreach ($n in @(Get-DuplicatePatches $files)) { $blocked = $true; $lines += "   !! $n is in both Patches\$folder and Patches\$GenericFolder; keep one of them" }
        $lines += ''
    }
    $other = @($sel | Where-Object { $script:Credentials.ContainsKey($_) } | ForEach-Object { "$_ ($($script:Credentials[$_].UserName))" })
    if ($other) { $lines += "With other credentials: $($other -join ', ')" }
    $never = Get-ProtectedServers $Root (Get-ToolConfig $Root)      # looked up once, not per server
    $protected = @(foreach ($srv in $sel) {
        $why = [string]$never[(Get-ShortName $srv)]
        if (-not $why) { $why = [string]$script:StatusCache[$srv].NeverReboot }
        if ($why) { "   $srv ($why)" }
    })
    $first = @($sel | Where-Object { (Test-NeedsReboot $script:StatusCache[$_]) -and -not $never[(Get-ShortName $_)] -and -not $script:StatusCache[$_].NeverReboot })
    if ($first -and $reboot -ne 'Never') { $lines += "REBOOTED FIRST, because they still need a reboot: $($first -join ', ')" }
    elseif ($first) { $lines += "Still need a reboot, but not rebooted because you chose Never: $($first -join ', ')" }
    if ($protected) { $lines += "NOT REBOOTED, whatever you choose:"; $lines += $protected }
    $note = if ($blocked) { "`n!! A patch has a problem: those servers will stop before installing anything." } else { '' }
    $nowText = if ($Now) { " NOW$(if ($sel.Count -gt 1) { ' - all at the same time' }), without waiting for a free slot" } else { '' }
    $answer = Show-Message ("Patch {0} server(s){4}?   Reboot: {1} (once, after all patches of a server)`n`n{2}{3}" -f $sel.Count, $reboot, ($lines -join "`n").TrimEnd(), $note, $nowText) 'YesNo' 'Question'
    if ([string]$answer -ne 'Yes') { return }

    $skipped = @()
    foreach ($srv in $sel) {
        $s = $script:StatusCache[$srv]
        # Already waiting in this window's queue: no need to wait any longer
        $waiting = if ($Now) { $script:Queue | Where-Object { $_.Server -eq $srv -and $_.Mode -eq 'Patch' -and -not $_.RebootFirst } | Select-Object -First 1 }
        if ($waiting) {
            $waiting.Priority = $true; $waiting.Reboot = $reboot
            Write-PatchLog $Root $srv "Patch now chosen by $me (reboot: $reboot)" -LogFile $waiting.LogFile
            continue
        }
        if (Test-MineBusy $srv) { $skipped += "$srv (already busy in your tool)"; continue }
        if ($s -and $s.State -eq 'NotSupported') { $skipped += "$srv (OS not supported)"; continue }
        if ($s -and $s.State -in $NoRemotingStates) { $skipped += "$srv ($($s.State): $($s.Step)) - use Detect OS to check again, or right-click for other credentials"; continue }
        Clear-OrphanLock $srv
        if (-not (New-ServerLock $Root $srv)) { $skipped += (Get-LockText $srv); continue }
        try {
            $before = if ($s -and $s.State -notin $ActiveStates) { [string]$s.State } else { '' }
            Update-ServerStatus $Root $srv @{ State = 'Queued'; StateBefore = $before; Step = 'Waiting for a free slot'; Owner = $me; Heartbeat = (Get-Now) }
            $runLog = New-RunLogFile $Root $srv          # this run's own log file; the worker continues in it
            Write-PatchLog $Root $srv "$(if ($Now) { 'Patch now requested' } else { 'Queued for patching' }) by $me (reboot: $reboot)" -LogFile $runLog
            [void]$script:Queue.Add([pscustomobject]@{ Server = $srv; Mode = 'Patch'; Reboot = $reboot; LogFile = $runLog; Priority = $Now })
        } catch { Remove-ServerLock $Root $srv; $skipped += "$srv - $($_.Exception.Message)" }      # nothing was queued, so no lock either
    }
    Invoke-QueueStep; Update-Grid
    if ($skipped) { Show-Message ("Not queued:`n" + ($skipped -join "`n")) 'OK' 'Warning' | Out-Null }
}
$ui.btnPatch.Add_Click({ Invoke-Safe { Request-Patch $false } })
$ui.mnuPatchNow.Add_Click({ Invoke-Safe { Request-Patch $true } })

function Stop-QueuedItems([string[]]$Servers) {
    $n = 0
    foreach ($item in @($script:Queue)) {
        if ($Servers -and $item.Server -notin $Servers) { continue }
        $script:Queue.Remove($item)
        if ($item.Mode -in $LockModes) { Remove-ServerLock $Root $item.Server }
        # A cancelled reboot changes nothing, so the server keeps the state it had (such as NeedsReboot)
        $state = if ($item.StateBefore) { $item.StateBefore } else { 'Cancelled' }
        Update-ServerStatus $Root $item.Server @{ State = $state; Step = "$(if ($item.StateBefore) { 'Reboot cancelled' } else { 'Cancelled' }) by $env:USERNAME before it started" }
        Write-PatchLog $Root $item.Server "$($item.Mode) cancelled by $me before it started" -LogFile $item.LogFile
        $n++
    }
    $n
}

$ui.btnCancel.Add_Click({ Invoke-Safe {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select the queued servers to cancel.' | Out-Null; return }
    $n = Stop-QueuedItems $sel
    Update-Grid
    if (-not $n) { Show-Message 'None of the selected servers is waiting in your queue. A patch run that has already started cannot be cancelled safely.' | Out-Null }
} })

$ui.btnUnlock.Add_Click({ Invoke-Safe {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select the stuck server(s) first.' | Out-Null; return }
    $targets = @(); $skipped = @()
    foreach ($srv in $sel) {
        $s = $script:StatusCache[$srv]
        $locked = Test-ServerLock $Root $srv
        if (Test-MineBusy $srv) { $skipped += "$srv (running in your own tool)" }
        elseif ($s -and $s.State -in $ActiveStates -and -not (Test-Stale $s)) { $skipped += "$srv (still active, last sign of life $(Format-Time $s.Heartbeat))" }
        elseif (-not $locked -and -not (Test-Stale $s)) { $skipped += "$srv (not stuck)" }
        else { $targets += $srv }
    }
    if ($targets) {
        $answer = Show-Message ("Release these servers so they can be patched again?`n`n{0}`n`nOnly do this when you are sure nobody is still patching them (no sign of life for {1}+ minutes)." -f ($targets -join ', '), $cfg.StaleMinutes) 'YesNo' 'Warning'
        if ([string]$answer -eq 'Yes') {
            foreach ($srv in $targets) {
                Remove-ServerLock $Root $srv
                Update-ServerStatus $Root $srv @{ State = 'Released'; Step = "Released by $env:USERNAME after it got stuck - check the server" }
                Write-PatchLog $Root $srv "Stuck server released by $me" 'WARN'
            }
        }
    }
    Update-Grid
    if ($skipped) { Show-Message ("Not released:`n" + ($skipped -join "`n")) | Out-Null }
} })

$ui.btnRemove.Add_Click({ Invoke-Safe {
    $sel = Get-SelectedServers
    if (-not $sel) { Show-Message 'Select the servers to remove from the list.' | Out-Null; return }
    foreach ($srv in $sel) { Clear-OrphanLock $srv }
    $targets = @($sel | Where-Object { -not (Test-MineBusy $_) -and -not (Test-ServerLock $Root $_) -and ($script:StatusCache[$_].State -notin $ActiveStates) })
    $busy = @($sel | Where-Object { $_ -notin $targets })
    if ($targets) {
        $answer = Show-Message ("Remove from the list?`n`n{0}`n`nTheir log files are kept." -f ($targets -join ', ')) 'YesNo' 'Question'
        if ([string]$answer -eq 'Yes') {
            foreach ($srv in $targets) {
                Remove-Item -LiteralPath (Get-StatusFile $Root $srv) -Force -ErrorAction SilentlyContinue
                Remove-BusyInfo $Root $srv
                $script:Credentials.Remove($srv)
                Write-PatchLog $Root $srv "Removed from the list by $me"
            }
        }
    }
    Update-Grid
    if ($busy) { Show-Message ("Not removed (busy):`n" + ($busy -join ', ')) | Out-Null }
} })

$ui.btnOpenPatches.Add_Click({ Invoke-Safe { Start-Process explorer.exe -ArgumentList "`"$(Join-Path $Root 'Patches')`"" } })
# Right-click on a server that is not selected selects it first
$ui.grid.Add_PreviewMouseRightButtonDown({
    try {
        $o = $_.OriginalSource
        while ($o -and $o -isnot [System.Windows.Controls.DataGridRow]) { $o = [System.Windows.Media.VisualTreeHelper]::GetParent($o) }
        if ($o -and -not $o.IsSelected) { $ui.grid.SelectedItems.Clear(); $o.IsSelected = $true }
    } catch { }
})
$ui.grid.Add_ContextMenuOpening({
    $sel = @(Get-SelectedServers)
    if (-not $sel.Count) { $_.Handled = $true; return }
    $ui.mnuForget.IsEnabled = @($sel | Where-Object { $script:Credentials.ContainsKey($_) }).Count -gt 0
})
$ui.mnuCred.Add_Click({ Invoke-Safe {
    $sel = @(Get-SelectedServers)
    $free = @($sel | Where-Object { -not (Test-MineBusy $_) -and -not (Test-ServerLock $Root $_) })
    if (-not $free.Count) { Show-Message 'The selected servers are busy. Try again when they are finished.' | Out-Null; return }
    $w = New-CredentialWindow $free
    $w.Owner = $window
    if (-not $w.ShowDialog()) { return }
    $cred = New-Object System.Management.Automation.PSCredential($script:CredUi.txtUser.Text.Trim(), $script:CredUi.txtPassword.SecurePassword)
    $script:CredUi = $null
    Start-CredentialTrial $free $cred
    Invoke-QueueStep; Update-Grid
} })
$ui.mnuForget.Add_Click({ Invoke-Safe {
    $skipped = @(foreach ($srv in @(Get-SelectedServers | Where-Object { $script:Credentials.ContainsKey($_) })) {
        if (Test-MineBusy $srv) { "$srv (busy)"; continue }
        $script:Credentials.Remove($srv)
        Request-Detect $srv
    }) | Where-Object { $_ }
    Invoke-QueueStep; Update-Grid
    if ($skipped) { Show-Message ("Not changed:`n" + ($skipped -join "`n")) 'OK' 'Warning' | Out-Null }
} })
# "Reboot..." only reboots; "Reboot and retry..." installs the patches again after the reboot
function Request-Reboot([bool]$Retry) {
    $reboot = [string]$ui.cmbReboot.Text
    $never = Get-ProtectedServers $Root (Get-ToolConfig $Root)
    $targets = @(); $skipped = @(); $folders = [ordered]@{}
    foreach ($srv in @(Get-SelectedServers)) {
        Clear-OrphanLock $srv
        $s = Read-ServerStatus $Root $srv
        $why = [string]$never[(Get-ShortName $srv)]
        if (-not $why -and $s) { $why = [string]$s.NeverReboot }
        if ($why) { $skipped += "$srv (never rebooted by the tool: $why)" }
        elseif (Test-MineBusy $srv) { $skipped += "$srv (busy in your tool)" }
        elseif (Test-ServerLock $Root $srv) { $skipped += (Get-LockText $srv) }
        elseif ($s -and $s.State -in $NoRemotingStates) { $skipped += "$srv ($($s.State) - use Detect OS to check again)" }
        elseif ($Retry -and -not ($s -and $s.PatchFolder)) { $skipped += "$srv (OS not supported or not detected yet)" }
        elseif ($Retry -and -not @(Get-PatchSet $Root $s.PatchFolder).Count) { $skipped += "$srv (no patches in Patches\$($s.PatchFolder) or Patches\$GenericFolder)" }
        else { $targets += $srv; if ($Retry) { $folders[[string]$s.PatchFolder] = 1 } }
    }
    $skipText = if ($skipped) { "`n`nNOT rebooted:`n   " + ($skipped -join "`n   ") } else { '' }
    if (-not $targets) { if ($skipped) { Show-Message $skipText.Trim() 'OK' 'Warning' | Out-Null }; return }
    $max = 0; if (-not [int]::TryParse($ui.txtMax.Text, [ref]$max) -or $max -lt 1) { $max = 1 }
    $retryText = if ($Retry) {
        "`n`nAfter the reboot these patches are installed again (reboot afterwards: $reboot). Windows updates that are already there are skipped; .exe and .msi patches run again.`n" +
        ((@($folders.Keys) | ForEach-Object { "   Patches\${_}: " + ((Get-PatchSet $Root $_ | ForEach-Object { Get-PatchLabel $_ }) -join ', ') }) -join "`n")
    } else { '' }
    $busyNow = @($targets | Where-Object { $script:BusyInfo[$_].Busy })
    if ($busyNow) { $retryText += "`n`nWindows is still busy with updates on: $($busyNow -join ', '). The tool waits for it first, at most $($cfg.WindowsBusyMinutes) minutes." }
    $answer = Show-Message ("REBOOT {0} server(s) now$(if ($Retry) { ' and patch them again' })?`n`n{1}{4}`n`nAnyone logged on is logged off after 10 seconds, and unsaved work is lost. At most {2} at the same time (Max at once).{3}" -f $targets.Count, ($targets -join ', '), $max, $skipText, $retryText) 'YesNo' 'Warning' 'No'
    if ([string]$answer -ne 'Yes') { return }
    $failed = @()
    foreach ($srv in $targets) {
        if (-not (New-ServerLock $Root $srv)) { $failed += (Get-LockText $srv); continue }
        try {
            $s = Read-ServerStatus $Root $srv
            $before = if ($s -and $s.State -notin $ActiveStates) { [string]$s.State } else { 'Ready' }
            Update-ServerStatus $Root $srv @{ State = 'Queued'; StateBefore = $before; Step = 'Waiting to reboot'; Owner = $me; Heartbeat = (Get-Now) }
            $runLog = New-RunLogFile $Root $srv
            Write-PatchLog $Root $srv "$(if ($Retry) { 'Reboot and retry' } else { 'Reboot' }) requested by $me" -LogFile $runLog
            [void]$script:Queue.Add([pscustomobject]@{ Server = $srv; LogFile = $runLog; StateBefore = $before; RebootFirst = $Retry
                                                                 Mode = $(if ($Retry) { 'Patch' } else { 'Reboot' }); Reboot = $(if ($Retry) { $reboot } else { 'Never' }) })
        } catch { Remove-ServerLock $Root $srv; $failed += "$srv - $($_.Exception.Message)" }
    }
    Invoke-QueueStep; Update-Grid
    if ($failed) { Show-Message ("Not rebooted:`n" + ($failed -join "`n")) 'OK' 'Warning' | Out-Null }
}
$ui.mnuReboot.Add_Click({ Invoke-Safe { Request-Reboot $false } })
$ui.mnuRetry.Add_Click({ Invoke-Safe { Request-Reboot $true } })
$ui.mnuCopy.Add_Click({ Invoke-Safe { [System.Windows.Clipboard]::SetDataObject((@(Get-SelectedServers) -join "`r`n"), $true) } })

$ui.grid.Add_SelectionChanged({ try { Update-LogPanel -Force } catch { } })
$ui.cmbLogs.Add_SelectionChanged({
    if ($script:Updating) { return }
    $script:LogPicked = $ui.cmbLogs.SelectedIndex -gt 0     # newest = follow new runs; older = stay on it
    try { Update-LogPanel } catch { }
})

$ui.btnExampleParams.Add_Click({ Invoke-Safe {
    $created = @(New-ExampleParamsFiles $Root)
    $existing = @($PatchFolders | ForEach-Object { "Patches\$_" } | Where-Object { $p = $_; -not ($created | Where-Object { $_ -like "*\$p\*" }) })
    $msg = if ($created) { "Created $ExampleParamsName in:`n" + (($created | ForEach-Object { '  ' + (Split-Path (Split-Path $_ -Parent) -Leaf) }) -join "`n") } else { 'Nothing created.' }
    if ($existing) { $msg += "`n`nAlready there (not changed):`n" + (($existing | ForEach-Object { "  $_" }) -join "`n") }
    $msg += "`n`nTo use it: copy it next to a patch and rename it to the patch's name with .json (agent.exe -> agent.json), then edit the Arguments."
    Show-Message $msg | Out-Null
    Update-Library
} })

# ---- Access problems: servers to try again with another account -------------------------------------
function Update-ProblemList {
    $p = $script:ProblemUi
    $states = @($NoRemotingStates | Where-Object { $p["chk$_"].IsChecked })
    $list = @($p.All | Where-Object { $_.State -in $states })
    $p.txtNames.Text = (@($list | ForEach-Object { $_.Server }) -join "`r`n")
    $p.Details = (@($list | ForEach-Object { "$($_.Server)`t$($_.State)`t$($_.Step)" }) -join "`r`n")
    $p.txtDetails.Text = (@($list | ForEach-Object { '{0,-20} {1,-12} {2}' -f $_.Server, $_.State, $_.Step }) -join "`r`n")
    $p.lblInfo.Text = "$($list.Count) server(s)"
    $p.btnCopy.IsEnabled = $p.btnCopyDetails.IsEnabled = $list.Count -gt 0
}

function New-ProblemWindow {
    [xml]$x = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Access problems" Width="940" Height="560" MinWidth="640" MinHeight="380" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="#F4F5F7">
  <DockPanel Margin="12">
    <StackPanel DockPanel.Dock="Top">
      <TextBlock TextWrapping="Wrap" Margin="0,0,0,8"
                 Text="Servers that could not be reached, or that refused the account. Copy the names, start the tool with another account, paste them in 'Add servers' and press Enter: they are checked again with that account. Or select the servers in the main window, right-click and choose 'Use other credentials...'."/>
      <WrapPanel Margin="0,0,0,8">
        <CheckBox x:Name="chkNoAccess" IsChecked="True" Margin="0,0,18,0"/>
        <CheckBox x:Name="chkUnreachable" IsChecked="True" Margin="0,0,18,0"/>
        <CheckBox x:Name="chkNoWinRM" IsChecked="True"/>
      </WrapPanel>
    </StackPanel>
    <StackPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
      <WrapPanel>
        <Button x:Name="btnCopy" Content="Copy names" FontWeight="SemiBold" Padding="12,5" Margin="0,0,6,0"/>
        <Button x:Name="btnCopyDetails" Content="Copy with reasons" Padding="12,5" Margin="0,0,12,0"/>
        <TextBlock x:Name="lblInfo" VerticalAlignment="Center" Foreground="#666666"/>
      </WrapPanel>
      <TextBlock Text="Start the tool with another account (run in a command prompt, replace DOMAIN\account):" Margin="0,12,0,4"/>
      <TextBox x:Name="txtRunAs" IsReadOnly="True" FontFamily="Consolas" FontSize="12" Padding="4" Background="White"/>
    </StackPanel>
    <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="200"/><ColumnDefinition Width="10"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <TextBox x:Name="txtNames" IsReadOnly="True" FontFamily="Consolas" FontSize="12" Background="White" AcceptsReturn="True" VerticalScrollBarVisibility="Auto"/>
      <TextBox x:Name="txtDetails" Grid.Column="2" IsReadOnly="True" FontFamily="Consolas" FontSize="12" Background="White" AcceptsReturn="True"
               VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
    </Grid>
  </DockPanel>
</Window>
"@
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    $p = @{ Window = $w; Details = '' }
    foreach ($n in 'chkNoAccess', 'chkUnreachable', 'chkNoWinRM', 'btnCopy', 'btnCopyDetails', 'lblInfo', 'txtRunAs', 'txtNames', 'txtDetails') { $p[$n] = $w.FindName($n) }
    $p.All = @(Get-AllServerStatus $Root | Where-Object { $_.State -in $NoRemotingStates } | Sort-Object State, Server)
    $script:ProblemUi = $p
    $labels = @{ NoAccess = 'NoAccess - account refused'; Unreachable = 'Unreachable - no answer'; NoWinRM = 'NoWinRM - WinRM is off or fails' }
    foreach ($state in $NoRemotingStates) {
        $p["chk$state"].Content = "$($labels[$state]) ($(@($p.All | Where-Object { $_.State -eq $state }).Count))"
        $p["chk$state"].Add_Click({ Invoke-Safe { Update-ProblemList } })
    }
    $p.txtRunAs.Text = 'runas /user:DOMAIN\account "cmd /c \"' + (Join-Path $toolDir 'Start-PatchTool.cmd') + '\""'
    $p.btnCopy.Add_Click({ Invoke-Safe { [System.Windows.Clipboard]::SetDataObject($script:ProblemUi.txtNames.Text, $true); $script:ProblemUi.lblInfo.Text = 'Names copied' } })
    $p.btnCopyDetails.Add_Click({ Invoke-Safe { [System.Windows.Clipboard]::SetDataObject($script:ProblemUi.Details, $true); $script:ProblemUi.lblInfo.Text = 'Names and reasons copied' } })
    Update-ProblemList
    $w
}

$ui.btnProblems.Add_Click({ Invoke-Safe {
    $w = New-ProblemWindow
    if (-not $script:ProblemUi.All.Count) { Show-Message 'No access problems: every checked server could be reached with the account used.' | Out-Null; return }
    $w.Owner = $window
    [void]$w.ShowDialog()
} })

$helpText = @'
RemoteWinPatcher - quick help
==============================

1. PUT THE PATCHES IN PLACE
   Patches\2019   Windows Server 2019 (build 17763)
   Patches\2022   Windows Server 2022 (build 20348)
   Patches\2025   Windows Server 2025 (build 26100)
   Patches\Generic   every server, whatever its OS (.NET, SQL Server, agents); installed after the OS patches
   Supported: .msu .cab .msi .exe. Several files in one folder are installed in NAME order,
   e.g.  01-checkpoint-kb5043080.msu, 02-december-kb5048667.msu, 03-agent.exe
   Use leading zeros (01, 02 ... 10): name order is text order, so 10-x sorts before 2-x.

2. ADD SERVERS
   Type or paste names (separated by comma, semicolon, space or new line) and press Enter, or use Import list.
   Each server is checked right away:  Ready / NoWinRM (use "Enable WinRM") / NoAccess / Unreachable.

   SERVERS THAT NEED ANOTHER ACCOUNT
   Select them, right-click, "Use other credentials...". They are checked with that account, and
   Patch selected and Enable WinRM use it too, until you close the window. The password is not
   saved or logged. With several servers it is tried on one first, so a typo can't lock the account.
   Different servers can use different accounts: do this once per group. The Account column shows
   which account each server uses in your window.

   Or run the whole tool with another account:
   "Access problems..." lists every server that was unreachable or refused the account.
   Click "Copy names", start the tool with the other account (the window shows the runas command),
   paste the names in "Add servers" and press Enter. They are checked again with that account.

3. PATCH
   Select servers, choose Reboot (IfRequired / Always / Never), click "Patch selected".
   The confirmation shows every patch with the switches it will get.
   Per server: all patches are installed one after the other, then ONE reboot at the end.

   "REBOOT NEEDED" column = Yes
   Windows, or a patch from an earlier run, still waits for a reboot. Right-click, "Reboot...", or just patch:
   such a server is rebooted first and then patched, without an extra question. Not with reboot option Never.

   PATCH NOW, FOR AN URGENT SERVER
   Right-click, "Patch now (don't wait for a free slot)...". It starts at once, also when "Max at once" is
   reached or when the server was already waiting. Nothing that is running is stopped for it.
   With several servers selected, they all start at the same time.

   REBOOT, OR REBOOT AND RETRY
   Select one or more servers and right-click.
     "Reboot..."            only reboots. Handy for servers that show NeedsReboot.
     "Reboot and retry..."  reboots, then installs the patches again. Handy after a failed patch.
   It asks first, waits until each server is back, and reboots at most "Max at once" at the same time.

   "WINDOWS STILL BUSY WITH UPDATES" in the Current step column
   TiWorker: Windows itself is still working: often cleaning up, sometimes installing something else.
   wusa:     an .msu patch is being installed, by this tool or by someone else.
   Better not reboot yet. The time shows the last check; the tool looks again every
   3 minutes while your window is open. "Reboot..." and "Reboot and retry..." wait for it first,
   up to 30 minutes (WindowsBusyMinutes in config.json). If it takes longer, the server is not rebooted.

   NEVER REBOOTED BY THE TOOL, whatever you choose: the computer the tool runs on, the server that
   holds its shared folder, every computer the tool was started on, and names you add in config.json:
       "NeverReboot": ["SRV01", "SRV02"]
   They end as NeedsReboot, so you can reboot them yourself. Patches without a "no restart" switch
   are refused there, because their installer could restart the server by itself.

DEFAULT SWITCHES (used when a patch has NO .json file)
   .msu  wusa.exe "<file>" /quiet /norestart
   .cab  dism.exe /Online /Add-Package /PackagePath:"<file>" /Quiet /NoRestart
   .msi  msiexec.exe /i "<file>" /qn /norestart /l*v "<file>.log"
   .exe  the installer type is detected:
           Inno Setup          /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-
           NSIS                /S
           WiX Burn            /quiet /norestart
           InstallShield       /s /v"/qn REBOOT=ReallySuppress"
           Advanced Installer  /exenoui /qn /norestart
           Microsoft / unknown /quiet /norestart
   The patch library (bottom right) shows which switches each patch will get.

PARAMETER FILE (optional, for any patch)
   Put a .json with the SAME NAME as the patch next to it:   agent.exe  ->  agent.json
   "Create example params" puts an exampleparams.json in every patch folder to copy.
   Its "Arguments" REPLACE the default switches; the tool adds the patch file itself.

   Example agent.json for an .exe:
   {
       "Arguments": "/S /norestart",
       "SuccessExitCodes": [0],
       "RebootExitCodes": [3010, 1641],
       "TimeoutMinutes": 30
   }

   Example for an .msi with a property:
   {
       "Arguments": "/qn /norestart LICENSEKEY=ABC-123"
   }

   Arguments         required  switches for the installer
   SuccessExitCodes  optional  exit codes that mean "installed"          (default 0)
   RebootExitCodes   optional  exit codes that mean "installed, reboot"  (default 3010, 1641)
   TimeoutMinutes    optional  max install time for this patch           (default from config.json)
   Verify            optional  what must be there afterwards: a Program (installed programs list, * allowed)
                               or a File, with an optional MinVersion

   OnlyIf            optional  install only on servers that have this Program or File; others skip the patch

   Example for a SQL Server 2019 update in Patches\Generic, so servers without SQL Server 2019 skip it:
   {
       "Arguments": "/quiet /IAcceptSQLServerLicenseTerms /Action=Patch /AllInstances",
       "OnlyIf": { "Program": "Microsoft SQL Server 2019 (64-bit)" }
   }

   Without Verify, an .exe or .msi that reports success is shown as "not verified". Example:
   {
       "Arguments": "/S /norestart",
       "Verify": { "Program": "My Agent*", "MinVersion": "5.2" }
   }
   Use double backslashes in a File:  "Verify": { "File": "C:\\Program Files\\Agent\\agent.exe" }
   Misspelled or unknown settings are refused before anything is installed.

STATES
   Ready        WinRM works, OS detected            Done         patched and verified
   Queued       waiting for a free slot             NotVisible   installed without errors, but no KB in
   Running      copying / installing                             Get-HotFix and the version did not change
   Rebooting    waiting for the server              NeedsReboot  installed, reboot option prevented the reboot
   NoWinRM      use "Enable WinRM"                  Failed       see the log
   Unreachable  DNS / server off / firewall         Stale        no sign of life: "Release stuck server"
   NoAccess     the account was refused: right-click, "Use other credentials..."

LOGS
   Logs\<SERVER>_yyyyMMdd_HHmmss.log   one new file per run, never overwritten
   Logs\<SERVER>_history.log           added / removed / released by whom
   Select a server to see its newest log; pick older runs in the list above the log.
'@

$ui.btnHelp.Add_Click({ Invoke-Safe {
    $w = New-Object System.Windows.Window
    $w.Title = "RemoteWinPatcher $ToolVersion - Help"
    $w.Width = 860; $w.Height = 720; $w.Owner = $window; $w.WindowStartupLocation = 'CenterOwner'
    $tb = New-Object System.Windows.Controls.TextBox
    $tb.Text = $helpText; $tb.IsReadOnly = $true; $tb.FontFamily = 'Consolas'; $tb.FontSize = 12.5
    $tb.VerticalScrollBarVisibility = 'Auto'; $tb.HorizontalScrollBarVisibility = 'Auto'; $tb.Padding = '10'; $tb.BorderThickness = '0'
    $w.Content = $tb
    [void]$w.ShowDialog()
} })

# ---- Timer: every 3 seconds start queued work and refresh what everyone else is doing ---------------
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(3)
$timer.Add_Tick({
    try {
        Invoke-QueueStep
        Update-Grid
        Start-BusyChecks
        Update-LogPanel
        if (((Get-Date) - $script:LibraryRefreshed).TotalSeconds -ge 30) { Update-Library }
    } catch {
        $ui.txtStatusBar.Text = "Refresh problem: $($_.Exception.Message)"
    }
})

$window.Add_Closing({
    try {
        $queued = @($script:Queue | Where-Object { $_.Mode -in $LockModes }).Count
        $running = @($script:Workers.Values | Where-Object { $_.Mode -in $LockModes -and -not $_.Process.HasExited }).Count
        if ($queued) {
            $answer = Show-Message ("{0} server(s) are still waiting in your queue and will be cancelled.`n{1} run(s) already started keep running in the background.`n`nClose anyway?" -f $queued, $running) 'YesNo' 'Warning'
            if ([string]$answer -ne 'Yes') { $_.Cancel = $true; return }
        } elseif ($running) {
            Show-Message "$running run(s) keep running in the background. Open the tool again any time to follow them." | Out-Null
        }
        Stop-QueuedItems $null | Out-Null
    } catch { }
    if ($timer) { $timer.Stop() }
})

# ---- Start -----------------------------------------------------------------------------------------
$window.Title = "RemoteWinPatcher $ToolVersion"
$ui.lblRoot.Text = "Version $ToolVersion   |   Data folder: $Root"
$ui.lblUser.Text = "Signed in as $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME"
$ui.cmbReboot.SelectedIndex = [Math]::Max(0, @('Always', 'IfRequired', 'Never').IndexOf([string]$cfg.DefaultReboot))
$ui.txtMax.Text = [string]$cfg.MaxParallel
Update-Library
Update-Grid
$timer.Start()

if ($env:PATCHTOOL_NOSHOW) { return $window }   # used for testing without showing the window
[void]$window.ShowDialog()
