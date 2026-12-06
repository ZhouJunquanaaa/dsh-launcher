#Requires -Version 7.0
<#
    dsh-luncher（GUI）
    - 为每个实例维护独立的 DSH_HOME，互不污染配置/会话/凭证
    - 通过 npm --prefix 把指定版本的 dsh 装进 versions\ 目录，不影响全局 npm / nvm
    - 启动 dsh web 后轮询端口，就绪即打开浏览器
#>
[CmdletBinding()]
param([switch]$SmokeTest, [switch]$Import)

$ErrorActionPreference = 'Stop'

# 必须在加载 WPF 之前设 AppUserModelID：WPF 一加载就会建隐藏窗口，
# 之后进程的 AUMID 就锁定成 pwsh 的了，任务栏会一直显示 PowerShell 图标
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, Pack = 4)]
public struct PROPERTYKEY {
    public Guid fmtid;
    public uint pid;
}

[StructLayout(LayoutKind.Explicit)]
public struct PROPVARIANT {
    [FieldOffset(0)] public ushort vt;
    [FieldOffset(8)] public IntPtr pointerValue;
}

[ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPropertyStore {
    void GetCount(out uint cProps);
    void GetAt(uint iProp, out PROPERTYKEY pkey);
    void GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
    void SetValue(ref PROPERTYKEY key, ref PROPVARIANT pv);
    void Commit();
}

public static class DshTaskbar {
    [DllImport("shell32.dll")]
    static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, out IPropertyStore store);

    [DllImport("user32.dll")]
    public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr LoadImage(IntPtr hinst, string name, uint type, int cx, int cy, uint load);

    public const int WM_SETICON = 0x0080;
    public const uint IMAGE_ICON = 1;
    public const uint LR_LOADFROMFILE = 0x0010;

    // 进程级 AUMID 改不动（pwsh 启动时就定了），但可以给单个窗口挂 AUMID，
    // 任务栏据此分组并取对应快捷方式的图标和名字。
    public static bool SetWindowAppId(IntPtr hwnd, string appId) {
        Guid iid = typeof(IPropertyStore).GUID;
        IPropertyStore store;
        if (SHGetPropertyStoreForWindow(hwnd, ref iid, out store) != 0 || store == null) return false;

        var key = new PROPERTYKEY();
        key.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        key.pid = 5;

        var pv = new PROPVARIANT();
        pv.vt = 31;
        pv.pointerValue = Marshal.StringToCoTaskMemUni(appId);
        try {
            store.SetValue(ref key, ref pv);
            store.Commit();
        } finally {
            Marshal.FreeCoTaskMem(pv.pointerValue);
            Marshal.ReleaseComObject(store);
        }
        return true;
    }
}
'@ -ErrorAction Stop
} catch { }

