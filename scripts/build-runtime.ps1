[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repositoryRoot = [System.IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..')
)
$PascalABCSourcePath = Join-Path $repositoryRoot 'externals\pascalabcnet'
if (-not (Test-Path -LiteralPath (Join-Path $PascalABCSourcePath 'Net10Runtime.slnx'))) {
    & git -C $repositoryRoot submodule update --init -- externals/pascalabcnet
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the pinned PascalABC.NET submodule.' }
}
$pinned = ((& git -C $repositoryRoot ls-files --stage -- externals/pascalabcnet) -split '\s+')[1]
$actual = & git -C $PascalABCSourcePath rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $pinned -ne $actual) { throw 'PascalABC.NET checkout does not match the pinned submodule commit.' }
& git -C $PascalABCSourcePath diff --quiet HEAD --
if ($LASTEXITCODE -ne 0) { throw 'Pinned PascalABC.NET sources have local changes.' }
$PascalABCSourcePath = [System.IO.Path]::GetFullPath($PascalABCSourcePath)

$pascalABCRuntimeRoot = Join-Path $PascalABCSourcePath 'bin'
$compilerHostBuildScript = Join-Path $PascalABCSourcePath `
    'scripts\build-compiler-host.ps1'
$buildRoot = Join-Path $repositoryRoot '.build'
$hostBuildRoot = Join-Path $buildRoot 'compiler-host'
$nextBinRoot = Join-Path $buildRoot 'bin-next'
$backupBinRoot = Join-Path $buildRoot 'bin-backup'
$outputBinRoot = Join-Path $repositoryRoot 'bin'
$compilerPath = Join-Path $pascalABCRuntimeRoot 'pabcnetcclear.exe'
$standardModulesCompilerPath = Join-Path $pascalABCRuntimeRoot 'pabcnetc.exe'

$excludedStandardModules = @(
    'ABCHouse',
    'ABCSprites',
    'Arrays',
    'BBCMicrobit',
    'BlockFileOfT',
    'ClientServer',
    'Collections',
    'Core',
    'Events',
    'MPI',
    'Oberon00System',
    'OpenCL',
    'OpenCLABC',
    'OpenGL',
    'OpenGLABC',
    'PointRect',
    'VCL'
)

$compilerCoreDlls = @(
    'Compiler.dll',
    'CompilerTools.dll',
    'CodeCompletionContracts.dll',
    'Errors.dll',
    'LambdaAnySynToSemConverter.dll',
    'LanguageContracts.dll',
    'LanguageIntegrator.dll',
    'Localization.dll',
    'NETGenerator.dll',
    'OptimizerConversion.dll',
    'PABCCoreUtils.dll',
    'ParserContracts.dll',
    'ParserTools.dll',
    'PascalABCLanguageInfo.dll',
    'PascalABCParser.dll',
    'SemanticTree.dll',
    'StringConstants.dll',
    'SyntaxTree.dll',
    'SyntaxTreeConverters.dll',
    'SyntaxVisitors.dll',
    'TreeConverter.dll'
)

$legacyCompilerDlls = @($compilerCoreDlls)
$modernCompilerDlls = @($compilerCoreDlls)

$hostDependencies = @()

function Assert-FileExists {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Required file was not found: $Path"
    }
}

function Assert-DirectoryExists {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Required directory was not found: $Path"
    }
}

function Remove-BuildDirectory {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    $resolvedBuildRoot = [System.IO.Path]::GetFullPath($buildRoot).TrimEnd('\')
    $resolvedPath = [System.IO.Path]::GetFullPath($Path)
    $requiredPrefix = $resolvedBuildRoot + '\'

    if (-not $resolvedPath.StartsWith(
        $requiredPrefix,
        [System.StringComparison]::OrdinalIgnoreCase
    )) {
        throw "Refusing to remove a directory outside .build: $resolvedPath"
    }

    Remove-Item -LiteralPath $resolvedPath -Recurse -Force
}

function Copy-RequiredFile {
    param(
        [string]$Source,
        [string]$DestinationDirectory
    )

    Assert-FileExists $Source
    Copy-Item -LiteralPath $Source -Destination $DestinationDirectory
}

function Assert-OutputRuntimeNotInUse {
    if (-not (Test-Path -LiteralPath $outputBinRoot -PathType Container)) {
        return
    }

    $binPrefix = [System.IO.Path]::GetFullPath($outputBinRoot).TrimEnd('\') + '\'
    $runtimeProcesses = @(Get-Process `
        -Name 'PABCCompilerController', 'PABCCompilerWorker' `
        -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Path -and
            $_.Path.StartsWith(
                $binPrefix,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        })

    $modernRuntimeProcesses = @(Get-CimInstance Win32_Process `
        -Filter "Name = 'dotnet.exe'" `
        -ErrorAction SilentlyContinue |
        Where-Object {
            $_.CommandLine -and
            $_.CommandLine.IndexOf(
                $binPrefix,
                [System.StringComparison]::OrdinalIgnoreCase
            ) -ge 0
        })

    if ($runtimeProcesses.Count -eq 0 -and
        $modernRuntimeProcesses.Count -eq 0) {
        return
    }

    $processList = @(
        $runtimeProcesses |
            ForEach-Object { "$($_.ProcessName).exe (PID $($_.Id))" }
        $modernRuntimeProcesses |
            ForEach-Object { "dotnet.exe (PID $($_.ProcessId))" }
    )

    throw @"
The generated bin directory is currently in use by:
  $($processList -join "`n  ")

