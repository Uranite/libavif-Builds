$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

foreach ($name in 'NAME', 'ARCH_FLAGS', 'PLATFORM_LABEL', 'BASE_OPT', 'LINK_OPT') {
    if (-not (Get-Item "env:$name" -ErrorAction SilentlyContinue).Value) {
        throw "missing required environment variable: $name"
    }
}

$env:CC = 'clang'
$env:CXX = 'clang++'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$sourceDir = Join-Path $repoRoot 'source'
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$workRoot = Join-Path $tempRoot 'libavif-pgo'
$work = Join-Path $workRoot $env:NAME
$genDir = Join-Path $work 'gen'
$useDir = Join-Path $work 'use'
$pgoDir = Join-Path $work 'pgo'
$profData = Join-Path $pgoDir 'default.profdata'
$outDir = Join-Path (Join-Path (Join-Path $workRoot 'out') $env:PLATFORM_LABEL) $env:NAME
$images = if ($env:PGO_IMAGES) { $env:PGO_IMAGES } else { Join-Path $workRoot 'images' }
$preset = '4'

function ConvertTo-CmakePath([string]$Path) {
    return $Path -replace '\\', '/'
}

$cmakeArgs = @(
    '-G', 'Ninja',
    '-S', (ConvertTo-CmakePath $sourceDir),
    '-DCMAKE_BUILD_TYPE=Release',
    '-DBUILD_SHARED_LIBS=OFF',
    "-DCMAKE_C_COMPILER=$env:CC",
    "-DCMAKE_CXX_COMPILER=$env:CXX",
    '-DAVIF_BUILD_APPS=ON',
    '-DAVIF_BUILD_EXAMPLES=OFF',
    '-DAVIF_BUILD_TESTS=OFF',
    '-DAVIF_CODEC_AOM=LOCAL',
    '-DAVIF_CODEC_DAV1D=LOCAL',
    '-DAVIF_CODEC_SVT=LOCAL',
    '-DAVIF_JPEG=LOCAL',
    '-DAVIF_ZLIBPNG=LOCAL',
    '-DAVIF_LIBYUV=LOCAL',
    '-DAVIF_LIBSHARPYUV=LOCAL',
    '-DAVIF_LIBXML2=LOCAL',
    '-DAVIF_ARGPARSE=LOCAL'
)

function Invoke-BuildStage {
    param([string]$Directory, [string]$CFlags, [string]$LdFlags, [string[]]$Targets)
    $cmakeDir = ConvertTo-CmakePath $Directory
    $env:CFLAGS = $CFlags
    $env:CXXFLAGS = $CFlags
    $env:LDFLAGS = $LdFlags
    cmake @cmakeArgs -B $cmakeDir `
        "-DCMAKE_C_FLAGS=$CFlags" `
        "-DCMAKE_CXX_FLAGS=$CFlags" `
        "-DCMAKE_EXE_LINKER_FLAGS=$LdFlags"
    if ($LASTEXITCODE -ne 0) { throw "cmake configure failed for $Directory" }
    ninja -C $cmakeDir @Targets
    if ($LASTEXITCODE -ne 0) { throw "build failed for $Directory" }
}

function Invoke-Probe {
    param([string]$Exe, [string[]]$Arguments = @())
    $previous = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        & $Exe @Arguments *> $null
        return [long]$LASTEXITCODE
    } finally {
        $PSNativeCommandUseErrorActionPreference = $previous
    }
}

function Test-Sigill([long]$Code) {
    if ($Code -eq 132 -or $Code -eq 4) { return $true }
    if ($Code -lt 0) { $Code += 4294967296 }
    return $Code -eq 3221225501
}

function Test-Toolchain {
    (Get-Command clang).Source
    $version = (clang --version | Select-Object -First 1)
    $version
    if ($version -notmatch 'clang version (\d+)') { throw "unexpected clang output: $version" }
    if ([int]$Matches[1] -lt 23) { throw "clang 23 or newer is required, found: $version" }
    llvm-profdata --version
    cmake --version | Select-Object -First 1
    ninja --version
    if (Get-Command nasm -ErrorAction SilentlyContinue) { nasm -v }
}

function Initialize-Images {
    $existing = @(Get-ChildItem -Path $images -Filter *.png -File -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) {
        Write-Host "using $($existing.Count) cached training images"
        return
    }
    Remove-Item -Recurse -Force $images -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $images | Out-Null
    $tmp = Join-Path $tempRoot ('kodak-' + [guid]::NewGuid().ToString('N'))
    git clone --depth 1 --filter=blob:none --sparse `
        https://github.com/MohamedBakrAli/Kodak-Lossless-True-Color-Image-Suite.git $tmp
    if ($LASTEXITCODE -ne 0) { throw 'git clone of the training images failed' }
    git -C $tmp sparse-checkout set PhotoCD_PCD0992
    if ($LASTEXITCODE -ne 0) { throw 'git sparse-checkout failed' }
    Copy-Item (Join-Path $tmp 'PhotoCD_PCD0992\*.png') $images
    Remove-Item -Recurse -Force $tmp
    Write-Host "fetched $((Get-ChildItem -Path $images -Filter *.png -File).Count) training images"
}

