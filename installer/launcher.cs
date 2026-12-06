using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

[assembly: AssemblyTitle("dsh-luncher")]
[assembly: AssemblyDescription("dsh-luncher")]
[assembly: AssemblyProduct("dsh-luncher")]
[assembly: AssemblyCompany("ZhouJunquanaaa")]

[StructLayout(LayoutKind.Sequential, Pack = 4)]
public struct PROPERTYKEY
{
    public Guid fmtid;
    public uint pid;
}

[StructLayout(LayoutKind.Explicit)]
public struct PROPVARIANT
{
    [FieldOffset(0)] public ushort vt;
    [FieldOffset(8)] public IntPtr pointerValue;
}

[ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPropertyStore
{
    void GetCount(out uint cProps);
    void GetAt(uint iProp, out PROPERTYKEY pkey);
    void GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
    void SetValue(ref PROPERTYKEY key, ref PROPVARIANT pv);
    void Commit();
}

public static class DshTaskbar
{
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);

    [DllImport("shell32.dll")]
    private static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid iid, out IPropertyStore store);

    [DllImport("user32.dll")]
    public static extern IntPtr SendMessage(IntPtr hWnd, int msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr LoadImage(IntPtr hinst, string name, uint type, int cx, int cy, uint load);

    public const int WM_SETICON = 0x0080;
    public const uint IMAGE_ICON = 1;
    public const uint LR_LOADFROMFILE = 0x0010;

    public static bool SetWindowAppId(IntPtr hwnd, string appId)
    {
        Guid iid = typeof(IPropertyStore).GUID;
        IPropertyStore store;
        if (SHGetPropertyStoreForWindow(hwnd, ref iid, out store) != 0 || store == null) return false;

        var key = new PROPERTYKEY();
        key.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        key.pid = 5;

        var pv = new PROPVARIANT();
        pv.vt = 31;
        pv.pointerValue = Marshal.StringToCoTaskMemUni(appId);
        try
        {
            store.SetValue(ref key, ref pv);
            store.Commit();
        }
        finally
        {
            Marshal.FreeCoTaskMem(pv.pointerValue);
            Marshal.ReleaseComObject(store);
        }
        return true;
    }
}

