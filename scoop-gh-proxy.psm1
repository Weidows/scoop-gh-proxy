# scoop-gh-completion — 给 scoop-completion 补上 `scoop gh` 的补全
# 依赖：scoop-completion（https://github.com/batkiz/scoop-completion）
#
# scoop-completion 的命令表是硬编码的，没有扩展 API，且 PowerShell 对同一个
# native command 重复 Register-ArgumentCompleter 时是「后者替换前者」而不是叠加，
# 所以这里注册自己的补全器，把非 `gh` 的行原样交回 scoop-completion 的
# ScoopTabExpansion 处理。

#Requires -Version 5.0

if (-not (Get-Module scoop-completion)) {
    try { Import-Module scoop-completion -ErrorAction Stop } catch { }
}

# scoop gh 支持的开关（与 scoop-gh-proxy 实际透传的一致）
# update 的开关表和 download / install 不同：-a 在 update 里是 --all，
# 而 update 不认 -u / --arch（架构沿用首次安装时记下的），所以分开列。
$script:GhSubcommands = @('download', 'install', 'update')
$script:GhParams = @{
    download = @{
        Long  = @('--arch', '--force', '--skip-hash-check', '--no-update-scoop',
            '--proxy', '--retries', '--no-retry', '--fallback-proxy', '--no-fallback-proxy')
        Short = @('-a', '-f', '-s', '-u')
    }
    install  = @{
        Long  = @('--arch', '--force', '--skip-hash-check', '--no-update-scoop', '--global',
            '--independent', '--no-cache', '--proxy',
            '--retries', '--no-retry', '--fallback-proxy', '--no-fallback-proxy')
        Short = @('-a', '-f', '-s', '-u', '-g', '-i', '-k')
    }
    update   = @{
        Long  = @('--force', '--skip-hash-check', '--global', '--independent', '--no-cache',
            '--quiet', '--all', '--proxy',
            '--retries', '--no-retry', '--fallback-proxy', '--no-fallback-proxy')
        Short = @('-f', '-s', '-g', '-i', '-k', '-q', '-a')
    }
}

function script:Get-GhParams($sub) {
    if ($script:GhParams.ContainsKey($sub)) { return $script:GhParams[$sub] }
    return @{ Long = @(); Short = @() }
}

function script:Get-ScoopAliasNames {
    @('scoop', 'scoop.ps1', 'scoop.cmd') +
    @(Get-Alias -ErrorAction SilentlyContinue | Where-Object { $_.Definition -eq 'scoop' } |
        Select-Object -ExpandProperty Name)
}

# 交给 scoop-completion 处理（保留它原有的全部行为）
function script:Invoke-ScoopCompletion($argList) {
    $mod = Get-Module scoop-completion
    if (-not $mod) { return @() }
    & $mod { param($a) ScoopTabExpansion $a } $argList
}

function script:Get-GhPackages($filter) {
    $mod = Get-Module scoop-completion
    if (-not $mod) { return @() }
    & $mod {
        param($f)
        @(ScoopRemotePackages $f) + @(ScoopLocalPackages $f)
    } $filter | Where-Object { $_ } | Sort-Object -Unique
}

# scoop gh update 只对已装的 app 有意义
function script:Get-GhInstalledPackages($filter) {
    $mod = Get-Module scoop-completion
    if (-not $mod) { return @() }
    & $mod { param($f) @(ScoopLocalPackages $f) } $filter | Where-Object { $_ } | Sort-Object -Unique
}

function script:Get-GhCompletion($argList) {
    $words = @($argList -split '\s+' | Where-Object { $_ })

    # 只有 gh 打头才接管；其余交回 scoop-completion
    if ($words.Count -eq 0 -or $words[0] -ne 'gh') {
        return (Invoke-ScoopCompletion $argList)
    }

    $tail = $argList -replace '^\s*gh\s*', ''
    $tailWords = @($tail -split '\s+' | Where-Object { $_ })
    $endsWithSpace = $argList -match '\s$'

    # scoop gh <TAB>
    if ($tailWords.Count -eq 0) {
        return $script:GhSubcommands
    }

    $sub = $tailWords[0]
    $rest = @()
    if ($tailWords.Count -gt 1) { $rest = $tailWords[1..($tailWords.Count - 1)] }

    # 子命令本身还没打完：scoop gh ins<TAB>
    if ($tailWords.Count -eq 1 -and -not $endsWithSpace) {
        return $script:GhSubcommands | Where-Object { $_ -like "$sub*" }
    }

    if ($sub -notin $script:GhSubcommands) { return @() }
    $params = Get-GhParams $sub
    $isUpdate = $sub -eq 'update'

    # 最后一个 token 是正在补全的词
    $last = if ($endsWithSpace) { '' } else { $rest[-1] }
    $prior = if ($endsWithSpace) { $rest } elseif ($rest.Count -gt 1) { $rest[0..($rest.Count - 2)] } else { @() }

    # 上一个词是 --arch / -a → 补架构值（update 的 -a 是 --all，不补架构）
    if (!$isUpdate -and $prior.Count -ge 1 -and $prior[-1] -in @('-a', '--arch')) {
        return @('32bit', '64bit', 'arm64') | Where-Object { $_ -like "$last*" }
    }

    # 正在补 --xxx=<TAB>
    if (!$isUpdate -and $last -match '^--arch=') {
        return @('32bit', '64bit', 'arm64') | ForEach-Object { "--arch=$_" } |
            Where-Object { $_ -like "$last*" }
    }
    if ($last -match '^--proxy=') {
        return @('--proxy=https://gh-proxy.com')
    }
    if ($last -match '^--fallback-proxy=') {
        return @('--fallback-proxy=http://127.0.0.1:7890')
    }
    if ($last -match '^--retries=') {
        return @('--retries=2')
    }

    # 正在补开关
    if ($last.StartsWith('-')) {
        return @(
            ($params.Long | Where-Object { $_ -like "$last*" })
            ($params.Short | Where-Object { $_ -like "$last*" })
        ) | Where-Object { $_ } | Sort-Object -Unique
    }

    # 包名已经给过了：后续只补开关，别再重复补包名
    $appGiven = @($prior | Where-Object { $_ -notlike '-*' }).Count -ge 1
    if ($appGiven) {
        return @($params.Long) + @($params.Short) |
            Where-Object { $_ -like "$last*" } | Sort-Object -Unique
    }

    # 补包名：update 只列已装的（外加 '*'），download / install 用远端 + 本地
    if ($isUpdate) {
        $pkgs = @(Get-GhInstalledPackages $last) + @('*')
        return $pkgs | Where-Object { $_ -like "$last*" } | Sort-Object -Unique
    }
    return (Get-GhPackages $last)
}

Register-ArgumentCompleter -Native -CommandName (Get-ScoopAliasNames) -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorColumn)

    $line = [string]$commandAst
    $line = $line.Substring(0, [Math]::Min($line.Length, $cursorColumn))
    $argList = (($line -replace '^\S+\s*') + ' ' * ($cursorColumn - $line.Length)).TrimStart()

    Get-GhCompletion $argList
}
