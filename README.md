# scoop-gh-proxy

让 Scoop 下载 GitHub 资源时走 URL 前缀网关（默认 `https://gh-proxy.com`）的 scoop 子命令插件。

Scoop 本身没有 URL 改写能力，Clash 之类的 L3/L4 代理也做不到 —— 前缀网关是 `https://<网关>/<完整原 URL>` 形式的转发器，改写点只能在「发起方拼 URL 的那一层」。本插件挂在 Scoop 官方的子命令扩展点上（`lib/commands.ps1` 的 `command_files` 会扫描 `~/scoop/shims/scoop-*.ps1`），不改动 Scoop 任何源码。为什么只有这一个口子，见下面「为什么必须做成子命令」。

## 安装

```powershell
scoop bucket add 3rd https://github.com/Weidows-projects/scoop-3rd
scoop install scoop-gh-proxy
```

装好后 `scoop gh` 即可用，`scoop uninstall scoop-gh-proxy` 会一起清掉 shim。

## 用法

```powershell
scoop gh install <app>                    # 一步：灌缓存 + 安装
scoop gh download <app>                   # 只下载到 ~/scoop/cache
scoop gh update <app>                     # 一步：灌新版本缓存 + 更新
scoop gh update '*'                       # 更新所有已装 app（逐个预下载）
scoop gh update                           # 只更新 scoop 本体与 bucket（纯 git 流量）
scoop gh install <app> --proxy=https://ghfast.top
scoop gh install <app> --retries=3        # 下载失败时的重试次数（默认 2）
scoop gh install <app> --no-retry         # 不重试
scoop gh install <app> --fallback-proxy=http://127.0.0.1:7890   # 指定重试时用的本地代理
scoop gh install <app> --no-fallback-proxy                      # 重试时只原样重来，不切换代理
```

参数会原样透传给底层的 `scoop download` / `scoop install` / `scoop update`，例如 `-a 64bit`、`-s`、`-f`、`-g`。

## 工作原理

1. 读 bucket 里的 manifest，把 GitHub 家族主机（`github.com`、`raw.githubusercontent.com`、`codeload.github.com`…）的 `url` 改写成 `<网关>/<原 url>`，写到 `%TEMP%\scoop-gh\<app>.json`
2. 调 `scoop download <临时 manifest>` —— 用官方下载器和 sha256 校验，不改内容
3. 按 `lib/core.ps1` 的 `cache_path` 规则，把缓存文件从「改写后 url 的 key」改回「原始 url 的 key」

第 3 步是关键：改完之后 `scoop install <app>` / `scoop update <app>` 会直接 `Loading ... from cache`，而且应用仍挂在原 bucket 上（不像 `scoop install <临时 json>` 会把 Source 记成临时路径）。

重复执行不会重复下载：下载前先按「原始 url 的 key」预检，全部命中就跳过（`-f` 可强制）；如果发现上一次留下的「前缀 url 的 key」副本，会顺手删掉，缓存里始终只有一份。

选中的 manifest 与 `scoop cat` / `scoop install` 一致：多个 bucket 装了同名 manifest 时（例如 `3rd` 和 `sdoog` 都有 `StarRailCopilot`），按 `lib/buckets.ps1` 的 `Get-LocalBucket` 顺序（`buckets.json` 里的 known bucket 前插，其余按目录名排序）取第一个命中，不会把多份 manifest 混在一起。

不含 GitHub 主机 URL 的包（`nodejs.org`、`aka.ms` 之类）会自动原样委托给普通 `scoop install`，不会被改写打断。

## update 和 install 差在哪

`update` 只是在同一套「改写 → 预下载 → 缓存 key 回正」之上，多做了几件 scoop 自己不会做的事：

