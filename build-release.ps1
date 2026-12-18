<#
.SYNOPSIS
    Builds the release zip: dist\RemoteWinPatcher-<version>.zip
    The version is read from $ToolVersion in PatchCommon.ps1.
#>
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$version = ([regex]::Match((Get-Content -Raw (Join-Path $here 'PatchCommon.ps1')), "\`$ToolVersion\s*=\s*'([^']+)'")).Groups[1].Value
if (-not $version) { throw 'Could not read $ToolVersion from PatchCommon.ps1' }

$name = "RemoteWinPatcher-$version"
$dist = Join-Path $here 'dist'
$stage = Join-Path $dist $name
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path (Join-Path $stage 'legacy') -Force | Out-Null

Copy-Item -Path (Join-Path $here '*') -Include 'Start-PatchTool.cmd', 'PatchTool.ps1', 'PatchWorker.ps1', 'PatchCommon.ps1', 'README.md', 'CHANGELOG.md' -Destination $stage
Copy-Item -Path (Join-Path $here 'images') -Destination $stage -Recurse       # the README shows these
Copy-Item -Path (Join-Path $here 'legacy\Invoke-RemotePatch.ps1') -Destination (Join-Path $stage 'legacy')
. (Join-Path $here 'PatchCommon.ps1')
foreach ($os in '2019', '2022', '2025') {
    New-Item -ItemType Directory -Path (Join-Path $stage "Patches\$os") -Force | Out-Null
    Set-Content -Path (Join-Path $stage "Patches\$os\PUT-SERVER-$os-PATCHES-HERE.txt") -Value "Put the .msu / .cab / .msi / .exe files for Windows Server $os in this folder. They are installed in name order. Optional: <patch name>.json with parameters - see exampleparams.json."
}
New-Item -ItemType Directory -Path (Join-Path $stage "Patches\$GenericFolder") -Force | Out-Null
Set-Content -Path (Join-Path $stage "Patches\$GenericFolder\PUT-PATCHES-FOR-ALL-SERVERS-HERE.txt") -Value 'Put the .msu / .cab / .msi / .exe files that every server gets in this folder, whatever its OS. They are installed in name order, after the OS patches. Optional: <patch name>.json with parameters - see exampleparams.json. Use OnlyIf in it for patches that only some servers need, such as SQL Server updates.'
[void](New-ExampleParamsFiles $stage)

$zip = Join-Path $dist "$name.zip"
Remove-Item $zip -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
# Add files one by one with '/' in the paths (standard zip format; Windows PowerShell would otherwise write '\')
$archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($f in Get-ChildItem -Path $stage -Recurse -File) {
        $entry = $name + '/' + $f.FullName.Substring($stage.Length + 1).Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $f.FullName, $entry, [IO.Compression.CompressionLevel]::Optimal)
    }
} finally { $archive.Dispose() }
Remove-Item $stage -Recurse -Force
Get-Item $zip
