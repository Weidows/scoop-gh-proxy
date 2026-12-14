# scoop-gh-proxy — 让 Scoop 的 GitHub 下载走 URL 前缀网关（gh-proxy）
# 仓库: https://github.com/Weidows/scoop-gh-proxy
#
# 用法（安装后作为 scoop 子命令）:
#   scoop gh install <app>                     # 一步：灌缓存 + 安装
#   scoop gh download <app>                    # 只下载到 scoop cache
#   scoop gh update <app>                      # 一步：灌新版本缓存 + 更新
#   scoop gh update '*'                        # 同上，遍历所有已装 app
#   scoop gh update                            # 只更新 scoop 本体与 bucket（纯 git，网关不涉及）
#   scoop gh install <app> --proxy=<前缀>      # 临时换网关，默认 https://gh-proxy.com
#   scoop gh install <app> --retries=3         # 下载失败时的重试次数（默认 2）
#   scoop gh install <app> --no-retry          # 不重试
#   scoop gh install <app> --fallback-proxy=http://127.0.0.1:7890   # 指定重试时用的本地代理
#   scoop gh install <app> --no-fallback-proxy # 重试时只原样重来，不切换代理
#
# 原理: 只把 manifest 里 GitHub 家族 host 的 url 改写成 "<网关>/<原 url>"，
#       交给 `scoop download <临时 manifest>` 完成下载 + sha256 校验，
#       再把缓存文件改名成「原始 url」对应的 key，使普通 `scoop install <app>` /
#       `scoop update <app>` 直接命中缓存，且应用仍归属原 bucket。
param(
    # 参数名别用 $Action / $App：PowerShell 会把 -a 当成它俩的前缀而报
    # "parameter name 'a' is ambiguous"，而 -a 正是 scoop 自己的 --all / --arch。
    [Parameter(Position = 0)][string]$Cmd,
    [Parameter(Position = 1)][string]$Name,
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

# --- 已装状态 ---------------------------------------------------------------
# update 要先知道「现在装的版本」和「首次安装时的架构 / bucket / url」：
# libexec/scoop-update.ps1:262-269 里 update() 沿用的是 install_info 的架构，
# 而不是当前机器的默认架构；预下载必须跟着走，否则缓存 key 对不上。

# 全局应用目录：与 lib/core.ps1:1378 同序（env -> config GLOBAL_PATH -> %ProgramData%\scoop）
function Get-GlobalRoot {
    if ($env:SCOOP_GLOBAL) { return $env:SCOOP_GLOBAL }
    foreach ($p in @("$scoopRoot\config.json", "$env:USERPROFILE\.config\scoop\config.json")) {
        if (Test-Path $p) {
            $cfg = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cfg.global_path) {
                # 别写成 GetFullPath($p -replace '^~', $env:USERPROFILE)：
                # 方法调用的逗号会被当成参数分隔符，'-replace' 只吃到 '@^~'。
                $gp = [string]$cfg.global_path
                if ($gp.StartsWith('~')) { $gp = $env:USERPROFILE + $gp.Substring(1) }
                return [System.IO.Path]::GetFullPath($gp)
            }
        }
    }
    return (Join-Path $env:ProgramData 'scoop')
}

function Get-AppDir($name, $global) {
    $root = if ($global) { Get-GlobalRoot } else { $scoopRoot }
    return (Join-Path $root "apps\$name")
}

# 与 lib/versions.ps1 的 Select-CurrentVersion 一致：读 current\scoop-manifest.json
# （老版本 scoop 叫 manifest.json）的 version 字段。
function Get-InstalledVersion($name, $global) {
    $cur = Join-Path (Get-AppDir $name $global) 'current'
    foreach ($f in 'scoop-manifest.json', 'manifest.json') {
        $p = Join-Path $cur $f
        if (Test-Path $p) { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json).version }
    }
    return $null
}