| 环节 | 做法 | 为什么 |
|---|---|---|
| 版本比对 | 读 `apps\<app>\current\scoop-manifest.json` 的 `version`，和 bucket 里的相同就不下载（`-f` 除外） | 不然「已经最新」也会白下一遍 |
| 架构 | 显式按 `scoop-install.json` 里记的 `architecture` 预下载 | `libexec/scoop-update.ps1` 的 `update()` 沿用首次安装的架构，不用本机默认架构；架构猜错缓存 key 就对不上 |
| `-k/--no-cache` | 直接原样委托给 scoop | 预灌的缓存会被忽略，改写就白费 |
| `*` / `-a` | 遍历 `apps\` 下所有已装 app（排除 scoop 本体），逐个比对版本并预下载，最后一次性 `scoop update '*'` | 一次搞定全部；某个 app 预下载失败会列出来并继续，那个包由 scoop 自己直连下 |
| nightly / 从 url 装的（`scoop install foo@1.2.3`） | 原样委托 | 版本在下载时才解析 / manifest 不在 bucket 里（scoop 自己也不会更新这类安装） |
| `scoop hold` 住的 app | 跳过预下载 | scoop 本来就不会更新它 |

单个 app 预下载失败时**不会**继续进 `scoop update`，而是直接报错退出，避免悄悄退回直连、让你以为走了网关。

## 失败重试

Scoop 的下载链路没有重试：`lib/download.ps1:22-28` 一捕获异常就 `error` + `abort`，一次中断即整体失败。而实际下载里 TLS 握手中断是常态：本机实测 `update.code.visualstudio.com` 四次里有一次的握手直接被重置，直连和走本地代理都一样。

所以本插件在调 `scoop` 之后加了一层有限次数的重试（默认 2 次，共 3 次尝试）：

| 第几次 | 链路 |
|---|---|
| 1 | 完全按调用方的原状态（不改任何代理设置） |
| 2 | 换成探测到的本地 HTTP 代理（env 里的 `HTTPS_PROXY`，否则探测 `127.0.0.1:7890/7897/10809`） |
| 3 | 显式清掉代理直连 |

每次重试前只清「不完整」的缓存（存在 `.download` / `.aria2` 控制文件的那份），已完整的文件保留、由 scoop 自己复核 hash。结束时还原调用方原有的代理设置。

全部尝试失败时会列出还缺哪些 url，并且单独列出**没有改写**的非 GitHub 源——网关不覆盖这些主机，它们失败要单独排查。

## 为什么必须做成子命令（Scoop 的扩展点排查）

Scoop 没有插件系统，也没有下载层 hook。子命令注入是唯一可用的扩展点，而且它是官方有意设计的，不是绕过去。

以下基于 Scoop v0.6.0 官方库（`https://github.com/ScoopInstaller/Scoop`）实测：

| 可能的扩展点 | 是否存在 | 为什么不能用 |
|---|---|---|
| 插件系统 | 不存在 | `grep -rn -i 'plugin' lib/ libexec/ bin/` 零命中 |
| 下载 hook / 中间件 | 不存在 | 全仓 `hook` 只有 6 处，全是 manifest 的 `pre_install` / `post_install` / `pre_uninstall` / `post_uninstall` |
| `scoop config` 里改写 URL 的键 | 不存在 | 共 36 个 key，没有一个是改写 URL 的 |
| manifest 的 `mirror` / `fallback` 字段 | 不存在 | `lib/manifest.ps1` 里 url 相关字段只有 `'url'` |
| `PROXY` 配置 | 存在，但不对 | `lib/download.ps1:560 setup_proxy` 设的是 `[net.webrequest]::defaultwebproxy`，网络层代理，不改 URL |
| `PRIVATE_HOSTS` | 存在，但不对 | `lib/download.ps1:107` 只往请求头里塞 headers，不动 URL |
| 环境变量 | 不对 | 只有 `SCOOP_CACHE` / `SCOOP_DEBUG` / `SCOOP_GH_TOKEN` / `SCOOP_GLOBAL` |

`bin/scoop.ps1:4-7` 是硬编码 dot-source 四个 lib，`lib/` 下 19 个文件没有任何 glob 加载；`libexec/scoop-*.ps1` 也是固定清单。下载链路 `Invoke-ScoopDownload` → `Invoke-CachedDownload` → `Start-Download` → `Invoke-Download` 全程没有外部插入点。

manifest 的 `pre_install` / `post_install`（`lib/install.ps1:143 Invoke-HookScript`）也帮不上——它在 `Invoke-ScoopDownload` 之后才跑，那时文件已经下完了。