public static class DshFsHelper
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandleW(
        IntPtr hFile, StringBuilder lpszFilePath, uint cchFilePath, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static string GetRealPath(string path)
    {
        if (string.IsNullOrEmpty(path)) return string.Empty;
        try
        {
            string full = Path.GetFullPath(path);
            IntPtr h = CreateFileW(full, 0, 7, IntPtr.Zero, 3, 0x02000000 /* FILE_FLAG_BACKUP_SEMANTICS */, IntPtr.Zero);
            if (h == IntPtr.Zero || h == new IntPtr(-1)) return full;
            try
            {
                var sb = new StringBuilder(1024);
                uint len = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
                if (len > 0 && len < sb.Capacity)
                {
                    string res = sb.ToString();
                    if (res.StartsWith(@"\\?\UNC\")) res = @"\\" + res.Substring(8);
                    else if (res.StartsWith(@"\\?\")) res = res.Substring(4);
                    return res;
                }
            }
            finally
            {
                CloseHandle(h);
            }
            return full;
        }
        catch
        {
            return path;
        }
    }

    private static string NormalizeLongPath(string path)
    {
        if (string.IsNullOrEmpty(path)) return path;
        if (path.StartsWith(@"\\?\") || path.StartsWith(@"\\.\")) return path;
        string full = Path.GetFullPath(path);
        if (full.Length < 240) return full;
        if (full.StartsWith(@"\\")) return @"\\?\UNC\" + full.Substring(2);
        return @"\\?\" + full;
    }

    private static bool IsReparsePoint(string path)
    {
        try
        {
            FileAttributes attrs = File.GetAttributes(path);
            return (attrs & FileAttributes.ReparsePoint) != 0;
        }
        catch
        {
            return false;
        }
    }

    public static Task<long> GetDirsSizeAsync(string[] paths, CancellationToken token)
    {
        return Task.Run(() =>
        {
            long total = 0;
            if (paths == null) return total;
            var stack = new Stack<string>();
            foreach (string p in paths)
            {
                if (string.IsNullOrEmpty(p)) continue;
                try
                {
                    string np = NormalizeLongPath(p);
                    if (Directory.Exists(np) && !IsReparsePoint(np)) stack.Push(np);
                }
                catch { }
            }
            while (stack.Count > 0)
            {
                if (token.IsCancellationRequested) return total;
                string cur = stack.Pop();
                try
                {
                    foreach (FileSystemInfo fi in new DirectoryInfo(cur).EnumerateFileSystemInfos())
                    {
                        if (token.IsCancellationRequested) return total;
                        try
                        {
                            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                            if ((fi.Attributes & FileAttributes.Directory) != 0)
                            {
                                stack.Push(NormalizeLongPath(fi.FullName));
                            }
                            else
                            {
                                FileInfo file = fi as FileInfo;
                                if (file != null) total += file.Length;
                            }
                        }
                        catch { }
                    }
                }
                catch { }
            }
            return total;
        }, token);
    }

    private static void ClearReadOnly(string path, bool isDir)
    {
        try
        {
            FileAttributes attrs = File.GetAttributes(path);
            if ((attrs & (FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.System)) != 0)
            {
                File.SetAttributes(path, isDir ? FileAttributes.Directory : FileAttributes.Normal);
            }
        }
        catch { }
    }

    private static void DeleteTreeInternal(string path)
    {
        string np = NormalizeLongPath(path);
        if (!Directory.Exists(np))
        {
            if (File.Exists(np))
            {
                ClearReadOnly(np, false);
                File.Delete(np);
            }
            return;
        }
        // 遇到 junction / symlink 直接删除链接本身，绝不递归删目标目录
        if (IsReparsePoint(np))
        {
            Directory.Delete(np, false);
            return;
        }
        ClearReadOnly(np, true);
        foreach (FileSystemInfo entry in new DirectoryInfo(np).EnumerateFileSystemInfos())
        {
            string child = NormalizeLongPath(entry.FullName);
            bool isDir = (entry.Attributes & FileAttributes.Directory) != 0;
            bool isReparse = (entry.Attributes & FileAttributes.ReparsePoint) != 0;
            if (isDir)
            {
                if (isReparse)
                {
                    Directory.Delete(child, false);
                }
                else
                {
                    DeleteTreeInternal(child);
                }
            }
            else
            {
                ClearReadOnly(child, false);
                File.Delete(child);
            }
        }
        Directory.Delete(np, false);
    }

    public static Task<string[]> DeletePathsAsync(string[] paths)
    {
        return Task.Run(() =>
        {
            var failed = new List<string>();
            if (paths == null) return failed.ToArray();
            foreach (string raw in paths)
            {
                if (string.IsNullOrEmpty(raw)) continue;
                bool ok = false;
                for (int attempt = 0; attempt < 2 && !ok; attempt++)
                {
                    try
                    {
                        DeleteTreeInternal(raw);
                        ok = true;
                    }
                    catch
                    {
                        if (attempt == 0) Thread.Sleep(250);
                    }
                }
                if (!ok && (Directory.Exists(NormalizeLongPath(raw)) || File.Exists(NormalizeLongPath(raw))))
                {
                    failed.Add(raw);
                }
            }
            return failed.ToArray();
        });
    }
}

public static class DshProcessHelper
{
    private static string QuoteArg(string arg)
    {
        if (arg == null) return "\"\"";
        if (arg.Length == 0) return "\"\"";
        bool needQuotes = false;
        for (int i = 0; i < arg.Length; i++)
        {
            char c = arg[i];
            if (c == ' ' || c == '\t' || c == '"' || c == '\n' || c == '\r')
            {
                needQuotes = true;
                break;
            }
        }
        if (!needQuotes) return arg;

        var sb = new StringBuilder();
        sb.Append('"');
        int backslashes = 0;
        for (int i = 0; i < arg.Length; i++)
        {
            char c = arg[i];
            if (c == '\\')
            {
                backslashes++;
            }
            else if (c == '"')
            {
                sb.Append('\\', backslashes * 2 + 1);
                sb.Append('"');
                backslashes = 0;
            }
            else
            {
                if (backslashes > 0)
                {
                    sb.Append('\\', backslashes);
                    backslashes = 0;
                }
                sb.Append(c);
            }
        }
        if (backslashes > 0) sb.Append('\\', backslashes * 2);
        sb.Append('"');
        return sb.ToString();
    }

    private static void PumpStreamToFile(Stream source, string logPath)
    {
        Task.Run(() =>
        {
            try
            {
                string parent = Path.GetDirectoryName(logPath);
                if (!string.IsNullOrEmpty(parent) && !Directory.Exists(parent)) Directory.CreateDirectory(parent);
                using (var fs = new FileStream(logPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite))
                {
                    byte[] buffer = new byte[4096];
                    int read;
                    while ((read = source.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        fs.Write(buffer, 0, read);
                        fs.Flush();
                    }
                }
            }
            catch { }
        });
    }

    public static Process StartWithLog(
        string filePath,
        string[] args,
        string workingDirectory,
        string[] envKeys,
        string[] envValues,
        string outLogPath,
        string errLogPath)
    {
        var argSb = new StringBuilder();
        if (args != null)
        {
            for (int i = 0; i < args.Length; i++)
            {
                if (i > 0) argSb.Append(' ');
                argSb.Append(QuoteArg(args[i]));
            }
        }

        string exeToRun = filePath;
        string finalArgs = argSb.ToString();
        string ext = Path.GetExtension(filePath ?? string.Empty).ToLowerInvariant();
        if (ext == ".cmd" || ext == ".bat")
        {
            exeToRun = Environment.GetEnvironmentVariable("ComSpec");
            if (string.IsNullOrEmpty(exeToRun)) exeToRun = "cmd.exe";
            finalArgs = "/d /c \"\"" + filePath + "\" " + finalArgs + "\"";
        }

        var psi = new ProcessStartInfo
        {
            FileName = exeToRun,
            Arguments = finalArgs,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = !string.IsNullOrEmpty(outLogPath),
            RedirectStandardError = !string.IsNullOrEmpty(errLogPath),
        };
        if (!string.IsNullOrEmpty(workingDirectory) && Directory.Exists(workingDirectory))
        {
            psi.WorkingDirectory = workingDirectory;
        }
        if (envKeys != null && envValues != null)
        {
            int count = Math.Min(envKeys.Length, envValues.Length);
            for (int i = 0; i < count; i++)
            {
                if (!string.IsNullOrEmpty(envKeys[i]))
                {
                    psi.EnvironmentVariables[envKeys[i]] = envValues[i] ?? string.Empty;
                }
            }
        }

        // 预先建空日志文件，保证 Read-NewLog 立即有文件可读
        try
        {
            if (!string.IsNullOrEmpty(outLogPath))
            {
                using (new FileStream(outLogPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite)) { }
            }
            if (!string.IsNullOrEmpty(errLogPath))
            {
                using (new FileStream(errLogPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite)) { }
            }
        }
        catch { }

        Process proc = Process.Start(psi);
        if (proc != null)
        {
            if (psi.RedirectStandardOutput) PumpStreamToFile(proc.StandardOutput.BaseStream, outLogPath);
            if (psi.RedirectStandardError) PumpStreamToFile(proc.StandardError.BaseStream, errLogPath);
        }
        return proc;
    }
}

/// <summary>
/// 进程内宿主入口：直接以 dsh-luncher.exe 进程本身运行 dsh-luncher.ps1，
/// 任务管理器显示 dsh-luncher 进程及 APP 图标，不再衍生后台 PowerShell 进程。
/// </summary>
internal static class Program
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(IntPtr hWnd, string text, string caption, uint type);

    [STAThread]
    private static int Main(string[] args)
    {
        try
        {
            DshTaskbar.SetCurrentProcessExplicitAppUserModelID("ZhouJunquanaaa.DshLuncher");
        }
        catch { }

        try
        {
            // 启用 TLS 1.2（及系统支持时的 TLS 1.3）
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;
        }
        catch
        {
            try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }
        }

        string dir = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
        bool smokeTest = false;
        bool importFlag = false;
        int waitPid = 0;

        if (args != null)
        {
            for (int i = 0; i < args.Length; i++)
            {
                string a = args[i] ?? string.Empty;
                if (a.Equals("-SmokeTest", StringComparison.OrdinalIgnoreCase) || a.Equals("--smoke-test", StringComparison.OrdinalIgnoreCase))
                {
                    smokeTest = true;
                }
                else if (a.Equals("-Import", StringComparison.OrdinalIgnoreCase) || a.Equals("--import", StringComparison.OrdinalIgnoreCase))
                {
                    importFlag = true;
                }
                else if (a.Equals("--wait-pid", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
                {
                    int.TryParse(args[++i], out waitPid);
                }
            }
        }

        // 热更新重启时等待旧进程退出，避免两个窗口重叠闪烁
        if (waitPid > 0)
        {
            try
            {
                using (Process oldProc = Process.GetProcessById(waitPid))
                {
                    if (!oldProc.HasExited) oldProc.WaitForExit(8000);
                }
            }
            catch { }
        }

        // 清理上次热更新留下的旧版 exe 备份
        try
        {
            string oldExe = Path.Combine(dir, "dsh-luncher.exe.old");
            if (File.Exists(oldExe)) File.Delete(oldExe);
        }
        catch { }

        string scriptPath = Path.Combine(dir, "dsh-luncher.ps1");
        if (!File.Exists(scriptPath))
        {
            MessageBoxW(IntPtr.Zero, "找不到启动脚本：\n" + scriptPath, "dsh-luncher", 0x10);
            return 2;
        }

        try
        {
            string scriptText = File.ReadAllText(scriptPath, Encoding.UTF8);

            InitialSessionState iss = InitialSessionState.CreateDefault();
            using (Runspace runspace = RunspaceFactory.CreateRunspace(iss))
            {
                runspace.ApartmentState = ApartmentState.STA;
                runspace.ThreadOptions = PSThreadOptions.UseCurrentThread;
                runspace.Open();
                runspace.SessionStateProxy.SetVariable("DSH_LAUNCHER_ROOT", dir);

                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = runspace;
                    ps.AddScript(scriptText, false);
                    if (smokeTest) ps.AddParameter("SmokeTest", true);
                    if (importFlag) ps.AddParameter("Import", true);

                    var outputs = ps.Invoke();
                    if (smokeTest && outputs != null)
                    {
                        foreach (PSObject item in outputs)
                        {
                            if (item != null) Console.WriteLine(item.ToString());
                        }
                    }

                    if (ps.HadErrors && ps.Streams.Error.Count > 0)
                    {
                        var sb = new StringBuilder();
                        foreach (ErrorRecord err in ps.Streams.Error)
                        {
                            sb.AppendLine(err.ToString());
                            if (err.ScriptStackTrace != null) sb.AppendLine(err.ScriptStackTrace);
                        }
                        WriteCrashLog(dir, sb.ToString());
                        if (smokeTest)
                        {
                            Console.Error.WriteLine(sb.ToString());
                            return 1;
                        }
                    }
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            WriteCrashLog(dir, ex.ToString());
            if (smokeTest)
            {
                Console.Error.WriteLine(ex.ToString());
            }
            else
            {
                MessageBoxW(IntPtr.Zero, "dsh-luncher 启动失败：\n" + ex.Message + "\n\n详情已写入 logs\\crash.log", "dsh-luncher", 0x10);
            }
            return 1;
        }
    }

    private static void WriteCrashLog(string dir, string detail)
    {
        try
        {
            string dataRoot = dir;
            string dataFile = Path.Combine(dir, "data-dir.txt");
            if (File.Exists(dataFile))
            {
                string cfg = (File.ReadAllText(dataFile, Encoding.UTF8) ?? string.Empty).Trim();
                if (!string.IsNullOrEmpty(cfg)) dataRoot = cfg;
            }
            string logsDir = Path.Combine(dataRoot, "logs");
            if (!Directory.Exists(logsDir)) Directory.CreateDirectory(logsDir);
            string logFile = Path.Combine(logsDir, "crash.log");
            string entry = "=== " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [host] ===" + Environment.NewLine + detail + Environment.NewLine + Environment.NewLine;
            File.AppendAllText(logFile, entry, new UTF8Encoding(false));
        }
        catch { }
    }
}
