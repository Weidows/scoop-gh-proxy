# scoop-gh-proxy

让 Scoop 下载 GitHub 资源时走 URL 前缀网关（默认 `https://gh-proxy.com`）的 scoop 子命令插件。

Scoop 本身没有 URL 改写能力，Clash 之类的 L3/L4 代理也做不到 —— 前缀网关是 `https://<网关>/<完整原 URL>` 形式的转发器，改写点只能在「发起方拼 URL 的那一层」。本插件挂在 Scoop 官方的子命令扩展点上（`lib/commands.ps1` 的 `command_files` 会扫描 `~/scoop/shims/scoop-*.ps1`），不改动 Scoop 任何源码。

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
scoop gh install <app> --proxy=https://ghfast.top
```

参数会原样透传给底层的 `scoop download` / `scoop install`，例如 `-a 32bit`、`-s`。

## 工作原理

1. 读 bucket 里的 manifest，把 GitHub 家族主机（`github.com`、`raw.githubusercontent.com`、`codeload.github.com`…）的 `url` 改写成 `<网关>/<原 url>`，写到 `%TEMP%\scoop-gh\<app>.json`
2. 调 `scoop download <临时 manifest>` —— 用官方下载器和 sha256 校验，不改内容
3. 按 `lib/core.ps1` 的 `cache_path` 规则，把缓存文件从「改写后 url 的 key」改回「原始 url 的 key」

第 3 步是关键：改完之后 `scoop install <app>` 会直接 `Loading ... from cache`，而且应用仍挂在原 bucket 上（不像 `scoop install <临时 json>` 会把 Source 记成临时路径）。

重复执行不会重复下载：下载前先按「原始 url 的 key」预检，全部命中就跳过（`-f` 可强制）；如果发现上一次留下的「前缀 url 的 key」副本，会顺手删掉，缓存里始终只有一份。

不含 GitHub 主机 URL 的包（`nodejs.org`、`aka.ms` 之类）会自动原样委托给普通 `scoop install`，不会被改写打断。

## 已验证

```
$ scoop gh download dust
[dust] rewriting 3 url(s) -> https://gh-proxy.com
Downloading https://gh-proxy.com/https://github.com/bootandy/dust/releases/download/v1.2.8/dust-v1.2.8-x86_64-pc-windows-msvc.zip (1.0 MB)...
Checking hash of dust-v1.2.8-x86_64-pc-windows-msvc.zip... OK.
[dust] cache -> dust#1.2.8#c69fdbb.zip
```

`c69fdbb` 正是 `sha256(原始 url)[:7]`，所以后续 `scoop install dust` 命中缓存。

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
| `scoop gh ` | `download` `install` |
| `scoop gh download du` | 包名（远端 bucket + 已装） |
| `scoop gh install dust -` | `--arch --force --global --independent --no-cache --no-update-scoop --proxy --skip-hash-check` |
| `scoop gh install dust --arch ` | `32bit 64bit arm64` |
| `scoop gh install dust --arch=` | `--arch=32bit --arch=64bit --arch=arm64` |

## 注意

- 脚本文件必须存成 **UTF-8 带 BOM**。无 BOM 时 PS 5.1 会把中文注释按 ANSI 解码，在 `param()` 的 `)` 处报 `ParserError: UnexpectedToken`。
- 网关对非 GitHub 主机普遍返回它自己的 404 页，所以不要把网关设成系统级反代或 PAC 默认出口。
- 不会影响 `git clone` / bucket 更新这类 git 流量，那属于另一个改写点（`git config url.<网关>/<前缀>.insteadOf`，注意它会连 push 一起改写）。

## License

MIT