# 首次安装记录：bucket / architecture / url / hold（老版本 scoop 叫 install.json）
function Get-InstalledInfo($name, $global) {
    $cur = Join-Path (Get-AppDir $name $global) 'current'
    foreach ($f in 'scoop-install.json', 'install.json') {
        $p = Join-Path $cur $f
        if (Test-Path $p) { return Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json }
    }
    return $null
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
function Clear-PartialDownloads($app, $version, $tracked) {
    if (!$app) { return }
    foreach ($u in $tracked) {
        $f = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $u))
        foreach ($p in @("$f.download", "$f.aria2")) {
            if (Test-Path $p) {
                Remove-Item $p -Force -ErrorAction SilentlyContinue
                if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
            }
        }
    }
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
# $ctx = @{ Label; Version; Tracked }：label 用于日志前缀，version/tracked 用于清残片。
# 注意：scriptblock 是「在调用它的作用域里查变量」而不是闭包，所以 $sb 里别用
# 与这里同名或近似名的变量（早先 $step 撞上参数 $Step，@step 就把 scriptblock
# 文本当成参数塞给 scoop 了）。
function Invoke-ScoopWithRetry($sb, $ctx) {
    $tag = if ($ctx -and $ctx.Label) { "[$($ctx.Label)]" } else { '' }
    for ($i = 0; $i -lt $maxAttempts; $i++) {
        if ($i -gt 0) {
            if ($ctx) { Clear-PartialDownloads $ctx.Label $ctx.Version $ctx.Tracked }
            $pick = $ladder[$i]
            $via = if ($pick) { "local proxy $pick" } else { 'direct (proxy cleared)' }
            Write-Host "$tag retry $i/$($maxAttempts - 1) via $via" -ForegroundColor Yellow
            Set-DownloadProxy $pick
            Start-Sleep -Milliseconds 800
        }
        # scoop 失败时有时是 exit（设 $LASTEXITCODE）、有时直接 throw，
        # 先复位退出码，throw 也算失败，否则会把上一轮的成功退出码当成本轮成功。
        $global:LASTEXITCODE = 1
        $threw = $false
        try { & $sb } catch { Write-Host $_ -ForegroundColor DarkRed; $threw = $true }
        if (!$threw -and $LASTEXITCODE -eq 0) { Restore-DownloadProxy; return $true }
    }
    Restore-DownloadProxy
    return $false
}

function Show-DownloadFailure($app, $version, $tracked, $skipped) {
    $tag = if ($app) { "[$app]" } else { '' }
    Write-Host "$tag download failed after $maxAttempts attempt(s)" -ForegroundColor Red
    foreach ($u in $tracked) {
        $f = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $u))
        if (!(Test-Path $f)) { Write-Host "  missing: $u" -ForegroundColor DarkGray }
    }
    if ($skipped -and $skipped.Count -gt 0) {
        Write-Host '  these are not GitHub-hosted, the gateway does not cover them - debug them separately (typically a reset TLS handshake or an unreachable CDN):' -ForegroundColor DarkGray
        foreach ($u in $skipped) { Write-Host "    $u" -ForegroundColor DarkGray }
    }
}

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

# --- 计划 / 执行 -------------------------------------------------------------
# 读一个 app 的 bucket manifest、按架构挑容器、把 GitHub url 改写成网关 url。
# 返回 $null 表示 bucket 里没有这个 manifest。
function New-GhPlan($name, $archPref, $rest) {
    $mf = Find-ManifestFile $name
    if (!$mf) { return $null }

    $manifest = Get-Content $mf -Raw -Encoding UTF8 | ConvertFrom-Json
    $arch = if ($archPref) { $archPref } else { Get-TargetArch $rest }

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

    return [pscustomobject]@{
        App      = $name
        Manifest = $manifest
        Version  = $manifest.version
        Arch     = $arch
        Map      = $map
        Tracked  = $tracked
        Skipped  = $skipped
    }
}

