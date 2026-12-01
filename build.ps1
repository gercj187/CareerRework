<#
  build.ps1 - Mod bauen und packen (Derail Valley / UMM), fuer alle eigenen Mod-Projekte

  Aufruf im Projektordner (neben info.json):
    .\build.ps1               Neue Build: dotnet build (Release), Paket dist\<Id>_v<Version>.zip,
                              komplettes Source-Backup nach backup\, Installation in den Mods-Ordner
                              (nur wenn die Mod dort schon liegt).
                              Liegt das ZIP der Version schon in dist -> Hotfix +1 (x.xx.01).
                              repository.json bleibt unveraendert (interne Testversion).
    .\update.ps1              Update: x.01.xx +1, Hotfix -> 00. In repository.json kommt ein neuer
                              Eintrag in "Releases" mit "changelog": "".

  Optionen:
    -NoBuild                  kein dotnet build, vorhandene DLLs packen
    -NoInstall                nicht in den Mods-Ordner kopieren
    -Install                  auch installieren, wenn die Mod im Mods-Ordner noch nicht liegt
    -Configuration Debug      andere Build-Konfiguration (Standard: Release)
    -NoArchive [-OutputDirectory <Ordner>]
                              nur bereitstellen (z.B. aus dem Post-Build der csproj): kein ZIP, keine
                              Versionsaenderung, kein Backup, kein Build. Mit -OutputDirectory landet die
                              Mod in <OutputDirectory>\<Id>, sonst in dist\tmp\<Id>.

  Mehrere Mods in einem Projekt (z.B. TrackPlacer + TrackPlacerPlay): jede Info.json in einem
  Unterordner mit eigener .csproj und anderer Id wird als eigene Mod mitgepackt.

  Das Skript enthaelt bewusst keine Umlaute - laeuft mit und ohne BOM unter Windows PowerShell 5.
  Alle Paketdateien (info.json, repository.json, *.json im Paket) werden als UTF-8 OHNE BOM geschrieben.
#>
param (
    [switch]$NoArchive,
    [string]$OutputDirectory = $PSScriptRoot,
    [switch]$Update,
    [switch]$NoBuild,
    [switch]$NoInstall,
    [switch]$Install,
    [string]$Configuration = "Release"
)

$ErrorActionPreference = "Stop"
Set-Location -Path $PSScriptRoot

# =================================================
# EINSTELLUNGEN (gelten fuer alle Mods - was fehlt, wird einfach uebersprungen)
# =================================================
# Dateien neben der info.json, die ins Paket kommen
$PackageFiles        = @("LICENSE", "LICENSE.md", "LICENSE.txt", "README.md", "CHANGELOG.md", "TESTHINWEISE.md", "icon.png")
# Dateimuster neben der info.json und im Haupt-Projektordner (z.B. RealTrackNumbers\TrackNumbers.example.json)
$PackageFilePatterns = @("*.example.json")
# Ordner neben der info.json, die komplett ins Paket kommen
#   Licenses: gibt es licenses\Lvl1..Lvl3 mit license.json, werden NUR diese gepackt (license.json + icon.png)
$PackageFolders      = @("lang", "Sounds", "Audio", "Textures", "Licenses")
# ZIP-Inhalt in einem Ordner <Id>\ (true) oder direkt im ZIP-Stamm (false)
$ZipWithModFolder    = $false
# Backup: Ordner direkt im Projektordner, die NICHT ins Backup kommen
#   .vs = Visual-Studio-Cache (riesig, Dateien bei offenem VS gesperrt)
$BackupExcludeTop    = @("backup", "build", "dist", ".vs")
# Backup: Ordner, die auf JEDER Ebene ausgeschlossen werden
$BackupExcludeAny    = @("bin", "obj")
# Nie ins Paket
$JunkNames           = @("Thumbs.db", "desktop.ini", ".DS_Store")
$JunkExtensions      = @(".meta", ".manifest")

# =================================================
# Grundwerte
# =================================================
$Sep       = [System.IO.Path]::DirectorySeparatorChar
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Root      = (Get-Item -LiteralPath $PSScriptRoot).FullName.TrimEnd('\', '/')
$BuildDir  = Join-Path $Root "build"
$OutputExplicit = $PSBoundParameters.ContainsKey("OutputDirectory")
$OutRoot   = if ($OutputExplicit) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory).TrimEnd('\', '/') } else { $Root }
$DistDir   = Join-Path $OutRoot "dist"
$BackupDir = Join-Path $OutRoot "backup"
$ProjectSkip = @("bin", "obj", "build", "dist", "backup", ".vs", ".git", "node_modules")

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Schutz gegen Endlosschleife: csproj-Post-Build ruft package.ps1/build.ps1 auf, waehrend dieses Skript baut
if ((-not $NoArchive) -and $env:DVMOD_PACK_ACTIVE -eq "1") {
    Write-Host "build.ps1 laeuft bereits (Aufruf aus dem eigenen dotnet build) - uebersprungen." -ForegroundColor DarkGray
    return
}
if ($Update -and $NoArchive) { throw "Ein Update geht nur mit Archiv (ohne -NoArchive)." }
if ($NoArchive) { $NoBuild = $true }

# =================================================
# Hilfsfunktionen
# =================================================
function Test-FileBom([string]$Path) {
    $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $b = New-Object byte[] 3
        $n = $fs.Read($b, 0, 3)
        return ($n -eq 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    }
    finally { $fs.Dispose() }
}

function Remove-BomBytes([byte[]]$Bytes) {
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        if ($Bytes.Length -eq 3) { return ,(New-Object byte[] 0) }
        return ,([byte[]]$Bytes[3..($Bytes.Length - 1)])
    }
    return ,$Bytes
}

function Read-TextNoBom([string]$Path) {
    $bytes = Remove-BomBytes ([System.IO.File]::ReadAllBytes($Path))
    return $Utf8NoBom.GetString($bytes)
}