function Invoke-Training {
    $pngs = @(Get-ChildItem -Path $images -Filter *.png -File)
    if ($pngs.Count -eq 0) { throw "no PNG training images found in $images" }
    Remove-Item -Recurse -Force $pgoDir, (Join-Path $work 'train') -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $pgoDir, (Join-Path $work 'train') | Out-Null
    $env:LLVM_PROFILE_FILE = Join-Path $pgoDir '%p.profraw'
    Write-Host "profiling $($env:NAME) on $($pngs.Count) images with preset $preset"
    $previous = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        foreach ($png in $pngs) {
            $stem = Join-Path (Join-Path $work 'train') $png.BaseName
            $commands = @(
                @((Join-Path $genDir 'avifenc.exe'), '-c', 'svt', '-s', $preset, '-q', '60', '-y', '444', '-d', '10', $png.FullName, "$stem-svt-444.avif"),
                @((Join-Path $genDir 'avifenc.exe'), '-c', 'aom', '-s', '6', '-q', '60', '-y', '444', '-d', '10', $png.FullName, "$stem-aom-444.avif"),
                @((Join-Path $genDir 'avifdec.exe'), "$stem-svt-444.avif", "$stem-svt-444.png"),
                @((Join-Path $genDir 'avifdec.exe'), "$stem-aom-444.avif", "$stem-aom-444.png")
            )
            foreach ($cmd in $commands) {
                $exe = $cmd[0]
                $cmdArgs = @($cmd[1..($cmd.Count - 1)])
                & $exe @cmdArgs
                $rc = [long]$LASTEXITCODE
                if (Test-Sigill $rc) {
                    $script:VariantSkipped = $true
                    return
                }
                if ($rc -ne 0) { throw "$exe failed (exit $rc)" }
            }
        }
    } finally {
        $PSNativeCommandUseErrorActionPreference = $previous
    }
    Remove-Item Env:LLVM_PROFILE_FILE
    Remove-Item -Recurse -Force (Join-Path $work 'train')

    $maps = @(Get-ChildItem -Path $pgoDir -Filter *.profraw -File)
    if ($maps.Count -eq 0) { throw 'PGO training produced no profile data' }
    llvm-profdata merge --sparse -o $profData $maps.FullName
    if ($LASTEXITCODE -ne 0) { throw 'llvm-profdata merge failed' }
}