if (-not ('DshFsHelper' -as [type])) {
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

public static class DshFsHelper {
    private static string NormalizeLongPath(string path) {
        if (string.IsNullOrEmpty(path)) return path;
        if (path.StartsWith(@"\\?\") || path.StartsWith(@"\\.\")) return path;
        string full = Path.GetFullPath(path);
        if (full.Length < 240) return full;
        if (full.StartsWith(@"\\")) return @"\\?\UNC\" + full.Substring(2);
        return @"\\?\" + full;
    }

    private static bool IsReparsePoint(string path) {
        try {
            var attrs = File.GetAttributes(path);
            return (attrs & FileAttributes.ReparsePoint) != 0;
        } catch {
            return false;
        }
    }

    public static Task<long> GetDirsSizeAsync(string[] paths, CancellationToken token) {
        return Task.Run(() => {
            long total = 0;
            if (paths == null) return total;
            var stack = new Stack<string>();
            foreach (var p in paths) {
                if (string.IsNullOrEmpty(p)) continue;
                try {
                    string np = NormalizeLongPath(p);
                    if (Directory.Exists(np) && !IsReparsePoint(np)) stack.Push(np);
                } catch { }
            }
            var opts = new EnumerationOptions {
                IgnoreInaccessible = true,
                RecurseSubdirectories = false,
                AttributesToSkip = 0
            };
            while (stack.Count > 0) {
                if (token.IsCancellationRequested) return total;
                string cur = stack.Pop();
                try {
                    foreach (var fi in new DirectoryInfo(cur).EnumerateFileSystemInfos("*", opts)) {
                        if (token.IsCancellationRequested) return total;
                        try {
                            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                            if ((fi.Attributes & FileAttributes.Directory) != 0) {
                                stack.Push(NormalizeLongPath(fi.FullName));
                            } else if (fi is FileInfo file) {
                                total += file.Length;
                            }
                        } catch { }
                    }
                } catch { }
            }
            return total;
        }, token);
    }

    private static void ClearReadOnly(string path, bool isDir) {
        try {
            var attrs = File.GetAttributes(path);
            if ((attrs & (FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.System)) != 0) {
                File.SetAttributes(path, isDir ? FileAttributes.Directory : FileAttributes.Normal);
            }
        } catch { }
    }

    private static void DeleteTreeInternal(string path) {
        string np = NormalizeLongPath(path);
        if (!Directory.Exists(np)) {
            if (File.Exists(np)) {
                ClearReadOnly(np, false);
                File.Delete(np);
            }
            return;
        }
        // 遇到 junction / symlink 直接删除链接本身，绝不递归删目标目录（保护共享工作区和共享会话）
        if (IsReparsePoint(np)) {
            Directory.Delete(np, false);
            return;
        }
        ClearReadOnly(np, true);
        var opts = new EnumerationOptions {
            IgnoreInaccessible = true,
            RecurseSubdirectories = false,
            AttributesToSkip = 0
        };
        foreach (var entry in new DirectoryInfo(np).EnumerateFileSystemInfos("*", opts)) {
            string child = NormalizeLongPath(entry.FullName);
            bool isDir = (entry.Attributes & FileAttributes.Directory) != 0;
            bool isReparse = (entry.Attributes & FileAttributes.ReparsePoint) != 0;
            if (isDir) {
                if (isReparse) {
                    Directory.Delete(child, false);
                } else {
                    DeleteTreeInternal(child);
                }
            } else {
                ClearReadOnly(child, false);
                File.Delete(child);
            }
        }
        Directory.Delete(np, false);
    }

    public static Task<string[]> DeletePathsAsync(string[] paths) {
        return Task.Run(() => {
            var failed = new List<string>();
            if (paths == null) return failed.ToArray();
            foreach (var raw in paths) {
                if (string.IsNullOrEmpty(raw)) continue;
                bool ok = false;
                for (int attempt = 0; attempt < 2 && !ok; attempt++) {
                    try {
                        DeleteTreeInternal(raw);
                        ok = true;
                    } catch {
                        if (attempt == 0) Thread.Sleep(250);
                    }
                }
                if (!ok && (Directory.Exists(NormalizeLongPath(raw)) || File.Exists(NormalizeLongPath(raw)))) {
                    failed.Add(raw);
                }
            }
            return failed.ToArray();
        });
    }
}
'@ -ErrorAction Stop
    } catch { }
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$script:Root = $PSScriptRoot

# 数据目录：安装器写下的 data-dir.txt 优先；没有就放在程序旁边（便携模式）
$dataFile = Join-Path $script:Root 'data-dir.txt'
$script:DataRoot = $script:Root
if (Test-Path $dataFile) {
    $configured = Get-Content $dataFile -Raw -ErrorAction SilentlyContinue
    if ($configured) {
        $configured = $configured.Trim()
        if ($configured) { $script:DataRoot = $configured }
    }
}

$script:SettingsPath  = Join-Path $script:DataRoot 'settings.json'
$script:LegacyConfig  = Join-Path $script:DataRoot 'launcher.json'
$script:VersionsRoot  = Join-Path $script:DataRoot 'versions'
$script:InstancesRoot = Join-Path $script:DataRoot 'instances'
$script:LogsRoot      = Join-Path $script:DataRoot 'logs'
$script:TrashRoot     = Join-Path $script:DataRoot '.trash'
$script:SeedFiles    = @('settings.yaml', '.credentials.yaml', '.env')
$script:Running      = @{}
$script:Install      = $null
$script:Tail         = @()
$script:Registry     = $null
$script:LastHash     = ''
$script:Headless     = $false
$script:NodeList     = @()
$script:UpdatingNodeCombo = $false
$script:HotUpdate    = $null
$script:AppUpdateCheck = $null
$script:PendingRestartVersion = $null
$script:SkipClosePrompt = $false
$script:BgDeletes    = New-Object System.Collections.Generic.List[object]
$script:PluginMigration = $null

foreach ($d in @($script:VersionsRoot, $script:InstancesRoot, $script:LogsRoot)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ------------------------------------------------------------------ 配置

$script:Registries = @(
    [pscustomobject]@{ Name = 'npm 官方'; Url = 'https://registry.npmjs.org/' }
    [pscustomobject]@{ Name = '淘宝 npmmirror'; Url = 'https://registry.npmmirror.com/' }
    [pscustomobject]@{ Name = '腾讯云'; Url = 'https://mirrors.cloud.tencent.com/npm/' }
    [pscustomobject]@{ Name = '华为云'; Url = 'https://repo.huaweicloud.com/repository/npm/' }
)

function Get-RegistryUrl {
    if ($script:Cfg -and $script:Cfg.registry) { return $script:Cfg.registry }
    return 'https://registry.npmjs.org/'
}

function Get-RegistryLabel ([string]$url) {
    foreach ($item in $script:Registries) {
        if ($item.Url -eq $url) { return $item.Name }
    }
    return $url
}

function Resolve-RegistryInput ([string]$text) {
    if (-not $text) { return $null }
    $text = $text.Trim()
    if ($text -match '^https?://') { return $text }
    foreach ($item in $script:Registries) {
        if ($item.Name -eq $text) { return $item.Url }
    }
    return $null
}

function Update-RegistryHint {
    $url = Get-RegistryUrl
    $label = Get-RegistryLabel $url
    if ($script:TxtRegistryHint) {
        if ($label -eq $url) {
            $script:TxtRegistryHint.Text = '当前：' + $url
        } else {
            $script:TxtRegistryHint.Text = '当前：' + $label + '  ' + $url
        }
        $script:TxtRegistryHint.ToolTip = $script:TxtRegistryHint.Text
    }
    if ($script:TxtQuickRegistry) { $script:TxtQuickRegistry.Text = '下载源：' + $label }
    if ($script:TxtVersionRegistry) { $script:TxtVersionRegistry.Text = '当前下载源：' + $label }
}

function Set-Registry ([string]$url) {
    if (-not $url) { return }
    if ($url -ne $script:Cfg.registry) {
        $script:Cfg.registry = $url
        Save-Config
        Append-Log ('下载源切换为 ' + $url + [Environment]::NewLine)
    }
    Update-RegistryHint
}

function New-DefaultConfig {
    [ordered]@{ version = 2; theme = 'light'; registry = 'https://registry.npmjs.org/'; nodePath = '' }
}

function Read-Config {
    if (-not (Test-Path $script:SettingsPath)) { return (New-DefaultConfig) }
    try {
        $raw = Get-Content $script:SettingsPath -Raw -Encoding utf8 | ConvertFrom-Json
    } catch {
        return (New-DefaultConfig)
    }
    $cfg = New-DefaultConfig
    if ($raw.PSObject.Properties['theme'] -and $raw.theme -in @('light', 'dark')) { $cfg.theme = $raw.theme }
    if ($raw.PSObject.Properties['registry'] -and $raw.registry) { $cfg.registry = $raw.registry }
    if ($raw.PSObject.Properties['nodePath'] -and $raw.nodePath) { $cfg.nodePath = [string]$raw.nodePath }
    return $cfg
}

function Save-Config {
    try {
        $dir = Split-Path $script:SettingsPath -Parent
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $script:Cfg | ConvertTo-Json -Depth 10 | Set-Content -Path $script:SettingsPath -Encoding utf8
    } catch {
        Write-Crash 'Save-Config' $_
        throw
    }
}

# 实例 = instances<名字>{instance.json, home}；列表靠扫描目录得到，不再有中心清单
function Get-Instances {
    if (-not (Test-Path $script:InstancesRoot)) { return @() }
    $list = @()
    foreach ($dir in @(Get-ChildItem $script:InstancesRoot -Directory -ErrorAction SilentlyContinue)) {
        $file = Join-Path $dir.FullName 'instance.json'
        if (-not (Test-Path $file)) { continue }
        try {
            $data = Get-Content $file -Raw -Encoding utf8 | ConvertFrom-Json
            $data | Add-Member -NotePropertyName dir -NotePropertyValue $dir.FullName -Force
            $list += $data
        } catch { }
    }
    return @($list | Sort-Object name)
}

function Get-InstanceDir ([string]$name) {
    return (Join-Path $script:InstancesRoot $name)
}

function Get-SharedHome {
    $path = Join-Path $script:DataRoot 'shared-home'
    if (-not (Test-Path $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    return $path
}

function Get-HomeMode ($inst) {
    if ($inst.homeMode) { return $inst.homeMode }
    if ($inst.shareHome) { return 'shared' }
    return 'own'
}

function Get-InstanceHome ($inst) {
    # own / workspaces：实例自己的 home（workspaces 只把 storages 指到共享目录）
    # shared：整份 home 共用；desktop：直接用桌面端的 ~/.dsh
    switch (Get-HomeMode $inst) {
        'desktop' { return (Join-Path $env:USERPROFILE '.dsh') }
        'shared'  { return (Get-SharedHome) }
    }
    if ($inst.dir) { return (Join-Path $inst.dir 'home') }
    return (Join-Path (Get-InstanceDir $inst.name) 'home')
}

function Merge-WorkspaceFile ([string]$source, [string]$target) {
    if (-not (Test-Path $source)) { return }
    if (-not (Test-Path $target)) { Copy-Item $source $target -Force; return }
    try {
        $base = Get-Content $target -Raw -Encoding utf8 | ConvertFrom-Json
        $extra = Get-Content $source -Raw -Encoding utf8 | ConvertFrom-Json
        foreach ($prop in $extra.tables.workspaces.PSObject.Properties) {
            if ($base.tables.workspaces.PSObject.Properties[$prop.Name]) { continue }
            $base.tables.workspaces | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
            if ($base.global.workspaceIds -notcontains $prop.Name) {
                $base.global.workspaceIds = @($base.global.workspaceIds) + $prop.Name
            }
        }
        $base | ConvertTo-Json -Depth 20 | Set-Content $target -Encoding utf8
    } catch {
        Copy-Item $source $target -Force
    }
}

function Unlink-DirectoryJunction ([string]$link) {
    if (-not $link -or -not (Test-Path $link)) { return }
    $item = Get-Item $link -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType) {
        # 只删除 junction 本身，绝不触碰目标目录内容
        try { [System.IO.Directory]::Delete($link, $false) } catch { }
    }
}

function Link-SharedDirectory ([string]$link, [string]$target, [string]$seedFrom) {
    if (-not (Test-Path $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
    if ((Test-Path $target) -and $seedFrom -and (Test-Path $seedFrom) -and
        (@(Get-ChildItem $target -Force -ErrorAction SilentlyContinue).Count -eq 0)) {
        Get-ChildItem $seedFrom -Force -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item $_.FullName (Join-Path $target $_.Name) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $normTarget = [System.IO.Path]::GetFullPath($target).TrimEnd('\').ToLowerInvariant()
    if (Test-Path $link) {
        $item = Get-Item $link -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType) {
            $curTarget = ''
            try {
                $di = [System.IO.DirectoryInfo]::new($link)
                $rt = $di.ResolveLinkTarget($true)
                if ($rt) { $curTarget = [System.IO.Path]::GetFullPath($rt.FullName).TrimEnd('\').ToLowerInvariant() }
            } catch { }
            if ($curTarget -eq $normTarget) { return }
            # 指向旧目标的 junction：安全解绑再重连到新目标，不删旧目标数据
            Unlink-DirectoryJunction $link
        } else {
            Get-ChildItem $link -Force -ErrorAction SilentlyContinue | ForEach-Object {
                $dest = Join-Path $target $_.Name
                if (-not (Test-Path $dest)) { Copy-Item $_.FullName $dest -Recurse -Force -ErrorAction SilentlyContinue }
            }
            Remove-Item $link -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if (-not (Test-Path $link)) {
        New-Item -ItemType Junction -Path $link -Target $target -ErrorAction SilentlyContinue | Out-Null
    }
}

function Split-YamlTopLevelEntries ([string[]]$lines) {
    $header = New-Object System.Collections.Generic.List[string]
    $entries = New-Object System.Collections.Generic.List[object]
    $curLines = $null
    $curId = ''

    foreach ($line in @($lines)) {
        if ($line -match '^- ') {
            if ($null -ne $curLines) {
                $entries.Add([pscustomobject]@{ Id = $curId; Lines = $curLines.ToArray() })
            }
            $curLines = New-Object System.Collections.Generic.List[string]
            $curLines.Add($line)
            $curId = if ($line -match '^- id:\s*[''"]?([A-Za-z0-9_\-\/]+)[''"]?') { $Matches[1] } else { '' }
        } elseif ($null -ne $curLines) {
            $curLines.Add($line)
        } else {
            # 忽略空数组占位 []
            if ($line.Trim() -ne '[]') { $header.Add($line) }
        }
    }
    if ($null -ne $curLines) {
        $entries.Add([pscustomobject]@{ Id = $curId; Lines = $curLines.ToArray() })
    }
    return [pscustomobject]@{
        Header  = $header.ToArray()
        Entries = $entries.ToArray()
    }
}

function Sync-DesktopModelConfig ([string]$homePath, [switch]$Force) {
    $desktopHome = Join-Path $env:USERPROFILE '.dsh'
    if (-not (Test-Path $desktopHome)) { return $false }

    $marker = Join-Path $homePath '.models-seeded'
    $profileWebDir = Join-Path $homePath 'profiles\web'
    $instPatch = Join-Path $profileWebDir 'cordis.patch.yml'

    if (-not $Force) {
        # 已初始化过模型配置：绝不再覆盖用户在实例内修改/删除的模型配置
        if (Test-Path $marker -PathType Leaf) { return $false }
        if (Test-Path $instPatch -PathType Leaf) {
            $existingRaw = Get-Content $instPatch -Raw -Encoding utf8 -ErrorAction SilentlyContinue
            if ($existingRaw -and ($existingRaw -match '(?m)^- id:\s*[''"]?llm-')) {
                Set-Content -Path $marker -Value (Get-Date -Format 'o') -Encoding utf8
                return $false
            }
        }
    }

    # 1. 同步凭证与环境变量（非 Force 时仅在缺失时打底）
    foreach ($f in @('.credentials.yaml', '.env')) {
        $src = Join-Path $desktopHome $f
        $dst = Join-Path $homePath $f
        if ((Test-Path $src -PathType Leaf) -and ($Force -or -not (Test-Path $dst -PathType Leaf))) {
            try { Copy-Item $src $dst -Force } catch { }
        }
    }

    # 2. 从桌面端 cordis.patch.yml 同步所有模型供应商与默认模型配置，
    #    同时完整保留实例自己的插件、insert 列表、语言、权限等条目
    $desktopPatch = Join-Path $desktopHome 'profiles\desktop\cordis.patch.yml'
    if (-not (Test-Path $desktopPatch -PathType Leaf)) {
        $desktopPatch = Join-Path $desktopHome 'profiles\web\cordis.patch.yml'
    }
    if (-not (Test-Path $desktopPatch -PathType Leaf)) {
        Seed-SettingsFile $homePath
        Set-Content -Path $marker -Value (Get-Date -Format 'o') -Encoding utf8
        return $true
    }

    $srcParsed = Split-YamlTopLevelEntries (Get-Content $desktopPatch -Encoding utf8)
    $modelPattern = '^(llm-|agent-default-model$|subagent-model-selection-settings$)'
    $modelEntries = @($srcParsed.Entries | Where-Object { $_.Id -and ($_.Id -match $modelPattern) })
    if ($modelEntries.Count -eq 0) {
        Seed-SettingsFile $homePath
        Set-Content -Path $marker -Value (Get-Date -Format 'o') -Encoding utf8
        return $true
    }

    $modelIds = @($modelEntries | ForEach-Object { $_.Id })
    if (-not (Test-Path $profileWebDir)) { New-Item -ItemType Directory -Path $profileWebDir -Force | Out-Null }

    $keptHeader = @()
    $keptEntries = @()
    if (Test-Path $instPatch -PathType Leaf) {
        $dstParsed = Split-YamlTopLevelEntries (Get-Content $instPatch -Encoding utf8)
        $keptHeader = @($dstParsed.Header)
        $keptEntries = @($dstParsed.Entries | Where-Object { -not ($_.Id -and ($modelIds -contains $_.Id)) })
    } else {
        $keptHeader = @($srcParsed.Header)
    }

    $outLines = New-Object System.Collections.Generic.List[string]
    foreach ($h in $keptHeader) { $outLines.Add($h) }
    foreach ($e in $keptEntries) {
        foreach ($l in $e.Lines) { $outLines.Add($l) }
    }
    foreach ($m in $modelEntries) {
        foreach ($l in $m.Lines) { $outLines.Add($l) }
    }

    $content = ($outLines.ToArray() -join "`n") + "`n"
    [System.IO.File]::WriteAllText($instPatch, $content, [System.Text.UTF8Encoding]::new($false))
    Set-Content -Path $marker -Value (Get-Date -Format 'o') -Encoding utf8

    # 避免未导入的 settings.yaml 在启动时用较少的模型覆盖刚刚同步好的完整桌面模型配置
    $pendingSettings = Join-Path $homePath 'settings.yaml'
    if (Test-Path $pendingSettings -PathType Leaf) {
        Remove-Item $pendingSettings -Force -ErrorAction SilentlyContinue
    }
    return $true
}

function Enable-HybridDesktopMode ([string]$homePath, [switch]$ForceSyncModels) {
    if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null }
    $desktopHome = Join-Path $env:USERPROFILE '.dsh'
    if (-not (Test-Path $desktopHome)) { New-Item -ItemType Directory -Path $desktopHome -Force | Out-Null }

    # 实时挂载桌面端的工作区、会话、附件目录；profiles（含插件和 node_modules）完全保留在实例自己的 home 下独立隔离
    Link-SharedDirectory (Join-Path $homePath 'storages') (Join-Path $desktopHome 'storages') $null
    Link-SharedDirectory (Join-Path $homePath 'sessions') (Join-Path $desktopHome 'sessions') $null
    Link-SharedDirectory (Join-Path $homePath 'attachments') (Join-Path $desktopHome 'attachments') $null

    $null = Sync-DesktopModelConfig $homePath -Force:$ForceSyncModels
}

function Seed-SettingsFile ([string]$homePath) {
    # 实例 home 里没有 settings.yaml 时，用桌面端那份打底，否则模型/供应商配置是空的
    $target = Join-Path $homePath 'settings.yaml'
    if (Test-Path $target) { return }
    $source = Join-Path (Join-Path $env:USERPROFILE '.dsh') 'settings.yaml'
    if (-not (Test-Path $source)) { return }
    Copy-Item $source $target -Force -ErrorAction SilentlyContinue
}

function Enable-WorkspaceSharing ([string]$homePath) {
    $desktopHome = Join-Path $env:USERPROFILE '.dsh'
    $shared = Join-Path $script:DataRoot 'shared-workspaces'
    if (-not (Test-Path $shared)) { New-Item -ItemType Directory -Path $shared -Force | Out-Null }

    # 第一次启用时，用桌面端的工作区列表打底，这样实例一打开就能看到桌面端的项目
    $sharedWorkspace = Join-Path $shared 'workspace.json'
    if (-not (Test-Path $sharedWorkspace)) {
        $desktopWorkspace = Join-Path $desktopHome 'storages\workspace.json'
        if (Test-Path $desktopWorkspace) { Copy-Item $desktopWorkspace $sharedWorkspace -Force -ErrorAction SilentlyContinue }
    }

    $link = Join-Path $homePath 'storages'
    $normShared = [System.IO.Path]::GetFullPath($shared).TrimEnd('\').ToLowerInvariant()
    $alreadyLinked = $false
    if (Test-Path $link) {
        $item = Get-Item $link -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkType) {
            $curTarget = ''
            try {
                $rt = ([System.IO.DirectoryInfo]::new($link)).ResolveLinkTarget($true)
                if ($rt) { $curTarget = [System.IO.Path]::GetFullPath($rt.FullName).TrimEnd('\').ToLowerInvariant() }
            } catch { }
            if ($curTarget -eq $normShared) { $alreadyLinked = $true }
            else { Unlink-DirectoryJunction $link }
        }
    }

    if (-not $alreadyLinked) {
        if (Test-Path $link) {
            # 已经有真实目录：先把工作区并进共享目录，再换成 junction
            $oldWorkspace = Join-Path $link 'workspace.json'
            if (Test-Path $oldWorkspace) { Merge-WorkspaceFile $oldWorkspace (Join-Path $shared 'workspace.json') }
            Get-ChildItem $link -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'workspace.json' } | ForEach-Object {
                $dest = Join-Path $shared $_.Name
                if (-not (Test-Path $dest)) { Copy-Item $_.FullName $dest -Recurse -Force -ErrorAction SilentlyContinue }
            }
            Remove-Item $link -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (-not (Test-Path $link)) {
            New-Item -ItemType Junction -Path $link -Target $shared -ErrorAction SilentlyContinue | Out-Null
        }
    }

    # 会话也共享，否则工作区里只有空壳、聊天记录看不到
    Link-SharedDirectory (Join-Path $homePath 'sessions') (Join-Path $script:DataRoot 'shared-sessions') (Join-Path $desktopHome 'sessions')
    Unlink-DirectoryJunction (Join-Path $homePath 'attachments')
}

function Save-Instance ($inst) {
    $dir = $inst.dir
    if (-not $dir) { $dir = Get-InstanceDir $inst.name }
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $payload = [ordered]@{
        name       = $inst.name
        dshVersion = $inst.dshVersion
        port       = $inst.port
        cwd        = $inst.cwd
        notes      = $inst.notes
    }
    if ($inst.bin) { $payload.bin = $inst.bin }
    if ($inst.source) { $payload.source = $inst.source }
    if ($inst.PSObject.Properties['nodePath'] -and $inst.nodePath) { $payload.nodePath = [string]$inst.nodePath }
    $mode = Get-HomeMode $inst
    if ($mode -ne 'own') { $payload.homeMode = $mode }
    $payload | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'instance.json') -Encoding utf8
    return $dir
}

function Remove-InstanceDir ($inst) {
    $dir = if ($inst.dir) { $inst.dir } else { Get-InstanceDir $inst.name }
    if (Test-Path $dir) { Remove-Directory $dir }
}

# ------------------------------------------------------------------ 工具

# ------------------------------------------------------------------ Node 版本搜索与选择

function Resolve-RealFilePath ([string]$path) {
    if (-not $path) { return '' }
    try {
        $full = [System.IO.Path]::GetFullPath($path)
        $fi = [System.IO.FileInfo]::new($full)
        $fileTarget = $fi.ResolveLinkTarget($true)
        if ($fileTarget) { $full = $fileTarget.FullName }

        # 解析路径上可能存在的 junction / symlink（例如 fnm aliases\default、nvm symlink、scoop current）
        $parts = New-Object System.Collections.Generic.List[string]
        $cur = Split-Path $full -Parent
        $parts.Add((Split-Path $full -Leaf))
        $depth = 0
        while ($cur -and $depth -lt 10) {
            $depth++
            $di = [System.IO.DirectoryInfo]::new($cur)
            if ($di.Exists) {
                $target = $di.ResolveLinkTarget($true)
                if ($target) {
                    $resolved = $target.FullName
                    for ($i = $parts.Count - 1; $i -ge 0; $i--) {
                        $resolved = Join-Path $resolved $parts[$i]
                    }
                    return [System.IO.Path]::GetFullPath($resolved)
                }
            }
            $parent = Split-Path $cur -Parent
            if (-not $parent -or $parent -eq $cur) { break }
            $parts.Add((Split-Path $cur -Leaf))
            $cur = $parent
        }
        return $full
    } catch {
        return $path
    }
}

function Parse-SemverKey ([string]$versionText) {
    if ($versionText -and ($versionText -match '(\d+)\.(\d+)\.(\d+)')) {
        try { return [version]($Matches[1] + '.' + $Matches[2] + '.' + $Matches[3]) } catch { }
    }
    return [version]'0.0.0'
}

function Get-NodeExeInfo ([string]$exePath, [switch]$AllowExecFallback) {
    if (-not $exePath -or -not (Test-Path $exePath -PathType Leaf)) { return $null }
    try {
        $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($exePath)
        $isNode = ($vi.ProductName -and $vi.ProductName -like '*Node.js*') -or
                  ($vi.FileDescription -and $vi.FileDescription -like '*Node.js*')
        $rawVer = if ($vi.ProductVersion) { $vi.ProductVersion } else { $vi.FileVersion }
        if ($isNode -and $rawVer -and ($rawVer -match '(\d+\.\d+\.\d+)')) {
            $ver = 'v' + $Matches[1]
            return [pscustomobject]@{
                Version = $ver
                SortKey = (Parse-SemverKey $ver)
            }
        }
    } catch { }

    if (-not $AllowExecFallback) { return $null }
    try {
        $out = & $exePath -v 2>$null | Select-Object -First 1
        if ($out -and ("$out".Trim() -match '^v?(\d+\.\d+\.\d+)')) {
            $ver = 'v' + $Matches[1]
            return [pscustomobject]@{
                Version = $ver
                SortKey = (Parse-SemverKey $ver)
            }
        }
    } catch { }
    return $null
}

function Find-NodeInstallations {
    $candidates = New-Object System.Collections.Generic.List[object]

    $addCandidate = {
        param([string]$exe, [string]$source, [bool]$allowExec = $false)
        if (-not $exe) { return }
        if (-not (Test-Path $exe -PathType Leaf)) { return }
        $candidates.Add([pscustomobject]@{ Path = $exe; Source = $source; AllowExec = $allowExec })
    }

    $defaultHints = @{}
    $addDefaultHint = {
        param([string]$exe)
        if ($exe -and (Test-Path $exe -PathType Leaf)) {
            $real = (Resolve-RealFilePath $exe).ToLowerInvariant()
            if ($real) { $defaultHints[$real] = $true }
        }
    }

    # 1. fnm
    $fnmRoots = @($env:FNM_DIR, (Join-Path $env:APPDATA 'fnm'), (Join-Path $env:LOCALAPPDATA 'fnm'), (Join-Path $env:USERPROFILE '.fnm')) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    foreach ($root in $fnmRoots) {
        & $addDefaultHint (Join-Path $root 'aliases\default\node.exe')
        $nv = Join-Path $root 'node-versions'
        if (Test-Path $nv) {
            foreach ($d in @(Get-ChildItem $nv -Directory -ErrorAction SilentlyContinue)) {
                $exe1 = Join-Path $d.FullName 'installation\node.exe'
                $exe2 = Join-Path $d.FullName 'node.exe'
                if (Test-Path $exe1 -PathType Leaf) { & $addCandidate $exe1 'fnm' $false }
                elseif (Test-Path $exe2 -PathType Leaf) { & $addCandidate $exe2 'fnm' $false }
            }
        }
    }

    # 2. nvm / nvm-windows
    $nvmRoots = @($env:NVM_HOME, $env:NVM_ROOT, (Join-Path $env:APPDATA 'nvm'), (Join-Path $env:LOCALAPPDATA 'nvm'), (Join-Path $env:USERPROFILE '.nvm'), 'C:\nvm', 'D:\nvm', 'D:\APPS\nvm') |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    if ($env:NVM_SYMLINK) { & $addDefaultHint (Join-Path $env:NVM_SYMLINK 'node.exe') }
    foreach ($root in $nvmRoots) {
        foreach ($d in @(Get-ChildItem $root -Directory -ErrorAction SilentlyContinue)) {
            if ($d.Name -eq 'installs') {
                foreach ($sub in @(Get-ChildItem $d.FullName -Directory -ErrorAction SilentlyContinue)) {
                    & $addCandidate (Join-Path $sub.FullName 'node.exe') 'nvm' $false
                }
            } elseif ($d.Name -match '^v?\d+\.') {
                & $addCandidate (Join-Path $d.FullName 'node.exe') 'nvm' $false
            }
        }
    }

    # 3. Volta
    $voltaRoots = @($env:VOLTA_HOME, (Join-Path $env:LOCALAPPDATA 'Volta')) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    foreach ($root in $voltaRoots) {
        $img = Join-Path $root 'tools\image\node'
        if (Test-Path $img) {
            foreach ($d in @(Get-ChildItem $img -Directory -ErrorAction SilentlyContinue)) {
                & $addCandidate (Join-Path $d.FullName 'node.exe') 'Volta' $false
            }
        }
    }

    # 4. nvs
    $nvsRoots = @($env:NVS_HOME, (Join-Path $env:LOCALAPPDATA 'nvs')) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    foreach ($root in $nvsRoots) {
        $nodeDir = Join-Path $root 'node'
        if (Test-Path $nodeDir) {
            foreach ($verDir in @(Get-ChildItem $nodeDir -Directory -ErrorAction SilentlyContinue)) {
                & $addCandidate (Join-Path $verDir.FullName 'node.exe') 'nvs' $false
                foreach ($archDir in @(Get-ChildItem $verDir.FullName -Directory -ErrorAction SilentlyContinue)) {
                    & $addCandidate (Join-Path $archDir.FullName 'node.exe') 'nvs' $false
                }
            }
        }
    }

    # 5. mise
    $miseRoots = @($env:MISE_DATA_DIR, (Join-Path $env:LOCALAPPDATA 'mise'), (Join-Path $env:USERPROFILE '.local\share\mise')) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    foreach ($root in $miseRoots) {
        $instDir = Join-Path $root 'installs\node'
        if (Test-Path $instDir) {
            foreach ($d in @(Get-ChildItem $instDir -Directory -ErrorAction SilentlyContinue)) {
                & $addCandidate (Join-Path $d.FullName 'node.exe') 'mise' $false
                & $addCandidate (Join-Path $d.FullName 'bin\node.exe') 'mise' $false
            }
        }
    }

    # 6. Scoop
    $scoopRoots = @($env:SCOOP, (Join-Path $env:USERPROFILE 'scoop')) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    foreach ($root in $scoopRoots) {
        $apps = Join-Path $root 'apps'
        if (Test-Path $apps) {
            foreach ($appDir in @(Get-ChildItem $apps -Directory -Filter 'nodejs*' -ErrorAction SilentlyContinue)) {
                & $addDefaultHint (Join-Path $appDir.FullName 'current\node.exe')
                foreach ($verDir in @(Get-ChildItem $appDir.FullName -Directory -ErrorAction SilentlyContinue)) {
                    if ($verDir.Name -eq 'current') { continue }
                    & $addCandidate (Join-Path $verDir.FullName 'node.exe') 'Scoop' $false
                }
            }
        }
    }

    # 7. 系统默认安装目录
    foreach ($sysExe in @(
        (Join-Path $env:ProgramFiles 'nodejs\node.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'nodejs\node.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe')
    )) {
        & $addCandidate $sysExe '系统' $false
    }

    # 8. PATH 中的 node（跳过 Volta/Scoop/mise 等 shim，避免重复或识别错误）
    $pathNodes = @()
    foreach ($cmd in @(Get-Command node -All -CommandType Application -ErrorAction SilentlyContinue)) {
        if ($cmd.Source) { $pathNodes += $cmd.Source }
    }
    foreach ($line in @(where.exe node 2>$null)) {
        $p = "$line".Trim()
        if ($p) { $pathNodes += $p }
    }
    $firstPathMarked = $false
    foreach ($p in ($pathNodes | Select-Object -Unique)) {
        if ($p -match '\\(shims|fnm_multishells)\\' -or $p -match '\\Volta\\bin\\node\.exe$') { continue }
        if (-not $firstPathMarked -and (Test-Path $p -PathType Leaf)) {
            & $addDefaultHint $p
            $firstPathMarked = $true
        }
        & $addCandidate $p 'PATH' $true
    }

    # 9. 已保存的自定义路径（全局设置 + 各实例配置）
    if ($script:Cfg -and $script:Cfg.nodePath) {
        & $addCandidate ([string]$script:Cfg.nodePath) '自定义' $true
    }
    foreach ($inst in @(Get-Instances)) {
        if ($inst.PSObject.Properties['nodePath'] -and $inst.nodePath) {
            & $addCandidate ([string]$inst.nodePath) '自定义' $true
        }
    }

    # 去重并读取版本号
    $seen = @{}
    $results = @()
    foreach ($item in $candidates) {
        $realPath = Resolve-RealFilePath $item.Path
        if (-not $realPath) { continue }
        $key = $realPath.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }

        $info = Get-NodeExeInfo $realPath -AllowExecFallback:($item.AllowExec)
        if (-not $info) { continue }
        $seen[$key] = $true

        $isDefault = $defaultHints.ContainsKey($key)
        $tag = if ($isDefault) { $item.Source + ' · 默认' } else { $item.Source }
        $results += [pscustomobject]@{
            Version   = $info.Version
            SortKey   = $info.SortKey
            Path      = $realPath
            Source    = $item.Source
            IsDefault = $isDefault
            Display   = ($info.Version + '  (' + $tag + ')')
        }
    }

    $sorted = @($results | Sort-Object -Property @{ Expression = { $_.SortKey }; Descending = $true }, @{ Expression = { $_.Path }; Ascending = $true })
    $script:NodeList = $sorted
    return $sorted
}

function Get-NodeEntryByPath ([string]$path) {
    if (-not $path) { return $null }
    $real = (Resolve-RealFilePath $path).ToLowerInvariant()
    foreach ($n in @($script:NodeList)) {
        if ($n.Path.ToLowerInvariant() -eq $real) { return $n }
    }
    if (Test-Path $path -PathType Leaf) {
        $resolved = Resolve-RealFilePath $path
        $info = Get-NodeExeInfo $resolved -AllowExecFallback
        $ver = if ($info) { $info.Version } else { '自定义' }
        $key = if ($info) { $info.SortKey } else { [version]'0.0.0' }
        return [pscustomobject]@{
            Version   = $ver
            SortKey   = $key
            Path      = $resolved
            Source    = '自定义'
            IsDefault = $false
            Display   = ($ver + '  (自定义)')
        }
    }
    return $null
}

function Get-DefaultNodeEntry {
    if ($script:Cfg -and $script:Cfg.nodePath -and (Test-Path $script:Cfg.nodePath -PathType Leaf)) {
        return (Get-NodeEntryByPath $script:Cfg.nodePath)
    }
    if ($script:NodeList.Count -eq 0) { $null = Find-NodeInstallations }
    $def = $script:NodeList | Where-Object { $_.IsDefault } | Select-Object -First 1
    if ($def) { return $def }
    if ($script:NodeList.Count -gt 0) { return $script:NodeList[0] }
    $cmd = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return (Get-NodeEntryByPath $cmd.Source) }
    return $null
}

function Get-NodePath ($inst = $null) {
    if ($inst -and $inst.PSObject.Properties['nodePath'] -and $inst.nodePath) {
        $custom = [string]$inst.nodePath
        if (Test-Path $custom -PathType Leaf) { return $custom }
        throw ('实例指定的 Node 不存在：' + $custom + [Environment]::NewLine + '请右键该实例重新选择 Node 版本。')
    }
    $entry = Get-DefaultNodeEntry
    if ($entry -and (Test-Path $entry.Path -PathType Leaf)) { return $entry.Path }
    throw '未找到可用的 node.exe。请安装 Node.js，或在右侧「Node 版本」点击「扫描」或「浏览」选择。'
}

function Get-InstanceNodeLabel ($inst) {
    if ($inst -and $inst.PSObject.Properties['nodePath'] -and $inst.nodePath) {
        if (-not (Test-Path $inst.nodePath -PathType Leaf)) { return '路径失效' }
        $entry = Get-NodeEntryByPath ([string]$inst.nodePath)
        if ($entry) { return $entry.Version }
        return '自定义'
    }
    $def = Get-DefaultNodeEntry
    if ($def) { return ($def.Version + ' (默认)') }
    return '未找到'
}

function Update-NodeHint {
    if (-not $script:TxtNodeHint) { return }
    $entry = Get-DefaultNodeEntry
    if ($entry) {
        $script:TxtNodeHint.Text = $entry.Path
        $script:TxtNodeHint.ToolTip = $entry.Version + ' (' + $entry.Source + ')' + [Environment]::NewLine + $entry.Path
    } else {
        $script:TxtNodeHint.Text = '未检测到 Node.js，请点击「扫描」或「浏览」'
        $script:TxtNodeHint.ToolTip = $null
    }
}

function Refresh-NodeList ([switch]$LogResult) {
    $nodes = @(Find-NodeInstallations)
    $target = Get-DefaultNodeEntry
    $targetKey = if ($target) { $target.Path.ToLowerInvariant() } else { '' }

    if ($script:CmbNode) {
        $script:UpdatingNodeCombo = $true
        try {
            $script:CmbNode.ItemsSource = $nodes
            $script:CmbNode.DisplayMemberPath = 'Display'
            if ($targetKey) {
                $matched = $null
                foreach ($n in $nodes) {
                    if ($n.Path.ToLowerInvariant() -eq $targetKey) { $matched = $n; break }
                }
                if ($matched) { $script:CmbNode.SelectedItem = $matched }
                elseif ($nodes.Count -gt 0) { $script:CmbNode.SelectedIndex = 0 }
            } elseif ($nodes.Count -gt 0) {
                $script:CmbNode.SelectedIndex = 0
            }
        } finally {
            $script:UpdatingNodeCombo = $false
        }
    }
    if ($script:LstNodes) {
        $nodeRows = @()
        foreach ($n in $nodes) {
            $isActive = ($targetKey -and $n.Path.ToLowerInvariant() -eq $targetKey)
            $nodeRows += [pscustomobject]@{
                Version     = $n.Version
                SourceLabel = $(if ($n.IsDefault) { $n.Source + ' · 系统默认' } else { $n.Source })
                ActiveLabel = $(if ($isActive) { '★ 全局默认' } else { '可用' })
                Path        = $n.Path
            }
        }
        $script:LstNodes.ItemsSource = $nodeRows
    }
    if ($script:TxtNodeCount) { $script:TxtNodeCount.Text = '（' + $nodes.Count + ' 个）' }
    Update-NodeHint
    if ($script:LstInstances) { Refresh-InstanceList }
    if ($LogResult -and $script:TxtLog) {
        if ($nodes.Count -gt 0) {
            $vers = ($nodes | ForEach-Object { $_.Version }) -join '、'
            Append-Log ('自动搜索到 ' + $nodes.Count + ' 个 Node 版本：' + $vers + [Environment]::NewLine)
        } else {
            Append-Log ('未在本机搜索到 Node.js，可点击「浏览」手动指定 node.exe。' + [Environment]::NewLine)
        }
    }
}

function Set-DefaultNode ([string]$nodePath) {
    if (-not $nodePath) { return }
    $real = Resolve-RealFilePath $nodePath
    if ($real -ne $script:Cfg.nodePath) {
        $script:Cfg.nodePath = $real
        Save-Config
        $entry = Get-NodeEntryByPath $real
        $ver = if ($entry) { $entry.Version + '  ' } else { '' }
        Append-Log ('默认 Node 切换为 ' + $ver + $real + [Environment]::NewLine)
    }
    Refresh-NodeList
}

function Select-NodeExeDialog {
    $dlg = [Microsoft.Win32.OpenFileDialog]::new()
    $dlg.Title = '选择 node.exe'
    $dlg.Filter = 'Node.js (node.exe)|node.exe|可执行文件 (*.exe)|*.exe'
    $dlg.CheckFileExists = $true
    if ($dlg.ShowDialog() -ne $true) { return $null }
    $picked = $dlg.FileName
    $info = Get-NodeExeInfo $picked -AllowExecFallback
    if (-not $info) {
        [System.Windows.MessageBox]::Show('所选文件无法识别为有效的 Node.js：' + [Environment]::NewLine + $picked, '选择 Node') | Out-Null
        return $null
    }
    return (Resolve-RealFilePath $picked)
}

function Set-InstanceNode ($inst, [string]$nodePath) {
    $clean = if ($nodePath) { Resolve-RealFilePath $nodePath } else { '' }
    $current = if ($inst.PSObject.Properties['nodePath'] -and $inst.nodePath) { [string]$inst.nodePath } else { '' }
    if ($clean -eq $current) { return }

    $inst | Add-Member -NotePropertyName nodePath -NotePropertyValue $clean -Force
    Save-Instance $inst | Out-Null
    Refresh-InstanceList
    if ($clean) {
        $entry = Get-NodeEntryByPath $clean
        $ver = if ($entry) { $entry.Version + '  ' } else { '' }
        Append-Log ('实例 ' + $inst.name + ' Node 改为 ' + $ver + $clean + [Environment]::NewLine)
    } else {
        Append-Log ('实例 ' + $inst.name + ' Node 改为跟随全局默认' + [Environment]::NewLine)
    }
    Prompt-RestartIfRunning $inst 'Node 版本'
}

function New-ThemeDictionary ([string]$name) {
    $file = Join-Path (Join-Path $script:Root 'themes') ($name + '.xaml')
    if (-not (Test-Path $file)) { $file = Join-Path (Join-Path $script:Root 'themes') 'light.xaml' }
    return [System.Windows.Markup.XamlReader]::Parse((Get-Content $file -Raw -Encoding utf8))
}

function Invoke-FadeSlideAnimation ($element, $transform, [double]$fromY = 10, [int]$ms = 220) {
    if (-not $element) { return }
    try {
        $ease = [System.Windows.Media.Animation.CubicEase]::new()
        $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut

        $fade = [System.Windows.Media.Animation.DoubleAnimation]::new(0.08, 1.0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms)))
        $fade.EasingFunction = $ease
        $element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

        if ($transform) {
            $slide = [System.Windows.Media.Animation.DoubleAnimation]::new($fromY, 0.0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms + 30)))
            $slide.EasingFunction = $ease
            $transform.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
        }
    } catch { }
}

function Set-Theme ([string]$name) {
    $dictionary = New-ThemeDictionary $name
    $script:Window.Resources.MergedDictionaries.Clear()
    $script:Window.Resources.MergedDictionaries.Add($dictionary)
    $script:Theme = $name
    $button = $script:Window.FindName('btnTheme')
    if ($button) { $button.Content = if ($name -eq 'light') { '☾ 深色' } else { '☀ 浅色' } }
    $btnSettings = $script:Window.FindName('btnThemeSettings')
    if ($btnSettings) { $btnSettings.Content = if ($name -eq 'light') { '切换为深色主题' } else { '切换为浅色主题' } }
    if ($script:LstInstances -and $script:LstInstances.ItemsSource) { Refresh-InstanceList }
}

function Invoke-LayoutMigration {
    # 旧布局 launcher.json + homes\<name>\  ->  新布局 instances\<name>\{instance.json, home\}
    if (-not (Test-Path $script:LegacyConfig)) { return }
    try {
        $legacy = Get-Content $script:LegacyConfig -Raw -Encoding utf8 | ConvertFrom-Json
    } catch {
        return
    }

    foreach ($inst in @($legacy.instances)) {
        if (-not $inst -or -not $inst.name) { continue }
        $dir = Join-Path $script:InstancesRoot $inst.name
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

        $payload = [ordered]@{
            name       = $inst.name
            dshVersion = $inst.dshVersion
            port       = $inst.port
            cwd        = $inst.cwd
            notes      = $inst.notes
        }
        if ($inst.bin) { $payload.bin = $inst.bin }
        if ($inst.source) { $payload.source = $inst.source }
        $payload | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'instance.json') -Encoding utf8

        $oldHome = $inst.dshHome
        if ($oldHome -and (Test-Path $oldHome)) {
            $newHome = Join-Path $dir 'home'
            if (-not (Test-Path $newHome)) {
                try { Move-Item $oldHome $newHome -Force } catch { }
            }
        }
    }

    $settings = New-DefaultConfig
    if ($legacy.PSObject.Properties['theme'] -and $legacy.theme) { $settings.theme = $legacy.theme }
    if ($legacy.PSObject.Properties['registry'] -and $legacy.registry) { $settings.registry = $legacy.registry }
    $settings | ConvertTo-Json -Depth 5 | Set-Content $script:SettingsPath -Encoding utf8

    Rename-Item $script:LegacyConfig ($script:LegacyConfig + '.migrated') -Force -ErrorAction SilentlyContinue

    # 清掉空的旧 homes 目录
    $oldHomes = Join-Path $script:DataRoot 'homes'
    if ((Test-Path $oldHomes) -and (@(Get-ChildItem $oldHomes -Force -ErrorAction SilentlyContinue).Count -eq 0)) {
        Remove-Item $oldHomes -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-DataMigration {
    $hasData = (Test-Path $script:SettingsPath) -or
        (@(Get-ChildItem $script:InstancesRoot -Directory -ErrorAction SilentlyContinue).Count -gt 0) -or
        (Test-Path $script:LegacyConfig)

    if (-not (Test-Path $dataFile) -or $hasData) {
        Invoke-LayoutMigration
        return
    }

    $legacyDirs = @(
        (Join-Path $env:LOCALAPPDATA 'dsh-luncher'),
        (Join-Path $env:LOCALAPPDATA 'dsh-launcher')
    )

    foreach ($legacy in $legacyDirs) {
        if (-not (Test-Path $legacy)) { continue }
        $prompt = '检测到旧数据目录：' + [Environment]::NewLine + $legacy +
            [Environment]::NewLine + [Environment]::NewLine +
            '是否迁移到新的数据目录？' + [Environment]::NewLine + $script:DataRoot +
            [Environment]::NewLine + [Environment]::NewLine +
            '迁移会把已下载的版本和配置搬过去，可能需要几分钟。选「否」则从空目录开始，旧数据原样保留。'
        $answer = [System.Windows.MessageBox]::Show($prompt, '迁移数据', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }

        try {
            if (Test-Path $script:DataRoot) { Remove-Item $script:DataRoot -Recurse -Force -ErrorAction SilentlyContinue }
            $parent = Split-Path $script:DataRoot -Parent
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

            # robocopy 能处理超过 260 字符的 node_modules 路径，Move-Item 会失败
            $robocopy = Start-Process -FilePath 'robocopy.exe' -ArgumentList @(
                $legacy, $script:DataRoot, '/E', '/MOVE', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP'
            ) -Wait -PassThru -WindowStyle Hidden
            if ($robocopy.ExitCode -ge 8) { throw ('robocopy 退出码 ' + $robocopy.ExitCode) }

            if (-not (Test-Path $script:DataRoot)) { New-Item -ItemType Directory -Path $script:DataRoot -Force | Out-Null }
            if (Test-Path $legacy) { Remove-Item $legacy -Recurse -Force -ErrorAction SilentlyContinue }
        } catch { }
        break
    }

    Invoke-LayoutMigration
}

function Get-AppVersion {
    $file = Join-Path $script:Root 'version.txt'
    if (Test-Path $file) {
        $value = Get-Content $file -Raw -ErrorAction SilentlyContinue
        if ($value) { $value = $value.Trim() }
        if ($value) { return $value }
    }
    return '0.0.0'
}

function Compare-AppVersion ([string]$left, [string]$right) {
    try {
        return ([version]($left -replace '^v', '')).CompareTo([version]($right -replace '^v', ''))
    } catch { return 0 }
}

function Update-AppVersionLabel {
    $current = Get-AppVersion
    if ($script:TxtAppVersion) { $script:TxtAppVersion.Text = 'v' + $current }
    if (-not $script:BtnAppUpdate) { return }

    if ($script:HotUpdate) {
        $script:BtnAppUpdate.Content = '⟳ 升级中...'
        $script:BtnAppUpdate.Style = $script:Window.FindResource('PrimaryButton')
        $script:BtnAppUpdate.IsEnabled = $false
        return
    }
    if ($script:AppUpdateCheck) {
        $script:BtnAppUpdate.Content = '⟳ 检查中...'
        $script:BtnAppUpdate.Style = $script:Window.FindResource('SecondaryButton')
        $script:BtnAppUpdate.IsEnabled = $false
        return
    }
    $script:BtnAppUpdate.IsEnabled = $true
    if ($script:PendingRestartVersion) {
        $script:BtnAppUpdate.Content = '⟳ 重启到 v' + $script:PendingRestartVersion
        $script:BtnAppUpdate.Style = $script:Window.FindResource('PrimaryButton')
        return
    }
    if ($script:LatestRelease -and (Compare-AppVersion $script:LatestRelease.tag_name $current) -gt 0) {
        $script:BtnAppUpdate.Content = '↑ 升级到 ' + $script:LatestRelease.tag_name
        $script:BtnAppUpdate.Style = $script:Window.FindResource('PrimaryButton')
    } else {
        $script:BtnAppUpdate.Content = '↑ 检查 APP 更新'
        $script:BtnAppUpdate.Style = $script:Window.FindResource('SecondaryButton')
    }
}

function Check-AppUpdate ([switch]$Silent) {
    if ($script:AppUpdateCheck -or $script:HotUpdate) { return }
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(20)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('dsh-luncher')
    $client.DefaultRequestHeaders.Accept.ParseAdd('application/vnd.github+json')
    $task = $client.GetStringAsync('https://api.github.com/repos/ZhouJunquanaaa/dsh-launcher/releases/latest')
    $script:AppUpdateCheck = @{
        Client = $client
        Task   = $task
        Silent = [bool]$Silent
    }
    if (-not $Silent) {
        Append-Log ('正在检查 APP 更新...' + [Environment]::NewLine)
        Update-AppVersionLabel
    }
}

function Step-AppUpdateCheck {
    $state = $script:AppUpdateCheck
    if (-not $state -or -not $state.Task -or -not $state.Task.IsCompleted) { return }

    $task = $state.Task
    $client = $state.Client
    $silent = $state.Silent
    $script:AppUpdateCheck = $null

    if ($task.IsFaulted -or $task.IsCanceled) {
        try { if ($client) { $client.Dispose() } } catch { }
        Update-AppVersionLabel
        $errMsg = if ($task.Exception -and $task.Exception.InnerException) { $task.Exception.InnerException.Message } else { '请求超时或被取消' }
        if (-not $silent) {
            Append-Log ('检查 APP 更新失败：' + $errMsg + [Environment]::NewLine)
            [System.Windows.MessageBox]::Show('检查 APP 更新失败：' + $errMsg, '检查 APP 更新') | Out-Null
        }
        return
    }

    $json = ''
    try {
        $json = $task.GetAwaiter().GetResult()
        $script:LatestRelease = $json | ConvertFrom-Json
    } catch {
        Update-AppVersionLabel
        if (-not $silent) {
            [System.Windows.MessageBox]::Show('解析更新信息失败：' + $_.Exception.Message, '检查 APP 更新') | Out-Null
        }
        return
    } finally {
        try { if ($client) { $client.Dispose() } } catch { }
    }

    Update-AppVersionLabel
    $current = Get-AppVersion
    $latest = [string]$script:LatestRelease.tag_name
    if (-not $latest -or (Compare-AppVersion $latest $current) -le 0) {
        if (-not $silent) {
            Append-Log ('APP 已是最新版本 v' + $current + [Environment]::NewLine)
            [System.Windows.MessageBox]::Show('当前已是最新版本 v' + $current, '检查 APP 更新') | Out-Null
        }
        return
    }

    Append-Log ('发现 APP 新版本 ' + $latest + '（当前 v' + $current + '），点击右上角「升级到 ' + $latest + '」即可热更新。' + [Environment]::NewLine)
    if (-not $silent) { Start-AppUpdate }
}

function Get-HotUpdateUrls ($release) {
    $urls = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    $addUrl = {
        param([string]$label, [string]$url)
        if (-not $url) { return }
        if ($seen.ContainsKey($url)) { return }
        $seen[$url] = $true
        $urls.Add([pscustomobject]@{ Label = $label; Url = $url })
    }

    # 优先使用轻量的热更新 zip / 便携包
    $zipAssets = @($release.assets | Where-Object { $_.name -like '*.zip' -and $_.browser_download_url })
    $preferred = @($zipAssets | Where-Object { $_.name -like '*update*' }) +
                 @($zipAssets | Where-Object { $_.name -like '*portable*' }) +
                 $zipAssets
    foreach ($a in $preferred) {
        & $addUrl $a.name $a.browser_download_url
    }

    # 回退到 GitHub 自动为 tag 生成的源码归档（无需额外上传 zip 也能热更新）
    if ($release.tag_name) {
        $tag = [string]$release.tag_name
        & $addUrl ('tag 归档 ' + $tag) ('https://codeload.github.com/ZhouJunquanaaa/dsh-launcher/zip/refs/tags/' + $tag)
    }
    if ($release.zipball_url) {
        & $addUrl 'GitHub zipball' ([string]$release.zipball_url)
    }
    return $urls.ToArray()
}

function Test-DirWritable ([string]$dir) {
    $probe = Join-Path $dir ('.write-test-' + [guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($probe, 'ok')
        Remove-Item $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Apply-HotUpdateZip ([string]$zipPath, [string]$targetVersion, [string]$destRoot) {
    if (-not (Test-Path $zipPath -PathType Leaf)) { throw ('更新包不存在：' + $zipPath) }
    if (-not (Test-DirWritable $destRoot)) {
        throw ('安装目录没有写入权限，无法执行热更新：' + $destRoot)
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stage = Join-Path $env:TEMP ('dsh-hotupdate-' + [guid]::NewGuid().ToString('N'))
    $extractDir = Join-Path $stage 'extract'
    $backupDir = Join-Path $stage 'backup'
    New-Item -ItemType Directory -Path $extractDir, $backupDir -Force | Out-Null

    try {
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractDir)

        # 定位包含 dsh-luncher.ps1 + ui.xaml 的源根目录（兼容扁平包与 GitHub zipball 子目录）
        $sourceRoot = $null
        if ((Test-Path (Join-Path $extractDir 'dsh-luncher.ps1') -PathType Leaf) -and
            (Test-Path (Join-Path $extractDir 'ui.xaml') -PathType Leaf)) {
            $sourceRoot = $extractDir
        } else {
            foreach ($sub in @(Get-ChildItem $extractDir -Directory -ErrorAction SilentlyContinue)) {
                if ((Test-Path (Join-Path $sub.FullName 'dsh-luncher.ps1') -PathType Leaf) -and
                    (Test-Path (Join-Path $sub.FullName 'ui.xaml') -PathType Leaf)) {
                    $sourceRoot = $sub.FullName
                    break
                }
            }
        }
        if (-not $sourceRoot) {
            throw '更新包结构无效：缺少 dsh-luncher.ps1 或 ui.xaml。'
        }

        # 1. 静态校验必需文件、PowerShell 语法和 XAML 格式，防止损坏文件覆盖现网
        foreach ($req in @('dsh-luncher.ps1', 'ui.xaml', 'themes\light.xaml', 'themes\dark.xaml')) {
            $reqPath = Join-Path $sourceRoot $req
            if (-not (Test-Path $reqPath -PathType Leaf) -or ((Get-Item $reqPath).Length -eq 0)) {
                throw ('更新包缺少必需文件或文件为空：' + $req)
            }
        }

        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'dsh-luncher.ps1'), [ref]$null, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            throw ('更新包中的 dsh-luncher.ps1 存在语法错误：' + $parseErrors[0].Message)
        }

        $xamlText = Get-Content (Join-Path $sourceRoot 'ui.xaml') -Raw -Encoding utf8
        try {
            $null = [xml]$xamlText
            if ([System.Threading.Thread]::CurrentThread.ApartmentState -eq [System.Threading.ApartmentState]::STA) {
                $null = [System.Windows.Markup.XamlReader]::Parse($xamlText)
            }
        } catch {
            throw ('更新包中的 ui.xaml 校验失败：' + $_.Exception.Message)
        }

        # 2. 只替换白名单程序文件，绝不触碰 data-dir.txt、settings.json、instances\、versions\、logs\ 等用户数据
        $plan = @()
        foreach ($rel in @('dsh-luncher.ps1', 'ui.xaml', 'dsh-luncher.cmd', 'launcher.ico', 'version.txt', 'README.md', 'LICENSE')) {
            $srcFile = Join-Path $sourceRoot $rel
            if (Test-Path $srcFile -PathType Leaf) {
                $plan += [pscustomobject]@{ Rel = $rel; Src = $srcFile; Dst = (Join-Path $destRoot $rel); BestEffort = $false }
            }
        }
        $srcThemes = Join-Path $sourceRoot 'themes'
        if (Test-Path $srcThemes) {
            foreach ($tf in @(Get-ChildItem $srcThemes -Filter '*.xaml' -File -ErrorAction SilentlyContinue)) {
                $rel = Join-Path 'themes' $tf.Name
                $plan += [pscustomobject]@{ Rel = $rel; Src = $tf.FullName; Dst = (Join-Path $destRoot $rel); BestEffort = $false }
            }
        }
        $srcExe = Join-Path $sourceRoot 'dsh-luncher.exe'
        if (Test-Path $srcExe -PathType Leaf) {
            $plan += [pscustomobject]@{ Rel = 'dsh-luncher.exe'; Src = $srcExe; Dst = (Join-Path $destRoot 'dsh-luncher.exe'); BestEffort = $true }
        }

        # 3. 备份旧文件并执行替换；任何核心文件失败时自动完整回滚
        $backedUp = @()
        $newlyCreated = @()
        $updated = @()

        try {
            foreach ($item in $plan) {
                if (Test-Path $item.Dst -PathType Leaf) {
                    $bakFile = Join-Path $backupDir $item.Rel
                    $bakParent = Split-Path $bakFile -Parent
                    if ($bakParent -and -not (Test-Path $bakParent)) { New-Item -ItemType Directory -Path $bakParent -Force | Out-Null }
                    Copy-Item -Path $item.Dst -Destination $bakFile -Force
                    $backedUp += [pscustomobject]@{ Bak = $bakFile; Dst = $item.Dst }
                } else {
                    $newlyCreated += $item.Dst
                }
            }

            foreach ($item in $plan) {
                $dstParent = Split-Path $item.Dst -Parent
                if ($dstParent -and -not (Test-Path $dstParent)) { New-Item -ItemType Directory -Path $dstParent -Force | Out-Null }
                try {
                    Copy-Item -Path $item.Src -Destination $item.Dst -Force
                    $updated += $item.Rel
                } catch {
                    if ($item.BestEffort) { continue }
                    throw
                }
            }

            $cleanVer = if ($targetVersion) { ($targetVersion.Trim() -replace '^v', '') } else { '' }
            if ($cleanVer) {
                $verDst = Join-Path $destRoot 'version.txt'
                if (-not ($backedUp | Where-Object { $_.Dst -eq $verDst }) -and (Test-Path $verDst -PathType Leaf)) {
                    $bakVer = Join-Path $backupDir 'version.txt'
                    Copy-Item -Path $verDst -Destination $bakVer -Force
                    $backedUp += [pscustomobject]@{ Bak = $bakVer; Dst = $verDst }
                }
                Set-Content -Path $verDst -Value $cleanVer -Encoding utf8 -NoNewline
                if ($updated -notcontains 'version.txt') { $updated += 'version.txt' }
            }
        } catch {
            # 回滚所有已修改文件
            foreach ($b in $backedUp) {
                try { Copy-Item -Path $b.Bak -Destination $b.Dst -Force } catch { }
            }
            foreach ($nf in $newlyCreated) {
                try { if (Test-Path $nf) { Remove-Item -Path $nf -Force } } catch { }
            }
            throw ('热更新写入失败（已自动回滚到原版本）：' + $_.Exception.Message)
        }

        $finalVer = if ($targetVersion) { ($targetVersion.Trim() -replace '^v', '') } else { Get-AppVersion }
        return [pscustomobject]@{
            Version      = $finalVer
            UpdatedFiles = $updated
        }
    } finally {
        Remove-Directory $stage | Out-Null
    }
}

function Restart-Launcher ([string]$newVersion) {
    $active = @($script:Running.Keys)
    if ($active.Count -gt 0) {
        $msg = '热更新已完成（v' + $newVersion + '）。' + [Environment]::NewLine + [Environment]::NewLine +
            '当前还有 ' + $active.Count + ' 个 dsh 实例在运行，重启启动器时一并停止吗？' + [Environment]::NewLine +
            '（选「否」会保留实例在后台继续运行并立即重启启动器；选「取消」则稍后手动重启）'
        $answer = [System.Windows.MessageBox]::Show($msg, '重启以完成热更新', 'YesNoCancel', 'Question')
        if ($answer -eq 'Cancel') {
            $script:PendingRestartVersion = $newVersion
            Update-AppVersionLabel
            Append-Log ('已延后重启，点击右上角「重启到 v' + $newVersion + '」可随时生效。' + [Environment]::NewLine)
            return
        }
        if ($answer -eq 'Yes') {
            foreach ($n in $active) { Stop-Instance $n }
        }
    }

    $exePath = Join-Path $script:Root 'dsh-luncher.exe'
    $ps1Path = Join-Path $script:Root 'dsh-luncher.ps1'
    $escapedExe = $exePath -replace "'", "''"
    $escapedPs1 = $ps1Path -replace "'", "''"

    # 等待当前进程退出后再拉起新进程，避免两个窗口重叠闪烁
    $launchPart = if (Test-Path $exePath -PathType Leaf) {
        "Start-Process -FilePath '$escapedExe'"
    } else {
        "Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File','$escapedPs1') -WindowStyle Hidden"
    }
    $helper = 'try { Wait-Process -Id ' + $PID + ' -Timeout 5 -ErrorAction SilentlyContinue } catch { Start-Sleep -Milliseconds 500 }; ' + $launchPart
    Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-Command', $helper) -WindowStyle Hidden

    $script:SkipClosePrompt = $true
    Append-Log ('正在重启 dsh-luncher（v' + $newVersion + '）...' + [Environment]::NewLine)
    Start-Sleep -Milliseconds 200
    $script:Window.Close()
}

function Start-HotUpdateDownload ($state) {
    $entry = $state.Urls[$state.UrlIndex]
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(120)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('dsh-luncher')
    $state.Client = $client
    $state.Task = $client.GetByteArrayAsync($entry.Url)
    Append-Log ('下载热更新包（' + $entry.Label + '）...' + [Environment]::NewLine)
}

function Start-AppUpdate {
    if ($script:HotUpdate) { return }
    if ($script:PendingRestartVersion) {
        Restart-Launcher $script:PendingRestartVersion
        return
    }
    $release = $script:LatestRelease
    if (-not $release) { return }
    $current = Get-AppVersion

    $answer = [System.Windows.MessageBox]::Show(
        '发现新版本 ' + $release.tag_name + '（当前 v' + $current + '）。' + [Environment]::NewLine + [Environment]::NewLine +
        '立即执行热更新？更新完成后仅需重启启动器，无需下载和重新运行安装包，现有实例与配置不受影响。',
        '热更新', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }

    $urls = @(Get-HotUpdateUrls $release)
    if ($urls.Count -eq 0) {
        [System.Windows.MessageBox]::Show('该版本没有可用的热更新源。', '热更新') | Out-Null
        return
    }

    $state = @{
        Release  = $release
        Version  = ([string]$release.tag_name -replace '^v', '')
        Urls     = $urls
        UrlIndex = 0
        Client   = $null
        Task     = $null
    }
    $script:HotUpdate = $state
    Update-AppVersionLabel
    Start-HotUpdateDownload $state
}

function Step-HotUpdate {
    $state = $script:HotUpdate
    if (-not $state -or -not $state.Task -or -not $state.Task.IsCompleted) { return }

    $task = $state.Task
    $client = $state.Client
    $entry = $state.Urls[$state.UrlIndex]

    if ($task.IsFaulted -or $task.IsCanceled) {
        try { if ($client) { $client.Dispose() } } catch { }
        $errMsg = if ($task.Exception -and $task.Exception.InnerException) { $task.Exception.InnerException.Message } else { '下载被取消或超时' }
        Append-Log ('热更新源 ' + $entry.Label + ' 下载失败：' + $errMsg + [Environment]::NewLine)

        if (($state.UrlIndex + 1) -lt $state.Urls.Count) {
            $state.UrlIndex++
            Start-HotUpdateDownload $state
            return
        }

        $script:HotUpdate = $null
        Update-AppVersionLabel
        [System.Windows.MessageBox]::Show('热更新下载失败：' + $errMsg, '热更新') | Out-Null
        return
    }

    $bytes = $null
    try {
        $bytes = $task.GetAwaiter().GetResult()
    } catch {
        try { if ($client) { $client.Dispose() } } catch { }
        $script:HotUpdate = $null
        Update-AppVersionLabel
        [System.Windows.MessageBox]::Show('读取更新包失败：' + $_.Exception.Message, '热更新') | Out-Null
        return
    }
    try { if ($client) { $client.Dispose() } } catch { }
    $script:HotUpdate = $null

    $tempZip = Join-Path $env:TEMP ('dsh-luncher-hotupdate-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        [System.IO.File]::WriteAllBytes($tempZip, $bytes)
        Append-Log ('更新包下载完成（' + (Format-Size $bytes.Length) + '），正在校验并替换程序文件...' + [Environment]::NewLine)
        $result = Apply-HotUpdateZip $tempZip $state.Version $script:Root
        Append-Log ('热更新完成（v' + $result.Version + '，已更新 ' + $result.UpdatedFiles.Count + ' 个文件）。' + [Environment]::NewLine)
        Update-AppVersionLabel
        Restart-Launcher $result.Version
    } catch {
        Update-AppVersionLabel
        Write-Crash 'Step-HotUpdate' $_
        [System.Windows.MessageBox]::Show('热更新失败：' + $_.Exception.Message, '热更新') | Out-Null
    } finally {
        if (Test-Path $tempZip) { Remove-Item $tempZip -Force -ErrorAction SilentlyContinue }
    }
}

function Prompt-RestartIfRunning ($inst, [string]$what) {
    if (-not $inst -or -not $script:Running[$inst.name]) { return }
    $ans = [System.Windows.MessageBox]::Show(
        '实例「' + $inst.name + '」当前正在运行，新的' + $what + '需要重启实例才能生效。' +
        [Environment]::NewLine + [Environment]::NewLine + '现在立即重启该实例吗？',
        '重启实例', 'YesNo', 'Question')
    if ($ans -ne 'Yes') {
        Append-Log ('提示：实例 ' + $inst.name + ' 的新' + $what + '将在下次重启后生效。' + [Environment]::NewLine)
        return
    }
    Stop-Instance $inst.name
    Start-Sleep -Milliseconds 400
    $fresh = Get-Instances | Where-Object { $_.name -eq $inst.name } | Select-Object -First 1
    if ($fresh) {
        try { Start-Instance $fresh } catch { Show-Error 'RestartInstance' $_ }
    }
}

function Set-InstanceHomeMode ($inst, [string]$mode) {
    if ((Get-HomeMode $inst) -eq $mode) { return }

    $target = switch ($mode) {
        'desktop'    { Join-Path $env:USERPROFILE '.dsh' }
        'shared'     { Join-Path $script:DataRoot 'shared-home' }
        'hybrid'     { Join-Path (Get-InstanceDir $inst.name) 'home' }
        'workspaces' { Join-Path (Get-InstanceDir $inst.name) 'home' }
        default      { Join-Path (Get-InstanceDir $inst.name) 'home' }
    }

    $label = switch ($mode) {
        'hybrid'     { '桌面模型与工作区（首次导入桌面端模型与凭证、实时互通桌面端工作区和会话；后续实例内自由修改模型，插件完全独立）' }
        'desktop'    { '完整桌面端（直接共用 ~/.dsh，含插件）' }
        'shared'     { '共享配置' }
        'workspaces' { '共享工作区（多实例共用启动器内工作区，与桌面端隔离）' }
        default      { '独立配置（工作区、模型、插件全部独立）' }
    }

    $message = '把「' + $inst.name + '」的配置来源改成 ' + $label + '？' + [Environment]::NewLine + [Environment]::NewLine +
    'DSH_HOME：' + [Environment]::NewLine + $target +
    [Environment]::NewLine + [Environment]::NewLine +
    '原来的目录和桌面端数据都不会被删除。'

    $answer = [System.Windows.MessageBox]::Show($message, '配置来源', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }

    $inst | Add-Member -NotePropertyName homeMode -NotePropertyValue $mode -Force
    $inst | Add-Member -NotePropertyName shareHome -NotePropertyValue $false -Force
    Save-Instance $inst | Out-Null

    $homePath = Get-InstanceHome $inst
    switch ($mode) {
        'hybrid' {
            Enable-HybridDesktopMode $homePath
        }
        'workspaces' {
            if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null }
            Enable-WorkspaceSharing $homePath
        }
        'own' {
            # 切回独立配置时，安全解绑指向桌面端或共享目录的 junction（不删目标数据）
            Unlink-DirectoryJunction (Join-Path $homePath 'storages')
            Unlink-DirectoryJunction (Join-Path $homePath 'sessions')
            Unlink-DirectoryJunction (Join-Path $homePath 'attachments')
        }
    }
    Refresh-InstanceList
    Append-Log ('实例 ' + $inst.name + ' 配置来源改为 ' + $mode + [Environment]::NewLine)
    Prompt-RestartIfRunning $inst '配置来源'
}

function Show-InputDialog ([string]$title, [string]$label, [string]$default) {
    $dlg = [System.Windows.Window]::new()
    $dlg.Title = $title
    $dlg.Width = 420
    $dlg.SizeToContent = 'Height'
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.ResizeMode = 'NoResize'
    $dlg.Resources.MergedDictionaries.Add((New-ThemeDictionary $script:Theme))
    $dlg.SetResourceReference([System.Windows.Window]::BackgroundProperty, 'WindowBrush')
    $dlg.SetResourceReference([System.Windows.Window]::ForegroundProperty, 'TextBrush')
    $dlg.FontFamily = [System.Windows.Media.FontFamily]::new('Microsoft YaHei UI')

    $panel = [System.Windows.Controls.StackPanel]::new()
    $panel.Margin = [System.Windows.Thickness]::new(18)

    $text = [System.Windows.Controls.TextBlock]::new()
    $text.Text = $label
    $text.TextWrapping = 'Wrap'
    $text.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
    $panel.Children.Add($text) | Out-Null

    $box = [System.Windows.Controls.TextBox]::new()
    $box.Text = $default
    $panel.Children.Add($box) | Out-Null

    $buttons = [System.Windows.Controls.StackPanel]::new()
    $buttons.Orientation = 'Horizontal'
    $buttons.HorizontalAlignment = 'Right'
    $buttons.Margin = [System.Windows.Thickness]::new(0, 14, 0, 0)

    $ok = [System.Windows.Controls.Button]::new()
    $ok.Content = '确定'
    $ok.Width = 90
    $ok.Margin = [System.Windows.Thickness]::new(0, 0, 8, 0)
    $ok.IsDefault = $true
    $ok.Style = $script:Window.FindResource('PrimaryButton')
    $cancel = [System.Windows.Controls.Button]::new()
    $cancel.Content = '取消'
    $cancel.Width = 90
    $cancel.IsCancel = $true
    $cancel.Style = $script:Window.FindResource('SecondaryButton')

    $buttons.Children.Add($ok) | Out-Null
    $buttons.Children.Add($cancel) | Out-Null
    $panel.Children.Add($buttons) | Out-Null

    $dlg.Content = $panel
    $script:InputResult = $null
    $script:InputBox = $box
    $script:InputWindow = $dlg

    $ok.Add_Click({
        $script:InputResult = $script:InputBox.Text.Trim()
        $script:InputWindow.Close()
    })

    $dlg.ShowDialog() | Out-Null
    return $script:InputResult
}

function Edit-InstancePort ($inst) {
    $current = [string]$inst.port
    $entered = Show-InputDialog ('修改端口 - ' + $inst.name) '给这个实例换一个监听端口（1-65535）：' $current
    if (-not $entered) { return }

    $port = 0
    if (-not [int]::TryParse($entered, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        [System.Windows.MessageBox]::Show('端口无效，请输入 1-65535 之间的数字。', '修改端口') | Out-Null
        return
    }

    if ($port -ne [int]$inst.port) {
        $others = @(Get-Instances | Where-Object { $_.name -ne $inst.name -and [int]$_.port -eq $port })
        if ($others.Count -gt 0) {
            [System.Windows.MessageBox]::Show('端口 ' + $port + ' 已被实例「' + $others[0].name + '」占用。', '修改端口') | Out-Null
            return
        }
        if (-not (Test-PortFree $port)) {
            $answer = [System.Windows.MessageBox]::Show(
                '端口 ' + $port + ' 现在被别的进程占用着。' + [Environment]::NewLine + [Environment]::NewLine + '仍然保存这个端口吗？',
                '修改端口', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
        }
    }

    $inst | Add-Member -NotePropertyName port -NotePropertyValue $port -Force
    Save-Instance $inst | Out-Null
    Refresh-InstanceList
    Append-Log ('实例 ' + $inst.name + ' 端口改为 ' + $port + [Environment]::NewLine)
    Prompt-RestartIfRunning $inst '端口'
}

function Get-NpmPath {
    $nodeEntry = Get-DefaultNodeEntry
    if ($nodeEntry -and $nodeEntry.Path) {
        $nodeDir = Split-Path $nodeEntry.Path -Parent
        foreach ($name in @('npm.cmd', 'npm.exe', 'npm')) {
            $candidate = Join-Path $nodeDir $name
            if (Test-Path $candidate -PathType Leaf) { return $candidate }
        }
    }
    foreach ($name in @('npm.cmd', 'npm.exe', 'npm')) {
        $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    throw '找不到 npm，请确认已安装 Node.js 或在右侧「Node 版本」中选择可用的 Node。'
}

function Test-PortOpen ([int]$port) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync('127.0.0.1', $port)
        if ($task.Wait(200)) { return $client.Connected }
        return $false
    } catch { return $false } finally { $client.Dispose() }
}

function Test-PortFree ([int]$port) {
    try {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
        $l.Start(); $l.Stop(); return $true
    } catch { return $false }
}

function Get-FreePort {
    $used = @(Get-Instances | ForEach-Object { [int]$_.port })
    for ($p = 8889; $p -lt 8999; $p++) {
        if ($used -contains $p) { continue }
        if (Test-PortFree $p) { return $p }
    }
    return 8889
}

function Get-BinPath ([string]$version) {
    return (Join-Path $script:VersionsRoot (Join-Path $version 'node_modules\@deepseek-ai\dsh\lib\bin.js'))
}

function Get-InstanceBin ($inst) {
    if ($inst.bin -and (Test-Path $inst.bin)) { return $inst.bin }
    $derived = Get-BinPath $inst.dshVersion
    if (Test-Path $derived) { return $derived }
    return $null
}

function Seed-Home ([string]$homePath) {
    $legacy = Join-Path $env:USERPROFILE '.dsh'
    if (-not (Test-Path $legacy)) { return }
    foreach ($f in $script:SeedFiles) {
        $src = Join-Path $legacy $f
        $dst = Join-Path $homePath $f
        if ((Test-Path $src) -and -not (Test-Path $dst)) { Copy-Item $src $dst -Force }
    }
}

# ------------------------------------------------------------------ 版本

function Get-InstalledVersions {
    $allInstances = @(Get-Instances)
    $rows = @()
    foreach ($d in @(Get-ChildItem $script:VersionsRoot -Directory -ErrorAction SilentlyContinue)) {
        $pkg = Join-Path $d.FullName 'node_modules\@deepseek-ai\dsh\package.json'
        if (-not (Test-Path $pkg)) { continue }
        $v = (Get-Content $pkg -Raw -Encoding utf8 | ConvertFrom-Json).version
        # 只有 package.json 没有 libin.js 说明装了一半（中断、磁盘满、被占用），标出来
        $bin = Join-Path $d.FullName 'node_modules\@deepseek-ai\dsh\lib\bin.js'
        $ok = Test-Path $bin
        $usedCount = @($allInstances | Where-Object { $_.dshVersion -eq $v }).Count
        $rows += [pscustomobject]@{
            Version    = $v
            Source     = 'versions\'
            Display    = $(if ($ok) { $v } else { $v + '（不完整）' })
            StateLabel = $(if ($ok) { '正常' } else { '不完整' })
            UsageLabel = $(if ($usedCount -gt 0) { [string]$usedCount + ' 个实例' } else { '未使用' })
            Ok         = $ok
        }
    }
    return @($rows | Sort-Object Version -Descending)
}

function Get-RegistryInfo {
    $base = (Get-RegistryUrl).TrimEnd('/')
    $m = Invoke-RestMethod ($base + '/@deepseek-ai%2Fdsh') -TimeoutSec 25
    return [pscustomobject]@{
        Latest   = $m.'dist-tags'.latest
        Next     = $m.'dist-tags'.next
        Alpha    = $m.'dist-tags'.alpha
        Versions = @($m.versions.PSObject.Properties.Name)
    }
}

# ------------------------------------------------------------------ 日志

function Append-Log ([string]$text) {
    if (-not $text) { return }
    $script:TxtLog.AppendText($text)
    $script:TxtLog.ScrollToEnd()
}

function Read-OneLog ($entry) {
    if (-not $entry.Path) { return }
    if (-not (Test-Path $entry.Path)) { return }
    try {
        $fs = [System.IO.File]::Open($entry.Path, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $fs.Seek($entry.Pos, [System.IO.SeekOrigin]::Begin) | Out-Null
            $sr = [System.IO.StreamReader]::new($fs)
            $text = $sr.ReadToEnd()
            $entry.Pos = $fs.Position
            $sr.Dispose()
        } finally { $fs.Dispose() }
        if ($text) { Append-Log $text }
    } catch { }
}

function Read-NewLog {
    foreach ($entry in @($script:Tail)) { Read-OneLog $entry }
}

function Write-Crash ([string]$where, $err) {
    try {
        $detail = if ($err -is [System.Management.Automation.ErrorRecord]) { $err.Exception } else { $err }
        $text = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  [' + $where + ']  ' +
            $detail.GetType().Name + ': ' + $detail.Message + [Environment]::NewLine +
            $detail.StackTrace + [Environment]::NewLine + [Environment]::NewLine
        Add-Content -Path (Join-Path $script:LogsRoot 'crash.log') -Value $text -Encoding utf8
    } catch { }
}

function Show-Error ([string]$where, $err) {
    Write-Crash $where $err
    $msg = if ($err -is [System.Management.Automation.ErrorRecord]) { $err.Exception.Message } else { $err.Message }
    [System.Windows.MessageBox]::Show(
        $msg + [Environment]::NewLine + [Environment]::NewLine + '详情已写入 logs\crash.log',
        '出错了') | Out-Null
}

# ------------------------------------------------------------------ 实例

function Start-Instance ($inst) {
    if ($script:Running[$inst.name]) {
        [System.Windows.MessageBox]::Show('该实例已在运行。', '提示') | Out-Null
        return
    }
    $sourceDir = $inst.source
    $bin = $null
    $entry = $null
    if ($sourceDir) {
        $entry = Join-Path $sourceDir 'apps\cli\src\bin.ts'
        if (-not (Test-Path $entry)) {
            [System.Windows.MessageBox]::Show('源码目录缺少 apps\cli\src\bin.ts：' + [Environment]::NewLine + $sourceDir, '源码无效') | Out-Null
            return
        }
        if (-not (Test-Path (Join-Path $sourceDir 'node_modules'))) {
            [System.Windows.MessageBox]::Show('源码目录还没有依赖，请先执行：' + [Environment]::NewLine + 'pnpm install' + [Environment]::NewLine + 'pnpm run build', '依赖缺失') | Out-Null
            return
        }
    } else {
        $bin = Get-InstanceBin $inst
        if (-not $bin) {
            $expected = Get-BinPath $inst.dshVersion
            $message = '版本 ' + $inst.dshVersion + ' 的 dsh 没有装好（缺少 lib\bin.js）。' +
                [Environment]::NewLine + [Environment]::NewLine +
                '期望路径：' + [Environment]::NewLine + $expected +
                [Environment]::NewLine + [Environment]::NewLine +
                '请在右侧重新安装该版本；如果列表里显示「不完整」，先删掉再装。'
            [System.Windows.MessageBox]::Show($message, '缺少版本') | Out-Null
            return
        }
    }

    $homePath = Get-InstanceHome $inst
    $homeMode = Get-HomeMode $inst
    switch ($homeMode) {
        'hybrid' {
            Enable-HybridDesktopMode $homePath
        }
        'workspaces' {
            if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null }
            Seed-SettingsFile $homePath
            Enable-WorkspaceSharing $homePath
        }
        'own' {
            if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null }
            Seed-SettingsFile $homePath
        }
    }

    # 同一份 home 被两个进程同时写会互相抢存储，先提醒
    $conflicts = @()
    foreach ($runningName in @($script:Running.Keys)) {
        $other = Get-Instances | Where-Object { $_.name -eq $runningName } | Select-Object -First 1
        if ($other -and (Get-InstanceHome $other) -eq $homePath) { $conflicts += $runningName }
    }
    if ($conflicts.Count -gt 0) {
        $answer = [System.Windows.MessageBox]::Show(
            '实例「' + ($conflicts -join '、') + '」正在使用同一份配置目录：' + [Environment]::NewLine + $homePath +
            [Environment]::NewLine + [Environment]::NewLine +
            '两个 dsh 进程同时写同一份存储可能互相覆盖，出现「无法保存」之类的错误。' +
            [Environment]::NewLine + [Environment]::NewLine + '仍然启动吗？',
            '共享配置冲突', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { return }
    }

    if (-not (Test-Path $homePath)) {
        New-Item -ItemType Directory -Path $homePath -Force | Out-Null
        Seed-Home $homePath
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $base = Join-Path $script:LogsRoot ($inst.name + '-' + $stamp)
    $outLog = $base + '.out.log'
    $errLog = $base + '.err.log'
    $node = Get-NodePath $inst
    $nodeEntry = Get-NodeEntryByPath $node
    $nodeVerText = if ($nodeEntry) { $nodeEntry.Version } else { '' }
    $port = [int]$inst.port

    # 端口被占用：如果是上次没退干净的同一个版本，直接清掉；否则明确报错
    if (-not (Test-PortFree $port)) {
        $owner = $null
        try {
            $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop | Select-Object -First 1
            if ($conn) {
                $owner = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $conn.OwningProcess) -ErrorAction SilentlyContinue
            }
        } catch { }

        $isOurs = $owner -and $owner.CommandLine -and $owner.CommandLine.Contains($inst.dshVersion)
        if ($isOurs) {
            try { taskkill /PID $owner.ProcessId /T /F 2>&1 | Out-Null } catch { }
            Start-Sleep -Milliseconds 900
        }

        if (-not (Test-PortFree $port)) {
            $detail = if ($owner) { 'PID ' + $owner.ProcessId + '  ' + $owner.Name } else { '未知进程' }
            [System.Windows.MessageBox]::Show(
                '端口 ' + $port + ' 已被占用（' + $detail + '）。' + [Environment]::NewLine + [Environment]::NewLine +
                '请结束该进程，或用「新增实例」给这个版本换一个端口。',
                '端口被占用') | Out-Null
            return
        }
    }

    if ($sourceDir) {
        $argList = @('--import', 'tsx/esm', $entry, 'web', '--port', "$port", '--no-open')
        $workDir = $sourceDir
    } else {
        $argList = @($bin, 'web', '--port', "$port", '--no-open')
        $workDir = if ($inst.cwd -and (Test-Path $inst.cwd)) { $inst.cwd } else { $script:Root }
    }

    $nodeDir = Split-Path $node -Parent
    $childPath = if ($env:PATH) { $nodeDir + ';' + $env:PATH } else { $nodeDir }
    $proc = Start-Process -FilePath $node -ArgumentList $argList -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden -PassThru -Environment @{ DSH_HOME = $homePath; DSH_LAUNCHER_INSTANCE = $inst.name; PATH = $childPath } -WorkingDirectory $workDir

    $script:Running[$inst.name] = @{
        Process = $proc
        Port    = $port
        Ready   = $false
        Url     = ''
        Log     = $outLog
        ErrLog  = $errLog
        Home    = $homePath
    }
    $script:Tail = @(
        @{ Path = $outLog; Pos = 0 },
        @{ Path = $errLog; Pos = 0 }
    )
    $script:TxtLog.Clear()
    $script:TxtLogPath.Text = $outLog
    Append-Log ('启动 ' + $inst.name + '  (' + $inst.dshVersion + ')' + [Environment]::NewLine)
    Append-Log ('Node     = ' + $(if ($nodeVerText) { $nodeVerText + '  ' } else { '' }) + $node + [Environment]::NewLine)
    Append-Log ('DSH_HOME = ' + $homePath + [Environment]::NewLine)
    Append-Log ('端口     = ' + $port + [Environment]::NewLine + [Environment]::NewLine)
    Refresh-InstanceList
}

function Stop-Instance ([string]$name) {
    $r = $script:Running[$name]
    if (-not $r) { return }
    try { & taskkill /PID $r.Process.Id /T /F 2>&1 | Out-Null } catch { }
    $script:Running.Remove($name)
    Append-Log ([Environment]::NewLine + '已停止 ' + $name + [Environment]::NewLine)
    Refresh-InstanceList
}

function Get-SelectedInstance {
    $row = $script:LstInstances.SelectedItem
    if (-not $row) { return $null }
    return (Get-Instances | Where-Object { $_.name -eq $row.Name } | Select-Object -First 1)
}

# ------------------------------------------------------------------ 刷新

function Refresh-InstanceList {
    $selected = $null
    if ($script:LstInstances.SelectedItem) { $selected = $script:LstInstances.SelectedItem.Name }

    $isDark = ($script:Theme -eq 'dark')
    $rows = @()
    foreach ($inst in (Get-Instances)) {
        $status = '已停止'
        $statusColor = if ($isDark) { '#94A3B8' } else { '#64748B' }
        $statusBg    = if ($isDark) { '#252E3F' } else { '#F1F5F9' }
        $statusPulse = $false
        $r = $script:Running[$inst.name]
        if ($r) {
            if ($r.Process.HasExited) {
                $status = '已退出'
                $statusColor = if ($isDark) { '#F87171' } else { '#DC2626' }
                $statusBg    = if ($isDark) { '#3B1E24' } else { '#FEE2E2' }
            } elseif ($r.Ready) {
                $status = '运行中'
                $statusColor = if ($isDark) { '#4ADE80' } else { '#16A34A' }
                $statusBg    = if ($isDark) { '#163326' } else { '#DCFCE7' }
                $statusPulse = $true
            } else {
                $status = '启动中'
                $statusColor = if ($isDark) { '#60A5FA' } else { '#2563EB' }
                $statusBg    = if ($isDark) { '#1B2E4B' } else { '#DBEAFE' }
                $statusPulse = $true
            }
        }
        $verLabel = if ($inst.source) { '源码 ' + $inst.dshVersion } else { $inst.dshVersion }
        $modeLabel = switch (Get-HomeMode $inst) {
            'hybrid'     { '桌面数据/独立插件' }
            'shared'     { '共享配置' }
            'workspaces' { '共享工作区' }
            'desktop'    { '完整桌面端' }
            default      { '独立配置' }
        }
        $homePath = Get-InstanceHome $inst
        $nodeLabel = Get-InstanceNodeLabel $inst
        $tip = '实例：' + $inst.name + [Environment]::NewLine +
               '版本：' + $verLabel + [Environment]::NewLine +
               'Node：' + $nodeLabel + [Environment]::NewLine +
               '配置模式：' + $modeLabel + [Environment]::NewLine +
               'DSH_HOME：' + $homePath
        if ($inst.cwd) { $tip += ([Environment]::NewLine + '工作目录：' + $inst.cwd) }
        $rows += [pscustomobject]@{
            Name        = $inst.name
            Version     = $verLabel
            ModeLabel   = $modeLabel
            Node        = $nodeLabel
            Port        = $inst.port
            Status      = $status
            StatusColor = $statusColor
            StatusBg    = $statusBg
            StatusPulse = $statusPulse
            Home        = $homePath
            Tooltip     = $tip
        }
    }
    $script:LstInstances.ItemsSource = $rows
    if ($selected) {
        foreach ($row in $rows) {
            if ($row.Name -eq $selected) { $script:LstInstances.SelectedItem = $row; break }
        }
    }
    # 重建列表会清空选中项，这里补回第一行，避免“启动”按钮点了没反应
    if (-not $script:LstInstances.SelectedItem -and $rows.Count -gt 0) {
        $script:LstInstances.SelectedIndex = 0
    }
    if ($script:NavInstances) {
        $script:NavInstances.Content = '实例管理 (' + $rows.Count + ')'
    }
    $script:LastHash = ($rows | ForEach-Object { $_.Name + ':' + $_.Status }) -join '|'
}

function Refresh-VersionList {
    $selectedVer = $null
    if ($script:LstVersions.SelectedItem) { $selectedVer = $script:LstVersions.SelectedItem.Version }

    $rows = @(Get-InstalledVersions)
    $script:LstVersions.ItemsSource = $rows
    if ($selectedVer) {
        foreach ($r in $rows) {
            if ($r.Version -eq $selectedVer) { $script:LstVersions.SelectedItem = $r; break }
        }
    }
    if (-not $script:LstVersions.SelectedItem -and $rows.Count -gt 0) {
        $script:LstVersions.SelectedIndex = 0
    }
    if ($script:TxtVersionCount) { $script:TxtVersionCount.Text = '（' + $rows.Count + ' 个）' }
    if ($script:NavVersions) { $script:NavVersions.Content = '版本管理 (' + $rows.Count + ')' }

    $installed = @($rows | ForEach-Object { $_.Version })

    $items = @()
    if ($script:Registry) {
        foreach ($v in ($script:Registry.Versions | Sort-Object -Descending)) {
            if ($installed -contains $v) { continue }
            $tag = ''
            if ($v -eq $script:Registry.Latest) { $tag = '  (latest)' }
            elseif ($v -eq $script:Registry.Next) { $tag = '  (next)' }
            elseif ($v -eq $script:Registry.Alpha) { $tag = '  (alpha)' }
            $items += ($v + $tag)
        }
    }
    $script:CmbAvailable.ItemsSource = $items
    if ($items.Count -gt 0) { $script:CmbAvailable.SelectedIndex = 0 }

    if ($script:Registry) {
        $script:LblLatest.Text = 'dsh 最新：' + $script:Registry.Latest
        if ($script:TxtTagLatest) { $script:TxtTagLatest.Text = $(if ($script:Registry.Latest) { $script:Registry.Latest } else { '-' }) }
        if ($script:TxtTagNext)   { $script:TxtTagNext.Text   = $(if ($script:Registry.Next)   { $script:Registry.Next }   else { '-' }) }
        if ($script:TxtTagAlpha)  { $script:TxtTagAlpha.Text  = $(if ($script:Registry.Alpha)  { $script:Registry.Alpha }  else { '-' }) }
    }
}

# ------------------------------------------------------------------ 安装

function Install-Version ([string]$version) {
    if ($script:Install) {
        [System.Windows.MessageBox]::Show('已有安装任务在进行。', '提示') | Out-Null
        return
    }
    $target = Join-Path $script:VersionsRoot $version
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    $outLog = Join-Path $script:LogsRoot ('install-' + $version + '.out.log')
    $errLog = Join-Path $script:LogsRoot ('install-' + $version + '.err.log')

    # 注意：不能写成 @('i','-g','@deepseek-ai/dsh@' + $version, ...) —— 数组字面量里的 + 会被拆成两个元素
    $npm = Get-NpmPath
    $spec = '@deepseek-ai/dsh@' + $version
    $registry = Get-RegistryUrl
    $npmDir = Split-Path $npm -Parent
    $installPath = if ($env:PATH) { $npmDir + ';' + $env:PATH } else { $npmDir }
    $proc = Start-Process -FilePath $npm -ArgumentList @('i', '-g', $spec, '--prefix', $target, '--registry', $registry, '--no-audit', '--no-fund') -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden -PassThru -Environment @{ PATH = $installPath }

    $script:Install = @{ Process = $proc; Version = $version; Log = $outLog }
    $script:Tail = @(
        @{ Path = $outLog; Pos = 0 },
        @{ Path = $errLog; Pos = 0 }
    )
    $script:TxtLog.Clear()
    $script:TxtLogPath.Text = $outLog
    Append-Log ('npm install @deepseek-ai/dsh@' + $version + ' -> ' + $target + [Environment]::NewLine)
    $script:TxtInstallState.Text = '正在安装 ' + $version + ' ...'
    $script:BtnInstall.IsEnabled = $false
}

# ------------------------------------------------------------------ 插件迁移

function Get-InstalledPlugins ([string]$homePath) {
    if (-not $homePath) { return @() }
    $pkgFile = Join-Path $homePath 'profiles\web\package.json'
    if (-not (Test-Path $pkgFile -PathType Leaf)) { return @() }
    try {
        $pkg = Get-Content $pkgFile -Raw -Encoding utf8 | ConvertFrom-Json
    } catch { return @() }

    $bundles = @()
    if ($pkg.PSObject.Properties['dsh'] -and $pkg.dsh -and
        $pkg.dsh.PSObject.Properties['profile'] -and $pkg.dsh.profile -and
        $pkg.dsh.profile.PSObject.Properties['bundles']) {
        $bundles = @($pkg.dsh.profile.bundles)
    }

    $list = @()
    if ($pkg.PSObject.Properties['dependencies'] -and $pkg.dependencies) {
        foreach ($prop in @($pkg.dependencies.PSObject.Properties | Sort-Object Name)) {
            $list += [pscustomobject]@{
                Name      = [string]$prop.Name
                Spec      = [string]$prop.Value
                InBundles = ($bundles -contains [string]$prop.Name)
            }
        }
    }
    return $list
}

function Resolve-PluginTargetSpec ([string]$pkgName, [string]$sourceSpec, [string]$targetDshVersion, [bool]$matchTargetVersion) {
    if ($sourceSpec -match '^(link:|file:|workspace:|git\+|https?://)') {
        return $sourceSpec
    }
    if (-not $matchTargetVersion) {
        return ($pkgName + '@' + $sourceSpec)
    }
    if ($pkgName -like '@deepseek-ai/dsh-*' -and $targetDshVersion -and $targetDshVersion -ne 'source') {
        try {
            $base = (Get-RegistryUrl).TrimEnd('/')
            $encoded = [uri]::EscapeDataString($pkgName)
            $meta = Invoke-RestMethod ($base + '/' + $encoded) -TimeoutSec 8
            if ($meta -and $meta.versions) {
                if ($meta.versions.PSObject.Properties[$targetDshVersion]) {
                    return ($pkgName + '@' + $targetDshVersion)
                }
                if ($sourceSpec -and $meta.versions.PSObject.Properties[$sourceSpec]) {
                    return ($pkgName + '@' + $sourceSpec)
                }
            }
            if ($meta -and $meta.'dist-tags' -and $meta.'dist-tags'.latest) {
                return ($pkgName + '@' + $meta.'dist-tags'.latest)
            }
        } catch { }
    }
    return ($pkgName + '@' + $sourceSpec)
}

function Merge-MigratedPluginsConfig ([string]$sourceHome, [string]$targetHome, [string[]]$pluginNames, [bool]$syncPatchConfig) {
    # 1. 确保已迁移的插件包被加入目标 package.json 的 dsh.profile.bundles
    $srcPkgFile = Join-Path $sourceHome 'profiles\web\package.json'
    $dstPkgFile = Join-Path $targetHome 'profiles\web\package.json'
    if (Test-Path $dstPkgFile -PathType Leaf) {
        try {
            $srcBundles = @()
            if (Test-Path $srcPkgFile -PathType Leaf) {
                $srcPkg = Get-Content $srcPkgFile -Raw -Encoding utf8 | ConvertFrom-Json
                if ($srcPkg.dsh -and $srcPkg.dsh.profile -and $srcPkg.dsh.profile.bundles) {
                    $srcBundles = @($srcPkg.dsh.profile.bundles)
                }
            }

            $dstPkg = Get-Content $dstPkgFile -Raw -Encoding utf8 | ConvertFrom-Json
            if (-not $dstPkg.PSObject.Properties['dsh'] -or -not $dstPkg.dsh) {
                $dstPkg | Add-Member -NotePropertyName dsh -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            if (-not $dstPkg.dsh.PSObject.Properties['profile'] -or -not $dstPkg.dsh.profile) {
                $dstPkg.dsh | Add-Member -NotePropertyName profile -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            $curBundles = if ($dstPkg.dsh.profile.PSObject.Properties['bundles'] -and $dstPkg.dsh.profile.bundles) {
                @($dstPkg.dsh.profile.bundles)
            } else {
                @('@deepseek-ai/dsh-base', '@deepseek-ai/dsh-web-app')
            }

            $changed = $false
            foreach ($name in @($pluginNames)) {
                $shouldEnable = ($srcBundles.Count -eq 0) -or ($srcBundles -contains $name)
                if ($shouldEnable -and ($curBundles -notcontains $name)) {
                    $curBundles += $name
                    $changed = $true
                }
            }
            if ($changed) {
                $dstPkg.dsh.profile | Add-Member -NotePropertyName bundles -NotePropertyValue $curBundles -Force
                $jsonOut = ($dstPkg | ConvertTo-Json -Depth 15) + "`n"
                [System.IO.File]::WriteAllText($dstPkgFile, $jsonOut, [System.Text.UTF8Encoding]::new($false))
            }
        } catch { }
    }

    # 2. 合并自定义插件配置条目（保留目标实例自身的模型、语言、权限和基础 UI 配置不变）
    if (-not $syncPatchConfig) { return }
    $srcPatch = Join-Path $sourceHome 'profiles\web\cordis.patch.yml'
    if (-not (Test-Path $srcPatch -PathType Leaf)) { return }

    $skipPattern = '^(llm-|agent-default-model$|subagent-model-selection-settings$|locale$|ui-theme$|ui-chat$|ui-settings|permission$|agent-preset-registry$)'
    $srcParsed = Split-YamlTopLevelEntries (Get-Content $srcPatch -Encoding utf8)
    $customEntries = @($srcParsed.Entries | Where-Object { -not ($_.Id -and ($_.Id -match $skipPattern)) })
    if ($customEntries.Count -eq 0) { return }

    $dstPatch = Join-Path $targetHome 'profiles\web\cordis.patch.yml'
    $dstDir = Split-Path $dstPatch -Parent
    if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }

    $dstHeader = @()
    $dstEntries = @()
    if (Test-Path $dstPatch -PathType Leaf) {
        $dstParsed = Split-YamlTopLevelEntries (Get-Content $dstPatch -Encoding utf8)
        $dstHeader = @($dstParsed.Header)
        $dstEntries = @($dstParsed.Entries)
    } else {
        $dstHeader = @($srcParsed.Header)
    }

    $existingIds = @($dstEntries | Where-Object { $_.Id } | ForEach-Object { $_.Id })
    $existingText = @($dstEntries | ForEach-Object { ($_.Lines -join "`n").Trim() })

    $added = @()
    foreach ($e in $customEntries) {
        if ($e.Id -and ($existingIds -contains $e.Id)) { continue }
        $raw = ($e.Lines -join "`n").Trim()
        if ($existingText -contains $raw) { continue }
        $added += $e
    }
    if ($added.Count -eq 0) { return }

    $outLines = New-Object System.Collections.Generic.List[string]
    foreach ($h in $dstHeader) { $outLines.Add($h) }
    foreach ($e in $dstEntries) { foreach ($l in $e.Lines) { $outLines.Add($l) } }
    foreach ($e in $added) { foreach ($l in $e.Lines) { $outLines.Add($l) } }
    $content = ($outLines.ToArray() -join "`n") + "`n"
    [System.IO.File]::WriteAllText($dstPatch, $content, [System.Text.UTF8Encoding]::new($false))
}

function Show-MigratePluginsDialog ([string]$preselectSourceName = '') {
    $instances = @(Get-Instances)
    $desktopHome = Join-Path $env:USERPROFILE '.dsh'
    $desktopPlugins = @(Get-InstalledPlugins $desktopHome)

    $sources = @()
    foreach ($inst in $instances) {
        $hp = Get-InstanceHome $inst
        $pl = @(Get-InstalledPlugins $hp)
        $sources += [pscustomobject]@{
            Key      = $inst.name
            Label    = ($inst.name + '  (' + $inst.dshVersion + ' · ' + $pl.Count + ' 个插件)')
            HomePath = $hp
            Version  = $inst.dshVersion
            Plugins  = $pl
            Instance = $inst
        }
    }
    if ($desktopPlugins.Count -gt 0) {
        $sources += [pscustomobject]@{
            Key      = '__desktop__'
            Label    = ('桌面端 ~/.dsh  (' + $desktopPlugins.Count + ' 个插件)')
            HomePath = $desktopHome
            Version  = ''
            Plugins  = $desktopPlugins
            Instance = $null
        }
    }

    $targets = @()
    foreach ($inst in $instances) {
        $hp = Get-InstanceHome $inst
        $pl = @(Get-InstalledPlugins $hp)
        $targets += [pscustomobject]@{
            Key      = $inst.name
            Label    = ($inst.name + '  (dsh ' + $inst.dshVersion + ' · 已装 ' + $pl.Count + ' 个)')
            HomePath = $hp
            Version  = $inst.dshVersion
            Plugins  = $pl
            Instance = $inst
        }
    }

    if ($targets.Count -eq 0 -or $sources.Count -lt 2) {
        [System.Windows.MessageBox]::Show('至少需要 2 个实例（或桌面端已有插件且至少有 1 个目标实例）才能执行插件迁移。', '迁移插件') | Out-Null
        return $null
    }

    $dlg = [System.Windows.Window]::new()
    $dlg.Title = '迁移已安装插件'
    $dlg.Width = 580
    $dlg.SizeToContent = 'Height'
    $dlg.ResizeMode = 'NoResize'
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.Resources.MergedDictionaries.Add((New-ThemeDictionary $script:Theme))
    $dlg.SetResourceReference([System.Windows.Window]::BackgroundProperty, 'WindowBrush')
    $dlg.SetResourceReference([System.Windows.Window]::ForegroundProperty, 'TextBrush')
    $dlg.FontFamily = [System.Windows.Media.FontFamily]::new('Microsoft YaHei UI')

    $root = [System.Windows.Controls.StackPanel]::new()
    $root.Margin = [System.Windows.Thickness]::new(18)

    $heading = [System.Windows.Controls.TextBlock]::new()
    $heading.Text = '将源实例已安装的插件迁移到新版本实例'
    $heading.FontSize = 15
    $heading.FontWeight = 'SemiBold'
    $heading.Margin = [System.Windows.Thickness]::new(0, 0, 0, 12)
    $root.Children.Add($heading) | Out-Null

    # 源 & 目标选择网格
    $form = [System.Windows.Controls.Grid]::new()
    foreach ($r in 0..2) {
        $rd = [System.Windows.Controls.RowDefinition]::new()
        $rd.Height = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Auto)
        $form.RowDefinitions.Add($rd)
    }
    $c0 = [System.Windows.Controls.ColumnDefinition]::new(); $c0.Width = [System.Windows.GridLength]::new(86)
    $c1 = [System.Windows.Controls.ColumnDefinition]::new()
    $form.ColumnDefinitions.Add($c0); $form.ColumnDefinitions.Add($c1)

    $formLabels = @('源实例', '目标实例', '版本策略')
    for ($i = 0; $i -lt 3; $i++) {
        $lb = [System.Windows.Controls.TextBlock]::new()
        $lb.Text = $formLabels[$i]
        $lb.VerticalAlignment = 'Center'
        $lb.Margin = [System.Windows.Thickness]::new(0, 5, 8, 5)
        [System.Windows.Controls.Grid]::SetRow($lb, $i); [System.Windows.Controls.Grid]::SetColumn($lb, 0)
        $form.Children.Add($lb) | Out-Null
    }

    $cmbSrc = [System.Windows.Controls.ComboBox]::new()
    $cmbSrc.ItemsSource = $sources
    $cmbSrc.DisplayMemberPath = 'Label'
    $cmbSrc.Margin = [System.Windows.Thickness]::new(0, 5, 0, 5)
    [System.Windows.Controls.Grid]::SetRow($cmbSrc, 0); [System.Windows.Controls.Grid]::SetColumn($cmbSrc, 1)
    $form.Children.Add($cmbSrc) | Out-Null

    $cmbDst = [System.Windows.Controls.ComboBox]::new()
    $cmbDst.ItemsSource = $targets
    $cmbDst.DisplayMemberPath = 'Label'
    $cmbDst.Margin = [System.Windows.Thickness]::new(0, 5, 0, 5)
    [System.Windows.Controls.Grid]::SetRow($cmbDst, 1); [System.Windows.Controls.Grid]::SetColumn($cmbDst, 1)
    $form.Children.Add($cmbDst) | Out-Null

    $cmbStrategy = [System.Windows.Controls.ComboBox]::new()
    $cmbStrategy.ItemsSource = @(
        '自动匹配目标 dsh 版本（找不到对应版时回退源版本·推荐）',
        '严格按源实例原版本号安装'
    )
    $cmbStrategy.SelectedIndex = 0
    $cmbStrategy.Margin = [System.Windows.Thickness]::new(0, 5, 0, 5)
    [System.Windows.Controls.Grid]::SetRow($cmbStrategy, 2); [System.Windows.Controls.Grid]::SetColumn($cmbStrategy, 1)
    $form.Children.Add($cmbStrategy) | Out-Null

    $root.Children.Add($form) | Out-Null

    # 插件清单标题栏
    $listHeader = [System.Windows.Controls.Grid]::new()
    $listHeader.Margin = [System.Windows.Thickness]::new(0, 12, 0, 6)
    $lh0 = [System.Windows.Controls.ColumnDefinition]::new()
    $lh1 = [System.Windows.Controls.ColumnDefinition]::new(); $lh1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Auto)
    $listHeader.ColumnDefinitions.Add($lh0); $listHeader.ColumnDefinitions.Add($lh1)

    $lblList = [System.Windows.Controls.TextBlock]::new()
    $lblList.Text = '选择要迁移的插件：'
    $lblList.FontWeight = 'SemiBold'
    $lblList.VerticalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($lblList, 0)
    $listHeader.Children.Add($lblList) | Out-Null

    $btnToggleAll = [System.Windows.Controls.Button]::new()
    $btnToggleAll.Content = '全选 / 反选'
    $btnToggleAll.Style = $script:Window.FindResource('LinkButton')
    [System.Windows.Controls.Grid]::SetColumn($btnToggleAll, 1)
    $listHeader.Children.Add($btnToggleAll) | Out-Null
    $root.Children.Add($listHeader) | Out-Null

    # 插件复选框列表
    $listBorder = [System.Windows.Controls.Border]::new()
    $listBorder.BorderThickness = [System.Windows.Thickness]::new(1)
    $listBorder.CornerRadius = [System.Windows.CornerRadius]::new(8)
    $listBorder.Padding = [System.Windows.Thickness]::new(10, 8, 10, 8)
    $listBorder.SetResourceReference([System.Windows.Controls.Border]::BackgroundProperty, 'SubtlePanelBrush')
    $listBorder.SetResourceReference([System.Windows.Controls.Border]::BorderBrushProperty, 'BorderBrush')

    $scroll = [System.Windows.Controls.ScrollViewer]::new()
    $scroll.MaxHeight = 190
    $scroll.VerticalScrollBarVisibility = 'Auto'
    $pluginStack = [System.Windows.Controls.StackPanel]::new()
    $scroll.Content = $pluginStack
    $listBorder.Child = $scroll
    $root.Children.Add($listBorder) | Out-Null

    # 是否迁移自定义插件配置
    $chkSyncPatch = [System.Windows.Controls.CheckBox]::new()
    $chkSyncPatch.IsChecked = $true
    $chkSyncPatch.Margin = [System.Windows.Thickness]::new(0, 12, 0, 4)
    $chkPatchText = [System.Windows.Controls.TextBlock]::new()
    $chkPatchText.Text = '同时迁移自定义插件配置条目（cordis.patch.yml 中的非模型插件配置，不影响目标模型与工作区）'
    $chkPatchText.TextWrapping = 'Wrap'
    $chkSyncPatch.Content = $chkPatchText
    $root.Children.Add($chkSyncPatch) | Out-Null

    $hintText = [System.Windows.Controls.TextBlock]::new()
    $hintText.Text = '迁移会在后台调用目标版本的 dsh plugin add 命令，并使用当前设置的 npm 下载源，全程不阻塞界面。'
    $hintText.TextWrapping = 'Wrap'
    $hintText.FontSize = 11
    $hintText.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'MutedBrush')
    $hintText.Margin = [System.Windows.Thickness]::new(0, 4, 0, 12)
    $root.Children.Add($hintText) | Out-Null

    $btnRow = [System.Windows.Controls.StackPanel]::new()
    $btnRow.Orientation = 'Horizontal'
    $btnRow.HorizontalAlignment = 'Right'

    $btnOk = [System.Windows.Controls.Button]::new()
    $btnOk.Content = '开始迁移'
    $btnOk.Style = $script:Window.FindResource('PrimaryButton')
    $btnOk.Width = 100
    $btnOk.Margin = [System.Windows.Thickness]::new(0, 0, 8, 0)
    $btnOk.IsDefault = $true

    $btnCancel = [System.Windows.Controls.Button]::new()
    $btnCancel.Content = '取消'
    $btnCancel.Width = 90
    $btnCancel.IsCancel = $true
    $btnCancel.Style = $script:Window.FindResource('SecondaryButton')

    $btnRow.Children.Add($btnOk) | Out-Null
    $btnRow.Children.Add($btnCancel) | Out-Null
    $root.Children.Add($btnRow) | Out-Null

    $dlg.Content = $root

    $dlgState = @{
        Result     = $null
        CheckBoxes = @()
    }

    $refreshChecks = {
        $pluginStack.Children.Clear()
        $dlgState.CheckBoxes = @()
        $src = $cmbSrc.SelectedItem
        $dst = $cmbDst.SelectedItem
        if (-not $src -or $src.Plugins.Count -eq 0) {
            $empty = [System.Windows.Controls.TextBlock]::new()
            $empty.Text = '该源实例尚未安装外部插件。'
            $empty.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'MutedBrush')
            $empty.Margin = [System.Windows.Thickness]::new(2, 4, 2, 4)
            $pluginStack.Children.Add($empty) | Out-Null
            return
        }
        $dstNames = if ($dst) { @($dst.Plugins | ForEach-Object { $_.Name }) } else { @() }
        $boxes = @()
        foreach ($pl in $src.Plugins) {
            $already = ($dstNames -contains $pl.Name)
            $cb = [System.Windows.Controls.CheckBox]::new()
            $cb.IsChecked = (-not $already)
            $cb.Margin = [System.Windows.Thickness]::new(2, 4, 2, 4)
            $cb.Tag = $pl
            $tb = [System.Windows.Controls.TextBlock]::new()
            $suffix = if ($already) { '   [目标已安装]' } else { '' }
            $tb.Text = $pl.Name + '  (' + $pl.Spec + ')' + $suffix
            $tb.TextWrapping = 'Wrap'
            $cb.Content = $tb
            $pluginStack.Children.Add($cb) | Out-Null
            $boxes += $cb
        }
        $dlgState.CheckBoxes = $boxes
    }.GetNewClosure()

    # 默认选中源：优先 preselectSourceName，否则第一个有插件的源
    $srcIndex = 0
    if ($preselectSourceName) {
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($sources[$i].Key -eq $preselectSourceName) { $srcIndex = $i; break }
        }
    } else {
        for ($i = 0; $i -lt $sources.Count; $i++) {
            if ($sources[$i].Plugins.Count -gt 0) { $srcIndex = $i; break }
        }
    }
    $cmbSrc.SelectedIndex = $srcIndex

    # 默认选中目标：优先与源不同的第一个实例
    $dstIndex = 0
    for ($i = 0; $i -lt $targets.Count; $i++) {
        if ($targets[$i].Key -ne $sources[$srcIndex].Key) { $dstIndex = $i; break }
    }
    $cmbDst.SelectedIndex = $dstIndex

    & $refreshChecks

    $cmbSrc.Add_SelectionChanged({ & $refreshChecks }.GetNewClosure())
    $cmbDst.Add_SelectionChanged({ & $refreshChecks }.GetNewClosure())

    $btnToggleAll.Add_Click({
        if ($dlgState.CheckBoxes.Count -eq 0) { return }
        $allChecked = $true
        foreach ($cb in $dlgState.CheckBoxes) { if (-not $cb.IsChecked) { $allChecked = $false; break } }
        foreach ($cb in $dlgState.CheckBoxes) { $cb.IsChecked = (-not $allChecked) }
    }.GetNewClosure())

    $btnOk.Add_Click({
        $src = $cmbSrc.SelectedItem
        $dst = $cmbDst.SelectedItem
        if (-not $src -or -not $dst) { return }
        if ($src.HomePath.TrimEnd('\').Equals($dst.HomePath.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            [System.Windows.MessageBox]::Show('源实例和目标实例使用同一个 DSH_HOME，无需迁移。', '迁移插件') | Out-Null
            return
        }
        $picked = @()
        foreach ($cb in $dlgState.CheckBoxes) {
            if ($cb.IsChecked) { $picked += $cb.Tag }
        }
        if ($picked.Count -eq 0) {
            [System.Windows.MessageBox]::Show('请至少勾选一个要迁移的插件。', '迁移插件') | Out-Null
            return
        }
        $dlgState.Result = [pscustomobject]@{
            Source             = $src
            Target             = $dst
            Plugins            = $picked
            MatchTargetVersion = ($cmbStrategy.SelectedIndex -eq 0)
            SyncPatchConfig    = [bool]$chkSyncPatch.IsChecked
        }
        $dlg.Close()
    }.GetNewClosure())

    $dlg.ShowDialog() | Out-Null
    return $dlgState.Result
}

function Start-PluginMigration ($choice) {
    if ($script:PluginMigration) {
        [System.Windows.MessageBox]::Show('已有插件迁移任务正在进行，请等待完成。', '提示') | Out-Null
        return
    }

    $src = $choice.Source
    $dst = $choice.Target
    $inst = $dst.Instance
    $targetHome = $dst.HomePath

    # 校验目标实例入口文件存在
    $sourceDir = $inst.source
    $bin = $null
    $entry = $null
    if ($sourceDir) {
        $entry = Join-Path $sourceDir 'apps\cli\src\bin.ts'
        if (-not (Test-Path $entry)) {
            [System.Windows.MessageBox]::Show('目标源码实例缺少 apps\cli\src\bin.ts。', '迁移插件') | Out-Null
            return
        }
    } else {
        $bin = Get-InstanceBin $inst
        if (-not $bin) {
            [System.Windows.MessageBox]::Show('目标实例的 dsh 版本（' + $inst.dshVersion + '）尚未安装完整。', '迁移插件') | Out-Null
            return
        }
    }

    # 确保目标 home 目录按其模式准备就绪
    $homeMode = Get-HomeMode $inst
    if (-not (Test-Path $targetHome)) { New-Item -ItemType Directory -Path $targetHome -Force | Out-Null }
    switch ($homeMode) {
        'hybrid'     { Enable-HybridDesktopMode $targetHome }
        'workspaces' { Seed-SettingsFile $targetHome; Enable-WorkspaceSharing $targetHome }
        'own'        { Seed-SettingsFile $targetHome }
    }

    $node = Get-NodePath $inst
    $registry = Get-RegistryUrl
    $specs = @()
    $pluginNames = @()

    Append-Log ([Environment]::NewLine + '开始迁移插件：' + $src.Key + ' -> ' + $inst.name + ' (dsh ' + $inst.dshVersion + ')' + [Environment]::NewLine)
    foreach ($pl in @($choice.Plugins)) {
        $resolved = Resolve-PluginTargetSpec $pl.Name $pl.Spec $inst.dshVersion $choice.MatchTargetVersion
        $specs += $resolved
        $pluginNames += $pl.Name
        Append-Log ('  • ' + $resolved + [Environment]::NewLine)
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $base = Join-Path $script:LogsRoot ('migrate-plugins-' + $inst.name + '-' + $stamp)
    $outLog = $base + '.out.log'
    $errLog = $base + '.err.log'

    if ($sourceDir) {
        $argList = @('--import', 'tsx/esm', $entry, 'plugin', '--profile', 'web', 'add', '--registry', $registry) + $specs
        $workDir = $sourceDir
    } else {
        $argList = @($bin, 'plugin', '--profile', 'web', 'add', '--registry', $registry) + $specs
        $workDir = $targetHome
    }

    $nodeDir = Split-Path $node -Parent
    $childPath = if ($env:PATH) { $nodeDir + ';' + $env:PATH } else { $nodeDir }
    $proc = Start-Process -FilePath $node -ArgumentList $argList -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden -PassThru -Environment @{
        DSH_HOME            = $targetHome
        PATH                = $childPath
        npm_config_registry = $registry
    } -WorkingDirectory $workDir

    $script:PluginMigration = @{
        Process         = $proc
        SourceHome      = $src.HomePath
        TargetHome      = $targetHome
        TargetInstance  = $inst
        PluginNames     = $pluginNames
        SyncPatchConfig = $choice.SyncPatchConfig
        StartedAt       = (Get-Date)
        OutLog          = $outLog
    }
    $script:Tail = @(
        @{ Path = $outLog; Pos = 0 },
        @{ Path = $errLog; Pos = 0 }
    )
    $script:TxtLogPath.Text = $outLog
    if ($script:TxtInstallState -and -not $script:Install) {
        $script:TxtInstallState.Text = '正在迁移插件到 ' + $inst.name + ' ...'
    }
}

function Step-PluginMigration {
    $m = $script:PluginMigration
    if (-not $m -or -not $m.Process.HasExited) { return }

    Read-NewLog
    $code = $m.Process.ExitCode
    $inst = $m.TargetInstance
    $elapsed = [math]::Round(((Get-Date) - $m.StartedAt).TotalSeconds, 1)
    $script:PluginMigration = $null

    if ($code -eq 0) {
        Merge-MigratedPluginsConfig $m.SourceHome $m.TargetHome $m.PluginNames $m.SyncPatchConfig
        Append-Log ([Environment]::NewLine + '插件迁移完成 -> ' + $inst.name + '（共 ' + $m.PluginNames.Count + ' 个插件，耗时 ' + $elapsed + ' 秒）' + [Environment]::NewLine)
        if ($script:TxtInstallState -and -not $script:Install) {
            $script:TxtInstallState.Text = '已迁移 ' + $m.PluginNames.Count + ' 个插件到 ' + $inst.name
        }
        Prompt-RestartIfRunning $inst '插件'
    } else {
        Append-Log ([Environment]::NewLine + '插件迁移失败（退出码 ' + $code + '），请查看上方日志。' + [Environment]::NewLine)
        if ($script:TxtInstallState -and -not $script:Install) {
            $script:TxtInstallState.Text = '插件迁移失败（退出码 ' + $code + '）'
        }
    }
}

# ------------------------------------------------------------------ 删除版本

function Get-DirSize ([string]$path) {
    if (-not $path -or -not (Test-Path $path)) { return [long]0 }
    $sum = [long]0
    try {
        foreach ($file in [System.IO.Directory]::EnumerateFiles($path, '*', [System.IO.SearchOption]::AllDirectories)) {
            try { $sum += ([System.IO.FileInfo]::new($file)).Length } catch { }
        }
    } catch { }
    return $sum
}

function Format-Size ([long]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N0} KB' -f ($bytes / 1KB)) }
    return ('{0} B' -f $bytes)
}

function Remove-Directory ([string]$path) {
    if (-not $path -or -not (Test-Path $path)) { return $true }
    try { [System.IO.Directory]::Delete($path, $true); return $true }
    catch {
        try { Remove-Item $path -Recurse -Force -ErrorAction Stop; return $true }
        catch { return $false }
    }
}

function Move-ToTrash ([string]$path) {
    if (-not $path -or -not (Test-Path $path)) { return $null }
    try {
        $srcRoot = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($path))
        $trashRootDrive = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($script:TrashRoot))
        if ($srcRoot -and $trashRootDrive -and $srcRoot.Equals($trashRootDrive, [System.StringComparison]::OrdinalIgnoreCase)) {
            if (-not (Test-Path $script:TrashRoot)) {
                $di = New-Item -ItemType Directory -Path $script:TrashRoot -Force
                try { $di.Attributes = $di.Attributes -bor [System.IO.FileAttributes]::Hidden } catch { }
            }
            $leaf = Split-Path $path -Leaf
            $dest = Join-Path $script:TrashRoot (([guid]::NewGuid().ToString('N').Substring(0, 8)) + '-' + $leaf)
            [System.IO.Directory]::Move($path, $dest)
            return $dest
        }
    } catch { }
    return $path
}

function Start-BackgroundDelete ([string]$label, [string[]]$paths, [switch]$Silent) {
    $valid = @($paths | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)
    if ($valid.Count -eq 0) { return }
    $task = [DshFsHelper]::DeletePathsAsync([string[]]$valid)
    $script:BgDeletes.Add([pscustomobject]@{
        Label     = $label
        Paths     = $valid
        Task      = $task
        Silent    = [bool]$Silent
        StartedAt = (Get-Date)
    })
    if (-not $Silent -and $script:TxtInstallState -and -not $script:Install) {
        $script:TxtInstallState.Text = '后台清理 ' + $label + ' 中...'
    }
}

function Step-BackgroundDeletes {
    if ($script:BgDeletes.Count -eq 0) { return }
    for ($i = $script:BgDeletes.Count - 1; $i -ge 0; $i--) {
        $job = $script:BgDeletes[$i]
        if (-not $job.Task.IsCompleted) { continue }
        $script:BgDeletes.RemoveAt($i)

        $failed = @()
        try {
            $res = $job.Task.GetAwaiter().GetResult()
            if ($res) { $failed = @($res) }
        } catch {
            $failed = @($job.Paths)
        }

        if ($job.Silent) { continue }

        $elapsed = [math]::Round(((Get-Date) - $job.StartedAt).TotalSeconds, 1)
        if ($failed.Count -eq 0) {
            Append-Log ('后台清理完成：' + $job.Label + '（耗时 ' + $elapsed + ' 秒）' + [Environment]::NewLine)
            if ($script:TxtInstallState -and -not $script:Install -and $script:BgDeletes.Count -eq 0) {
                $script:TxtInstallState.Text = '已清理 ' + $job.Label
            }
        } else {
            Append-Log ('后台清理部分失败（' + $job.Label + '），以下路径可能正被占用：' + [Environment]::NewLine)
            foreach ($fp in $failed) { Append-Log ('  ! ' + $fp + [Environment]::NewLine) }
            if ($script:TxtInstallState -and -not $script:Install -and $script:BgDeletes.Count -eq 0) {
                $script:TxtInstallState.Text = '部分文件被占用，稍后会自动重试清理'
            }
        }
        Refresh-VersionList
        Refresh-InstanceList
    }
}

function Start-TrashCleanup {
    if (-not (Test-Path $script:TrashRoot)) { return }
    $leftovers = @(Get-ChildItem $script:TrashRoot -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    if ($leftovers.Count -gt 0) {
        Start-BackgroundDelete '残留临时目录' $leftovers -Silent
    }
}

function Get-VersionUsage ([string]$version) {
    $all = @(Get-Instances | Where-Object { $_.dshVersion -eq $version })
    return [pscustomobject]@{
        Npm    = @($all | Where-Object { -not $_.source })
        Source = @($all | Where-Object { $_.source })
    }
}

function Show-RemoveVersionDialog ([string]$version, [string]$versionDir, $npmInstances, $sourceInstances) {
    $dlg = [System.Windows.Window]::new()
    $dlg.Title = '删除版本 ' + $version
    $dlg.Width = 580
    $dlg.SizeToContent = 'Height'
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.Resources.MergedDictionaries.Add((New-ThemeDictionary $script:Theme))
    $dlg.SetResourceReference([System.Windows.Window]::BackgroundProperty, 'WindowBrush')
    $dlg.SetResourceReference([System.Windows.Window]::ForegroundProperty, 'TextBrush')
    $dlg.FontFamily = [System.Windows.Media.FontFamily]::new('Microsoft YaHei UI')
    $dlg.ResizeMode = 'NoResize'

    $panel = [System.Windows.Controls.StackPanel]::new()
    $panel.Margin = [System.Windows.Thickness]::new(18)

    $title = [System.Windows.Controls.TextBlock]::new()
    $title.Text = '删除版本 ' + $version
    $title.FontSize = 16
    $title.FontWeight = 'SemiBold'
    $title.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
    $panel.Children.Add($title) | Out-Null

    $dirText = [System.Windows.Controls.TextBlock]::new()
    $dirText.Text = '版本目录：versions\' + $version + '（计算大小中...）'
    $dirText.TextWrapping = 'Wrap'
    $dirText.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'MutedBrush')
    $dirText.Margin = [System.Windows.Thickness]::new(0, 0, 0, 14)
    $panel.Children.Add($dirText) | Out-Null

    # 用 TextBlock 承载文字：CheckBox 的字符串 Content 会把下划线当成访问键
    $chkInstances = [System.Windows.Controls.CheckBox]::new()
    $chkInstances.IsEnabled = ($npmInstances.Count -gt 0)
    $chkInstances.IsChecked = ($npmInstances.Count -gt 0)
    $chkInstances.Margin = [System.Windows.Thickness]::new(0, 0, 0, 8)
    $instText = [System.Windows.Controls.TextBlock]::new()
    $instText.TextWrapping = 'Wrap'
    $npmNames = ($npmInstances | ForEach-Object { $_.name }) -join '、'
    if ($npmInstances.Count -gt 0) {
        $instText.Text = '同时删除 ' + $npmInstances.Count + ' 个 npm 实例（' + $npmNames + '）及其配置目录（计算大小中...）'
    } else {
        $instText.Text = '没有 npm 实例使用该版本'
    }
    $chkInstances.Content = $instText
    $panel.Children.Add($chkInstances) | Out-Null

    $chkSources = [System.Windows.Controls.CheckBox]::new()
    $chkSources.IsEnabled = ($sourceInstances.Count -gt 0)
    $chkSources.IsChecked = $false
    $chkSources.Margin = [System.Windows.Thickness]::new(0, 0, 0, 8)
    $srcText = [System.Windows.Controls.TextBlock]::new()
    $srcText.TextWrapping = 'Wrap'
    $srcPathsText = ($sourceInstances | ForEach-Object { $_.source }) -join [Environment]::NewLine
    if ($sourceInstances.Count -gt 0) {
        $srcText.Text = '同时删除 ' + $sourceInstances.Count + ' 个源码实例的源码目录和配置目录（计算大小中...）：' + [Environment]::NewLine + $srcPathsText
    } else {
        $srcText.Text = '没有关联的源码目录'
    }
    $chkSources.Content = $srcText
    $panel.Children.Add($chkSources) | Out-Null

    $warn = [System.Windows.Controls.TextBlock]::new()
    $warn.Text = '删除后无法恢复。会话记录、凭证和已下载的依赖都会一并消失。'
    $warn.TextWrapping = 'Wrap'
    $warn.FontSize = 11
    $warn.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'DangerBrush')
    $warn.Margin = [System.Windows.Thickness]::new(0, 8, 0, 14)
    $panel.Children.Add($warn) | Out-Null

    $buttons = [System.Windows.Controls.StackPanel]::new()
    $buttons.Orientation = 'Horizontal'
    $buttons.HorizontalAlignment = 'Right'

    $btnOk = [System.Windows.Controls.Button]::new()
    $btnOk.Content = '删除'
    $btnOk.Style = $script:Window.FindResource('PrimaryButton')
    $btnOk.Width = 90
    $btnOk.Margin = [System.Windows.Thickness]::new(0, 0, 8, 0)
    $btnCancel = [System.Windows.Controls.Button]::new()
    $btnCancel.Content = '取消'
    $btnCancel.Width = 90
    $btnCancel.IsCancel = $true
    $btnCancel.Style = $script:Window.FindResource('SecondaryButton')
    $buttons.Children.Add($btnOk) | Out-Null
    $buttons.Children.Add($btnCancel) | Out-Null
    $panel.Children.Add($buttons) | Out-Null

    $dlg.Content = $panel
    $script:RemoveChoice = $null

    # 后台异步计算各目录体积，不阻塞弹窗弹出与点击操作
    $cts = [System.Threading.CancellationTokenSource]::new()
    $verTask = [DshFsHelper]::GetDirsSizeAsync([string[]]@($versionDir), $cts.Token)

    $homePaths = @()
    foreach ($inst in @($npmInstances)) {
        if ((Get-HomeMode $inst) -in @('own', 'workspaces')) {
            $homePaths += (Get-InstanceHome $inst)
        }
    }
    $homeTask = if ($homePaths.Count -gt 0) { [DshFsHelper]::GetDirsSizeAsync([string[]]$homePaths, $cts.Token) } else { $null }

    $srcPaths = @()
    foreach ($inst in @($sourceInstances)) {
        if ($inst.source) { $srcPaths += $inst.source }
        if ((Get-HomeMode $inst) -in @('own', 'workspaces')) {
            $srcPaths += (Get-InstanceHome $inst)
        }
    }
    $srcTask = if ($srcPaths.Count -gt 0) { [DshFsHelper]::GetDirsSizeAsync([string[]]$srcPaths, $cts.Token) } else { $null }

    $sizeState = @{
        VerDone  = $false
        HomeDone = ($null -eq $homeTask)
        SrcDone  = ($null -eq $srcTask)
    }

    $sizeTimer = [System.Windows.Threading.DispatcherTimer]::new()
    $sizeTimer.Interval = [TimeSpan]::FromMilliseconds(100)
    $sizeTimer.Add_Tick({
        if (-not $sizeState.VerDone -and $verTask.IsCompleted) {
            $sizeState.VerDone = $true
            $sz = if ($verTask.IsCompletedSuccessfully) { Format-Size $verTask.Result } else { '未知大小' }
            $dirText.Text = '版本目录：versions\' + $version + '（' + $sz + '）'
        }
        if (-not $sizeState.HomeDone -and $homeTask -and $homeTask.IsCompleted) {
            $sizeState.HomeDone = $true
            $sz = if ($homeTask.IsCompletedSuccessfully) { Format-Size $homeTask.Result } else { '未知大小' }
            $instText.Text = '同时删除 ' + $npmInstances.Count + ' 个 npm 实例（' + $npmNames + '）及其配置目录（' + $sz + '）'
        }
        if (-not $sizeState.SrcDone -and $srcTask -and $srcTask.IsCompleted) {
            $sizeState.SrcDone = $true
            $sz = if ($srcTask.IsCompletedSuccessfully) { Format-Size $srcTask.Result } else { '未知大小' }
            $srcText.Text = '同时删除 ' + $sourceInstances.Count + ' 个源码实例的源码目录和配置目录（' + $sz + '）：' + [Environment]::NewLine + $srcPathsText
        }
        if ($sizeState.VerDone -and $sizeState.HomeDone -and $sizeState.SrcDone) { $sizeTimer.Stop() }
    }.GetNewClosure())

    $dlg.Add_Loaded({ $sizeTimer.Start() }.GetNewClosure())
    $dlg.Add_Closed({
        try { $sizeTimer.Stop() } catch { }
        try { $cts.Cancel() } catch { }
        try { $cts.Dispose() } catch { }
    }.GetNewClosure())

    $btnOk.Add_Click({
        $script:RemoveChoice = [pscustomobject]@{
            DeleteInstances = [bool]$script:ChkInstances.IsChecked
            DeleteSources   = [bool]$script:ChkSources.IsChecked
        }
        $script:RemoveWindow.Close()
    })

    $script:RemoveWindow = $dlg
    $script:ChkInstances = $chkInstances
    $script:ChkSources = $chkSources

    $dlg.ShowDialog() | Out-Null
    return $script:RemoveChoice
}

function Remove-Version ([string]$version, [bool]$deleteInstances, [bool]$deleteSources) {
    $usage = Get-VersionUsage $version
    $removed = @()
    $toDelete = @()

    foreach ($inst in @($usage.Npm) + @($usage.Source)) {
        if ($script:Running[$inst.name]) { Stop-Instance $inst.name }
    }

    # 先在同盘瞬间重命名移入 .trash（毫秒级），立刻刷新界面，再交给后台线程慢慢删文件
    $versionDir = Join-Path $script:VersionsRoot $version
    if (Test-Path $versionDir) {
        $staged = Move-ToTrash $versionDir
        if ($staged) {
            $toDelete += $staged
            $removed += ('versions\' + $version)
        }
    }

    if ($deleteInstances) {
        foreach ($inst in $usage.Npm) {
            $instDir = if ($inst.dir) { $inst.dir } else { Get-InstanceDir $inst.name }
            if (Test-Path $instDir) {
                $staged = Move-ToTrash $instDir
                if ($staged) { $toDelete += $staged }
            }
            $removed += ('实例 ' + $inst.name)
        }
    }

    if ($deleteSources) {
        foreach ($inst in $usage.Source) {
            if ($inst.source -and (Test-Path $inst.source)) {
                $stagedSrc = Move-ToTrash $inst.source
                if ($stagedSrc) {
                    $toDelete += $stagedSrc
                    $removed += ('source ' + $inst.source)
                }
            }
            $instDir = if ($inst.dir) { $inst.dir } else { Get-InstanceDir $inst.name }
            if (Test-Path $instDir) {
                $staged = Move-ToTrash $instDir
                if ($staged) { $toDelete += $staged }
            }
            $removed += ('实例 ' + $inst.name)
        }
    }

    Refresh-InstanceList
    Refresh-VersionList

    Append-Log ([Environment]::NewLine + '已移除版本 ' + $version + '（后台清理磁盘文件中...）' + [Environment]::NewLine)
    foreach ($item in $removed) { Append-Log ('  - ' + $item + [Environment]::NewLine) }

    Start-BackgroundDelete ('版本 ' + $version) $toDelete
}

function Invoke-RemoveVersion ([string]$version) {
    $usage = Get-VersionUsage $version
    $versionDir = Join-Path $script:VersionsRoot $version

    $choice = Show-RemoveVersionDialog $version $versionDir $usage.Npm $usage.Source
    if (-not $choice) { return }

    Remove-Version $version $choice.DeleteInstances $choice.DeleteSources
}

# ------------------------------------------------------------------ 对话框

function Show-AddDialog ([string]$preselectVersion = '') {
    $dlg = [System.Windows.Window]::new()
    $dlg.Title = '新增实例'
    $dlg.Width = 500
    $dlg.SizeToContent = 'Height'
    $dlg.ResizeMode = 'NoResize'
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.Resources.MergedDictionaries.Add((New-ThemeDictionary $script:Theme))
    $dlg.SetResourceReference([System.Windows.Window]::BackgroundProperty, 'WindowBrush')
    $dlg.SetResourceReference([System.Windows.Window]::ForegroundProperty, 'TextBrush')
    $dlg.FontFamily = [System.Windows.Media.FontFamily]::new('Microsoft YaHei UI')

    $grid = [System.Windows.Controls.Grid]::new()
    $grid.Margin = [System.Windows.Thickness]::new(18)
    foreach ($i in 0..7) {
        $rd = [System.Windows.Controls.RowDefinition]::new()
        $rd.Height = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Auto)
        $grid.RowDefinitions.Add($rd)
    }
    $c0 = [System.Windows.Controls.ColumnDefinition]::new(); $c0.Width = [System.Windows.GridLength]::new(90)
    $c1 = [System.Windows.Controls.ColumnDefinition]::new()
    $grid.ColumnDefinitions.Add($c0); $grid.ColumnDefinitions.Add($c1)

    $versions = @(Get-InstalledVersions | ForEach-Object { $_.Version })
    $defaultName = if ($preselectVersion) {
        $cand = $preselectVersion
        $n = 1
        while (Get-Instances | Where-Object { $_.name -eq $cand }) { $n++; $cand = $preselectVersion + '-' + $n }
        $cand
    } else {
        'instance-' + (Get-Instances).Count
    }

    $labels = @('名称', 'dsh 版本', '端口', '工作目录', 'Node 版本')
    for ($i = 0; $i -lt 5; $i++) {
        $tb = [System.Windows.Controls.TextBlock]::new()
        $tb.Text = $labels[$i]
        $tb.VerticalAlignment = 'Center'
        $tb.Margin = [System.Windows.Thickness]::new(0, 6, 8, 6)
        [System.Windows.Controls.Grid]::SetRow($tb, $i)
        [System.Windows.Controls.Grid]::SetColumn($tb, 0)
        $grid.Children.Add($tb) | Out-Null
    }

    $txtName = [System.Windows.Controls.TextBox]::new()
    $txtName.Text = $defaultName
    $txtName.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    [System.Windows.Controls.Grid]::SetRow($txtName, 0); [System.Windows.Controls.Grid]::SetColumn($txtName, 1)
    $grid.Children.Add($txtName) | Out-Null

    $cmbVer = [System.Windows.Controls.ComboBox]::new()
    $cmbVer.ItemsSource = $versions
    $cmbVer.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    if ($preselectVersion -and ($versions -contains $preselectVersion)) {
        $cmbVer.SelectedItem = $preselectVersion
    } elseif ($versions.Count -gt 0) {
        $cmbVer.SelectedIndex = 0
    }
    [System.Windows.Controls.Grid]::SetRow($cmbVer, 1); [System.Windows.Controls.Grid]::SetColumn($cmbVer, 1)
    $grid.Children.Add($cmbVer) | Out-Null

    $txtPort = [System.Windows.Controls.TextBox]::new()
    $txtPort.Text = [string](Get-FreePort)
    $txtPort.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    [System.Windows.Controls.Grid]::SetRow($txtPort, 2); [System.Windows.Controls.Grid]::SetColumn($txtPort, 1)
    $grid.Children.Add($txtPort) | Out-Null

    $txtCwd = [System.Windows.Controls.TextBox]::new()
    $txtCwd.Text = (Get-Location).Path
    $txtCwd.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    [System.Windows.Controls.Grid]::SetRow($txtCwd, 3); [System.Windows.Controls.Grid]::SetColumn($txtCwd, 1)
    $grid.Children.Add($txtCwd) | Out-Null

    $defNode = Get-DefaultNodeEntry
    $defLabel = if ($defNode) { '跟随全局默认 (' + $defNode.Version + ')' } else { '跟随全局默认' }
    $nodeChoices = @([pscustomobject]@{ Display = $defLabel; Path = '' })
    foreach ($n in @($script:NodeList)) {
        $nodeChoices += [pscustomobject]@{ Display = $n.Display; Path = $n.Path }
    }
    $cmbDlgNode = [System.Windows.Controls.ComboBox]::new()
    $cmbDlgNode.ItemsSource = $nodeChoices
    $cmbDlgNode.DisplayMemberPath = 'Display'
    $cmbDlgNode.SelectedIndex = 0
    $cmbDlgNode.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    [System.Windows.Controls.Grid]::SetRow($cmbDlgNode, 4); [System.Windows.Controls.Grid]::SetColumn($cmbDlgNode, 1)
    $grid.Children.Add($cmbDlgNode) | Out-Null

    $modeLabel = [System.Windows.Controls.TextBlock]::new()
    $modeLabel.Text = '配置来源'
    $modeLabel.VerticalAlignment = 'Center'
    $modeLabel.Margin = [System.Windows.Thickness]::new(0, 6, 8, 6)
    [System.Windows.Controls.Grid]::SetRow($modeLabel, 5); [System.Windows.Controls.Grid]::SetColumn($modeLabel, 0)
    $grid.Children.Add($modeLabel) | Out-Null

    $cmbMode = [System.Windows.Controls.ComboBox]::new()
    $cmbMode.ItemsSource = @('桌面模型与工作区（插件独立·推荐）', '独立配置', '共享工作区', '完整桌面端配置')
    $cmbMode.SelectedIndex = 0
    $cmbMode.Margin = [System.Windows.Thickness]::new(0, 6, 0, 6)
    [System.Windows.Controls.Grid]::SetRow($cmbMode, 5); [System.Windows.Controls.Grid]::SetColumn($cmbMode, 1)
    $grid.Children.Add($cmbMode) | Out-Null

    $modeHint = [System.Windows.Controls.TextBlock]::new()
    $modeHint.Text = '桌面模型与工作区：同步桌面端全部模型与凭证、直连桌面端工作区/会话，但插件完全独立；独立：全部自己一份；共享工作区：启动器内共用工作区；完整桌面端：整份直接用 ~/.dsh'
    $modeHint.TextWrapping = 'Wrap'
    $modeHint.FontSize = 11
    $modeHint.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'MutedBrush')
    $modeHint.Margin = [System.Windows.Thickness]::new(0, 0, 0, 4)
    [System.Windows.Controls.Grid]::SetRow($modeHint, 6); [System.Windows.Controls.Grid]::SetColumn($modeHint, 1)
    $grid.Children.Add($modeHint) | Out-Null

    $panel = [System.Windows.Controls.StackPanel]::new()
    $panel.Orientation = 'Horizontal'
    $panel.HorizontalAlignment = 'Right'
    $panel.Margin = [System.Windows.Thickness]::new(0, 10, 0, 0)
    [System.Windows.Controls.Grid]::SetRow($panel, 7)
    [System.Windows.Controls.Grid]::SetColumn($panel, 1)

    $btnOk = [System.Windows.Controls.Button]::new()
    $btnOk.Content = '确定'
    $btnOk.Style = $script:Window.FindResource('PrimaryButton')
    $btnOk.Width = 90
    $btnOk.Margin = [System.Windows.Thickness]::new(0, 0, 8, 0)
    $btnOk.IsDefault = $true
    $btnCancel = [System.Windows.Controls.Button]::new()
    $btnCancel.Content = '取消'
    $btnCancel.Width = 90
    $btnCancel.IsCancel = $true
    $btnCancel.Style = $script:Window.FindResource('SecondaryButton')

    $panel.Children.Add($btnOk) | Out-Null
    $panel.Children.Add($btnCancel) | Out-Null
    $grid.Children.Add($panel) | Out-Null

    $dlg.Content = $grid
    $script:DlgResult = $null

    $btnOk.Add_Click({
        $name = $script:DlgName.Text.Trim()
        if (-not $name) { [System.Windows.MessageBox]::Show('名称不能为空。', '提示') | Out-Null; return }
        if (Get-Instances | Where-Object { $_.name -eq $name }) {
            [System.Windows.MessageBox]::Show('名称已存在。', '提示') | Out-Null; return
        }
        $port = 0
        if (-not [int]::TryParse($script:DlgPort.Text.Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            [System.Windows.MessageBox]::Show('端口无效。', '提示') | Out-Null; return
        }
        $pickedNode = $script:DlgNode.SelectedItem
        $script:DlgResult = [pscustomobject]@{
            Name      = $name
            Version   = [string]$script:DlgVer.SelectedItem
            Port      = $port
            Cwd       = $script:DlgCwd.Text.Trim()
            NodePath  = $(if ($pickedNode -and $pickedNode.Path) { [string]$pickedNode.Path } else { '' })
            HomeMode  = @('hybrid', 'own', 'workspaces', 'desktop')[[Math]::Max(0, $script:DlgMode.SelectedIndex)]
        }
        $script:DlgWindow.Close()
    })

    $script:DlgWindow = $dlg
    $script:DlgName = $txtName
    $script:DlgVer = $cmbVer
    $script:DlgPort = $txtPort
    $script:DlgCwd = $txtCwd
    $script:DlgNode = $cmbDlgNode
    $script:DlgMode = $cmbMode

    $dlg.ShowDialog() | Out-Null
    return $script:DlgResult
}

# ------------------------------------------------------------------ 导入本机

function Import-Local {
    $candidates = @()

    $roots = @()
    foreach ($p in @($env:NVM_HOME, $env:NVM_ROOT)) { if ($p -and (Test-Path $p)) { $roots += $p } }
    foreach ($cmd in @(Get-Command node -All -CommandType Application -ErrorAction SilentlyContinue)) {
        $dir = Split-Path $cmd.Source -Parent
        if ((Split-Path $dir -Leaf) -in @('.nodejs', '.shim')) { $roots += (Split-Path $dir -Parent) }
    }
    foreach ($root in ($roots | Select-Object -Unique)) {
        $installs = Join-Path $root 'installs'
        if (Test-Path $installs) {
            foreach ($d in @(Get-ChildItem $installs -Directory -ErrorAction SilentlyContinue)) {
                $pkg = Join-Path $d.FullName 'node_modules\@deepseek-ai\dsh\package.json'
                if (Test-Path $pkg) { $candidates += $pkg }
            }
        }
    }
    foreach ($line in @(where.exe dsh 2>$null)) {
        $p = "$line".Trim()
        if (-not $p) { continue }
        $base = if ([System.IO.Path]::GetExtension($p)) { Split-Path $p -Parent } else { $p }
        $pkg = Join-Path $base 'node_modules\@deepseek-ai\dsh\package.json'
        if (Test-Path $pkg) { $candidates += $pkg }
    }
    foreach ($n in @(Find-NodeInstallations)) {
        $nodeDir = Split-Path $n.Path -Parent
        $pkg = Join-Path $nodeDir 'node_modules\@deepseek-ai\dsh\package.json'
        if (Test-Path $pkg) { $candidates += $pkg }
    }

    $added = 0
    $seen = @{}
    foreach ($pkg in ($candidates | Select-Object -Unique)) {
        $info = Get-Content $pkg -Raw -Encoding utf8 | ConvertFrom-Json
        $bin = Join-Path (Split-Path $pkg -Parent) 'lib\bin.js'
        if (-not (Test-Path $bin)) { continue }
        if ($seen.ContainsKey($bin)) { continue }
        $seen[$bin] = $true

        $exists = Get-Instances | Where-Object { $_.bin -eq $bin }
        if ($exists) { continue }

        $name = ($info.version -replace '[^\w\.\-]', '_')
        if (Get-Instances | Where-Object { $_.name -eq $name }) { $name = $name + '-' + $added }

        Save-Instance ([pscustomobject]@{
            name       = $name
            dshVersion = $info.version
            bin        = $bin
            port       = (Get-FreePort)
            cwd        = (Get-Location).Path
            notes      = 'imported'
        }) | Out-Null
        $added++
    }

    if ($added -eq 0) {
        if (-not $script:Headless) { [System.Windows.MessageBox]::Show('没有发现新的本机 dsh 安装。', '导入') | Out-Null }
        return 0
    }
    if (-not $script:Headless) {
        Refresh-InstanceList
        Append-Log ('已导入 ' + $added + ' 个本机实例。' + [Environment]::NewLine)
    }
    return $added
}

if ($Import) {
    $script:Headless = $true
    $script:Cfg = Read-Config
    $n = Import-Local
    Write-Output ('imported=' + $n)
    Write-Output ('instances=' + (Get-Instances).Count)
    exit 0
}

# ------------------------------------------------------------------ 主循环

$window = [System.Windows.Markup.XamlReader]::Parse((Get-Content (Join-Path $script:Root 'ui.xaml') -Raw -Encoding utf8))

$iconFile = Join-Path $script:Root 'launcher.ico'
if (Test-Path $iconFile) {
    # 读进内存再解码，避免一直占着文件导致升级安装替换不掉
    try {
        $iconBytes = [System.IO.File]::ReadAllBytes($iconFile)
        $iconStream = [System.IO.MemoryStream]::new($iconBytes)
        # OnLoad：立刻解码完，之后关掉流也不会影响渲染（默认是延迟解码，关流后会抛 disposed object）
        $brandImg = [System.Windows.Media.Imaging.BitmapFrame]::Create(
            $iconStream,
            [System.Windows.Media.Imaging.BitmapCreateOptions]::None,
            [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
        $window.Icon = $brandImg
        $imgBrand = $window.FindName('imgBrandIcon')
        if ($imgBrand) { $imgBrand.Source = $brandImg }
        $iconStream.Dispose()
    } catch { }
}

$script:LstInstances  = $window.FindName('lstInstances')
$script:LstVersions   = $window.FindName('lstVersions')
$script:LstNodes      = $window.FindName('lstNodes')
$script:CmbAvailable  = $window.FindName('cmbAvailable')
$script:TxtLog        = $window.FindName('txtLog')
$script:TxtLogPath    = $window.FindName('txtLogPath')
$script:TxtInstallState = $window.FindName('txtInstallState')
$script:LblLatest     = $window.FindName('lblLatest')
$script:BtnInstall    = $window.FindName('btnInstall')
$script:NavInstances  = $window.FindName('navInstances')
$script:NavVersions   = $window.FindName('navVersions')
$script:NavSettings   = $window.FindName('navSettings')
$script:PageInstances = $window.FindName('pageInstances')
$script:PageVersions  = $window.FindName('pageVersions')
$script:PageSettings  = $window.FindName('pageSettings')
$script:TxtQuickRegistry   = $window.FindName('txtQuickRegistry')
$script:TxtVersionRegistry = $window.FindName('txtVersionRegistry')
$script:TxtVersionCount    = $window.FindName('txtVersionCount')
$script:TxtNodeCount       = $window.FindName('txtNodeCount')
$script:TxtTagLatest       = $window.FindName('txtTagLatest')
$script:TxtTagNext         = $window.FindName('txtTagNext')
$script:TxtTagAlpha        = $window.FindName('txtTagAlpha')
$script:RowLog        = $window.FindName('rowLog')
$script:RowSplitter   = $window.FindName('rowSplitter')
$script:LogCard       = $window.FindName('logCard')
$script:LogSplitter   = $window.FindName('logSplitter')
$script:BtnToggleLog  = $window.FindName('btnToggleLog')
$script:LogCollapsed  = $false
$script:LastLogHeight = 175

$script:CurrentPage   = 'instances'
$script:RootGrid      = $window.FindName('rootGrid')
$script:XfRoot        = $window.FindName('xfRoot')
$script:XfInstances   = $window.FindName('xfInstances')
$script:XfVersions    = $window.FindName('xfVersions')
$script:XfSettings    = $window.FindName('xfSettings')

function Switch-Page ([string]$page) {
    $changed = ($script:CurrentPage -ne $page)
    $script:CurrentPage = $page
    $script:PageInstances.Visibility = if ($page -eq 'instances') { 'Visible' } else { 'Collapsed' }
    $script:PageVersions.Visibility  = if ($page -eq 'versions')  { 'Visible' } else { 'Collapsed' }
    $script:PageSettings.Visibility  = if ($page -eq 'settings')  { 'Visible' } else { 'Collapsed' }
    if ($script:NavInstances.IsChecked -ne ($page -eq 'instances')) { $script:NavInstances.IsChecked = ($page -eq 'instances') }
    if ($script:NavVersions.IsChecked  -ne ($page -eq 'versions'))  { $script:NavVersions.IsChecked  = ($page -eq 'versions') }
    if ($script:NavSettings.IsChecked  -ne ($page -eq 'settings'))  { $script:NavSettings.IsChecked  = ($page -eq 'settings') }
    if ($page -eq 'versions') { Refresh-VersionList }
    if ($page -eq 'settings') { Refresh-NodeList }
    if ($changed) {
        switch ($page) {
            'instances' { Invoke-FadeSlideAnimation $script:PageInstances $script:XfInstances 8 190 }
            'versions'  { Invoke-FadeSlideAnimation $script:PageVersions  $script:XfVersions  8 190 }
            'settings'  { Invoke-FadeSlideAnimation $script:PageSettings  $script:XfSettings  8 190 }
        }
    }
}

$window.Add_Loaded({
    Invoke-FadeSlideAnimation $script:RootGrid $script:XfRoot 10 240
})

$window.FindName('txtInstallRootPath').Text = $script:Root
$window.FindName('txtDataRootPath').Text = $script:DataRoot

Invoke-DataMigration

# 任务栏图标：WPF 只设 Window.Icon 时任务栏仍可能沿用宿主进程（pwsh）的图标，
# 这里在窗口句柄就绪后直接 WM_SETICON 把大小图标都换掉
$window.Add_SourceInitialized({
    try {
        $handle = [System.Windows.Interop.WindowInteropHelper]::new($window).Handle
        if ($handle -eq [IntPtr]::Zero) { return }

        # 窗口级 AUMID：任务栏据此分组，并取同名快捷方式的图标和名字
        [DshTaskbar]::SetWindowAppId($handle, 'ZhouJunquanaaa.DshLuncher') | Out-Null

        $big = [DshTaskbar]::LoadImage([IntPtr]::Zero, $iconFile, [DshTaskbar]::IMAGE_ICON, 32, 32, [DshTaskbar]::LR_LOADFROMFILE)
        $small = [DshTaskbar]::LoadImage([IntPtr]::Zero, $iconFile, [DshTaskbar]::IMAGE_ICON, 16, 16, [DshTaskbar]::LR_LOADFROMFILE)
        if ($big -ne [IntPtr]::Zero) { [DshTaskbar]::SendMessage($handle, [DshTaskbar]::WM_SETICON, [IntPtr]1, $big) | Out-Null }
        if ($small -ne [IntPtr]::Zero) { [DshTaskbar]::SendMessage($handle, [DshTaskbar]::WM_SETICON, [IntPtr]0, $small) | Out-Null }
    } catch { }
})

$script:Cfg = Read-Config
$script:Window = $window
$script:Theme = $(if ($script:Cfg.theme -in @('light', 'dark')) { $script:Cfg.theme } else { 'light' })
Set-Theme $script:Theme

$script:CmbNode = $window.FindName('cmbNode')
$script:TxtNodeHint = $window.FindName('txtNodeHint')
$script:MenuNodeVersion = $window.FindName('menuNodeVersion')
Refresh-NodeList

$script:CmbRegistry = $window.FindName('cmbRegistry')
$script:TxtRegistryHint = $window.FindName('txtRegistryHint')
$script:CmbRegistry.ItemsSource = @($script:Registries | ForEach-Object { $_.Name })
$script:CmbRegistry.Text = Get-RegistryLabel (Get-RegistryUrl)
Update-RegistryHint

$script:TxtAppVersion = $window.FindName('txtAppVersion')
$script:BtnAppUpdate = $window.FindName('btnAppUpdate')
$script:LatestRelease = $null
Update-AppVersionLabel

function Update-Tick {
    Read-NewLog
    Step-AppUpdateCheck
    Step-HotUpdate
    Step-BackgroundDeletes
    Step-PluginMigration

    foreach ($name in @($script:Running.Keys)) {
        $r = $script:Running[$name]
        if ($r.Process.HasExited) {
            Append-Log ([Environment]::NewLine + '[' + $name + '] 进程已退出，退出码 ' + $r.Process.ExitCode + [Environment]::NewLine)
            $script:Running.Remove($name)
            continue
        }
        if (-not $r.Ready -and (Test-PortOpen $r.Port)) {
            $r.Ready = $true
            $r.OpenPending = $true
            $r.ReadyAt = Get-Date
            Append-Log ([Environment]::NewLine + '[' + $name + '] 端口已监听，等待 token ...' + [Environment]::NewLine)
        }

        if ($r.Ready -and $r.OpenPending) {
            $text = ''
            try { if (Test-Path $r.Log) { $text = Get-Content $r.Log -Raw -ErrorAction SilentlyContinue } } catch { }
            $match = [regex]::Match([string]$text, 'http://127\.0\.0\.1:\d+/\?token=[A-Za-z0-9_\-]+')
            $timedOut = ((Get-Date) - $r.ReadyAt).TotalSeconds -gt 15
            if ($match.Success -or $timedOut) {
                $url = if ($match.Success) { $match.Value } else { 'http://127.0.0.1:' + $r.Port + '/' }
                $r.Url = $url
                $r.OpenPending = $false
                Append-Log ([Environment]::NewLine + '[' + $name + '] 服务就绪：' + $url + [Environment]::NewLine)
                try { Start-Process $url } catch { }
            }
        }
    }

    if ($script:Install) {
        if ($script:Install.Process.HasExited) {
            $code = $script:Install.Process.ExitCode
            $ver = $script:Install.Version
            $script:Install = $null
            $script:BtnInstall.IsEnabled = $true
            if ($code -eq 0) {
                $script:TxtInstallState.Text = '已安装 ' + $ver
                Append-Log ([Environment]::NewLine + '安装完成：' + $ver + [Environment]::NewLine)
            } else {
                $script:TxtInstallState.Text = '安装失败（退出码 ' + $code + '），详见日志'
                Append-Log ([Environment]::NewLine + '安装失败，退出码 ' + $code + [Environment]::NewLine)
            }
            Refresh-VersionList
        }
    }

    $hash = @()
    foreach ($inst in (Get-Instances)) {
        $r = $script:Running[$inst.name]
        $s = '已停止'
        if ($r) { $s = if ($r.Process.HasExited) { '已退出' } elseif ($r.Ready) { '运行中' } else { '启动中' } }
        $hash += $inst.name + ':' + $s
    }
    if (($hash -join '|') -ne $script:LastHash) { Refresh-InstanceList }
}

$timer = [System.Windows.Threading.DispatcherTimer]::new()
$timer.Interval = [TimeSpan]::FromMilliseconds(500)
$timer.Add_Tick({ try { Update-Tick } catch { } })
$timer.Start()

$window.FindName('btnStart').Add_Click({
    $inst = Get-SelectedInstance
    if (-not $inst) { [System.Windows.MessageBox]::Show('请先选中一个实例。', '提示') | Out-Null; return }
    try { Start-Instance $inst } catch { [System.Windows.MessageBox]::Show($_.Exception.Message, '启动失败') | Out-Null }
})

$window.FindName('btnStop').Add_Click({
    $inst = Get-SelectedInstance
    if (-not $inst) { return }
    Stop-Instance $inst.name
})

$window.FindName('btnOpen').Add_Click({
    $inst = Get-SelectedInstance
    if (-not $inst) { return }
    $r = $script:Running[$inst.name]
    if (-not $r -or -not $r.Ready) {
        [System.Windows.MessageBox]::Show('该实例尚未运行。', '提示') | Out-Null; return
    }
    $target = if ($r.Url) { $r.Url } else { 'http://127.0.0.1:' + $r.Port + '/' }
    Start-Process $target
})

$window.FindName('btnAdd').Add_Click({
    $result = Show-AddDialog
    if (-not $result) { return }
    $created = Save-Instance ([pscustomobject]@{
        name       = $result.Name
        dshVersion = $result.Version
        bin        = (Get-BinPath $result.Version)
        port       = $result.Port
        cwd        = $result.Cwd
        notes      = ''
        nodePath   = $result.NodePath
        homeMode   = $result.HomeMode
    })
    $homePath = Join-Path $created 'home'
    if ($result.HomeMode -eq 'hybrid') {
        Enable-HybridDesktopMode $homePath
    } elseif ($result.HomeMode -eq 'workspaces') {
        if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null; Seed-Home $homePath }
        Enable-WorkspaceSharing $homePath
    } elseif ($result.HomeMode -ne 'desktop') {
        if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null; Seed-Home $homePath }
    }
    Refresh-InstanceList
})

$window.FindName('btnRemove').Add_Click({
    $inst = Get-SelectedInstance
    if (-not $inst) { return }
    $answer = [System.Windows.MessageBox]::Show(
        '删除实例「' + $inst.name + '」？' + [Environment]::NewLine + [Environment]::NewLine +
        '会连同它的配置目录一起删除：' + [Environment]::NewLine + (Get-InstanceHome $inst),
        '确认', 'YesNo', 'Warning')
    if ($answer -ne 'Yes') { return }
    if ($script:Running[$inst.name]) { Stop-Instance $inst.name }
    $instDir = if ($inst.dir) { $inst.dir } else { Get-InstanceDir $inst.name }
    $staged = Move-ToTrash $instDir
    Refresh-InstanceList
    if ($staged) {
        Append-Log ('已移除实例 ' + $inst.name + '（后台清理目录中...）' + [Environment]::NewLine)
        Start-BackgroundDelete ('实例 ' + $inst.name) @($staged)
    }
})

$window.FindName('btnImport').Add_Click({ Import-Local })

$window.FindName('btnMigratePlugins').Add_Click({
    try {
        $sel = Get-SelectedInstance
        $pre = if ($sel) { $sel.name } else { '' }
        $choice = Show-MigratePluginsDialog $pre
        if ($choice) { Start-PluginMigration $choice }
    } catch {
        Show-Error 'btnMigratePlugins' $_
    }
})

$window.FindName('menuMigratePlugins').Add_Click({
    try {
        $sel = Get-SelectedInstance
        $pre = if ($sel) { $sel.name } else { '' }
        $choice = Show-MigratePluginsDialog $pre
        if ($choice) { Start-PluginMigration $choice }
    } catch {
        Show-Error 'menuMigratePlugins' $_
    }
})

$window.FindName('menuSyncDesktopModels').Add_Click({
    try {
        $inst = Get-SelectedInstance
        if (-not $inst) { return }
        if ((Get-HomeMode $inst) -eq 'desktop') {
            [System.Windows.MessageBox]::Show('该实例已直接使用完整桌面端配置（~/.dsh），无需手动同步。', '同步模型配置') | Out-Null
            return
        }
        $ans = [System.Windows.MessageBox]::Show(
            '从桌面端（~/.dsh）重新同步模型配置与凭证到实例「' + $inst.name + '」？' +
            [Environment]::NewLine + [Environment]::NewLine +
            '这会用桌面端最新的模型供应商配置覆盖该实例的模型设置，但会保留该实例已安装的插件和其他配置。',
            '同步模型配置', 'YesNo', 'Question')
        if ($ans -ne 'Yes') { return }

        $homePath = Get-InstanceHome $inst
        if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null }
        $ok = Sync-DesktopModelConfig $homePath -Force
        if ($ok) {
            Append-Log ('已从桌面端同步模型配置与凭证到实例 ' + $inst.name + [Environment]::NewLine)
            Prompt-RestartIfRunning $inst '模型配置'
        } else {
            [System.Windows.MessageBox]::Show('未找到桌面端配置目录 ~/.dsh。', '同步模型配置') | Out-Null
        }
    } catch {
        Show-Error 'menuSyncDesktopModels' $_
    }
})

