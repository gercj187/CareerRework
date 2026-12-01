<#
  package.ps1 - nur noch Weiterleitung fuer alte csproj-Post-Build-Aufrufe

  - "package.ps1 -NoArchive -OutputDirectory <Mods-Ordner>"  -> Mod in den Mods-Ordner kopieren (wie bisher)
  - "package.ps1" ohne -NoArchive (nach dem Release-Build)   -> tut NICHTS mehr.
    Versionen und ZIPs entstehen nur noch, wenn du selbst build.ps1 oder update.ps1 startest.
  Wer die csproj auf build.ps1 umstellt, kann diese Datei loeschen.
#>
param (
    [switch]$NoArchive,
    [string]$OutputDirectory
)

$ErrorActionPreference = "Stop"
if (-not $NoArchive) {
    Write-Host "package.ps1: Packen nur noch ueber build.ps1 (intern) oder update.ps1 (Release) - uebersprungen." -ForegroundColor DarkGray
    return
}
$a = @{ NoArchive = $true }
if ($OutputDirectory) { $a["OutputDirectory"] = $OutputDirectory }
& (Join-Path $PSScriptRoot "build.ps1") @a