# 下载 + 校验 + 把缓存 key 从「改写后 url」改回「原始 url」。成功返回 $true。
# $dlArgs 原样交给 `scoop download`（-f / -s / -a 等）。
function Invoke-GhPlan($plan, $dlArgs) {
    $app = $plan.App
    $version = $plan.Version
    $force = ($dlArgs -contains '-f') -or ($dlArgs -contains '--force')

    Write-Host "[$app] rewriting $($plan.Map.Count) url(s) -> $Prefix" -ForegroundColor Cyan

    # --- 缓存预检 -----------------------------------------------------------
    # 普通 scoop install / update 查的是「原始 url」的 key，本插件下载时用的是
    # 「前缀 url」的 key。每次运行先对齐：原始 key 已存在 -> 删掉前缀 key 的
    # 重复文件；全部命中 -> 不再下载。
    $pending = New-Object System.Collections.ArrayList
    foreach ($pair in $plan.Map) {
        $src = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $pair[1]))
        $dst = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $pair[0]))
        if ((Test-Path $src) -and (Test-Path $dst)) {
            Remove-Item $src -Force
            Write-Host "[$app] removed duplicate cache: $(Split-Path $src -Leaf)" -ForegroundColor DarkGray
        }
        if (!(Test-Path $dst)) { [void]$pending.Add($pair) }
    }

    if ($pending.Count -eq 0 -and !$force) {
        Write-Host "[$app] already cached, skip download" -ForegroundColor Green
        return $true
    }

    $tmpDir = Join-Path $env:TEMP 'scoop-gh'
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $tmpJson = Join-Path $tmpDir "$app.json"
    $plan.Manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $tmpJson -Encoding UTF8

    $dlStep = @()
    foreach ($a in $dlArgs) { if ($a -ne '') { $dlStep += $a } }
    if (!$noUpdate) { $dlStep += '-u' }     # 别在下载前触发 scoop 自更新
    $ctx = @{ Label = $app; Version = $version; Tracked = $plan.Tracked }
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 download $tmpJson @dlStep } $ctx)) {
        Show-DownloadFailure $app $version $plan.Tracked $plan.Skipped
        return $false
    }

    # 缓存改名：改写后 url 的 key -> 原 url 的 key（普通 install / update 查的是后者）
    foreach ($pair in $plan.Map) {
        $src = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $pair[1]))
        $dst = Join-Path $scoopRoot ('cache\' + (CacheKey $app $version $pair[0]))
        if (!(Test-Path $src)) { continue }
        if (Test-Path $dst) {
            Remove-Item $src -Force
            Write-Host "[$app] removed duplicate cache: $(Split-Path $src -Leaf)" -ForegroundColor DarkGray
        } else {
            Move-Item $src $dst -Force
            Write-Host "[$app] cache -> $(Split-Path $dst -Leaf)" -ForegroundColor DarkGray
        }
    }
    return $true
}

# 全权交给 scoop 跑，然后 exit。注意 scoop 的子命令本身不返回退出码
# （bin/scoop.ps1 对子命令只 exec 不 exit），所以正常路径这里一定是 exit 0。
function Invoke-ScoopDelegated($scoopArgs) {
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 @scoopArgs } $null)) { exit 1 }
    exit $LASTEXITCODE
}

# scoop update 与 scoop download 有两组开关撞名，必须分开解析：
#   -a      update 里是 --all，download 里是 --arch（还要求带值）
#   -u      只有 download / install 有，update 不认识
#   -g/-k/-i/-q  只有 update 有，塞给 download 会直接 getopt 报错
function Split-UpdateArgs($rest) {
    $opt = [pscustomobject]@{
        Upd  = New-Object System.Collections.ArrayList
        Dl   = New-Object System.Collections.ArrayList
        App  = New-Object System.Collections.ArrayList
        Arch = $null
        All  = $false
    }
    for ($i = 0; $i -lt $rest.Count; $i++) {
        $a = $rest[$i]
        if ($a -match '^--arch=(.+)$') { $opt.Arch = $Matches[1]; continue }
        if ($a -eq '--arch') { if ($i + 1 -lt $rest.Count) { $opt.Arch = $rest[$i + 1]; $i++ }; continue }
        if ($a -eq '-a') {
            $next = if ($i + 1 -lt $rest.Count) { $rest[$i + 1] } else { $null }
            if ($next -in @('32bit', '64bit', 'arm64')) { $opt.Arch = $next; $i++; continue }
            $opt.All = $true; [void]$opt.Upd.Add('--all'); continue
        }
        if ($a -eq '--all') { $opt.All = $true; [void]$opt.Upd.Add($a); continue }
        if ($a -in @('-u', '--no-update-scoop')) { continue }
        if ($a -in @('-f', '--force', '-s', '--skip-hash-check')) { [void]$opt.Dl.Add($a) }
        if ($a -notlike '-*') { [void]$opt.App.Add($a) }
        [void]$opt.Upd.Add($a)
    }
    return $opt
}

