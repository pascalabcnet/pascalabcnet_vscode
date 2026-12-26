# Собирает bundle fullline/ для VSIX из репозитория плагина
# (pascalabcnet/pascalabcnet_full_line_completion): dll LSP-плагина копируется в
# каталог установки при включении ИИ-дополнения (см. src/fullline.ts), setup-тул
# запускается прямо из бандла. Запускать перед scripts/build-vsix.ps1.
#
# Репозиторий плагина ищется в таком порядке:
#   1) явный -PluginRepoRoot (в том числе локальный соседний каталог);
#   2) автоматический клон в .build\fullline-plugin на уровне -PluginRepoRef
#      (см. scripts/fullline-plugin.ref) — сборка VSIX не требует ручной
#      подготовки и работает у любого, у кого есть доступ к организации.
[CmdletBinding()]
param(
    [string]$PluginRepoRoot,
    [string]$PluginRepoRef,
    [string]$PluginRepoUrl = 'https://github.com/pascalabcnet/pascalabcnet_full_line_completion',
    [string]$Configuration = 'Release'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repositoryRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$bundleDir = Join-Path $repositoryRoot 'fullline'

$managedClone = $false
if ([string]::IsNullOrWhiteSpace($PluginRepoRoot)) {
    $PluginRepoRoot = Join-Path $repositoryRoot '.build\fullline-plugin'
}
$PluginRepoRoot = [System.IO.Path]::GetFullPath($PluginRepoRoot)

# Managed clone: the script owns clone/checkout/submodule updates for the
# .build\fullline-plugin location (any other path is user-managed).
$managedClone = $PluginRepoRoot -eq
    [System.IO.Path]::GetFullPath((Join-Path $repositoryRoot '.build\fullline-plugin'))

if ([string]::IsNullOrWhiteSpace($PluginRepoRef)) {
    $refFile = Join-Path $PSScriptRoot 'fullline-plugin.ref'
    $PluginRepoRef = if (Test-Path -LiteralPath $refFile -PathType Leaf) {
        (Get-Content -LiteralPath $refFile | Select-Object -First 1).Trim()
    } else {
        'master'
    }
    if ([string]::IsNullOrWhiteSpace($PluginRepoRef)) {
        $PluginRepoRef = 'master'
    }
}

if ($managedClone) {
    if (-not (Test-Path -LiteralPath (Join-Path $PluginRepoRoot '.git'))) {
        Write-Host "=== Cloning full line completion plugin repository ($PluginRepoRef) ==="
        & git clone $PluginRepoUrl $PluginRepoRoot
        if ($LASTEXITCODE -ne 0) {
            throw "git clone of $PluginRepoUrl failed with exit code $LASTEXITCODE."
        }
    }
    Push-Location $PluginRepoRoot
    try {
        & git fetch origin
        if ($LASTEXITCODE -ne 0) {
            throw "git fetch failed with exit code $LASTEXITCODE."
        }
        & git checkout $PluginRepoRef
        if ($LASTEXITCODE -ne 0) {
            throw "git checkout $PluginRepoRef failed with exit code $LASTEXITCODE."
        }
        # Сборка ссылается на контракты из сабмодуля pascalabcnet.
        & git submodule update --init
        if ($LASTEXITCODE -ne 0) {
            throw "git submodule update failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

$pluginProject = Join-Path $PluginRepoRoot 'src\FullLineCompletionLspPlugin\FullLineCompletionLspPlugin.csproj'
$setupProject = Join-Path $PluginRepoRoot 'src\FullLineCompletionSetup\FullLineCompletionSetup.csproj'
foreach ($project in @($pluginProject, $setupProject)) {
    if (-not (Test-Path -LiteralPath $project -PathType Leaf)) {
        throw "Plugin repo project was not found: $project (pass -PluginRepoRoot)"
    }
}

# Контракты в сабмодуле pascalabcnet — dual-target проекты (net472;net10.0), и
# без глобальных свойств ниже Directory.Build.props сворачивает их в net472:
# отсюда NU1702 и ссылки на legacy-сборку. Набор свойств повторяет
# канонический вызов сборки основной репы (см. build-pitfalls).
$buildProperties = @('-p:TargetFramework=net10.0', '-p:PABCNET_LEGACY_ONLY=false', '-m:1')

Write-Host '=== Restoring full line completion projects ==='
& dotnet restore $pluginProject -p:PABCNET_LEGACY_ONLY=false --force
if ($LASTEXITCODE -ne 0) {
    throw "Restore failed with exit code $LASTEXITCODE."
}

Write-Host '=== Building full line completion plugin and setup ==='
& dotnet build $pluginProject -c $Configuration --nologo -v minimal @buildProperties
if ($LASTEXITCODE -ne 0) {
    throw "Plugin build failed with exit code $LASTEXITCODE."
}
& dotnet build $setupProject -c $Configuration --nologo -v minimal @buildProperties
if ($LASTEXITCODE -ne 0) {
    throw "Setup build failed with exit code $LASTEXITCODE."
}

$pluginBin = Join-Path $PluginRepoRoot "src\FullLineCompletionLspPlugin\bin\$Configuration\net10.0"
$setupBin = Join-Path $PluginRepoRoot "src\FullLineCompletionSetup\bin\$Configuration\net10.0"

if (Test-Path -LiteralPath $bundleDir) {
    Remove-Item -LiteralPath $bundleDir -Recurse -Force
}
New-Item -ItemType Directory -Path $bundleDir | Out-Null

# Only the plugin assembly and its private runtime dependencies are deployed:
# contract assemblies bind to the language server's own copies at runtime
# (host-first resolution). TreeSitter is not provided by the host, so its
# managed assembly, deps.json (AssemblyDependencyResolver reads it) and native
# libraries from runtimes/<rid>/native go with the plugin.
$requiredPluginFiles = @(
    'FullLineCompletionLspPlugin.dll',
    'FullLineCompletionLspPlugin.deps.json',
    'PascalABCNet.TreeSitter.dll')
foreach ($file in $requiredPluginFiles) {
    $source = Join-Path $pluginBin $file
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Expected plugin output was not found: $source"
    }
    Copy-Item -LiteralPath $source -Destination $bundleDir
}
Copy-Item -LiteralPath (Join-Path $pluginBin 'FullLineCompletionLspPlugin.pdb') `
    -Destination $bundleDir -ErrorAction SilentlyContinue
$runtimesSource = Join-Path $pluginBin 'runtimes'
if (-not (Test-Path -LiteralPath $runtimesSource -PathType Container)) {
    throw "Expected plugin runtimes directory was not found: $runtimesSource"
}
Copy-Item -LiteralPath $runtimesSource -Destination (Join-Path $bundleDir 'runtimes') -Recurse

# The setup tool is a framework-dependent console app: the dll needs its
# runtimeconfig (and deps) to run via `dotnet FullLineCompletionSetup.dll`.
foreach ($file in @(
        'FullLineCompletionSetup.dll',
        'FullLineCompletionSetup.runtimeconfig.json',
        'FullLineCompletionSetup.deps.json',
        'FullLineCompletionSetup.pdb')) {
    $source = Join-Path $setupBin $file
    if (Test-Path -LiteralPath $source) {
        Copy-Item -LiteralPath $source -Destination $bundleDir
    } elseif ($file -notlike '*.pdb') {
        throw "Expected setup output was not found: $source"
    }
}

Write-Host "Full line completion bundle staged in $bundleDir"
Get-ChildItem -LiteralPath $bundleDir | ForEach-Object { Write-Host "  $($_.Name)" }