$window.FindName('btnEditPort').Add_Click({
    try {
        $inst = Get-SelectedInstance
        if (-not $inst) {
            [System.Windows.MessageBox]::Show('请先选中一个实例。', '提示') | Out-Null
            return
        }
        Edit-InstancePort $inst
    } catch {
        Show-Error 'btnEditPort' $_
    }
})

$window.FindName('menuEditPort').Add_Click({
    try {
        $inst = Get-SelectedInstance
        if (-not $inst) { return }
        Edit-InstancePort $inst
    } catch {
        Show-Error 'menuEditPort' $_
    }
})

foreach ($pair in @(
    @{ Name = 'menuModeHybrid'; Mode = 'hybrid' },
    @{ Name = 'menuModeOwn'; Mode = 'own' },
    @{ Name = 'menuModeWorkspaces'; Mode = 'workspaces' },
    @{ Name = 'menuModeDesktop'; Mode = 'desktop' }
)) {
    $item = $window.FindName($pair.Name)
    $item.IsCheckable = $true
    $mode = $pair.Mode
    $item.Add_Click({
        try {
            $inst = Get-SelectedInstance
            if (-not $inst) { return }
            Set-InstanceHomeMode $inst $mode
        } catch {
            Show-Error 'menuMode' $_
        }
    }.GetNewClosure())
}