function Write-TextNoBom([string]$Path, [string]$Text) {
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function Get-RelPath([string]$Path) {
    if ($Path.StartsWith($Root + $Sep, 'OrdinalIgnoreCase')) { return $Path.Substring($Root.Length + 1) }
    return $Path
}

# Dateien eines Ordners rekursiv; ausgeschlossene Ordner werden gar nicht erst betreten
function Get-TreeFiles {
    param(
        [string]$Dir,
        [string]$Filter = "*",
        [string[]]$SkipTop = @(),
        [string[]]$SkipAny = @(),
        [switch]$SkipUnity,
        [int]$MaxDepth = 64
    )
    $result = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $stack  = New-Object System.Collections.Stack
    $stack.Push(@((New-Object System.IO.DirectoryInfo($Dir)), 0))
    while ($stack.Count -gt 0) {
        $item  = $stack.Pop()
        $d     = $item[0]
        $depth = $item[1]
        try {
            foreach ($f in $d.GetFiles($Filter)) { $result.Add($f) }
            $subs = $d.GetDirectories()
        }
        catch {
            Write-Host "WARNUNG: Ordner nicht lesbar: $($d.FullName)" -ForegroundColor Yellow
            continue
        }
        if ($depth -ge $MaxDepth) { continue }
        foreach ($sub in $subs) {
            if ($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($depth -eq 0 -and ($SkipTop -contains $sub.Name)) { continue }
            if ($SkipAny -contains $sub.Name) { continue }
            if ($SkipUnity -and (Test-Path -LiteralPath (Join-Path $sub.FullName "ProjectSettings"))) { continue }
            $stack.Push(@($sub, ($depth + 1)))
        }
    }
    return $result
}

# ZIP schreiben - Eintraege immer mit "/" (Compress-Archive in PS5 schreibt "\", das moegen manche Mod-Manager nicht)
function Write-Zip([string]$ZipPath, $Entries, [switch]$SkipUnreadable) {
    $dir = Split-Path $ZipPath -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$ZipPath.part"
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    $skipped = 0
    $share = [System.IO.FileShare]"ReadWrite, Delete"
    $fs  = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::CreateNew)
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($e in $Entries) {
            $src = $null
            if ($null -eq $e.Bytes) {
                try {
                    $src = New-Object System.IO.FileStream($e.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
                }
                catch {
                    if ($SkipUnreadable) {
                        Write-Host "WARNUNG: uebersprungen (gesperrt/nicht lesbar): $(Get-RelPath $e.Path)" -ForegroundColor Yellow
                        $skipped++
                        continue
                    }
                    throw
                }
            }
            try {
                $entry = $zip.CreateEntry($e.Name, [System.IO.Compression.CompressionLevel]::Optimal)
                if ($e.Time -and $e.Time.Year -ge 1980 -and $e.Time.Year -le 2107) {
                    $entry.LastWriteTime = New-Object System.DateTimeOffset($e.Time)
                }
                $out = $entry.Open()
                try {
                    if ($null -ne $src) { $src.CopyTo($out) } else { $out.Write($e.Bytes, 0, $e.Bytes.Length) }
                }
                finally { $out.Dispose() }
            }
            finally { if ($null -ne $src) { $src.Dispose() } }
        }
        $zip.Dispose()
        $fs.Dispose()
    }
    catch {
        $err = $_
        try { $zip.Dispose() } catch { }
        try { $fs.Dispose() } catch { }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw $err
    }
    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    Move-Item -LiteralPath $tmp -Destination $ZipPath
    return $skipped
}

function Test-UnityBundle([string]$Path) {
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $buf = New-Object byte[] 7
            $n = $fs.Read($buf, 0, 7)
        }
        finally { $fs.Dispose() }
        return ($n -eq 7 -and [System.Text.Encoding]::ASCII.GetString($buf) -eq "UnityFS")
    }
    catch { return $false }
}

# ---------- Versionen ----------
function Split-ModVersion([string]$Version, [string]$Id) {
    $p = @($Version.Trim().Split('.'))
    foreach ($x in $p) {
        if ($x -notmatch '^\d+$') { throw "$Id - Version '$Version' ist ungueltig (erwartet z.B. 1.05.03)." }
    }
    while ($p.Count -lt 3) { $p += "00" }
    return ,$p
}

# +1, mindestens 2 Stellen: 0 -> 01, 09 -> 10, 99 -> 100
function Step-VersionPart([string]$Part) {
    return ([long]$Part + 1).ToString().PadLeft([Math]::Max(2, $Part.Length), '0')
}

function Get-NextVersion([string]$Version, [string]$Id, [bool]$IsUpdate) {
    $p = Split-ModVersion $Version $Id
    $last = $p.Count - 1
    if ($IsUpdate) {
        $p[$last - 1] = Step-VersionPart $p[$last - 1]   # 1.05.03 -> 1.06.00
        $p[$last] = "00"
    }
    else {
        $p[$last] = Step-VersionPart $p[$last]           # 1.05.03 -> 1.05.04
    }
    return ($p -join '.')
}

function Get-VersionKey([string]$Version) {
    $n = @(0, 0, 0, 0)
    $p = ([string]$Version).Split('.')
    for ($i = 0; $i -lt [Math]::Min(4, $p.Length); $i++) {
        $v = 0
        [void][int]::TryParse($p[$i], [ref]$v)
        $n[$i] = $v
    }
    return New-Object System.Version($n[0], $n[1], $n[2], $n[3])
}

function Test-DistZip([string]$Id, [string]$Version) {
    return ((Test-Path -LiteralPath (Join-Path $DistDir "${Id}_v${Version}.zip")) -or
            (Test-Path -LiteralPath (Join-Path $DistDir "${Id}_${Version}.zip")))
}

