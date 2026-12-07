# scoop-gh-proxy — 让 Scoop 的 GitHub 下载走 URL 前缀网关（gh-proxy）
# 仓库: https://github.com/Weidows/scoop-gh-proxy
#
# 用法（安装后作为 scoop 子命令）:
#   scoop gh install <app>                     # 一步：灌缓存 + 安装
#   scoop gh download <app>                    # 只下载到 scoop cache
#   scoop gh install <app> --proxy=<前缀>      # 临时换网关，默认 https://gh-proxy.com
#   scoop gh install <app> --retries=3         # 下载失败时的重试次数（默认 2）
#   scoop gh install <app> --no-retry          # 不重试
#   scoop gh install <app> --fallback-proxy=http://127.0.0.1:7890   # 指定重试时用的本地代理
#   scoop gh install <app> --no-fallback-proxy # 重试时只原样重来，不切换代理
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
$retries = 2
$noRetry = $false
$fallbackMode = 'auto'      # auto = 自动探测本地代理；off = 只原样重试；其它值当代理地址
$args2 = @()
$noUpdate = $false
foreach ($a in $Rest) {
    if ($a -match '^--proxy=(.+)$') { $Prefix = $Matches[1]; continue }
    if ($a -match '^--retries=(\d+)$') { $retries = [int]$Matches[1]; continue }
    if ($a -eq '--no-retry') { $noRetry = $true; continue }
    if ($a -match '^--fallback-proxy=(.+)$') { $fallbackMode = $Matches[1]; continue }
    if ($a -eq '--no-fallback-proxy') { $fallbackMode = 'off'; continue }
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

# --- 重试 / 代理切换 ---------------------------------------------------------
# scoop 的下载链路没有任何重试：lib/download.ps1:22-28 捕获到异常就
# error + abort，一次中断即整体失败。本机实测到 update.code.visualstudio.com
# 这类 CDN 的 TLS 握手会间歇性被重置（4 次挂 1 次，直连和走本地代理都一样），
# 所以这里补一层有限次数的重试：第一次完全按调用方的原状态来，之后按
# 「本地代理 -> 显式直连」换链路重来，每次重试前先清掉上次的残片。

# 记录原始代理状态，结束后还原（install 阶段还要在同一个进程里继续跑）
$origProxyEnv = @{}
foreach ($n in 'HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy') {
    $origProxyEnv[$n] = [System.Environment]::GetEnvironmentVariable($n)
}
$origWebProxy = [System.Net.WebRequest]::DefaultWebProxy

function Find-LocalProxy {
    foreach ($n in 'SCOOP_GH_PROXY', 'HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy') {
        $v = [System.Environment]::GetEnvironmentVariable($n)
        if ($v -and $v -match '^https?://[^\s/]+') { return $v.TrimEnd('/') }
    }
    foreach ($c in 'http://127.0.0.1:7890', 'http://127.0.0.1:7897', 'http://127.0.0.1:10809') {
        $u = [uri]$c
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($u.Host, $u.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(200) -and $client.Connected) { return $c }
        } catch { } finally { $client.Close() }
    }
    return $null
}

# 地址 = 设代理；$null = 显式直连；'keep' = 不动。
# 同时设环境变量（aria2 读 https_proxy）和 DefaultWebProxy（.NET 请求读它，
# 且 lib/download.ps1:368-372 会把它转成 aria2 的 --all-proxy）。
function Set-DownloadProxy($uri) {
    if ($uri -eq 'keep') { return }
    foreach ($n in 'HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy') {
        if ($uri) { [System.Environment]::SetEnvironmentVariable($n, $uri) }
        else { [System.Environment]::SetEnvironmentVariable($n, $null) }
    }
    if ($uri) { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy($uri) }
    else { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy }
}

function Restore-DownloadProxy {
    foreach ($n in $origProxyEnv.Keys) {
        [System.Environment]::SetEnvironmentVariable($n, $origProxyEnv[$n])
    }
    [System.Net.WebRequest]::DefaultWebProxy = $origWebProxy
}