$window.FindName('menuOpenFolder').Add_Click({
    try {
        $inst = Get-SelectedInstance
        if (-not $inst) { return }
        $dir = if ($inst.dir) { $inst.dir } else { Get-InstanceDir $inst.name }
        if (Test-Path $dir) { Start-Process explorer.exe $dir }
    } catch {
        Show-Error 'menuOpenFolder' $_
    }
})

$window.FindName('ctxInstances').Add_Opened({
    try {
        $inst = Get-SelectedInstance
        $menu = $script:MenuNodeVersion
        $menu.Items.Clear()
        if (-not $inst) { $menu.IsEnabled = $false; return }
        $menu.IsEnabled = $true

        $curMode = Get-HomeMode $inst
        foreach ($pair in @(
            @{ Name = 'menuModeHybrid'; Mode = 'hybrid' },
            @{ Name = 'menuModeOwn'; Mode = 'own' },
            @{ Name = 'menuModeWorkspaces'; Mode = 'workspaces' },
            @{ Name = 'menuModeDesktop'; Mode = 'desktop' }
        )) {
            $miMode = $window.FindName($pair.Name)
            if ($miMode) { $miMode.IsChecked = ($curMode -eq $pair.Mode) }
        }

        $instNodePath = if ($inst.PSObject.Properties['nodePath'] -and $inst.nodePath) { (Resolve-RealFilePath ([string]$inst.nodePath)).ToLowerInvariant() } else { '' }
        $def = Get-DefaultNodeEntry
        $defText = if ($def) { '跟随全局默认 (' + $def.Version + ')' } else { '跟随全局默认' }

        $miDef = [System.Windows.Controls.MenuItem]::new()
        $miDef.Header = $defText
        $miDef.IsCheckable = $true
        $miDef.IsChecked = (-not $instNodePath)
        $miDef.Add_Click({
            try {
                $sel = Get-SelectedInstance
                if ($sel) { Set-InstanceNode $sel '' }
            } catch { Show-Error 'menuNodeDefault' $_ }
        })
        $menu.Items.Add($miDef) | Out-Null

        if ($script:NodeList.Count -gt 0) {
            $menu.Items.Add([System.Windows.Controls.Separator]::new()) | Out-Null
            foreach ($n in @($script:NodeList)) {
                $mi = [System.Windows.Controls.MenuItem]::new()
                $mi.Header = $n.Display
                $mi.ToolTip = $n.Path
                $mi.IsCheckable = $true
                $mi.IsChecked = ($instNodePath -and $n.Path.ToLowerInvariant() -eq $instNodePath)
                $targetPath = $n.Path
                $mi.Add_Click({
                    try {
                        $sel = Get-SelectedInstance
                        if ($sel) { Set-InstanceNode $sel $targetPath }
                    } catch { Show-Error 'menuNodePick' $_ }
                }.GetNewClosure())
                $menu.Items.Add($mi) | Out-Null
            }
        }

        $menu.Items.Add([System.Windows.Controls.Separator]::new()) | Out-Null

        $miBrowse = [System.Windows.Controls.MenuItem]::new()
        $miBrowse.Header = '浏览选择 node.exe…'
        $miBrowse.Add_Click({
            try {
                $sel = Get-SelectedInstance
                if (-not $sel) { return }
                $picked = Select-NodeExeDialog
                if (-not $picked) { return }
                Set-InstanceNode $sel $picked
                Refresh-NodeList
            } catch { Show-Error 'menuNodeBrowse' $_ }
        })
        $menu.Items.Add($miBrowse) | Out-Null

        $miScan = [System.Windows.Controls.MenuItem]::new()
        $miScan.Header = '重新扫描本机 Node'
        $miScan.Add_Click({
            try { Refresh-NodeList -LogResult } catch { Show-Error 'menuNodeScan' $_ }
        })
        $menu.Items.Add($miScan) | Out-Null
    } catch {
        Show-Error 'ctxInstances' $_
    }
})

