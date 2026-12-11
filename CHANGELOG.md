# Changelog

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