In VS Code run "PascalABC.NET: Restart Compiler" without compiling again,
or close the Extension Development Host, and then rerun this script.
"@
}

function Copy-PascalLibraryArtifacts {
    param(
        [string]$SourceRoot,
        [string]$DestinationRoot,
        [ValidateSet('.pas', '.pys', '.vb', '.pcu')][string[]]$Extensions,
        [switch]$SharedSources
    )

    Assert-DirectoryExists $SourceRoot
    New-Item -ItemType Directory -Path $DestinationRoot -Force | Out-Null

    $sourcePrefix = [System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\') + '\'
    $sourceFiles = @(Get-ChildItem -LiteralPath $SourceRoot -Recurse -File |
        Where-Object {
            $_.Extension -in $Extensions -and
            ($SharedSources -or $_.BaseName -notin $excludedStandardModules)
        })

    if ($sourceFiles.Count -eq 0) {
        throw "No library files ($($Extensions -join ', ')) were found in: $SourceRoot"
    }

    foreach ($sourceFile in $sourceFiles) {
        $relativePath = $sourceFile.FullName.Substring($sourcePrefix.Length)
        $targetPath = Join-Path $DestinationRoot $relativePath
        $targetDirectory = Split-Path -Parent $targetPath

        if (-not (Test-Path -LiteralPath $targetDirectory)) {
            New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
        }

        Copy-Item -LiteralPath $sourceFile.FullName -Destination $targetPath
    }

    Write-Host "Copied $($sourceFiles.Count) library files ($($Extensions -join ', '))."
}

function Copy-LanguageResources {
    param([string]$SourceRoot, [string]$DestinationRoot)

    New-Item -ItemType Directory -Path $DestinationRoot | Out-Null
    foreach ($languageName in @('Eng', 'Rus')) {
        $sourceLanguageRoot = Join-Path $SourceRoot $languageName
        Assert-DirectoryExists $sourceLanguageRoot
        Copy-Item -LiteralPath $sourceLanguageRoot `
            -Destination $DestinationRoot -Recurse
    }
}

function Copy-HostOutput {
    param(
        [string]$SourceRoot,
        [string]$DestinationRoot,
        [string[]]$Suffixes,
        [switch]$PreserveExisting
    )

    $sourcePrefix = [System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\') + '\'
    foreach ($sourceFile in Get-ChildItem -LiteralPath $SourceRoot -Recurse -File) {
        $matched = $false
        foreach ($suffix in $Suffixes) {
            if ($sourceFile.Name.EndsWith(
                $suffix,
                [System.StringComparison]::OrdinalIgnoreCase
            )) {
                $matched = $true
                break
            }
        }
        if (-not $matched -or $sourceFile.Extension -ieq '.pdb') {
            continue
        }

        $relativePath = $sourceFile.FullName.Substring($sourcePrefix.Length)
        $targetPath = Join-Path $DestinationRoot $relativePath
        if ($PreserveExisting -and
            (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
            continue
        }

        $targetDirectory = Split-Path -Parent $targetPath
        New-Item -ItemType Directory -Path $targetDirectory -Force | Out-Null
        Copy-Item -LiteralPath $sourceFile.FullName -Destination $targetPath -Force
    }
}

function Invoke-PascalABCBuild {
    Write-Host 'Building .NET Framework compiler from main PascalABC.NET...'
    Push-Location $PascalABCSourcePath
    try {
        & dotnet build -c Release --no-incremental --disable-build-servers `
            -m:1 -p:BuildInParallel=false --nologo -v:minimal `
            pabcnetc.sln -p:PABCNET_LEGACY_ONLY=true
        if ($LASTEXITCODE -ne 0) {
            throw "PascalABC.NET build failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

function Invoke-StandardModulesBuild {
    $generatorRoot = Join-Path $PascalABCSourcePath 'ReleaseGenerators'
    $generatorSource = Join-Path $generatorRoot 'RebuildStandartModules.pas'
    $libraryRoot = Join-Path $pascalABCRuntimeRoot 'Lib'
    Assert-FileExists $standardModulesCompilerPath
    Assert-FileExists $compilerPath
    Assert-FileExists $generatorSource

    Write-Host '=== Rebuilding standard library PCUs for .NET Framework 4.7.2 ==='
    Push-Location $generatorRoot
    try {
        if ([Console]::IsOutputRedirected) {
            Get-ChildItem -LiteralPath $libraryRoot -Recurse -File -Filter '*.pcu' |
                Remove-Item -Force
            & $compilerPath 'RebuildStandartModules.pas'
        }
        else {
            & $standardModulesCompilerPath 'RebuildStandartModules.pas' '/rebuild'
        }
        if ($LASTEXITCODE -ne 0) {
            throw "Standard module build failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }
}

function Read-ControllerResponse {
    param(
        [System.Diagnostics.Process]$Process,
        [int]$TimeoutSeconds = 20
    )

    $readTask = $Process.StandardOutput.ReadLineAsync()

    if (-not $readTask.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
        throw "PABCCompilerController did not respond within $TimeoutSeconds seconds."
    }

    if ($null -eq $readTask.Result) {
        $errorText = $Process.StandardError.ReadToEnd()
        throw "PABCCompilerController closed stdout unexpectedly.`n$errorText"
    }

    return $readTask.Result | ConvertFrom-Json
}

function Write-ControllerRequest {
    param(
        [System.Diagnostics.Process]$Process,
        [string]$Request
    )

    $requestBytes = [System.Text.Encoding]::UTF8.GetBytes($Request + "`n")
    $Process.StandardInput.BaseStream.Write(
        $requestBytes,
        0,
        $requestBytes.Length
    )
    $Process.StandardInput.BaseStream.Flush()
}

function Test-CompilerRuntime {
    param(
        [string]$RuntimeRoot,
        [ValidateSet('net-framework', 'net10')]
        [string]$Target
    )

    Write-Host "Running $Target controller smoke test..."
    $sampleDirectory = Join-Path $buildRoot 'папка с пробелами'
    New-Item -ItemType Directory -Path $sampleDirectory -Force | Out-Null
    $samplePath = Join-Path $sampleDirectory 'Часы.pas'
    $inputPath = Join-Path $sampleDirectory 'input.txt'
    'runtime smoke test' | Set-Content -LiteralPath $inputPath -Encoding UTF8
    @(
        'begin'
        "  Println(ReadAllText('input.txt'));"
        'end.'
    ) | Set-Content -LiteralPath $samplePath -Encoding UTF8

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    if ($Target -eq 'net-framework') {
        $startInfo.FileName = Join-Path $RuntimeRoot 'PABCCompilerController.exe'
    }
    else {
        $startInfo.FileName = 'dotnet'
        $controllerPath = Join-Path $RuntimeRoot 'PABCCompilerController.dll'
        $startInfo.Arguments = '"' + $controllerPath + '"'
    }
    $startInfo.WorkingDirectory = $RuntimeRoot
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) {
            throw 'Could not start PABCCompilerController.'
        }

        $pingRequest = @{ id = 1; command = 'ping' } | ConvertTo-Json -Compress
        Write-ControllerRequest $process $pingRequest
        $pingResponse = Read-ControllerResponse $process

        if (-not $pingResponse.success -or $pingResponse.result -ne 'PONG') {
            throw "Controller ping failed: $($pingResponse | ConvertTo-Json -Compress)"
        }

        $outputDirectory = Join-Path $sampleDirectory 'output'
        $compileRequest = @{
            id = 2
            command = 'compile'
            fileName = $samplePath
            outputDirectory = $outputDirectory
        } | ConvertTo-Json -Compress
        Write-ControllerRequest $process $compileRequest
        $compileResponse = Read-ControllerResponse $process 40

        if (-not $compileResponse.success) {
            throw "Controller compile test failed: $($compileResponse | ConvertTo-Json -Compress)"
        }
        if ($compileResponse.fileName -cne $samplePath) {
            throw "Controller changed the Unicode source path: $($compileResponse.fileName)"
        }

        $sourceOutputPath = [System.IO.Path]::ChangeExtension($samplePath, '.exe')
        if (Test-Path -LiteralPath $sourceOutputPath) {
            throw "Controller left an output file beside the source: $sourceOutputPath"
        }

        $outputPath = Join-Path $outputDirectory (
            [System.IO.Path]::GetFileNameWithoutExtension($samplePath) + '.exe'
        )
        Assert-FileExists $outputPath
        Push-Location $sampleDirectory
        try {
            if ($Target -eq 'net10') {
                $programOutput = & dotnet $outputPath
            }
            else {
                $programOutput = & $outputPath
            }

            if ($LASTEXITCODE -ne 0 -or
                $programOutput -notcontains 'runtime smoke test') {
                throw "$Target compiled program did not read input.txt from the source directory."
            }
        }
        finally {
            Pop-Location
        }

        $shutdownRequest = @{ id = 3; command = 'shutdown' } |
            ConvertTo-Json -Compress
        Write-ControllerRequest $process $shutdownRequest
        $shutdownResponse = Read-ControllerResponse $process

        if (-not $shutdownResponse.success) {
            throw "Controller shutdown failed: $($shutdownResponse | ConvertTo-Json -Compress)"
        }

        if (-not $process.WaitForExit(10000)) {
            throw 'PABCCompilerController did not exit after shutdown.'
        }
    }
    finally {
        if (-not $process.HasExited) {
            $process.Kill()
            $process.WaitForExit()
        }

        $process.Dispose()
        Remove-BuildDirectory $sampleDirectory
    }

    Write-Host "$Target controller smoke test passed."
}

