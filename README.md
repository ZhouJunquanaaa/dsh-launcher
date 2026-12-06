# dsh-luncher

Windows 图形界面启动器（C# 进程内宿主 + PowerShell / WPF），用于统一管理多个 **DeepSeek Harness (`dsh`)** 实例、版本、Node.js 运行环境、npm 镜像源与独立插件。

![界面截图](screenshot.png)

> 图标是一只原创的白色小鲸鱼（蓝色渐变底），**不是** DeepSeek 官方吉祥物。DeepSeek 的[品牌指南](https://github.com/deepseek-ai/deepseek-harness/blob/master/BRAND_GUIDELINES.md)要求第三方项目避免使用官方素材，以免被误认为官方背书。

---

## 核心特性

- **三段式现代界面与原生进程体验**：顶部导航拆分为 **「实例管理」**、**「版本管理」**、**「环境设置」** 三个宽敞工作页，搭配现代无边框圆角卡片弹窗、自定义圆角右键菜单、细腻动效与浅色 / 深色主题一键切换；通过原生进程内宿主直接以单个 **`dsh-luncher.exe`** 进程运行并显示 APP 图标，无后台 PowerShell 进程。
- **多版本 `dsh` 并存**：通过 `npm --prefix` 将不同发布版（`latest` / `next` / `alpha`）隔离安装到 `versions\` 目录，不影响全局 npm；也支持直接挂载本地 `deepseek-harness` 源码目录运行。
- **自动搜索与自由切换 Node.js 版本**：自动发现本机 `fnm` / `nvm` / `Volta` / `nvs` / `mise` / `Scoop` / 系统安装 / `PATH` 中的 `node.exe`（自动解析 junction 去重、按版本倒序排列），支持全局切换与**按实例单独指定 Node 版本**，即使全局 `PATH` 未配置 `node`/`npm` 也能正常启动与安装。
- **灵活的四种配置模式**：默认推荐 **「桌面模型与工作区（插件独立）」** 模式——实时互通桌面端 `~/.dsh` 的工作区与会话、自动同步桌面端全部模型配置与凭证，同时将插件与 `node_modules` 100% 隔离在各实例目录下。
- **跨版本实例一键迁移插件**：支持将一个实例（或桌面端）已安装的插件勾选迁移到另一个版本实例，支持「自动匹配目标 dsh 版本」策略与自定义插件配置合并，全程后台异步执行。
- **应用内轻量热更新**：标题栏独立的「检查 APP 更新」按钮在发现新版本时自动切换为高亮的 **「升级到 vX.Y.Z」**，点击后后台下载轻量热更新包，校验语法与 XAML 后替换程序文件并自动重启，无需重跑安装向导，失败自动回滚。
- **后台无卡顿删除**：删除版本或实例时，目录大小后台异步统计；确认删除后通过同盘原子重命名秒移入 `.trash\` 立刻刷新界面，实际文件清理由后台线程安全执行（支持超长路径、只读文件，且不递归误删共享目录 junction）。

---

## 安装与使用

### 方式一：安装程序（推荐）

前往 [Releases](https://github.com/ZhouJunquanaaa/dsh-launcher/releases) 下载最新的 `dsh-luncher-setup-*.exe` 双击安装。装完后桌面与开始菜单会生成「dsh-luncher」快捷方式。

安装向导可分别指定两个目录：

| 页面 | 默认位置 | 用途 |
|---|---|---|
| 安装位置 | `D:\dsh-luncher`（无 D 盘时退回 `%LOCALAPPDATA%\Programs\dsh-luncher`） | 程序文件，约 2 MB |
| 数据目录 | `<安装目录>\data` | 已下载的 dsh 版本、实例配置、日志 |

支持静默安装：

```powershell
.\dsh-luncher-setup-3.4.0.exe /VERYSILENT /DIR="D:\Apps\dsh-luncher" /DATADIR="D:\Apps\dsh-luncher\data"
```

- 按当前用户安装，无需管理员权限。
- 卸载时会询问是否删除数据目录（默认**不删**，方便重装保留数据）。

### 方式二：免安装 / 便携模式

克隆仓库或解压便携包后，直接双击 `dsh-luncher.exe`（或 `dsh-luncher.cmd`），数据会保存在程序所在目录旁。

> **无黑框、无后台 PowerShell 进程**：`dsh-luncher.exe` 是一个原生 64 位进程内宿主（源码在 [installer/launcher.cs](installer/launcher.cs)），内嵌 APP 图标与 `PerMonitorV2` 高分屏清单，直接在 `dsh-luncher.exe` 进程内承载 WPF 界面与脚本逻辑，任务管理器只显示 `dsh-luncher` 及其图标，不会产生额外的 `pwsh.exe` / `powershell.exe` 后台进程。

---

## 运行前置要求

| 依赖 | 用途 | 检查命令 |
|---|---|---|
| Windows 10 / 11 (x64) | 运行环境（自带 .NET Framework 4.8 与 WPF，**无需额外安装 PowerShell 7**） | — |
| Node.js | 运行 `dsh`（支持 fnm / nvm 等，无需在全局 PATH 中） | `node -v` |
| pnpm 11+ | 仅挂载 `deepseek-harness` 源码模式构建时需要 | `pnpm -v` |

---

## 功能指南

### 1. 实例管理（首页）

| 操作 | 说明 |
|---|---|
| **启动** / **停止** / **打开网页** | 以独立 `DSH_HOME` 运行 `dsh web --port <端口> --no-open`，自动从日志提取带 `token` 的本地地址并打开浏览器；**双击实例行**可快速启动或打开网页 |
| **+ 新增实例** | 选择已安装的 dsh 版本、端口、工作目录、Node 版本与配置来源创建实例 |
| **添加源码** | 挂载本地 `deepseek-harness` 仓库目录，以 `node --import tsx/esm apps\cli\src\bin.ts web` 直跑源码 |
| **迁移插件** | 将一个实例（或桌面端）已安装的插件勾选迁移到目标实例；支持「自动匹配目标 dsh 版本」或「保持源版本」，后台调用目标版本的 `dsh plugin add` 并合并 `bundles` 与自定义插件配置 |
| **改端口** / **删除** / **导入本机** | 修改实例监听端口、后台无卡顿删除实例、扫描本机已安装的全局 `dsh` 生成实例 |
| **快捷环境条** | 首页顶部可直接下拉切换全局默认 Node、重新扫描本机 Node，并查看当前下载源与最新 dsh 版本 |

实例列表**右键菜单**支持：**启动 / 停止实例**、**打开网页**、**修改端口…**、**Node 版本**（为单个实例单独指定 Node 或跟随全局默认）、**迁移插件到其他实例…**、**从桌面端同步模型配置…**、**配置来源**、**打开实例目录**。修改正在运行中的实例配置时，会提示是否立即重启实例使其生效。

### 2. 配置来源模式

每个实例可在新增时或右键 → **配置来源** 中选择四种模式：

| 模式 | `DSH_HOME` | 工作区与会话 | 模型与凭证 | 插件与 `node_modules` |
|---|---|---|---|---|
| **桌面模型与工作区（插件独立·推荐）** | `instances\<名>\home` | `storages`/`sessions`/`attachments` 直连 `~/.dsh`（实时互通） | 首次自动导入桌面端模型与凭证；之后可在实例内自由增删改（支持右键手动重新同步） | **完全独立**（互不污染） |
| 独立配置 | `instances\<名>\home` | 自己一份 | 自己一份 | 自己一份 |
| 共享工作区 | `instances\<名>\home` | 多实例共用启动器内 `shared-*` 目录 | 各自独立 | 各自独立 |
| 完整桌面端配置 | `%USERPROFILE%\.dsh` | 与桌面端共用 | 与桌面端共用 | 与桌面端共用 |

### 3. 版本管理

- **已安装版本**：全高表格展示所有已装版本、完整性状态（`正常` / `不完整`）、关联实例数与位置，支持「用此版本建实例」与后台无卡顿「删除版本」。
- **安装新版本**：顶部展示 `latest` / `next` / `alpha` 三个 dist-tags，点「检查 dsh 更新」刷新版本列表，选择版本后点「下载并安装」即可安装到 `versions\<版本>\`。

### 4. 环境设置

- **Node.js 运行环境**：完整表格列出自动发现的所有本机 Node 版本（支持 `fnm`、`nvm`、`Volta`、`nvs`、`mise`、`Scoop`、系统安装、`PATH` 及自定义路径），支持双击或点「设为全局默认」、「重新扫描」、「浏览…」。
- **npm 下载源**：内置 **npm 官方**、**淘宝 npmmirror**、**腾讯云**、**华为云**，也支持直接输入任意自定义 registry URL；提供单源「测速」与一键「全部测速」。
- **启动器与目录**：查看安装目录、数据目录，一键打开数据目录或切换深色/浅色主题。

### 5. 应用内热更新

标题栏右上角的 **「检查 APP 更新」** 按钮会在启动时后台静默检查 GitHub 最新 Release，也可随时手动点击：

1. 发现新版本时，按钮自动变为蓝色高亮的 **「升级到 vX.Y.Z」**。
2. 点击确认后后台异步下载轻量热更新包（优先下载 Release 中的 `dsh-luncher-update-*.zip`，若未上传则自动回退到 GitHub tag 源码归档）。
3. 自动执行 PowerShell 语法与 `ui.xaml` 静态校验，仅替换白名单程序文件（绝不触碰 `data-dir.txt`、`settings.json`、`instances\`、`versions\`、`logs\`），出错自动回滚。
4. 替换完成后自动重启启动器生效（若当时有运行中的 dsh 实例，会询问是否一并停止、保留后台或延后重启）。

---

## 从源码运行与构建

### 1. 获取源码

```powershell
git clone https://github.com/ZhouJunquanaaa/dsh-launcher.git
cd dsh-launcher
```

### 2. 直接从源码运行（开发调试）

无需编译即可直接运行主脚本（便携模式，数据存放在当前仓库目录，已被 `.gitignore` 忽略）：

```powershell
# 启动图形界面
pwsh -NoProfile -ExecutionPolicy Bypass -File .\dsh-luncher.ps1

# 仅执行冒烟测试（验证 XAML 解析、实例加载、Node 自动扫描）
pwsh -NoProfile -ExecutionPolicy Bypass -File .\dsh-luncher.ps1 -SmokeTest

# 无界面扫描并导入本机已有 dsh 安装
pwsh -NoProfile -ExecutionPolicy Bypass -File .\dsh-luncher.ps1 -Import
```

修改界面配色只需编辑 [themes/light.xaml](themes/light.xaml) 与 [themes/dark.xaml](themes/dark.xaml)，修改界面布局编辑 [ui.xaml](ui.xaml)，主逻辑位于 [dsh-luncher.ps1](dsh-luncher.ps1)。

### 3. 构建可执行入口、安装包与热更新包

**构建环境依赖：**
- **PowerShell 7**（`pwsh`）
- **csc.exe**（Windows 自带的 .NET Framework 4 编译器，位于 `C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe`，无需额外安装）
- **Inno Setup 6**（编译安装向导）：
  ```powershell
  winget install JRSoftware.InnoSetup
  ```

**版本号管理：**
- 版本号以 [installer/dsh-luncher.iss](installer/dsh-luncher.iss) 顶部的 `#define AppVersion "x.y.z"` 为唯一来源。
- 运行构建脚本时会自动同步生成根目录的 `version.txt`。

**执行构建：**

```powershell
# 标准构建：编译 dsh-luncher.exe + 安装包 + 热更新包
pwsh -NoProfile -ExecutionPolicy Bypass -File .\installer\build.ps1

# 额外打一个免安装便携 zip 包
pwsh -NoProfile -ExecutionPolicy Bypass -File .\installer\build.ps1 -Portable
```

构建产物输出位置：

| 产物 | 路径 | 说明 |
|---|---|---|
| 无控制台入口 | `dsh-luncher.exe` | 由 `installer/launcher.cs` 编译，内置图标 |
| 安装程序 | `installer\Output\dsh-luncher-setup-<版本>.exe` | Inno Setup 6 安装包 |
| 热更新包 | `installer\Output\dsh-luncher-update-<版本>.zip` | 轻量更新包（约 430 KB），上传到 GitHub Release 供应用内热更新 |
| 便携包（可选） | `installer\Output\dsh-luncher-portable.zip` | 传 `-Portable` 时生成 |

### 4. 发布新版本到 GitHub

1. 修改 `installer/dsh-luncher.iss` 中的 `#define AppVersion`。
2. 运行 `pwsh -NoProfile -ExecutionPolicy Bypass -File .\installer\build.ps1`。
3. 提交代码并推送对应 tag（如 `v3.2.0`）：
   ```powershell
   git add .
   git commit -m "Release v3.2.0"
   git tag -a v3.2.0 -m "dsh-luncher 3.2.0"
   git push origin main
   git push origin v3.2.0
   ```
4. 在 GitHub Releases 基于该 tag 创建 Release，上传 `dsh-luncher-setup-<版本>.exe` 和 `dsh-luncher-update-<版本>.zip`。旧版启动器点击「检查 APP 更新」即可自动识别并热更新。

---

## 挂载 `deepseek-harness` 源码模式准备

如果你想让启动器直接运行本地的 `deepseek-harness` 源码仓库：

```powershell
# 1. 拉取源码（如本机 git clone 卡在 pack 下载，可用 codeload tarball）
curl.exe -L https://codeload.github.com/deepseek-ai/deepseek-harness/tar.gz/refs/heads/master -o dsh.tgz
mkdir deepseek-harness
tar -xzf dsh.tgz -C deepseek-harness --strip-components=1

# 2. 安装依赖（Node 26 已移除 corepack，pnpm 需单独安装）
npm i -g pnpm@11.28.5
cd deepseek-harness
pnpm install

# 3. 构建产物（tarball 目录无 .git，需手动提供 commit hash）
$env:DSH_CLIENT_COMMIT_HASH = 'fcc0ad4'
pnpm run build:artifacts
```

完成后在启动器「实例管理」点击 **「添加源码」** 选中该目录即可。

---

## 仓库与数据目录结构

### 仓库源码结构

```text
dsh-launcher/
├── dsh-luncher.ps1          主程序（PowerShell 7 + WPF + 内置异步 C# 文件助手）
├── ui.xaml                  界面定义（三段式导航、实例/版本/设置页、可折叠日志）
├── themes/
│   ├── light.xaml           浅色主题色板
│   └── dark.xaml            深色主题色板
├── dsh-luncher.cmd          命令行便携启动入口
├── launcher.ico             应用图标
├── installer/
│   ├── launcher.cs          无控制台 WinExe 启动壳源码
│   ├── dsh-luncher.iss      Inno Setup 6 安装脚本（唯一版本号来源）
│   └── build.ps1            一键编译 exe / 安装包 / 热更新包 / 便携包
└── README.md
```

### 运行时数据目录结构

```text
<数据目录>/
├── settings.json            全局设置（主题、下载源、默认 Node 路径）
├── versions/<版本>/         通过启动器安装的 dsh（多实例共享）
├── instances/
│   └── <实例名>/
│       ├── instance.json    版本、端口、工作目录、Node 覆盖路径、配置来源模式
│       └── home/            实例独立的 DSH_HOME（配置、插件、工作区链接）
├── shared-workspaces/       「共享工作区」模式共用目录
├── shared-sessions/         「共享工作区」模式共用会话
├── logs/                    启动日志、安装日志、插件迁移日志、crash.log
└── .trash/                  后台异步清理暂存目录（启动时自动清扫残留）
```

---

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 打开网页提示无权限 / 未信任 | 缺少 URL 里的 `token` | 用启动器的「打开网页」按钮或双击实例行，不要手敲裸地址 |
| 安装插件报 `ERR_PNPM_UNEXPECTED_STORE` | 旧的 `~/.dsh\profiles\web\node_modules` 记录了另一个 pnpm store 路径 | 将实例右键切换为「桌面模型与工作区（插件独立·推荐）」并重启实例；或删除残留的 `~/.dsh\profiles\web\node_modules` |
| 切换配置来源 / Node / 端口后未生效 | 实例当时正在运行，旧进程仍沿用启动时的环境变量 | 停止并重新启动该实例（v3.1.0+ 会自动弹窗提示一键重启） |
| 界面异常或报错 | 运行时未捕获异常 | 查看 `<数据目录>\logs\crash.log` |
| 源码构建报 `git rev-parse HEAD` 失败 | tarball 解压目录无 `.git` | 构建前设 `$env:DSH_CLIENT_COMMIT_HASH='fcc0ad4'`（任意 7–40 位十六进制） |

---

## License

MIT，详见 [LICENSE](LICENSE)。