$script:CmbNode.Add_SelectionChanged({
    if ($script:UpdatingNodeCombo) { return }
    try {
        $picked = $script:CmbNode.SelectedItem
        if ($picked -and $picked.Path) { Set-DefaultNode $picked.Path }
    } catch {
        Show-Error 'cmbNode' $_
    }
})

$script:NavInstances.Add_Checked({ Switch-Page 'instances' })
$script:NavVersions.Add_Checked({ Switch-Page 'versions' })
$script:NavSettings.Add_Checked({ Switch-Page 'settings' })
$window.FindName('btnGoVersions').Add_Click({ Switch-Page 'versions' })
$window.FindName('btnGoSettings').Add_Click({ Switch-Page 'settings' })
$window.FindName('btnGoRegistry').Add_Click({ Switch-Page 'settings' })

$script:LstInstances.Add_MouseDoubleClick({
    try {
        $inst = Get-SelectedInstance
        if (-not $inst) { return }
        $r = $script:Running[$inst.name]
        if ($r -and $r.Ready) {
            $target = if ($r.Url) { $r.Url } else { 'http://127.0.0.1:' + $r.Port + '/' }
            Start-Process $target
        } elseif (-not $r) {
            Start-Instance $inst
        }
    } catch {
        Show-Error 'lstInstancesDoubleClick' $_
    }
})

