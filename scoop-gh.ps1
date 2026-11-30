# scoop-gh-proxy — 让 Scoop 的 GitHub 下载走 URL 前缀网关（gh-proxy）
# 仓库: https://github.com/Weidows/scoop-gh-proxy
#
# 用法（安装后作为 scoop 子命令）:
#   scoop gh install <app>                     # 一步：灌缓存 + 安装
#   scoop gh download <app>                    # 只下载到 scoop cache
#   scoop gh install <app> --proxy=<前缀>      # 临时换网关，默认 https://gh-proxy.com
#
# 原理: 只把 manifest 里 GitHub 家族 host 的 url 改写成 "<网关>/<原 url>"，
#       交给 `scoop download <临时 manifest>` 完成下载 + sha256 校验，
#       再把缓存文件改名成「原始 url」对应的 key，使普通 `scoop install <app>`
#       直接命中缓存，且应用仍归属原 bucket。
param(
    [Parameter(Position = 0)][string]$Action,
    [Parameter(Position = 1)][string]$App,
    [Parameter(Position = 2, ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'

# 作为 scoop 子命令运行时，$scoopdir 由 bin/scoop.ps1 的作用域继承下来；
# 直接运行本脚本时按 apps\<name>\current 的相对位置回推。
$scoopRoot = if ($scoopdir) { $scoopdir } else { (Resolve-Path "$PSScriptRoot\..\..\..").Path }
$scoopPs1 = Join-Path $scoopRoot 'apps\scoop\current\bin\scoop.ps1'

$Prefix = 'https://gh-proxy.com'
$args2 = @()
$noUpdate = $false
foreach ($a in $Rest) {
    if ($a -match '^--proxy=(.+)$') { $Prefix = $Matches[1]; continue }
    if ($a -in @('-u', '--no-update-scoop')) { $noUpdate = $true }
    $args2 += $a
}

# 只改写 GitHub 家族主机；release 资产由网关自己跟随 302 回源，
# 所以不需要列 release-assets.githubusercontent.com。
$hosts = 'github\.com', 'raw\.githubusercontent\.com', 'codeload\.github\.com',
'gist\.githubusercontent\.com', 'gist\.github\.com', 'api\.github\.com',
'objects\.githubusercontent\.com', 'github-releases\.githubusercontent\.com'
$rx = '^https://(' + ($hosts -join '|') + ')/'

# 复刻 lib/buckets.ps1 的 Get-LocalBucket 顺序：known bucket（buckets.json 里的）
# 逐个前插到最前面，其余按目录名排序跟在后面。这样挑中的 manifest 与
# `scoop cat <app>` / `scoop install <app>` 的 Find-AppBucket 完全一致。
#
# 别写成 `... | ForEach-Object { return $p }`：PowerShell 里 return 只结束当前
# 迭代、不会跳出管道，多个 bucket 有同名 manifest 时会累积成数组，
# 后面 `$c.url = ...` 对 Object[] 赋值就报 "The property 'url' cannot be found"。
function Get-ScoopBucketOrder {
    $names = [System.Collections.Generic.List[string]]@(
        Get-ChildItem (Join-Path $scoopRoot 'buckets') -Directory | Select-Object -ExpandProperty Name)
    $knownJson = Join-Path $scoopRoot 'apps\scoop\current\buckets.json'
    if (Test-Path $knownJson) {
        $known = @((Get-Content $knownJson -Raw | ConvertFrom-Json).PSObject.Properties.Name)
        for ($i = $known.Count - 1; $i -ge 0; $i--) {
            $n = $known[$i]
            if ($names.Contains($n)) { [void]$names.Remove($n); $names.Insert(0, $n) }
        }
    }
    return $names
}

function Find-ManifestFile($name) {
    foreach ($b in Get-ScoopBucketOrder) {
        $p = Join-Path $scoopRoot "buckets\$b\bucket\$name.json"
        if (Test-Path $p) { return $p }
    }
    return $null
}

# 复刻 lib/core.ps1 的 cache_path 命名：<app>#<version>#<sha256(url)[:7]><ext>
function CacheKey($app, $version, $url) {
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($url)
    $hash = ($sha256.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
    $sha256.Dispose()
    return "$app#$version#$($hash.Substring(0, 7))$([System.IO.Path]::GetExtension($url))"
}

if ($Action -notin @('download', 'install') -or !$App) {
    Write-Host 'Usage: scoop gh <download|install> <app> [--proxy=<prefix>] [scoop args]' -ForegroundColor Yellow
    Write-Host '  e.g. scoop gh install ripgrep --proxy=https://gh-proxy.com' -ForegroundColor DarkGray
    exit 1
}

$mf = Find-ManifestFile $App
if (!$mf) { Write-Host "manifest for '$App' not found in any bucket" -ForegroundColor Red; exit 1 }

$raw = Get-Content $mf -Raw -Encoding UTF8
$manifest = $raw | ConvertFrom-Json
$version = $manifest.version

# 与 scoop 的 arch_specific 'url' 语义保持一致：
# 有 architecture.<arch>.url 就只用它，否则回退根 url。别把所有架构都算进来，
# 否则缓存预检会因为「另一个架构从没下过」而误判成需要下载。
function Get-TargetArch($rest) {
    for ($i = 0; $i -lt $rest.Count; $i++) {
        if ($rest[$i] -match '^--arch=(.+)$') { return $Matches[1] }
        if (($rest[$i] -eq '-a' -or $rest[$i] -eq '--arch') -and ($i + 1) -lt $rest.Count) { return $rest[$i + 1] }
    }
    if (Get-Command Get-DefaultArchitecture -ErrorAction SilentlyContinue) { return (Get-DefaultArchitecture) }
    if (${env:ProgramFiles(Arm)}) { return 'arm64' }
    if ([System.Environment]::Is64BitOperatingSystem) { return '64bit' }
    return '32bit'
}

$arch = Get-TargetArch $args2
$containers = New-Object System.Collections.ArrayList
if ($manifest.architecture -and $manifest.architecture.$arch -and $manifest.architecture.$arch.url) {
    [void]$containers.Add($manifest.architecture.$arch)
} else {
    [void]$containers.Add($manifest)
}

$map = New-Object System.Collections.ArrayList   # @(originalUrl, proxiedUrl)
foreach ($c in $containers) {
    $u = $c.url
    if (!$u) { continue }
    $isArray = $u -is [System.Array]
    $urls = New-Object System.Collections.ArrayList
    if ($isArray) { foreach ($x in $u) { [void]$urls.Add($x) } } else { [void]$urls.Add($u) }
    for ($i = 0; $i -lt $urls.Count; $i++) {
        if ($urls[$i] -match $rx) {
            $orig = $urls[$i]
            $new = "$Prefix/$orig"
            [void]$map.Add(@($orig, $new))
            $urls[$i] = $new
        }
    }
    if ($isArray) { $c.url = @($urls) } else { $c.url = $urls[0] }
}

if ($map.Count -eq 0) {
    Write-Host "[$App] no GitHub-hosted url in manifest, delegating untouched" -ForegroundColor DarkGray
    & $scoopPs1 $Action $App @args2
    exit $LASTEXITCODE
}

$tmpDir = Join-Path $env:TEMP 'scoop-gh'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
$tmpJson = Join-Path $tmpDir "$App.json"
$manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $tmpJson -Encoding UTF8

Write-Host "[$App] rewriting $($map.Count) url(s) -> $Prefix" -ForegroundColor Cyan

# --- 缓存预检 ---------------------------------------------------------------
# 普通 scoop install 查的是「原始 url」的 key，本插件下载时用的是「前缀 url」的 key。
# 每次运行先对齐：原始 key 已存在 -> 删掉前缀 key 的重复文件；全部命中 -> 不再下载。
$force = ($args2 -contains '-f') -or ($args2 -contains '--force')
$pending = New-Object System.Collections.ArrayList
foreach ($pair in $map) {
    $src = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[1]))
    $dst = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[0]))
    if ((Test-Path $src) -and (Test-Path $dst)) {
        Remove-Item $src -Force
        Write-Host "[$App] removed duplicate cache: $(Split-Path $src -Leaf)" -ForegroundColor DarkGray
    }
    if (!(Test-Path $dst)) { [void]$pending.Add($pair) }
}