function Invoke-SmokeTest {
    $smoke = Join-Path $work 'smoke'
    New-Item -ItemType Directory -Force $smoke | Out-Null
    $img = (Get-ChildItem -Path $images -Filter *.png -File | Select-Object -First 1).FullName
    & (Join-Path $useDir 'avifenc.exe') -c svt -s 10 -q 60 $img (Join-Path $smoke 'smoke.avif')
    if ($LASTEXITCODE -ne 0) { throw 'smoke encode failed' }
    & (Join-Path $useDir 'avifdec.exe') (Join-Path $smoke 'smoke.avif') (Join-Path $smoke 'smoke.png')
    if ($LASTEXITCODE -ne 0) { throw 'smoke decode failed' }
    Remove-Item -Recurse -Force $smoke
}

function Export-Package {
    Remove-Item -Recurse -Force $outDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $outDir | Out-Null
    foreach ($exe in 'avifenc', 'avifdec', 'avifgainmaputil') {
        Copy-Item (Join-Path $useDir "$exe.exe") $outDir
    }
    $source = if ($env:SOURCE) { $env:SOURCE } else { 'unknown' }
    $aom = if ($env:AOM_PIN) { $env:AOM_PIN } else { 'unknown' }
    $svt = if ($env:SVT_PIN) { $env:SVT_PIN } else { 'unknown' }
    @(
        "variant: $($env:NAME)",
        "platform: $($env:PLATFORM_LABEL)",
        "source: $source",
        "aom: $aom",
        "svt: $svt",
        "arch_flags: $($env:ARCH_FLAGS)",
        "compiler: $((clang --version | Select-Object -First 1))"
    ) | Set-Content (Join-Path $outDir 'BUILD-INFO.txt')
    Compress-Archive -Path (Join-Path $outDir '*') `
        -DestinationPath (Join-Path $outDir "$($env:PLATFORM_LABEL)_$($env:NAME).zip") -Force
    Get-ChildItem $outDir
}

Test-Toolchain
Initialize-Images

New-Item -ItemType Directory -Force $pgoDir | Out-Null
$genPgo = "-fprofile-generate=$(ConvertTo-CmakePath $pgoDir)"
Invoke-BuildStage $genDir "$($env:ARCH_FLAGS) $($env:BASE_OPT) $genPgo -ftemporal-profile" "$($env:LINK_OPT) $genPgo" @('avifenc', 'avifdec')

$rc = Invoke-Probe (Join-Path $genDir 'avifenc.exe') @('--version')
if (Test-Sigill $rc) {
    Write-Host "::warning::runner CPU cannot execute '$($env:NAME)'; skipping this variant"
    $env:BUILD_SKIPPED = '1'
    if ($env:GITHUB_OUTPUT) { "skipped=true" | Add-Content $env:GITHUB_OUTPUT }
    return
}
if ($rc -ne 0) { throw "instrumented avifenc for '$($env:NAME)' failed to run (exit $rc)" }

Invoke-Training
if ($script:VariantSkipped) {
    Write-Host "::warning::runner CPU cannot execute '$($env:NAME)'; skipping this variant"
    $env:BUILD_SKIPPED = '1'
    if ($env:GITHUB_OUTPUT) { "skipped=true" | Add-Content $env:GITHUB_OUTPUT }
    return
}

$useFlags = "$($env:ARCH_FLAGS) $($env:BASE_OPT) -fprofile-use=$(ConvertTo-CmakePath $profData) -fvisibility=hidden -fvisibility-inlines-hidden -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wno-profile-instr-missing"
$useLink = "$($env:LINK_OPT) -fprofile-use=$(ConvertTo-CmakePath $profData) -fvisibility=hidden -fvisibility-inlines-hidden"
Invoke-BuildStage $useDir $useFlags $useLink @('avifenc', 'avifdec', 'avifgainmaputil')

$rc = Invoke-Probe (Join-Path $useDir 'avifenc.exe') @('--version')
if ($rc -ne 0) { throw "final avifenc for '$($env:NAME)' failed to run (exit $rc)" }
Invoke-SmokeTest

Export-Package