$window.FindName('btnCreateFromVersion').Add_Click({
    try {
        $row = $script:LstVersions.SelectedItem
        $ver = if ($row) { $row.Version } else { '' }
        $result = Show-AddDialog $ver
        if (-not $result) { return }
        $created = Save-Instance ([pscustomobject]@{
            name       = $result.Name
            dshVersion = $result.Version
            bin        = (Get-BinPath $result.Version)
            port       = $result.Port
            cwd        = $result.Cwd
            notes      = ''
            nodePath   = $result.NodePath
            homeMode   = $result.HomeMode
        })
        $homePath = Join-Path $created 'home'
        if ($result.HomeMode -eq 'hybrid') {
            Enable-HybridDesktopMode $homePath
        } elseif ($result.HomeMode -eq 'workspaces') {
            if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null; Seed-Home $homePath }
            Enable-WorkspaceSharing $homePath
        } elseif ($result.HomeMode -ne 'desktop') {
            if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null; Seed-Home $homePath }
        }
        Refresh-InstanceList
        Refresh-VersionList
        Switch-Page 'instances'
    } catch {
        Show-Error 'btnCreateFromVersion' $_
    }
})

$window.FindName('btnSetDefaultNode').Add_Click({
    try {
        $row = $script:LstNodes.SelectedItem
        if (-not $row) {
            [System.Windows.MessageBox]::Show('请先在 Node 列表中选中一个版本。', '提示') | Out-Null
            return
        }
        Set-DefaultNode $row.Path
    } catch {
        Show-Error 'btnSetDefaultNode' $_
    }
})