if ($pending.Count -eq 0 -and !$force) {
    Write-Host "[$App] already cached, skip download" -ForegroundColor Green
} else {
    $dlArgs = @()
    foreach ($a in $args2) { if ($a -ne '-f' -and $a -ne '--force' -and $a -ne '') { $dlArgs += $a } }
    if (!$noUpdate) { $dlArgs += '-u' }     # 别在下载前触发 scoop 自更新
    & $scoopPs1 download $tmpJson @dlArgs
    if ($LASTEXITCODE -ne 0) { Write-Host 'download via proxy failed' -ForegroundColor Red; exit $LASTEXITCODE }

    # 缓存改名：改写后 url 的 key -> 原 url 的 key（普通 install 查的是后者）
    foreach ($pair in $map) {
        $src = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[1]))
        $dst = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[0]))
        if (!(Test-Path $src)) { continue }
        if (Test-Path $dst) {
            Remove-Item $src -Force
            Write-Host "[$App] removed duplicate cache: $(Split-Path $src -Leaf)" -ForegroundColor DarkGray
        } else {
            Move-Item $src $dst -Force
            Write-Host "[$App] cache -> $(Split-Path $dst -Leaf)" -ForegroundColor DarkGray
        }
    }
}

if ($Action -eq 'install') {
    Write-Host "[$App] installing from cache" -ForegroundColor Cyan
    $inArgs = @()
    foreach ($a in $args2) { $inArgs += $a }
    if (!$noUpdate) { $inArgs += '-u' }
    & $scoopPs1 install $App @inArgs
    exit $LASTEXITCODE
}
Write-Host "[$App] cache ready; now run: scoop install $App" -ForegroundColor Green