function Assert-RuntimeLayout {
    param(
        [string]$RuntimeRoot,
        [ValidateSet('net-framework', 'net10')]
        [string]$Target
    )

    if ($Target -eq 'net-framework') {
        $requiredRootFiles = @($legacyCompilerDlls) + @($hostDependencies) + @(
            'PABCCompilerController.exe'
            'PABCCompilerController.exe.config'
            'PABCCompilerWorker.exe'
            'PABCCompilerWorker.exe.config'
            'LibraryPaths.ini'
        )
        $allowedRootExtensions = @('.dll', '.exe', '.config')
        $expectedExecutables = @(
            'PABCCompilerController.exe',
            'PABCCompilerWorker.exe'
        )
    }
    else {
        $requiredRootFiles = @($modernCompilerDlls) + @(
            'PABCCompilerController.dll'
            'PABCCompilerController.deps.json'
            'PABCCompilerController.runtimeconfig.json'
            'PABCCompilerWorker.dll'
            'PABCCompilerWorker.deps.json'
            'PABCCompilerWorker.runtimeconfig.json'
        )
        $allowedRootExtensions = @('.dll', '.json')
        $expectedExecutables = @()
    }

    foreach ($fileName in $requiredRootFiles) {
        Assert-FileExists (Join-Path $RuntimeRoot $fileName)
    }

    $unexpectedRootFiles = @(Get-ChildItem -LiteralPath $RuntimeRoot -File |
        Where-Object { $_.Extension -notin $allowedRootExtensions -and $_.Name -ne 'LibraryPaths.ini' })
    if ($unexpectedRootFiles.Count -ne 0) {
        throw "Unexpected files in bin root: $($unexpectedRootFiles.Name -join ', ')"
    }

    $rootExecutables = @(Get-ChildItem -LiteralPath $RuntimeRoot -File -Filter '*.exe' |
        Select-Object -ExpandProperty Name | Sort-Object)
    if (($rootExecutables -join '|') -ne ($expectedExecutables -join '|')) {
        throw "Unexpected executable set: $($rootExecutables -join ', ')"
    }

    $libraryRoot = Join-Path $RuntimeRoot 'Lib'
    Assert-DirectoryExists $libraryRoot
    $unexpectedLibraryFiles = @(Get-ChildItem -LiteralPath $libraryRoot -Recurse -File |
        Where-Object {
            $_.Extension -ne '.pcu' -and
            $_.Name -ine 'turtle.png'
        })
    if ($unexpectedLibraryFiles.Count -ne 0) {
        throw "Unexpected files in Lib: $($unexpectedLibraryFiles.FullName -join ', ')"
    }
    Assert-FileExists (Join-Path $libraryRoot 'turtle.png')

    $compiledUnits = @(Get-ChildItem -LiteralPath $libraryRoot -Recurse -File `
        -Filter '*.pcu')
    if ($compiledUnits.Count -eq 0) {
        throw 'No compiled Pascal units were included in the runtime.'
    }
    foreach ($excludedModule in $excludedStandardModules) {
        foreach ($extension in @('.pas', '.pcu')) {
            $excludedPath = Join-Path $libraryRoot ($excludedModule + $extension)
            if (Test-Path -LiteralPath $excludedPath) {
                throw "Excluded standard module was included: $excludedPath"
            }
        }
    }

    $languageRoot = Join-Path $RuntimeRoot 'Lng'
    Assert-DirectoryExists $languageRoot
    $languageNames = @(Get-ChildItem -LiteralPath $languageRoot -Directory |
        Select-Object -ExpandProperty Name | Sort-Object)
    if (($languageNames -join '|') -ne 'Eng|Rus') {
        throw "Unexpected language directories: $($languageNames -join ', ')"
    }
}

Write-Host "PascalABC.NET source: $PascalABCSourcePath"
Assert-DirectoryExists $PascalABCSourcePath
Assert-FileExists (Join-Path $PascalABCSourcePath 'pabcnetc.sln')
Assert-FileExists $compilerHostBuildScript
Assert-FileExists (Join-Path $PascalABCSourcePath `
    'PascalABCNet.CompilerController\PascalABCNet.CompilerController.csproj')
Assert-FileExists (Join-Path $PascalABCSourcePath `
    'PascalABCNet.CompilerWorker\PascalABCNet.CompilerWorker.csproj')
Assert-DirectoryExists (Join-Path $pascalABCRuntimeRoot 'Lib')
Assert-DirectoryExists (Join-Path $pascalABCRuntimeRoot 'Lng\Eng')
Assert-DirectoryExists (Join-Path $pascalABCRuntimeRoot 'Lng\Rus')
Assert-OutputRuntimeNotInUse

# Both targets use this exact checkout. Never consume an older bin-net10.
& (Join-Path $PascalABCSourcePath 'scripts\build-net10-runtime.ps1') -Configuration Release
Write-Host '=== Rebuilding standard library PCUs for .NET 10 ==='
& (Join-Path $PascalABCSourcePath 'scripts\rebuild-net10-standard-units.ps1') -Configuration Release -SkipBuild
$Net10RuntimePath = Join-Path $PascalABCSourcePath 'bin-net10'

New-Item -ItemType Directory -Path $buildRoot -Force | Out-Null
Remove-BuildDirectory $hostBuildRoot
Remove-BuildDirectory $nextBinRoot
Remove-BuildDirectory $backupBinRoot
New-Item -ItemType Directory -Path $hostBuildRoot | Out-Null
New-Item -ItemType Directory -Path $nextBinRoot | Out-Null

$legacyRuntimeRoot = Join-Path $nextBinRoot 'net-framework'
$modernRuntimeRoot = Join-Path $nextBinRoot 'net10'
New-Item -ItemType Directory -Path $legacyRuntimeRoot | Out-Null
New-Item -ItemType Directory -Path $modernRuntimeRoot | Out-Null

$librarySourceRoot = Join-Path $PascalABCSourcePath 'LibSource'
$sharedLibrarySourceRoot = Join-Path $nextBinRoot 'LibSource'
Copy-PascalLibraryArtifacts $librarySourceRoot $sharedLibrarySourceRoot `
    -Extensions @('.pas', '.pys', '.vb') -SharedSources

& (Join-Path $PSScriptRoot 'import-net10-runtime.ps1') `
    -RuntimePath $Net10RuntimePath -Destination $modernRuntimeRoot -UseSharedLibrarySources

# Keep the existing Framework compiler, standard-unit and host build chain.
Invoke-PascalABCBuild
Invoke-StandardModulesBuild

$legacyHostBuildRoot = Join-Path $hostBuildRoot 'net-framework'

Write-Host 'Building .NET Framework compiler host from main PascalABC.NET...'
# The VSIX ships PCUs, not PABCRtl.dll. Stage the worker override without
# editing the pinned compiler checkout or changing the ordinary IDE build.
$workerSourcePath = Join-Path $PascalABCSourcePath 'PascalABCNet.CompilerWorker\Program.cs'
$workerSource = [IO.File]::ReadAllText($workerSourcePath)
$legacySwitch = 'UseDllForSystemUnits = true,'
if ([regex]::Matches($workerSource, [regex]::Escape($legacySwitch)).Count -ne 1) {
    throw 'The upstream worker changed; review its Framework system-unit setting.'
}
$stagedWorkerSource = Join-Path $hostBuildRoot 'FrameworkWorker.Program.cs'
[IO.File]::WriteAllText($stagedWorkerSource, $workerSource.Replace($legacySwitch, 'UseDllForSystemUnits = false,'))
$previousCustomTargets = $env:CustomAfterMicrosoftCommonTargets
$previousWorkerSource = $env:PabcVscodeFrameworkWorkerSource
try {
    $env:CustomAfterMicrosoftCommonTargets = Join-Path $PSScriptRoot 'framework-worker-pcu.targets'
    $env:PabcVscodeFrameworkWorkerSource = $stagedWorkerSource
    & $compilerHostBuildScript -OutputRoot $hostBuildRoot `
        -PascalABCSourcePath $PascalABCSourcePath -Target net-framework
    if ($LASTEXITCODE -ne 0) {
        throw "PascalABC.NET compiler-host build failed with exit code $LASTEXITCODE."
    }
}
finally {
    $env:CustomAfterMicrosoftCommonTargets = $previousCustomTargets
    $env:PabcVscodeFrameworkWorkerSource = $previousWorkerSource
}


Assert-FileExists $compilerPath
foreach ($dllName in $legacyCompilerDlls) {
    Assert-FileExists (Join-Path $pascalABCRuntimeRoot $dllName)
}

foreach ($dllName in $legacyCompilerDlls) {
    Copy-RequiredFile (Join-Path $pascalABCRuntimeRoot $dllName) `
        $legacyRuntimeRoot
}

Copy-HostOutput $legacyHostBuildRoot $legacyRuntimeRoot `
    @('.dll', '.exe', '.exe.config') -PreserveExisting

$legacyLibRoot = Join-Path $legacyRuntimeRoot 'Lib'
Copy-PascalLibraryArtifacts (Join-Path $pascalABCRuntimeRoot 'Lib') `
    $legacyLibRoot -Extensions '.pcu'
[IO.File]::WriteAllLines((Join-Path $legacyRuntimeRoot 'LibraryPaths.ini'),
    @('SourceDirectory=../LibSource', 'NavigationSourcesOnly=true'))
Copy-RequiredFile (Join-Path $pascalABCRuntimeRoot 'Lib\turtle.png') `
    $legacyLibRoot
Copy-LanguageResources (Join-Path $pascalABCRuntimeRoot 'Lng') `
    (Join-Path $legacyRuntimeRoot 'Lng')


Assert-RuntimeLayout $legacyRuntimeRoot 'net-framework'
& (Join-Path $PSScriptRoot 'verify-net10-runtime.ps1') -RuntimePath $modernRuntimeRoot
Test-CompilerRuntime $legacyRuntimeRoot 'net-framework'
Test-CompilerRuntime $modernRuntimeRoot 'net10'
Assert-OutputRuntimeNotInUse

if (Test-Path -LiteralPath $outputBinRoot) {
    Move-Item -LiteralPath $outputBinRoot -Destination $backupBinRoot
}

try {
    Move-Item -LiteralPath $nextBinRoot -Destination $outputBinRoot
}
catch {
    if (Test-Path -LiteralPath $backupBinRoot) {
        Move-Item -LiteralPath $backupBinRoot -Destination $outputBinRoot
    }
    throw
}

Remove-BuildDirectory $backupBinRoot
Remove-BuildDirectory $hostBuildRoot

if ((Test-Path -LiteralPath $buildRoot) -and
    -not (Get-ChildItem -LiteralPath $buildRoot -Force | Select-Object -First 1)) {
    Remove-Item -LiteralPath $buildRoot -Force
}

Write-Host "Runtime prepared successfully: $outputBinRoot"
