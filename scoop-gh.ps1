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

function Find-ManifestFile($name) {
    Get-ChildItem (Join-Path $scoopRoot 'buckets') -Directory |
    Sort-Object Name | ForEach-Object {
        $p = Join-Path $_.FullName "bucket\$name.json"
        if (Test-Path $p) { return $p }
    }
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

# url 容器：根 + architecture.<arch>
$containers = New-Object System.Collections.ArrayList
[void]$containers.Add($manifest)
if ($manifest.architecture) {
    foreach ($p in $manifest.architecture.PSObject.Properties) { [void]$containers.Add($p.Value) }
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
$dlArgs = @()
foreach ($a in $args2) { if ($a -ne '-f' -and $a -ne '--force' -and $a -ne '') { $dlArgs += $a } }
if (!$noUpdate) { $dlArgs += '-u' }     # 别在下载前触发 scoop 自更新
& $scoopPs1 download $tmpJson @dlArgs
if ($LASTEXITCODE -ne 0) { Write-Host 'download via proxy failed' -ForegroundColor Red; exit $LASTEXITCODE }

# 缓存改名：改写后 url 的 key -> 原 url 的 key（普通 install 查的是后者）
foreach ($pair in $map) {
    $src = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[1]))
    $dst = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $pair[0]))
    if ((Test-Path $src) -and !(Test-Path $dst)) {
        Move-Item $src $dst -Force
        Write-Host "[$App] cache -> $(Split-Path $dst -Leaf)" -ForegroundColor DarkGray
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
