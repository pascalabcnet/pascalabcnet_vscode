[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RuntimePath,
    [Parameter(Mandatory)][string]$Destination,
    [string]$ManifestSha256 = '',
    [switch]$UseSharedLibrarySources
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = [IO.Path]::GetFullPath($RuntimePath).TrimEnd('\', '/')
$target = [IO.Path]::GetFullPath($Destination).TrimEnd('\', '/')
if ($target -eq $source -or $target.StartsWith($source + [IO.Path]::DirectorySeparatorChar,
    [StringComparison]::OrdinalIgnoreCase)) { throw 'Import destination must be outside the source kit.' }
if (Test-Path -LiteralPath $target) {
    if (@(Get-ChildItem -LiteralPath $target -Force).Count) { throw "Import destination must be empty: $target" }
}
$manifestPath = Join-Path $source 'net10-runtime.manifest.json'
$sourceHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
if ($ManifestSha256 -and $sourceHash -ne $ManifestSha256) { throw 'The source runtime manifest does not match the pinned SHA-256.' }
$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
# Upstream kits may declare standard library sources in the manifest while
# keeping the sources in LibSource (sourcesInLibSource = true). Those entries
# are validated against the shared LibSource copy instead of the kit itself.
$sourcesInLibSource = $false
if ($manifest.PSObject.Properties['sourcesInLibSource']) {
    $sourcesInLibSource = [bool]$manifest.sourcesInLibSource
}
$files = New-Object 'System.Collections.Generic.List[object]'
$listed = @{}
$sharedSourceHashes = @{}
function Add-KitFile([string]$RelativePath, [string]$ExpectedHash) {
    $relative = $RelativePath.Replace('\', '/')
    if ([IO.Path]::IsPathRooted($relative) -or $relative -match '(^|/)\.\.?(/|$)|:|//|^/|/$' -or
        $relative -eq 'net10-runtime.manifest.json' -or $listed.ContainsKey($relative)) {
        throw "Invalid or duplicate runtime path: $RelativePath"
    }
    if ([IO.Path]::GetExtension($relative) -in @('.pdb', '.tmp', '.log', '.bak')) {
        throw "Development artifact declared in runtime manifest: $relative"
    }
    $inputPath = [IO.Path]::GetFullPath((Join-Path $source $relative))
    if (-not $inputPath.StartsWith($source + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase)) { throw "Path escapes source kit: $relative" }
    # Do not import files through symlinks or junctions, including parent directories.
    for ($entry = Get-Item -LiteralPath $inputPath -Force; $entry.FullName -ne $source; $entry = $entry.Parent) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked runtime path: $relative" }
        if ($entry -is [IO.FileInfo]) { $entry = $entry.Directory; if ($entry.FullName -eq $source) { break } }
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked runtime directory: $relative" }
    }
    $actual = (Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash
    if ($ExpectedHash -and $actual -ne $ExpectedHash) { throw "Runtime hash mismatch: $relative" }
    $listed[$relative] = $true
    $files.Add([ordered]@{ path = $relative; sha256 = $actual })
}
foreach ($file in $manifest.files) {
    if ($file.sha256 -notmatch '^[A-Fa-f0-9]{64}$') { throw "Invalid source hash: $($file.path)" }
    $normalized = $file.path.Replace('\', '/')
    if ($sourcesInLibSource -and $normalized -match '^(?:Lib|LibSource)/(.+\.(?:pas|pys|vb))$') {
        $sharedRelative = $Matches[1]
        if (-not $UseSharedLibrarySources) {
            throw "Runtime sources live in LibSource; -UseSharedLibrarySources is required: $normalized"
        }
        if ($sharedRelative -match '(^|/)\.\.?(/|$)|:|//|^/|/$' -or
            $sharedSourceHashes.ContainsKey($sharedRelative)) {
            throw "Invalid or duplicate runtime path: $($file.path)"
        }
        $sharedSourceHashes[$sharedRelative] = $file.sha256
        continue
    }
    Add-KitFile $file.path $file.sha256
}
foreach ($name in @('pabcnetc', 'pabcnetcclear', 'PABCCompilerController', 'PABCCompilerWorker', 'PascalABCNet.LanguageServer')) {
    foreach ($suffix in @('.dll', '.deps.json', '.runtimeconfig.json')) {
        if (-not $listed.ContainsKey($name + $suffix)) { throw "Runtime entry missing from manifest: $name$suffix" }
    }
}
foreach ($name in @('Compiler.dll', 'CodeCompletion.dll', 'PascalABCNet.LanguageServices.dll')) {
    if (-not $listed.ContainsKey($name)) { throw "Shared runtime library missing: $name" }
}
if (-not (@($listed.Keys | Where-Object { $_ -like 'Lng/*' }).Count)) { throw 'Runtime language resources are missing.' }
if (-not ($listed.ContainsKey('Lib/PABCSystem.pas') -or
    $listed.ContainsKey('LibSource/PABCSystem.pas') -or
    $sharedSourceHashes.ContainsKey('PABCSystem.pas'))) {
    throw 'Runtime standard library sources are missing.'
}
# Upstream exports prepared PCUs separately. Only caches corresponding to
# manifest-listed standard sources are accepted; unrelated files are ignored.
foreach ($file in @($manifest.files)) {
    $relative = $file.path.Replace('\', '/')
    if ($relative -match '^(Lib|LibSource)/(.+)\.pas$') {
        $pcu = 'Lib/' + $Matches[2] + '.pcu'
        if (-not $listed.ContainsKey($pcu) -and (Test-Path -LiteralPath (Join-Path $source $pcu) -PathType Leaf)) {
            if ((Get-Item -LiteralPath (Join-Path $source $pcu)).Length -eq 0) { throw "Empty standard PCU: $pcu" }
            Add-KitFile $pcu ''
        }
    }
}
foreach ($name in @('PABCSystem', 'PABCExtensions', '__RunMode', '__RedirectIOMode')) {
    if (-not $listed.ContainsKey("Lib/$name.pcu")) { throw "Prepared standard PCU missing: $name" }
}
if ($sharedSourceHashes.Count) {
    $sharedLibraryRoot = Join-Path (Split-Path -Parent $target) 'LibSource'
    foreach ($sharedRelative in @($sharedSourceHashes.Keys)) {
        $sharedPath = Join-Path $sharedLibraryRoot "Targets/net10/$sharedRelative"
        if (-not (Test-Path -LiteralPath $sharedPath -PathType Leaf)) {
            $sharedPath = Join-Path $sharedLibraryRoot $sharedRelative
        }
        if (-not (Test-Path -LiteralPath $sharedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $sharedPath -Algorithm SHA256).Hash -ne $sharedSourceHashes[$sharedRelative]) {
            throw "Shared source differs from the prepared .NET 10 runtime: $sharedRelative"
        }
    }
}
$packagedFiles = @(foreach ($file in $files) {
    if ($UseSharedLibrarySources -and $file.path -match '^(?:Lib|LibSource)/(.+\.(?:pas|pys|vb))$') {
        $relative = $Matches[1]
        $sharedRoot = Join-Path (Split-Path -Parent $target) 'LibSource'
        $sharedPath = Join-Path $sharedRoot "Targets/net10/$relative"
        if (-not (Test-Path -LiteralPath $sharedPath -PathType Leaf)) {
            $sharedPath = Join-Path $sharedRoot $relative
        }
        if (-not (Test-Path -LiteralPath $sharedPath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $sharedPath -Algorithm SHA256).Hash -ne $file.sha256) {
            throw "Shared source differs from the prepared .NET 10 runtime: $relative"
        }
        continue
    }

    $inputPath = Join-Path $source $file.path
    $outputPath = Join-Path $target $file.path
    New-Item -ItemType Directory -Path (Split-Path -Parent $outputPath) -Force | Out-Null
    Copy-Item -LiteralPath $inputPath -Destination $outputPath
    if ((Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash -ne $file.sha256) {
        throw "Runtime changed while copying: $($file.path)"
    }
    $file
})
if ($UseSharedLibrarySources) {
    $configurationPath = Join-Path $target 'LibraryPaths.ini'
    if ($listed.ContainsKey('LibraryPaths.ini')) {
        throw 'The source kit already declares LibraryPaths.ini.'
    }
    [IO.File]::WriteAllLines($configurationPath, @('SourceDirectory=../LibSource', 'NavigationSourcesOnly=true'))
    $packagedFiles += [ordered]@{
        path = 'LibraryPaths.ini'
        sha256 = (Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256).Hash
    }
}
[ordered]@{
    configuration = $manifest.configuration
    sourceManifestSha256 = $sourceHash
    files = $packagedFiles
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $target 'net10-runtime.manifest.json') -Encoding UTF8
Write-Host "Imported unified .NET 10 kit: $($packagedFiles.Count) files; source manifest SHA-256 $sourceHash"
