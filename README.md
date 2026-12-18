# RemoteWinPatcher

**Developed by M. Gombert and reviewed by R. Bouhuis, for the University of Twente.**

A Windows tool for patching Windows Server 2019, 2022 and 2025 remotely.
It works out each server's OS and installs the patches that belong to that OS. It can reboot the server and checks the result afterwards.
Several admins can use it at the same time and they all see the same live status.

Built with PowerShell and WPF, so there's nothing to install on the servers or on the admin PCs.

![The RemoteWinPatcher window, with the server list, the log of the selected server and the patch library](images/RemoteWinPatcher.png)

*The window with example data: the servers, accounts, patches and results are made up.*

**Contents:** [Download](#download) · [Setting it up](#setting-it-up) · [Silent switches and parameter files](#silent-switches-and-parameter-files) · [Using it](#using-it) · [Logs](#logs) · [Several admins at once](#several-admins-at-once) · [Settings](#settings-configjson) · [Requirements](#requirements) · [Technical documentation](#technical-documentation) · [Troubleshooting](#troubleshooting) · [Legacy script](#legacy-script)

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
  Patches\2019\            put the Server 2019 patches here (+ optional <patch>.json, exampleparams.json)
  Patches\2022\            put the Server 2022 patches here
  Patches\2025\            put the Server 2025 patches here
  Patches\Generic\         put patches for every server here, whatever its OS
  Status\                  one status file per server (+ a .lock file while it is being patched)
  Logs\                    one log file per run, plus a history log per server
```

3. Put the patches in the folder for their OS. If one OS needs more than one file, they are installed **in name order**.
   For example, Server 2025 needs its checkpoint update before the monthly update, so name them `01-checkpoint ....msu` and `02-december ....msu`. Use leading zeros: name order is text order, so `10-...` would come before `2-...`.
   Supported file types: `.msu`, `.cab`, `.msi`, `.exe`.
4. Put patches that are not tied to one OS, such as .NET, SQL Server or agent updates, in `Patches\Generic`. Every server gets them, after the patches of its own OS.
   - Use `OnlyIf` in the patch's `.json` when only some servers need it (see below). For example, a SQL Server update fails on a server without SQL Server.
   - Don't use the same file name in `Generic` and in an OS folder: the tool refuses that.
   - Microsoft's .NET Framework updates (`.msu`) often differ per Windows version. Put those in the OS folder.

## Silent switches and parameter files

Without a parameter file, each patch gets the recommended **silent + no-restart** switches for its type. The tool never lets an installer reboot the server by itself; it does one reboot at the end, after all of that server's patches.

| Patch | Default command |
|---|---|
| .msu | `wusa.exe "<file>" /quiet /norestart` |
| .cab | `dism.exe /Online /Add-Package /PackagePath:"<file>" /Quiet /NoRestart` |
| .msi | `msiexec.exe /i "<file>" /qn /norestart /l*v "<file>.log"` |
| .exe: Inno Setup | `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-` |
| .exe: NSIS | `/S` |
| .exe: WiX Burn bundle | `/quiet /norestart` |
| .exe: InstallShield | `/s /v"/qn REBOOT=ReallySuppress"` |
| .exe: Advanced Installer | `/exenoui /qn /norestart` |
| .exe: Microsoft / not recognised | `/quiet /norestart` |

For an .exe, the tool detects the installer type from the file itself. The patch library in the window shows the switches each patch will get, and where they come from.

**Parameter file:** to use your own switches, put a `.json` with the **same name as the patch** next to it, for example `agent.exe` -> `agent.json`. Its `Arguments` **replace** the default switches; the tool adds the patch file itself.
The **Create example params** button puts an `exampleparams.json` in every patch folder where it is missing, ready to copy and rename.

```json
{
    "Arguments": "/S /norestart",
    "SuccessExitCodes": [0],
    "RebootExitCodes": [3010, 1641],
    "TimeoutMinutes": 30
}
```

| Setting | | Meaning |
|---|---|---|
| Arguments | required | Switches for the installer. They replace the defaults. |
| SuccessExitCodes | optional | Exit codes that mean "installed". Default: 0. |
| RebootExitCodes | optional | Exit codes that mean "installed, reboot needed". Default: 3010, 1641. |
| TimeoutMinutes | optional | Longest install time for this patch, 1 to 1440. Default: `InstallTimeoutMinutes` from config.json. |
| Verify | optional | What must be on the server afterwards: a `Program` (name in the list of installed programs, `*` allowed) or a `File`, with an optional `MinVersion`. |
| OnlyIf | optional | Install the patch only on servers that already have this `Program` or `File` (same form as `Verify`). Other servers skip it and go on with the next patch. |

Some installers report success without installing anything. Without `Verify`, a successful .exe or .msi is therefore shown as **not verified**. Examples:

```json
{ "Arguments": "/S /norestart", "Verify": { "Program": "My Agent*", "MinVersion": "5.2" } }
```

```json
{ "Arguments": "/S /norestart", "Verify": { "File": "C:\\Program Files\\Agent\\agent.exe" } }
```

A SQL Server 2019 update in `Patches\Generic`, skipped by servers that don't have SQL Server 2019:

```json
{
    "Arguments": "/quiet /IAcceptSQLServerLicenseTerms /Action=Patch /AllInstances",
    "OnlyIf": { "Program": "Microsoft SQL Server 2019 (64-bit)" }
}
```

Check the exact program name on one of your servers, in the list of installed programs. Try the update on one server first.

Unknown or misspelled settings are refused before anything is installed. Names that start with `_` are comments.

If an installer restarts the server by itself (exit code 1641), the tool waits for the server to come back, then continues with the remaining patches.

## Using it

- **Add servers:** type one or more names (separated by commas or spaces) and press Enter, or import a text file with **Import list...**. In the background, each new server gets a quick check right away:
  - **Unreachable** (purple): the name isn't in DNS, or the server doesn't answer on ports 5985, 445 or 135. It is switched off or firewalled.
  - **NoAccess** (pink): the server answers, but refuses your account. Right-click it and choose **Use other credentials...**.
  - **NoWinRM** (orange): the server answers, but WinRM (port 5985) is closed or doesn't work.
  - **Ready**: WinRM works and the OS has been detected.
- **Enable WinRM:** for servers marked NoWinRM, on any OS. The tool runs `Enable-PSRemoting` on the server, first through WMI (DCOM) and, if that is blocked, through a temporary service over SMB (the way PsExec works, with nothing extra to install). It then waits until WinRM answers and detects the OS.
- **Use other credentials...** (right-click on one or more servers): enter another account for those servers.
  - They are checked with that account. **Patch selected** and **Enable WinRM** use it too, until you close the window.
  - The password is not saved or logged.
  - With several servers it is tried on one first. If it is refused, the tool asks before trying the next one, so a typo can't lock the account.
  - Different servers can use different accounts: select the first group and enter its account, then the next group. For example SRV01 and SRV02 with your own login, SRV03 and SRV04 with one account, SRV05 and SRV06 with another. You can then patch them all in one go.
  - The **Account** column shows which account each server uses in **your** window. Other admins don't see it, and have their own.
  - **Use my own account again** goes back to your own login.
- **Reboot needed** column: *Yes* when Windows, or a patch from an earlier run, still waits for a reboot. The bottom line counts these servers.
  - Use **Reboot...** for them, or just patch them: the tool then **reboots them first and patches them after that**, without an extra question. The confirmation before patching lists them.
  - With reboot option *Never*, and for servers that are never rebooted, they are patched without that first reboot.
  - If you rebooted a server yourself, use **Detect OS** to refresh the column.
- **Reboot...** (right-click on one or more servers): reboots them after you confirm, for example servers that show NeedsReboot.
- **Reboot and retry...** (same menu): reboots them, waits until they are back, and then installs the patches again. Handy after a failed patch. Windows updates that are already there are skipped; .exe and .msi patches run again. The reboot option of the window applies to the reboot afterwards.
- For both:
  - Anyone logged on is logged off after 10 seconds, and unsaved work is lost.
  - At most **Max at once** servers reboot at the same time. The tool waits until each one is back.
  - Servers that are being patched, that still have an installer running, or that can't be reached are skipped.
  - If Windows itself is still busy with updates, the tool waits for that first, up to `WindowsBusyMinutes`. If it takes longer, the server is not rebooted.
  - The patching server is never rebooted this way either (see *Servers that are never rebooted*).
- **Access problems...:** a list of all servers that were unreachable or refused the account, to copy and try again with another account:
  1. Tick which kinds you want (NoAccess, Unreachable, NoWinRM) and click **Copy names**. **Copy with reasons** adds the state and the error, separated by tabs, for example for Excel.
  2. Start the tool with the other account. In a command prompt: `runas /user:DOMAIN\account "cmd /c \"\\fs01\patching\Start-PatchTool.cmd\""` (the window shows this command with your own path).
  3. Paste the names in **Add servers** and press Enter. Servers that are already in the list with one of these states are checked again, now with the new account.

  The other account needs read/write access to the share. Start from a `\\server\share` path: a mapped drive letter usually doesn't exist for the other account.
- **Patch selected:** select servers and pick a reboot option (IfRequired / Always / Never). The tool shows which patches each server will get, and asks you to confirm.
- **Patch now (don't wait for a free slot)...** (right-click on one or more servers): for urgent servers.
  - They start at once, all at the same time, also when **Max at once** is reached.
  - Servers that were already waiting in your queue don't wait any longer. They use the reboot option that is chosen now.
  - Nothing that is running is stopped. Your other waiting servers wait until there is room again.
  - A server that another admin has queued or is patching stays theirs.
- **Max at once:** sets how many servers *your* tool patches at the same time.
- **Log panel:** select one server to see its newest log. Older runs are in the list above the log.
- **Help:** a short guide with examples, inside the window.
- **Cancel queued:** takes servers out of your queue before they start. A run that has already started is not stopped.
- **Release stuck server:** for a server marked **Stale**, meaning there has been no sign of life for `StaleMinutes` (for example because the PC running it was switched off). Check the server, release it, then patch it again.
- **Remove:** takes servers off the list. Their log files are kept.

For each server, the tool:
1. checks that WinRM works,
2. reads the build number (17763 = 2019, 20348 = 2022, 26100 = 2025),
3. checks free disk space,
4. checks every patch and its .json before installing anything,
5. copies and installs each patch as SYSTEM, then deletes the copied file,
6. reboots once at the end when needed, and waits until the server is back, and
7. verifies the result and writes the version before and after (for example `20348.2966 -> 20348.3091`).

Results after a patch run:
- **Done**: installed and verified. A Windows update counts as verified when its KB shows in `Get-HotFix` **or** the Windows version went up. `Get-HotFix` doesn't list every update.
- **NotVisible** (yellow): installed without errors, but the KB isn't listed and the version didn't change. Check the server, for example with `DISM /Online /Get-Packages`.
- **NeedsReboot** (light blue): installed, but the server still needs a reboot because of the reboot option you chose.
- **NotVisible** is also used when the `Verify` check of a patch fails. The result then says **CHECK FAILED** and why.
- **Failed**: see the log. The status lists which patches were done before the failure, and says **REBOOT STILL NEEDED** when one of those needs a reboot.

**"Windows still busy with updates"** in the *Current step* column means that an update program is still working on the server. Better not reboot it yet.
- `TiWorker`: Windows' own update worker. After a patch or a reboot it often cleans up for a while; it can also be Windows Update installing something else.
- `wusa`: an `.msu` patch is being installed, by this tool or by someone else.
- The time in the text is the last check. The window of the admin who patched the server looks again every 3 minutes.

## Logs

- `Logs\<SERVER>_yyyyMMdd_HHmmss.log`: one new file per run (patch, detection or Enable WinRM). Existing files are never overwritten.
- `Logs\<SERVER>_history.log`: who added, removed or released the server (appended).

## Several admins at once

Yes, it's multi-user, in a simple way: there is no server program, no database and no service. **The file share does all the coordinating.** Everyone opens the same tool from the same share, and the windows work together through small files in it.

### How it works

1. **Shared status.** Each server has one file, `Status\<SERVER>.json`, with its state, step, owner and last result.
   - Every admin's window reads all these files every 3 seconds, so everyone sees the same list.
   - Adding a server just creates its file, so it shows up for everyone within 3 seconds.
2. **Safe writes.** A worker first writes the new status to a temporary file, then swaps it in with one operation. A reader never sees a half-written file.
3. **Locks, so two admins can't patch the same server.**
   - When you click **Patch selected**, your window creates `Status\<SERVER>.lock`, but only if it doesn't exist yet. Windows does that "create only if new" check as one step, also on a network share.
   - If two admins click at the same moment, exactly one gets the lock. The other gets "locked by DOMAIN\user@PC".
   - The lock is removed when the run ends, also after an error.
4. **Heartbeat, for runs that die.**
   - A running worker updates a timestamp in its status file every 10 to 15 seconds.
   - If that stops for `StaleMinutes` (20 by default), every window shows the server as **Stale**.
   - Anyone can then use **Release stuck server**.
5. **Per-run logs.** Each run writes its own log file, so two admins never write to the same file.

### What it's not

- **A run lives on the PC of the admin who started it.** The worker is a background PowerShell process there. Closing the window is fine, but if that PC shuts down or the admin logs off, the run stops and shows as Stale.
- **Each admin has their own queue.** "Max at once" limits only your own runs. Five admins with a limit of 5 each could patch 25 servers at the same time.
- **Refresh, not live push.** Changes show within about 3 seconds, not instantly.
- **Everyone trusts the share.** Anyone with write access can change status files or patches. Restrict write access to `Patches\` (see *Security notes*).

For a handful of admins patching a few dozen servers, this works well and needs nothing extra installed. For runs that survive an admin's PC shutting down, or one shared queue for everyone, you would need a central service, for example a scheduled task or Windows service on one management server that runs the workers.

The technical details are under [Locks and working together](#locks-and-working-together).

## Settings (`config.json`)

| Setting | Default | Meaning |
|---|---|---|
| RemoteFolder | C:\Temp\Patches | Folder on the server the patches are copied to. Created if it doesn't exist. |
| MaxParallel | 5 | Default for "Max at once". |
| DefaultReboot | IfRequired | Default reboot option. |
| InstallTimeoutMinutes | 90 | Longest time one patch install may take. |
| RebootTimeoutMinutes | 30 | Longest time a server may take to come back after a reboot. |
| WindowsBusyMinutes | 30 | How long **Reboot...** and **Reboot and retry...** wait when Windows itself is still busy with updates. 0 = don't wait, and don't reboot either. |
| StaleMinutes | 20 | How long without a sign of life before a run shows as Stale. |
| RemovePatchAfterInstall | true | Delete the copied patch from the server after installing it. |
| MinFreeSpaceGB | 5 | Free space to keep on the server on top of what the patch needs. |
| DetectParallel | 10 | How many WinRM checks / OS detections run at the same time. |
| NeverReboot | (empty) | Extra servers the tool must never reboot, for example `["SRV01", "SRV02"]`. See *Servers that are never rebooted*. |

## Requirements

- An account that is a local admin on the servers. A domain account is the easiest.
- WinRM (PowerShell Remoting) on the servers. The **Enable WinRM** button can switch it on.
- Windows PowerShell 5.1 on the admin PCs, which is standard on Windows 10/11.

## Running one server without the window

```powershell
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Patch -Reboot IfRequired
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode EnableWinRM
```

## Technical documentation

### Architecture

```
 Admin PC 1                         File share (\\fs01\patching)            Servers
 ┌──────────────────────┐           ┌──────────────────────────┐            ┌─────────────────────────┐
 │ PatchTool.ps1        │ read/write│ config.json              │            │ C:\Temp\Patches\        │
 │ (window, every 3 s)  │◄─────────►│ Status\<SERVER>.json     │            │   patch files (copied)  │
 │   │ starts           │           │ Status\<SERVER>.lock     │            │   RemotePatchInstall.*  │
 │   ▼                  │           │ Logs\<SERVER>_*.log      │            │                         │
 │ PatchWorker.ps1      │──────────►│ Patches\2019|2022|2025| │            │ Scheduled task as SYSTEM│
 │ (1 process / server) │           │         Generic\         │            │ runs wusa/dism/msiexec/ │
 │                      │  WinRM    └──────────────────────────┘            │ the .exe                │
 │                      │─────────────────────────────────────────────────►│                         │
 └──────────────────────┘                                                   └─────────────────────────┘
 Admin PC 2 … same tool, same share: sees the same status, respects the same locks
```

- **No central service.** Each admin runs the window from the share. The window only reads and writes small files on the share.
- **One worker process per server and per run.** It is started hidden (`powershell.exe -ExecutionPolicy Bypass -File PatchWorker.ps1 ...`) on the PC of the admin who started the run.
  - A worker is a separate process, so it keeps running when the window is closed.
  - It dies with the PC (shutdown, logoff). After `StaleMinutes` such a run shows as **Stale**.
- **All communication with a server goes over WinRM** (PowerShell Remoting), with the admin's own Windows account. The only exception is **Enable WinRM**, which uses WMI/DCOM or SMB because WinRM isn't there yet.

### Files

| File | What it does |
|---|---|
| `Start-PatchTool.cmd` | Starts `PatchTool.ps1` hidden, in STA mode (needed for WPF), with `-ExecutionPolicy Bypass`. |
| `PatchTool.ps1` | The window: the server list, the queue, starting the workers, the log and library panels, and the buttons. Parameter: `-Root <data folder>` (default: the script's own folder). |
| `PatchWorker.ps1` | The work for one server: WinRM check, OS detection, enabling WinRM, patching, reboot and verification. Can also be run by hand (see below). |
| `PatchCommon.ps1` | Shared functions: the version number (`$ToolVersion`), the OS map, config, status/lock/log files, patch sets, parameter files, switches, installer detection, exit codes, and the SYSTEM wrapper script. |
| `images\` | The screenshot in this README. |
| `build-release.ps1` | Builds `dist\RemoteWinPatcher-<version>.zip`. |
| `legacy\Invoke-RemotePatch.ps1` | The 0.1 single script (no window). |

### OS detection

The worker reads `Win32_OperatingSystem.BuildNumber` and `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\UBR` on the server.

| Build | OS | Patch folder |
|---|---|---|
| 17763 | Windows Server 2019 | `Patches\2019` |
| 20348 | Windows Server 2022 | `Patches\2022` |
| 26100 | Windows Server 2025 | `Patches\2025` |
| other | shown with its own name | none: state **NotSupported** |

The **Version** column is `<build>.<UBR>`, for example `20348.3091`. A cumulative update raises the UBR. To add an OS, add a line to `$OsMap` in `PatchCommon.ps1`. Every OS in this table also gets the patches in `Patches\Generic`.

### What a patch run does, step by step

1. **Lock.** The window creates `Status\<SERVER>.lock`. That is an atomic "create new file", so only one admin can get it. It then creates the run's log file and queues the server.
2. **Start.** When a slot is free (**Max at once**), or at once with **Patch now**, the window starts `PatchWorker.ps1 -Mode Patch -LockTaken -LogFile <file>`.
3. **WinRM check.** DNS lookup, TCP 5985 (2.5 s timeout), then `Test-WSMan -Authentication Default`. If the check fails, the run stops.
4. **Connect and detect.** `New-PSSession`, then the OS, build/UBR, free space on the drive of `RemoteFolder`, and whether a reboot is still needed (see *Does the server still need a reboot?*).
5. **Pre-flight.** Every patch in the OS folder and in `Generic` is checked: no name may be in both folders, its `.json` must be valid, have `Arguments`, and have no unknown settings or invalid values. The switches are worked out and logged. If any patch has a problem, **nothing** is installed.
6. **Disk check.** About 2 × (the largest patch, or all patches when `RemovePatchAfterInstall` is false) + `MinFreeSpaceGB` must be free.
   - **Reboot first**, if the server still needs a reboot and the reboot option is not *Never*. This happens only after all the checks above. If it can't be done, nothing is installed.
7. **For each patch, in name order, first the OS folder and then `Generic`:**
   - With `OnlyIf`: if the program or file is not on the server, the patch is skipped (**Skipped**).
   - If the file name contains `KBnnnnnnn` and `Get-HotFix` already lists it, the patch is skipped (**AlreadyInstalled**).
   - **Copy** with `Copy-Item -ToSession`, in a background job. Progress (MB copied) is reported every 10 s, and the size is checked afterwards.
   - **Install** through a scheduled task running as SYSTEM (see *Remote execution*). The result is polled every 15 s, up to the timeout (see *When something goes wrong during an install*).
   - The exit code is turned into a result (see *Exit codes*) and saved in `PatchResults`.
   - The copied file is deleted (`RemovePatchAfterInstall`).
   - **Failed**: the run stops. The remaining patches are skipped and there is no reboot.
   - **1641** (the installer restarts the server itself): the worker waits for the reboot, reconnects, and continues with the next patch.
8. **One reboot at the end**, depending on the reboot option. Servers that are never rebooted (see below) are skipped:
   - *Always*: when anything was installed since the last restart.
   - *IfRequired*: when a patch returned a reboot code (3010, or what the `.json` says).
   - *Never*: no reboot.
   - The reboot command is `shutdown /r /t 10 /d p:2:17`. The worker waits 45 s, then checks every 15 s for a newer `LastBootUpTime`, up to `RebootTimeoutMinutes`.
9. **Verify** (see *Verification*), then write the final state, `LastResult` and `LastRun`.
10. **Clean up.** The session is closed and the lock removed, also when something fails.

### Remote execution (why a scheduled task)

`wusa.exe` refuses to run inside a WinRM session, and a WinRM session can't reach other network resources (the "double hop" problem). So the worker:

1. writes three files into `RemoteFolder` on the server:
   - `RemotePatchInstall.ps1`: the wrapper script,
   - `patchjob.json`: the program, arguments and result file,
   - and clears any old `RemotePatchInstall.result.json`.
2. registers the scheduled task **`RemotePatchInstall`** as `SYSTEM` (highest privileges), and starts it. The worker handles the timeout; the task's own, longer limit is only a safety net.
3. The wrapper runs `Start-Process <exe> <arguments> -Wait` and writes `{ ExitCode, Error, Finished }` to `RemotePatchInstall.result.json`.
4. The worker polls that file every 15 s. Afterwards it removes the task and the helper files, whether the install worked or not.

The patch itself runs **as SYSTEM**, with no desktop. An installer that waits for user input hangs until its timeout, which is why the silent switches matter.

### Servers that are never rebooted

A reboot of the computer the tool runs on would end every patch run started there. The tool therefore never reboots these servers, whatever reboot option you choose, and also not with **Reboot...** or **Reboot and retry...**:

- the computer the tool is running on,
- the server that holds the tool's shared folder,
- every computer the tool was ever started on (`Status\<PC>.toolhost`; delete that file when the computer is no longer used for patching),
- the names in `NeverReboot` in `config.json`.

How it works:
- After connecting, the server is asked for its real name, so an alias or IP address makes no difference.
- The check runs at the start and again right before the reboot command, the only one in the tool. If it can't be checked, the server is not rebooted.
- Patches without a "no restart" switch (such as `/norestart` or `REBOOT=ReallySuppress`) are refused on these servers before anything is installed, because their installer could restart the server itself. This includes NSIS installers with the default `/S`.
- After a patch run, the server ends as **NeedsReboot** when a reboot is needed. Reboot it yourself when it suits.

What the tool can't prevent: an installer that ignores its own "no restart" switch, and reboots by Windows Update, a GPO or another tool. If the shared folder is on a DFS path, add the real file servers to `NeverReboot`: the tool can't see them behind the DFS name. `legacy\Invoke-RemotePatch.ps1` does **not** have this protection.

### When something goes wrong during an install

| What happens | What the tool does |
|---|---|
| Unknown exit code | **Failed**, remaining patches skipped, no reboot. |
| .exe or .msi doesn't finish in time | The installer and everything it started are stopped, and the result names them. An .msi may still be rolling back. |
| .msu or .cab doesn't finish in time | **Failed**, but it is left running: stopping a Windows update halfway can damage Windows. |
| An earlier install is still running, or any `wusa.exe` | A new run is refused before anything is installed. It names the processes. |
| An .msu or .cab returns an exit code, but `wusa.exe` or `dism.exe` is still running | The run waits for it, up to the timeout. After that: **Failed**, never Done, and it is left running. |
| A `wusa.exe` is running when the server should be rebooted at the end | The reboot waits for it, up to `WindowsBusyMinutes`. After that: **Failed**, with **REBOOT STILL NEEDED**. |
| Connection lost | The worker reconnects, for up to `RebootTimeoutMinutes`, and picks up the result. If that fails: **Failed**, with the warning that the install may still finish. |
| Server restarts during the install, exit code known | Counts as the reboot. The remaining patches continue. |
| Server restarts during the install, exit code lost | Continues only if `Get-HotFix` lists the KB. Otherwise **Failed**: result unknown. |
| The installer disappears without an exit code | **Failed** after about a minute. |

### Reboot, and Reboot and retry

**Reboot...** runs the worker in mode `Reboot`. It takes the server's lock, like a patch run, so a server can't be patched and rebooted at the same time.
- It checks the protection and looks for an installer that is still running, sends the reboot command, and waits for the server as after a patch run (`RebootTimeoutMinutes`).
- Afterwards the state is **Ready**, or **Done** when the server was **NeedsReboot** and its Windows version went up. `Verify` checks of an earlier patch run are not run again. The earlier result stays visible behind the reboot in `LastResult`.
- A refused or cancelled reboot leaves the state as it was, with the reason in the step.

**Reboot and retry...** is a normal patch run with `-RebootFirst`.
- Everything that can be checked beforehand is checked **before** the reboot: the patches and their .json files, free space, the protection, and whether an installer is still running. If something is wrong, the server is not rebooted and keeps its state and earlier result.
- All patches for that server (OS folder and `Generic`) are then installed again, not only the one that failed.
- The reboot counts in the result. "rebooted 2 x" means once before the patches and once after them.
- If the server doesn't come back, nothing is installed and it ends as **Failed**.

### Does the server still need a reboot?

The answer is yes when one of these is true:
- the registry key `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending` exists,
- the registry key `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired` exists,
- an earlier run with this tool still needed a reboot (an .exe or .msi doesn't always leave a registry key), and the server has not been rebooted since.

It is read at every detection and at the start and end of every patch run. If Windows still asks for a reboot right after one, the run goes on with a warning in the log; it never reboots twice in a row for this.

### Is Windows itself still busy?

- The server is asked for `wusa.exe` (always counts as busy) and `TiWorker.exe`. TiWorker can stay open for minutes without doing anything, so it only counts when it uses processor time or the disk during 5 seconds.
- This is checked at every detection, after every patch run and every requested reboot. The result is in `Status\<SERVER>.busy`, apart from the status file, so a background check can never overwrite the status of a patch run.
- After a patch run or reboot, the window that started it checks again every 3 minutes, until it has been quiet for 15 minutes (`WatchUntil`). That needs an open window. These checks (worker mode `BusyCheck`) use the `DetectParallel` limit, take no lock and don't keep a server from being patched.
- The reboot at the end of a patch run only waits for `wusa.exe`, not for TiWorker: Windows finishes that work during the restart.

### Silent switches: how they are chosen

1. If `<patch name>.json` exists, its `Arguments` are used, and the tool adds the file:
   - `.msu`: `wusa.exe "<file>" <Arguments>`
   - `.cab`: `dism.exe /Online /Add-Package /PackagePath:"<file>" <Arguments>`
   - `.msi`: `msiexec.exe /i "<file>" <Arguments>`
   - `.exe`: `"<file>" <Arguments>`
2. If not, the defaults from the table above are used. For an `.exe`, the installer type is detected **on the admin PC**, from the file's version info and its **first 8 MB**. The first match wins:

| Check (in this order) | Type |
|---|---|
| `.wixburn` section in the file | WiX Burn |
| text `Inno Setup` in the file or version info | Inno Setup |
| `NullsoftInst`, `Nullsoft.NSIS` or `Nullsoft Install` in the file | NSIS |
| `Advanced Installer` in the file or version info | Advanced Installer |
| `InstallShield` in the file or version info | InstallShield |
| `Microsoft` in the version info | Microsoft |
| none of these | Unknown (`/quiet /norestart`) |

The result is cached per file (path + size + date). The library panel and the patch confirmation show the switches and where they come from.

### Exit codes

| Exit code | Result | Note |
|---|---|---|
| codes in `RebootExitCodes` of the `.json` | SuccessRebootRequired (SuccessRebootInitiated for 1641) | checked first |
| codes in `SuccessExitCodes` of the `.json` | Success | |
| 0 | Success | |
| 3010 | SuccessRebootRequired | |
| 1641 | SuccessRebootInitiated | the installer restarts the server itself |
| 2359302 (0x00240006) | AlreadyInstalled | wusa |
| 1638 | AlreadyInstalled | msi: same or newer version installed |
| -2145124329 (0x80240017) | NotApplicable | wusa: wrong OS or patch already superseded |
| -2146497506 (0x800F081E) | NotApplicable | dism |
| anything else | Failed | the run stops |

### Verification

**.msu and .cab** patches are always verified. An **.exe or .msi** is only verified with a `Verify` setting in its `.json`; without it, the result says *not verified*. The check runs at the end, after the reboot, and reads the file version or the installed programs in the registry (64-bit and 32-bit, for all users).

- **Done** when at least one KB from the file names is listed by `Get-HotFix`, **or** the UBR went up (same build).
- **NotVisible** when an .msu/.cab was installed without errors, but no KB is listed **and** the UBR didn't change, or when a `Verify` check failed.
- **NeedsReboot** when a patch asked for a reboot but the reboot option prevented it. Verification then waits for a later run.
- If the version went up but a KB isn't listed, the result is **Done** with a note, because `Get-HotFix` (`Win32_QuickFixEngineering`) doesn't list every update.

### States

| State | Colour | Meaning | Active* |
|---|---|---|---|
| New | white | just added | |
| Detecting | light yellow | WinRM check / OS detection queued or running | yes |
| Enabling | light yellow | Enable WinRM queued or running | yes |
| Ready | white | WinRM works, OS known | |
| NoAccess | pink | the server answers, but refuses the account (wrong rights or login) | |
| NoWinRM | orange | the server answers, but WinRM is closed or doesn't work | |
| Unreachable | purple | not in DNS, or no answer on 5985/445/135 | |
| NotSupported | grey | OS is not 2019/2022/2025 | |
| Queued | blue | waiting for a free slot in someone's window | yes |
| Running | yellow | copying / installing / verifying | yes |
| Rebooting | orange-yellow | waiting for the server to come back | yes |
| Done | green | finished and verified | |
| NotVisible | yellow | installed, but not visible on the server | |
| NeedsReboot | light blue | installed, reboot still needed | |
| Failed | red | see `LastResult` and the log | |
| Cancelled | grey | removed from the queue before it started | |
| Released | grey | an admin released a stuck server | |
| Stale | darker red | *shown only*: an active state with no sign of life for `StaleMinutes` | |

\* Active states have a heartbeat. Workers update it every 10–15 s while they wait; the window updates it every 60 s for its queued servers.

### Status file (`Status\<SERVER>.json`)

| Field | Meaning |
|---|---|
| Server | upper-case name |
| OS, Build, Version, PatchFolder | from the last detection (`Version` = build.UBR) |
| State, Step | current state and step text (the grid columns) |
| Owner | `DOMAIN\user@PC` of whoever last acted on the server |
| Heartbeat | last sign of life of the active run (ISO time) |
| LastUpdate | last time the file was written |
| LastResult, LastRun | summary and time of the last patch run |
| PatchResults | per patch: `<file>: <result>` from the last run |
| PendingReboot | `True` when the server still needs a reboot |
| StateBefore | state before the current run, to go back to when a reboot is refused or cancelled |
| FreeGB | from the last detection |
| AddedBy, AddedAt | who added the server, and when |

Writes go to a temporary file first, which is then swapped in with `File.Replace`, so readers never see a half-written file. Reads retry briefly while a swap happens.

### Locks and working together

- `Status\<SERVER>.lock` holds `DOMAIN\user@PC <time>`. It's created with `FileMode.CreateNew`, which is atomic on SMB: if two admins click at the same moment, only one gets it.
- The lock exists from **queued** until the worker ends, and is removed in a `finally` block, also on errors. If a run can't be queued or started, the window removes the lock again.
- A lock of **your own** that was left behind, for example because your PC restarted during a run, is cleared when you patch, reboot, check or remove that server. The tool only does that when the lock is over a minute old, no worker for that server is running on your PC, and it isn't waiting in another window of yours. The history log mentions it.
- A lock of **someone else** is never cleared automatically. Use **Release stuck server**.
- A detection or Enable WinRM never takes the lock. While a server is locked, it won't change that server's State, Step or Owner.
- If a worker process ends without writing a final state (for example it was killed), the window that started it marks the server **Failed** and removes the lock.
- **Release stuck server** only works on a server that is **Stale** (an active state with a heartbeat older than `StaleMinutes`), or that still has a lock file while nothing is active. A server that is active with a fresh heartbeat, or that runs in your own window, can't be released.
- **Throttling:** *Max at once* limits the patch runs of **your** window. Detections and Enable WinRM share a separate limit, `DetectParallel`. Every admin's window has its own limits. **Patch now** ignores *Max at once*, but its runs count: ordinary servers start again when fewer than *Max at once* are running.
- Closing the window cancels **your** queued servers (and releases their locks). Runs that have already started keep going.

### WinRM check and Enable WinRM

**Check** (on add, Detect OS, and at the start of every run):
- DNS lookup fails: **Unreachable**.
- Port 5985 closed and 445 or 135 open: **NoWinRM**.
- 5985, 445 and 135 all closed: **Unreachable**.
- 5985 open but `Test-WSMan -Authentication Default` or `New-PSSession` is refused: **NoAccess**, with the account and the error. An account that isn't a local admin often passes the first and is refused at the second.
- 5985 open but `Test-WSMan` fails for another reason: **NoWinRM**, with the error.

"Refused" is recognised by `Test-AccessDenied` in `PatchCommon.ps1`, by error code first (such as 5 and 1326), then by the error text. A patch run that can't get in ends in NoAccess, NoWinRM or Unreachable, with the reason in `LastResult`. **Failed** means it went wrong in another way.

**Enable WinRM** runs this on the server:
`Enable-PSRemoting -Force -SkipNetworkProfileCheck; Set-Service WinRM -StartupType Automatic; Start-Service WinRM`
The command is sent Base64-encoded, so no quoting problems.
1. **WMI/DCOM** (port 135 + dynamic RPC): `Win32_Process.Create` through a DCOM CIM session.
2. If that fails, a **temporary service over SMB** (port 445): `sc.exe \\server create PatchToolEnableWinRM binPath= "cmd.exe /c powershell ..."`, then `sc start` and `sc delete`.
   - `sc start` reports error 1053 because cmd.exe isn't a real service. The command still runs.
3. The tool then checks WinRM every 10 s for up to 2 minutes, and detects the OS.

`-SkipNetworkProfileCheck` creates the firewall rule for the *Public* profile only for the **local subnet**. If you're in another subnet and the server's network is Public, use a GPO or set the network to Domain/Private.

### Network ports and rights

| From admin PC to server | Used for |
|---|---|
| TCP 5985 (WinRM HTTP, Kerberos-encrypted) | everything: detection, copy, install, reboot, verify |
| TCP 135 + dynamic RPC | Enable WinRM, method 1 (WMI/DCOM) |
| TCP 445 (SMB) | Enable WinRM, method 2 (service); also a reachability hint |

| Who | Needs |
|---|---|
| Admin account | local admin on the servers (a domain account, so Kerberos works) |
| Admins | Modify on the share: `Status`, `Logs`, `config.json`, **also on files made by another admin** |
| Admins who manage patches | write on `Patches` |

### Security notes

- **Whatever is in `Patches\` runs as SYSTEM on your servers.** Allow write access to the `Patches` folder (and the tool's `.ps1` files) only for the people who may deploy patches. Everyone else gets read-only.
- The tool uses the Windows login of the admin running it, unless you enter other credentials for a server.
- Other credentials are kept in the window's memory only. They go to the worker process through its environment, with the password encrypted by Windows (DPAPI) for your account on your PC, and the worker removes them from there right away. They are never written to the share, a log or the command line.
- With other credentials, **Enable WinRM** only uses WMI/DCOM: the SMB way can only use your own login.
- For an account in a domain yours doesn't trust, or a local account, Windows may refuse the connection because of **TrustedHosts**. The tool doesn't change that setting.
- WinRM over HTTP (5985) is encrypted by Kerberos in a domain. The tool doesn't change TrustedHosts and doesn't use CredSSP.
- Status and log files contain server names, user names and results. Keep the share internal.

### Running the worker by hand

```powershell
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Detect
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode EnableWinRM
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Patch -Reboot IfRequired
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Reboot                 # reboots without asking
.\PatchWorker.ps1 -Root \\fs01\patching -Server SRV01 -Mode Patch -RebootFirst     # reboots without asking, then patches
```

| Parameter | Values | Meaning |
|---|---|---|
| -Root | path | data folder (share) |
| -Server | name | the server |
| -Mode | Detect (default), EnableWinRM, Patch, Reboot, BusyCheck | what to do |
| -Reboot | IfRequired (default), Always, Never | Patch mode only |
| -RebootFirst | switch | Patch mode only: reboot the server first, then patch |
| -LockTaken | switch | the window already holds the lock. Without it, the worker takes the lock itself. |
| -LogFile | path | log file to continue in; without it, a new one is created |
| -Credential | credential | other account for the server: `-Credential (Get-Credential)` |

Exit code: 0 = finished (also for NotSupported/Unreachable during detection), 1 = failed.

### Building a release

1. Set `$ToolVersion` in `PatchCommon.ps1`, and add the changes to `CHANGELOG.md`.
2. Run `.\build-release.ps1`. It creates `dist\RemoteWinPatcher-<version>.zip` with:
   - the tool files, README, CHANGELOG, `images\` and `legacy\`,
   - `Patches\2019|2022|2025|Generic\` with an `exampleparams.json` and a placeholder text.
   - The paths inside the zip use `/`, so any unzip tool works.
3. Commit, tag and publish:

```powershell
git add .
git commit -m "RemoteWinPatcher <version>"
git push
git tag v<version>
git push origin v<version>
gh release create v<version> .\dist\RemoteWinPatcher-<version>.zip --title "RemoteWinPatcher <version>" --notes-file .\dist\RELEASE-<version>.md
```

`.gitignore` keeps `config.json`, `Status\`, `Logs\`, `Patches\` and `dist\` out of the repository.

**Upgrading a share:** replace the four tool files (`Start-PatchTool.cmd`, `PatchTool.ps1`, `PatchWorker.ps1`, `PatchCommon.ps1`). `config.json`, `Status`, `Logs` and `Patches` stay. New settings get their defaults automatically.

### Limits

- Patch runs depend on the PC of the admin who started them. If that PC shuts down, the run stops and shows as **Stale**.
- Only Windows Server 2019, 2022 and 2025 are patched. Other OS versions are detected and shown, but not patched, also not from `Patches\Generic`.
- Installer detection for `.exe` is a best guess. For anything unusual, add a `.json`.
- `Get-HotFix` doesn't list every update, so verification also uses the Windows version (UBR).
- No scheduling: a run starts when you click **Patch selected**.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Window doesn't open | Run `powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File <folder>\PatchTool.ps1` to see the error. Keep all four tool files in one folder. After a download: `Get-ChildItem -Recurse \| Unblock-File`. |
| **Unreachable**: name not found in DNS | Check the name; use the FQDN. |
| **Unreachable**: no answer on 5985/445/135 | The server is off, or its firewall blocks everything from your PC. |
| **NoWinRM**: port 5985 closed | Use **Enable WinRM**, or set WinRM via GPO. |
| **NoAccess**: access denied | Your account isn't a local admin on the server, or is locked or expired. Use **Access problems...** to try another account. |
| **NoWinRM**: the connection failed | Often Kerberos: an IP or alias instead of the server name, or the server isn't in the domain. |
| Enable WinRM: "RPC server is unavailable" twice | WMI (135) and SMB (445) are both blocked from your PC. Enable WinRM through a GPO or on the console. |
| Enable WinRM worked, but still NoWinRM | The firewall rule only allows your subnet (Public profile). Use a GPO, or set the network to Domain/Private. |
| "Not enough free space" | Free up space on the server, or set `RemoteFolder` to a drive with room. |
| "Patch folder not ready" | A `.json` is invalid, has no `Arguments`, or has non-numeric exit codes. The message names the file. |
| Install hangs until the timeout | The installer waits for input: wrong silent switches. Add or fix the `.json`, and test the switches by hand on one server. |
| "unknown setting ..." in a `.json` | A typo, or a setting that doesn't exist. The message lists the valid ones. |
| "An earlier install is still running" | Wait until it is finished. If it hangs, look at the named processes on the server. |
| "... is in both Patches\2022 and Patches\Generic" | Remove one of the two, or rename it. |
| A patch shows **Skipped** but should be installed | Its `OnlyIf` program or file was not found. The result says what was looked for. Compare it with the list of installed programs on the server. |
| "Windows still busy with updates" doesn't go away | Look at the server: `C:\Windows\Logs\CBS\CBS.log` shows what TiWorker is doing. Don't stop `TiWorker.exe` or `wusa.exe`: that can damage Windows. |
| CHECK FAILED | The installer reported success, but the program or file isn't there or is too old. Check the switches and the `Verify` setting. |
| Failed with exit code 0x80240017 | NotApplicable: wrong patch for this OS, or it's superseded. For Server 2025, check that the checkpoint update comes first (name order). |
| **NotVisible** | Run `DISM /Online /Get-Packages` or check *Installed updates* on the server. Check that the right patch is in the right folder. |
| **Stale** | The PC running the worker was shut down or lost the share. Check the server, use **Release stuck server**, and run it again. |
| "Your account may not change Status\\..." | Someone else made that file, and the rights on the share don't let you change it. Give all admins Modify on the folder, including existing files: `icacls \\fs01\patching\Status /grant "DOMAIN\PatchAdmins:(OI)(CI)M" /T`. Do the same for `Logs`. The share permission must allow Change too. |
| "locked by ..." but nobody is working on it | Ask that person first. Then select the server and click **Release stuck server**. |
| `10-...` installed before `2-...` | Name order is text order: use `01-`, `02-` ... |

## Legacy script

> This older script can reboot any server you give it, including the one you run it on. Its default is to always reboot.

`legacy\Invoke-RemotePatch.ps1` is the earlier single-script version. It has no window and you choose the patch yourself:

```powershell
.\legacy\Invoke-RemotePatch.ps1 -PC SRV01,SRV02 -Patch D:\Patches\kb5048661.msu -Reboot IfRequired -ThrottleLimit 5
```