### 唯一的口子

```powershell
function command_files {
    (Get-ChildItem "$PSScriptRoot\..\libexec") + (Get-ChildItem "$scoopdir\shims") |
    Where-Object 'scoop-.*?\.ps1$' -Property Name -Match
}
```

`lib/commands.ps1:5-8` 同时扫 `libexec\` 和 `$scoopdir\shims\`，后者就是留给第三方子命令的。出处是 https://github.com/ScoopInstaller/Scoop/issues/304 「Extending scoop with custom commands」（2015-03-26 关闭），提议原文：

> I propose that scoop be extended so that can run any commands called `scoop-*` … instead we could just walk the `$env:scoop/shims` path which will be much quicker. Additionally scoop commands could be installed using scoop itself eg. `scoop install scoop-foo` by having a manifest with `"bin": "scoop-foo.ps1"`.

提交历史对得上：`e6e4b749 Added support for custom commands` → `7959c1cf Revert` → `53a6c680`（改用 `$scoopdir`）落地。

官方自己的 `scoop alias`（`libexec/scoop-alias.ps1` → `lib/commands.ps1:add_alias`）就是往 `shims\scoop-<name>.ps1` 写脚本，机制完全相同。所以本插件的做法和官方 `scoop alias` 是同一层的东西。

### 上游对这个需求的态度

社区要了五年，官方一直不做：

- https://github.com/ScoopInstaller/Scoop/issues/4264 「[Feature Request]: Fallback/mirrors/redirecting URLs」— **仍 open**，2021-02 开的，最新一条 2025-06-13 还在要
- https://github.com/ScoopInstaller/Scoop/pull/4406 「Feature/support mirror configuration」— **closed 未合并**。作者的做法正是读 `config.json` 的 `mirrors` map 改写 url；维护者让他去提 mirror，作者回「What I want is to change the location of the package download through configuration」，然后 PR 就死了
- https://github.com/ScoopInstaller/Scoop/issues/3858 「Redirecting a package URL」— closed
- https://github.com/ScoopInstaller/Scoop/issues/4539 「Fallback urls when primary url is unavailable」— closed

### 三种可能的落点

1. 自建子命令（`scoop gh install`）—— 本项目，官方语义内，`scoop update` 不覆盖
2. 改 `lib/core.ps1` 加 URL 前缀改写 —— 唯一能让普通 `scoop install` 自动生效的路，但每次 `scoop update` 都被 `git reset --hard origin/master` 冲掉
3. 等官方做（issue #4264 已挂五年）

> 国内常见的 gitee 镜像版 `scoop-installer/scoop` 恰恰打了这个补丁（`lib/core.ps1` 的 `Url_Proxy()` / `uProxy()`，`lib/download.ps1:91` 调用）。它不可用是因为按目标 IP **全量**前缀（非中国 IP 一律加），会打断 `nodejs.org`、`aka.ms` 等非 GitHub 源；但它证明这条路技术上成立，只是官方不接受。

## 已验证

```
$ scoop gh download dust
[dust] rewriting 1 url(s) -> https://gh-proxy.com
INFO  Downloading 'dust' [64bit]
dust-v1.2.8-x86_64-pc-windows-msvc.zip (1.0 MB) [====] 100%
Checking hash of dust-v1.2.8-x86_64-pc-windows-msvc.zip... OK.
[dust] cache -> dust#1.2.8#c69fdbb.zip
[dust] cache ready; now run: scoop install dust

$ scoop gh download dust          # 第二次
[dust] rewriting 1 url(s) -> https://gh-proxy.com
[dust] already cached, skip download
```

`c69fdbb` 正是 `sha256(原始 url)[:7]`，所以后续 `scoop install dust` 命中缓存。

update（本机实测，`viu` 1.5.1 → 1.6.1）：

```
$ scoop gh update viu
[viu] rewriting 1 url(s) -> https://gh-proxy.com
INFO  Downloading 'viu' [64bit]
Downloading https://gh-proxy.com/https://github.com/atanunq/viu/releases/download/v1.6.1/viu-x86_64-pc-windows-msvc.exe#/viu.exe (3.4 MB)...
Checking hash of viu-x86_64-pc-windows-msvc.exe... OK.
[viu] cache -> viu#1.6.1#1a9ef43.exe
viu: 1.5.1 -> 1.6.1
Updating 'viu' (1.5.1 -> 1.6.1)
Loading viu-x86_64-pc-windows-msvc.exe from cache     # 没走直连
'viu' (1.6.1) was installed successfully!