# ---------- JSON schreiben (eigene Formatierung, ConvertTo-Json in PS5 ist unbrauchbar) ----------
function ConvertTo-JsonString([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if     ($c -eq 34) { [void]$sb.Append('\"') }
        elseif ($c -eq 92) { [void]$sb.Append('\\') }
        elseif ($c -eq 10) { [void]$sb.Append('\n') }
        elseif ($c -eq 13) { [void]$sb.Append('\r') }
        elseif ($c -eq 9)  { [void]$sb.Append('\t') }
        elseif ($c -lt 32) { [void]$sb.Append(('\u{0:x4}' -f $c)) }
        else               { [void]$sb.Append($ch) }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-PrettyJson($Value, [string]$Indent, [int]$Level = 0) {
    $pad  = $Indent * $Level
    $pad1 = $Indent * ($Level + 1)
    if ($null -eq $Value) { return "null" }
    if ($Value -is [string]) { return (ConvertTo-JsonString $Value) }
    if ($Value -is [bool]) { if ($Value) { return "true" } else { return "false" } }
    if ($Value -is [System.ValueType]) { return [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [System.Collections.IDictionary]) {
        $parts = @(foreach ($k in $Value.Keys) { $pad1 + (ConvertTo-JsonString ([string]$k)) + ": " + (ConvertTo-PrettyJson $Value[$k] $Indent ($Level + 1)) })
        if ($parts.Count -eq 0) { return "{}" }
        return "{`n" + ($parts -join ",`n") + "`n" + $pad + "}"
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = @(foreach ($v in $Value) { $pad1 + (ConvertTo-PrettyJson $v $Indent ($Level + 1)) })
        if ($parts.Count -eq 0) { return "[]" }
        return "[`n" + ($parts -join ",`n") + "`n" + $pad + "]"
    }
    $parts = @(foreach ($p in $Value.PSObject.Properties) {
        if ($p.MemberType -ne 'NoteProperty') { continue }
        $pad1 + (ConvertTo-JsonString $p.Name) + ": " + (ConvertTo-PrettyJson $p.Value $Indent ($Level + 1))
    })
    if ($parts.Count -eq 0) { return "{}" }
    return "{`n" + ($parts -join ",`n") + "`n" + $pad + "}"
}

function Set-JsonProp($Obj, [string]$Name, $Value) {
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { $p.Value = $Value } else { $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

function Copy-JsonObject($Obj) {
    $n = New-Object PSObject
    foreach ($p in $Obj.PSObject.Properties) {
        if ($p.MemberType -eq 'NoteProperty') { $n | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    }
    return $n
}

# ---------- dotnet ----------
function Invoke-DotnetBuild([string]$Target) {
    if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
        Write-Host "WARNUNG: dotnet nicht gefunden - Build von $(Split-Path $Target -Leaf) uebersprungen." -ForegroundColor Yellow
        return $false
    }
    Write-Host "Baue $(Get-RelPath $Target) ($Configuration) ..." -ForegroundColor Cyan
    $old = $env:DVMOD_PACK_ACTIVE
    $env:DVMOD_PACK_ACTIVE = "1"
    try {
        & dotnet build $Target -c $Configuration -nologo -v minimal | Out-Host
        $code = $LASTEXITCODE
    }
    finally { $env:DVMOD_PACK_ACTIVE = $old }
    if ($code -ne 0) { throw "Build fehlgeschlagen: $(Get-RelPath $Target) (Exit-Code $code)." }
    return $true
}

function Find-BuiltDll([string]$Name, $Project) {
    $best  = $null
    $other = $null
    $b = Join-Path $BuildDir $Name
    if (Test-Path -LiteralPath $b -PathType Leaf) { $best = Get-Item -LiteralPath $b }
    $projects = if ($Project) { @($Project) } else { @($AllCsproj) }
    foreach ($p in $projects) {
        $bin = Join-Path $p.Dir "bin"
        if (-not (Test-Path -LiteralPath $bin)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $bin -Recurse -File -Filter $Name -ErrorAction SilentlyContinue)) {
            if ($f.FullName -like ("*" + $Sep + $Configuration + $Sep + "*")) {
                if (-not $best -or $f.LastWriteTime -gt $best.LastWriteTime) { $best = $f }
            }
            elseif (-not $other -or $f.LastWriteTime -gt $other.LastWriteTime) { $other = $f }
        }
    }
    if ($best) { return $best }
    if ($other) {
        Write-Host "Hinweis: $Name nur ausserhalb von $Configuration gefunden: $(Get-RelPath $other.FullName)" -ForegroundColor Yellow
        return $other
    }
    return $null
}

function Get-NewestSource($Project) {
    $newest = $null
    foreach ($f in @(Get-TreeFiles -Dir $Project.Dir -Filter "*.cs" -SkipAny $ProjectSkip -SkipUnity)) {
        if (-not $newest -or $f.LastWriteTime -gt $newest.LastWriteTime) { $newest = $f }
    }
    return $newest
}

# DLLs einer Mod suchen, pruefen (aktuell?) und bei Bedarf nachbauen
function Resolve-ModDlls($Mod) {
    $mainFile = $null
    foreach ($d in $Mod.Dlls) {
        $file = Find-BuiltDll $d.Name $d.Project
        $src  = if ($d.Project) { Get-NewestSource $d.Project } else { $null }
        $why  = $null
        if (-not $file) { $why = "fehlt" }
        elseif ($src -and $src.LastWriteTime -gt $file.LastWriteTime.AddSeconds(2)) { $why = "ist aelter als $($src.Name)" }
        elseif ($d.IsMp -and $mainFile -and $file.LastWriteTime -lt $mainFile.LastWriteTime.AddMinutes(-5)) { $why = "ist deutlich aelter als die Haupt-DLL" }

        # Multiplayer-DLL wird auch mit -NoBuild nachgebaut (wie bisher), die Haupt-DLL nur ohne -NoBuild
        $canBuild = (-not $NoArchive) -and ($null -ne $d.Project) -and ((-not $NoBuild) -or $d.IsMp)
        if ($why -and $canBuild) {
            Write-Host "$($d.Name) $why -> baue $($d.Project.BaseName) nach" -ForegroundColor Yellow
            $built = Invoke-DotnetBuild $d.Project.Path
            $file  = Find-BuiltDll $d.Name $d.Project
            if (-not $file) { $why = "fehlt" }
            elseif ($built) { $why = $null }   # fehlerfrei gebaut = aktuell (auch wenn MSBuild nichts neu kompilieren musste)
        }
        if ($why) {
            $msg = "$($d.Name) $why - erst fehlerfrei bauen!"
            if ($why -eq "fehlt" -and -not $NoArchive) { throw $msg }
            Write-Host "WARNUNG: $msg" -ForegroundColor Yellow
        }
        $d.File = $file
        if (-not $d.IsMp) { $mainFile = $file }
        if ($file) { Write-Host ("DLL: {0}  ({1:dd.MM.yyyy HH:mm:ss})" -f (Get-RelPath $file.FullName), $file.LastWriteTime) -ForegroundColor Green }
    }
}

# ---------- Mods einlesen ----------
function Get-InfoFile([string]$Dir) {
    return (Get-ChildItem -LiteralPath $Dir -File -Filter "info.json" -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function New-Mod($InfoFile, [bool]$IsMain) {
    $raw    = Read-TextNoBom $InfoFile.FullName
    $hadBom = Test-FileBom $InfoFile.FullName
    try { $info = $raw | ConvertFrom-Json }
    catch { throw "$(Get-RelPath $InfoFile.FullName): kein gueltiges JSON ($($_.Exception.Message))" }
    if (-not $info.Id)      { throw "$(Get-RelPath $InfoFile.FullName): Id fehlt." }
    if (-not $info.Version) { throw "$(Get-RelPath $InfoFile.FullName): Version fehlt." }

    $asm = if ($info.AssemblyName) { [string]$info.AssemblyName } else { "$($info.Id).dll" }
    if ([System.IO.Path]::GetExtension($asm) -ine ".dll") { $asm = "$asm.dll" }
    $asmBase = [System.IO.Path]::GetFileNameWithoutExtension($asm)

    $mainProj = $AllCsproj | Where-Object { $_.Assembly -ieq $asmBase } | Select-Object -First 1
    if (-not $mainProj) { $mainProj = $AllCsproj | Where-Object { $_.BaseName -ieq $asmBase } | Select-Object -First 1 }

    $dlls = New-Object System.Collections.ArrayList
    [void]$dlls.Add([pscustomobject]@{ Name = $asm; Project = $mainProj; IsMp = $false; File = $null })
    # Multiplayer-Teil: <Name>.Multiplayer.csproj oder <Name>.MP.csproj
    $rx = '^' + [regex]::Escape($asmBase) + '\.(MP|Multiplayer)$'
    foreach ($p in $AllCsproj) {
        if ($p.BaseName -imatch $rx -or $p.Assembly -imatch $rx) {
            $n = "$($p.Assembly).dll"
            if (-not ($dlls | Where-Object { $_.Name -ieq $n })) {
                [void]$dlls.Add([pscustomobject]@{ Name = $n; Project = $p; IsMp = $true; File = $null })
            }
        }
    }

    $repo = Join-Path $InfoFile.DirectoryName "repository.json"
    if (-not (Test-Path -LiteralPath $repo)) { $repo = Join-Path $Root "repository.json" }
    if (-not (Test-Path -LiteralPath $repo)) { $repo = $null }

    return [pscustomobject]@{
        Id          = [string]$info.Id
        Version     = [string]$info.Version
        NewVersion  = [string]$info.Version
        Info        = $info
        Raw         = $raw
        HadBom      = $hadBom
        InfoPath    = $InfoFile.FullName
        InfoName    = $InfoFile.Name
        Dir         = $InfoFile.DirectoryName
        IsMain      = $IsMain
        Dlls        = $dlls
        MainProject = $mainProj
        RepoPath    = $repo
        Package     = $null
        ZipName     = $null
    }
}

# ---------- Paketinhalt ----------
function Add-PackageEntry($Table, [string]$Name, [string]$Path, [byte[]]$Bytes) {
    $Name = $Name.Replace('\', '/').TrimStart('/')
    $leaf = [System.IO.Path]::GetFileName($Name)
    if ($JunkNames -contains $leaf) { return }
    if ($JunkExtensions -contains [System.IO.Path]::GetExtension($leaf)) { return }
    $time = Get-Date
    if ($Path) {
        $time = (Get-Item -LiteralPath $Path).LastWriteTime
        # JSON-Dateien immer ohne BOM ins Paket
        if ($null -eq $Bytes -and $Name.EndsWith(".json", 'OrdinalIgnoreCase')) {
            $Bytes = Remove-BomBytes ([System.IO.File]::ReadAllBytes($Path))
        }
    }
    $Table[$Name.ToLowerInvariant()] = @{ Name = $Name; Path = $Path; Bytes = $Bytes; Time = $time }
}

function Add-PackageFolder($Table, [string]$Folder, [string]$Prefix) {
    $base = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/')
    foreach ($f in @(Get-TreeFiles -Dir $base)) {
        $rel = $f.FullName.Substring($base.Length).TrimStart('\', '/')
        Add-PackageEntry $Table "$Prefix/$rel" $f.FullName $null
    }
}

function Add-UnityContent($Table) {
    # Asset-Bundles: Unity-Projekt (<Unterordner>\Assets\AssetBundles), AssetBundles\, Bundles\, Projektordner selbst.
    # Erkannt am Unity-Header "UnityFS"; das Manifest-Bundle (heisst wie sein Ordner) wird ausgelassen.
    $dirs = New-Object System.Collections.Generic.List[string]
    foreach ($sub in @(Get-ChildItem -LiteralPath $Root -Directory)) {
        $ab = Join-Path (Join-Path $sub.FullName "Assets") "AssetBundles"
        if (Test-Path -LiteralPath $ab -PathType Container) { $dirs.Add($ab) }
    }
    foreach ($n in @("AssetBundles", "Bundles")) {
        $p = Join-Path $Root $n
        if (Test-Path -LiteralPath $p -PathType Container) { $dirs.Add($p) }
    }
    $dirs.Add($Root)

    $bundles = New-Object System.Collections.Generic.List[string]
    foreach ($d in $dirs) {
        $dirName = Split-Path $d -Leaf
        foreach ($f in @(Get-ChildItem -LiteralPath $d -File)) {
            if ($f.Extension -notin @("", ".bundle", ".assetbundle", ".unity3d")) { continue }
            if ($f.Name -ieq $dirName) { continue }
            if ($bundles -contains $f.Name) { continue }
            if (-not (Test-UnityBundle $f.FullName)) { continue }
            Add-PackageEntry $Table $f.Name $f.FullName $null
            $bundles.Add($f.Name)
            Write-Host "Asset-Bundle: $(Get-RelPath $f.FullName)" -ForegroundColor Cyan
        }
    }

    # Kein Textur-Bundle und kein Textures-Ordner -> Bilder aus <Unity>\Assets\CustomTextures lose nach Textures\
    $hasTex = (@($Table.Keys | Where-Object { $_ -like "textures/*" }).Count -gt 0) -or
              (@($bundles | Where-Object { $_ -like "*texture*" }).Count -gt 0)
    if (-not $hasTex) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $Root -Directory)) {
            $ct = Join-Path (Join-Path $sub.FullName "Assets") "CustomTextures"
            if (-not (Test-Path -LiteralPath $ct -PathType Container)) { continue }
            $tex = @(Get-ChildItem -LiteralPath $ct -File | Where-Object { $_.Extension -match '^\.(png|jpg|jpeg|tga)$' })
            foreach ($f in $tex) { Add-PackageEntry $Table "Textures/$($f.Name)" $f.FullName $null }
            if ($tex.Count -gt 0) {
                Write-Host "Kein Textur-Bundle - $($tex.Count) Texturdatei(en) lose nach Textures\" -ForegroundColor Yellow
            }
        }
    }
}

function Get-ModPackage($Mod) {
    $t = New-Object System.Collections.Specialized.OrderedDictionary

    # 1) info.json (Name wie auf der Platte, z.B. Info.json), immer ohne BOM
    Add-PackageEntry $t $Mod.InfoName $null ($Utf8NoBom.GetBytes($Mod.Raw))

    # 2) build-Ordner komplett (nur Haupt-Mod; DLLs weiterer Mods im Projekt bleiben draussen)
    if ($Mod.IsMain -and (Test-Path -LiteralPath $BuildDir -PathType Container)) {
        $foreign = @(foreach ($o in $Mods) { if (-not $o.IsMain) { foreach ($d in $o.Dlls) { $d.Name } } })
        foreach ($f in @(Get-TreeFiles -Dir $BuildDir)) {
            if ($foreign -contains $f.Name) { continue }
            $rel = $f.FullName.Substring($BuildDir.Length).TrimStart('\', '/')
            Add-PackageEntry $t $rel $f.FullName $null
        }
    }

    # 3) DLLs (Haupt + Multiplayer) - die gepruefte, neueste Fassung
    foreach ($d in $Mod.Dlls) {
        if ($d.File) { Add-PackageEntry $t $d.Name $d.File.FullName $null }
    }

    # 4) Einzeldateien (LICENSE fuer Unter-Mods notfalls aus dem Projektordner)
    foreach ($n in $PackageFiles) {
        $p = Join-Path $Mod.Dir $n
        if (-not (Test-Path -LiteralPath $p -PathType Leaf) -and -not $Mod.IsMain -and $n -like "LICENSE*") { $p = Join-Path $Root $n }
        if (Test-Path -LiteralPath $p -PathType Leaf) { Add-PackageEntry $t (Get-Item -LiteralPath $p).Name $p $null }
    }
    $patternDirs = @($Mod.Dir)
    if ($Mod.MainProject -and $Mod.MainProject.Dir -ne $Mod.Dir) { $patternDirs += $Mod.MainProject.Dir }
    foreach ($dir in $patternDirs) {
        foreach ($pat in $PackageFilePatterns) {
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter $pat -ErrorAction SilentlyContinue)) {
                Add-PackageEntry $t $f.Name $f.FullName $null
            }
        }
    }

    # 5) Ordner
    foreach ($n in $PackageFolders) {
        $src = Join-Path $Mod.Dir $n
        if (-not (Test-Path -LiteralPath $src -PathType Container)) { continue }
        $real = (Get-Item -LiteralPath $src).Name

        if ($n -ieq "Licenses") {
            # Firmen-Lizenzen fuer DVCustomLicenses: nur licenses\Lvl1..Lvl3 (license.json + icon.png)
            $lvls = @(@("Lvl1", "Lvl2", "Lvl3") | Where-Object { Test-Path -LiteralPath (Join-Path (Join-Path $src $_) "license.json") })
            if ($lvls.Count -gt 0) {
                foreach ($lvl in @("Lvl1", "Lvl2", "Lvl3")) {
                    if ($lvls -notcontains $lvl) {
                        Write-Host "Hinweis: $real\$lvl\license.json fehlt - Lizenz wird nicht gepackt" -ForegroundColor Yellow
                        continue
                    }
                    foreach ($f in @("license.json", "icon.png")) {
                        $file = Join-Path (Join-Path $src $lvl) $f
                        if (Test-Path -LiteralPath $file) { Add-PackageEntry $t "$real/$lvl/$f" $file $null }
                        else { Write-Host "Hinweis: $real\$lvl\$f fehlt" -ForegroundColor Yellow }
                    }
                }
                continue
            }
        }
        Add-PackageFolder $t $src $real
    }

    # 6) Asset-Bundles / Texturen aus Unity (nur Haupt-Mod)
    if ($Mod.IsMain) { Add-UnityContent $t }

    return $t
}

function Export-Package($Table, [string]$Target) {
    foreach ($e in $Table.Values) {
        $dest = Join-Path $Target ($e.Name.Replace('/', $Sep))
        $dir  = Split-Path $dest -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ($null -ne $e.Bytes) { [System.IO.File]::WriteAllBytes($dest, $e.Bytes) }
        else { Copy-Item -LiteralPath $e.Path -Destination $dest -Force }
    }
}

# ---------- repository.json ----------
function Get-DownloadUrl([string]$Template, $Mod, [string]$Version) {
    $fileName = "$($Mod.Id)_v$Version.zip"
    if ($Template) {
        if ($Template -match '_v[0-9][0-9.]*\.zip$') { return ($Template -replace '_v[0-9][0-9.]*\.zip$', "_v$Version.zip") }
        if ($Template -match '/[^/]*\.zip$')         { return ($Template -replace '/[^/]*\.zip$', "/$fileName") }
    }
    $owner = "gercj187"
    $name  = $Mod.Id
    foreach ($k in @("Repository", "HomePage")) {
        $m = [regex]::Match([string]$Mod.Info.$k, 'github\.com/([^/]+)/([^/#?]+)')
        if ($m.Success) { $owner = $m.Groups[1].Value; $name = $m.Groups[2].Value -replace '\.git$', ''; break }
    }
    return "https://github.com/$owner/$name/releases/download/$($Mod.Id)/$fileName"
}

function Update-Repository($Mod) {
    $path = $Mod.RepoPath
    if (-not $path) {
        Write-Host "Hinweis: keine repository.json gefunden ($($Mod.Id))" -ForegroundColor Yellow
        return
    }
    $text = Read-TextNoBom $path
    try { $repo = $text | ConvertFrom-Json }
    catch {
        Write-Host "WARNUNG: $(Get-RelPath $path) ist kein gueltiges JSON - nicht geaendert." -ForegroundColor Yellow
        return
    }
    if ($null -eq $repo) { $repo = New-Object PSObject }

    $list = New-Object System.Collections.ArrayList
    $rp = $repo.PSObject.Properties["Releases"]
    if ($rp -and $null -ne $rp.Value) { foreach ($r in @($rp.Value)) { if ($null -ne $r) { [void]$list.Add($r) } } }

    $mine = @(for ($i = 0; $i -lt $list.Count; $i++) { if ([string]$list[$i].Id -eq $Mod.Id) { $i } })
    $newestIdx = -1
    $sameIdx   = -1
    foreach ($i in $mine) {
        if ([string]$list[$i].Version -eq $Mod.NewVersion) { $sameIdx = $i }
        if ($newestIdx -lt 0 -or (Get-VersionKey $list[$i].Version) -gt (Get-VersionKey $list[$newestIdx].Version)) { $newestIdx = $i }
    }

    if ($sameIdx -ge 0) {
        # Eintrag fuer genau diese Version gibt es schon (z.B. erneuter Lauf) -> nur URL nachziehen
        Set-JsonProp $list[$sameIdx] "DownloadUrl" (Get-DownloadUrl ([string]$list[$sameIdx].DownloadUrl) $Mod $Mod.NewVersion)
        $msg = "Eintrag $($Mod.NewVersion) aktualisiert"
    }
    else {
        # Update: neuer Eintrag mit leerem changelog
        if ($newestIdx -ge 0) {
            $e = Copy-JsonObject $list[$newestIdx]
            $tpl = [string]$list[$newestIdx].DownloadUrl
        }
        else {
            $e = New-Object PSObject
            Set-JsonProp $e "Id" $Mod.Id
            $tpl = $null
        }
        Set-JsonProp $e "Version" $Mod.NewVersion
        Set-JsonProp $e "DownloadUrl" (Get-DownloadUrl $tpl $Mod $Mod.NewVersion)
        Set-JsonProp $e "changelog" ""

        if ($mine.Count -ge 2 -and $newestIdx -eq $mine[$mine.Count - 1]) {
            $list.Insert($newestIdx + 1, $e)        # Datei ist alt -> neu sortiert: hinten anhaengen
        }
        elseif ($mine.Count -ge 1) {
            $list.Insert($mine[0], $e)              # neu -> alt: neue Version zuerst
        }
        else {
            [void]$list.Add($e)
        }
        $msg = "neuer Eintrag $($Mod.NewVersion) (changelog bitte ausfuellen)"
    }

    Set-JsonProp $repo "Releases" ($list.ToArray())

    $m = [regex]::Match($text, '(?m)^([ \t]+)\S')
    $indent = if ($m.Success) { $m.Groups[1].Value } else { "  " }
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $json = (ConvertTo-PrettyJson $repo $indent) -replace "`n", $nl
    Write-TextNoBom $path ($json + $nl)
    Write-Host "$(Get-RelPath $path): $msg" -ForegroundColor Green
}

# ---------- Mods-Ordner ----------
function Find-DvDir {
    $list = New-Object System.Collections.Generic.List[string]
    if ($env:DV_INSTALL_DIR) { $list.Add($env:DV_INSTALL_DIR) }
    $texts = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @(".props", ".targets", ".user") })) {
        $texts += [System.IO.File]::ReadAllText($f.FullName)
    }
    foreach ($p in $AllCsproj) { $texts += $p.Text }
    foreach ($t in $texts) {
        foreach ($m in [regex]::Matches($t, '<DvInstallDir[^>]*>\s*([^<$]+?)\s*</DvInstallDir>')) { $list.Add($m.Groups[1].Value) }
    }
    foreach ($d in @(
        'C:\GAMES\Steam\steamapps\common\Derail Valley',
        'S:\SteamLibrary\steamapps\common\Derail Valley',
        'D:\SteamLibrary\steamapps\common\Derail Valley',
        'E:\SteamLibrary\steamapps\common\Derail Valley',
        'F:\SteamLibrary\steamapps\common\Derail Valley',
        'C:\Program Files (x86)\Steam\steamapps\common\Derail Valley',
        'C:\Program Files\Steam\steamapps\common\Derail Valley')) { $list.Add($d) }
    foreach ($d in $list) {
        if ($d -and (Test-Path -LiteralPath (Join-Path (Join-Path $d "DerailValley_Data") "Managed"))) { return $d.TrimEnd('\', '/') }
    }
    return $null
}

# =================================================
# START
# =================================================
$modeText = if ($Update) { "Update" } elseif ($NoArchive) { "Bereitstellen" } else { "Build" }
Write-Host ""
Write-Host ""
Write-Host ""
Write-Host "=== Packe die Mod ($modeText) ===" -ForegroundColor Cyan
if ($Update)        { Write-Host "Modus UPDATE: x.01.xx +1, Hotfix -> 00 (z.B. 1.03.00 -> 1.04.00), neuer Eintrag in repository.json" -ForegroundColor Cyan }
elseif (-not $NoArchive) { Write-Host "Modus BUILD (intern): Hotfix +1 nur wenn das ZIP schon in dist liegt, repository.json bleibt unveraendert" -ForegroundColor Cyan }
Write-Host ""

$rootInfo = Get-InfoFile $Root
if (-not $rootInfo) { throw "info.json fehlt!" }

# Projekte (csproj) - ohne bin/obj/build/dist/backup und ohne Unity-Projekte
$AllCsproj = @()
foreach ($f in @(Get-TreeFiles -Dir $Root -Filter "*.csproj" -SkipAny $ProjectSkip -SkipUnity -MaxDepth 4)) {
    $txt = [System.IO.File]::ReadAllText($f.FullName)
    $asm = $f.BaseName
    $m = [regex]::Match($txt, '<AssemblyName>\s*([^<]+?)\s*</AssemblyName>')
    if ($m.Success -and $m.Groups[1].Value -notmatch '\$\(') { $asm = $m.Groups[1].Value }
    $AllCsproj += [pscustomobject]@{ Path = $f.FullName; Dir = $f.DirectoryName; BaseName = $f.BaseName; Assembly = $asm; Text = $txt }
}

# Mods: info.json im Projektordner + weitere Info.json in Unterordnern mit eigener csproj (andere Id)
$Mods = @()
$Mods += New-Mod $rootInfo $true
foreach ($sub in @(Get-ChildItem -LiteralPath $Root -Directory)) {
    if ($ProjectSkip -contains $sub.Name) { continue }
    $inf = Get-InfoFile $sub.FullName
    if (-not $inf) { continue }
    if (@(Get-ChildItem -LiteralPath $sub.FullName -File -Filter "*.csproj").Count -eq 0) { continue }
    try { $m = New-Mod $inf $false } catch { continue }
    if (@($Mods | Where-Object { $_.Id -eq $m.Id }).Count -gt 0) { continue }
    $Mods += $m
}

# Alte csproj rufen evtl. noch package.ps1 auf
if (-not (Test-Path -LiteralPath (Join-Path $Root "package.ps1"))) {
    foreach ($p in @($AllCsproj | Where-Object { $_.Text -match 'package\.ps1' })) {
        Write-Host "Hinweis: $(Get-RelPath $p.Path) ruft package.ps1 auf - die Weiterleitungs-package.ps1 behalten oder den Aufruf auf build.ps1 aendern." -ForegroundColor Yellow
    }
}

# -------------------------------------------------
# NUR BEREITSTELLEN (-NoArchive, z.B. Post-Build der csproj)
# -------------------------------------------------
if ($NoArchive) {
    foreach ($mod in $Mods) {
        Write-Host "Mod-ID:  $($mod.Id)"
        Write-Host "Version: $($mod.Version)"
        if ($mod.HadBom) { Write-TextNoBom $mod.InfoPath $mod.Raw; Write-Host "BOM aus $($mod.InfoName) entfernt" }
        Resolve-ModDlls $mod
        $pkg = Get-ModPackage $mod
        if ($OutputExplicit) {
            $target = Join-Path $OutRoot $mod.Id
        }
        else {
            $target = Join-Path (Join-Path $DistDir "tmp") $mod.Id
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
        }
        Export-Package $pkg $target
        Write-Host "Bereitgestellt: $target ($($pkg.Count) Dateien)" -ForegroundColor Green
        Write-Host ""
    }
    Write-Host "Archivieren uebersprungen (-NoArchive)"
    Write-Host ""
    Write-Host "=== FERTIG ===" -ForegroundColor Green
    Write-Host ""
    return
}

# -------------------------------------------------
# BUILD / UPDATE
# -------------------------------------------------
New-Item -Path $DistDir   -ItemType Directory -Force | Out-Null
New-Item -Path $BackupDir -ItemType Directory -Force | Out-Null

$Rollback   = New-Object System.Collections.ArrayList
$ZipWritten = $false

try {
    # ---------- Version ----------
    foreach ($mod in $Mods) {
        $v = $mod.Version
        if ($Update) { $v = Get-NextVersion $v $mod.Id $true }
        while (Test-DistZip $mod.Id $v) {
            Write-Host "$($mod.Id) $v existiert bereits in dist." -ForegroundColor Yellow
            $v = Get-NextVersion $v $mod.Id $false
        }
        $mod.NewVersion = $v

        # Sicherung: ein Update MUSS die mittlere Stelle erhoehen und den Hotfix auf 00 setzen (1.03.00 -> 1.04.00)
        if ($Update) {
            $o = Split-ModVersion $mod.Version $mod.Id
            $n = Split-ModVersion $mod.NewVersion $mod.Id
            if ([long]$n[$n.Count - 2] -ne [long]$o[$o.Count - 2] + 1) {
                throw "Update-Fehler: $($mod.Version) -> $($mod.NewVersion) erhoeht nicht x.01.xx - abgebrochen."
            }
        }

        if ($mod.NewVersion -ne $mod.Version) {
            # nur den Versionswert ersetzen - Formatierung der info.json bleibt erhalten
            $rx = New-Object System.Text.RegularExpressions.Regex('("Version"\s*:\s*")' + [regex]::Escape($mod.Version) + '"')
            if (-not $rx.IsMatch($mod.Raw)) { throw "Version in $(Get-RelPath $mod.InfoPath) konnte nicht ersetzt werden." }
            $mod.Raw = $rx.Replace($mod.Raw, ('${1}' + $mod.NewVersion + '"'), 1)
        }
        if ($mod.NewVersion -ne $mod.Version -or $mod.HadBom) {
            [void]$Rollback.Add(@{ Path = $mod.InfoPath; Bytes = [System.IO.File]::ReadAllBytes($mod.InfoPath) })
            Write-TextNoBom $mod.InfoPath $mod.Raw
        }

        Write-Host "Mod-ID:  $($mod.Id)"
        if ($mod.NewVersion -ne $mod.Version) {
            $kind = if ($Update) { "Update" } else { "Build" }
            Write-Host "Version: $($mod.Version) -> $($mod.NewVersion) ($kind)" -ForegroundColor Yellow
        }
        else {
            Write-Host "Version: $($mod.Version)"
        }
    }
    Write-Host ""

    # ---------- Build (nach der Versionsaenderung, damit auch die Kopie im Mods-Ordner die neue Version traegt) ----------
    if (-not $NoBuild) {
        $slns = @(Get-ChildItem -LiteralPath $Root -File | Where-Object { $_.Extension -in @(".sln", ".slnx") })
        if ($slns.Count -gt 0) {
            $sln = $slns | Where-Object { $_.BaseName -ieq $Mods[0].Id } | Select-Object -First 1
            if (-not $sln) { $sln = $slns[0] }
            [void](Invoke-DotnetBuild $sln.FullName)
        }
        else {
            foreach ($p in $AllCsproj) { [void](Invoke-DotnetBuild $p.Path) }
        }
    }

    # ---------- DLLs pruefen + Paketinhalt (alles vor dem ersten ZIP, damit Fehler frueh auffallen) ----------
    foreach ($mod in $Mods) { Resolve-ModDlls $mod }
    foreach ($mod in $Mods) { $mod.Package = Get-ModPackage $mod }

    # ---------- ZIP (dist) ----------
    foreach ($mod in $Mods) {
        $mod.ZipName = "$($mod.Id)_v$($mod.NewVersion).zip"
        $prefix = if ($ZipWithModFolder) { "$($mod.Id)/" } else { "" }
        $entries = @(foreach ($e in $mod.Package.Values) { @{ Name = $prefix + $e.Name; Path = $e.Path; Bytes = $e.Bytes; Time = $e.Time } })
        [void](Write-Zip (Join-Path $DistDir $mod.ZipName) $entries)
        $ZipWritten = $true
        Write-Host "ZIP erstellt: dist\$($mod.ZipName) ($($entries.Count) Dateien)" -ForegroundColor Green
    }
}
catch {
    if (-not $ZipWritten -and $Rollback.Count -gt 0) {
        foreach ($r in $Rollback) { [System.IO.File]::WriteAllBytes($r.Path, $r.Bytes) }
        Write-Host "Fehler - info.json wieder auf den alten Stand gesetzt." -ForegroundColor Red
    }
    throw
}

# ---------- repository.json (nur bei Update - Builds sind interne Testversionen) ----------
foreach ($mod in $Mods) {
    if (-not $Update) { continue }
    try { Update-Repository $mod }
    catch { Write-Host "WARNUNG: repository.json ($($mod.Id)) nicht aktualisiert: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ---------- Source-Backup: kompletter Projektordner mit Ordnerstruktur ----------
try {
    $tag  = "$($Mods[0].Id)_v$($Mods[0].NewVersion)"
    $ts   = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
    $bak  = Join-Path $BackupDir "${tag}_$ts.zip"
    $top  = Split-Path $Root -Leaf
    $skipPrefixes = @(($DistDir.TrimEnd('\', '/') + $Sep), ($BackupDir.TrimEnd('\', '/') + $Sep))
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($f in @(Get-TreeFiles -Dir $Root -SkipTop $BackupExcludeTop -SkipAny $BackupExcludeAny)) {
        $skip = $false
        foreach ($s in $skipPrefixes) { if ($f.FullName.StartsWith($s, 'OrdinalIgnoreCase')) { $skip = $true; break } }
        if ($skip) { continue }
        $rel = $f.FullName.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
        $entries.Add(@{ Name = "$top/$rel"; Path = $f.FullName; Bytes = $null; Time = $f.LastWriteTime })
    }
    $skipped = Write-Zip $bak $entries -SkipUnreadable
    Write-Host "Source-Backup erstellt: backup\$(Split-Path $bak -Leaf) ($($entries.Count - $skipped) Dateien)" -ForegroundColor Green
}
catch {
    Write-Host "WARNUNG: Source-Backup fehlgeschlagen: $($_.Exception.Message)" -ForegroundColor Yellow
}

# ---------- In den Mods-Ordner installieren (nur wo die Mod schon liegt, oder mit -Install) ----------
if (-not $NoInstall) {
    $dv = Find-DvDir
    if (-not $dv) {
        Write-Host "Hinweis: Derail Valley nicht gefunden - nicht installiert (DV_INSTALL_DIR setzen)." -ForegroundColor Yellow
    }
    else {
        foreach ($mod in $Mods) {
            $target = $null
            foreach ($d in @("Mods", "Mods.inactive")) {
                $t = Join-Path (Join-Path $dv $d) $mod.Id
                if (Test-Path -LiteralPath $t -PathType Container) { $target = $t; break }
            }
            if (-not $target -and $Install) { $target = Join-Path (Join-Path $dv "Mods") $mod.Id }
            if (-not $target) {
                Write-Host "Hinweis: $($mod.Id) liegt nicht im Mods-Ordner - nicht installiert (-Install erzwingt es)." -ForegroundColor DarkGray
                continue
            }
            try {
                # Settings.xml und andere vorhandene Dateien bleiben erhalten
                Export-Package $mod.Package $target
                Write-Host "Installiert nach: $target" -ForegroundColor Green
            }
            catch {
                Write-Host "WARNUNG: Installation nach $target fehlgeschlagen (Spiel offen?): $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }
}

Write-Host ""
Write-Host "=== FERTIG ===" -ForegroundColor Green
foreach ($mod in $Mods) { Write-Host "  dist\$($mod.ZipName)" }
Write-Host ""
Write-Host ""