if ($Cmd -notin @('download', 'install', 'update') -or ($Cmd -ne 'update' -and !$Name)) {
    Write-Host 'Usage: scoop gh <download|install|update> <app> [--proxy=<prefix>] [--retries=N] [--no-retry] [--fallback-proxy=<uri>] [scoop args]' -ForegroundColor Yellow
    Write-Host '  e.g. scoop gh install ripgrep --proxy=https://gh-proxy.com' -ForegroundColor DarkGray
    Write-Host '       scoop gh update vscode' -ForegroundColor DarkGray
    Write-Host '       scoop gh update "*"' -ForegroundColor DarkGray
    exit 1
}

# --- update ----------------------------------------------------------------
# 和 install 的区别：先按「bucket 里的新版本」把文件预灌进 cache，再让
# `scoop update <app>` 命中缓存完成替换（libexec/scoop-update.ps1:316-343 的
# Invoke-CachedDownload 会先查 cache_path，命中就不再下载）。
if ($Cmd -eq 'update') {
    $uo = Split-UpdateArgs $args2
    # 开关写在包名前面时（scoop gh update -f vrc-get），PowerShell 会把 -f 先塞进
    # $Rest，紧随其后的包名也跟着进 $Rest 而不是 $Name；这里捞回来，
    # 否则会误走「没给 app」的分支、把下载直接交给 scoop。
    if (!$Name -and $uo.App.Count -gt 0) {
        $Name = [string]$uo.App[0]
        [void]$uo.App.RemoveAt(0)
        [void]$uo.Upd.Remove($Name)      # 结尾会把 $Name 重新拼到 scoop 参数里，别重复
    }
    $optGlobal = ($uo.Upd -contains '-g') -or ($uo.Upd -contains '--global')
    $optNoCache = ($uo.Upd -contains '-k') -or ($uo.Upd -contains '--no-cache')
    $optForce = ($uo.Upd -contains '-f') -or ($uo.Upd -contains '--force')
    $multi = ($Name -eq '*') -or $uo.All

    if (!$Name -and !$uo.All) {
        # 没有 app 时 scoop update 只更新本体与 bucket，全是 git 流量，没有可改写的下载
        Write-Host 'no <app> given: nothing to rewrite (git only), delegating to scoop update' -ForegroundColor DarkGray
        Invoke-ScoopDelegated (@('update') + @($uo.Upd))
    }
    if ($optNoCache) {
        # -k 让 scoop 忽略缓存，预灌进去的缓存用不上，改写就是白费
        Write-Host 'cache is ignored by scoop (-k), so the gateway rewrite would be bypassed - delegating untouched' -ForegroundColor Yellow
        $plain = @('update')
        if ($Name) { $plain += $Name }
        Invoke-ScoopDelegated ($plain + @($uo.Upd))
    }

    if ($multi) {
        $root = if ($optGlobal) { Get-GlobalRoot } else { $scoopRoot }
        $appsDir = Join-Path $root 'apps'
        $targets = @()
        if (Test-Path $appsDir) {
            $targets = @(Get-ChildItem $appsDir -Directory |
                Where-Object { $_.Name -ne 'scoop' } | Select-Object -ExpandProperty Name)
        }
        if ($targets.Count -eq 0) {
            Write-Host "no installed app under $appsDir, nothing to pre-cache" -ForegroundColor DarkGray
        }
    } else {
        $targets = @($Name) + @($uo.App)
    }

    $plans = New-Object System.Collections.ArrayList
    foreach ($t in $targets) {
        if ($t -eq 'scoop') { continue }        # scoop 本体走 git，没有 url 可改写
        $inst = Get-InstalledInfo $t $optGlobal
        if ($inst -and $inst.url) {
            Write-Host "[$t] installed from a url manifest (no bucket), delegating untouched" -ForegroundColor DarkGray
            continue
        }
        if ($inst -and $inst.hold -eq $true) {
            Write-Host "[$t] is held, skipping pre-cache" -ForegroundColor DarkGray
            continue
        }
        $archForApp = if ($uo.Arch) { $uo.Arch } elseif ($inst -and $inst.architecture) { [string]$inst.architecture } else { $null }
        $plan = New-GhPlan $t $archForApp $args2
        if (!$plan) {
            if ($multi) { Write-Host "[$t] no manifest in any bucket, skipped" -ForegroundColor DarkGray; continue }
            Write-Host "manifest for '$t' not found in any bucket" -ForegroundColor Red
            exit 1
        }
        if ($plan.Version -eq 'nightly') {
            Write-Host "[$t] nightly build: version is resolved at download time, delegating untouched" -ForegroundColor DarkGray
            continue
        }
        $old = Get-InstalledVersion $t $optGlobal
        if ($plan.Version -eq $old -and !$optForce) {
            Write-Host "[$t] already at $old, nothing to pre-cache" -ForegroundColor DarkGray
            continue
        }
        if ($plan.Map.Count -eq 0) {
            Write-Host "[$t] no GitHub-hosted url in manifest, delegating untouched" -ForegroundColor DarkGray
            continue
        }
        [void]$plans.Add($plan)
    }

    $failed = New-Object System.Collections.ArrayList
    foreach ($p in $plans) {
        # update 沿用首次安装的架构，预下载也显式指定同一个，否则缓存 key 对不上
        $perApp = @($uo.Dl) + @('-a', $p.Arch)
        if (!(Invoke-GhPlan $p $perApp)) { [void]$failed.Add($p.App) }
    }
    if ($failed.Count -gt 0) {
        if (!$multi) {
            Write-Host "[$($failed[0])] pre-cache failed, aborting instead of letting scoop download it directly" -ForegroundColor Red
            exit 1
        }
        Write-Host "these apps will be downloaded by scoop directly (gateway bypassed): $($failed -join ', ')" -ForegroundColor Yellow
    }

    $updCall = @('update')
    if ($Name) { $updCall += $Name }
    Invoke-ScoopDelegated ($updCall + @($uo.Upd))
}