$ scoop gh update viu            # 第二次
[viu] already at 1.6.1, nothing to pre-cache
viu: 1.6.1 (latest version)
```

## 自动补全（配合 scoop-completion）

补全功能已包含在本 app 里（`psmodule` 声明），安装后 `scoop gh` 的子命令、包名、开关都能 Tab 补全。

前提：装 `scoop-completion`，并且**导入顺序必须是先它、后本模块**：

```powershell
Import-Module scoop-completion
Import-Module scoop-gh-proxy
```

原因：PowerShell 对同一个 native command 只保留**最后一个** `Register-ArgumentCompleter`，scoop-completion 自己的补全器不认识 `gh`（它的 `ScoopCommands` 是硬编码表、没有扩展 API），所以本模块注册一个补全器，把非 `gh` 的行原样转发回它的 `ScoopTabExpansion`。顺序反了就会被 scoop-completion 静默覆盖。

支持：

| 输入 | 补全内容 |
|---|---|
| `scoop gh ` | `download` `install` `update` |
| `scoop gh download du` | 包名（远端 bucket + 已装） |
| `scoop gh update ` | 已装的包名 + `*` |
| `scoop gh install dust -` | `--arch --force --global --independent --no-cache --no-update-scoop --proxy --skip-hash-check` |
| `scoop gh update dust -` | `--all --force --global --independent --no-cache --quiet --proxy --skip-hash-check`（没有 `--arch`） |
| `scoop gh install dust --arch ` | `32bit 64bit arm64` |
| `scoop gh install dust --arch=` | `--arch=32bit --arch=64bit --arch=arm64` |

## 注意

- 脚本文件必须存成 **UTF-8 带 BOM**。无 BOM 时 PS 5.1 会把中文注释按 ANSI 解码，在 `param()` 的 `)` 处报 `ParserError: UnexpectedToken`。
- 运行时输出一律用英文：脚本注释可以是中文，但 `Write-Host` 的内容走控制台编码，中文在 MSYS/Git Bash 之类的管道里会变乱码。
- `param()` 里的位置参数不能叫 `$Action` / `$App`：PowerShell 会把 `-a` 当成这俩的前缀，报 `parameter name 'a' is ambiguous`，而 `-a` 正是 scoop 自己的 `--all` / `--arch`。现在叫 `$Cmd` / `$Name`。
- `scoop update` 和 `scoop download` 的 `-a` 含义不同（前者 `--all`，后者 `--arch` 且要带值），`scoop update` 也不支持 `--arch` / `-u` / `-g` 以外的 download 开关；脚本里分开解析后再各自透传。update 的架构固定沿用首次安装，想换架构得重新 `scoop install`。
- 传给重试包装的 scriptblock 里别用和包装函数参数相近的变量名：PowerShell 的 scriptblock 不是闭包，它在**调用处**的作用域链里查变量（踩过一次 `$step` 撞上参数 `$Step`，`@step` 把 scriptblock 文本当参数塞给 scoop）。
- **`scoop gh` 失败时 `$LASTEXITCODE` 仍是 0**，这是 scoop 本体的问题：`bin/scoop.ps1:41-48` 对子命令只 `exec` 不 `exit`，`scoop install 不存在的包` 也返回 0。要在脚本里判成败，抓输出里的 `cache ready` / `installed successfully`。
- 网关对非 GitHub 主机普遍返回它自己的 404 页，所以不要把网关设成系统级反代或 PAC 默认出口。
- 不会影响 `git clone` / bucket 更新这类 git 流量，那属于另一个改写点（`git config url.<网关>/<前缀>.insteadOf`，注意它会连 push 一起改写）。

## License

MIT
