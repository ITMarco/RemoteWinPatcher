# RemoteWinPatcher

A Windows tool for patching Windows Server 2019, 2022 and 2025 remotely.
It works out each server's OS and installs the patches that belong to that OS. It can reboot the server and checks the result afterwards.
Several admins can use it at the same time and they all see the same live status.

Built with PowerShell and WPF, so there's nothing to install on the servers or on the admin PCs.

## Download

Get `RemoteWinPatcher-<version>.zip` from the [Releases](../../releases) page and extract it.

Windows marks files downloaded from the internet as blocked. Unblock them once after extracting:

```powershell
Get-ChildItem -Path <extracted folder> -Recurse | Unblock-File
```

## Setting it up

1. Copy the folder to a file share that every admin can read and write, for example `\\fs01\patching`.
2. Double-click `Start-PatchTool.cmd`. The first start creates these folders and files:

```
\\fs01\patching\
  Start-PatchTool.cmd      <- start the window with this
  PatchTool.ps1            the window
  PatchWorker.ps1          does the work for one server (runs in the background)
  PatchCommon.ps1          shared functions
  config.json              settings (created on first start, see below)
  Patches\2019\            put the Server 2019 patches here
  Patches\2022\            put the Server 2022 patches here
  Patches\2025\            put the Server 2025 patches here
  Status\                  one status file per server (+ a .lock file while it is being patched)
  Logs\                    one log file per server
```

3. Put the patches in the folder for their OS. If one OS needs more than one file, they are installed **in name order**.
   For example, Server 2025 needs its checkpoint update before the monthly update, so name them `1-checkpoint ....msu` and `2-december ....msu`.
   Supported file types: `.msu`, `.cab`, `.msi`.

## Using it

- **Add servers:** type one or more names (separated by commas or spaces) and press Enter, or import a text file with **Import list...**. In the background, each new server gets a quick check right away:
  - **Unreachable** (purple): the name isn't in DNS, or the server doesn't answer on ports 5985, 445 or 135. It is switched off or firewalled.
  - **NoWinRM** (orange): the server answers, but WinRM (port 5985) is closed or refuses your account.
  - **Ready**: WinRM works and the OS has been detected.
- **Enable WinRM:** for servers marked NoWinRM, on any OS. The tool runs `Enable-PSRemoting` on the server, first through WMI (DCOM) and, if that is blocked, through a temporary service over SMB (the way PsExec works, with nothing extra to install). It then waits until WinRM answers and detects the OS.
- **Patch selected:** select servers and pick a reboot option (IfRequired / Always / Never). The tool shows which patches each server will get, and asks you to confirm.
- **Max at once:** sets how many servers *your* tool patches at the same time.
- **Log panel:** select one server to see its log.
- **Cancel queued:** takes servers out of your queue before they start. A run that has already started is not stopped.
- **Release stuck server:** for a server marked **Stale**, meaning there has been no sign of life for `StaleMinutes` (for example because the PC running it was switched off). Check the server, release it, then patch it again.
- **Remove:** takes servers off the list. Their log files are kept.

For each server, the tool:
1. checks that WinRM works,
2. reads the build number (17763 = 2019, 20348 = 2022, 26100 = 2025),
3. checks free disk space,
4. copies and installs each patch as SYSTEM, then deletes the copied file,
5. reboots when needed and waits until the server is back, and
6. writes the version before and after the patch (for example `20348.2966 -> 20348.3091`).

## Several admins at once

- Everyone runs the same tool from the share, and the window refreshes every 3 seconds.
- Patching a server takes a lock file. If someone else is already patching it, you get "locked by ...".
- A patch run is a background process on the PC of the person who started it. It keeps running if they close the window, but **not** if that PC is shut down or logged off.

## Settings (`config.json`)

| Setting | Default | Meaning |
|---|---|---|
| RemoteFolder | C:\Temp\Patches | Folder on the server the patches are copied to. Created if it doesn't exist. |
| MaxParallel | 5 | Default for "Max at once". |
| DefaultReboot | IfRequired | Default reboot option. |
| InstallTimeoutMinutes | 90 | Longest time one patch install may take. |
| RebootTimeoutMinutes | 30 | Longest time a server may take to come back after a reboot. |
| StaleMinutes | 20 | How long without a sign of life before a run shows as Stale. |
| RemovePatchAfterInstall | true | Delete the copied patch from the server after installing it. |
| MinFreeSpaceGB | 5 | Free space to keep on the server on top of what the patch needs. |
| DetectParallel | 10 | How many WinRM checks / OS detections run at the same time. |

## Requirements

- An account that is a local admin on the servers. A domain account is the easiest.
- WinRM (PowerShell Remoting) on the servers. The **Enable WinRM** button can switch it on.
- Windows PowerShell 5.1 on the admin PCs, which is standard on Windows 10/11.

## Running one server without the window

```powershell
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Patch -Reboot IfRequired
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode EnableWinRM
```

## Legacy script

`legacy\Invoke-RemotePatch.ps1` is the earlier single-script version. It has no window and you choose the patch yourself:

```powershell
.\legacy\Invoke-RemotePatch.ps1 -PC SRV01,SRV02 -Patch D:\Patches\kb5048661.msu -Reboot IfRequired -ThrottleLimit 5
```