$script:LstNodes.Add_MouseDoubleClick({
    try {
        $row = $script:LstNodes.SelectedItem
        if ($row -and $row.Path) { Set-DefaultNode $row.Path }
    } catch {
        Show-Error 'lstNodesDoubleClick' $_
    }
})

$window.FindName('btnScanNodeSettings').Add_Click({
    try { Refresh-NodeList -LogResult } catch { Show-Error 'btnScanNodeSettings' $_ }
})

$window.FindName('btnTestAllRegistry').Add_Click({
    try {
        $script:TxtRegistryHint.Text = '正在对全部内置下载源测速...'
        $lines = @()
        foreach ($item in $script:Registries) {
            $base = $item.Url.TrimEnd('/')
            try {
                $w = [System.Diagnostics.Stopwatch]::StartNew()
                $null = Invoke-RestMethod ($base + '/@deepseek-ai%2Fdsh') -TimeoutSec 6
                $w.Stop()
                $lines += ($item.Name + '：' + [int]$w.ElapsedMilliseconds + ' ms')
            } catch {
                $lines += ($item.Name + '：失败')
            }
        }
        $summary = $lines -join '   |   '
        $script:TxtRegistryHint.Text = $summary
        Append-Log ('下载源测速：' + $summary + [Environment]::NewLine)
    } catch {
        Show-Error 'btnTestAllRegistry' $_
    }
})