# --- download / install ----------------------------------------------------
$plan = New-GhPlan $Name $null $args2
if (!$plan) { Write-Host "manifest for '$Name' not found in any bucket" -ForegroundColor Red; exit 1 }

if ($plan.Version -eq 'nightly' -or $plan.Map.Count -eq 0) {
    if ($plan.Version -eq 'nightly') {
        Write-Host "[$Name] nightly build: version is resolved at download time, delegating untouched" -ForegroundColor DarkGray
    } else {
        Write-Host "[$Name] no GitHub-hosted url in manifest, delegating untouched" -ForegroundColor DarkGray
    }
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 $Cmd $Name @args2 } @{ Label = $Name })) {
        Show-DownloadFailure $Name $plan.Version @() @()
        exit 1
    }
    exit 0
}

$dlStep = @()
foreach ($a in $args2) { if ($a -ne '-f' -and $a -ne '--force' -and $a -ne '') { $dlStep += $a } }
if (!(Invoke-GhPlan $plan $dlStep)) { exit 1 }

if ($Cmd -eq 'install') {
    Write-Host "[$Name] installing from cache" -ForegroundColor Cyan
    $inArgs = @()
    foreach ($a in $args2) { $inArgs += $a }
    if (!$noUpdate) { $inArgs += '-u' }
    if (!(Invoke-ScoopWithRetry { & $scoopPs1 install $Name @inArgs } @{ Label = $Name; Version = $plan.Version; Tracked = $plan.Tracked })) { exit 1 }
    exit $LASTEXITCODE
}
Write-Host "[$Name] cache ready; now run: scoop install $Name" -ForegroundColor Green
