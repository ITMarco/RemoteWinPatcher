@echo off
rem Starts the RemoteWinPatcher window. Double-click this file (also works from a network share).
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0PatchTool.ps1"
