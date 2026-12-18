# Changelog

## 0.6.1 - 2026-12-18

- **Fixed: "locked by" your own name, while nothing was running.** If a run could not be queued, for example because you may not change a status file that a colleague made, the lock stayed behind. It is now removed again.
- A lock of your own that was left behind, for example after your PC restarted during a run, is cleared by itself. A lock of someone else never is.
- Clear messages when your account may not change a colleague's status file, when a run can't be started, and when a lock seems to be left behind.
- Reading the shared files no longer gets in the way of someone who is replacing or removing them.

## 0.6 - 2026-12-18

- **Generic patch folder:** patches in `Patches\Generic` go to every server, after the patches of its own OS. For example .NET, SQL Server or agent updates.
- **OnlyIf** in a patch's .json: install it only on servers that have a certain program or file. Other servers skip it.
- **Patch now...** in the right-click menu: starts one or more urgent servers at once, also when Max at once is reached.
- **Reboot...** in the right-click menu: reboots one or more servers after you confirm, at most Max at once at the same time.
- **Reboot and retry...** in the same menu: reboots, then installs the patches again. Everything that can be checked is checked before the reboot.
- Both refuse the patching server, and servers that are being patched.
- **Reboot needed** column: shows which servers still wait for a reboot. A patch run reboots such a server first and then patches it, without an extra question. Not with reboot option Never, and never on the patching server.
- **Windows still busy with updates:** the tool shows when TiWorker or wusa is still working on a server, and the two reboot options wait for it.
- **Never Done while wusa is running:** a patch only counts as finished when `wusa.exe` or `dism.exe` has really ended. The reboot at the end waits for that too, and a new run is refused while any `wusa.exe` is running.
- **Several sets of credentials:** the new Account column shows which account each server uses, and you can enter accounts for several groups right after each other.
- The server colours of 0.4 are back.
- The worker, run by hand on a server that someone else is patching, no longer overwrites their status.

## 0.5 - 2026-12-18

- **The patching server is never rebooted by the tool.** That covers the computer the tool runs on, the server with its shared folder, every computer the tool was started on, and names in `NeverReboot` in config.json. Patches without a "no restart" switch are refused there.
- **Use other credentials...:** right-click one or more servers to check and patch them with another account. The password is not saved, and is tried on one server first.
- **Readable WinRM errors** instead of XML.
- **Calmer colours:** red for unreachable, light blue for queued, light orange for being patched, light green for done, light yellow for needs attention, light pink for failed.
- **Copy server names** in the right-click menu.

## 0.4 - 2026-12-18

- **Access problems...** button: lists all servers that were unreachable or refused the account. Copy the names, or the names with reasons, to try again with another account.
- **New state `NoAccess`:** the server answers but refuses the account. These used to show as `NoWinRM` or `Failed`.
- A patch run that can't reach or log on to a server now ends in `Unreachable`, `NoAccess` or `NoWinRM` instead of `Failed`.
- Adding a server that is already in the list with one of these states checks it again with your account.
- **Add servers** accepts a pasted list with one name per line, or cells from Excel.
- **Stricter .json files:** unknown or misspelled settings and invalid timeouts are refused before anything is installed.
- **`Verify` setting** in a .json: checks a program or file, and its version, after the install. Without it, a successful .exe or .msi is shown as "not verified".
- **Hung installers** (.exe, .msi) are stopped after the timeout. Windows updates are left running, and a new run is refused until they are finished.
- **Lost connections and unexpected restarts** during an install: the tool reconnects and picks up the result.
- A failed run says **REBOOT STILL NEEDED** when an earlier patch in that run needs a reboot.

## 0.3 - 2026-12-14

- **.exe patches** are supported, next to .msu, .cab and .msi.
- **Default silent + no-restart switches** for every type. For an .exe, the installer type is detected: Inno Setup, NSIS, WiX Burn, InstallShield, Advanced Installer, Microsoft.
- **Parameter file per patch:** `<patch name>.json` next to the patch. Its `Arguments` replace the default switches; optional `SuccessExitCodes`, `RebootExitCodes` and `TimeoutMinutes`. All patches are checked before anything is installed.
- **Create example params** button: puts `exampleparams.json` in every patch folder where it is missing.
- **One reboot per server after all its patches.** If an installer restarts the server itself, the tool waits and continues with the next patch. Per-patch results are kept in the status.
- **New states:** `NotVisible` (installed, but the KB isn't in Get-HotFix and the version didn't change) and `NeedsReboot`.
- **Logs:** a new file per run (`<SERVER>_yyyyMMdd_HHmmss.log`), never overwritten, plus a `<SERVER>_history.log`. The log panel has a list to open older runs.
- **Help** button with a short guide and examples.
- The patch library and the patch confirmation show the switches each patch will get.

## 0.2 - 2026-12-11

First public version.

- Window (WPF) to manage and patch servers, shared by several admins through a file share.
- Detects the OS (Windows Server 2019 / 2022 / 2025) and installs the patches from the matching `Patches` folder, in name order.
- A lock per server, so only one admin patches a server at a time. A run with no sign of life is shown as Stale and can be released.
- Servers can be added at any time. Each new server gets a quick background check: DNS, WinRM port, and a WinRM login.
- **Enable WinRM** button: runs `Enable-PSRemoting` remotely through WMI/DCOM, or through a temporary service over SMB.
- Reboot option per run. The default is IfRequired.
- Shows the version before and after each run, checks KBs when the file name contains a KB number, and checks free disk space first.

## 0.1

- Single script (`legacy\Invoke-RemotePatch.ps1`): installs one patch on a list of servers in parallel and reboots them.
