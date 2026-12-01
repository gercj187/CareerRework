<#
  update.ps1 - vollwertiges Update packen (ruft build.ps1 mit -Update auf)

    .\update.ps1             Version x.01.xx +1, Hotfix -> 00 (1.05.03 -> 1.06.00),
                             dotnet build, dist\<Id>_v<Version>.zip, komplettes Source-Backup,
                             repository.json: neuer Eintrag in "Releases" mit "changelog": ""

  Optionen wie build.ps1: -NoBuild, -NoInstall, -Install, -Configuration, -OutputDirectory
  build.ps1 muss im selben Ordner liegen.
#>
param (
    [switch]$NoBuild,
    [switch]$NoInstall,
    [switch]$Install,
    [string]$Configuration,
    [string]$OutputDirectory
)

$ErrorActionPreference = "Stop"
$buildScript = Join-Path $PSScriptRoot "build.ps1"
if (-not (Test-Path -LiteralPath $buildScript)) { throw "build.ps1 fehlt neben update.ps1!" }

$a = @{}
foreach ($k in $PSBoundParameters.Keys) { $a[$k] = $PSBoundParameters[$k] }
& $buildScript -Update @a