$window.FindName('btnOpenDataRoot').Add_Click({
    try { if (Test-Path $script:DataRoot) { Start-Process explorer.exe $script:DataRoot } } catch { Show-Error 'btnOpenDataRoot' $_ }
})

$window.FindName('btnThemeSettings').Add_Click({
    try {
        $next = if ($script:Theme -eq 'light') { 'dark' } else { 'light' }
        Set-Theme $next
        $script:Cfg.theme = $next
        Save-Config
    } catch {
        Show-Error 'btnThemeSettings' $_
    }
})

$window.FindName('btnClearLog').Add_Click({
    $script:TxtLog.Clear()
})

$window.FindName('btnOpenLogFile').Add_Click({
    try {
        $p = $script:TxtLogPath.Text
        if ($p -and (Test-Path $p)) { Start-Process notepad.exe $p }
        elseif (Test-Path $script:LogsRoot) { Start-Process explorer.exe $script:LogsRoot }
    } catch {
        Show-Error 'btnOpenLogFile' $_
    }
})

$script:BtnToggleLog.Add_Click({
    if (-not $script:LogCollapsed) {
        if ($script:RowLog.ActualHeight -gt 40) { $script:LastLogHeight = $script:RowLog.ActualHeight }
        $script:RowLog.Height = [System.Windows.GridLength]::new(0)
        $script:RowSplitter.Height = [System.Windows.GridLength]::new(0)
        $script:LogCard.Visibility = 'Collapsed'
        $script:LogSplitter.Visibility = 'Collapsed'
        $script:BtnToggleLog.Content = '展开'
        $script:LogCollapsed = $true
    } else {
        $script:RowLog.Height = [System.Windows.GridLength]::new($script:LastLogHeight)
        $script:RowSplitter.Height = [System.Windows.GridLength]::new(10)
        $script:LogCard.Visibility = 'Visible'
        $script:LogSplitter.Visibility = 'Visible'
        Invoke-FadeSlideAnimation $script:LogCard $null 0 180
        $script:BtnToggleLog.Content = '收起'
        $script:LogCollapsed = $false
    }
})

$window.FindName('btnScanNode').Add_Click({
    try {
        Refresh-NodeList -LogResult
    } catch {
        Show-Error 'btnScanNode' $_
    }
})

$window.FindName('btnBrowseNode').Add_Click({
    try {
        $picked = Select-NodeExeDialog
        if (-not $picked) { return }
        Set-DefaultNode $picked
        Refresh-NodeList
    } catch {
        Show-Error 'btnBrowseNode' $_
    }
})

$window.FindName('cmbRegistry').Add_SelectionChanged({
    try {
        $picked = Resolve-RegistryInput $script:CmbRegistry.Text
        if ($picked) { Set-Registry $picked }
    } catch { }
})

$window.FindName('cmbRegistry').Add_LostFocus({
    try {
        $typed = Resolve-RegistryInput $script:CmbRegistry.Text
        if ($typed) { Set-Registry $typed } else { Update-RegistryHint }
    } catch { }
})

$window.FindName('btnTestRegistry').Add_Click({
    try {
        $url = Resolve-RegistryInput $script:CmbRegistry.Text
        if (-not $url) { $url = Get-RegistryUrl }
        $base = $url.TrimEnd('/')
        $script:TxtRegistryHint.Text = '测速中：' + $base
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-RestMethod ($base + '/@deepseek-ai%2Fdsh') -TimeoutSec 10
        $watch.Stop()
        $script:TxtRegistryHint.Text = (Get-RegistryLabel $url) + '：' + [int]$watch.ElapsedMilliseconds + ' ms'
    } catch {
        $script:TxtRegistryHint.Text = '测速失败：' + $_.Exception.Message
    }
})

$window.FindName('btnAppUpdate').Add_Click({
    try {
        if ($script:PendingRestartVersion) {
            Restart-Launcher $script:PendingRestartVersion
        } elseif ($script:LatestRelease -and (Compare-AppVersion $script:LatestRelease.tag_name (Get-AppVersion)) -gt 0) {
            Start-AppUpdate
        } else {
            Check-AppUpdate
        }
    } catch {
        Show-Error 'btnAppUpdate' $_
    }
})

$window.FindName('btnTheme').Add_Click({
    try {
        $next = if ($script:Theme -eq 'light') { 'dark' } else { 'light' }
        Set-Theme $next
        $script:Cfg.theme = $next
        Save-Config
    } catch {
        Show-Error 'btnTheme' $_
    }
})

$window.FindName('btnAddSource').Add_Click({
    Add-Type -AssemblyName System.Windows.Forms
    $picker = [System.Windows.Forms.FolderBrowserDialog]::new()
    $picker.Description = '选择 deepseek-harness 源码目录'
    $picker.ShowNewFolderButton = $false
    if ($picker.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $dir = $picker.SelectedPath

    $entry = Join-Path $dir 'apps\cli\src\bin.ts'
    if (-not (Test-Path $entry)) {
        [System.Windows.MessageBox]::Show('该目录不是 deepseek-harness 仓库（缺少 apps\cli\src\bin.ts）。', '无效目录') | Out-Null
        return
    }

    $pkgPath = Join-Path $dir 'apps\cli\package.json'
    $ver = if (Test-Path $pkgPath) { (Get-Content $pkgPath -Raw -Encoding utf8 | ConvertFrom-Json).version } else { 'source' }

    $instanceName = 'src-' + (Split-Path $dir -Leaf)
    $base = $instanceName
    $n = 1
    while (Get-Instances | Where-Object { $_.name -eq $instanceName }) { $n++; $instanceName = $base + '-' + $n }

    $created = Save-Instance ([pscustomobject]@{
        name       = $instanceName
        dshVersion = $ver
        source     = $dir
        port       = (Get-FreePort)
        cwd        = $dir
        notes      = 'source'
    })
    $homePath = Join-Path $created 'home'
    if (-not (Test-Path $homePath)) { New-Item -ItemType Directory -Path $homePath -Force | Out-Null; Seed-Home $homePath }
    Refresh-InstanceList
    Append-Log ('已添加源码实例 ' + $instanceName + ' -> ' + $dir + [Environment]::NewLine)
})

$window.FindName('btnCheckUpdate').Add_Click({
    $script:LblLatest.Text = 'dsh 最新：检查中...'
    try {
        $script:Registry = Get-RegistryInfo
        Refresh-VersionList
        Append-Log ('registry 最新版本：' + $script:Registry.Latest + '   next：' + $script:Registry.Next + '   alpha：' + $script:Registry.Alpha + [Environment]::NewLine)
    } catch {
        $script:LblLatest.Text = 'dsh 最新：检查失败'
        Append-Log ('检查更新失败：' + $_.Exception.Message + [Environment]::NewLine)
    }
})

$script:BtnInstall.Add_Click({
    try {
        $sel = $script:CmbAvailable.SelectedItem
        if (-not $sel) {
            [System.Windows.MessageBox]::Show('请选择要安装的版本。', '提示') | Out-Null; return
        }
        $ver = ($sel -split '\s+')[0]
        Install-Version $ver
    } catch {
        Show-Error 'btnInstall' $_
    }
})

$window.FindName('btnRemoveVersion').Add_Click({
    try {
        $row = $script:LstVersions.SelectedItem
        if (-not $row) {
            [System.Windows.MessageBox]::Show('请先在「已安装版本」里选中一个版本。', '提示') | Out-Null
            return
        }
        Invoke-RemoveVersion $row.Version
    } catch {
        Show-Error 'btnRemoveVersion' $_
    }
})

$window.Add_Closing({
    param($s, $e)
    if ($script:SkipClosePrompt) { return }
    $active = @($script:Running.Keys)
    if ($active.Count -eq 0) { return }
    $answer = [System.Windows.MessageBox]::Show('还有 ' + $active.Count + ' 个实例在运行，退出时一并停止？', '确认', 'YesNoCancel')
    if ($answer -eq 'Cancel') { $e.Cancel = $true; return }
    if ($answer -eq 'Yes') { foreach ($n in $active) { Stop-Instance $n } }
})

$window.Add_ContentRendered({
    try { Start-TrashCleanup } catch { }

    try {
        if ($script:NodeList.Count -gt 0) {
            $vers = ($script:NodeList | ForEach-Object { $_.Version }) -join '、'
            $def = Get-DefaultNodeEntry
            $curText = if ($def) { '，当前使用 ' + $def.Version } else { '' }
            Append-Log ('已检测到 ' + $script:NodeList.Count + ' 个本机 Node 版本（' + $vers + '）' + $curText + [Environment]::NewLine)
        } else {
            Append-Log ('未在本机检测到 Node.js，请点击右侧「扫描」或「浏览」选择 node.exe。' + [Environment]::NewLine)
        }
    } catch { }

    try {
        Check-AppUpdate -Silent
    } catch { }

    try {
        $script:Registry = Get-RegistryInfo
        Refresh-VersionList
        Append-Log ('已连接 registry，最新版本 ' + $script:Registry.Latest + [Environment]::NewLine)
    } catch {
        $script:LblLatest.Text = 'dsh 最新：离线'
        Append-Log ('无法连接 registry：' + $_.Exception.Message + [Environment]::NewLine)
    }
})

Refresh-InstanceList
Refresh-VersionList

if ($SmokeTest) {
    Write-Output 'SMOKE OK'
    Write-Output ('instances=' + (Get-Instances).Count)
    Write-Output ('versions=' + ((Get-InstalledVersions).Count))
    Write-Output ('nodes=' + ($script:NodeList.Count))
    foreach ($n in @($script:NodeList)) {
        Write-Output ('node=' + $n.Version + '|' + $n.Source + '|' + $n.IsDefault + '|' + $n.Path)
    }
    $def = Get-DefaultNodeEntry
    Write-Output ('default_node=' + $(if ($def) { $def.Version + '|' + $def.Path } else { 'none' }))
    exit 0
}

# 兜底：UI 线程上任何未捕获的异常都记录并提示，不再让进程直接退出
$window.Dispatcher.add_UnhandledException({
    param($sender, $eventArgs)
    Show-Error 'dispatcher' $eventArgs.Exception
    $eventArgs.Handled = $true
})

try {
    $window.ShowDialog() | Out-Null
} catch {
    Show-Error 'showdialog' $_
}