# 只清「不完整」的缓存：aria2 把数据直接写在最终文件名下、旁边留 .aria2 控制文件，
# .NET 下载器用 <文件>.download。存在控制/临时文件就说明这份是半截的，一起删掉，
# 否则 scoop 会把它当缓存命中、对残片算 hash（报误导性的 Hash check failed!）。
function Clear-PartialDownloads {
    foreach ($u in $tracked) {
        $f = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $u))
        foreach ($p in @("$f.download", "$f.aria2")) {
            if (Test-Path $p) {
                Remove-Item $p -Force -ErrorAction SilentlyContinue
                if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
            }
        }
    }
}

if ($Action -notin @('download', 'install') -or !$App) {
    Write-Host 'Usage: scoop gh <download|install> <app> [--proxy=<prefix>] [--retries=N] [--no-retry] [--fallback-proxy=<uri>] [scoop args]' -ForegroundColor Yellow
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

$map = New-Object System.Collections.ArrayList      # @(originalUrl, proxiedUrl)
$tracked = New-Object System.Collections.ArrayList   # 所有可能落进 cache 的 url（原始 + 改写后）
$skipped = New-Object System.Collections.ArrayList   # 不改写的 url（非 GitHub 源）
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
            [void]$tracked.Add($orig)
            [void]$tracked.Add($new)
            $urls[$i] = $new
        } else {
            [void]$tracked.Add($urls[$i])
            [void]$skipped.Add($urls[$i])
        }
    }
    if ($isArray) { $c.url = @($urls) } else { $c.url = $urls[0] }
}

# 重试阶梯：第一次 keep（完全按调用方环境来），之后按 $retries 追加。
$ladder = New-Object System.Collections.ArrayList
[void]$ladder.Add('keep')
if (!$noRetry) {
    if ($fallbackMode -ne 'off') {
        $lp = if ($fallbackMode -ne 'auto') { $fallbackMode } else { Find-LocalProxy }
        if ($lp) { [void]$ladder.Add($lp) }
    }
    [void]$ladder.Add($null)
}
$maxAttempts = [Math]::Min($ladder.Count, $retries + 1)

# 跑一次 scoop，失败按阶梯重试；成功返回 $true。
function Invoke-ScoopWithRetry([scriptblock]$Step) {
    for ($i = 0; $i -lt $maxAttempts; $i++) {
        if ($i -gt 0) {
            Clear-PartialDownloads
            $pick = $ladder[$i]
            $label = if ($pick) { "local proxy $pick" } else { 'direct (proxy cleared)' }
            Write-Host "[$App] retry $i/$($maxAttempts - 1) via $label" -ForegroundColor Yellow
            Set-DownloadProxy $pick
            Start-Sleep -Milliseconds 800
        }
        # scoop 失败时有时是 exit（设 $LASTEXITCODE）、有时直接 throw，
        # 先复位退出码，throw 也算失败，否则会把上一轮的成功退出码当成本轮成功。
        $global:LASTEXITCODE = 1
        $threw = $false
        try { & $Step } catch { Write-Host $_ -ForegroundColor DarkRed; $threw = $true }
        if (!$threw -and $LASTEXITCODE -eq 0) { Restore-DownloadProxy; return $true }
    }
    Restore-DownloadProxy
    return $false
}

function Show-DownloadFailure {
    Write-Host "[$App] download failed after $maxAttempts attempt(s)" -ForegroundColor Red
    foreach ($u in $tracked) {
        $f = Join-Path $scoopRoot ('cache\' + (CacheKey $App $version $u))
        if (!(Test-Path $f)) { Write-Host "  missing: $u" -ForegroundColor DarkGray }
    }
    if ($skipped.Count -gt 0) {
        Write-Host '  these are not GitHub-hosted, the gateway does not cover them - debug them separately (typically a reset TLS handshake or an unreachable CDN):' -ForegroundColor DarkGray
        foreach ($u in $skipped) { Write-Host "    $u" -ForegroundColor DarkGray }
    }
}

if ($map.Count -eq 0) {
    Write-Host "[$App] no GitHub-hosted url in manifest, delegating untouched" -ForegroundColor DarkGray
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 $Action $App @args2 })) { Show-DownloadFailure; exit 1 }
    exit 0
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
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 download $tmpJson @dlArgs })) {
        Show-DownloadFailure
        exit 1
    }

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
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 install $App @inArgs })) { exit 1 }
    exit $LASTEXITCODE
}
Write-Host "[$App] cache ready; now run: scoop install $App" -ForegroundColor Green
