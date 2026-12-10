#Requires -Version 5.1
<#
  cs2tility.ps1
  System-tray utility for Counter-Strike 2 (and any other game you add).

  Per-app options (manager window list):
    - Vibrance + Level : while the app runs, NVIDIA Digital Vibrance is set to its own level (0-100%,
                         slider under the list). When everything has closed, the driver's stock level is
                         restored. With several apps running, the foreground one wins; otherwise the
                         highest level is used.
    - Disable Cores    : switches the set of cores chosen under "Cores Off" on or off for that app
                         (CPU Processor Affinity). Choose the cores with the Cores / Priority dialog
                         (double-click a row, or use the button).
    - Priority         : process priority, set in the same dialog.

  CS2 Region Selector (tray menu, or the "CS2 Regions..." button): world map of Valve's CS2 server regions
  with live ping; blocks the regions you choose with Windows Firewall rules
  (CS2RegionPicker_<region>_tcp_out / _udp_out).

  - Only touches displays that are driven by an NVIDIA GPU (the AMD iGPU is ignored).
  - Tray icon: double-click (or right-click > Open) to manage the list.
  - Config + log: %LOCALAPPDATA%\cs2tility\ (config.json, cs2tility_log.txt)
  - Icon: vibrance.ico is downloaded from the repository on first run; a custom cs2tility.ico / cs2tility.png next to the script is used instead.
  - Settings (tray menu > Settings..., or the Settings... button): Launch at Startup, update checks, log level
    (Disabled / Info / Debug) and Uninstall.
  - First run: saves a copy of this script to %LOCALAPPDATA%\cs2tility, adds a Desktop shortcut and asks whether
    to launch at startup.
  - Updates: Settings > "Check for Updates..." compares $script:AppVersion (below) with the copy on GitHub.
    When you publish a new copy, bump $script:AppVersion in it so existing installs see the update.
  - Settings from the older "NV Vibrance Monitor" (%LOCALAPPDATA%\NVVibrance) are migrated on first run.
#>

# ---------- Single instance ----------
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\cs2tility_SingleInstance')
if (-not $script:Mutex.WaitOne(0)) {
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show('cs2tility is already running (check the system tray).', 'cs2tility')
    exit
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# The older "NV Vibrance Monitor" must not run at the same time (both would set vibrance)
$script:OldMutex = $null
if ([System.Threading.Mutex]::TryOpenExisting('Local\NVVibranceMonitor_SingleInstance', [ref]$script:OldMutex)) {
    $script:OldMutex.Dispose()
    [void][System.Windows.Forms.MessageBox]::Show('The older "NV Vibrance Monitor" is still running. Exit it from its tray icon first, then start cs2tility again.', 'cs2tility')
    exit
}

# ---------- Native helpers (NvAPI + console hiding) ----------
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}

public static class Win32Fg
{
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    public static int GetPid()
    {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return (int)pid;
    }
}

public static class NvVibrance
{
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr QueryInterface(uint id);

    [StructLayout(LayoutKind.Sequential)]
    public struct DvcInfoEx
    {
        public uint version;
        public int currentLevel;
        public int minLevel;
        public int maxLevel;
        public int defaultLevel;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DvcInfo
    {
        public uint version;
        public int currentLevel;
        public int minLevel;
        public int maxLevel;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int InitializeD();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetErrorMessageD(int nr, StringBuilder desc);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumPhysicalGpusD([In, Out] IntPtr[] gpus, ref uint count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpuFullNameD(IntPtr gpu, StringBuilder name);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumDisplayD(uint index, ref IntPtr handle);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpusFromDisplayD(IntPtr display, [In, Out] IntPtr[] gpus, ref uint count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetOutputIdD(IntPtr handle, ref uint outputId);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcD(IntPtr handle, uint outputId, ref DvcInfo info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcD(IntPtr handle, uint outputId, int level);

    static InitializeD _init;
    static GetErrorMessageD _errMsg;
    static EnumPhysicalGpusD _enumGpus;
    static GpuFullNameD _gpuName;
    static EnumDisplayD _enumDisp;
    static GpusFromDisplayD _gpusFromDisp;
    static GetOutputIdD _outId;
    static GetDvcExD _getEx;
    static SetDvcExD _setEx;
    static GetDvcD _getLegacy;
    static SetDvcD _setLegacy;
    static bool _ready;

    static T Load<T>(uint id) where T : class
    {
        IntPtr p = QueryInterface(id);
        if (p == IntPtr.Zero) return null;
        return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
    }

    static string ErrStr(int code)
    {
        if (_errMsg != null)
        {
            StringBuilder sb = new StringBuilder(64);
            if (_errMsg(code, sb) == 0 && sb.Length > 0)
                return code + " - " + sb.ToString();
        }
        return code.ToString();
    }

    static string EnsureInit()
    {
        if (_ready) return null;
        try
        {
            _init         = Load<InitializeD>(0x0150E828);
            _errMsg       = Load<GetErrorMessageD>(0x6C2D048C);
            _enumGpus     = Load<EnumPhysicalGpusD>(0xE5AC921F);
            _gpuName      = Load<GpuFullNameD>(0xCEEE8E9F);
            _enumDisp     = Load<EnumDisplayD>(0x9ABDD40D);
            _gpusFromDisp = Load<GpusFromDisplayD>(0x34EF9506);
            _outId        = Load<GetOutputIdD>(0xD995937E);
            _getEx        = Load<GetDvcExD>(0x0E45002D);
            _setEx        = Load<SetDvcExD>(0x4A82C2B1);
            _getLegacy    = Load<GetDvcD>(0x4085DE45);
            _setLegacy    = Load<SetDvcD>(0x172409B4);

            if (_init == null || _enumGpus == null || _gpuName == null || _enumDisp == null ||
                _gpusFromDisp == null || _outId == null || (_getEx == null && _getLegacy == null))
                return "NvAPI functions not found";

            int r = _init();
            if (r != 0) return "NvAPI_Initialize failed (" + ErrStr(r) + ")";
            _ready = true;
            return null;
        }
        catch (Exception ex) { return "NvAPI unavailable: " + ex.Message; }
    }

    // Map a 0-100 percentage onto the driver's own min..max range (legacy API is 0-63, Ex API is 0-100)
    static int Scale(int percent, int min, int max)
    {
        int p = Math.Max(0, Math.Min(100, percent));
        return min + (int)Math.Round((max - min) * (p / 100.0));
    }

    static string GpuName(IntPtr gpu)
    {
        StringBuilder sb = new StringBuilder(64);
        if (_gpuName(gpu, sb) == 0) return sb.ToString();
        return "NVIDIA GPU";
    }

    // percent = target level (0-100). stock = restore the driver's default level instead.
    // Only displays attached to an NVIDIA GPU are touched; anything on another GPU (e.g. AMD iGPU) is skipped.
    public static string Apply(int percent, bool stock)
    {
        string err = EnsureInit();
        if (err != null) return err;

        // 1) Make sure an NVIDIA GPU is actually present and list it
        IntPtr[] gpus = new IntPtr[64];
        uint gpuCount = 0;
        int r = _enumGpus(gpus, ref gpuCount);
        if (r != 0 || gpuCount == 0) return "No NVIDIA GPU found (" + ErrStr(r) + ")";

        StringBuilder sb = new StringBuilder();
        sb.Append("GPU: ");
        for (uint g = 0; g < gpuCount; g++) { if (g > 0) sb.Append(", "); sb.Append(GpuName(gpus[g])); }
        sb.Append(" | ");

        // 2) Walk NVIDIA display handles, keeping only those driven by an NVIDIA GPU
        int applied = 0;
        for (uint i = 0; i < 16; i++)
        {
            IntPtr h = IntPtr.Zero;
            r = _enumDisp(i, ref h);
            if (r != 0) break; // end of enumeration (or error)

            IntPtr[] owners = new IntPtr[64];
            uint ownerCount = 0;
            r = _gpusFromDisp(h, owners, ref ownerCount);
            if (r != 0 || ownerCount == 0) { sb.Append("display " + i + ": not on NVIDIA GPU, skipped; "); continue; }

            uint outId = 0;
            r = _outId(h, ref outId);
            if (r != 0) { sb.Append("display " + i + ": outputId failed (" + ErrStr(r) + "); "); continue; }

            // Try Extended DVC API first
            if (_getEx != null && _setEx != null)
            {
                DvcInfoEx info = new DvcInfoEx();
                info.version = (uint)(Marshal.SizeOf(typeof(DvcInfoEx)) | (1 << 16));
                r = _getEx(h, outId, ref info);
                if (r == 0)
                {
                    int level = stock ? info.defaultLevel : Scale(percent, info.minLevel, info.maxLevel);
                    info.currentLevel = level;
                    r = _setEx(h, outId, ref info);
                    if (r == 0)
                    {
                        sb.Append("display " + i + " (" + GpuName(owners[0]) + ") -> " + level + "; ");
                        applied++;
                        continue;
                    }
                }
            }

            // Fallback to Legacy DVC API
            if (_getLegacy != null && _setLegacy != null)
            {
                DvcInfo info = new DvcInfo();
                info.version = (uint)(Marshal.SizeOf(typeof(DvcInfo)) | (1 << 16));
                int rLeg = _getLegacy(h, outId, ref info);
                if (rLeg == 0)
                {
                    int defaultLvl = (info.minLevel + info.maxLevel) / 2;
                    int level = stock ? defaultLvl : Scale(percent, info.minLevel, info.maxLevel);
                    rLeg = _setLegacy(h, outId, level);
                    if (rLeg == 0)
                    {
                        sb.Append("display " + i + " (" + GpuName(owners[0]) + ") -> " + level + " [legacy]; ");
                        applied++;
                        continue;
                    }
                    sb.Append("display " + i + ": set failed (" + ErrStr(rLeg) + "); ");
                    continue;
                }
                sb.Append("display " + i + ": get failed (" + ErrStr(rLeg) + "); ");
            }
            else
            {
                sb.Append("display " + i + ": get failed (" + ErrStr(r) + "); ");
            }
        }
        if (applied == 0) sb.Append("no NVIDIA-driven display was updated");
        return sb.ToString().Trim();
    }
}

public static class RegionPinger
{
    public static System.Collections.Concurrent.ConcurrentDictionary<string, int> Results =
        new System.Collections.Concurrent.ConcurrentDictionary<string, int>();
    static int _pending;
    static int _generation;
    public static int Pending { get { return _pending; } }

    public static void Cancel()
    {
        System.Threading.Interlocked.Increment(ref _generation);
        _pending = 0;
    }

    // One background thread per region; the best reply (ms) of a few relays is stored, -1 = no reply
    public static void Start(string[] ids, string[][] ips)
    {
        int gen = System.Threading.Interlocked.Increment(ref _generation);
        var results = new System.Collections.Concurrent.ConcurrentDictionary<string, int>();
        Results = results;
        _pending = ids.Length;
        for (int i = 0; i < ids.Length; i++)
        {
            string id = ids[i];
            string[] list = ips[i];
            var t = new System.Threading.Thread(new System.Threading.ThreadStart(delegate()
            {
                int best = -1;
                try
                {
                    using (var ping = new System.Net.NetworkInformation.Ping())
                    {
                        int n = Math.Min(list.Length, 3);
                        for (int k = 0; k < n && gen == _generation; k++)
                        {
                            string ip = list[(int)((long)k * list.Length / n)];
                            for (int a = 0; a < 2 && gen == _generation; a++)
                            {
                                try
                                {
                                    var r = ping.Send(ip, 1000);
                                    if (r.Status == System.Net.NetworkInformation.IPStatus.Success)
                                    {
                                        int ms = (int)r.RoundtripTime;
                                        if (best < 0 || ms < best) best = ms;
                                    }
                                }
                                catch { }
                            }
                        }
                    }
                }
                catch { }
                results[id] = best;
                if (gen == _generation) System.Threading.Interlocked.Decrement(ref _pending);
            }));
            t.IsBackground = true;
            t.Start();
        }
    }
}
'@

# Hide the console window this script runs in (so only the tray icon shows)
[Win32Console]::Hide()

# ---------- Paths / config ----------
$script:AppVersion = '4.1.2'   # bump this when you publish a new copy to GitHub
$script:RepoUrl    = 'https://raw.githubusercontent.com/ranalli/cs2tility/main/cs2tility.ps1'
$script:IconUrl    = 'https://raw.githubusercontent.com/ranalli/cs2tility/refs/heads/main/vibrance.ico'
$script:AppDir     = Join-Path $env:LOCALAPPDATA 'cs2tility'
$script:OldAppDir  = Join-Path $env:LOCALAPPDATA 'NVVibrance'   # previous "NV Vibrance Monitor" install
$script:LocalPs1   = Join-Path $script:AppDir 'cs2tility.ps1'
$script:ConfigPath = Join-Path $script:AppDir 'config.json'
$script:LogPath    = Join-Path $script:AppDir 'cs2tility_log.txt'
$script:StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'cs2tility.lnk'
$script:DesktopLnk = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'cs2tility.lnk'
$script:StartMenuLnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'cs2tility.lnk'
$script:ShortcutIco = Join-Path $script:AppDir 'cs2tility_shortcut.ico'
$script:PollMs     = 2000

$baseDir = if ($PSCommandPath) { Split-Path $PSCommandPath } else { $script:AppDir }
$script:LocalIconPng   = Join-Path $baseDir 'cs2tility.png'
$script:LocalIconIco   = Join-Path $baseDir 'cs2tility.ico'
$script:AppDataIconPng = Join-Path $script:AppDir 'cs2tility.png'
$script:AppDataIconIco = Join-Path $script:AppDir 'vibrance.ico'   # downloaded from the repository

# Built-in 32x32 PNG tray icon fallback (Base64 encoded)
$script:EmbeddedIconBase64 = 'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAIoklEQVR4nE2XTa9cx3GGn6ruc87M5f2geCOKpOQoEojIQgxZkYF8AIZlZBMggVf5Cdn4N2Sfdf6CAQMGgmQbBEZWSQzEYSww8CZC/CGJEiNR4qXIe+/MnNPdVZVFjy51MAfTM5ieqlP11vu+LT/727sxjiNfXaqKIPSXMPqAyUysjF01Rr3GGANSClCxcQDVq/3uDhFEBI7SdAXhBAWhQhjuDQ3F3cnDMJBzBkBEEJGrtYqiZHQ4ZOvO6uQGm03i7NK4eXqA+A7xc1QC2O/7WgKKMEQGAqf/xt2JGIgQrDWyO7izD/r8BsHc0BxsZ+DgFj//7zN+8o/32czCN14/5q9+8A5/eGsNdbuPL+BCABEgEaQohBtgvaohBBMWQpiS3b2Xbf/UOWdk/wdJlbDCweoGv/1sy49+fI9HF8J4OPJv733Bpv073/rrt5hii6RMeCBuEACBOLgZqj0ZI4CEh0Akwg1tzWnNMQtacyKE2hxQWgvKLERM/PY3j3n6JFhPByzzyPUXRh482LLdLCSFVgphDbeGW8VbxbzRIoiUKN4IAhdjN59jMWOxfL0FvWfbzYyqknQgYsCmm1zsJrY+EgPUCgfrFReXl7z7/T9gPLzNpV2wPjyitdoxFIEERATDkPjoow85OT4Eq6gEeXVAmQsejWxmJE0dwR1HTMOKWmZkOOTvf/o+P7v/kLxeYetEKYBVjq+tuH3rDj/5519z9vkZb7zxe2w2u15uVdx6Ww80cXlxxnfeOeX0+gnz5RlTFrKumZeK/MvfvB7DlCGEJAlVcJyDw0P+9eef8Hf/8Bk+JRrOtFojscKXhfVY8FJpDcxhMVBgNUCrMCRIwKHA794R3vrWTU5fGPnyi8ecHI+88+27zLst2avgqaAxQh3QvIODhc+3N/jpf+1gFKZVYooRr4bElpy9A2gQxiHhnjm99iLTIDx7/JA//c4d/uyP3iDbluPhS1aToDnhzbCXj9AkMBdYGuoWmIFVR0MIF1pTHj+tfPb4EtEgTAgPFFACcCKC5oGMionw3e9/jzwkrp8If/nnb/Pq7YHXbmdOj5TDSRilkcUYkzMItFqppZCtOqLgERQqeNDSmtpWkDIa8Jxmnl+x541NdcbpGvd+8Z+cPfqAl46EefuEpjNRdmhrBAIheEBzR6QzppmTo4GljIgwt4U8DmzmNU8uYLbOaPK16BGBAEmFaoHmRLjz6ccPGEN59aXrXJ8UKQvUGZWJ1gJzx6O/Q2DhWDGytUA0Y2IoRpI1937xmH+695CtGKpCuBMIipBT6uWQxPHxxJMvzyGcm+uJ+VnhrbsvsxbFtg1xYdcKER3YSCKCHtydMOkJgOJqiBSSJc6fBZu5ISdKVLkqf0QQsheaZvzF994lzj/l/fu/5vxsw5+8dYtvvnJKu7xgkswyz6Q04GZ4xF4RpO/3wBvktlTCAksOuWJz5ezphjkgREgacKUVQqtGGgIz55f33+OHP/gm7959m+0z4/RkzaBbthePSesBJGHVaNawCILo1YjA3Wm1kWvdP9FexXalsj445uTIeFyfkqRzxJVCDpmggQpWCmt7RKqF4+NjyvYJlo0pN3a7gqYBrxAe+wQMD7oSemDNydVWEIXUDC8H5INDXry14L95wMEwYTah0UhRCQ0WhxBl0OBklRlmQWtlmZ+gmveAEywyYn2s3bwHFsU9sIAIpXoiNwOJBjhGxubGUmaWYhgJkgOOi2IkijvXr61oz55xPStWglacINGohCjmstd/76CzfYWli53tdcLMybU5qAFBkwYhDHlgGoXIilMJHEPxNCIYNs/88Zuv8O1Xj6hlJtpX9CSI0Mu9x1AnOr8CcLMgQgiB1oLcLNAQRLxvbI55EAIeIGr7sVOMruO1LLx8esStk0N282U3GXucoLKfdelV3RNOeE/IPPpEiWINcmuOiBPihCilFD786BFmEKqEg4ozqLCUQk4jSTP33vsfXsqvcfMwIyGoKq3WznLB3gd2womQnsBXUyAQ4dTqaDOnWlBbUM2Zl0ptjiOoZiCTJVG3WyYKGpXp8IBPL+E/3v8/dgXMM9udUZtQKtQSWHFaCWoJWu2mp9Wg1v5d3a+1VqPURqlGrc4wrJhWIwQ0FyStiSZMwOgNtR3buWBHK95/vPDJZ1/STCglME89eAta7YG99c/WOhiv7gZuQa5uRDiCExp4aTSHQEiaqKVx8+SI33/lOh9//JCHT2fquOKiOYXMrx5e8js3XsBdiGp4bSAB3lsQ0hHv8dysGt3yl+rohkwB3I3WnMsSfL5ZKFkhN9ay483ba948Fb77xil3DpTRC2MCcuKXzxofzIkiid1uR7OgeGYhUUKZLdiZsDjMLswuLCbsXCihaLPAvI9HNWGzVJbSSCqELZxMws3jNXb5jNEKr985QUtFSiERLKH86sNPKbVPS3OnWdAMmhnVoHlQzLjCmzm19bXavvezwRzKYoK7kSLw3cKN1UC2ShRDinHz8Ii3736D04M1akZKibMnG0qtWEBpTqmNZY+r1pxmHYS19ZFs1kfdLcjRgkoQmigMfHG+5XJX0aQcJ+G1F4/w7Y6IAHNWK+PlkyOqZO7/7wdYCtIqsSsViYpKooURBBJ95n1vYIK9CgYgQTMnh0GJgGlia8qDR19gEUwYr9++weEoUCsWQo5EbGd0PXD+5EtEleZ0ydVOUAS4dJct7PlA6JK/B2GgnSEdspuT8kgJ5ZOzc87OK3lKDGHcuDahXrAIKgMSQXgjheHmVN87otxPO450semRScHVqesryx8oTuDhuAe51YZHpqnybNcwVSSEKSvSFgoLHgMpEu6G7kVEc8JSJhBE+2kqmfd5FyMENOy5l/Su6iLsTYngIeRhmNjMOzbFuNguyJCppfHCjRNGgWWZiZT6mc+D5A3LFZOOm871QatGM8NdMfzKObHnfnBCBFJARPeHEfw/IbuRQ/ft1WYAAAAASUVORK5CYII='

if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }

# Log levels: Disabled = nothing is written, Info = what the app did, Debug = Info plus detailed diagnostics
$script:LogLevels = @('Disabled', 'Info', 'Debug')
$script:LogRank = @{ Disabled = 0; Info = 1; Debug = 2 }
$script:LogLevelRank = 1
$script:LogOnce = @{}

function Set-LogLevel([string]$Level) {
    if ($script:LogRank.ContainsKey($Level)) { $script:LogLevelRank = [int]$script:LogRank[$Level] }
}

function Write-Log([string]$Message, [string]$Level = 'Info') {
    try {
        $want = [int]$script:LogRank[$Level]
        if ($script:LogLevelRank -lt 1 -or $want -gt $script:LogLevelRank) { return }
        if ((Test-Path $script:LogPath) -and (Get-Item $script:LogPath).Length -gt 1MB) { Remove-Item $script:LogPath -Force }
        $tag = if ($want -ge 2) { 'DEBUG' } else { 'INFO ' }
        Add-Content -Path $script:LogPath -Value ("{0}  [{1}]  {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $tag, $Message)
    } catch { }
}

# Debug message that is written only once per key (keeps repeating poll-loop failures out of the log)
function Write-LogOnce([string]$Key, [string]$Message) {
    if ($script:LogOnce.ContainsKey($Key)) { return }
    $script:LogOnce[$Key] = $true
    Write-Log $Message 'Debug'
}

$script:PriorityValues = @('Default', 'Idle', 'BelowNormal', 'Normal', 'AboveNormal', 'High')

function Load-Config {
    $cfg = [pscustomobject]@{ TargetLevel = 100; LastPickDir = ''; AutoCheckUpdates = $false; AutoUpdate = $false; AmdEnabled = $true; LogLevel = 'Info'; FirstRunDone = $false; Apps = @() }
    $cfg | Add-Member -NotePropertyName Tweaks -NotePropertyValue ([pscustomobject]@{ PowerPlan = $false; PointerAccel = $false; LowerBackground = $false; BackgroundApps = 'chrome, msedge, firefox, discord, spotify, onedrive'; SavedPowerScheme = '' })
    $cfg | Add-Member -NotePropertyName Cs2 -NotePropertyValue ([pscustomobject]@{ LaunchOptions = [string[]]@(); UseFpsMax = $false; FpsMax = 0; Vulkan = $false; ExtraLaunch = ''; AutoexecCmds = [string[]]@(); CustomAutoexec = '' })
    $cfg | Add-Member -NotePropertyName Crosshair -NotePropertyValue ([pscustomobject]@{ Enabled = $false; Style = 4; Size = 2.0; Thickness = 0.5; Gap = -1.0; Outline = $false; OutlineThickness = 1.0; Dot = $false; TStyle = $false; Color = 1; R = 50; G = 250; B = 50; Alpha = 255 })
    $cfg | Add-Member -NotePropertyName Viewmodel -NotePropertyValue ([pscustomobject]@{ Enabled = $false; Fov = 68.0; X = 2.5; Y = 0.0; Z = -1.5 })
    $cfg | Add-Member -NotePropertyName Network -NotePropertyValue ([pscustomobject]@{ Target = '1.1.1.1' })
    if (Test-Path $script:ConfigPath) {
        try {
            $raw = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
            if ($null -ne $raw.TargetLevel) { $cfg.TargetLevel = [int]$raw.TargetLevel }
            if ($raw.LastPickDir) { $cfg.LastPickDir = [string]$raw.LastPickDir }
            if ($null -ne $raw.AutoCheckUpdates) { $cfg.AutoCheckUpdates = [bool]$raw.AutoCheckUpdates }
            if ($null -ne $raw.AmdEnabled) { $cfg.AmdEnabled = [bool]$raw.AmdEnabled }
            if ($null -ne $raw.AutoUpdate) { $cfg.AutoUpdate = [bool]$raw.AutoUpdate }
            if ($null -ne $raw.FirstRunDone) { $cfg.FirstRunDone = [bool]$raw.FirstRunDone }
            if ($raw.LogLevel) {
                $lv = $script:LogLevels | Where-Object { $_ -ieq [string]$raw.LogLevel } | Select-Object -First 1
                if ($lv) { $cfg.LogLevel = [string]$lv }
            }
            Set-LogLevel $cfg.LogLevel
            foreach ($secName in @('Tweaks', 'Cs2', 'Crosshair', 'Viewmodel', 'Network')) {
                $rawSec = $raw.$secName
                if (-not $rawSec) { continue }
                foreach ($prop in @($cfg.$secName.PSObject.Properties)) {
                    $rv = $rawSec.($prop.Name)
                    if ($null -eq $rv) { continue }
                    $cur = $prop.Value
                    if ($cur -is [bool]) { $cfg.$secName.($prop.Name) = [bool]$rv }
                    elseif ($cur -is [int]) { $cfg.$secName.($prop.Name) = [int][Math]::Round([double]$rv) }
                    elseif ($cur -is [double]) { $cfg.$secName.($prop.Name) = [double]$rv }
                    elseif ($cur -is [string[]]) { $cfg.$secName.($prop.Name) = [string[]]@($rv | ForEach-Object { [string]$_ }) }
                    else { $cfg.$secName.($prop.Name) = [string]$rv }
                }
            }
            $loadedApps = @()
            foreach ($item in @($raw.Apps)) {
                if ($item -and $item.Name) {
                    # Cores to disable: the DisabledCores list, or migrate the older DisableCore0 flag
                    $cores = @()
                    if ($null -ne $item.DisabledCores) {
                        foreach ($c in @($item.DisabledCores)) { if ($null -ne $c) { $cores += [int]$c } }
                    } elseif ($null -ne $item.DisableCore0 -and [bool]$item.DisableCore0) {
                        $cores = @(0)
                    }
                    $cores = [int[]]@($cores | Where-Object { $_ -ge 0 } | Sort-Object -Unique)
                    # Toggle for the core selection. Older configs have none: on when they listed cores
                    $coresOn = if ($null -ne $item.CoresEnabled) { [bool]$item.CoresEnabled } else { ($cores.Count -gt 0) }
                    # Priority: one of the known values, otherwise 'Default' (= leave the process alone)
                    $prio = $script:PriorityValues | Where-Object { $_ -ieq [string]$item.Priority } | Select-Object -First 1
                    if (-not $prio) { $prio = 'Default' }
                    # Older configs have no per-app vibrance settings: default to ON at the old global level
                    $vibOn  = if ($null -ne $item.Vibrance) { [bool]$item.Vibrance } else { $true }
                    $vibLvl = if ($null -ne $item.VibranceLevel) { [int]$item.VibranceLevel } else { [int]$cfg.TargetLevel }
                    $vibLvl = [Math]::Max(0, [Math]::Min(100, $vibLvl))
                    $loadedApps += [pscustomobject]@{
                        Name          = [string]$item.Name
                        Path          = [string]$item.Path
                        DisabledCores = $cores
                        CoresEnabled  = $coresOn
                        Priority      = [string]$prio
                        Vibrance      = $vibOn
                        VibranceLevel = $vibLvl
                    }
                }
            }
            $cfg.Apps = $loadedApps
            Write-Log "Config loaded: $(@($loadedApps).Count) app(s), log level $($cfg.LogLevel), update check $($cfg.AutoCheckUpdates), auto-update $($cfg.AutoUpdate)." 'Debug'
        } catch { Write-Log "Config load failed: $($_.Exception.Message)" }
    }
    return $cfg
}

function Save-Config {
    try {
        $script:Config | ConvertTo-Json -Depth 5 | Set-Content -Path $script:ConfigPath -Encoding UTF8
        Write-Log "Config saved ($(@($script:Config.Apps).Count) app(s))." 'Debug'
    }
    catch { Write-Log "Config save failed: $($_.Exception.Message)" }
}

# One-time migration from the older "NV Vibrance Monitor" install
$oldConfig = Join-Path $script:OldAppDir 'config.json'
if ((-not (Test-Path $script:ConfigPath)) -and (Test-Path $oldConfig)) {
    try {
        Copy-Item -Path $oldConfig -Destination $script:ConfigPath -Force
        Write-Log "Migrated settings from $oldConfig"
    } catch { Write-Log "Settings migration failed: $($_.Exception.Message)" }
}

$script:Config = Load-Config

# ---------- AMD (Radeon) support: Saturation through the AMD Display Library (ADL) ----------
# Compiled separately and inside try/catch: if anything about it fails, NVIDIA support is unaffected.
$script:AmdSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

public class AmdDisplayInfo
{
    public int Adapter;
    public int Display;
    public int Min;
    public int Max;
    public int Def;
    public int Orig;
    public bool Boosted;
}

public static class AmdVibrance
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    delegate IntPtr AdlAlloc(int size);

    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Main_Control_Create(AdlAlloc cb, int enumConnected);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Main_Control_Destroy();
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_NumberOfAdapters_Get(out int count);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_AdapterInfo_Get(IntPtr info, int size);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Adapter_ASICFamilyType_Get(int adapter, out int types, out int valids);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_DisplayInfo_Get(int adapter, ref int count, out IntPtr info, int forceDetect);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_Color_Get(int adapter, int display, int colorType, out int cur, out int def, out int min, out int max, out int step);
    [DllImport("atiadlxx.dll", CallingConvention = CallingConvention.Cdecl)] static extern int ADL_Display_Color_Set(int adapter, int display, int colorType, int value);

    const int ADL_DISPLAY_COLOR_SATURATION = 4;   // (1 << 2)
    const int ADAPTERINFO_SIZE = 1572;             // sizeof(AdapterInfo)
    const int DISPLAYINFO_SIZE = 552;              // sizeof(ADLDisplayInfo)

    static AdlAlloc _alloc = new AdlAlloc(Alloc);
    static IntPtr Alloc(int size) { return Marshal.AllocCoTaskMem(size); }

    static List<AmdDisplayInfo> _displays = new List<AmdDisplayInfo>();
    static bool _init = false;
    public static string GpuName = "";
    public static string Status = "";
    public static bool Available { get { return _displays.Count > 0; } }
    public static int DisplayCount { get { return _displays.Count; } }

    // True when the name looks like a dedicated Radeon card (used only if the driver cannot tell)
    static bool NameLooksDiscrete(string name)
    {
        if (string.IsNullOrEmpty(name)) return false;
        string n = name.ToLowerInvariant();
        if (Regex.IsMatch(n, @"\brx\s?\d")) return true;
        if (n.Contains("radeon pro") || n.Contains("radeon vii") || n.Contains("frontier")) return true;
        if (Regex.IsMatch(n, @"\br[579]\s?\d{3}")) return true;
        return false;
    }

    static bool IsDiscrete(int adapter, string name)
    {
        try
        {
            int types, valids;
            if (ADL_Adapter_ASICFamilyType_Get(adapter, out types, out valids) == 0 && (valids & 3) != 0)
            {
                if ((types & 2) != 0) return false;   // ADL_ASIC_INTEGRATED
                if ((types & 1) != 0) return true;    // ADL_ASIC_DISCRETE
            }
        }
        catch (Exception) { }
        return NameLooksDiscrete(name);
    }

    // Finds AMD displays that are driven by a DEDICATED Radeon GPU. Integrated (iGPU) adapters are ignored.
    public static string Detect()
    {
        _displays.Clear();
        GpuName = "";
        StringBuilder note = new StringBuilder();
        try
        {
            int rc = ADL_Main_Control_Create(_alloc, 1);
            if (rc != 0) { Status = "ADL could not start (code " + rc + ")"; return Status; }
            _init = true;

            int n;
            if (ADL_Adapter_NumberOfAdapters_Get(out n) != 0 || n < 1) { Status = "No AMD adapters reported"; return Status; }

            int total = ADAPTERINFO_SIZE * n;
            IntPtr buf = Marshal.AllocCoTaskMem(total);
            try
            {
                byte[] zero = new byte[total];
                Marshal.Copy(zero, 0, buf, total);
                if (ADL_Adapter_AdapterInfo_Get(buf, total) != 0) { Status = "ADL adapter list failed"; return Status; }

                Dictionary<int, bool> seen = new Dictionary<int, bool>();
                for (int pass = 0; pass < 2 && _displays.Count == 0; pass++)
                {
                    // pass 0: only displays that ADL assigns to that very adapter entry; pass 1: any display of the GPU
                    for (int i = 0; i < n; i++)
                    {
                        IntPtr p = IntPtr.Add(buf, i * ADAPTERINFO_SIZE);
                        int idx = Marshal.ReadInt32(p, 4);
                        int vendor = Marshal.ReadInt32(p, 276);
                        int present = Marshal.ReadInt32(p, 792);
                        if (vendor != 1002 && vendor != 0x1002) continue;
                        if (present != 1) continue;
                        string name = Marshal.PtrToStringAnsi(IntPtr.Add(p, 280));
                        if (pass == 0)
                        {
                            bool disc = IsDiscrete(idx, name);
                            note.Append(name + (disc ? " [dedicated]; " : " [integrated, ignored]; "));
                            if (!disc) continue;
                        }
                        else if (!IsDiscrete(idx, name)) continue;

                        int num = 0;
                        IntPtr di;
                        if (ADL_Display_DisplayInfo_Get(idx, ref num, out di, 0) != 0 || di == IntPtr.Zero) continue;
                        try
                        {
                            for (int d = 0; d < num; d++)
                            {
                                IntPtr q = IntPtr.Add(di, d * DISPLAYINFO_SIZE);
                                int logical = Marshal.ReadInt32(q, 0);
                                int owner = Marshal.ReadInt32(q, 8);
                                int value = Marshal.ReadInt32(q, 548);
                                if ((value & 3) != 3) continue;                 // connected and mapped
                                if (pass == 0 && owner != idx) continue;
                                if (seen.ContainsKey(logical)) continue;

                                int cur, def, min, max, step;
                                if (ADL_Display_Color_Get(idx, logical, ADL_DISPLAY_COLOR_SATURATION, out cur, out def, out min, out max, out step) != 0) continue;
                                if (max <= min) continue;
                                AmdDisplayInfo ad = new AmdDisplayInfo();
                                ad.Adapter = idx; ad.Display = logical; ad.Min = min; ad.Max = max; ad.Def = def; ad.Orig = cur;
                                _displays.Add(ad);
                                seen[logical] = true;
                                if (GpuName.Length == 0) GpuName = name;
                            }
                        }
                        finally { Marshal.FreeCoTaskMem(di); }
                    }
                }
            }
            finally { Marshal.FreeCoTaskMem(buf); }
        }
        catch (DllNotFoundException) { Status = "No AMD display driver (atiadlxx.dll) found"; return Status; }
        catch (EntryPointNotFoundException) { Status = "The AMD driver does not offer the required ADL functions"; return Status; }
        catch (Exception ex) { Status = "AMD detection failed: " + ex.Message; return Status; }

        if (_displays.Count == 0) Status = "No display on a dedicated AMD GPU. " + note.ToString().Trim();
        else Status = GpuName + ": " + _displays.Count + " display(s) with Saturation control. " + note.ToString().Trim();
        return Status;
    }

    // percent (0-100) is scaled onto the driver's saturation range; stock restores the value found before boosting.
    public static string Apply(int percent, bool stock)
    {
        if (_displays.Count == 0) return "AMD: no display to update";
        int ok = 0;
        StringBuilder sb = new StringBuilder();
        foreach (AmdDisplayInfo d in _displays)
        {
            try
            {
                int target;
                if (stock)
                {
                    if (!d.Boosted) continue;
                    target = d.Orig;
                }
                else
                {
                    if (!d.Boosted)
                    {
                        int cur, def, min, max, step;
                        if (ADL_Display_Color_Get(d.Adapter, d.Display, ADL_DISPLAY_COLOR_SATURATION, out cur, out def, out min, out max, out step) == 0) d.Orig = cur;
                        else d.Orig = d.Def;
                    }
                    if (percent < 0) percent = 0;
                    if (percent > 100) percent = 100;
                    target = d.Min + (int)Math.Round((d.Max - d.Min) * (percent / 100.0));
                }
                int r = ADL_Display_Color_Set(d.Adapter, d.Display, ADL_DISPLAY_COLOR_SATURATION, target);
                if (r == 0)
                {
                    d.Boosted = !stock;
                    ok++;
                    sb.Append("display " + d.Display + " saturation -> " + target + "; ");
                }
                else sb.Append("display " + d.Display + " set failed (code " + r + "); ");
            }
            catch (Exception ex) { sb.Append("display " + d.Display + ": " + ex.Message + "; "); }
        }
        if (ok == 0 && sb.Length == 0) return "AMD: nothing to restore";
        return "AMD " + (stock ? "stock" : "saturation " + percent + "%") + ": " + sb.ToString().Trim();
    }

    public static void Shutdown()
    {
        try { if (_init) { ADL_Main_Control_Destroy(); _init = false; } } catch (Exception) { }
    }
}
'@

function Initialize-Amd {
    $script:AmdAvailable = $false
    $script:AmdGpuName = ''
    if (-not (Test-Path (Join-Path $env:SystemRoot 'System32\atiadlxx.dll'))) {
        Write-Log 'AMD detection: no AMD display driver (atiadlxx.dll) installed.' 'Debug'
        return
    }
    try {
        Add-Type -Language CSharp -TypeDefinition $script:AmdSource -ErrorAction Stop
    } catch {
        Write-Log "AMD support could not be loaded: $($_.Exception.Message)"
        return
    }
    try {
        $status = [AmdVibrance]::Detect()
        $script:AmdAvailable = [bool][AmdVibrance]::Available
        $script:AmdGpuName = [string][AmdVibrance]::GpuName
        Write-Log "AMD detection: $status" $(if ($script:AmdAvailable) { 'Info' } else { 'Debug' })
    } catch {
        Write-Log "AMD detection failed: $($_.Exception.Message)"
    }
}

Initialize-Amd
$script:Active = $false
$script:Exiting = $false
$script:SuppressSlider = $false
$script:AppliedLevel = $null
$script:AffinityAppliedPids = @{}
$script:PriorityOriginal = @{}
$script:SeenPids = @{}

# ---------- Local copy, shortcuts and Launch at Startup ----------
function Test-Startup { Test-Path $script:StartupLnk }

# Makes sure the script exists as %LOCALAPPDATA%\cs2tility\cs2tility.ps1 (copy of this file, or a download
# when the script was started via irm | iex). Returns $true when the local copy exists.
function Ensure-LocalCopy {
    if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        if ($PSCommandPath -ine $script:LocalPs1) {
            Copy-Item -Path $PSCommandPath -Destination $script:LocalPs1 -Force
            Write-Log "Saved a copy of the script to $($script:LocalPs1)"
        }
    } elseif (-not (Test-Path $script:LocalPs1)) {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        Invoke-WebRequest -Uri $script:RepoUrl -OutFile $script:LocalPs1 -UseBasicParsing
        Write-Log "Downloaded the script to $($script:LocalPs1)"
    }
    return (Test-Path $script:LocalPs1)
}

# Writes a small .ico (the embedded icon) used by the shortcuts this script creates
function Ensure-ShortcutIcon {
    if (Test-Path $script:ShortcutIco) { return }
    try {
        $png = [Convert]::FromBase64String($script:EmbeddedIconBase64)
        $ms = New-Object System.IO.MemoryStream
        $bw = New-Object System.IO.BinaryWriter($ms)
        $bw.Write([uint16]0)          # reserved
        $bw.Write([uint16]1)          # type: icon
        $bw.Write([uint16]1)          # image count
        $bw.Write([byte]32)           # width
        $bw.Write([byte]32)           # height
        $bw.Write([byte]0)            # palette
        $bw.Write([byte]0)            # reserved
        $bw.Write([uint16]1)          # planes
        $bw.Write([uint16]32)         # bits per pixel
        $bw.Write([uint32]$png.Length)
        $bw.Write([uint32]22)         # image offset
        $bw.Write($png)
        $bw.Flush()
        [System.IO.File]::WriteAllBytes($script:ShortcutIco, $ms.ToArray())
        $bw.Dispose()
    } catch { Write-Log "Shortcut icon could not be written: $($_.Exception.Message)" }
}

function New-AppShortcut([string]$LnkPath) {
    Ensure-ShortcutIcon
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($LnkPath)
    $lnk.TargetPath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1
    $lnk.WorkingDirectory = $script:AppDir
    $lnk.Description = 'cs2tility'
    $lnk.WindowStyle = 7
    if (Test-Path $script:AppDataIconIco) { $lnk.IconLocation = ('{0},0' -f $script:AppDataIconIco) }
    elseif (Test-Path $script:ShortcutIco) { $lnk.IconLocation = ('{0},0' -f $script:ShortcutIco) }
    $lnk.Save()
}

function Set-Startup([bool]$Enable) {
    if ($Enable) {
        if (-not (Ensure-LocalCopy)) { throw 'The local copy of the script could not be saved.' }
        New-AppShortcut $script:StartupLnk
        Write-Log "Launch at Startup enabled ($($script:StartupLnk))."
    } elseif (Test-Path $script:StartupLnk) {
        Remove-Item $script:StartupLnk -Force
        Write-Log 'Launch at Startup disabled.'
    }
}

function Set-DesktopShortcut([bool]$Enable) {
    if ($Enable) {
        if (-not (Ensure-LocalCopy)) { throw 'The local copy of the script could not be saved.' }
        New-AppShortcut $script:DesktopLnk
        Write-Log "Desktop shortcut created ($($script:DesktopLnk))."
    } elseif (Test-Path $script:DesktopLnk) {
        Remove-Item $script:DesktopLnk -Force
        Write-Log 'Desktop shortcut removed.'
    }
}

# First-run window: three options, all preselected, confirmed with Continue
function Show-FirstRunDialog {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'cs2tility - Welcome'
    $d.FormBorderStyle = 'FixedDialog'
    $d.ControlBox = $false
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterScreen'
    $d.TopMost = $true
    $d.ClientSize = New-Object System.Drawing.Size(420, 298)
    try { $d.Icon = $script:Tray.Icon } catch { }

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Welcome to CS2tility.  A quick script designed to manage vibrance levels & region selection.  Thank you for downloading! You can access the app any time via your systray.`n`nIt was saved to $($script:AppDir) and a shortcut was added to your Desktop.`n`nChoose your first-run settings (you can change them later in Settings):"
    $lbl.AutoSize = $false
    $lbl.Size = New-Object System.Drawing.Size(392, 132)
    $lbl.Location = New-Object System.Drawing.Point(14, 12)

    $c1 = New-Object System.Windows.Forms.CheckBox
    $c1.Text = 'Launch at Startup'
    $c1.AutoSize = $true
    $c1.Checked = $true
    $c1.Location = New-Object System.Drawing.Point(20, 152)

    $c2 = New-Object System.Windows.Forms.CheckBox
    $c2.Text = 'Check for updates at startup'
    $c2.AutoSize = $true
    $c2.Checked = $true
    $c2.Location = New-Object System.Drawing.Point(20, 182)

    $c3 = New-Object System.Windows.Forms.CheckBox
    $c3.Text = 'Install updates automatically'
    $c3.AutoSize = $true
    $c3.Checked = $false
    $c3.Location = New-Object System.Drawing.Point(44, 212)

    $c2.Add_CheckedChanged({
        $c3.Enabled = $c2.Checked
        if (-not $c2.Checked) { $c3.Checked = $false }
    })

    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = 'Continue'
    $btn.Size = New-Object System.Drawing.Size(110, 30)
    $btn.Location = New-Object System.Drawing.Point(296, 252)
    $btn.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $d.AcceptButton = $btn

    $d.Controls.AddRange(@($lbl, $c1, $c2, $c3, $btn))
    [void]$d.ShowDialog()
    $result = [pscustomobject]@{ Startup = $c1.Checked; CheckUpdates = $c2.Checked; AutoUpdate = ($c2.Checked -and $c3.Checked) }
    $d.Dispose()
    return $result
}

# First run: save a local copy, add the Desktop shortcut and ask about Launch at Startup (asked only once)
function Invoke-FirstRun {
    if ([bool]$script:Config.FirstRunDone) { return }
    Write-Log 'First run: setting up the local copy and the Desktop shortcut.'
    $ok = $false
    try { $ok = [bool](Ensure-LocalCopy) } catch { Write-Log "First run: could not save a local copy: $($_.Exception.Message)" }
    if (-not $ok) { return }   # e.g. offline when started via irm | iex: try again next start

    try {
        if (-not (Test-Path $script:DesktopLnk)) { Set-DesktopShortcut $true }
    } catch { Write-Log "First run: Desktop shortcut failed: $($_.Exception.Message)" }

    $choice = Show-FirstRunDialog
    if ($choice.Startup -and -not (Test-Startup)) {
        try { Set-Startup $true }
        catch {
            Write-Log "First run: Launch at Startup failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not enable Launch at Startup:`n$($_.Exception.Message)", 'cs2tility')
        }
    } elseif (-not $choice.Startup) {
        Write-Log 'First run: Launch at Startup declined.'
    }
    $script:Config.AutoCheckUpdates = [bool]$choice.CheckUpdates
    $script:Config.AutoUpdate = ([bool]$choice.CheckUpdates -and [bool]$choice.AutoUpdate)
    Write-Log "First run: launch at startup=$($choice.Startup), check for updates at startup=$($script:Config.AutoCheckUpdates), auto-update=$($script:Config.AutoUpdate)."
    $script:Config.FirstRunDone = $true
    Save-Config

    # Open the manager window and offer to add Counter-Strike 2 automatically
    try { Show-FirstRunCs2Prompt } catch { Write-Log "First run: CS2 prompt failed: $($_.Exception.Message)" }
}

function Show-FirstRunCs2Prompt {
    Refresh-List
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()

    $ans = [System.Windows.Forms.MessageBox]::Show($form,
        "Do you want cs2tility to find Counter-Strike 2 and add it to your list automatically?`n`nChoose No to add apps yourself with the Add... button.",
        'cs2tility - Add Counter-Strike 2',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Log 'First run: CS2 will be added manually.'; return }

    $dir = $null
    try { $dir = Find-CS2Folder } catch { Write-Log "First run: CS2 lookup failed: $($_.Exception.Message)" }
    $exe = if ($dir) { Join-Path $dir 'cs2.exe' } else { $null }
    if (-not $exe -or -not (Test-Path $exe)) {
        Write-Log 'First run: Counter-Strike 2 was not found.'
        [void][System.Windows.Forms.MessageBox]::Show($form,
            "Counter-Strike 2 could not be found. Use the Add... button to pick cs2.exe yourself.",
            'cs2tility')
        return
    }

    $already = $false
    foreach ($a in @($script:Config.Apps)) { if (([string]$a.Name) -ieq 'cs2') { $already = $true; break } }
    if (-not $already) {
        $apps = New-Object System.Collections.ArrayList
        foreach ($a in @($script:Config.Apps)) { [void]$apps.Add($a) }
        [void]$apps.Add([pscustomobject]@{
            Name          = 'cs2'
            Path          = $exe
            DisabledCores = [int[]]@(0)
            CoresEnabled  = $false
            Priority      = 'Default'
            Vibrance      = $true
            VibranceLevel = [int]$script:Config.TargetLevel
        })
        $script:Config.Apps = @($apps)
        $script:Config.LastPickDir = $dir
        Save-Config
        Write-Log "First run: added cs2.exe automatically ($exe)."
    }
    Refresh-List
}

# ---------- Update check (downloads the published script from GitHub) ----------
function Restart-App([string]$ScriptPath) {
    # Same clean-up as Exit, then start the new copy once the single-instance mutex is released
    $script:Exiting = $true
    $script:Timer.Stop()
    $script:SliderTimer.Stop()
    Save-Config
    if ($script:Active) { Set-Vibrance $false; $script:Active = $false; $script:AppliedLevel = $null }
    try { $script:Mutex.ReleaseMutex() } catch { }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $psExe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $ScriptPath)
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
}

function Check-ForUpdate([bool]$Silent = $false) {
    $tmp = Join-Path $script:AppDir 'cs2tility.update.tmp'
    $prevCursor = $form.Cursor
    try {
        if (-not $Silent) { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor }
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

        # Query string defeats GitHub's short-lived raw-file cache
        $url = '{0}?nocache={1}' -f $script:RepoUrl, [DateTime]::UtcNow.Ticks
        Write-Log ("Update check started ({0}): {1}" -f $(if ($Silent) { 'startup' } else { 'manual' }), $script:RepoUrl)
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 20 -Headers @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' } -ErrorAction Stop

        $text = [System.IO.File]::ReadAllText($tmp)
        $m = [regex]::Match($text, '(?m)^\s*\$script:AppVersion\s*=\s*''(\d+(?:\.\d+){1,3})''')
        if (-not $m.Success) { throw 'The published script has no version number.' }
        $remoteVer = [version]$m.Groups[1].Value
        $localVer = [version]$script:AppVersion
        Write-Log "Update check: installed v$localVer, published v$remoteVer."

        if ($remoteVer -le $localVer) {
            Write-Log "Update check: up to date (v$localVer)."
            if (-not $Silent) {
                [void][System.Windows.Forms.MessageBox]::Show("You're up to date.`n`nInstalled version: $localVer`nLatest published version: $remoteVer`n`n(Checked: $($script:RepoUrl))", 'cs2tility')
            }
            return
        }

        # Never replace the running script with something that does not parse
        $tokens = $null
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { throw 'The downloaded script failed a syntax check, so the update was skipped.' }

        # Auto-update (startup check only): install without asking, but never while a game has vibrance active
        $auto = $Silent -and [bool]$script:Config.AutoCheckUpdates -and [bool]$script:Config.AutoUpdate
        if ($auto) {
            if ($script:Active) {
                Write-Log "Auto-update to v$remoteVer postponed: an app is running. It will be retried at the next start."
                return
            }
            Write-Log "Auto-update: installing v$remoteVer."
        } else {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "A new version is available.`n`nInstalled: $localVer`nLatest: $remoteVer`n`nDownload it and restart now?",
                'cs2tility - Update',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Log "Update to v$remoteVer declined."; return }
        }

        # Replace the script that is running (or the AppData copy when started via irm | iex)
        $primary = if ($PSCommandPath -and (Test-Path $PSCommandPath)) { $PSCommandPath } else { $script:LocalPs1 }
        Copy-Item -Path $tmp -Destination $primary -Force -ErrorAction Stop
        # Keep the autostart copy in step as well
        if (($primary -ine $script:LocalPs1) -and (Test-Path $script:LocalPs1)) {
            try { Copy-Item -Path $tmp -Destination $script:LocalPs1 -Force -ErrorAction Stop }
            catch { Write-Log "Could not update startup copy: $($_.Exception.Message)" }
        }
        Write-Log "Updated v$localVer -> v$remoteVer ($primary). Restarting."
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Restart-App $primary
    } catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        if (-not $Silent) {
            [void][System.Windows.Forms.MessageBox]::Show("Update check failed:`n$($_.Exception.Message)", 'cs2tility')
        }
    } finally {
        $form.Cursor = $prevCursor
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------- Vibrance & CPU Affinity control ----------
function Set-Vibrance([bool]$High, [int]$Level = 100) {
    $result = [NvVibrance]::Apply($Level, (-not $High))
    $label = if ($High) { "HIGH ($Level%)" } else { 'STOCK' }
    Write-Log "Vibrance $label : $result"

    # AMD dedicated GPU: the same level is applied as Saturation
    $amdHandled = $false
    if ($script:AmdAvailable -and [bool]$script:Config.AmdEnabled) {
        try {
            $amdResult = [AmdVibrance]::Apply($Level, (-not $High))
            Write-Log "Vibrance $label : $amdResult"
            if ($amdResult -match '->|nothing to restore') { $amdHandled = $true }
        } catch { Write-Log "AMD apply failed: $($_.Exception.Message)" }
    }
    if ($result -notmatch '->' -and -not $amdHandled -and -not $script:AmdAvailable) {
        $script:Tray.ShowBalloonTip(4000, 'cs2tility', $result, [System.Windows.Forms.ToolTipIcon]::Warning)
    }
}

# "0, 2-3" style summary of a core list ('-' when empty)
function Format-CoreList([int[]]$Cores) {
    $c = @($Cores | Where-Object { $null -ne $_ } | Sort-Object -Unique)
    if ($c.Count -eq 0) { return '-' }
    $parts = @()
    $start = $c[0]
    $prev = $c[0]
    for ($i = 1; $i -le $c.Count; $i++) {
        if ($i -lt $c.Count -and $c[$i] -eq ($prev + 1)) { $prev = $c[$i]; continue }
        $parts += $(if ($start -eq $prev) { "$start" } else { "$start-$prev" })
        if ($i -lt $c.Count) { $start = $c[$i]; $prev = $c[$i] }
    }
    return ($parts -join ', ')
}

# True if disabling these cores would leave no usable logical core
function Test-AllCoresDisabled([int[]]$Cores) {
    $n = [Math]::Min([Environment]::ProcessorCount, 64)
    $used = @($Cores | Where-Object { $null -ne $_ -and $_ -ge 0 -and $_ -lt $n } | Sort-Object -Unique)
    return ($used.Count -ge $n)
}

function Set-ProcessAffinity([System.Diagnostics.Process]$Proc, [int[]]$DisabledCores) {
    $coreCount = [Environment]::ProcessorCount
    if ($coreCount -le 1) { return }

    # Full CPU bitmask (up to 64 logical processors)
    $allCoresMask = if ($coreCount -ge 64) { -1L } elseif ($coreCount -eq 63) { [long]::MaxValue } else { (1L -shl $coreCount) - 1L }

    $disabledMask = 0L
    foreach ($c in @($DisabledCores)) {
        if ($null -ne $c -and $c -ge 0 -and $c -lt [Math]::Min($coreCount, 64)) { $disabledMask = $disabledMask -bor (1L -shl $c) }
    }
    $targetMask = $allCoresMask -band (-bnot $disabledMask)
    if ($targetMask -eq 0L) { return }   # never leave a process without any core
    $isRestricted = ($targetMask -ne $allCoresMask)

    try {
        $currentMask = $Proc.ProcessorAffinity.ToInt64()
        if ($currentMask -ne $targetMask) {
            $Proc.ProcessorAffinity = [IntPtr]$targetMask
            if ($isRestricted) {
                Write-Log "Disabled core(s) $(Format-CoreList $DisabledCores) for $($Proc.ProcessName).exe (PID $($Proc.Id), Mask: 0x$($targetMask.ToString('X')))"
            } else {
                Write-Log "Restored all cores for $($Proc.ProcessName).exe (PID $($Proc.Id))"
            }
        }
        if ($isRestricted) { $script:AffinityAppliedPids[$Proc.Id] = $true } else { $script:AffinityAppliedPids.Remove($Proc.Id) }
    } catch {
        # Access denied on protected/anti-cheat processes unless elevated: not an error, only noted once in Debug
        Write-LogOnce "aff-$($Proc.Id)" "Could not change CPU affinity of $($Proc.ProcessName).exe (PID $($Proc.Id)): $($_.Exception.Message)"
    }
}

# 'Default' = leave the process priority alone (and put it back if we changed it earlier)
function Set-ProcessPriority([System.Diagnostics.Process]$Proc, [string]$Priority) {
    $wantDefault = (-not $Priority) -or ($Priority -eq 'Default')
    $tracked = $script:PriorityOriginal.ContainsKey($Proc.Id)
    if ($wantDefault -and -not $tracked) { return }

    try {
        $current = $Proc.PriorityClass
        if (-not $wantDefault) {
            $target = [System.Diagnostics.ProcessPriorityClass]$Priority
            if ($current -ne $target) {
                $Proc.PriorityClass = $target
                if (-not $tracked) { $script:PriorityOriginal[$Proc.Id] = $current }
                Write-Log "Set priority $target for $($Proc.ProcessName).exe (PID $($Proc.Id), was $current)"
            }
        } else {
            $orig = $script:PriorityOriginal[$Proc.Id]
            if ($current -ne $orig) {
                $Proc.PriorityClass = $orig
                Write-Log "Restored priority $orig for $($Proc.ProcessName).exe (PID $($Proc.Id))"
            }
            $script:PriorityOriginal.Remove($Proc.Id)
        }
    } catch {
        # Access denied on protected/anti-cheat processes unless elevated: not an error, only noted once in Debug
        Write-LogOnce "prio-$($Proc.Id)" "Could not change priority of $($Proc.ProcessName).exe (PID $($Proc.Id)): $($_.Exception.Message)"
    }
}

function Update-Tooltip {
    $state = if ($script:Active -and $null -ne $script:AppliedLevel) { "Active ($($script:AppliedLevel)%)" } else { 'Stock' }
    $text = "cs2tility - $state"
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $script:Tray.Text = $text
    if ($script:StatusLabel) { $script:StatusLabel.Text = "Status: $state   |   Watching $(@($script:Config.Apps).Count) app(s)" }
    try { Update-ShellStatus } catch { }
}

$script:IdlePollMs = 5000

function Check-Apps {
    $apps = @($script:Config.Apps)
    $desired = $null   # vibrance % to apply, or $null = stock
    $gameNow = $false  # true while any watched app is running (drives session tweaks)

    if ($apps.Count -gt 0) {
        # Lookup map of configured apps by lowercase process name
        $appMap = @{}
        foreach ($a in $apps) {
            $appMap[([string]$a.Name).ToLowerInvariant()] = $a
        }

        $activePids = @{}
        $vibRunning = @{}   # PID -> vibrance level, for running apps whose Vibrance toggle is on

        # Only look up the watched names instead of listing every process on the PC
        foreach ($p in @($appMap.Keys | ForEach-Object { [System.Diagnostics.Process]::GetProcessesByName($_) })) {
            try {
                $pName = $p.ProcessName.ToLowerInvariant()
                if ($appMap.ContainsKey($pName)) {
                    $activePids[$p.Id] = $true
                    $cfgApp = $appMap[$pName]
                    if (-not $script:SeenPids.ContainsKey($p.Id)) {
                        $script:SeenPids[$p.Id] = $pName
                        Write-Log "Detected $pName.exe (PID $($p.Id))."
                        Write-Log ("Settings for {0}: vibrance={1} ({2}%), cores off={3} (enabled={4}), priority={5}" -f $pName, $cfgApp.Vibrance, $cfgApp.VibranceLevel, (Format-CoreList ([int[]]@($cfgApp.DisabledCores))), $cfgApp.CoresEnabled, $cfgApp.Priority) 'Debug'
                    }
                    # Cores are only restricted while the app's "Disable Cores" toggle is on
                    $disabledCores = @()
                    if ([bool]$cfgApp.CoresEnabled) { $disabledCores = @($cfgApp.DisabledCores | Where-Object { $null -ne $_ }) }

                    if ([bool]$cfgApp.Vibrance) { $vibRunning[$p.Id] = [int]$cfgApp.VibranceLevel }

                    if ($disabledCores.Count -gt 0 -or $script:AffinityAppliedPids.ContainsKey($p.Id)) {
                        Set-ProcessAffinity -Proc $p -DisabledCores ([int[]]$disabledCores)
                    }
                    Set-ProcessPriority -Proc $p -Priority ([string]$cfgApp.Priority)
                }
            } catch { } finally { $p.Dispose() }
        }

        $gameNow = ($activePids.Count -gt 0)

        # Note closed apps and prune closed PIDs from the tracking dictionaries
        foreach ($seenPid in @($script:SeenPids.Keys)) {
            if (-not $activePids.ContainsKey($seenPid)) {
                Write-Log "$($script:SeenPids[$seenPid]).exe (PID $seenPid) closed."
                $script:SeenPids.Remove($seenPid)
            }
        }
        foreach ($trackedPid in @($script:AffinityAppliedPids.Keys)) {
            if (-not $activePids.ContainsKey($trackedPid)) {
                $script:AffinityAppliedPids.Remove($trackedPid)
            }
        }
        foreach ($trackedPid in @($script:PriorityOriginal.Keys)) {
            if (-not $activePids.ContainsKey($trackedPid)) {
                $script:PriorityOriginal.Remove($trackedPid)
            }
        }

        # Pick the vibrance level: foreground app wins, otherwise the highest level among running apps
        if ($vibRunning.Count -gt 0) {
            $fgPid = [Win32Fg]::GetPid()
            if ($vibRunning.ContainsKey($fgPid)) {
                $desired = [int]$vibRunning[$fgPid]
                $script:DesiredReason = "foreground app (PID $fgPid)"
            } else {
                $desired = [int](($vibRunning.Values | Measure-Object -Maximum).Maximum)
                $script:DesiredReason = "highest level of $($vibRunning.Count) running app(s)"
            }
        }
    }

    if ($null -ne $desired) {
        if ($script:AppliedLevel -ne $desired) {
            Write-Log "Vibrance target $desired% chosen from $($script:DesiredReason)." 'Debug'
            $script:AppliedLevel = $desired
            $script:Active = $true
            Set-Vibrance $true $desired
            Update-Tooltip
        }
    } elseif ($script:Active) {
        $script:Active = $false
        $script:AppliedLevel = $null
        Set-Vibrance $false
        Update-Tooltip
    }

    try { Update-GameSession $gameNow } catch { Write-Log "Game session error: $($_.Exception.Message)" }

    # Poll quickly while a watched app is running, slowly while idle
    $wantMs = if ($gameNow -or $script:Active) { $script:PollMs } else { $script:IdlePollMs }
    if ($script:Timer -and $script:Timer.Interval -ne $wantMs) {
        $script:Timer.Interval = $wantMs
        Write-Log "Polling every $([int]($wantMs / 1000)) s." 'Debug'
    }
}

# ---------- Tray icon (created first so the window can reuse it) ----------
function Convert-BitmapToIcon([System.Drawing.Bitmap]$SourceBmp) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.SmoothingMode = 'HighQuality'
    $g.DrawImage($SourceBmp, 0, 0, 32, 32)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Application

# Icon: a custom icon next to the script wins; otherwise vibrance.ico is downloaded into %LOCALAPPDATA%\cs2tility\
$hasIcon = (Test-Path $script:LocalIconPng) -or (Test-Path $script:LocalIconIco) -or (Test-Path $script:AppDataIconIco)

if (-not $hasIcon) {
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        Invoke-WebRequest -Uri $script:IconUrl -OutFile $script:AppDataIconIco -UseBasicParsing -TimeoutSec 15 -ErrorAction Stop
        Write-Log "Downloaded icon to $($script:AppDataIconIco)"
    } catch {
        Remove-Item $script:AppDataIconIco -Force -ErrorAction SilentlyContinue
        Write-Log "Icon download failed (falling back to embedded icon): $($_.Exception.Message)"
    }
}

$iconLoaded = $false
foreach ($iconPath in @($script:LocalIconIco, $script:LocalIconPng, $script:AppDataIconIco, $script:AppDataIconPng)) {
    if ($iconLoaded -or -not (Test-Path $iconPath)) { continue }
    try {
        if ($iconPath -like '*.ico') {
            $script:Tray.Icon = New-Object System.Drawing.Icon($iconPath, 32, 32)
        } else {
            $src = New-Object System.Drawing.Bitmap($iconPath)
            $script:Tray.Icon = Convert-BitmapToIcon $src
            $src.Dispose()
        }
        $iconLoaded = $true
        Write-Log "Icon loaded from $iconPath" 'Debug'
    } catch { Write-Log "Icon load failed ($iconPath): $($_.Exception.Message)" }
}

if (-not $iconLoaded -and $script:EmbeddedIconBase64) {
    try {
        $bytes = [Convert]::FromBase64String($script:EmbeddedIconBase64)
        $ms = New-Object System.IO.MemoryStream(, $bytes)
        $src = New-Object System.Drawing.Bitmap($ms)
        $script:Tray.Icon = Convert-BitmapToIcon $src
        $src.Dispose()
        $ms.Dispose()
    } catch { Write-Log "Embedded icon load failed: $($_.Exception.Message)" }
}
$script:Tray.Visible = $true

# ---------- Counter-Strike 2 folder lookup (used as the file picker's starting folder) ----------
function Find-CS2Folder {
    $rel = 'steamapps\common\Counter-Strike Global Offensive\game\bin\win64'

    # 1) CS2 currently running
    try {
        foreach ($p in [System.Diagnostics.Process]::GetProcessesByName('cs2')) {
            try {
                $f = $p.MainModule.FileName
                if ($f -and (Test-Path $f)) { return (Split-Path $f) }
            } catch { } finally { $p.Dispose() }
        }
    } catch { }

    # 2) Steam install + every Steam library folder
    $steamRoots = @()
    foreach ($k in @(
        @{ Key = 'HKCU:\Software\Valve\Steam';               Val = 'SteamPath' },
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam';   Val = 'InstallPath' },
        @{ Key = 'HKLM:\SOFTWARE\Valve\Steam';               Val = 'InstallPath' }
    )) {
        try {
            $v = (Get-ItemProperty -Path $k.Key -Name $k.Val -ErrorAction Stop).($k.Val)
            if ($v) { $steamRoots += ([string]$v -replace '/', '\') }
        } catch { }
    }
    $steamRoots += (Join-Path ${env:ProgramFiles(x86)} 'Steam')

    $libraries = New-Object System.Collections.ArrayList
    foreach ($root in ($steamRoots | Select-Object -Unique)) {
        if (-not $root -or -not (Test-Path $root)) { continue }
        [void]$libraries.Add($root)
        $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) {
            try {
                foreach ($m in [regex]::Matches((Get-Content $vdf -Raw), '"path"\s+"([^"]+)"')) {
                    [void]$libraries.Add(($m.Groups[1].Value -replace '\\\\', '\'))
                }
            } catch { }
        }
    }

    foreach ($lib in ($libraries | Select-Object -Unique)) {
        $dir = Join-Path $lib $rel
        if (Test-Path (Join-Path $dir 'cs2.exe')) { return $dir }
    }
    return $null
}

# ---------- CS2 Region Selector ----------
# Blocks Valve's Steam Datagram Relay (SDR) addresses of the regions you choose with Windows Firewall
# rules, so CS2 matchmaking cannot pick servers there. Rule names follow the old "CS2 Region Picker"
# tool (CS2RegionPicker_<pop>_tcp_out / _udp_out), so rules it created are recognised and managed.
$script:SdrUrl     = 'https://api.steampowered.com/ISteamApps/GetSDRConfig/v1/?appid=730'
$script:SdrCache   = Join-Path $script:AppDir 'sdr_config.json'
$script:RulePrefix = 'CS2RegionPicker_'
$script:Rg         = $null
$script:MapPolys   = $null

# Simplified world outline (lon,lat pairs). L = land, W = inland water drawn on top of land.
$script:MapData = @'
L -168,65.5 -162,70 -156,71.3 -141,69.7 -128,70.2 -115,68.8 -105,68 -95,68.5 -90,69 -85,69.5 -82,67.5 -86,66 -89,64 -94,60 -93,57 -88,56 -82,55 -79,52.5 -79,55 -77,60 -78,62.5 -72,61.5 -69,59 -65,60.2 -62,57 -60,55 -56,52 -60,50.2 -66,50 -64,48.2 -61,46 -64,45 -66,45 -70,43.5 -70.5,41.8 -74,40.5 -76,38 -75.5,35.3 -78,33.8 -81,31.5 -80,27 -80.4,25.2 -82,26.5 -82.8,29 -84,30 -86,30.3 -89,30.2 -90,29 -93,29.7 -97,27.8 -97.5,24 -97.7,21 -96,19 -94,18.2 -91,19 -90.5,21 -87,21.5 -88,18 -88.5,16 -86,15.9 -83.5,15 -83.5,11 -81.5,9 -79.5,9.5 -77.5,8.7 -78.5,8 -80.5,7.3 -82.5,8.2 -85.5,10 -86.5,12 -88,13.2 -91.5,14 -94,16 -97,15.9 -101,17.3 -105.5,20 -105.5,22.5 -109.5,25.5 -110,23.2 -112.5,25.5 -114.5,28.5 -117.1,32.5 -118.5,34 -120.6,34.5 -122.5,37.5 -124,40.3 -124.5,43 -124,46.5 -123,48.5 -125,50 -128,51.5 -130,54.5 -134,57 -136,58.5 -140,59.8 -146,60.8 -150,59.5 -152,58 -157,56.5 -162,55 -165,54.5 -160,57.5 -158,58.7 -162,59.8 -165,60.8 -166,62.5 -161,64.3 -165,63 -168,65.5
L -77.3,8.8 -75.5,10.7 -72.5,12 -71.5,11 -70,12 -68,10.6 -64,10.6 -61.5,10.7 -60,8.5 -57,6 -54,5.7 -51.5,4.2 -50,1.5 -50.5,0 -48,-1 -44.5,-2.5 -40,-2.8 -37,-4.8 -35,-5.5 -35,-8 -37,-11 -39,-13.5 -39,-17.5 -41,-22 -44,-23 -48.5,-26 -48.5,-28.5 -51,-31 -53.5,-34 -56,-34.8 -57.2,-36 -57.5,-38 -62,-39 -62.3,-40.5 -65,-41 -64.5,-42.7 -65.5,-45 -67.5,-46.5 -66,-48 -69,-50.5 -68.5,-52.5 -70,-54 -67,-55 -71,-54.8 -74,-52 -75.5,-48 -74,-43 -73.7,-40 -73.5,-37 -71.7,-33 -71.5,-30 -70.3,-26 -70.2,-18.5 -75,-15.5 -77.5,-12 -79.5,-8 -81.2,-5.5 -80,-3 -80.5,0 -79,2 -77.5,4 -77.5,7
L -9,37 -8.8,38.7 -9.5,39.4 -8.8,41 -8.9,42.3 -9.3,43.1 -8,43.7 -5,43.5 -1.8,43.4 -1.2,46 -2.2,47.2 -4.7,48 -4.5,48.7 -1.5,48.7 -1.3,49.7 0.2,49.4 1.6,50.9 3,51.3 4.2,52.2 4.7,53.1 6.8,53.5 8.6,53.9 8.7,55.5 8.1,56.8 10.3,57.6 10.6,56.5 9.8,55.8 9.7,54.8 10.9,54.4 12.5,54.4 14.2,53.9 16.5,54.5 18.7,54.7 19.7,54.4 21,55.2 21.1,56.8 22.5,57.7 24.3,57.2 24.4,58.4 23.5,59.2 25.5,59.6 28,59.5 29.5,60 28,60.5 25,60.2 23,59.9 21.4,60.7 21.3,62.5 22.4,63.8 24.8,64.9 25.4,65.5 24,65.8 22.2,65.6 21.3,64.5 19.3,63.2 17.5,62.1 17.2,60.6 18.8,59.7 18.4,59 16.6,57.8 16.4,56.4 14.5,55.4 12.9,55.4 12.8,56.5 11.8,57.7 11.2,58.9 10.2,59.1 8.5,58.2 6.5,58.1 5.4,59.1 5,60.5 5.2,62 7.5,63.2 10.4,64.5 12.5,66 14.5,67.8 16.4,68.6 19,69.8 21.5,70.1 25,71.1 28.7,71 31,70.2 33.5,69.4 37,69.2 40.5,67.9 41.2,66.7 38,66 34.8,66.5 34.5,64.8 36.9,64.2 38.3,64.8 40.5,64.5 44,66 44.2,68.3 46,68 53.5,68.4 59,68.4 60.5,69.8 66.5,69.2 68.8,71.3 69.5,73.3 72,72.8 75,72.5 77.5,72.3 80.5,73.6 86,74.5 88,75.3 95,76 100,76.5 104.5,77.7 107,76.6 112,76 113.5,73.8 118,73.3 124,73.6 128,72.3 130,70.8 135,71.5 140,72.5 146,72.3 150,71.4 152,70.8 157,71 160,69.7 165,69.5 170,70 176,69.7 180,69 180,65.1 178,64.6 177.4,62.5 173.5,61.7 170.5,60 166,59.9 163.5,59.9 162,58 163,56.5 162,54.5 160,53 158.5,52 156.7,51 156,53 155.6,56 155.8,57.8 155.5,59.4 152,59 148,59.3 143,59.3 140.5,58 138,56.7 135,54.8 137.5,54 140.5,53.3 141.2,52 140.5,50.5 140.3,48.5 138.8,47 137.4,45.5 135.8,44 133,42.8 131,42.5 130.6,42.3 129.7,41 128.3,39.8 129.5,37 129.2,35.5 127.5,34.7 126.3,34.5 126.4,36.5 126.8,37.6 125.1,38.2 125,39.5 124.2,39.9 121.7,39 121.3,40.7 120,40 118.5,39.2 118,38.5 119,37.2 120.8,37.8 122.5,37.1 120.6,36.2 119.2,35 120.3,34 121.3,32 122,31 121.8,30.5 121.5,28.5 120.5,27 119.5,25.5 118,24.3 116.5,23 114.5,22.4 113.5,22.2 111.5,21.5 110.4,21 110.2,20.3 109.8,21.4 108,21.5 106.7,20.3 105.7,19 106.5,17.5 108.5,15.5 109.3,13 109.2,11.5 107.5,10.5 106,9.5 105,8.7 104.8,10.3 103.5,10.5 102.5,12 101,12.7 100,13.4 99.8,11 99.3,9.2 100.3,7.5 101.3,6.8 102.3,6.2 103.4,4.5 103.5,2.5 104.2,1.4 103.5,1.3 102.3,2.2 101.3,2.9 100.4,4.5 100.2,6.3 98.7,8 98.3,9.9 98.6,12 97.7,14.5 97.5,16.5 95.4,15.8 94.4,17.8 94.2,19.5 92.5,21 91.7,22.6 90.5,22 89,21.7 87,21.5 86.5,20 85,19.3 83.5,18 82,16.4 80.3,15.2 80.2,13.2 79.9,11 79.2,9.3 78.2,8.9 77.5,8.1 76.5,9.3 75.8,11.3 74.8,13 74,15 73.2,17.5 72.8,19.5 72.7,21.3 71.5,20.9 70.2,21 69,22.3 70.2,22.9 68.3,23.7 67.5,24.1 66.5,25.3 64,25.2 62,25.2 60,25.3 57.3,25.7 56.7,27.1 54.7,26.5 52.5,27.5 51,28.9 50.2,30.1 48.8,30.2 48.3,29.5 49.5,27.5 50.2,26.2 50.8,24.7 51.5,24.5 52,24 54,24.1 55.5,25.3 56.3,26.3 56.5,24.9 57.2,23.9 58.6,23.6 59.8,22.5 58.8,20.5 57.8,19 56,17.9 54,16.8 52.2,16 49.5,14.5 47.5,13.5 45,12.8 43.5,12.7 42.8,14.5 42.7,16.5 41.2,19 39.5,21.5 39,23 37.5,25 36,27.5 35,28.2 34.9,29.5 34.4,28 33.6,28.4 32.6,29.9 32.3,31.3 34.2,31.3 34.9,32.8 35.5,33.9 35.9,35.3 36.1,36.5 35,36.7 33.5,36.1 32,36.5 30.5,36.8 29.5,36.2 28,36.7 27.3,37.1 26.4,38.3 26.7,39.5 26.2,40.2 26.1,40.9 24.5,40.7 23.5,40 22.6,40.3 23.2,39 24,38 23.2,37.5 23,36.5 22.2,36.6 21.7,37 21.1,38.2 20.7,39 20,39.8 19.4,41 19.5,42 18.5,42.5 17,43.1 15.5,43.9 14.8,44.8 14.2,45.2 13.7,45.4 12.3,45.3 12.4,44.2 13.6,43.3 14.5,42.2 15.9,41.9 16,41.2 18.5,40.2 17.2,40.4 16.6,39.7 17,39 16.5,38.4 15.7,37.95 15.9,38.7 15.6,40 14.6,40.5 14,40.8 13,41.2 12.3,41.8 11.1,42.4 10.5,43.2 10.2,43.9 8.8,44.4 7.6,43.8 6.6,43.2 5.2,43.3 4.2,43.4 3.1,43 3.2,41.9 2.2,41.3 0.8,40.8 0.1,39.6 -0.3,38.8 -0.7,37.6 -2.1,36.8 -4.4,36.7 -5.3,36.1 -6.3,36.8 -7.4,37.2
L 32.6,29.9 32.3,31.3 30,31.3 25,31.7 20,32.3 19,30.3 15.5,32.3 11,33.2 10.3,34.2 10.8,36.8 9.8,37.3 8,36.9 5,36.8 2,36.6 -1.5,35.3 -2.5,35.2 -5.3,35.8 -6.5,34 -9.5,31 -10,29 -13,27.5 -15,24 -17,21 -16.5,19 -16,16.5 -17.5,14.7 -16.7,13.3 -15,11 -13.7,9.5 -12,7.5 -9,4.8 -7.5,4.4 -4,5.2 -2,4.8 1,6 3,6.4 4.5,6.3 6,4.3 8.5,4.5 9.5,3.8 9.8,2 9.3,0 8.8,-1 10,-3 11.8,-5 12.3,-6 13.5,-10 13.5,-12.5 12,-17 11.8,-18 14.5,-22.5 15,-26.5 16.5,-28.6 18,-32 18.5,-34.3 20,-34.8 22.5,-34 25.5,-34 27,-33.5 30,-31 32.5,-28.5 32.8,-26 35,-24 35.5,-22 35,-20 36.5,-19 34.8,-19.8 40.5,-15.5 40.5,-12 39.5,-8 39.2,-5 41,-2 42.5,0 44,2 47.5,5.5 49.5,8 51.2,10.5 51.3,11.8 49,11.2 44,10.4 43,12 42.5,13 41,15 39,17 37.5,19.5 36.8,22 35.5,24 34,27 33,28.3
L 49.3,-12 50.5,-15.5 49.5,-17.5 47.5,-24.5 45.2,-25.5 43.5,-23 44.3,-20 44,-17 46.5,-15.5 48,-13.5
L -73,78.5 -62,82 -35,83.5 -20,82 -18,77 -20,74.5 -21.5,70.5 -26,68.5 -32,68 -39,65.5 -42,61.5 -44,60 -48,61 -51,64 -53.5,67 -54,70 -58,75.5 -67,76.5
L -90,73 -80,73.7 -72,71.5 -67,69 -62,66.5 -65,63 -68,62 -72,63.5 -77.5,64.5 -72,67 -74,68.5 -80,69.7 -85,70
L -118,72 -105,73 -100,70.5 -105,68.8 -115,69 -118,70.5
L -90,76.5 -80,76.5 -62,82.5 -80,83 -90,81 -92,78.5
L -24,65.5 -22,66.5 -16,66.5 -13.5,65 -18,63.4 -22.5,63.8
L -5,50 1.3,51.2 1.7,52.7 0,53.5 -1.5,55 -2.5,56 -2,57.6 -4,57.7 -3.2,58.6 -5,58.6 -6,57 -5.5,56 -4.8,55.5 -3.5,54.8 -3,53.5 -4.5,53.2 -4.2,52 -5.2,51.8 -3,51.3 -4.5,50.5
L -6,52 -6,54 -7.5,55.2 -10,54 -10,52 -8,51.6
L 79.8,9.6 81.8,7.5 81.2,6 80,6 79.8,8
L 130.9,34 132.5,35.5 135.5,35.7 137,37.3 139.5,38.5 140,40.5 141.5,41.3 142,39.5 141,38 140.5,36 140.8,35.2 139.8,35 138,34.6 136.8,34.3 135.2,33.5 135.5,34.6 133,34.4 131,33.9
L 140,42 141.2,45.3 145.3,43.4 143.5,42 141,42.5
L 130,33.5 131.8,33.2 131.5,31.2 130.6,31 129.8,32.5
L 121,25.2 121.8,24.5 120.8,22 120.1,23.2
L 108.7,19.5 110.5,20.1 111,19.5 109.5,18.2
L 120,18.5 122.2,18.5 122,16 121.6,14.2 124,13 120.6,14.5 120,16
L 122,7 124,8.5 126.5,7.5 126,6.5 125,5.8 124,6.5 123,7
L 109,1.5 110.5,2 113,3.2 115.5,5 117,7 119,5.2 118,4 117.7,1 116.5,-1.5 116,-3.5 114,-4 111,-3 110.2,-1.9 109,-0.5
L 95.3,5.6 98,4 100.5,2 103.5,-0.5 106,-3 105.8,-5.8 104.5,-5.8 102,-4 100.3,-1.5 98.5,1.5 96,3.5
L 105.2,-6.8 108,-6.3 110.5,-6.8 113,-6.8 114.5,-7.8 111,-8.2 106,-7.5
L 119,-3.5 119.5,0 121,1 125,1.5 123,-1 121.5,-2 122.5,-4.5 121,-4 120.4,-5.6
L 131,-1 134,-0.8 138,-1.7 141,-2.7 145,-4.5 147.5,-6 147.5,-8 150.5,-10.5 148,-10 144,-7.8 141,-9 138,-8.3 137.5,-5 133,-4 132,-2.5
L 113.5,-22 114,-26 115,-30 115,-34 118,-35 123,-34 126,-32.3 131,-31.5 134,-32.7 136,-35 138,-34.5 138,-32 140,-36.5 140,-38 144,-38.3 146.5,-39 150,-37.5 151,-34 153,-31 153.5,-28 153,-25 150.5,-22.5 148.5,-20.2 146,-18.8 145.5,-15 143.5,-14 142.5,-10.7 141.5,-13 141.5,-16.5 139.5,-17.5 136,-15.5 135.5,-14.8 136.8,-12 132.5,-11.3 130,-13 129,-15 126,-14 123,-17 121.5,-19.5 119,-20 116,-20.7
L 144.7,-40.7 148.3,-40.9 148,-43 146,-43.6 145,-42.2
L 172.7,-34.4 175,-37 178.5,-37.7 177,-39.5 175.5,-41.5 174.8,-41.2 173.8,-39.3 174.5,-37.5
L 172.7,-40.5 174.3,-41.5 173,-43.5 171,-44.5 169,-46.6 166.5,-46 168,-44 170.8,-42.8
L -84.9,21.9 -82,23.1 -77,21.9 -74.2,20.3 -77.5,19.9 -80,21.7 -82.5,22.2
L -74.4,18.4 -72.8,19.9 -70,19.7 -68.4,18.6 -70,18.2 -71.5,17.8
L 51.5,71.5 57,70.6 68,76.5 60,76.5 54,73.5
L 142,46 143.5,49 143,53.5 142.2,54 142,50
L 12.4,38 15.6,38.2 15.1,36.7 12.5,37.6
L 8.2,39 8.3,41 9.6,41.1 9.7,39.2
L 8.6,41.9 9.5,43 9.4,41.4
L 23.5,35.3 26.3,35.2 24,35
L 32.3,35.1 34.5,35.6 33,34.6
L -59.3,47.6 -56,51.6 -53.5,49.5 -52.7,47.5 -55.5,46.9
L 11,78.5 16,80.2 26,80.2 22,77.5 15,77
L -125,74 -117,75 -116,72.5 -123,71.5
W 28,41.5 28.7,43.5 30,45.2 31.5,46.6 33.5,46 32.5,45.2 34,44.5 36.5,45.3 38,47 37.5,45 39,44 41.5,42.5 41.7,41.5 38,40.9 35,42 31.5,41.1 29.2,41.2
W 47.5,45.5 49.5,46.5 53,46.8 53.2,45.3 51.2,44.6 50.3,44.5 51,43 52.8,41.8 53,40.5 53.8,39.2 53,37.5 51,36.8 49.2,37.5 49,38.5 49.6,40.3 47.8,42 47.5,43.5 47,44.5
'@

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($id)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# Safe lookup in the dictionaries returned by JavaScriptSerializer (missing key -> $null)
function Get-DictVal($Dict, [string]$Key) {
    try { if ($Dict.ContainsKey($Key)) { return $Dict[$Key] } } catch { }
    return $null
}

# ----- Valve server list -----
# Valve's list sometimes carries a wrong position for a region (e.g. "Datapacket London" far from London).
# If the description names one of these cities but the position is far away, the city's position is used.
$script:CityFix = @(
    @{ Name = 'London';    Lon =  -0.12; Lat = 51.51 },
    @{ Name = 'Amsterdam'; Lon =   4.90; Lat = 52.37 },
    @{ Name = 'Frankfurt'; Lon =   8.68; Lat = 50.11 },
    @{ Name = 'Paris';     Lon =   2.35; Lat = 48.86 },
    @{ Name = 'Madrid';    Lon =  -3.70; Lat = 40.42 },
    @{ Name = 'Stockholm'; Lon =  18.07; Lat = 59.33 },
    @{ Name = 'Warsaw';    Lon =  21.01; Lat = 52.23 },
    @{ Name = 'Vienna';    Lon =  16.37; Lat = 48.21 },
    @{ Name = 'Helsinki';  Lon =  24.94; Lat = 60.17 },
    @{ Name = 'Dubai';     Lon =  55.27; Lat = 25.20 }
)

function Get-GeoDistanceKm([double]$Lon1, [double]$Lat1, [double]$Lon2, [double]$Lat2) {
    $r = 6371.0
    $d2r = [Math]::PI / 180.0
    $dLat = ($Lat2 - $Lat1) * $d2r
    $dLon = ($Lon2 - $Lon1) * $d2r
    $a = [Math]::Pow([Math]::Sin($dLat / 2), 2) + [Math]::Cos($Lat1 * $d2r) * [Math]::Cos($Lat2 * $d2r) * [Math]::Pow([Math]::Sin($dLon / 2), 2)
    return 2 * $r * [Math]::Asin([Math]::Min(1.0, [Math]::Sqrt($a)))
}

function Read-SdrPops([string]$Json) {
    Add-Type -AssemblyName System.Web.Extensions
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = [int]::MaxValue
    $cfg = $ser.DeserializeObject($Json)
    $popsNode = Get-DictVal $cfg 'pops'
    if (-not $popsNode) { throw 'The server list has no "pops" section.' }

    $list = New-Object System.Collections.ArrayList
    foreach ($key in @($popsNode.Keys)) {
        $id = ([string]$key).ToLowerInvariant()
        if ($id -notmatch '^[a-z0-9]{2,12}$') { continue }
        $node = $popsNode[$key]

        $ips = New-Object System.Collections.ArrayList
        foreach ($relay in @(Get-DictVal $node 'relays')) {
            $ipText = [string](Get-DictVal $relay 'ipv4')
            $addr = $null
            if ($ipText -and [System.Net.IPAddress]::TryParse($ipText, [ref]$addr) -and $addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                $s = $addr.ToString()
                if (-not $ips.Contains($s)) { [void]$ips.Add($s) }
            }
        }
        if ($ips.Count -eq 0) { continue }

        $desc = [string](Get-DictVal $node 'desc')
        if (-not $desc) { $desc = $id.ToUpperInvariant() }

        # geo is [longitude, latitude]; swap if it is obviously the other way round
        $lon = $null
        $lat = $null
        $geo = @(Get-DictVal $node 'geo')
        if ($geo.Count -ge 2 -and $null -ne $geo[0] -and $null -ne $geo[1]) {
            $a = [double]$geo[0]
            $b = [double]$geo[1]
            if ([Math]::Abs($b) -gt 90 -and [Math]::Abs($a) -le 90) { $t = $a; $a = $b; $b = $t }
            if ([Math]::Abs($a) -le 180 -and [Math]::Abs($b) -le 90) { $lon = $a; $lat = $b }
        }

        foreach ($c in $script:CityFix) {
            if ($desc -match ('\b' + $c.Name + '\b')) {
                if ($null -eq $lon -or (Get-GeoDistanceKm $lon $lat $c.Lon $c.Lat) -gt 1500) {
                    Write-Log "Region $id ($desc): position ($lon, $lat) is far from $($c.Name); using the city position." 'Debug'
                    $lon = $c.Lon
                    $lat = $c.Lat
                }
                break
            }
        }

        [void]$list.Add([pscustomobject]@{
            Id      = $id
            Desc    = $desc
            Lon     = $lon
            Lat     = $lat
            Ips     = [string[]]@($ips)
            Blocked = $false
            Stale   = $false
            Want    = $false
            Ping    = $null
            PX      = -1000.0
            PY      = -1000.0
        })
    }
    if ($list.Count -eq 0) { throw 'The server list contained no usable relay addresses.' }
    return $list
}

function Load-SdrConfig([bool]$Force) {
    $fresh = $false
    if ((-not $Force) -and (Test-Path $script:SdrCache)) {
        $fresh = (((Get-Date) - (Get-Item $script:SdrCache).LastWriteTime).TotalHours -lt 12)
    }
    $pops = $null
    $source = ''
    if (-not $fresh) {
        $tmp = $script:SdrCache + '.download'
        try {
            try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
            Invoke-WebRequest -Uri $script:SdrUrl -OutFile $tmp -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            $pops = @(Read-SdrPops ([System.IO.File]::ReadAllText($tmp)))
            Move-Item -Path $tmp -Destination $script:SdrCache -Force
            $source = 'downloaded from Valve just now'
        } catch {
            Write-Log "SDR server list download failed: $($_.Exception.Message)"
            $pops = $null
        } finally {
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        }
    }
    if ((-not $pops) -and (Test-Path $script:SdrCache)) {
        $pops = @(Read-SdrPops ([System.IO.File]::ReadAllText($script:SdrCache)))
        $source = 'saved copy from ' + (Get-Item $script:SdrCache).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
    }
    if (-not $pops) { throw 'Could not download the CS2 server list from Valve and there is no saved copy yet. Check your internet connection and try again.' }
    return @{ Pops = $pops; Source = $source }
}

# ----- Windows Firewall -----
function Convert-IpToLong([string]$Ip) {
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([long]$b[0] * 16777216 + [long]$b[1] * 65536 + [long]$b[2] * 256 + [long]$b[3])
}

# One entry of a firewall rule's RemoteAddresses ("1.2.3.4", "1.2.3.4/255.255.255.255", "1.2.3.0/24",
# "1.2.3.4-1.2.3.9") as a [start, end] pair of numbers, or $null when it is not an IPv4 address/range.
# Windows merges neighbouring addresses of a rule into ranges, so the rule can look different from what was created.
function Convert-FirewallAddressToRange([string]$Text) {
    $t = $Text.Trim()
    if (-not $t) { return $null }
    try {
        if ($t.Contains('-')) {
            $parts = $t.Split('-')
            return @((Convert-IpToLong $parts[0].Trim()), (Convert-IpToLong $parts[1].Trim()))
        }
        if ($t.Contains('/')) {
            $parts = $t.Split('/')
            $base = Convert-IpToLong $parts[0].Trim()
            $m = $parts[1].Trim()
            if ($m.Contains('.')) { $size = 4294967296 - (Convert-IpToLong $m) }
            else { $size = [long][Math]::Pow(2, (32 - [int]$m)) }
            if ($size -lt 1) { $size = 1 }
            $start = $base - ($base % $size)
            return @($start, ($start + $size - 1))
        }
        $n = Convert-IpToLong $t
        return @($n, $n)
    } catch { return $null }
}

# Reads (without administrator rights) which regions currently have block rules
function Read-FirewallRuleState {
    $state = @{}
    try {
        $fw = New-Object -ComObject HNetCfg.FwPolicy2
        foreach ($r in $fw.Rules) {
            try {
                $n = [string]$r.Name
                if ($n -match '^CS2RegionPicker_([a-z0-9]+)_(tcp|udp)_out$') {
                    $id = $Matches[1].ToLowerInvariant()
                    if (-not $state.ContainsKey($id)) {
                        $state[$id] = @{ Enabled = $false; Ips = (New-Object 'System.Collections.Generic.HashSet[string]'); Ranges = (New-Object System.Collections.ArrayList) }
                    }
                    # Direction 2 = outbound, Action 0 = block
                    if ($r.Enabled -and ([int]$r.Direction -eq 2) -and ([int]$r.Action -eq 0)) {
                        $state[$id].Enabled = $true
                        foreach ($a in ([string]$r.RemoteAddresses).Split(',')) {
                            $ip = $a.Trim()
                            $rng = Convert-FirewallAddressToRange $ip
                            if ($rng) { [void]$state[$id].Ranges.Add($rng) }
                            $slash = $ip.IndexOf('/')
                            if ($slash -gt 0) { $ip = $ip.Substring(0, $slash) }
                            if ($ip) { [void]$state[$id].Ips.Add($ip) }
                        }
                    }
                }
            } catch { }
        }
    } catch { Write-Log "Firewall rule read failed: $($_.Exception.Message)" }
    return $state
}

function Update-RegionRuleState {
    $rg = $script:Rg
    $state = Read-FirewallRuleState
    $known = @{}
    foreach ($p in @($rg.Pops)) {
        $known[$p.Id] = $true
        $p.Blocked = $false
        $p.Stale = $false
        if ($state.ContainsKey($p.Id) -and $state[$p.Id].Enabled) {
            $p.Blocked = $true
            # Stale only when one of the region's current addresses is not covered by the rule
            # (the rule may list ranges, so a plain list comparison would wrongly report a difference)
            $missing = @()
            foreach ($ip in $p.Ips) {
                $n = Convert-IpToLong $ip
                $hit = $false
                foreach ($r in $state[$p.Id].Ranges) { if ($n -ge $r[0] -and $n -le $r[1]) { $hit = $true; break } }
                if (-not $hit) { $missing += $ip }
            }
            $p.Stale = ($missing.Count -gt 0)
            if ($p.Stale) { Write-Log "Region $($p.Id): firewall rule does not cover $($missing -join ', ')." 'Debug' }
        }
    }
    $rg.Orphans = @($state.Keys | Where-Object { -not $known.ContainsKey($_) }).Count
}

# Creating/removing firewall rules needs administrator rights: run just that step elevated (UAC prompt)
function Invoke-RegionFirewallChanges($ToBlock, $ToUnblock, [bool]$ClearAll) {
    $resFile = Join-Path $script:AppDir 'region_apply_result.txt'
    $ps1 = Join-Path $script:AppDir 'region_apply.ps1'
    Remove-Item $resFile -Force -ErrorAction SilentlyContinue
    $resQ = $resFile.Replace("'", "''")

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('$ErrorActionPreference = ''Stop''')
    [void]$sb.AppendLine('try {')
    if ($ClearAll) {
        [void]$sb.AppendLine("  Get-NetFirewallRule -DisplayName 'CS2RegionPicker_*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule")
    }
    foreach ($p in @($ToUnblock)) {
        [void]$sb.AppendLine(("  Get-NetFirewallRule -DisplayName 'CS2RegionPicker_{0}_*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule" -f $p.Id))
    }
    foreach ($p in @($ToBlock)) {
        [void]$sb.AppendLine(("  Get-NetFirewallRule -DisplayName 'CS2RegionPicker_{0}_*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule" -f $p.Id))
        $addr = (@($p.Ips) | ForEach-Object { "'" + $_ + "'" }) -join ','
        $descText = ('CS2 server region blocked: ' + $p.Desc) -replace '[^A-Za-z0-9 :,()\-]', ''
        foreach ($proto in @('tcp', 'udp')) {
            [void]$sb.AppendLine(("  New-NetFirewallRule -DisplayName 'CS2RegionPicker_{0}_{1}_out' -Description '{4}' -Direction Outbound -Action Block -Protocol {2} -RemoteAddress {3} -Profile Any -Enabled True | Out-Null" -f $p.Id, $proto, $proto.ToUpperInvariant(), $addr, $descText))
        }
    }
    [void]$sb.AppendLine("  Set-Content -Path '$resQ' -Value 'OK'")
    [void]$sb.AppendLine('} catch {')
    [void]$sb.AppendLine("  Set-Content -Path '$resQ' -Value ('ERROR: ' + `$_.Exception.Message)")
    [void]$sb.AppendLine('  exit 1')
    [void]$sb.AppendLine('}')
    Set-Content -Path $ps1 -Value $sb.ToString() -Encoding UTF8

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $sp = @{
        FilePath     = $psExe
        ArgumentList = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $ps1)
        Wait         = $true
        PassThru     = $true
        WindowStyle  = 'Hidden'
    }
    if (-not (Test-IsAdmin)) { $sp['Verb'] = 'RunAs' }

    $proc = $null
    try {
        $proc = Start-Process @sp
    } catch {
        Remove-Item $ps1 -Force -ErrorAction SilentlyContinue
        return @{ Ok = $false; Message = "The firewall step could not be started, so no changes were made.`n`n$($_.Exception.Message)" }
    }

    $out = ''
    if (Test-Path $resFile) { $out = ([System.IO.File]::ReadAllText($resFile)).Trim() }
    Remove-Item $ps1 -Force -ErrorAction SilentlyContinue
    Remove-Item $resFile -Force -ErrorAction SilentlyContinue
    if ($out -eq 'OK' -and $proc.ExitCode -eq 0) { return @{ Ok = $true; Message = '' } }
    if (-not $out) { $out = "The firewall step ended unexpectedly (exit code $($proc.ExitCode))." }
    return @{ Ok = $false; Message = $out }
}

# ----- World map drawing -----
function Initialize-MapGeometry {
    if ($script:MapPolys) { return }
    $polys = New-Object System.Collections.ArrayList
    foreach ($line in ($script:MapData -split "`r?`n")) {
        $line = $line.Trim()
        if ($line.Length -lt 3) { continue }
        $parts = $line.Substring(2).Split(' ')
        $lon = New-Object 'double[]' $parts.Count
        $lat = New-Object 'double[]' $parts.Count
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $xy = $parts[$i].Split(',')
            $lon[$i] = [double]$xy[0]
            $lat[$i] = [double]$xy[1]
        }
        [void]$polys.Add(@{ Kind = $line.Substring(0, 1); Lon = $lon; Lat = $lat })
    }
    $script:MapPolys = $polys
}

# The map shows longitudes -180..180 and latitudes 82..-58 (Antarctica is cropped)
function Build-RegionBaseMap([int]$W, [int]$H) {
    $rg = $script:Rg
    Initialize-MapGeometry
    if ($rg.BaseBmp) { $rg.BaseBmp.Dispose(); $rg.BaseBmp = $null }
    $s = [Math]::Min($W / 360.0, $H / 140.0)
    $rg.Scale = $s
    $rg.OX = ($W - 360.0 * $s) / 2.0
    $rg.OY = ($H - 140.0 * $s) / 2.0

    $bmp = New-Object System.Drawing.Bitmap($W, $H)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $ocean = [System.Drawing.Color]::FromArgb(207, 224, 238)
    $g.Clear($ocean)

    $gridPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(188, 208, 224), 1)
    for ($lo = -150; $lo -le 150; $lo += 30) {
        $x = [single]($rg.OX + ($lo + 180.0) * $s)
        $g.DrawLine($gridPen, $x, [single]$rg.OY, $x, [single]($rg.OY + 140.0 * $s))
    }
    foreach ($la in @(60, 30, 0, -30)) {
        $y = [single]($rg.OY + (82.0 - $la) * $s)
        $g.DrawLine($gridPen, [single]$rg.OX, $y, [single]($rg.OX + 360.0 * $s), $y)
    }

    $landBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(240, 241, 233))
    $waterBrush = New-Object System.Drawing.SolidBrush($ocean)
    $edgePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(140, 158, 146), 1)
    foreach ($poly in $script:MapPolys) {
        $n = $poly.Lon.Length
        $pts = New-Object 'System.Drawing.PointF[]' $n
        for ($i = 0; $i -lt $n; $i++) {
            $pts[$i] = [System.Drawing.PointF]::new([single]($rg.OX + ($poly.Lon[$i] + 180.0) * $s), [single]($rg.OY + (82.0 - $poly.Lat[$i]) * $s))
        }
        if ($poly.Kind -eq 'W') { $g.FillPolygon($waterBrush, $pts) } else { $g.FillPolygon($landBrush, $pts) }
        $g.DrawPolygon($edgePen, $pts)
    }
    $gridPen.Dispose(); $landBrush.Dispose(); $waterBrush.Dispose(); $edgePen.Dispose(); $g.Dispose()
    $rg.BaseBmp = $bmp
}

# Pixel position of every marker; markers of the same city are fanned out so each stays clickable
function Update-RegionMarkerPositions {
    $rg = $script:Rg
    $groups = @{}
    foreach ($p in @($rg.Pops)) {
        if ($null -eq $p.Lon) { $p.PX = -1000.0; $p.PY = -1000.0; continue }
        $x = $rg.OX + ($p.Lon + 180.0) * $rg.Scale
        $y = $rg.OY + (82.0 - $p.Lat) * $rg.Scale
        $p.PX = $x
        $p.PY = $y
        $key = '{0}_{1}' -f [int][Math]::Floor($x / 10.0), [int][Math]::Floor($y / 10.0)
        if (-not $groups.ContainsKey($key)) { $groups[$key] = New-Object System.Collections.ArrayList }
        [void]$groups[$key].Add($p)
    }
    foreach ($key in @($groups.Keys)) {
        $grp = $groups[$key]
        if ($grp.Count -lt 2) { continue }
        $cx = 0.0
        $cy = 0.0
        foreach ($p in $grp) { $cx += $p.PX; $cy += $p.PY }
        $cx = $cx / $grp.Count
        $cy = $cy / $grp.Count
        $r = 3.5 + 1.8 * $grp.Count
        for ($i = 0; $i -lt $grp.Count; $i++) {
            $a = (2.0 * [Math]::PI * $i / $grp.Count) - ([Math]::PI / 2.0)
            $grp[$i].PX = $cx + $r * [Math]::Cos($a)
            $grp[$i].PY = $cy + $r * [Math]::Sin($a)
        }
    }
}

function Get-RegionPingBrush($p) {
    $b = $script:Rg.Br
    if ($null -eq $p.Ping -or $p.Ping -lt 0) { return $b.Grey }
    if ($p.Ping -le 50) { return $b.Green }
    if ($p.Ping -le 100) { return $b.Gold }
    return $b.Orange
}

function Get-RegionPingText($p) {
    if ($null -eq $p.Ping) { return '...' }
    if ($p.Ping -lt 0) { return 'No reply' }
    return ('{0} ms' -f $p.Ping)
}

function Get-RegionStatusText($p) {
    if ($p.Want -and -not $p.Blocked) { return 'Will block' }
    if ((-not $p.Want) -and $p.Blocked) { return 'Will unblock' }
    if ($p.Want -and $p.Stale) { return 'Blocked (refresh IPs)' }
    if ($p.Blocked) { return 'Blocked' }
    return 'Allowed'
}

function Paint-RegionMap($g) {
    $rg = $script:Rg
    if (-not $rg) { return }
    $W = $rg.Map.ClientSize.Width
    $H = $rg.Map.ClientSize.Height
    if ($W -lt 60 -or $H -lt 60) { return }
    if ((-not $rg.BaseBmp) -or $rg.BaseW -ne $W -or $rg.BaseH -ne $H) {
        Build-RegionBaseMap $W $H
        $rg.BaseW = $W
        $rg.BaseH = $H
    }
    $g.DrawImageUnscaled($rg.BaseBmp, 0, 0)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

    $pops = @($rg.Pops)
    if ($pops.Count -eq 0) {
        $g.DrawString($rg.MapMessage, $rg.FontBold, $rg.Br.Text, 14.0, 12.0)
        return
    }
    Update-RegionMarkerPositions
    $showPing = $rg.ChkPing.Checked

    foreach ($p in $pops) {
        if ($null -eq $p.Lon) { continue }
        $x = [single]$p.PX
        $y = [single]$p.PY
        $pending = ($p.Want -ne $p.Blocked) -or ($p.Want -and $p.Stale)
        $fill = if ($p.Want) { $rg.Br.Red } else { Get-RegionPingBrush $p }
        $g.FillEllipse($fill, [single]($x - 6), [single]($y - 6), [single]12, [single]12)
        $g.DrawEllipse($(if ($pending) { $rg.Pn.Pending } else { $rg.Pn.Edge }), [single]($x - 6), [single]($y - 6), [single]12, [single]12)
        if ($p.Want) {
            $g.DrawLine($rg.Pn.White, [single]($x - 3), [single]($y - 3), [single]($x + 3), [single]($y + 3))
            $g.DrawLine($rg.Pn.White, [single]($x - 3), [single]($y + 3), [single]($x + 3), [single]($y - 3))
        }
        if ($p.Id -eq $rg.Selected) { $g.DrawEllipse($rg.Pn.Select, [single]($x - 10), [single]($y - 10), [single]20, [single]20) }
        if ($p.Id -eq $rg.Hover) { $g.DrawEllipse($rg.Pn.Hover, [single]($x - 9), [single]($y - 9), [single]18, [single]18) }
    }

    if ($showPing) {
        foreach ($p in $pops) {
            if ($null -eq $p.Lon -or $null -eq $p.Ping -or $p.Ping -lt 0) { continue }
            $t = [string]$p.Ping
            $tx = [single]($p.PX + 7)
            $ty = [single]($p.PY - 14)
            $g.DrawString($t, $rg.Font, $rg.Br.Halo, [single]($tx + 1), [single]($ty + 1))
            $g.DrawString($t, $rg.Font, $rg.Br.Halo, [single]($tx - 1), [single]($ty - 1))
            $g.DrawString($t, $rg.Font, $rg.Br.Text, $tx, $ty)
        }
    }

    # Legend
    $lx = 8.0
    $ly = [double]($H - 26)
    $g.FillRectangle($rg.Br.Legend, [single]$lx, [single]$ly, [single]468, [single]20)
    $items = @(
        @{ B = $rg.Br.Green;  T = '50 ms or less' },
        @{ B = $rg.Br.Gold;   T = 'up to 100 ms' },
        @{ B = $rg.Br.Orange; T = 'over 100 ms' },
        @{ B = $rg.Br.Grey;   T = 'no data' },
        @{ B = $rg.Br.Red;    T = 'blocked' }
    )
    $cx = $lx + 8
    foreach ($it in $items) {
        $g.FillEllipse($it.B, [single]$cx, [single]($ly + 5), [single]10, [single]10)
        $g.DrawString($it.T, $rg.Font, $rg.Br.Text, [single]($cx + 13), [single]($ly + 3))
        $cx += 20 + ($it.T.Length * 5.6)
    }
}

function Find-RegionPopAt([int]$X, [int]$Y) {
    $rg = $script:Rg
    $best = $null
    $bestD = 121.0   # 11 px radius
    foreach ($p in @($rg.Pops)) {
        if ($null -eq $p.Lon) { continue }
        $dx = $p.PX - $X
        $dy = $p.PY - $Y
        $d = $dx * $dx + $dy * $dy
        if ($d -lt $bestD) { $bestD = $d; $best = $p }
    }
    return $best
}

function Get-RegionTipText($p) {
    return ("{0}  [{1}]`nPing: {2}`nStatus: {3}`nRelay addresses: {4}`n(click to block / unblock)" -f $p.Desc, $p.Id, (Get-RegionPingText $p), (Get-RegionStatusText $p), $p.Ips.Count)
}

# ----- Region list + status -----
function Get-SortedRegionPops {
    $rg = $script:Rg
    $desc = (-not $rg.SortAsc)
    switch ($rg.SortCol) {
        1 { $key = { $_.Id } }
        2 { $key = { if ($null -eq $_.Ping -or $_.Ping -lt 0) { 99999 } else { $_.Ping } } }
        3 { $key = { if ($_.Want) { 0 } else { 1 } } }
        default { $key = { $_.Desc } }
    }
    return @($rg.Pops | Sort-Object -Property $key -Descending:$desc)
}

function Set-RegionItemTexts($item, $p) {
    $item.SubItems[0].Text = [string]$p.Desc
    $item.SubItems[1].Text = [string]$p.Id
    $item.SubItems[2].Text = (Get-RegionPingText $p)
    $item.SubItems[3].Text = (Get-RegionStatusText $p)
    $item.ForeColor = $(if ($p.Want) { [System.Drawing.Color]::FromArgb(176, 28, 40) } else { [System.Drawing.SystemColors]::WindowText })
}

function Rebuild-RegionList {
    $rg = $script:Rg
    $rg.SuppressCheck = $true
    $rg.List.BeginUpdate()
    $rg.List.Items.Clear()
    $rg.ItemById = @{}
    foreach ($p in @(Get-SortedRegionPops)) {
        $item = New-Object System.Windows.Forms.ListViewItem([string]$p.Desc)
        for ($i = 0; $i -lt 3; $i++) { [void]$item.SubItems.Add('') }
        $item.Tag = [string]$p.Id
        Set-RegionItemTexts $item $p
        [void]$rg.List.Items.Add($item)
        $item.Checked = [bool]$p.Want
        $rg.ItemById[$p.Id] = $item
    }
    $rg.List.EndUpdate()
    $rg.SuppressCheck = $false
}

function Update-RegionStatus {
    $rg = $script:Rg
    $pending = @($rg.Pops | Where-Object { ($_.Want -ne $_.Blocked) -or ($_.Want -and $_.Stale) }).Count
    $blocked = @($rg.Pops | Where-Object { $_.Blocked }).Count
    $text = ('{0} region(s) currently blocked   |   {1} pending change(s)' -f $blocked, $pending)
    if ($rg.ClearAll) { $text += '   |   all existing CS2RegionPicker rules will be removed' }
    $rg.Status.Text = $text
    $rg.BtnApply.Enabled = (($pending -gt 0) -or [bool]$rg.ClearAll)
    $rg.BtnApply.Text = $(if ($pending -gt 0) { "Apply changes ($pending)" } else { 'Apply changes' })
    $info = 'Server list: ' + $rg.Source + '   |   ' + @($rg.Pops).Count + ' regions'
    if ($rg.Orphans -gt 0) { $info += '   |   ' + $rg.Orphans + ' older rule set(s) for regions Valve no longer lists (use Unblock all to remove)' }
    $rg.Info.Text = $info
}

function Refresh-RegionUi {
    $rg = $script:Rg
    Rebuild-RegionList
    $rg.Map.Invalidate()
    Update-RegionStatus
}

function Toggle-RegionPop($p) {
    $rg = $script:Rg
    $p.Want = (-not [bool]$p.Want)
    $item = $rg.ItemById[$p.Id]
    if ($item) {
        $rg.SuppressCheck = $true
        $item.Checked = [bool]$p.Want
        Set-RegionItemTexts $item $p
        $rg.SuppressCheck = $false
    }
    $rg.Map.Invalidate()
    Update-RegionStatus
}

# ----- Pings (ICMP to a few relay addresses per region, best reply wins) -----
function Start-RegionPings {
    $rg = $script:Rg
    $pops = @($rg.Pops)
    if ($pops.Count -eq 0) { return }
    $ids = New-Object 'string[]' $pops.Count
    $jag = New-Object 'string[][]' $pops.Count
    for ($i = 0; $i -lt $pops.Count; $i++) {
        $ids[$i] = [string]$pops[$i].Id
        $jag[$i] = [string[]]@($pops[$i].Ips)
        $pops[$i].Ping = $null
    }
    foreach ($item in @($rg.List.Items)) { $item.SubItems[2].Text = '...' }
    [RegionPinger]::Start($ids, $jag)
    $rg.PingTimer.Start()
    $rg.BtnPing.Enabled = $false
    $rg.Status.Text = 'Measuring ping to every region...'
}

function Update-RegionPings {
    $rg = $script:Rg
    $res = [RegionPinger]::Results
    $changed = $false
    foreach ($p in @($rg.Pops)) {
        if ($null -ne $p.Ping) { continue }
        $v = 0
        if ($res.TryGetValue([string]$p.Id, [ref]$v)) {
            $p.Ping = [int]$v
            $changed = $true
            $item = $rg.ItemById[$p.Id]
            if ($item) { $item.SubItems[2].Text = (Get-RegionPingText $p) }
        }
    }
    if ($changed) { $rg.Map.Invalidate() }
    if ([RegionPinger]::Pending -le 0) {
        $rg.PingTimer.Stop()
        $rg.BtnPing.Enabled = $true
        if ($rg.SortCol -eq 2) { Rebuild-RegionList }
        Update-RegionStatus
    }
}

function Load-RegionData([bool]$Force) {
    $rg = $script:Rg
    if (-not $rg -or $rg.Form.IsDisposed) { return }
    $rg.Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $rg.Status.Text = 'Loading the CS2 server list...'
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $res = Load-SdrConfig $Force
        $old = @{}
        foreach ($p in @($rg.Pops)) { $old[$p.Id] = $p }
        $rg.Pops = @($res.Pops)
        $rg.Source = $res.Source
        Update-RegionRuleState
        foreach ($p in $rg.Pops) {
            if ($old.ContainsKey($p.Id)) { $p.Want = $old[$p.Id].Want } else { $p.Want = $p.Blocked }
        }
        $rg.Hover = ''
        $rg.Selected = ''
        Refresh-RegionUi
        Start-RegionPings
        Write-Log "Region selector: loaded $(@($rg.Pops).Count) regions ($($res.Source))."
    } catch {
        $rg.MapMessage = 'Could not load the server list.'
        $rg.Map.Invalidate()
        $rg.Status.Text = $_.Exception.Message
        Write-Log "Region selector load failed: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show($rg.Form, $_.Exception.Message, 'CS2 Region Selector')
    } finally {
        $rg.Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
}

function Apply-RegionChanges {
    $rg = $script:Rg
    $clear = [bool]$rg.ClearAll
    if ($clear) {
        $toBlock = @($rg.Pops | Where-Object { $_.Want })
    } else {
        $toBlock = @($rg.Pops | Where-Object { $_.Want -and ((-not $_.Blocked) -or $_.Stale) })
    }
    $toUnblock = @($rg.Pops | Where-Object { (-not $_.Want) -and $_.Blocked })
    if ($toBlock.Count -eq 0 -and $toUnblock.Count -eq 0 -and -not $clear) { return }

    $rg.Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $rg.Status.Text = 'Applying firewall changes (approve the administrator prompt if it appears)...'
    $rg.BtnApply.Enabled = $false
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $res = Invoke-RegionFirewallChanges $toBlock $toUnblock $clear
    } finally {
        $rg.Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
    if ($res.Ok) {
        $rg.ClearAll = $false
        Write-Log ("Region selector: blocked [{0}], unblocked [{1}]{2}." -f ((@($toBlock) | ForEach-Object { $_.Id }) -join ','), ((@($toUnblock) | ForEach-Object { $_.Id }) -join ','), $(if ($clear) { ', cleared all old rules first' } else { '' }))
    } else {
        Write-Log "Region selector apply failed: $($res.Message)"
        [void][System.Windows.Forms.MessageBox]::Show($rg.Form, $res.Message, 'CS2 Region Selector')
    }
    Update-RegionRuleState
    Refresh-RegionUi
}

function Show-RegionSelector {
    Write-Log 'Region selector opened.' 'Debug'
    if ($script:Rg -and $script:Rg.Form -and -not $script:Rg.Form.IsDisposed) {
        $script:Rg.Form.WindowState = 'Normal'
        $script:Rg.Form.Activate()
        return
    }
    Initialize-MapGeometry

    $rg = @{}
    $script:Rg = $rg
    $rg.Pops = @()
    $rg.Source = ''
    $rg.Orphans = 0
    $rg.ClearAll = $false
    $rg.Hover = ''
    $rg.Selected = ''
    $rg.SortCol = 0
    $rg.SortAsc = $true
    $rg.SuppressCheck = $false
    $rg.ItemById = @{}
    $rg.BaseBmp = $null
    $rg.BaseW = 0
    $rg.BaseH = 0
    $rg.MapMessage = 'Loading the CS2 server list...'

    $rg.Font = New-Object System.Drawing.Font('Segoe UI', 7.5)
    $rg.FontBold = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $rg.Br = @{
        Green  = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(34, 160, 70))
        Gold   = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(214, 170, 20))
        Orange = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(232, 110, 30))
        Grey   = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(140, 140, 140))
        Red    = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(190, 30, 45))
        Text   = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(30, 34, 40))
        Halo   = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(235, 255, 255, 255))
        Legend = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(220, 255, 255, 255))
    }
    $rg.Pn = @{
        Edge    = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(50, 50, 50), 1)
        Pending = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(30, 100, 230), 3)
        Hover   = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(30, 34, 40), 2)
        Select  = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(150, 60, 200), 2)
        White   = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 2)
    }

    # Shorter map on small screens (e.g. 768 px high laptops) so every control stays visible
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $sh = [int][Math]::Max(0, [Math]::Min(140, 780 + 60 - $wa.Height))

    $f = New-Object System.Windows.Forms.Form
    $rg.Form = $f
    $f.Text = 'CS2 Region Selector'
    $f.ClientSize = New-Object System.Drawing.Size(1024, (780 - $sh))
    $f.MinimumSize = New-Object System.Drawing.Size(820, 640)
    $f.StartPosition = 'CenterScreen'
    $f.Icon = $script:Tray.Icon

    $map = New-Object System.Windows.Forms.Panel
    $rg.Map = $map
    $map.Location = New-Object System.Drawing.Point(12, 12)
    $map.Size = New-Object System.Drawing.Size(1000, (400 - $sh))
    $map.Anchor = 'Top,Left,Right'
    $map.BorderStyle = 'FixedSingle'
    try { $map.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($map, $true, $null) } catch { }

    $rg.Tip = New-Object System.Windows.Forms.ToolTip
    $rg.Tip.InitialDelay = 0

    $info = New-Object System.Windows.Forms.Label
    $rg.Info = $info
    $info.AutoSize = $false
    $info.AutoEllipsis = $true
    $info.TextAlign = 'MiddleLeft'
    $info.ForeColor = [System.Drawing.SystemColors]::GrayText
    $info.Location = New-Object System.Drawing.Point(12, (418 - $sh))
    $info.Size = New-Object System.Drawing.Size(790, 22)
    $info.Anchor = 'Top,Left,Right'

    $chk = New-Object System.Windows.Forms.CheckBox
    $rg.ChkPing = $chk
    $chk.Text = 'Show ping on map'
    $chk.Checked = $true
    $chk.AutoSize = $false
    $chk.Size = New-Object System.Drawing.Size(200, 22)
    $chk.Location = New-Object System.Drawing.Point(812, (418 - $sh))
    $chk.Anchor = 'Top,Right'

    $lst = New-Object System.Windows.Forms.ListView
    $rg.List = $lst
    $lst.View = 'Details'
    $lst.FullRowSelect = $true
    $lst.MultiSelect = $false
    $lst.GridLines = $true
    $lst.CheckBoxes = $true
    $lst.HideSelection = $false
    [void]$lst.Columns.Add('Block / region', 330)
    [void]$lst.Columns.Add('Code', 80)
    [void]$lst.Columns.Add('Ping', 110)
    [void]$lst.Columns.Add('Status', 200)
    $lst.Location = New-Object System.Drawing.Point(12, (444 - $sh))
    $lst.Size = New-Object System.Drawing.Size(1000, 236)
    $lst.Anchor = 'Top,Bottom,Left,Right'

    $btnPing = New-Object System.Windows.Forms.Button
    $rg.BtnPing = $btnPing
    $btnPing.Text = 'Refresh pings'
    $btnPing.Size = New-Object System.Drawing.Size(120, 30)
    $btnPing.Location = New-Object System.Drawing.Point(12, (690 - $sh))
    $btnPing.Anchor = 'Bottom,Left'

    $btnReload = New-Object System.Windows.Forms.Button
    $btnReload.Text = 'Reload server list'
    $btnReload.Size = New-Object System.Drawing.Size(130, 30)
    $btnReload.Location = New-Object System.Drawing.Point(140, (690 - $sh))
    $btnReload.Anchor = 'Bottom,Left'

    $btnClear = New-Object System.Windows.Forms.Button
    $btnClear.Text = 'Unblock all'
    $btnClear.Size = New-Object System.Drawing.Size(100, 30)
    $btnClear.Location = New-Object System.Drawing.Point(278, (690 - $sh))
    $btnClear.Anchor = 'Bottom,Left'

    $btnClosest = New-Object System.Windows.Forms.Button
    $btnClosest.Text = 'Block all but closest'
    $btnClosest.Size = New-Object System.Drawing.Size(160, 30)
    $btnClosest.Location = New-Object System.Drawing.Point(386, (690 - $sh))
    $btnClosest.Anchor = 'Bottom,Left'

    $btnApply = New-Object System.Windows.Forms.Button
    $rg.BtnApply = $btnApply
    $btnApply.Text = 'Apply changes'
    $btnApply.Enabled = $false
    $btnApply.Size = New-Object System.Drawing.Size(160, 30)
    $btnApply.Location = New-Object System.Drawing.Point(742, (690 - $sh))
    $btnApply.Anchor = 'Bottom,Right'

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Size = New-Object System.Drawing.Size(100, 30)
    $btnClose.Location = New-Object System.Drawing.Point(912, (690 - $sh))
    $btnClose.Anchor = 'Bottom,Right'

    $status = New-Object System.Windows.Forms.Label
    $rg.Status = $status
    $status.AutoSize = $false
    $status.AutoEllipsis = $true
    $status.Location = New-Object System.Drawing.Point(12, (730 - $sh))
    $status.Size = New-Object System.Drawing.Size(1000, 20)
    $status.Anchor = 'Bottom,Left,Right'

    $hint = New-Object System.Windows.Forms.Label
    $hint.AutoSize = $false
    $hint.ForeColor = [System.Drawing.SystemColors]::GrayText
    $hint.Text = 'Click a marker (or tick a row) to block that region, then Apply changes. Blocking needs administrator approval and adds Windows Firewall rules named CS2RegionPicker_*.'
    $hint.Location = New-Object System.Drawing.Point(12, (752 - $sh))
    $hint.Size = New-Object System.Drawing.Size(1000, 22)
    $hint.Anchor = 'Bottom,Left,Right'

    $f.Controls.AddRange(@($map, $info, $chk, $lst, $btnPing, $btnReload, $btnClear, $btnClosest, $btnApply, $btnClose, $status, $hint))

    $rg.PingTimer = New-Object System.Windows.Forms.Timer
    $rg.PingTimer.Interval = 400
    $rg.PingTimer.Add_Tick({ try { Update-RegionPings } catch { Write-Log "Region ping update error: $($_.Exception.Message)" } })

    # ----- map events -----
    $map.Add_Paint({
        param($s, $e)
        try { Paint-RegionMap $e.Graphics } catch { Write-Log "Region map paint error: $($_.Exception.Message)" }
    })
    $map.Add_Resize({ if ($script:Rg) { $script:Rg.Map.Invalidate() } })
    $map.Add_MouseMove({
        param($s, $e)
        try {
            $rg = $script:Rg
            if (-not $rg) { return }
            $p = Find-RegionPopAt $e.X $e.Y
            $id = if ($p) { [string]$p.Id } else { '' }
            if ($id -ne $rg.Hover) {
                $rg.Hover = $id
                if ($p) {
                    $rg.Map.Cursor = [System.Windows.Forms.Cursors]::Hand
                    $rg.Tip.Show((Get-RegionTipText $p), $rg.Map, ($e.X + 14), ($e.Y + 14))
                } else {
                    $rg.Map.Cursor = [System.Windows.Forms.Cursors]::Default
                    $rg.Tip.Hide($rg.Map)
                }
                $rg.Map.Invalidate()
            }
        } catch { }
    })
    $map.Add_MouseLeave({
        $rg = $script:Rg
        if ($rg -and $rg.Hover) { $rg.Hover = ''; $rg.Tip.Hide($rg.Map); $rg.Map.Invalidate() }
    })
    $map.Add_MouseClick({
        param($s, $e)
        try {
            if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
            $p = Find-RegionPopAt $e.X $e.Y
            if ($p) {
                $script:Rg.Selected = [string]$p.Id
                Toggle-RegionPop $p
                $item = $script:Rg.ItemById[$p.Id]
                if ($item) { $item.EnsureVisible() }
            }
        } catch { Write-Log "Region map click error: $($_.Exception.Message)" }
    })
    $chk.Add_CheckedChanged({ if ($script:Rg) { $script:Rg.Map.Invalidate() } })

    # ----- list events -----
    $lst.Add_ItemChecked({
        param($s, $e)
        try {
            $rg = $script:Rg
            if (-not $rg -or $rg.SuppressCheck -or -not $e.Item -or -not $e.Item.Tag) { return }
            foreach ($p in @($rg.Pops)) {
                if ($p.Id -eq [string]$e.Item.Tag) {
                    $p.Want = [bool]$e.Item.Checked
                    $rg.SuppressCheck = $true
                    Set-RegionItemTexts $e.Item $p
                    $rg.SuppressCheck = $false
                    break
                }
            }
            $rg.Map.Invalidate()
            Update-RegionStatus
        } catch { Write-Log "Region list check error: $($_.Exception.Message)" }
    })
    $lst.Add_SelectedIndexChanged({
        $rg = $script:Rg
        if (-not $rg) { return }
        if ($rg.List.SelectedItems.Count -gt 0) { $rg.Selected = [string]$rg.List.SelectedItems[0].Tag } else { $rg.Selected = '' }
        $rg.Map.Invalidate()
    })
    $lst.Add_ColumnClick({
        param($s, $e)
        $rg = $script:Rg
        if ($rg.SortCol -eq $e.Column) { $rg.SortAsc = (-not $rg.SortAsc) } else { $rg.SortCol = $e.Column; $rg.SortAsc = $true }
        Rebuild-RegionList
    })

    # ----- buttons -----
    $btnPing.Add_Click({ Start-RegionPings })
    $btnReload.Add_Click({ Load-RegionData $true })
    $btnClear.Add_Click({
        $rg = $script:Rg
        foreach ($p in @($rg.Pops)) { $p.Want = $false }
        $rg.ClearAll = $true
        Refresh-RegionUi
    })
    $btnClosest.Add_Click({
        $rg = $script:Rg
        if ([RegionPinger]::Pending -gt 0) {
            [void][System.Windows.Forms.MessageBox]::Show($rg.Form, 'Pings are still being measured. Wait until they finish (or press Refresh pings) and try again.', 'CS2 Region Selector')
            return
        }
        $best = $null
        foreach ($p in @($rg.Pops)) {
            if ($null -ne $p.Ping -and $p.Ping -ge 0 -and ($null -eq $best -or $p.Ping -lt $best.Ping)) { $best = $p }
        }
        if (-not $best) {
            [void][System.Windows.Forms.MessageBox]::Show($rg.Form, 'No region has answered a ping yet, so the closest one cannot be determined. Try Refresh pings.', 'CS2 Region Selector')
            return
        }
        $others = @($rg.Pops | Where-Object { $_.Id -ne $best.Id }).Count
        $ans = [System.Windows.Forms.MessageBox]::Show($rg.Form,
            "Keep only the closest region and block the other $others?`n`nClosest: $($best.Desc) [$($best.Id)] - $($best.Ping) ms`n`nThis only marks the regions; nothing changes until you press Apply changes. With a single region left, matchmaking may take longer or fail to find a match.",
            'CS2 Region Selector',
            [System.Windows.Forms.MessageBoxButtons]::OKCancel,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -ne [System.Windows.Forms.DialogResult]::OK) { return }
        foreach ($p in @($rg.Pops)) { $p.Want = ($p.Id -ne $best.Id) }
        Write-Log "Region selector: marked all regions except $($best.Id) ($($best.Ping) ms) for blocking (not applied yet)."
        Refresh-RegionUi
    })
    $btnApply.Add_Click({ try { Apply-RegionChanges } catch { Write-Log "Region apply error: $($_.Exception.Message)" } })
    $btnClose.Add_Click({ $script:Rg.Form.Close() })

    $f.Add_FormClosing({
        param($s, $e)
        $rg = $script:Rg
        if (-not $rg -or $script:Exiting) { return }
        $pending = @($rg.Pops | Where-Object { ($_.Want -ne $_.Blocked) -or ($_.Want -and $_.Stale) }).Count
        if ($pending -gt 0 -or $rg.ClearAll) {
            $ans = [System.Windows.Forms.MessageBox]::Show($rg.Form, 'You have region changes that have not been applied. Apply them now?', 'CS2 Region Selector', [System.Windows.Forms.MessageBoxButtons]::YesNoCancel, [System.Windows.Forms.MessageBoxIcon]::Question)
            if ($ans -eq [System.Windows.Forms.DialogResult]::Cancel) { $e.Cancel = $true; return }
            if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
                try { Apply-RegionChanges } catch { }
            }
        }
    })
    $f.Add_FormClosed({
        $rg = $script:Rg
        if (-not $rg) { return }
        try { $rg.PingTimer.Stop(); $rg.PingTimer.Dispose() } catch { }
        try { [RegionPinger]::Cancel() } catch { }
        try { if ($rg.BaseBmp) { $rg.BaseBmp.Dispose() } } catch { }
        try { foreach ($b in $rg.Br.Values) { $b.Dispose() } } catch { }
        try { foreach ($p in $rg.Pn.Values) { $p.Dispose() } } catch { }
        try { $rg.Font.Dispose(); $rg.FontBold.Dispose(); $rg.Tip.Dispose() } catch { }
        $script:Rg = $null
    })
    $f.Add_Shown({ Load-RegionData $false })

    $f.Show()
}

# ---------- Manager window ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = "cs2tility v$($script:AppVersion)"
$form.Size = New-Object System.Drawing.Size(880, 520)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(720, 400)
$form.ShowInTaskbar = $true
$form.Icon = $script:Tray.Icon

# Owner-drawn list so we can show two checkbox columns (Vibrance + Disable Cores)
$list = New-Object System.Windows.Forms.ListView
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $true
$list.GridLines = $true
$list.HideSelection = $false
$list.OwnerDraw = $true
[void]$list.Columns.Add('Vibrance', 70)
[void]$list.Columns.Add('Level', 55)
[void]$list.Columns.Add('Disable Cores', 100)
[void]$list.Columns.Add('Cores Off', 85)
[void]$list.Columns.Add('Priority', 90)
[void]$list.Columns.Add('Process', 130)
[void]$list.Columns.Add('Path', 270)
$list.Location = New-Object System.Drawing.Point(12, 12)
$list.Size = New-Object System.Drawing.Size(840, 300)
$list.Anchor = 'Top,Bottom,Left,Right'
try {
    $list.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($list, $true, $null)
} catch { }

# Per-app vibrance slider (edits every selected app)
$lblSlider = New-Object System.Windows.Forms.Label
$lblSlider.AutoSize = $false
$lblSlider.AutoEllipsis = $true
$lblSlider.TextAlign = 'MiddleLeft'
$lblSlider.Text = 'Vibrance level: select an app'
$lblSlider.Size = New-Object System.Drawing.Size(230, 30)
$lblSlider.Location = New-Object System.Drawing.Point(12, 322)
$lblSlider.Anchor = 'Bottom,Left'

$trk = New-Object System.Windows.Forms.TrackBar
$trk.Minimum = 0
$trk.Maximum = 100
$trk.TickFrequency = 10
$trk.SmallChange = 1
$trk.LargeChange = 10
$trk.Value = 100
$trk.Enabled = $false
$trk.Size = New-Object System.Drawing.Size(520, 40)
$trk.Location = New-Object System.Drawing.Point(245, 318)
$trk.Anchor = 'Bottom,Left,Right'

$lblValue = New-Object System.Windows.Forms.Label
$lblValue.AutoSize = $false
$lblValue.TextAlign = 'MiddleLeft'
$lblValue.Text = ''
$lblValue.Size = New-Object System.Drawing.Size(70, 30)
$lblValue.Location = New-Object System.Drawing.Point(775, 322)
$lblValue.Anchor = 'Bottom,Right'

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = 'Add...'
$btnAdd.Size = New-Object System.Drawing.Size(100, 30)
$btnAdd.Location = New-Object System.Drawing.Point(12, 366)
$btnAdd.Anchor = 'Bottom,Left'

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = 'Remove'
$btnRemove.Size = New-Object System.Drawing.Size(100, 30)
$btnRemove.Location = New-Object System.Drawing.Point(120, 366)
$btnRemove.Anchor = 'Bottom,Left'

$btnEdit = New-Object System.Windows.Forms.Button
$btnEdit.Text = 'Cores / Priority...'
$btnEdit.Size = New-Object System.Drawing.Size(150, 30)
$btnEdit.Location = New-Object System.Drawing.Point(228, 366)
$btnEdit.Anchor = 'Bottom,Left'

$btnRegions = New-Object System.Windows.Forms.Button
$btnRegions.Text = 'CS2 Regions...'
$btnRegions.Size = New-Object System.Drawing.Size(120, 30)
$btnRegions.Location = New-Object System.Drawing.Point(386, 366)
$btnRegions.Anchor = 'Bottom,Left'

$btnSettings = New-Object System.Windows.Forms.Button
$btnSettings.Text = 'Settings...'
$btnSettings.Size = New-Object System.Drawing.Size(100, 30)
$btnSettings.Location = New-Object System.Drawing.Point(514, 366)
$btnSettings.Anchor = 'Bottom,Left'

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = 'Click a checkbox to toggle it. Double-click Level for a slider, or a row for cores and priority.'
$lblHint.ForeColor = [System.Drawing.SystemColors]::GrayText
$lblHint.AutoSize = $false
$lblHint.TextAlign = 'MiddleRight'
$lblHint.Size = New-Object System.Drawing.Size(230, 30)
$lblHint.Location = New-Object System.Drawing.Point(622, 366)
$lblHint.Anchor = 'Bottom,Right'

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.AutoSize = $false
$script:StatusLabel.Size = New-Object System.Drawing.Size(840, 20)
$script:StatusLabel.Location = New-Object System.Drawing.Point(12, 406)
$script:StatusLabel.Anchor = 'Bottom,Left,Right'

# (controls are placed into the sidebar window by Initialize-Shell)

# Debounce: apply + save a moment after the slider stops moving (live preview while the app runs)
$script:SliderTimer = New-Object System.Windows.Forms.Timer
$script:SliderTimer.Interval = 300
$script:SliderTimer.Add_Tick({
    $script:SliderTimer.Stop()
    Write-Log "Vibrance level set to $([int]$trk.Value)% for: $((@($list.SelectedItems | ForEach-Object { [string]$_.Tag })) -join ', ')" 'Debug'
    Save-Config
    try { Check-Apps } catch { Write-Log "Slider apply error: $($_.Exception.Message)" }
})

function Update-SliderState {
    $sel = @($list.SelectedItems)
    $script:SuppressSlider = $true
    try {
        if ($sel.Count -eq 0) {
            $trk.Enabled = $false
            $lblSlider.Text = 'Vibrance level: select an app'
            $lblValue.Text = ''
        } else {
            $first = $sel[0]
            $lvl = 100
            $vOn = $true
            foreach ($a in @($script:Config.Apps)) {
                if (([string]$a.Name) -ieq ([string]$first.Tag)) {
                    $lvl = [int]$a.VibranceLevel
                    $vOn = [bool]$a.Vibrance
                    break
                }
            }
            $trk.Enabled = $true
            $trk.Value = [Math]::Max(0, [Math]::Min(100, $lvl))
            $lblValue.Text = "$($trk.Value)%"
            $who = ([string]$first.Tag) + '.exe'
            if ($sel.Count -gt 1) { $who += " +$($sel.Count - 1) more" }
            if (-not $vOn -and $sel.Count -eq 1) { $who += ' (vibrance off)' }
            $lblSlider.Text = "Vibrance level: $who"
        }
    } finally { $script:SuppressSlider = $false }
}

# Column order: 0 Vibrance (Yes/No), 1 Level, 2 Disable Cores (Yes/No), 3 Cores Off, 4 Priority, 5 Process, 6 Path
function Set-ItemTexts($item, $a) {
    $cores = @($a.DisabledCores | Where-Object { $null -ne $_ })
    $item.SubItems[0].Text = $(if ([bool]$a.Vibrance) { 'Yes' } else { 'No' })
    $item.SubItems[1].Text = ('{0}%' -f [int]$a.VibranceLevel)
    $item.SubItems[2].Text = $(if ([bool]$a.CoresEnabled) { 'Yes' } else { 'No' })
    $item.SubItems[3].Text = (Format-CoreList ([int[]]$cores))
    $item.SubItems[4].Text = ([string]$a.Priority -creplace '([a-z])([A-Z])', '$1 $2')
    $item.SubItems[5].Text = ([string]$a.Name + '.exe')
    $item.SubItems[6].Text = [string]$a.Path
    $item.Tag = [string]$a.Name
}

function Refresh-List {
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($a in @($script:Config.Apps)) {
        $item = New-Object System.Windows.Forms.ListViewItem
        for ($i = 0; $i -lt 6; $i++) { [void]$item.SubItems.Add('') }
        Set-ItemTexts $item $a
        [void]$list.Items.Add($item)
    }
    $list.EndUpdate()
    Update-SliderState
    Update-Tooltip
}

# Dialog: tick = the app may use that core, untick = core disabled. Returns $null if cancelled.
function Show-CoresPriorityDialog([string]$Title, [int[]]$DisabledCores, [string]$Priority, [bool]$Enabled) {
    $coreCount = [Math]::Min([Environment]::ProcessorCount, 64)
    $perRow = if ($coreCount -gt 16) { 8 } else { 4 }
    $cellW = if ($perRow -eq 8) { 70 } else { 84 }
    $rows = [int][Math]::Ceiling($coreCount / $perRow)
    $formW = [Math]::Max(380, (32 + $perRow * $cellW))
    $yChk = 52 + $rows * 26 + 8
    $y0 = $yChk + 32
    $y1 = $y0 + 40

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Cores & Priority - $Title"
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.StartPosition = 'CenterParent'
    $dlg.ClientSize = New-Object System.Drawing.Size($formW, ($y1 + 44))
    $dlg.Icon = $script:Tray.Icon

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.AutoSize = $false
    $lbl.Text = 'Ticked cores are used by the app. Untick the cores it should NOT use (CPU affinity).'
    $lbl.Location = New-Object System.Drawing.Point(16, 10)
    $lbl.Size = New-Object System.Drawing.Size(($formW - 32), 36)
    $dlg.Controls.Add($lbl)

    $boxes = @()
    for ($i = 0; $i -lt $coreCount; $i++) {
        $cb = New-Object System.Windows.Forms.CheckBox
        $cb.Text = "Core $i"
        $cb.AutoSize = $false
        $cb.Size = New-Object System.Drawing.Size(($cellW - 4), 22)
        $cb.Location = New-Object System.Drawing.Point((16 + ($i % $perRow) * $cellW), (52 + [int][Math]::Floor($i / $perRow) * 26))
        $cb.Checked = (@($DisabledCores) -notcontains $i)
        $dlg.Controls.Add($cb)
        $boxes += $cb
    }

    # The toggle behind the "Disable Cores" column: the unticked cores are only disabled while this is ticked
    $chkOn = New-Object System.Windows.Forms.CheckBox
    $chkOn.Text = 'Disable the unticked cores while the app runs'
    $chkOn.AutoSize = $false
    $chkOn.Size = New-Object System.Drawing.Size(($formW - 32), 24)
    $chkOn.Location = New-Object System.Drawing.Point(16, $yChk)
    $chkOn.Checked = ($Enabled -or (@($DisabledCores).Count -eq 0))
    $dlg.Controls.Add($chkOn)

    $lblPrio = New-Object System.Windows.Forms.Label
    $lblPrio.Text = 'Process priority:'
    $lblPrio.AutoSize = $false
    $lblPrio.TextAlign = 'MiddleLeft'
    $lblPrio.Location = New-Object System.Drawing.Point(16, $y0)
    $lblPrio.Size = New-Object System.Drawing.Size(110, 24)
    $dlg.Controls.Add($lblPrio)

    $priorityNames = @("Default (don't change)", 'Idle', 'Below Normal', 'Normal', 'Above Normal', 'High')
    $combo = New-Object System.Windows.Forms.ComboBox
    $combo.DropDownStyle = 'DropDownList'
    foreach ($n in $priorityNames) { [void]$combo.Items.Add($n) }
    $idx = [Array]::IndexOf($script:PriorityValues, $Priority)
    $combo.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 0 })
    $combo.Location = New-Object System.Drawing.Point(130, $y0)
    $combo.Size = New-Object System.Drawing.Size(200, 24)
    $dlg.Controls.Add($combo)

    $btnAll = New-Object System.Windows.Forms.Button
    $btnAll.Text = 'Enable all cores'
    $btnAll.Location = New-Object System.Drawing.Point(16, $y1)
    $btnAll.Size = New-Object System.Drawing.Size(120, 30)
    $btnAll.Add_Click({ foreach ($b in $boxes) { $b.Checked = $true } }.GetNewClosure())
    $dlg.Controls.Add($btnAll)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'OK'
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnOk.Location = New-Object System.Drawing.Point(($formW - 190), $y1)
    $btnOk.Size = New-Object System.Drawing.Size(80, 30)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnCancel.Location = New-Object System.Drawing.Point(($formW - 100), $y1)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 30)
    $dlg.Controls.Add($btnCancel)

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    # At least one core must stay enabled
    $dlg.Add_FormClosing({
        param($sender, $e)
        if ($dlg.DialogResult -eq [System.Windows.Forms.DialogResult]::OK) {
            $any = $false
            foreach ($b in $boxes) { if ($b.Checked) { $any = $true; break } }
            if (-not $any) {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, 'At least one core must stay enabled.', 'cs2tility')
                $e.Cancel = $true
                $dlg.DialogResult = [System.Windows.Forms.DialogResult]::None
            }
        }
    }.GetNewClosure())

    $result = $null
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $off = @()
        for ($i = 0; $i -lt $boxes.Count; $i++) { if (-not $boxes[$i].Checked) { $off += $i } }
        $result = [pscustomobject]@{
            DisabledCores = [int[]]$off
            CoresEnabled  = ($chkOn.Checked -and ($off.Count -gt 0))
            Priority      = [string]$script:PriorityValues[$combo.SelectedIndex]
        }
    }
    $dlg.Dispose()
    return $result
}

function Edit-SelectedCoresPriority {
    $sel = @($list.SelectedItems)
    if ($sel.Count -eq 0) { return }
    $first = $null
    foreach ($a in @($script:Config.Apps)) {
        if (([string]$a.Name) -ieq ([string]$sel[0].Tag)) { $first = $a; break }
    }
    if (-not $first) { return }

    $title = ([string]$sel[0].Tag) + '.exe'
    if ($sel.Count -gt 1) { $title += " +$($sel.Count - 1) more" }
    $res = Show-CoresPriorityDialog $title ([int[]]@($first.DisabledCores)) ([string]$first.Priority) ([bool]$first.CoresEnabled)
    if (-not $res) { return }

    $names = @($sel | ForEach-Object { [string]$_.Tag })
    foreach ($a in @($script:Config.Apps)) {
        if ($names -contains ([string]$a.Name)) {
            $a.DisabledCores = [int[]]$res.DisabledCores
            $a.CoresEnabled = [bool]$res.CoresEnabled
            $a.Priority = [string]$res.Priority
        }
    }
    foreach ($it in $sel) {
        foreach ($a in @($script:Config.Apps)) {
            if (([string]$a.Name) -ieq ([string]$it.Tag)) { Set-ItemTexts $it $a; break }
        }
    }
    $list.Invalidate()
    Save-Config
    Check-Apps
}

# ----- Owner drawing: checkboxes in columns 0 and 2, dimmed level when vibrance is off -----
$list.Add_DrawColumnHeader({ param($sender, $e) $e.DrawDefault = $true })
$list.Add_DrawSubItem({
    param($sender, $e)
    try {
        $g = $e.Graphics
        $b = $e.Bounds
        $sel = $e.Item.Selected
        $focused = $list.Focused

        $backColor = $list.BackColor
        $foreColor = [System.Drawing.SystemColors]::WindowText
        if ($sel) {
            if ($focused) {
                $backColor = [System.Drawing.SystemColors]::Highlight
                $foreColor = [System.Drawing.SystemColors]::HighlightText
            } else {
                $backColor = [System.Drawing.SystemColors]::ControlLight
            }
        }
        $brush = New-Object System.Drawing.SolidBrush($backColor)
        $g.FillRectangle($brush, $b)
        $brush.Dispose()

        $col = $e.ColumnIndex
        if ($col -eq 0 -or $col -eq 2) {
            $on = ($e.SubItem.Text -eq 'Yes')
            $state = if ($on) { [System.Windows.Forms.VisualStyles.CheckBoxState]::CheckedNormal } else { [System.Windows.Forms.VisualStyles.CheckBoxState]::UncheckedNormal }
            $sz = [System.Windows.Forms.CheckBoxRenderer]::GetGlyphSize($g, $state)
            $px = $b.X + [int](($b.Width - $sz.Width) / 2)
            $py = $b.Y + [int](($b.Height - $sz.Height) / 2)
            [System.Windows.Forms.CheckBoxRenderer]::DrawCheckBox($g, (New-Object System.Drawing.Point($px, $py)), $state)
        } else {
            # Level is greyed out while Vibrance is off; Cores Off while Disable Cores is off
            if ((($col -eq 1) -and ($e.Item.Text -ne 'Yes')) -or (($col -eq 3) -and ($e.Item.SubItems[2].Text -ne 'Yes'))) { $foreColor = [System.Drawing.SystemColors]::GrayText }
            $rect = New-Object System.Drawing.Rectangle(($b.X + 4), $b.Y, ($b.Width - 6), $b.Height)
            $flags = [System.Windows.Forms.TextFormatFlags]'VerticalCenter, Left, EndEllipsis, NoPrefix'
            [System.Windows.Forms.TextRenderer]::DrawText($g, $e.SubItem.Text, $list.Font, $rect, $foreColor, $flags)
        }
    } catch { }
})

# ----- Click a checkbox cell to toggle it (column 0 = Vibrance, column 2 = Disable Cores) -----
$list.Add_MouseDown({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    $item = $list.GetItemAt($e.X, $e.Y)
    if (-not $item) { return }
    $sub = $item.GetSubItemAt($e.X, $e.Y)
    if (-not $sub) { return }
    $col = $item.SubItems.IndexOf($sub)
    if ($col -ne 0 -and $col -ne 2) { return }

    $name = [string]$item.Tag
    foreach ($a in @($script:Config.Apps)) {
        if (([string]$a.Name) -ieq $name) {
            if ($col -eq 0) {
                $a.Vibrance = (-not [bool]$a.Vibrance)
            } else {
                # Turns the cores listed under "Cores Off" on or off (new apps start with core 0 selected)
                if ([bool]$a.CoresEnabled) {
                    $a.CoresEnabled = $false
                } else {
                    $cores = @($a.DisabledCores | Where-Object { $null -ne $_ })
                    if ($cores.Count -eq 0) { $cores = @(0) }
                    if (Test-AllCoresDisabled ([int[]]$cores)) {
                        [void][System.Windows.Forms.MessageBox]::Show($form, 'At least one core must stay enabled. Choose the cores with Cores / Priority...', 'cs2tility')
                        return
                    }
                    $a.DisabledCores = [int[]]$cores
                    $a.CoresEnabled = $true
                }
            }
            Set-ItemTexts $item $a
            break
        }
    }
    $list.Invalidate()
    Update-SliderState
    Save-Config
    Check-Apps
})

# Small dialog with a slider for one app's vibrance level. Returns the chosen level, or $null when cancelled.
function Show-VibranceDialog([string]$Title, [int]$Level) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = "Vibrance level - $Title"
    $d.FormBorderStyle = 'FixedDialog'
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterParent'
    $d.ShowInTaskbar = $false
    $d.Icon = $form.Icon
    $d.ClientSize = New-Object System.Drawing.Size(400, 130)

    $t = New-Object System.Windows.Forms.TrackBar
    $t.Minimum = 0
    $t.Maximum = 100
    $t.TickFrequency = 10
    $t.SmallChange = 1
    $t.LargeChange = 10
    $t.Value = [Math]::Max(0, [Math]::Min(100, $Level))
    $t.Size = New-Object System.Drawing.Size(310, 45)
    $t.Location = New-Object System.Drawing.Point(12, 20)

    $v = New-Object System.Windows.Forms.Label
    $v.AutoSize = $false
    $v.TextAlign = 'MiddleLeft'
    $v.Font = New-Object System.Drawing.Font($d.Font.FontFamily, 12, [System.Drawing.FontStyle]::Bold)
    $v.Text = "$($t.Value)%"
    $v.Size = New-Object System.Drawing.Size(66, 30)
    $v.Location = New-Object System.Drawing.Point(326, 28)
    $t.Add_ValueChanged({ $v.Text = "$($t.Value)%" })

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'
    $ok.Size = New-Object System.Drawing.Size(90, 28)
    $ok.Location = New-Object System.Drawing.Point(206, 84)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Size = New-Object System.Drawing.Size(90, 28)
    $cancel.Location = New-Object System.Drawing.Point(302, 84)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $d.AcceptButton = $ok
    $d.CancelButton = $cancel
    $d.Controls.AddRange(@($t, $v, $ok, $cancel))

    $res = $d.ShowDialog($form)
    $val = [int]$t.Value
    $d.Dispose()
    if ($res -eq [System.Windows.Forms.DialogResult]::OK) { return $val }
    return $null
}

# Double-click on the Level column: slider dialog for that app (all selected apps if it is part of the selection)
function Edit-LevelForItem($Item) {
    $name = [string]$Item.Tag
    $names = @($name)
    if ($Item.Selected -and $list.SelectedItems.Count -gt 1) { $names = @($list.SelectedItems | ForEach-Object { [string]$_.Tag }) }
    $first = @($script:Config.Apps) | Where-Object { ([string]$_.Name) -ieq $name } | Select-Object -First 1
    if (-not $first) { return }
    $title = if ($names.Count -gt 1) { "$($names.Count) apps" } else { "$name.exe" }
    $new = Show-VibranceDialog $title ([int]$first.VibranceLevel)
    if ($null -eq $new) { return }
    foreach ($a in @($script:Config.Apps)) {
        if ($names -contains ([string]$a.Name)) { $a.VibranceLevel = [int]$new }
    }
    foreach ($it in @($list.Items)) {
        if ($names -contains ([string]$it.Tag)) { $it.SubItems[1].Text = "$new%" }
    }
    Write-Log "Vibrance level set to $new% for: $($names -join ', ')"
    $list.Invalidate()
    Update-SliderState
    Save-Config
    try { Check-Apps } catch { Write-Log "Level apply error: $($_.Exception.Message)" }
}

# ----- Double-click a row (outside the checkbox columns) to edit cores + priority -----
$list.Add_MouseDoubleClick({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    $item = $list.GetItemAt($e.X, $e.Y)
    if (-not $item) { return }
    $sub = $item.GetSubItemAt($e.X, $e.Y)
    $col = if ($sub) { $item.SubItems.IndexOf($sub) } else { -1 }
    if ($col -eq 0 -or $col -eq 2) { return }
    if ($col -eq 1) { Edit-LevelForItem $item; return }
    Edit-SelectedCoresPriority
})

$btnEdit.Add_Click({ Edit-SelectedCoresPriority })
$btnRegions.Add_Click({ try { Show-RegionSelector } catch { Write-Log "Region selector error: $($_.Exception.Message)" } })
$btnSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })

$list.Add_SelectedIndexChanged({ Update-SliderState })

# ----- Slider: updates every selected app -----
$trk.Add_ValueChanged({
    if ($script:SuppressSlider) { return }
    $v = [int]$trk.Value
    $lblValue.Text = "$v%"
    $names = @($list.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($names.Count -eq 0) { return }
    foreach ($a in @($script:Config.Apps)) {
        if ($names -contains ([string]$a.Name)) { $a.VibranceLevel = $v }
    }
    foreach ($it in @($list.SelectedItems)) { $it.SubItems[1].Text = "$v%" }
    $list.Invalidate()
    $script:SliderTimer.Stop()
    $script:SliderTimer.Start()
})

$btnAdd.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = 'Select application(s) to monitor'
    $dlg.Filter = 'Applications (*.exe)|*.exe'
    $dlg.Multiselect = $true
    # Start folder: the CS2 folder only while cs2.exe is NOT in the list yet;
    # otherwise (or if CS2 isn't found) the last folder an .exe was picked from.
    $hasCs2 = $false
    foreach ($a in @($script:Config.Apps)) { if (([string]$a.Name) -ieq 'cs2') { $hasCs2 = $true; break } }
    $startDir = $null
    if (-not $hasCs2) {
        try { $startDir = Find-CS2Folder } catch { Write-Log "CS2 folder lookup failed: $($_.Exception.Message)" }
    }
    if (-not $startDir -and $script:Config.LastPickDir -and (Test-Path ([string]$script:Config.LastPickDir))) {
        $startDir = [string]$script:Config.LastPickDir
    }
    if ($startDir) { $dlg.InitialDirectory = $startDir }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try { $script:Config.LastPickDir = [System.IO.Path]::GetDirectoryName($dlg.FileNames[0]) } catch { }
        $apps = New-Object System.Collections.ArrayList
        foreach ($a in @($script:Config.Apps)) { [void]$apps.Add($a) }
        foreach ($file in $dlg.FileNames) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($file)
            $exists = $false
            foreach ($a in $apps) { if (([string]$a.Name) -ieq $name) { $exists = $true; break } }
            if (-not $exists) {
                Write-Log "Added $name.exe to the list ($file)."
                [void]$apps.Add([pscustomobject]@{
                    Name          = $name
                    Path          = $file
                    DisabledCores = [int[]]@(0)
                    CoresEnabled  = $false
                    Priority      = 'Default'
                    Vibrance      = $true
                    VibranceLevel = [int]$script:Config.TargetLevel
                })
            }
        }
        $script:Config.Apps = @($apps)
        Save-Config
        Refresh-List
        Check-Apps
    }
    $dlg.Dispose()
})

$removeAction = {
    if ($list.SelectedItems.Count -gt 0) {
        $names = @($list.SelectedItems | ForEach-Object { [string]$_.Tag })
        Write-Log "Removed from the list: $($names -join ', ')"
        $script:Config.Apps = @(@($script:Config.Apps) | Where-Object { $names -notcontains ([string]$_.Name) })
        Save-Config
        Refresh-List
        Check-Apps
    }
}
$btnRemove.Add_Click($removeAction)
$list.Add_KeyDown({ if ($_.KeyCode -eq 'Delete') { & $removeAction } })

# Closing the window just hides it; the app lives in the tray
$form.Add_FormClosing({
    if (-not $script:Exiting) { $_.Cancel = $true; $form.Hide(); Trim-Memory }
})

# ---------- Exit / Settings / Uninstall ----------
function Exit-App {
    $script:Exiting = $true
    $script:Timer.Stop()
    try { $script:DashTimer.Stop(); $script:NetTimer.Stop() } catch { }
    try { if ($script:SysAvailable) { [LatencyMonitor]::Stop() } } catch { }
    try { Exit-GameSession } catch { }
    $script:SliderTimer.Stop()
    Save-Config
    if ($script:Active) { Set-Vibrance $false; $script:Active = $false }
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
}

# Product code of a per-user MSI install of cs2tility (or $null when installed some other way)
function Get-MsiProductCode {
    try {
        foreach ($sub in (Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction Stop)) {
            if (([string]$sub.GetValue('DisplayName')) -eq 'cs2tility' -and $sub.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') { return $sub.PSChildName }
        }
    } catch { }
    return $null
}

# Small dialog: the user has to type DELETE (capital letters) to continue
function Show-ConfirmDeleteDialog($Owner) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'Uninstall cs2tility'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterParent'
    $d.ShowInTaskbar = $false
    $d.Icon = $form.Icon
    $d.ClientSize = New-Object System.Drawing.Size(380, 150)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "This removes cs2tility from this PC: the app, its shortcuts and the Launch at Startup entry.`n`nType DELETE (capital letters) to confirm."
    $lbl.AutoSize = $false
    $lbl.Size = New-Object System.Drawing.Size(352, 66)
    $lbl.Location = New-Object System.Drawing.Point(14, 12)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Size = New-Object System.Drawing.Size(352, 24)
    $tb.Location = New-Object System.Drawing.Point(14, 84)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'Continue'
    $btnOk.Size = New-Object System.Drawing.Size(100, 28)
    $btnOk.Location = New-Object System.Drawing.Point(154, 112)
    $btnOk.Enabled = $false
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Size = New-Object System.Drawing.Size(100, 28)
    $btnCancel.Location = New-Object System.Drawing.Point(266, 112)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $tb.Add_TextChanged({ $btnOk.Enabled = ($tb.Text -ceq 'DELETE') })
    $d.AcceptButton = $btnOk
    $d.CancelButton = $btnCancel
    $d.Controls.AddRange(@($lbl, $tb, $btnOk, $btnCancel))

    $res = $d.ShowDialog($Owner)
    $typed = ($tb.Text -ceq 'DELETE')
    $d.Dispose()
    return (($res -eq [System.Windows.Forms.DialogResult]::OK) -and $typed)
}

# Asks what to do with config + logs. Returns 'Keep', 'Delete' or 'Cancel'
function Show-UninstallChoiceDialog($Owner) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'Uninstall cs2tility'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MinimizeBox = $false
    $d.MaximizeBox = $false
    $d.StartPosition = 'CenterParent'
    $d.ShowInTaskbar = $false
    $d.Icon = $form.Icon
    $d.ClientSize = New-Object System.Drawing.Size(440, 170)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "Do you want to keep your settings and logs?`n`nKeep: your watch list and settings (config.json) and the log file stay in`n$($script:AppDir)`n`nDelete everything: that whole folder is removed."
    $lbl.AutoSize = $false
    $lbl.Size = New-Object System.Drawing.Size(412, 100)
    $lbl.Location = New-Object System.Drawing.Point(14, 12)

    $btnKeep = New-Object System.Windows.Forms.Button
    $btnKeep.Text = 'Keep config and logs'
    $btnKeep.Size = New-Object System.Drawing.Size(150, 30)
    $btnKeep.Location = New-Object System.Drawing.Point(14, 126)
    $btnKeep.DialogResult = [System.Windows.Forms.DialogResult]::Yes

    $btnDel = New-Object System.Windows.Forms.Button
    $btnDel.Text = 'Delete everything'
    $btnDel.Size = New-Object System.Drawing.Size(130, 30)
    $btnDel.Location = New-Object System.Drawing.Point(172, 126)
    $btnDel.DialogResult = [System.Windows.Forms.DialogResult]::No

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Size = New-Object System.Drawing.Size(90, 30)
    $btnCancel.Location = New-Object System.Drawing.Point(336, 126)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $d.CancelButton = $btnCancel
    $d.Controls.AddRange(@($lbl, $btnKeep, $btnDel, $btnCancel))
    $res = $d.ShowDialog($Owner)
    $d.Dispose()
    if ($res -eq [System.Windows.Forms.DialogResult]::Yes) { return 'Keep' }
    if ($res -eq [System.Windows.Forms.DialogResult]::No) { return 'Delete' }
    return 'Cancel'
}

# Removes shortcuts now, then hands the file clean-up to a helper that runs after this process has exited
function Invoke-Uninstall([bool]$KeepData, $Owner) {
    Write-Log "Uninstall confirmed (keep config and logs: $KeepData)."

    # Region blocks are Windows Firewall rules and would otherwise stay behind
    $fwState = Read-FirewallRuleState
    $blockCount = @($fwState.Keys).Count
    if ($blockCount -gt 0) {
        $ans = [System.Windows.Forms.MessageBox]::Show($Owner,
            "$blockCount CS2 region block(s) are still active in Windows Firewall.`n`nRemove them too? Windows will ask for administrator approval.",
            'Uninstall cs2tility',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $res = Invoke-RegionFirewallChanges -ToBlock @() -ToUnblock @() -ClearAll $true
            if ($res.Ok) {
                Write-Log 'Uninstall: removed all CS2RegionPicker firewall rules.'
            } else {
                Write-Log "Uninstall: firewall rules could not be removed: $($res.Message)"
                $go = [System.Windows.Forms.MessageBox]::Show($Owner,
                    "The region blocks could not be removed:`n$($res.Message)`n`nContinue with the uninstall anyway?",
                    'Uninstall cs2tility',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning)
                if ($go -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Log 'Uninstall cancelled.'; return }
            }
        } else {
            Write-Log 'Uninstall: region firewall rules left in place.'
        }
    }

    # Shortcuts (Startup, Desktop, Start Menu)
    foreach ($lnk in @($script:StartupLnk, $script:DesktopLnk, $script:StartMenuLnk)) {
        try { if (Test-Path $lnk) { Remove-Item $lnk -Force; Write-Log "Uninstall: removed $lnk" 'Debug' } }
        catch { Write-Log "Uninstall: could not remove $lnk : $($_.Exception.Message)" }
    }

    # Helper script: waits for this process to end, then deletes the files (it cannot be done from inside)
    $q = { param([string]$t) $t.Replace("'", "''") }
    $msi = Get-MsiProductCode
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('$ErrorActionPreference = ''SilentlyContinue''')
    [void]$sb.AppendLine(('Wait-Process -Id {0} -Timeout 30' -f $PID))
    [void]$sb.AppendLine('Start-Sleep -Seconds 1')
    [void]$sb.AppendLine('Set-Location -LiteralPath $env:TEMP')
    if ($msi) {
        [void]$sb.AppendLine(('Start-Process -FilePath ''msiexec.exe'' -ArgumentList ''/x {0} /qn /norestart'' -Wait' -f $msi))
    }
    if ($KeepData) {
        [void]$sb.AppendLine(('Get-ChildItem -LiteralPath ''{0}'' -Force | Where-Object {{ @(''config.json'', ''cs2tility_log.txt'') -notcontains $_.Name }} | Remove-Item -Recurse -Force' -f (& $q $script:AppDir)))
    } else {
        [void]$sb.AppendLine(('Remove-Item -LiteralPath ''{0}'' -Recurse -Force' -f (& $q $script:AppDir)))
    }
    [void]$sb.AppendLine('Remove-Item -LiteralPath $PSCommandPath -Force')
    $helper = Join-Path ([System.IO.Path]::GetTempPath()) ('cs2tility_uninstall_{0}.ps1' -f [guid]::NewGuid().ToString('N'))
    Set-Content -Path $helper -Value $sb.ToString() -Encoding UTF8
    Write-Log "Uninstall: cleanup helper written ($helper), MSI product: $(if ($msi) { $msi } else { 'none' })." 'Debug'

    $note = ''
    if ($PSCommandPath -and ($PSCommandPath -ine $script:LocalPs1)) {
        $note = "`n`nThe copy of the script you started this from was left alone:`n$PSCommandPath`nDelete it yourself if you no longer need it."
    }
    Write-Log 'Uninstall: exiting; files are removed after exit.'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # Start it in the temp folder: a process whose working directory is the app folder would block deleting it
    Start-Process -FilePath $psExe -WindowStyle Hidden -WorkingDirectory ([System.IO.Path]::GetTempPath()) -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $helper)
    [void][System.Windows.Forms.MessageBox]::Show($Owner,
        "cs2tility will now close and remove itself.$note",
        'Uninstall cs2tility')
    Exit-App
}

$script:SettingsDialog = $null
function Show-SettingsDialog {
    if ($script:SettingsDialog -and -not $script:SettingsDialog.IsDisposed) {
        $script:SettingsDialog.Activate()
        return
    }
    Write-Log 'Settings opened.' 'Debug'

    $dlg = New-Object System.Windows.Forms.Form
    $script:SettingsDialog = $dlg
    $dlg.Text = 'cs2tility - Settings'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.StartPosition = 'CenterScreen'
    $dlg.Icon = $form.Icon
    $ys = if ($script:AmdAvailable) { 28 } else { 0 }   # extra row for the AMD option
    $dlg.ClientSize = New-Object System.Drawing.Size(390, (354 + $ys))

    $chkStartup = New-Object System.Windows.Forms.CheckBox
    $chkStartup.Text = 'Launch at Startup'
    $chkStartup.AutoSize = $true
    $chkStartup.Location = New-Object System.Drawing.Point(16, 16)
    $chkStartup.Checked = (Test-Startup)

    $chkAuto = New-Object System.Windows.Forms.CheckBox
    $chkAuto.Text = 'Check for updates at startup'
    $chkAuto.AutoSize = $true
    $chkAuto.Location = New-Object System.Drawing.Point(16, 46)
    $chkAuto.Checked = [bool]$script:Config.AutoCheckUpdates

    $chkAutoInst = New-Object System.Windows.Forms.CheckBox
    $chkAutoInst.Text = 'Install updates automatically'
    $chkAutoInst.AutoSize = $true
    $chkAutoInst.Location = New-Object System.Drawing.Point(40, 70)
    $chkAutoInst.Checked = [bool]$script:Config.AutoUpdate -and [bool]$script:Config.AutoCheckUpdates
    $chkAutoInst.Enabled = $chkAuto.Checked

    $btnUpdate = New-Object System.Windows.Forms.Button
    $btnUpdate.Text = 'Check for Updates...'
    $btnUpdate.Size = New-Object System.Drawing.Size(160, 28)
    $btnUpdate.Location = New-Object System.Drawing.Point(16, 104)

    # Only shown when a DEDICATED AMD GPU was found (integrated AMD graphics get no option)
    $chkAmd = $null
    if ($script:AmdAvailable) {
        $chkAmd = New-Object System.Windows.Forms.CheckBox
        $chkAmd.Text = "Apply the vibrance level as Saturation on $($script:AmdGpuName)"
        $chkAmd.AutoSize = $false
        $chkAmd.Size = New-Object System.Drawing.Size(358, 22)
        $chkAmd.Location = New-Object System.Drawing.Point(16, 140)
        $chkAmd.Checked = [bool]$script:Config.AmdEnabled
    }

    $btnFolder = New-Object System.Windows.Forms.Button
    $btnFolder.Text = 'Open config and logs folder'
    $btnFolder.Size = New-Object System.Drawing.Size(200, 28)
    $btnFolder.Location = New-Object System.Drawing.Point(16, (276 + $ys))

    $lblVer = New-Object System.Windows.Forms.Label
    $lblVer.Text = "Installed version: $($script:AppVersion)"
    $lblVer.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblVer.AutoSize = $false
    $lblVer.TextAlign = 'MiddleLeft'
    $lblVer.Size = New-Object System.Drawing.Size(190, 28)
    $lblVer.Location = New-Object System.Drawing.Point(188, 104)

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text = 'Logging:'
    $lblLog.AutoSize = $false
    $lblLog.TextAlign = 'MiddleLeft'
    $lblLog.Size = New-Object System.Drawing.Size(60, 24)
    $lblLog.Location = New-Object System.Drawing.Point(16, (152 + $ys))

    $cmbLog = New-Object System.Windows.Forms.ComboBox
    $cmbLog.DropDownStyle = 'DropDownList'
    [void]$cmbLog.Items.AddRange(@('Disabled', 'Info', 'Debug'))
    $cmbLog.Size = New-Object System.Drawing.Size(120, 24)
    $cmbLog.Location = New-Object System.Drawing.Point(80, (152 + $ys))
    $idx = $cmbLog.Items.IndexOf([string]$script:Config.LogLevel)
    $cmbLog.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 1 })

    $lblLogHelp = New-Object System.Windows.Forms.Label
    $lblLogHelp.Text = "Disabled: no log is written.`nInfo: what the app does (apps detected, vibrance, updates, changes).`nDebug: Info plus detailed diagnostics.`nLog file: $($script:LogPath)"
    $lblLogHelp.ForeColor = [System.Drawing.SystemColors]::GrayText
    $lblLogHelp.AutoSize = $false
    $lblLogHelp.Size = New-Object System.Drawing.Size(358, 76)
    $lblLogHelp.Location = New-Object System.Drawing.Point(16, (184 + $ys))

    $sep = New-Object System.Windows.Forms.Label
    $sep.BorderStyle = 'Fixed3D'
    $sep.AutoSize = $false
    $sep.Size = New-Object System.Drawing.Size(358, 2)
    $sep.Location = New-Object System.Drawing.Point(16, (310 + $ys))

    # Deliberately small and plain so it is not clicked by accident
    $btnUninstall = New-Object System.Windows.Forms.Button
    $btnUninstall.Text = 'Uninstall...'
    $btnUninstall.Size = New-Object System.Drawing.Size(76, 22)
    $btnUninstall.Location = New-Object System.Drawing.Point(16, (322 + $ys))
    $btnUninstall.FlatStyle = 'Flat'
    $btnUninstall.Font = New-Object System.Drawing.Font($dlg.Font.FontFamily, 7.5)
    $btnUninstall.ForeColor = [System.Drawing.SystemColors]::GrayText

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Size = New-Object System.Drawing.Size(90, 28)
    $btnClose.Location = New-Object System.Drawing.Point(284, (318 + $ys))
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.CancelButton = $btnClose

    if ($chkAmd) {
        $chkAmd.Add_Click({
            $script:Config.AmdEnabled = $chkAmd.Checked
            Save-Config
            Write-Log "Setting changed: AMD saturation control = $($chkAmd.Checked)"
            try {
                if ($script:Active -and $null -ne $script:AppliedLevel) {
                    if ($chkAmd.Checked) { Write-Log ([AmdVibrance]::Apply([int]$script:AppliedLevel, $false)) }
                    else { Write-Log ([AmdVibrance]::Apply(0, $true)) }
                }
            } catch { Write-Log "AMD toggle failed: $($_.Exception.Message)" }
        })
    }
    $dlg.Controls.AddRange(@($chkStartup, $chkAuto, $chkAutoInst, $btnUpdate, $lblVer, $lblLog, $cmbLog, $lblLogHelp, $btnFolder, $sep, $btnUninstall, $btnClose))
    if ($chkAmd) { $dlg.Controls.Add($chkAmd) }

    $chkStartup.Add_Click({
        try { Set-Startup $chkStartup.Checked }
        catch {
            $chkStartup.Checked = (Test-Startup)
            Write-Log "Startup toggle failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Failed to update the startup setting:`n$($_.Exception.Message)", 'cs2tility')
        }
    })
    $chkAuto.Add_Click({
        $script:Config.AutoCheckUpdates = $chkAuto.Checked
        # Automatic installation only makes sense while the startup check is on
        $chkAutoInst.Enabled = $chkAuto.Checked
        if (-not $chkAuto.Checked) { $chkAutoInst.Checked = $false; $script:Config.AutoUpdate = $false }
        Save-Config
        Write-Log "Setting changed: check for updates at startup = $($chkAuto.Checked)"
    })
    $chkAutoInst.Add_Click({
        $script:Config.AutoUpdate = $chkAutoInst.Checked
        Save-Config
        Write-Log "Setting changed: install updates automatically = $($chkAutoInst.Checked)"
    })
    $btnUpdate.Add_Click({ Check-ForUpdate $false })
    $btnFolder.Add_Click({
        try {
            if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }
            Save-Config   # make sure config.json exists before the folder opens
            Write-Log "Opening $($script:AppDir) in Explorer." 'Debug'
            if (Test-Path $script:ConfigPath) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $script:ConfigPath)
            } else {
                Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:AppDir)
            }
        } catch {
            Write-Log "Could not open the folder: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("Could not open the folder:`n$($_.Exception.Message)", 'cs2tility')
        }
    })
    $cmbLog.Add_SelectedIndexChanged({
        $new = [string]$cmbLog.SelectedItem
        if (-not $new -or $new -eq [string]$script:Config.LogLevel) { return }
        Write-Log "Log level changing from $($script:Config.LogLevel) to $new."
        $script:Config.LogLevel = $new
        Set-LogLevel $new
        Save-Config
        Write-Log "Log level is now $new."
    })
    $btnUninstall.Add_Click({
        try {
            if (-not (Show-ConfirmDeleteDialog $dlg)) { return }
            $choice = Show-UninstallChoiceDialog $dlg
            if ($choice -eq 'Cancel') { Write-Log 'Uninstall cancelled.'; return }
            Invoke-Uninstall ($choice -eq 'Keep') $dlg
        } catch {
            Write-Log "Uninstall failed: $($_.Exception.Message)"
            [void][System.Windows.Forms.MessageBox]::Show("The uninstall could not be completed:`n$($_.Exception.Message)", 'cs2tility')
        }
    })

    [void]$dlg.ShowDialog()
    $dlg.Dispose()
    $script:SettingsDialog = $null
}

# =====================================================================
#  v4: full window UI, CS2 tools, gaming tweaks and network monitor
# =====================================================================

# ---------- Small native helpers: pointer acceleration + latency monitor ----------
# Compiled separately and inside try/catch: if it fails, only the features that need it are unavailable.
$script:SysSource = @'
using System;
using System.Collections.Generic;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Threading;

public static class Win32Sys
{
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool SystemParametersInfo(uint action, uint param, int[] vparam, uint winIni);

    // Mouse acceleration settings: { threshold1, threshold2, acceleration (0 = off) }
    public static int[] GetMouse()
    {
        int[] v = new int[3];
        if (!SystemParametersInfo(0x0003, 0, v, 0)) return null;
        return v;
    }

    // winIni = 0: the change lasts for this Windows session only and is not written to the profile
    public static bool SetMouse(int[] v)
    {
        return SystemParametersInfo(0x0004, 0, v, 0);
    }

    [DllImport("psapi.dll")]
    static extern bool EmptyWorkingSet(IntPtr process);

    // Hands unused memory back to Windows (it is paged back in on demand)
    public static void TrimMemory()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        EmptyWorkingSet(System.Diagnostics.Process.GetCurrentProcess().Handle);
    }
}

public static class LatencyMonitor
{
    static readonly object Gate = new object();
    static List<int> _samples = new List<int>();
    static volatile bool _run = false;
    static int _gen = 0;
    static string _host = "";

    public static bool Running { get { return _run; } }
    public static string Host { get { return _host; } }

    public static void Start(string host)
    {
        _run = true;
        int gen = Interlocked.Increment(ref _gen);
        lock (Gate) { _samples = new List<int>(); }
        _host = host;
        Thread t = new Thread(new ParameterizedThreadStart(Loop));
        t.IsBackground = true;
        t.Start(new object[] { host, gen });
    }

    public static void Stop()
    {
        _run = false;
        Interlocked.Increment(ref _gen);
    }

    static void Loop(object state)
    {
        object[] a = (object[])state;
        string host = (string)a[0];
        int gen = (int)a[1];
        Ping ping = new Ping();
        try
        {
            while (_run && gen == _gen)
            {
                int v = -1;
                try
                {
                    PingReply r = ping.Send(host, 1000);
                    if (r != null && r.Status == IPStatus.Success) v = (int)r.RoundtripTime;
                }
                catch (Exception) { }
                lock (Gate)
                {
                    if (gen == _gen)
                    {
                        _samples.Add(v);
                        if (_samples.Count > 600) _samples.RemoveAt(0);
                    }
                }
                int slept = 0;
                while (slept < 1000 && _run && gen == _gen) { Thread.Sleep(100); slept += 100; }
            }
        }
        finally { ping.Dispose(); }
    }

    public static int[] Samples()
    {
        lock (Gate) { return _samples.ToArray(); }
    }
}
'@

$script:SysAvailable = $false
try {
    Add-Type -Language CSharp -TypeDefinition $script:SysSource -ErrorAction Stop
    $script:SysAvailable = $true
} catch {
    Write-Log "Extra helpers could not be loaded (pointer setting and latency monitor are unavailable): $($_.Exception.Message)"
}

function Trim-Memory {
    if ($script:SysAvailable) { try { [Win32Sys]::TrimMemory() } catch { } }
}

# ---------- Registry helpers ----------
function Get-RegValue([string]$Path, [string]$Name) {
    try { return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}
function Set-RegValue([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}
function Remove-RegValue([string]$Path, [string]$Name) {
    try { Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop } catch { }
}

# ---------- Windows gaming settings (per user, no administrator rights needed) ----------
$script:RegGameBar = 'HKCU:\Software\Microsoft\GameBar'
$script:RegGcs     = 'HKCU:\System\GameConfigStore'
$script:RegDvr     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
$script:RegGpu     = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
$script:RegLayers  = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
$script:FsoToken   = 'DISABLEDXMAXIMIZEDWINDOWEDMODE'

function Get-GameModeState {
    $v = Get-RegValue $script:RegGameBar 'AutoGameModeEnabled'
    return ($null -eq $v -or [int]$v -ne 0)
}
function Set-GameModeState([bool]$On) {
    Set-RegValue $script:RegGameBar 'AutoGameModeEnabled' ([int]$On)
    Write-Log "Windows Game Mode set to $On."
}

# "Off" = background recording and Game Bar capture disabled; untick = the Windows default (values removed)
function Get-DvrOffState {
    $a = Get-RegValue $script:RegGcs 'GameDVR_Enabled'
    $b = Get-RegValue $script:RegDvr 'AppCaptureEnabled'
    return (($null -ne $a) -and ([int]$a -eq 0) -and ($null -ne $b) -and ([int]$b -eq 0))
}
function Set-DvrOffState([bool]$Off) {
    if ($Off) {
        Set-RegValue $script:RegGcs 'GameDVR_Enabled' 0
        Set-RegValue $script:RegDvr 'AppCaptureEnabled' 0
    } else {
        Remove-RegValue $script:RegGcs 'GameDVR_Enabled'
        Remove-RegValue $script:RegDvr 'AppCaptureEnabled'
    }
    Write-Log "Game DVR / background capture off = $Off."
}

function Get-GpuPrefState([string]$Exe) {
    if (-not $Exe) { return $false }
    return ([string](Get-RegValue $script:RegGpu $Exe) -match 'GpuPreference=2')
}
function Set-GpuPrefState([string]$Exe, [bool]$On) {
    if ($On) { Set-RegValue $script:RegGpu $Exe 'GpuPreference=2;' 'String' }
    else { Remove-RegValue $script:RegGpu $Exe }
    Write-Log "High-performance GPU preference for $Exe = $On."
}

function Get-FsoState([string]$Exe) {
    if (-not $Exe) { return $false }
    return ([string](Get-RegValue $script:RegLayers $Exe) -match $script:FsoToken)
}
function Set-FsoState([string]$Exe, [bool]$Disable) {
    $existing = [string](Get-RegValue $script:RegLayers $Exe)
    $tokens = @($existing -split '\s+' | Where-Object { $_ -and $_ -ne '~' -and $_ -ne $script:FsoToken })
    if ($Disable) { $tokens += $script:FsoToken }
    if ($tokens.Count -gt 0) { Set-RegValue $script:RegLayers $Exe ('~ ' + ($tokens -join ' ')) 'String' }
    else { Remove-RegValue $script:RegLayers $Exe }
    Write-Log "Fullscreen optimizations disabled for $Exe = $Disable."
}

# ---------- Game session tweaks (applied while a watched app runs, restored afterwards) ----------
$script:InSession  = $false
$script:SavedMouse = $null
$script:BgOriginal = @{}
$script:HighPerfGuids = @('e9a42b02-d5df-448d-aa00-03f14749eb61', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c')   # Ultimate, High performance

function Get-ActivePowerScheme {
    try {
        $out = (& powercfg.exe /getactivescheme 2>$null) -join ' '
        $m = [regex]::Match($out, '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
        if ($m.Success) { return $m.Value.ToLowerInvariant() }
    } catch { }
    return $null
}

function Find-HighPerformanceScheme {
    try {
        $out = (& powercfg.exe /list 2>$null) -join "`n"
        $all = @([regex]::Matches($out, '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value.ToLowerInvariant() })
        foreach ($g in $script:HighPerfGuids) { if ($all -contains $g) { return $g } }
    } catch { }
    return $null
}

function Apply-BackgroundPriority {
    $t = $script:Config.Tweaks
    if (-not [bool]$t.LowerBackground) { return }
    $skip = @('cs2', 'cs2tility', 'powershell', 'pwsh', 'explorer', 'system', 'csrss', 'dwm', 'winlogon', 'services', 'lsass', 'steam', 'steamwebhelper')
    $watched = @{}
    foreach ($a in @($script:Config.Apps)) { $watched[([string]$a.Name).ToLowerInvariant()] = $true }
    foreach ($n in @(([string]$t.BackgroundApps) -split '[,;\r\n]+')) {
        $name = ($n.Trim()) -replace '\.exe$', ''
        if (-not $name -or $name -notmatch '^[A-Za-z0-9 _.\-]+$') { continue }
        $lower = $name.ToLowerInvariant()
        if ($watched.ContainsKey($lower) -or ($skip -contains $lower)) { continue }
        foreach ($p in [System.Diagnostics.Process]::GetProcessesByName($name)) {
            try {
                if (-not $script:BgOriginal.ContainsKey($p.Id) -and $p.PriorityClass -eq [System.Diagnostics.ProcessPriorityClass]::Normal) {
                    $script:BgOriginal[$p.Id] = [string]$p.PriorityClass
                    $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
                    Write-Log "Lowered priority of $name.exe (PID $($p.Id)) to BelowNormal." 'Debug'
                }
            } catch { } finally { $p.Dispose() }
        }
    }
}

function Enter-GameSession {
    $t = $script:Config.Tweaks
    $script:InSession = $true
    Write-Log 'Game session started.'

    if ([bool]$t.PowerPlan) {
        $target = Find-HighPerformanceScheme
        if (-not $target) {
            Write-LogOnce 'noplan' 'No High/Ultimate performance power plan exists on this PC; the power plan switch was skipped.'
        } else {
            $cur = Get-ActivePowerScheme
            if ($cur -and $cur -ne $target) {
                if (-not $t.SavedPowerScheme) { $t.SavedPowerScheme = $cur; Save-Config }
                & powercfg.exe /setactive $target 2>$null | Out-Null
                Write-Log "Power plan switched to $target (was $cur)."
            }
        }
    }

    if ([bool]$t.PointerAccel -and $script:SysAvailable) {
        try {
            $m = [Win32Sys]::GetMouse()
            if ($m -and $m.Length -ge 3 -and $m[2] -ne 0) {
                $script:SavedMouse = [int[]]$m
                [void][Win32Sys]::SetMouse([int[]]@(0, 0, 0))
                Write-Log 'Pointer acceleration turned off for the game session.'
            }
        } catch { Write-Log "Pointer acceleration change failed: $($_.Exception.Message)" }
    }

    Apply-BackgroundPriority
}

function Exit-GameSession {
    $t = $script:Config.Tweaks
    $was = $script:InSession
    $script:InSession = $false

    if ($t.SavedPowerScheme) {
        $saved = [string]$t.SavedPowerScheme
        try {
            & powercfg.exe /setactive $saved 2>$null | Out-Null
            Write-Log "Power plan restored ($saved)."
        } catch { Write-Log "Power plan restore failed: $($_.Exception.Message)" }
        $t.SavedPowerScheme = ''
        Save-Config
    }

    if ($script:SavedMouse -and $script:SysAvailable) {
        try {
            [void][Win32Sys]::SetMouse([int[]]$script:SavedMouse)
            Write-Log 'Pointer acceleration restored.'
        } catch { Write-Log "Pointer acceleration restore failed: $($_.Exception.Message)" }
    }
    $script:SavedMouse = $null

    foreach ($id in @($script:BgOriginal.Keys)) {
        try {
            $p = [System.Diagnostics.Process]::GetProcessById([int]$id)
            $p.PriorityClass = [System.Enum]::Parse([System.Diagnostics.ProcessPriorityClass], [string]$script:BgOriginal[$id])
            $p.Dispose()
        } catch { }
    }
    $script:BgOriginal = @{}

    if ($was) { Write-Log 'Game session ended; session tweaks restored.' }
}

# Called from Check-Apps on every poll with "is any watched app running?"
function Update-GameSession([bool]$Running) {
    if ($Running) {
        if (-not $script:InSession) { Enter-GameSession } else { Apply-BackgroundPriority }
    } elseif ($script:InSession -or $script:Config.Tweaks.SavedPowerScheme -or $script:SavedMouse) {
        Exit-GameSession
    }
}

# Re-evaluate right away after the user changes a session option while a game is running
function Restart-GameSession {
    if ($script:InSession) {
        Exit-GameSession
        Enter-GameSession
    }
}

# ---------- Steam / CS2 locations ----------
function Get-Cs2Layout {
    $dir = $null
    try { $dir = Find-CS2Folder } catch { }
    $r = @{ Win64 = $dir; Exe = $null; Game = $null; Csgo = $null; Cfg = $null }
    if ($dir) {
        $r.Exe = Join-Path $dir 'cs2.exe'
        $game = [System.IO.Path]::GetFullPath((Join-Path $dir '..\..'))
        $r.Game = $game
        $r.Csgo = Join-Path $game 'csgo'
        $r.Cfg = Join-Path $r.Csgo 'cfg'
    }
    return $r
}

function Get-SteamRoot {
    foreach ($k in @(
        @{ Key = 'HKCU:\Software\Valve\Steam';             Val = 'SteamPath' },
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; Val = 'InstallPath' }
    )) {
        try {
            $v = (Get-ItemProperty -Path $k.Key -Name $k.Val -ErrorAction Stop).($k.Val)
            if ($v) {
                $p = ([string]$v) -replace '/', '\'
                if (Test-Path $p) { return $p }
            }
        } catch { }
    }
    $pf = Join-Path ${env:ProgramFiles(x86)} 'Steam'
    if (Test-Path $pf) { return $pf }
    return $null
}

# Steam accounts on this PC that have CS2 settings (most recently used first)
function Get-SteamAccounts {
    $root = Get-SteamRoot
    $list = @()
    if (-not $root) { return $list }
    $ud = Join-Path $root 'userdata'
    if (-not (Test-Path $ud)) { return $list }
    foreach ($d in @(Get-ChildItem -Path $ud -Directory -ErrorAction SilentlyContinue)) {
        $g = Join-Path $d.FullName '730'
        if (-not (Test-Path $g)) { continue }
        $local = Join-Path $g 'local'
        $remote = Join-Path $g 'remote'
        $stamp = $d.LastWriteTime
        foreach ($probe in @((Join-Path $local 'cfg'), (Join-Path $remote 'cfg'))) {
            if (Test-Path $probe) {
                $t = (Get-Item $probe).LastWriteTime
                if ($t -gt $stamp) { $stamp = $t }
            }
        }
        $list += [pscustomobject]@{ Id = $d.Name; Local = $local; Remote = $remote; Last = $stamp }
    }
    return @($list | Sort-Object Last -Descending)
}

# ---------- CS2 settings backup / restore ----------
function Get-BackupDir {
    $dir = Join-Path $script:AppDir 'backups'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return $dir
}

function Get-Cs2BackupMap($Account, $Layout) {
    $maps = @(
        @{ Rel = 'local\cfg';               Path = (Join-Path $Account.Local 'cfg') },
        @{ Rel = 'local\cs2_video.txt';     Path = (Join-Path $Account.Local 'cs2_video.txt') },
        @{ Rel = 'local\cs2_video.txt.bak'; Path = (Join-Path $Account.Local 'cs2_video.txt.bak') },
        @{ Rel = 'remote\cfg';              Path = (Join-Path $Account.Remote 'cfg') }
    )
    if ($Layout.Cfg) { $maps += @{ Rel = 'game_cfg\autoexec.cfg'; Path = (Join-Path $Layout.Cfg 'autoexec.cfg') } }
    return $maps
}

function New-Cs2Backup([string]$AccountId, [string]$Tag = '') {
    $acc = @(Get-SteamAccounts) | Where-Object { $_.Id -eq $AccountId } | Select-Object -First 1
    if (-not $acc) { throw 'The Steam account folder for CS2 was not found.' }
    $layout = Get-Cs2Layout
    $stage = Join-Path ([System.IO.Path]::GetTempPath()) ('cs2tility_bk_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    try {
        $n = 0
        foreach ($m in @(Get-Cs2BackupMap $acc $layout)) {
            if (-not (Test-Path -LiteralPath $m.Path)) { continue }
            $dst = Join-Path $stage $m.Rel
            $parent = Split-Path $dst
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            Copy-Item -LiteralPath $m.Path -Destination $dst -Recurse -Force
            $n++
        }
        if ($n -eq 0) { throw 'No CS2 settings files were found to back up.' }
        $suffix = if ($Tag) { '_' + $Tag } else { '' }
        $zip = Join-Path (Get-BackupDir) ('cs2_settings_{0}_{1}{2}.zip' -f $AccountId, (Get-Date -Format 'yyyyMMdd_HHmmss'), $suffix)
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -Force
        Write-Log "CS2 settings backed up to $zip ($n item(s))."
        return $zip
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Restore-Cs2Backup([string]$ZipPath, [string]$AccountId) {
    $acc = @(Get-SteamAccounts) | Where-Object { $_.Id -eq $AccountId } | Select-Object -First 1
    if (-not $acc) { throw 'The Steam account folder for CS2 was not found.' }
    $layout = Get-Cs2Layout
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('cs2tility_rs_' + [guid]::NewGuid().ToString('N'))
    try {
        Expand-Archive -LiteralPath $ZipPath -DestinationPath $tmp -Force
        $n = 0
        foreach ($m in @(Get-Cs2BackupMap $acc $layout)) {
            $src = Join-Path $tmp $m.Rel
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $item = Get-Item -LiteralPath $src
            if ($item.PSIsContainer) {
                if (-not (Test-Path $m.Path)) { New-Item -ItemType Directory -Path $m.Path -Force | Out-Null }
                Copy-Item -Path (Join-Path $src '*') -Destination $m.Path -Recurse -Force
            } else {
                $parent = Split-Path $m.Path
                if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Copy-Item -LiteralPath $src -Destination $m.Path -Force
            }
            $n++
        }
        if ($n -eq 0) { throw 'The backup file does not contain CS2 settings.' }
        Write-Log "CS2 settings restored from $ZipPath ($n item(s))."
        return $n
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- CS2 launch options + autoexec data ----------
# Only options that are reported to work in CS2 today. CS:GO-era -novid, -tickrate and -freq are ignored by CS2.
$script:LaunchDefs = @(
    @{ Key = 'console';  Text = '-console';                     Desc = 'Open the developer console from the start.' },
    @{ Key = 'high';     Text = '-high';                        Desc = 'Ask Windows for high CPU priority (the Apps page can do the same).' },
    @{ Key = 'nojoy';    Text = '-nojoy';                       Desc = 'Skip joystick/gamepad support.' },
    @{ Key = 'thirdp';   Text = '-allow_third_party_software';  Desc = 'Needed for overlays such as GeForce Overlay or the Adrenalin HUD.' },
    @{ Key = 'softpart'; Text = '-softparticlesdefaultoff';     Desc = 'Turn soft particles off by default.' },
    @{ Key = 'exec';     Text = '+exec autoexec';               Desc = 'Run autoexec.cfg at startup (only if yours is not loading by itself).' }
)

$script:AutoexecPresets = @(
    @{ Cmd = 'fps_max 0';                                      Desc = 'Remove the FPS cap (also turn VSync off in the video settings).' },
    @{ Cmd = 'cl_showfps 1';                                   Desc = 'Show the FPS counter (2 adds frame time).' },
    @{ Cmd = 'cl_hud_telemetry_ping_show 2';                   Desc = 'Always show ping (0 = never, 1 = only when poor, 2 = always).' },
    @{ Cmd = 'cl_hud_telemetry_frametime_show 2';              Desc = 'Always show frame time.' },
    @{ Cmd = 'cl_hud_telemetry_net_misdelivery_show 1';        Desc = 'Warn when packets are lost or delivered late.' },
    @{ Cmd = 'cl_hud_telemetry_serverrecvmargin_graph_show 1'; Desc = 'Show the server receive margin graph (connection stability).' },
    @{ Cmd = 'rate 786432';                                    Desc = 'Network bandwidth "Unrestricted" (same as the in-game option).' },
    @{ Cmd = 'snd_mute_losefocus 0';                           Desc = 'Keep game audio when you alt-tab.' },
    @{ Cmd = 'cl_disable_ragdolls 1';                          Desc = 'Disable ragdoll animation (small FPS gain).' },
    @{ Cmd = 'host_writeconfig';                               Desc = 'Save settings to disk (always kept as the last line).' }
)
# ---------- Theme and UI helpers ----------
function New-Color([string]$Hex) { return [System.Drawing.ColorTranslator]::FromHtml($Hex) }

$script:C = @{
    Nav        = (New-Color '#12151C')
    NavHover   = (New-Color '#1C212B')
    NavSel     = (New-Color '#262D3A')
    NavText    = (New-Color '#B7C0CD')
    Accent     = (New-Color '#FF9A1F')
    AccentDark = (New-Color '#E3840A')
    AccentText = (New-Color '#1B1200')
    Content    = (New-Color '#F2F4F7')
    Card       = (New-Color '#FFFFFF')
    Border     = (New-Color '#DCE0E6')
    Text       = (New-Color '#1B2430')
    Muted      = (New-Color '#667085')
    Good       = (New-Color '#1E9E55')
    Warn       = (New-Color '#C77F00')
    Bad        = (New-Color '#C8303B')
    Footer     = (New-Color '#E6E9EE')
}

$script:Ui = @{}          # named controls
$script:Pages = @{}       # page name -> panel
$script:PageOnShow = @{}  # page name -> scriptblock run when the page is shown
$script:NavButtons = @{}
$script:CurrentPage = $null
$script:ShellReady = $false

function New-UiFont([float]$Size = 9.5, [bool]$Bold = $false, [string]$Family = 'Segoe UI') {
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    return (New-Object System.Drawing.Font($Family, [single]$Size, $style))
}

function New-UiLabel([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [float]$Size = 9.5, [bool]$Bold = $false, $Color = $null) {
    $l = New-Object System.Windows.Forms.Label
    $l.AutoSize = $false
    $l.UseMnemonic = $false
    $l.Text = $Text
    $l.SetBounds($X, $Y, $W, $H)
    $l.Font = New-UiFont $Size $Bold
    $l.ForeColor = $(if ($Color) { $Color } else { $script:C.Text })
    $l.BackColor = [System.Drawing.Color]::Transparent
    return $l
}

function Set-UiButtonStyle($b, [bool]$Primary = $false) {
    $b.FlatStyle = 'Flat'
    $b.UseVisualStyleBackColor = $false
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.Font = New-UiFont 9.5 $false
    if ($Primary) {
        $b.BackColor = $script:C.Accent
        $b.ForeColor = $script:C.AccentText
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = $script:C.AccentDark
    } else {
        $b.BackColor = [System.Drawing.Color]::White
        $b.ForeColor = $script:C.Text
        $b.FlatAppearance.BorderSize = 1
        $b.FlatAppearance.BorderColor = $script:C.Border
        $b.FlatAppearance.MouseOverBackColor = (New-Color '#EEF1F5')
    }
}

function New-UiButton([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 32, [bool]$Primary = $false) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.SetBounds($X, $Y, $W, $H)
    Set-UiButtonStyle $b $Primary
    return $b
}

function New-UiCheck([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 24) {
    $c = New-Object System.Windows.Forms.CheckBox
    $c.AutoSize = $false
    $c.Text = $Text
    $c.SetBounds($X, $Y, $W, $H)
    $c.Font = New-UiFont 9.5 $false
    $c.ForeColor = $script:C.Text
    $c.BackColor = [System.Drawing.Color]::Transparent
    $c.Cursor = [System.Windows.Forms.Cursors]::Hand
    return $c
}

function New-UiCard([string]$Title, [int]$X, [int]$Y, [int]$W, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.SetBounds($X, $Y, $W, $H)
    $p.BackColor = $script:C.Card
    $p.Anchor = 'Top,Left,Right'
    $p.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen($script:C.Border)
        $e.Graphics.DrawRectangle($pen, 0, 0, ($s.Width - 1), ($s.Height - 1))
        $pen.Dispose()
    })
    $p.Add_Resize({ param($s, $e) $s.Invalidate() })
    if ($Title) {
        $t = New-UiLabel $Title 16 12 ($W - 32) 24 11 $true
        $t.Anchor = 'Top,Left,Right'
        $p.Controls.Add($t)
    }
    return $p
}

function New-UiPage([string]$Name, [bool]$Scroll = $true) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = $script:UiHost.ClientSize
    $p.BackColor = $script:C.Content
    $p.AutoScroll = $Scroll
    $p.Visible = $false
    $script:UiHost.Controls.Add($p)
    $p.Dock = 'Fill'
    $script:Pages[$Name] = $p
    return $p
}

function Set-DoubleBuffered($Control) {
    try {
        $Control.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($Control, $true, $null)
    } catch { }
}

function Open-Folder([string]$Path) {
    try {
        if ($Path -and (Test-Path $Path)) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $Path) }
        else { [void][System.Windows.Forms.MessageBox]::Show($form, "That folder was not found:`n$Path", 'cs2tility') }
    } catch { Write-Log "Could not open $Path : $($_.Exception.Message)" }
}

function Show-Info([string]$Text, [string]$Title = 'cs2tility') {
    [void][System.Windows.Forms.MessageBox]::Show($form, $Text, $Title)
}

# ---------- Shell: sidebar, header, pages ----------
$script:PageInfo = @{
    Dashboard = @{ Title = 'Dashboard';        Sub = 'What cs2tility is doing right now.' }
    Apps      = @{ Title = 'Apps';             Sub = 'Programs to watch: vibrance, CPU cores and priority per app.' }
    CS2       = @{ Title = 'Counter-Strike 2'; Sub = 'Launch options, autoexec.cfg, folders and settings backup.' }
    Crosshair = @{ Title = 'Crosshair';        Sub = 'Design your crosshair with a live preview and load popular presets.' }
    Viewmodel = @{ Title = 'Viewmodel & FOV';  Sub = 'Weapon FOV and position with a preview and pro presets.' }
    Tweaks    = @{ Title = 'Tweaks';           Sub = 'Well-known Windows gaming tweaks. Everything here can be undone.' }
    Network   = @{ Title = 'Network';          Sub = 'Live latency, jitter and packet loss.' }
    Regions   = @{ Title = 'Regions';          Sub = 'Choose which Valve datacenters CS2 may use.' }
    Logs      = @{ Title = 'Logs';             Sub = 'What cs2tility has been doing.' }
    About     = @{ Title = 'About';            Sub = '' }
}
$script:NavOrder = @('Dashboard', 'Apps', 'CS2', 'Crosshair', 'Viewmodel', 'Tweaks', 'Network', 'Regions', 'Logs', 'Settings', 'About')

function Show-Page([string]$Name) {
    if (-not $script:Pages.ContainsKey($Name)) { return }
    foreach ($k in @($script:Pages.Keys)) { $script:Pages[$k].Visible = ($k -eq $Name) }
    $script:CurrentPage = $Name
    foreach ($k in @($script:NavButtons.Keys)) {
        $b = $script:NavButtons[$k]
        if ($k -eq $Name) {
            $b.BackColor = $script:C.NavSel
            $b.ForeColor = [System.Drawing.Color]::White
            $script:UiNavBar.Top = $b.Top
            $script:UiNavBar.Visible = $true
        } else {
            $b.BackColor = $script:C.Nav
            $b.ForeColor = $script:C.NavText
        }
    }
    $info = $script:PageInfo[$Name]
    if ($info) {
        $script:Ui.HdrTitle.Text = $info.Title
        $script:Ui.HdrSub.Text = $info.Sub
    }
    if ($script:PageOnShow.ContainsKey($Name)) {
        try { & $script:PageOnShow[$Name] } catch { Write-Log "Page '$Name' refresh failed: $($_.Exception.Message)" }
    }
}

function Update-ShellStatus {
    if (-not $script:ShellReady) { return }
    $pill = $script:Ui.Pill
    if ($script:Active -and $null -ne $script:AppliedLevel) {
        $pill.Text = "  Vibrance active: $($script:AppliedLevel)%"
        $pill.BackColor = $script:C.Good
        $pill.ForeColor = [System.Drawing.Color]::White
    } else {
        $pill.Text = '  Stock settings'
        $pill.BackColor = (New-Color '#D5DAE2')
        $pill.ForeColor = $script:C.Text
    }
    if ($script:CurrentPage -eq 'Dashboard') { try { Update-Dashboard } catch { } }
}

function Initialize-Shell {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $W = [Math]::Min(1160, $wa.Width - 40)
    $H = [Math]::Min(780, $wa.Height - 40)
    $navW = 208
    $hdrH = 72
    $ftrH = 28

    $form.Text = "cs2tility v$($script:AppVersion)"
    $form.Font = New-UiFont 9.5 $false
    $form.BackColor = $script:C.Content
    $form.ClientSize = New-Object System.Drawing.Size($W, $H)
    $minW = [Math]::Min(980, $W)
    $minH = [Math]::Min(640, $H)
    $form.MinimumSize = New-Object System.Drawing.Size($minW, $minH)

    # --- sidebar ---
    $nav = New-Object System.Windows.Forms.Panel
    $nav.SetBounds(0, 0, $navW, ($H - $ftrH))
    $nav.BackColor = $script:C.Nav
    $nav.Anchor = 'Top,Bottom,Left'

    $pic = New-Object System.Windows.Forms.PictureBox
    $pic.SetBounds(18, 20, 36, 36)
    $pic.SizeMode = 'Zoom'
    $pic.BackColor = [System.Drawing.Color]::Transparent
    try { $pic.Image = $script:Tray.Icon.ToBitmap() } catch { }
    $nav.Controls.Add($pic)
    $t1 = New-UiLabel 'cs2tility' 62 18 130 26 15 $true ([System.Drawing.Color]::White)
    $t2 = New-UiLabel "v$($script:AppVersion)" 64 44 130 18 8.5 $false (New-Color '#7F8A9B')
    $nav.Controls.AddRange(@($t1, $t2))

    $script:UiNavBar = New-Object System.Windows.Forms.Panel
    $script:UiNavBar.SetBounds(0, 0, 4, 42)
    $script:UiNavBar.BackColor = $script:C.Accent
    $script:UiNavBar.Visible = $false

    $y = 90
    foreach ($key in $script:NavOrder) {
        $label = switch ($key) { 'CS2' { 'Counter-Strike 2' } 'Viewmodel' { 'Viewmodel / FOV' } default { $key } }
        $b = New-Object System.Windows.Forms.Button
        $b.SetBounds(0, $y, $navW, 42)
        $b.Text = '    ' + $label
        $b.Tag = $key
        $b.TextAlign = 'MiddleLeft'
        $b.FlatStyle = 'Flat'
        $b.UseVisualStyleBackColor = $false
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = $script:C.NavHover
        $b.FlatAppearance.MouseDownBackColor = $script:C.NavSel
        $b.BackColor = $script:C.Nav
        $b.ForeColor = $script:C.NavText
        $b.Font = New-UiFont 10 $false
        $b.Cursor = [System.Windows.Forms.Cursors]::Hand
        $b.Add_Click({
            param($s, $e)
            $k = [string]$s.Tag
            if ($k -eq 'Settings') { try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } }
            else { Show-Page $k }
        })
        $nav.Controls.Add($b)
        $script:NavButtons[$key] = $b
        $y += 44
    }
    $nav.Controls.Add($script:UiNavBar)
    $script:UiNavBar.BringToFront()
    $script:NavButtons.Remove('Settings')   # Settings opens a dialog and is never the "current" page

    # --- header ---
    $hdr = New-Object System.Windows.Forms.Panel
    $hdr.SetBounds($navW, 0, ($W - $navW), $hdrH)
    $hdr.BackColor = $script:C.Content
    $hdr.Anchor = 'Top,Left,Right'
    $script:Ui.HdrTitle = New-UiLabel '' 24 12 520 32 18 $true
    $script:Ui.HdrSub = New-UiLabel '' 26 46 640 20 9.5 $false $script:C.Muted
    $pill = New-UiLabel '' ($W - $navW - 262) 22 240 30 9.5 $true
    $pill.TextAlign = 'MiddleLeft'
    $pill.Anchor = 'Top,Right'
    $pill.BackColor = (New-Color '#D5DAE2')
    $script:Ui.Pill = $pill
    $hdr.Controls.AddRange(@($script:Ui.HdrTitle, $script:Ui.HdrSub, $pill))

    # --- footer (status line) ---
    $ftr = New-Object System.Windows.Forms.Panel
    $ftr.SetBounds(0, ($H - $ftrH), $W, $ftrH)
    $ftr.BackColor = $script:C.Footer
    $ftr.Anchor = 'Bottom,Left,Right'
    $script:StatusLabel.SetBounds(14, 5, ($W - 28), 20)
    $script:StatusLabel.Font = New-UiFont 9 $false
    $script:StatusLabel.ForeColor = $script:C.Muted
    $script:StatusLabel.BackColor = [System.Drawing.Color]::Transparent
    $script:StatusLabel.Anchor = 'Top,Left,Right'
    $ftr.Controls.Add($script:StatusLabel)

    # --- content area ---
    $script:UiHost = New-Object System.Windows.Forms.Panel
    $script:UiHost.SetBounds($navW, $hdrH, ($W - $navW), ($H - $hdrH - $ftrH))
    $script:UiHost.BackColor = $script:C.Content
    $script:UiHost.Anchor = 'Top,Bottom,Left,Right'

    $form.Controls.AddRange(@($script:UiHost, $hdr, $nav, $ftr))

    foreach ($builder in @('Build-DashboardPage', 'Build-AppsPage', 'Build-Cs2Page', 'Build-CrosshairPage', 'Build-ViewmodelPage', 'Build-TweaksPage', 'Build-NetworkPage', 'Build-RegionsPage', 'Build-LogsPage', 'Build-AboutPage')) {
        try { & $builder } catch { Write-Log "UI page failed ($builder): $($_.Exception.Message)" }
    }

    $script:ShellReady = $true
    Show-Page 'Dashboard'
    Update-ShellStatus

    # The 1-second refresh timers only run while the window is visible
    $form.Add_VisibleChanged({
        $vis = [bool]$form.Visible
        try { $script:DashTimer.Enabled = $vis; $script:NetTimer.Enabled = $vis } catch { }
        if ($vis -and $script:CurrentPage) { try { Show-Page $script:CurrentPage } catch { } }
    })
    $script:DashTimer.Enabled = [bool]$form.Visible
    $script:NetTimer.Enabled = [bool]$form.Visible
}

# ---------- Dashboard ----------
$script:CpuPrev = @{}
$script:GpuSummaryCache = $null
$script:DashBlocks = $null
$script:DashTick = 0

function Get-GpuSummary {
    if ($null -ne $script:GpuSummaryCache) { return $script:GpuSummaryCache }
    $names = @()
    try {
        $names = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop | ForEach-Object { [string]$_.Name } | Where-Object { $_ })
    } catch { }
    $parts = @()
    $nv = @($names | Where-Object { $_ -match 'NVIDIA' })
    if ($nv.Count -gt 0) { $parts += $nv[0] }
    if ($script:AmdAvailable -and $script:AmdGpuName) { $parts += $script:AmdGpuName }
    if ($parts.Count -eq 0 -and $names.Count -gt 0) { $parts += $names[0] }
    $script:GpuSummaryCache = ($parts -join ' + ')
    return $script:GpuSummaryCache
}

function Get-LatencyStats([int[]]$Samples) {
    $ok = @($Samples | Where-Object { $_ -ge 0 })
    $r = @{ Count = $Samples.Count; Ok = $ok.Count; Current = $null; Avg = $null; Min = $null; Max = $null; Jitter = $null; Loss = $null }
    if ($Samples.Count -gt 0) {
        $last = $Samples[$Samples.Count - 1]
        $r.Current = $last
        $r.Loss = [Math]::Round(100.0 * ($Samples.Count - $ok.Count) / $Samples.Count, 1)
    }
    if ($ok.Count -gt 0) {
        $m = $ok | Measure-Object -Average -Minimum -Maximum
        $r.Avg = [Math]::Round($m.Average, 1)
        $r.Min = [int]$m.Minimum
        $r.Max = [int]$m.Maximum
        if ($ok.Count -gt 1) {
            $sum = 0.0
            for ($i = 1; $i -lt $ok.Count; $i++) { $sum += [Math]::Abs($ok[$i] - $ok[$i - 1]) }
            $r.Jitter = [Math]::Round($sum / ($ok.Count - 1), 1)
        } else { $r.Jitter = 0 }
    }
    return $r
}

function Build-DashboardPage {
    $page = New-UiPage 'Dashboard'
    $U = $script:Ui

    $tiles = @(
        @{ Key = 'Vib'; Title = 'VIBRANCE' },
        @{ Key = 'Lat'; Title = 'LATENCY' },
        @{ Key = 'Blk'; Title = 'REGION BLOCKS' },
        @{ Key = 'Ses'; Title = 'GAME SESSION' }
    )
    $tileW = 212
    $i = 0
    foreach ($t in $tiles) {
        $card = New-UiCard '' (24 + $i * ($tileW + 12)) 16 $tileW 116
        $card.Anchor = 'Top,Left'
        $cap = New-UiLabel $t.Title 14 12 ($tileW - 28) 18 8 $true $script:C.Muted
        $big = New-UiLabel '-' 14 32 ($tileW - 28) 40 22 $true
        $sub = New-UiLabel '' 14 76 ($tileW - 28) 34 8.5 $false $script:C.Muted
        $card.Controls.AddRange(@($cap, $big, $sub))
        $page.Controls.Add($card)
        $U["$($t.Key)Big"] = $big
        $U["$($t.Key)Sub"] = $sub
        $i++
    }

    # Counter-Strike 2 card
    $cs = New-UiCard 'Counter-Strike 2' 24 148 (4 * $tileW + 36) 150
    $U.CsStatus = New-UiLabel '' 16 42 700 26 13 $true
    $U.CsDetail = New-UiLabel '' 16 70 700 22 9.5 $false $script:C.Muted
    $btnLaunch = New-UiButton 'Launch CS2' 16 104 130 32 $true
    $btnAddDash = New-UiButton 'Add CS2 to my list' 156 104 170 32
    $btnReg = New-UiButton 'Region Selector' 336 104 150 32
    $btnLaunch.Add_Click({ Start-Cs2 })
    $btnAddDash.Add_Click({ Add-Cs2Auto })
    $btnReg.Add_Click({ try { Show-RegionSelector } catch { Write-Log "Region selector error: $($_.Exception.Message)" } })
    $cs.Controls.AddRange(@($U.CsStatus, $U.CsDetail, $btnLaunch, $btnAddDash, $btnReg))
    $page.Controls.Add($cs)

    # Watched apps
    $wc = New-UiCard 'Watched apps' 24 314 (4 * $tileW + 36) 280
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.GridLines = $false
    $lv.HideSelection = $true
    $lv.BorderStyle = 'None'
    $lv.Font = New-UiFont 9.5 $false
    foreach ($col in @(@('Process', 150), @('Status', 90), @('PID', 70), @('CPU', 70), @('Memory', 90), @('Priority', 100), @('Running for', 110))) {
        [void]$lv.Columns.Add($col[0], $col[1])
    }
    $lv.SetBounds(16, 46, (4 * $tileW + 36 - 32), 218)
    $lv.Anchor = 'Top,Left,Right'
    Set-DoubleBuffered $lv
    $wc.Controls.Add($lv)
    $U.DashList = $lv
    $page.Controls.Add($wc)

    $script:PageOnShow['Dashboard'] = {
        $script:DashBlocks = $null
        Update-Dashboard
    }

    $script:DashTimer = New-Object System.Windows.Forms.Timer
    $script:DashTimer.Interval = 1000
    $script:DashTimer.Add_Tick({
        if ($script:CurrentPage -eq 'Dashboard' -and $form.Visible) {
            try { Update-Dashboard } catch { Write-LogOnce 'dash' "Dashboard refresh failed: $($_.Exception.Message)" }
        }
    })
    $script:DashTimer.Start()
}

function Start-Cs2 {
    try {
        Start-Process 'steam://rungameid/730'
        Write-Log 'Launching CS2 through Steam.'
    } catch {
        Write-Log "Could not start CS2: $($_.Exception.Message)"
        Show-Info "Could not start CS2 through Steam:`n$($_.Exception.Message)"
    }
}

function Format-Duration([TimeSpan]$Span) {
    if ($Span.TotalHours -ge 1) { return ('{0}h {1:00}m' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes) }
    return ('{0}m {1:00}s' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds)
}

function Update-Dashboard {
    $U = $script:Ui
    if (-not $U.DashList) { return }

    # --- tiles ---
    if ($script:Active -and $null -ne $script:AppliedLevel) {
        $U.VibBig.Text = "$($script:AppliedLevel)%"
        $U.VibBig.ForeColor = $script:C.Good
    } else {
        $U.VibBig.Text = 'Stock'
        $U.VibBig.ForeColor = $script:C.Muted
    }
    $U.VibSub.Text = Get-GpuSummary

    $lat = $null
    if ($script:SysAvailable -and [LatencyMonitor]::Running) {
        $lat = Get-LatencyStats ([int[]][LatencyMonitor]::Samples())
    }
    if ($lat -and $null -ne $lat.Current) {
        if ($lat.Current -lt 0) { $U.LatBig.Text = 'lost'; $U.LatBig.ForeColor = $script:C.Bad }
        else {
            $U.LatBig.Text = "$($lat.Current) ms"
            $U.LatBig.ForeColor = $(if ($lat.Current -le 50) { $script:C.Good } elseif ($lat.Current -le 100) { $script:C.Warn } else { $script:C.Bad })
        }
        $U.LatSub.Text = "$([LatencyMonitor]::Host) - avg $($lat.Avg) ms, loss $($lat.Loss)%"
    } else {
        $U.LatBig.Text = '-'
        $U.LatBig.ForeColor = $script:C.Muted
        $U.LatSub.Text = 'Start the monitor on the Network page.'
    }

    $script:DashTick++
    if ($null -eq $script:DashBlocks -or ($script:DashTick % 60) -eq 0) {
        try {
            $st = Read-FirewallRuleState
            $script:DashBlocks = @($st.Keys | Where-Object { $st[$_].Enabled }).Count
        } catch { $script:DashBlocks = 0 }
    }
    $U.BlkBig.Text = [string]$script:DashBlocks
    $U.BlkBig.ForeColor = $(if ($script:DashBlocks -gt 0) { $script:C.Warn } else { $script:C.Muted })
    $U.BlkSub.Text = $(if ($script:DashBlocks -gt 0) { 'regions currently blocked' } else { 'no regions blocked' })

    $t = $script:Config.Tweaks
    $enabled = @()
    if ([bool]$t.PowerPlan) { $enabled += 'power plan' }
    if ([bool]$t.PointerAccel) { $enabled += 'pointer' }
    if ([bool]$t.LowerBackground) { $enabled += 'background apps' }
    if ($script:InSession) {
        $U.SesBig.Text = 'Active'
        $U.SesBig.ForeColor = $script:C.Good
    } else {
        $U.SesBig.Text = 'Idle'
        $U.SesBig.ForeColor = $script:C.Muted
    }
    $U.SesSub.Text = $(if ($enabled.Count -gt 0) { 'Tweaks: ' + ($enabled -join ', ') } else { 'No session tweaks enabled (see Tweaks).' })

    # --- watched apps ---
    $now = Get-Date
    $lv = $U.DashList
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        $cs2Running = $null
        foreach ($a in @($script:Config.Apps)) {
            $procs = @([System.Diagnostics.Process]::GetProcessesByName([string]$a.Name))
            if ($procs.Count -eq 0) {
                $it = New-Object System.Windows.Forms.ListViewItem(([string]$a.Name) + '.exe')
                foreach ($x in @('Not running', '', '', '', [string]$a.Priority, '')) { [void]$it.SubItems.Add($x) }
                $it.ForeColor = $script:C.Muted
                [void]$lv.Items.Add($it)
                continue
            }
            foreach ($p in $procs) {
                try {
                    $cpu = ''
                    $key = $p.Id
                    $total = $p.TotalProcessorTime.TotalSeconds
                    if ($script:CpuPrev.ContainsKey($key)) {
                        $prev = $script:CpuPrev[$key]
                        $dt = ($now - $prev.Time).TotalSeconds
                        if ($dt -gt 0.2) { $cpu = ('{0:0.0}%' -f (100.0 * ($total - $prev.Cpu) / ($dt * [Environment]::ProcessorCount))) }
                    }
                    $script:CpuPrev[$key] = @{ Time = $now; Cpu = $total }
                    $up = ''
                    try { $up = Format-Duration ($now - $p.StartTime) } catch { }
                    $prio = ''
                    try { $prio = [string]$p.PriorityClass } catch { }
                    $it = New-Object System.Windows.Forms.ListViewItem(([string]$a.Name) + '.exe')
                    foreach ($x in @('Running', [string]$p.Id, $cpu, ('{0:0} MB' -f ($p.WorkingSet64 / 1MB)), $prio, $up)) { [void]$it.SubItems.Add($x) }
                    $it.ForeColor = $script:C.Good
                    [void]$lv.Items.Add($it)
                    if (([string]$a.Name) -ieq 'cs2' -and -not $cs2Running) { $cs2Running = @{ Id = $p.Id; Up = $up; Prio = $prio } }
                } catch { } finally { $p.Dispose() }
            }
        }
        if ($lv.Items.Count -eq 0) {
            $it = New-Object System.Windows.Forms.ListViewItem('No apps in the list yet - add some on the Apps page.')
            $it.ForeColor = $script:C.Muted
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }

    # --- CS2 card ---
    $cs2 = @([System.Diagnostics.Process]::GetProcessesByName('cs2'))
    if ($cs2.Count -gt 0) {
        $U.CsStatus.Text = 'Counter-Strike 2 is running'
        $U.CsStatus.ForeColor = $script:C.Good
        $detail = "PID $($cs2[0].Id)"
        try { $detail += ", running for $(Format-Duration ($now - $cs2[0].StartTime))" } catch { }
        try { $detail += ", priority $($cs2[0].PriorityClass)" } catch { }
        $U.CsDetail.Text = $detail
        foreach ($p in $cs2) { $p.Dispose() }
    } else {
        $U.CsStatus.Text = 'Counter-Strike 2 is not running'
        $U.CsStatus.ForeColor = $script:C.Muted
        $U.CsDetail.Text = 'Vibrance, cores, priority and session tweaks apply as soon as a watched app starts.'
    }
    # forget CPU history of processes that are gone
    if ($script:CpuPrev.Count -gt 200) { $script:CpuPrev = @{} }
}

# ---------- Apps page (the existing list and controls, laid out in the new window) ----------
function Add-Cs2Auto {
    foreach ($a in @($script:Config.Apps)) {
        if (([string]$a.Name) -ieq 'cs2') { Show-Info 'Counter-Strike 2 (cs2.exe) is already in your list.'; return }
    }
    $dir = $null
    try { $dir = Find-CS2Folder } catch { Write-Log "CS2 lookup failed: $($_.Exception.Message)" }
    $exe = if ($dir) { Join-Path $dir 'cs2.exe' } else { $null }
    if (-not $exe -or -not (Test-Path $exe)) {
        Show-Info 'Counter-Strike 2 could not be found. Use Add... to pick cs2.exe yourself.'
        return
    }
    $apps = New-Object System.Collections.ArrayList
    foreach ($a in @($script:Config.Apps)) { [void]$apps.Add($a) }
    [void]$apps.Add([pscustomobject]@{
        Name          = 'cs2'
        Path          = $exe
        DisabledCores = [int[]]@(0)
        CoresEnabled  = $false
        Priority      = 'Default'
        Vibrance      = $true
        VibranceLevel = [int]$script:Config.TargetLevel
    })
    $script:Config.Apps = @($apps)
    $script:Config.LastPickDir = $dir
    Save-Config
    Write-Log "Added cs2.exe automatically ($exe)."
    Refresh-List
    Check-Apps
}

function Layout-AppsPage {
    $page = $script:Pages['Apps']
    if (-not $page) { return }
    $w = $page.ClientSize.Width
    $h = $page.ClientSize.Height
    if ($w -lt 400 -or $h -lt 300) { return }
    $list.SetBounds(24, 70, ($w - 48), ($h - 70 - 150))
    $lblSlider.SetBounds(24, ($h - 140), 250, 30)
    $trk.SetBounds(280, ($h - 144), ($w - 280 - 110), 40)
    $lblValue.SetBounds(($w - 100), ($h - 140), 76, 30)
    $lblHint.SetBounds(24, ($h - 96), ($w - 48), 44)
}

function Build-AppsPage {
    $page = New-UiPage 'Apps' $false
    $btnAdd.SetBounds(24, 18, 120, 36)
    $btnAddCs2 = New-UiButton 'Add CS2' 152 18 110 36
    $btnRemove.SetBounds(270, 18, 110, 36)
    $btnEdit.SetBounds(388, 18, 190, 36)
    $btnAddCs2.Add_Click({ Add-Cs2Auto })
    foreach ($b in @($btnAdd, $btnRemove, $btnEdit)) { Set-UiButtonStyle $b ($b -eq $btnAdd) }

    foreach ($c in @($list, $lblSlider, $trk, $lblValue, $lblHint, $btnAdd, $btnRemove, $btnEdit)) { $c.Anchor = 'Top,Left' }
    $lblSlider.Font = New-UiFont 9.5 $true
    $lblHint.ForeColor = $script:C.Muted
    $lblHint.TextAlign = 'TopLeft'
    $lblHint.Text = 'Click the Vibrance or Disable Cores checkbox to toggle it. Double-click Level for a slider, or any other part of a row to choose cores and priority. On AMD GPUs the level is applied as Saturation.'
    $trk.BackColor = $script:C.Content
    $lblSlider.BackColor = $script:C.Content
    $lblValue.BackColor = $script:C.Content
    $lblValue.Font = New-UiFont 11 $true
    $list.BorderStyle = 'FixedSingle'
    $list.Font = New-UiFont 9.5 $false

    $page.Controls.AddRange(@($list, $lblSlider, $trk, $lblValue, $lblHint, $btnAdd, $btnAddCs2, $btnRemove, $btnEdit))
    $page.Add_Resize({ Layout-AppsPage })
    Layout-AppsPage
    $script:PageOnShow['Apps'] = { Refresh-List; Layout-AppsPage }
}
# ---------- Counter-Strike 2 page ----------
function Get-LaunchString {
    $parts = @()
    $sel = @($script:Config.Cs2.LaunchOptions)
    foreach ($d in $script:LaunchDefs) { if ($sel -contains $d.Key) { $parts += $d.Text } }
    $fps = [int]$script:Config.Cs2.FpsMax
    if ($script:Config.Cs2.UseFpsMax -and $fps -ge 0) { $parts += "+fps_max $fps" }
    if ([bool]$script:Config.Cs2.Vulkan) { $parts += '-vulkan' }
    $extra = ([string]$script:Config.Cs2.ExtraLaunch).Trim()
    if ($extra) { $parts += $extra }
    return ($parts -join ' ')
}

function Get-AutoexecText {
    $lines = @('// Generated by cs2tility - safe to edit by hand.')
    $sel = @($script:Config.Cs2.AutoexecCmds)
    foreach ($p in $script:AutoexecPresets) {
        if ($p.Cmd -eq 'host_writeconfig') { continue }
        if ($sel -contains $p.Cmd) { $lines += $p.Cmd }
    }
    $custom = ([string]$script:Config.Cs2.CustomAutoexec) -split "`r?`n"
    foreach ($c in $custom) { if ($c.Trim()) { $lines += $c.Trim() } }
    if ([bool]$script:Config.Crosshair.Enabled) { $lines += '// crosshair'; $lines += @(Get-CrosshairCommands) }
    if ([bool]$script:Config.Viewmodel.Enabled) { $lines += '// viewmodel'; $lines += @(Get-ViewmodelCommands) }
    $lines += 'host_writeconfig'
    return ($lines -join "`r`n") + "`r`n"
}

function Get-SteamLaunchOptionsHelp { return 'In Steam: Library > right-click Counter-Strike 2 > Properties > General > Launch Options, then paste the line above.' }

function Build-Cs2Page {
    $page = New-UiPage 'CS2'
    $U = $script:Ui
    $cfg = $script:Config.Cs2
    $W = 880

    # --- Launch options card ---
    $c1 = New-UiCard 'Launch options' 24 16 $W 330
    $y = 46
    foreach ($d in $script:LaunchDefs) {
        $chk = New-UiCheck ("{0}  -  {1}" -f $d.Text, $d.Desc) 16 $y ($W - 32)
        $chk.Tag = $d.Key
        $chk.Checked = (@($cfg.LaunchOptions) -contains $d.Key)
        $chk.Add_CheckedChanged({
            param($s, $e)
            $k = [string]$s.Tag
            $cur = @($script:Config.Cs2.LaunchOptions | Where-Object { $_ -ne $k })
            if ($s.Checked) { $cur += $k }
            $script:Config.Cs2.LaunchOptions = [string[]]$cur
            Save-Config
            Update-LaunchPreview
        })
        $c1.Controls.Add($chk)
        $y += 26
    }
    $U.ChkFps = New-UiCheck 'Cap FPS with +fps_max' 16 $y 190
    $U.ChkFps.Checked = [bool]$cfg.UseFpsMax
    $U.NumFps = New-Object System.Windows.Forms.NumericUpDown
    $U.NumFps.SetBounds(212, ($y - 1), 80, 26)
    $U.NumFps.Minimum = 0
    $U.NumFps.Maximum = 1000
    $U.NumFps.Value = [Math]::Max(0, [Math]::Min(1000, [int]$cfg.FpsMax))
    $lblF = New-UiLabel '0 = uncapped. A common choice is a little above your monitor refresh rate.' 302 ($y + 2) 560 22 9 $false $script:C.Muted
    $U.ChkFps.Add_CheckedChanged({ $script:Config.Cs2.UseFpsMax = [bool]$script:Ui.ChkFps.Checked; Save-Config; Update-LaunchPreview })
    $U.NumFps.Add_ValueChanged({ $script:Config.Cs2.FpsMax = [int]$script:Ui.NumFps.Value; Save-Config; Update-LaunchPreview })
    $c1.Controls.AddRange(@($U.ChkFps, $U.NumFps, $lblF))
    $y += 30
    $U.ChkVulkan = New-UiCheck '-vulkan  -  Use the Vulkan renderer instead of DirectX 11 (can help on some systems, hurt on others; test it).' 16 $y ($W - 32)
    $U.ChkVulkan.Checked = [bool]$cfg.Vulkan
    $U.ChkVulkan.Add_CheckedChanged({ $script:Config.Cs2.Vulkan = [bool]$script:Ui.ChkVulkan.Checked; Save-Config; Update-LaunchPreview })
    $c1.Controls.Add($U.ChkVulkan)
    $y += 30
    $c1.Controls.Add((New-UiLabel 'Extra options:' 16 ($y + 3) 100 22 9.5))
    $U.TxtExtra = New-Object System.Windows.Forms.TextBox
    $U.TxtExtra.SetBounds(120, $y, ($W - 136), 26)
    $U.TxtExtra.Text = [string]$cfg.ExtraLaunch
    $U.TxtExtra.Add_TextChanged({ $script:Config.Cs2.ExtraLaunch = [string]$script:Ui.TxtExtra.Text; Save-Config; Update-LaunchPreview })
    $c1.Controls.Add($U.TxtExtra)
    $y += 36
    $U.TxtLaunch = New-Object System.Windows.Forms.TextBox
    $U.TxtLaunch.SetBounds(16, $y, ($W - 190), 26)
    $U.TxtLaunch.ReadOnly = $true
    $U.TxtLaunch.BackColor = (New-Color '#F6F7F9')
    $U.TxtLaunch.Font = New-UiFont 9.5 $false 'Consolas'
    $btnCopy = New-UiButton 'Copy' ($W - 164) ($y - 2) 70 30 $true
    $btnCopy.Add_Click({
        try { [System.Windows.Forms.Clipboard]::SetText([string]$script:Ui.TxtLaunch.Text); Show-Info ("Copied.`n`n" + (Get-SteamLaunchOptionsHelp)) } catch { }
    })
    $btnHelp = New-UiButton 'Steam...' ($W - 88) ($y - 2) 72 30
    $btnHelp.Add_Click({ Show-Info ((Get-SteamLaunchOptionsHelp) + "`n`nNote: -novid, -tickrate and -freq were CS:GO options and are ignored by CS2, so they are not offered here.") })
    $c1.Controls.AddRange(@($U.TxtLaunch, $btnCopy, $btnHelp))
    $c1.Height = $y + 46
    $page.Controls.Add($c1)

    # --- autoexec card ---
    $top = $c1.Bottom + 16
    $c2 = New-UiCard 'autoexec.cfg builder' 24 $top $W 100
    $y = 46
    foreach ($p in $script:AutoexecPresets) {
        if ($p.Cmd -eq 'host_writeconfig') { continue }
        $chk = New-UiCheck ("{0}  -  {1}" -f $p.Cmd, $p.Desc) 16 $y ($W - 32)
        $chk.Tag = $p.Cmd
        $chk.Checked = (@($cfg.AutoexecCmds) -contains $p.Cmd)
        $chk.Add_CheckedChanged({
            param($s, $e)
            $k = [string]$s.Tag
            $cur = @($script:Config.Cs2.AutoexecCmds | Where-Object { $_ -ne $k })
            if ($s.Checked) { $cur += $k }
            $script:Config.Cs2.AutoexecCmds = [string[]]$cur
            Save-Config
        })
        $c2.Controls.Add($chk)
        $y += 26
    }
    $c2.Controls.Add((New-UiLabel 'Your own commands (one per line):' 16 ($y + 4) 400 20 9.5 $true))
    $y += 28
    $U.TxtCustom = New-Object System.Windows.Forms.TextBox
    $U.TxtCustom.Multiline = $true
    $U.TxtCustom.ScrollBars = 'Vertical'
    $U.TxtCustom.SetBounds(16, $y, ($W - 32), 80)
    $U.TxtCustom.Font = New-UiFont 9.5 $false 'Consolas'
    $U.TxtCustom.Text = ([string]$cfg.CustomAutoexec) -replace "`r?`n", "`r`n"
    $U.TxtCustom.Add_TextChanged({ $script:Config.Cs2.CustomAutoexec = [string]$script:Ui.TxtCustom.Text; Save-Config })
    $c2.Controls.Add($U.TxtCustom)
    $y += 90
    $btnWrite = New-UiButton 'Write autoexec.cfg' 16 $y 170 32 $true
    $btnPrev = New-UiButton 'Preview' 194 $y 100 32
    $btnOpenCfg = New-UiButton 'Open cfg folder' 302 $y 140 32
    $U.AutoexecNote = New-UiLabel '' 452 ($y + 6) ($W - 468) 22 9 $false $script:C.Muted
    $btnWrite.Add_Click({ Write-AutoexecFile })
    $btnPrev.Add_Click({ Show-Info (Get-AutoexecText) 'autoexec.cfg preview' })
    $btnOpenCfg.Add_Click({ $l = Get-Cs2Layout; if ($l.Cfg) { Open-Folder $l.Cfg } else { Show-Info 'CS2 folder not found.' } })
    $c2.Controls.AddRange(@($btnWrite, $btnPrev, $btnOpenCfg, $U.AutoexecNote))
    $c2.Height = $y + 50
    $page.Controls.Add($c2)

    # --- folders + backup card ---
    $top = $c2.Bottom + 16
    $c3 = New-UiCard 'Folders and settings backup' 24 $top $W 190
    $c3.Controls.Add((New-UiLabel 'Backups include your CS2 config, video settings and autoexec.cfg. A backup is also made automatically before a restore.' 16 40 ($W - 32) 22 9 $false $script:C.Muted))
    $c3.Controls.Add((New-UiLabel 'Steam account:' 16 74 110 22 9.5))
    $U.CmbAcc = New-Object System.Windows.Forms.ComboBox
    $U.CmbAcc.DropDownStyle = 'DropDownList'
    $U.CmbAcc.SetBounds(130, 71, 260, 26)
    $c3.Controls.Add($U.CmbAcc)
    $bBk = New-UiButton 'Back up now' 16 110 130 32 $true
    $bRs = New-UiButton 'Restore...' 154 110 110 32
    $bBd = New-UiButton 'Open backups' 272 110 130 32
    $bG = New-UiButton 'Game folder' 410 110 120 32
    $bU = New-UiButton 'Userdata folder' 538 110 140 32
    $U.BackupNote = New-UiLabel '' 16 152 ($W - 32) 22 9 $false $script:C.Muted
    $bBk.Add_Click({
        try {
            $id = [string]$script:Ui.CmbAcc.SelectedItem
            if (-not $id) { Show-Info 'No Steam account with CS2 settings was found.'; return }
            $zip = New-Cs2Backup $id
            $script:Ui.BackupNote.Text = "Saved: $zip"
        } catch { Show-Info "Backup failed:`n$($_.Exception.Message)" }
    })
    $bRs.Add_Click({
        try {
            $id = [string]$script:Ui.CmbAcc.SelectedItem
            if (-not $id) { Show-Info 'No Steam account with CS2 settings was found.'; return }
            $ofd = New-Object System.Windows.Forms.OpenFileDialog
            $ofd.InitialDirectory = (Get-BackupDir)
            $ofd.Filter = 'cs2tility backups (*.zip)|*.zip'
            if ($ofd.ShowDialog($form) -ne 'OK') { return }
            if ([System.Diagnostics.Process]::GetProcessesByName('cs2').Count -gt 0) {
                Show-Info 'Close Counter-Strike 2 first. It rewrites its settings when it exits and would overwrite the restore.'
                return
            }
            $ans = [System.Windows.Forms.MessageBox]::Show($form, "Restore settings from`n$($ofd.FileName)`n`nYour current settings are backed up first. Continue?", 'cs2tility', 'YesNo', 'Question')
            if ($ans -ne 'Yes') { return }
            [void](New-Cs2Backup $id 'before_restore')
            $n = Restore-Cs2Backup $ofd.FileName $id
            $script:Ui.BackupNote.Text = "Restored $n item(s)."
        } catch { Show-Info "Restore failed:`n$($_.Exception.Message)" }
    })
    $bBd.Add_Click({ Open-Folder (Get-BackupDir) })
    $bG.Add_Click({ $l = Get-Cs2Layout; if ($l.Game) { Open-Folder $l.Game } else { Show-Info 'CS2 folder not found.' } })
    $bU.Add_Click({
        $id = [string]$script:Ui.CmbAcc.SelectedItem
        $acc = @(Get-SteamAccounts) | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if ($acc) { Open-Folder (Split-Path $acc.Local) } else { Show-Info 'No Steam account with CS2 settings was found.' }
    })
    $c3.Controls.AddRange(@($bBk, $bRs, $bBd, $bG, $bU, $U.BackupNote))
    $page.Controls.Add($c3)

    $script:PageOnShow['CS2'] = {
        Update-LaunchPreview
        $U = $script:Ui
        $U.CmbAcc.Items.Clear()
        foreach ($a in @(Get-SteamAccounts)) { [void]$U.CmbAcc.Items.Add($a.Id) }
        if ($U.CmbAcc.Items.Count -gt 0) { $U.CmbAcc.SelectedIndex = 0 }
    }
}

function Update-LaunchPreview {
    if ($script:Ui.TxtLaunch) { $script:Ui.TxtLaunch.Text = Get-LaunchString }
}

function Write-AutoexecFile {
    $l = Get-Cs2Layout
    if (-not $l.Cfg) { Show-Info 'Counter-Strike 2 was not found, so autoexec.cfg cannot be written.'; return }
    try {
        if (-not (Test-Path $l.Cfg)) { New-Item -ItemType Directory -Path $l.Cfg -Force | Out-Null }
        $target = Join-Path $l.Cfg 'autoexec.cfg'
        if (Test-Path $target) {
            $first = (Get-Content -LiteralPath $target -TotalCount 1 -ErrorAction SilentlyContinue)
            if ($first -notmatch 'Generated by cs2tility') {
                $ans = [System.Windows.Forms.MessageBox]::Show($form, "An autoexec.cfg that cs2tility did not create already exists.`nIt will be saved as autoexec.cfg.bak and replaced. Continue?", 'cs2tility', 'YesNo', 'Warning')
                if ($ans -ne 'Yes') { return }
                Copy-Item -LiteralPath $target -Destination ($target + '.bak') -Force
            }
        }
        [System.IO.File]::WriteAllText($target, (Get-AutoexecText), (New-Object System.Text.UTF8Encoding($false)))
        Write-Log "autoexec.cfg written to $target."
        $script:Ui.AutoexecNote.Text = 'Written. CS2 loads autoexec.cfg at startup; use +exec autoexec if yours does not.'
    } catch { Show-Info "Could not write autoexec.cfg:`n$($_.Exception.Message)" }
}

# ---------- Tweaks page ----------
function New-TweakRow($Card, [string]$Title, [string]$Desc, [int]$Y, [scriptblock]$Get, [scriptblock]$Set) {
    $chk = New-UiCheck $Title 16 $Y 700 24
    $chk.Font = New-UiFont 9.5 $true
    $d = New-UiLabel $Desc 38 ($Y + 24) 800 34 9 $false $script:C.Muted
    $chk.Tag = @{ Set = $Set; Busy = $true }
    try { $chk.Checked = [bool](& $Get) } catch { $chk.Checked = $false }
    $chk.Tag.Busy = $false
    $chk.Add_CheckedChanged({
        param($s, $e)
        if ($s.Tag.Busy) { return }
        try { & $s.Tag.Set ([bool]$s.Checked) }
        catch {
            Write-Log "Tweak failed: $($_.Exception.Message)"
            $s.Tag.Busy = $true; $s.Checked = (-not $s.Checked); $s.Tag.Busy = $false
            Show-Info "That change could not be applied:`n$($_.Exception.Message)"
        }
    })
    $Card.Controls.AddRange(@($chk, $d))
    return $chk
}

function Build-TweaksPage {
    $page = New-UiPage 'Tweaks'
    $U = $script:Ui
    $W = 880

    $note = New-UiLabel 'Nothing here needs administrator rights or changes system-wide files. Session tweaks are applied while a watched app runs and put back when it closes. Windows options are per-user registry values you can untick at any time.' 24 14 $W 44 9.5 $false $script:C.Muted
    $page.Controls.Add($note)

    # Session tweaks
    $c1 = New-UiCard 'While a watched app is running' 24 66 $W 300
    $t = $script:Config.Tweaks
    $y = 44
    $r = New-TweakRow $c1 'Switch to the High / Ultimate performance power plan' 'Prevents CPU down-clocking and core parking during a match. Your previous plan is restored when the game closes (also after a crash or restart). Does nothing if no such plan exists on this PC.' $y { [bool]$script:Config.Tweaks.PowerPlan } { param($v) $script:Config.Tweaks.PowerPlan = $v; Save-Config; if ($v) { Restart-GameSession } elseif ($script:InSession) { Exit-GameSession; Enter-GameSession } }
    $y += 64
    $r = New-TweakRow $c1 'Turn off pointer acceleration ("Enhance pointer precision")' 'Gives 1:1 mouse movement while gaming. The original setting is restored afterwards. Only applies if it was on.' $y { [bool]$script:Config.Tweaks.PointerAccel } { param($v) $script:Config.Tweaks.PointerAccel = $v; Save-Config; if ($script:InSession) { Exit-GameSession; Enter-GameSession } }
    $y += 64
    $r = New-TweakRow $c1 'Lower the priority of background apps' 'Sets the programs listed below to Below Normal while gaming and back afterwards. Never touches CS2, Steam, or anything in your watched list.' $y { [bool]$script:Config.Tweaks.LowerBackground } { param($v) $script:Config.Tweaks.LowerBackground = $v; Save-Config; if ($script:InSession) { Exit-GameSession; Enter-GameSession } }
    $y += 64
    $c1.Controls.Add((New-UiLabel 'Background programs (process names, comma separated):' 38 $y 500 20 9))
    $U.TxtBg = New-Object System.Windows.Forms.TextBox
    $U.TxtBg.SetBounds(38, ($y + 22), ($W - 54), 26)
    $U.TxtBg.Text = [string]$t.BackgroundApps
    $U.TxtBg.Add_Leave({ $script:Config.Tweaks.BackgroundApps = [string]$script:Ui.TxtBg.Text; Save-Config })
    $c1.Controls.Add($U.TxtBg)
    $c1.Height = $y + 62
    $page.Controls.Add($c1)

    # Windows settings
    $c2 = New-UiCard 'Windows gaming settings' 24 ($c1.Bottom + 16) $W 300
    $y = 44
    $r = New-TweakRow $c2 'Windows Game Mode' 'Lets Windows prioritise the game and hold back updates and driver installs while you play. Recommended on.' $y { Get-GameModeState } { param($v) Set-GameModeState $v }
    $y += 56
    $r = New-TweakRow $c2 'Turn off Game DVR / background recording' 'Stops Xbox Game Bar capturing in the background, which can cost FPS and cause stutter. Untick to go back to the Windows default.' $y { Get-DvrOffState } { param($v) Set-DvrOffState $v }
    $y += 56
    $r = New-TweakRow $c2 'Run CS2 on the high-performance GPU' 'Laptops and hybrid-GPU PCs: sets the Windows graphics preference for cs2.exe so it never lands on the integrated GPU.' $y { $l = Get-Cs2Layout; Get-GpuPrefState $l.Exe } { param($v) $l = Get-Cs2Layout; if (-not $l.Exe) { throw 'Counter-Strike 2 was not found.' }; Set-GpuPrefState $l.Exe $v }
    $y += 56
    $r = New-TweakRow $c2 'Disable fullscreen optimizations for CS2' 'Sets the "Disable fullscreen optimizations" compatibility flag on cs2.exe. A common tweak for input lag and stutter; results vary, so test it.' $y { $l = Get-Cs2Layout; Get-FsoState $l.Exe } { param($v) $l = Get-Cs2Layout; if (-not $l.Exe) { throw 'Counter-Strike 2 was not found.' }; Set-FsoState $l.Exe $v }
    $y += 56
    $c2.Height = $y + 8
    $page.Controls.Add($c2)

    # Links
    $c3 = New-UiCard 'Related Windows settings' 24 ($c2.Bottom + 16) $W 130
    $c3.Controls.Add((New-UiLabel 'Shortcuts to the Windows pages that matter for gaming.' 16 40 ($W - 32) 20 9 $false $script:C.Muted))
    $links = @(
        @{ T = 'Graphics settings';  U = 'ms-settings:display-advanced-graphics' },
        @{ T = 'Game Mode';          U = 'ms-settings:gaming-gamemode' },
        @{ T = 'Mouse settings';     U = 'ms-settings:mousetouchpad' },
        @{ T = 'Power options';      U = 'powercfg.cpl' },
        @{ T = 'Display refresh rate'; U = 'ms-settings:display-advanced' }
    )
    $x = 16
    foreach ($l in $links) {
        $b = New-UiButton $l.T $x 70 160 32
        $b.Tag = $l.U
        $b.Add_Click({ param($s, $e) try { Start-Process ([string]$s.Tag) } catch { Show-Info 'Could not open that page.' } })
        $c3.Controls.Add($b)
        $x += 168
    }
    $page.Controls.Add($c3)
}

# ---------- Network page ----------
$script:LatencyTargets = @(
    @{ Name = 'Cloudflare (1.1.1.1)'; Host = '1.1.1.1' },
    @{ Name = 'Google (8.8.8.8)';     Host = '8.8.8.8' },
    @{ Name = 'Quad9 (9.9.9.9)';      Host = '9.9.9.9' }
)

function Build-NetworkPage {
    $page = New-UiPage 'Network'
    $U = $script:Ui
    $W = 880

    $c1 = New-UiCard 'Live latency monitor' 24 16 $W 420
    $c1.Controls.Add((New-UiLabel 'Pings a target once per second so you can spot jitter and packet loss. For a CS2 server, pick a Valve relay below (the Regions page lists the same ones).' 16 40 ($W - 32) 22 9 $false $script:C.Muted))
    $c1.Controls.Add((New-UiLabel 'Target:' 16 76 60 22 9.5))
    $U.CmbTarget = New-Object System.Windows.Forms.ComboBox
    $U.CmbTarget.DropDownStyle = 'DropDown'
    $U.CmbTarget.SetBounds(76, 73, 300, 26)
    foreach ($t in $script:LatencyTargets) { [void]$U.CmbTarget.Items.Add($t.Host) }
    $U.CmbTarget.Text = [string]$script:Config.Network.Target
    $U.BtnMon = New-UiButton 'Start' 390 70 100 32 $true
    $U.BtnMon.Add_Click({
        if (-not $script:SysAvailable) { Show-Info 'The latency monitor could not be loaded on this system. See the log.'; return }
        if ([LatencyMonitor]::Running) {
            [LatencyMonitor]::Stop()
            $script:Ui.BtnMon.Text = 'Start'
        } else {
            $h = ([string]$script:Ui.CmbTarget.Text).Trim()
            if ($h -notmatch '^[A-Za-z0-9._\-:]+$') { Show-Info 'Enter a host name or IP address.'; return }
            $script:Config.Network.Target = $h
            Save-Config
            [LatencyMonitor]::Start($h)
            $script:Ui.BtnMon.Text = 'Stop'
            Write-Log "Latency monitor started for $h." 'Debug'
        }
        Update-NetworkPage
    })
    $c1.Controls.AddRange(@($U.CmbTarget, $U.BtnMon))

    $statNames = @('Current', 'Average', 'Min', 'Max', 'Jitter', 'Loss')
    $x = 16
    foreach ($n in $statNames) {
        $cap = New-UiLabel $n.ToUpper() $x 116 130 16 8 $true $script:C.Muted
        $val = New-UiLabel '-' $x 132 130 32 16 $true
        $c1.Controls.AddRange(@($cap, $val))
        $U["Stat$n"] = $val
        $x += 140
    }

    $U.Graph = New-Object System.Windows.Forms.PictureBox
    $U.Graph.SetBounds(16, 176, ($W - 32), 230)
    $U.Graph.BackColor = (New-Color '#10141B')
    Set-DoubleBuffered $U.Graph
    $U.Graph.Add_Paint({ param($s, $e) try { Paint-LatencyGraph $e.Graphics $s.ClientSize } catch { } })
    $c1.Controls.Add($U.Graph)
    $page.Controls.Add($c1)

    $c2 = New-UiCard 'Network tools' 24 ($c1.Bottom + 16) $W 150
    $c2.Controls.Add((New-UiLabel 'Housekeeping that is safe to run any time.' 16 40 ($W - 32) 20 9 $false $script:C.Muted))
    $bDns = New-UiButton 'Flush DNS cache' 16 72 160 32
    $bDns.Add_Click({
        try { & ipconfig.exe /flushdns 2>&1 | Out-Null; Write-Log 'DNS cache flushed.'; Show-Info 'DNS cache flushed.' }
        catch { Show-Info "Could not flush DNS:`n$($_.Exception.Message)" }
    })
    $bAdp = New-UiButton 'Network connections' 184 72 170 32
    $bAdp.Add_Click({ try { Start-Process 'ncpa.cpl' } catch { } })
    $bSt = New-UiButton 'Steam network status' 362 72 170 32
    $bSt.Add_Click({ try { Start-Process 'https://steamstat.us/' } catch { } })
    $bFw = New-UiButton 'Region Selector...' 540 72 160 32 $true
    $bFw.Add_Click({ try { Show-RegionSelector } catch { Write-Log "Region selector error: $($_.Exception.Message)" } })
    $c2.Controls.AddRange(@($bDns, $bAdp, $bSt, $bFw))
    $c2.Controls.Add((New-UiLabel 'Tip: a wired connection and a router with SQM / smart queue management do far more for CS2 than any registry tweak. Old "TCP optimizer" and Nagle tweaks do not affect CS2, which uses UDP.' 16 112 ($W - 32) 34 9 $false $script:C.Muted))
    $page.Controls.Add($c2)

    $script:PageOnShow['Network'] = { Update-NetworkPage }
    $script:NetTimer = New-Object System.Windows.Forms.Timer
    $script:NetTimer.Interval = 1000
    $script:NetTimer.Add_Tick({
        if ($script:CurrentPage -eq 'Network' -and $form.Visible) { try { Update-NetworkPage } catch { } }
    })
    $script:NetTimer.Start()
}

function Update-NetworkPage {
    $U = $script:Ui
    if (-not $U.Graph) { return }
    if ($script:SysAvailable) { $U.BtnMon.Text = $(if ([LatencyMonitor]::Running) { 'Stop' } else { 'Start' }) }
    $st = $null
    if ($script:SysAvailable -and [LatencyMonitor]::Running) { $st = Get-LatencyStats ([int[]][LatencyMonitor]::Samples()) }
    $fmt = { param($v, $suffix) if ($null -eq $v) { '-' } else { "$v$suffix" } }
    if ($st) {
        $U.StatCurrent.Text = $(if ($null -ne $st.Current -and $st.Current -lt 0) { 'lost' } else { & $fmt $st.Current ' ms' })
        $U.StatAverage.Text = & $fmt $st.Avg ' ms'
        $U.StatMin.Text = & $fmt $st.Min ' ms'
        $U.StatMax.Text = & $fmt $st.Max ' ms'
        $U.StatJitter.Text = & $fmt $st.Jitter ' ms'
        $U.StatLoss.Text = & $fmt $st.Loss ' %'
        $U.StatLoss.ForeColor = $(if ($null -ne $st.Loss -and $st.Loss -gt 0) { $script:C.Bad } else { $script:C.Text })
    } else {
        foreach ($n in @('Current', 'Average', 'Min', 'Max', 'Jitter', 'Loss')) { $U["Stat$n"].Text = '-'; $U["Stat$n"].ForeColor = $script:C.Text }
    }
    $U.Graph.Invalidate()
}

function Paint-LatencyGraph($g, $size) {
    $g.SmoothingMode = 'AntiAlias'
    $w = $size.Width; $h = $size.Height
    $samples = @()
    if ($script:SysAvailable -and [LatencyMonitor]::Running) { $samples = [int[]][LatencyMonitor]::Samples() }
    $textBrush = New-Object System.Drawing.SolidBrush((New-Color '#7F8A9B'))
    $font = New-UiFont 8.5 $false
    if ($samples.Count -lt 2) {
        $g.DrawString('Press Start to begin measuring.', $font, $textBrush, 14, 12)
        $textBrush.Dispose(); $font.Dispose()
        return
    }
    $view = @($samples | Select-Object -Last 120)
    $ok = @($view | Where-Object { $_ -ge 0 })
    $max = 50
    if ($ok.Count -gt 0) { $max = [Math]::Max(50, [int]([Math]::Ceiling((($ok | Measure-Object -Maximum).Maximum * 1.2) / 10) * 10)) }
    $gridPen = New-Object System.Drawing.Pen((New-Color '#222A36'))
    foreach ($f in @(0.25, 0.5, 0.75)) {
        $yy = [single]($h * $f)
        $g.DrawLine($gridPen, [single]0, $yy, [single]$w, $yy)
    }
    $g.DrawString("$max ms", $font, $textBrush, 6, 4)
    $g.DrawString('0', $font, $textBrush, 6, ($h - 18))
    $stepX = [single]($w / [Math]::Max(1, ($view.Count - 1)))
    $linePen = New-Object System.Drawing.Pen($script:C.Accent, 2)
    $lossBrush = New-Object System.Drawing.SolidBrush((New-Color '#C8303B'))
    $prev = $null
    for ($i = 0; $i -lt $view.Count; $i++) {
        $x = [single]($i * $stepX)
        if ($view[$i] -lt 0) {
            $g.FillRectangle($lossBrush, ($x - 2), 0, 4, $h)
            $prev = $null
            continue
        }
        $y = [single]($h - 8 - ($view[$i] / [double]$max) * ($h - 24))
        if ($null -ne $prev) { $g.DrawLine($linePen, $prev.X, $prev.Y, $x, $y) }
        $prev = New-Object System.Drawing.PointF($x, $y)
    }
    $gridPen.Dispose(); $linePen.Dispose(); $lossBrush.Dispose(); $textBrush.Dispose(); $font.Dispose()
}

# ---------- Regions page (launcher for the full Region Selector window) ----------
function Build-RegionsPage {
    $page = New-UiPage 'Regions'
    $U = $script:Ui
    $W = 880
    $c = New-UiCard 'CS2 Region Selector' 24 16 $W 270
    $c.Controls.Add((New-UiLabel 'Block the Valve datacenters you do not want to connect to (for example far-away regions with high ping) using Windows Firewall rules, with a world map, live ping per region and a "block all but the closest" shortcut.' 16 42 ($W - 32) 48 10 $false $script:C.Muted))
    $U.RegSummary = New-UiLabel '' 16 100 ($W - 32) 28 12 $true
    $U.RegDetail = New-UiLabel '' 16 130 ($W - 32) 40 9.5 $false $script:C.Muted
    $b1 = New-UiButton 'Open Region Selector' 16 186 200 38 $true
    $b1.Add_Click({ try { Show-RegionSelector } catch { Write-Log "Region selector error: $($_.Exception.Message)" }; Update-RegionsPage })
    $b2 = New-UiButton 'Refresh' 224 186 100 38
    $b2.Add_Click({ $script:DashBlocks = $null; Update-RegionsPage })
    $c.Controls.AddRange(@($U.RegSummary, $U.RegDetail, $b1, $b2))
    $page.Controls.Add($c)
    $note = New-UiCard 'Good to know' 24 302 $W 150
    $note.Controls.Add((New-UiLabel ("- Changing firewall rules needs administrator rights; Windows will ask when you apply.`r`n- Blocking regions can lengthen matchmaking queues, and CS2 may route to another datacenter than the one you expect.`r`n- Rules created by cs2tility are named so they can be found and removed from the same window.") 16 42 ($W - 32) 96 9.5 $false $script:C.Muted))
    $page.Controls.Add($note)
    $script:PageOnShow['Regions'] = { Update-RegionsPage }
}

function Update-RegionsPage {
    $U = $script:Ui
    if (-not $U.RegSummary) { return }
    try {
        $st = Read-FirewallRuleState
        $blocked = @($st.Keys | Where-Object { $st[$_].Enabled })
        if ($blocked.Count -gt 0) {
            $U.RegSummary.Text = "$($blocked.Count) region(s) blocked"
            $U.RegSummary.ForeColor = $script:C.Warn
            $U.RegDetail.Text = (($blocked | Sort-Object) -join ', ')
        } else {
            $U.RegSummary.Text = 'No regions blocked'
            $U.RegSummary.ForeColor = $script:C.Good
            $U.RegDetail.Text = 'CS2 can use every datacenter.'
        }
    } catch {
        $U.RegSummary.Text = 'Block status unavailable'
        $U.RegSummary.ForeColor = $script:C.Muted
        $U.RegDetail.Text = 'Open the Region Selector to view or change blocks.'
    }
}

# ---------- Logs page ----------
function Build-LogsPage {
    $page = New-UiPage 'Logs' $false
    $U = $script:Ui
    $U.LogBox = New-Object System.Windows.Forms.TextBox
    $U.LogBox.Multiline = $true
    $U.LogBox.ReadOnly = $true
    $U.LogBox.ScrollBars = 'Both'
    $U.LogBox.WordWrap = $false
    $U.LogBox.Font = New-UiFont 9 $false 'Consolas'
    $U.LogBox.BackColor = (New-Color '#10141B')
    $U.LogBox.ForeColor = (New-Color '#D7DEE9')
    $U.LogBox.BorderStyle = 'None'
    $U.LogBox.SetBounds(24, 62, 800, 440)
    $U.LogBox.Anchor = 'Top,Bottom,Left,Right'
    $bR = New-UiButton 'Refresh' 24 16 100 32 $true
    $bO = New-UiButton 'Open folder' 132 16 120 32
    $bC = New-UiButton 'Clear log' 260 16 100 32
    $bR.Add_Click({ Update-LogsPage })
    $bO.Add_Click({ Open-Folder $script:AppDir })
    $bC.Add_Click({
        $ans = [System.Windows.Forms.MessageBox]::Show($form, 'Clear the log file?', 'cs2tility', 'YesNo', 'Question')
        if ($ans -eq 'Yes') { try { Set-Content -LiteralPath $script:LogPath -Value '' -Encoding UTF8 } catch { }; Update-LogsPage }
    })
    $page.Controls.AddRange(@($bR, $bO, $bC, $U.LogBox))
    $page.Add_Resize({
        $p = $script:Pages['Logs']
        if ($p.ClientSize.Width -gt 100 -and $p.ClientSize.Height -gt 100) {
            $script:Ui.LogBox.SetBounds(24, 62, ($p.ClientSize.Width - 48), ($p.ClientSize.Height - 80))
        }
    })
    $script:PageOnShow['Logs'] = { Update-LogsPage }
}

function Update-LogsPage {
    $U = $script:Ui
    if (-not $U.LogBox) { return }
    try {
        if (Test-Path $script:LogPath) {
            $lines = @(Get-Content -LiteralPath $script:LogPath -Tail 400 -ErrorAction Stop)
            $U.LogBox.Text = ($lines -join "`r`n")
        } else {
            $U.LogBox.Text = "No log yet. Logging level: $($script:Config.LogLevel) (change it in Settings)."
        }
        $U.LogBox.SelectionStart = $U.LogBox.TextLength
        $U.LogBox.ScrollToCaret()
    } catch { $U.LogBox.Text = "Could not read the log: $($_.Exception.Message)" }
}

# ---------- About page ----------
function Build-AboutPage {
    $page = New-UiPage 'About'
    $U = $script:Ui
    $W = 880
    $c = New-UiCard '' 24 16 $W 330
    $c.Controls.Add((New-UiLabel 'cs2tility' 20 18 400 36 22 $true))
    $c.Controls.Add((New-UiLabel "Version $($script:AppVersion)" 22 58 400 22 10 $false $script:C.Muted))
    $c.Controls.Add((New-UiLabel 'A small tray utility for Counter-Strike 2 and other games: per-app digital vibrance (NVIDIA) or saturation (AMD), CPU core affinity and priority, a CS2 region selector, launch options and autoexec builder, settings backup, a latency monitor and reversible Windows gaming tweaks.' 22 92 ($W - 44) 60 10))
    $b1 = New-UiButton 'Check for updates' 22 168 160 34 $true
    $b1.Add_Click({ try { Check-ForUpdate $false } catch { Show-Info "Update check failed:`n$($_.Exception.Message)" } })
    $b2 = New-UiButton 'Open GitHub page' 190 168 160 34
    $b2.Add_Click({ try { Start-Process 'https://github.com/ranalli/cs2tility' } catch { } })
    $b3 = New-UiButton 'Settings...' 358 168 120 34
    $b3.Add_Click({ try { Show-SettingsDialog } catch { } })
    $b4 = New-UiButton 'Open data folder' 486 168 150 34
    $b4.Add_Click({ Open-Folder $script:AppDir })
    $c.Controls.AddRange(@($b1, $b2, $b3, $b4))
    $gpu = Get-GpuSummary
    $c.Controls.Add((New-UiLabel ("Detected GPU: " + $(if ($gpu) { $gpu } else { 'unknown' })) 22 224 ($W - 44) 22 9.5 $false $script:C.Muted))
    $c.Controls.Add((New-UiLabel "Settings and logs: $($script:AppDir)" 22 248 ($W - 44) 22 9.5 $false $script:C.Muted))
    $c.Controls.Add((New-UiLabel 'Not affiliated with Valve, NVIDIA, AMD or Microsoft. Use at your own risk; every tweak can be reversed from this app.' 22 280 ($W - 44) 36 9 $false $script:C.Muted))
    $page.Controls.Add($c)
}

# ---------- Crosshair + viewmodel / FOV ----------
# CS2 locks the world FOV at 90 in matchmaking, Premier and FACEIT. Only the weapon (viewmodel) FOV can be changed: 54-68.
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:XhBusy = $false

function Format-Num($v) { return ([double]$v).ToString('0.##', $script:Inv) }

function Convert-ToCfgType($Current, $Value) {
    if ($Current -is [bool]) { return [bool]$Value }
    if ($Current -is [int]) { return [int][Math]::Round([double]$Value) }
    if ($Current -is [double]) { return [double]$Value }
    return [string]$Value
}

function Get-CrosshairCommands {
    $x = $script:Config.Crosshair
    $o = if ([bool]$x.Outline) { 1 } else { 0 }
    $d = if ([bool]$x.Dot) { 1 } else { 0 }
    $t = if ([bool]$x.TStyle) { 1 } else { 0 }
    return @(
        "cl_crosshairstyle $([int]$x.Style)",
        "cl_crosshairsize $(Format-Num $x.Size)",
        "cl_crosshairthickness $(Format-Num $x.Thickness)",
        "cl_crosshairgap $(Format-Num $x.Gap)",
        'cl_crosshairgap_useweaponvalue 0',
        "cl_crosshair_drawoutline $o",
        "cl_crosshair_outlinethickness $(Format-Num $x.OutlineThickness)",
        "cl_crosshairdot $d",
        "cl_crosshair_t $t",
        "cl_crosshaircolor $([int]$x.Color)",
        "cl_crosshaircolor_r $([int]$x.R)",
        "cl_crosshaircolor_g $([int]$x.G)",
        "cl_crosshaircolor_b $([int]$x.B)",
        'cl_crosshairusealpha 1',
        "cl_crosshairalpha $([int]$x.Alpha)"
    )
}

function Get-ViewmodelCommands {
    $v = $script:Config.Viewmodel
    return @(
        "viewmodel_fov $(Format-Num $v.Fov)",
        "viewmodel_offset_x $(Format-Num $v.X)",
        "viewmodel_offset_y $(Format-Num $v.Y)",
        "viewmodel_offset_z $(Format-Num $v.Z)"
    )
}

# Presets. Pro settings change often and sites disagree, so crosshairs are marked approximate.
$script:XhPresets = @(
    @{ Name = 'donk (approx.)';   Note = 'Tiny static green cross, no dot, tight gap. Reported by several sites; he changes it from time to time.';
       V = @{ Style = 4; Size = 1.5; Thickness = 0.0; Gap = -3.0; Outline = $false; OutlineThickness = 1.0; Dot = $false; TStyle = $false; Color = 5; R = 0; G = 255; B = 0; Alpha = 255 } },
    @{ Name = 'm0NESY (approx.)'; Note = 'Small static cross with a center dot. Sites list different colours and sizes for him; this follows bo3.gg.';
       V = @{ Style = 4; Size = 1.5; Thickness = 0.5; Gap = -3.0; Outline = $false; OutlineThickness = 1.0; Dot = $true; TStyle = $false; Color = 1; R = 50; G = 250; B = 50; Alpha = 255 } },
    @{ Name = 'Classic green';    Note = 'Medium static cross in the classic green, a common starting point.';
       V = @{ Style = 4; Size = 2.0; Thickness = 0.5; Gap = -1.0; Outline = $false; OutlineThickness = 1.0; Dot = $false; TStyle = $false; Color = 1; R = 50; G = 250; B = 50; Alpha = 255 } },
    @{ Name = 'Cyan with outline'; Note = 'Easy to see on every map thanks to the outline.';
       V = @{ Style = 4; Size = 2.5; Thickness = 1.0; Gap = -2.0; Outline = $true; OutlineThickness = 1.0; Dot = $false; TStyle = $false; Color = 4; R = 50; G = 250; B = 250; Alpha = 255 } },
    @{ Name = 'Dot only';         Note = 'Just a center dot (no arms).';
       V = @{ Style = 4; Size = 0.0; Thickness = 1.0; Gap = -5.0; Outline = $true; OutlineThickness = 1.0; Dot = $true; TStyle = $false; Color = 1; R = 50; G = 250; B = 50; Alpha = 255 } },
    @{ Name = 'CS2 default';      Note = 'Roughly the game default (dynamic style, green).';
       V = @{ Style = 2; Size = 5.0; Thickness = 0.5; Gap = -1.0; Outline = $true; OutlineThickness = 1.0; Dot = $false; TStyle = $false; Color = 1; R = 50; G = 250; B = 50; Alpha = 255 } }
)

$script:VmPresets = @(
    @{ Name = 'Pro standard (donk, m0NESY, NiKo)'; Note = 'The values these players are listed with on every site I checked: FOV 68, X 2.5, Y 0, Z -1.5.'; V = @{ Fov = 68.0; X = 2.5; Y = 0.0; Z = -1.5 } },
    @{ Name = 'Out of the way';                    Note = 'Smallest gun that CS2 allows, pushed to the lower right so it blocks the least.'; V = @{ Fov = 68.0; X = 2.5; Y = -2.0; Z = -2.0 } },
    @{ Name = 'Big and close';                     Note = 'Low FOV makes the weapon large and close to the screen.'; V = @{ Fov = 54.0; X = 1.0; Y = 1.0; Z = -1.0 } },
    @{ Name = 'Centered';                          Note = 'Gun near the middle of the screen. Less common; listed by cs2aims.'; V = @{ Fov = 68.0; X = 0.0; Y = 2.0; Z = -2.0 } },
    @{ Name = 'Quake style';                       Note = 'Minimal view with the gun pushed away to one side, as described by bo3.gg.'; V = @{ Fov = 68.0; X = -2.0; Y = -2.0; Z = -2.0 } },
    @{ Name = 'CS2 default';                       Note = 'The game default.'; V = @{ Fov = 60.0; X = 1.0; Y = 1.0; Z = -1.0 } }
)

function Apply-PresetValues($Section, [hashtable]$Values) {
    foreach ($k in @($Values.Keys)) {
        $prop = $Section.PSObject.Properties[$k]
        if ($prop) { $Section.$k = Convert-ToCfgType $prop.Value $Values[$k] }
    }
}

# --- importing pasted console text (cl_crosshair... / viewmodel_... lines) ---
function Import-ConsoleText([string]$Text) {
    $xmap = @{ cl_crosshairstyle = 'Style'; cl_crosshairsize = 'Size'; cl_crosshairthickness = 'Thickness'; cl_crosshairgap = 'Gap';
               cl_crosshair_drawoutline = 'Outline'; cl_crosshair_outlinethickness = 'OutlineThickness'; cl_crosshairdot = 'Dot'; cl_crosshair_t = 'TStyle';
               cl_crosshaircolor = 'Color'; cl_crosshaircolor_r = 'R'; cl_crosshaircolor_g = 'G'; cl_crosshaircolor_b = 'B'; cl_crosshairalpha = 'Alpha' }
    $vmap = @{ viewmodel_fov = 'Fov'; viewmodel_offset_x = 'X'; viewmodel_offset_y = 'Y'; viewmodel_offset_z = 'Z' }
    $nx = 0; $nv = 0
    foreach ($m in [regex]::Matches($Text, '(?i)\b(cl_crosshair\w*|viewmodel_\w+)\s+"?(-?\d+(?:[.,]\d+)?)"?')) {
        $name = $m.Groups[1].Value.ToLowerInvariant()
        $val = [double]::Parse($m.Groups[2].Value.Replace(',', '.'), $script:Inv)
        if ($xmap.ContainsKey($name)) {
            $p = $script:Config.Crosshair.PSObject.Properties[$xmap[$name]]
            $script:Config.Crosshair.($xmap[$name]) = Convert-ToCfgType $p.Value $val
            $nx++
        } elseif ($vmap.ContainsKey($name)) {
            $p = $script:Config.Viewmodel.PSObject.Properties[$vmap[$name]]
            $script:Config.Viewmodel.($vmap[$name]) = Convert-ToCfgType $p.Value $val
            $nv++
        }
    }
    $vm = $script:Config.Viewmodel
    $vm.Fov = [Math]::Max(54.0, [Math]::Min(68.0, [double]$vm.Fov))
    $vm.X = [Math]::Max(-2.5, [Math]::Min(2.5, [double]$vm.X))
    $vm.Y = [Math]::Max(-2.0, [Math]::Min(2.0, [double]$vm.Y))
    $vm.Z = [Math]::Max(-2.0, [Math]::Min(2.0, [double]$vm.Z))
    Save-Config
    return @{ Crosshair = $nx; Viewmodel = $nv }
}

function Show-ImportDialog {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Import crosshair / viewmodel commands'
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(560, 330)
    $dlg.Font = New-UiFont 9.5 $false
    $lbl = New-UiLabel 'Paste console commands (for example from a pro-settings site). Lines such as cl_crosshairsize 2; cl_crosshairgap -3; viewmodel_fov 68 are recognised, everything else is ignored.' 14 12 532 44 9.5
    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Multiline = $true
    $txt.ScrollBars = 'Vertical'
    $txt.SetBounds(14, 62, 532, 210)
    $txt.Font = New-UiFont 9.5 $false 'Consolas'
    $ok = New-UiButton 'Import' 366 284 90 32 $true
    $cancel = New-UiButton 'Cancel' 462 284 84 32
    $ok.Add_Click({ $dlg.Tag = $txt.Text; $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK })
    $cancel.Add_Click({ $dlg.DialogResult = [System.Windows.Forms.DialogResult]::Cancel })
    $dlg.Controls.AddRange(@($lbl, $txt, $ok, $cancel))
    $dlg.AcceptButton = $null
    $result = $null
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $result = [string]$dlg.Tag }
    $dlg.Dispose()
    return $result
}

# --- colours and preview ---
function Get-XhRgb($x) {
    switch ([int]$x.Color) {
        0 { return @(250, 50, 50) }
        1 { return @(50, 250, 50) }
        2 { return @(230, 230, 50) }
        3 { return @(50, 50, 250) }
        4 { return @(50, 250, 250) }
        default { return @([int]$x.R, [int]$x.G, [int]$x.B) }
    }
}

function Fill-Rect($g, $brush, [double]$X, [double]$Y, [double]$W, [double]$H) {
    $g.FillRectangle($brush, [int][Math]::Round($X), [int][Math]::Round($Y), [int][Math]::Max(1, [Math]::Round($W)), [int][Math]::Max(1, [Math]::Round($H)))
}

function Paint-Crosshair($g, $size, $x) {
    $g.SmoothingMode = 'None'
    $bgName = [string]$script:Ui.Xh.Bg.SelectedItem
    $bg = switch ($bgName) {
        'Sky'   { New-Color '#7FA6C9' }
        'Wall'  { New-Color '#B8B2A6' }
        'Grass' { New-Color '#5A7A45' }
        'White' { New-Color '#F0F0F0' }
        default { New-Color '#1B1F26' }
    }
    $g.Clear($bg)

    $k = [double]$script:Ui.Xh.Zoom.Value
    $cx = [Math]::Floor($size.Width / 2)
    $cy = [Math]::Floor($size.Height / 2)
    $len = [Math]::Max(0.0, [double]$x.Size) * 2 * $k
    $th = [Math]::Max(1.0, [Math]::Round([double]$x.Thickness * 2)) * $k
    $off = ([double]$x.Gap + 4) * $k
    $ot = if ([bool]$x.Outline) { [Math]::Max(1.0, [double]$x.OutlineThickness) * $k } else { 0.0 }
    $rgb = Get-XhRgb $x
    $alpha = [Math]::Max(0, [Math]::Min(255, [int]$x.Alpha))
    $fill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($alpha, $rgb[0], $rgb[1], $rgb[2]))
    $line = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($alpha, 0, 0, 0))

    # arms as { x, y, w, h } rectangles
    $rects = @()
    if ($len -gt 0) {
        $rects += , @(($cx - $off - $len), ($cy - $th / 2), $len, $th)       # left
        $rects += , @(($cx + $off), ($cy - $th / 2), $len, $th)              # right
        $rects += , @(($cx - $th / 2), ($cy + $off), $th, $len)              # bottom
        if (-not [bool]$x.TStyle) { $rects += , @(($cx - $th / 2), ($cy - $off - $len), $th, $len) }   # top
    }
    if ([bool]$x.Dot) { $rects += , @(($cx - $th / 2), ($cy - $th / 2), $th, $th) }

    if ($ot -gt 0) {
        foreach ($r in $rects) { Fill-Rect $g $line ($r[0] - $ot) ($r[1] - $ot) ($r[2] + 2 * $ot) ($r[3] + 2 * $ot) }
    }
    foreach ($r in $rects) { Fill-Rect $g $fill $r[0] $r[1] $r[2] $r[3] }
    $fill.Dispose(); $line.Dispose()
}

function Paint-Viewmodel($g, $size, $v) {
    $g.SmoothingMode = 'AntiAlias'
    $w = [double]$size.Width
    $h = [double]$size.Height
    $sky = New-Object System.Drawing.SolidBrush((New-Color '#86A9C8'))
    $floor = New-Object System.Drawing.SolidBrush((New-Color '#6F6A60'))
    $g.FillRectangle($sky, 0, 0, [int]$w, [int]($h * 0.55))
    $g.FillRectangle($floor, 0, [int]($h * 0.55), [int]$w, [int]($h * 0.45) + 1)
    $sky.Dispose(); $floor.Dispose()

    $cx = $w / 2
    $cy = $h / 2
    $cp = New-Object System.Drawing.Pen((New-Color '#32FA32'), 2)
    $g.DrawLine($cp, [single]($cx - 9), [single]$cy, [single]($cx - 3), [single]$cy)
    $g.DrawLine($cp, [single]($cx + 3), [single]$cy, [single]($cx + 9), [single]$cy)
    $g.DrawLine($cp, [single]$cx, [single]($cy - 9), [single]$cx, [single]($cy - 3))
    $g.DrawLine($cp, [single]$cx, [single]($cy + 3), [single]$cx, [single]($cy + 9))
    $cp.Dispose()

    # Schematic only: higher FOV = smaller, X moves right, Y moves toward the screen, Z moves up
    $fov = [Math]::Max(54.0, [Math]::Min(68.0, [double]$v.Fov))
    $sc = (60.0 / $fov) * (1.0 + [double]$v.Y * 0.07)
    $ax = $w * 0.66 + [double]$v.X * $w * 0.045
    $ay = $h * 0.80 - [double]$v.Z * $h * 0.045
    $dx = $cx - $ax
    $dy = $cy - $ay
    $d = [Math]::Sqrt($dx * $dx + $dy * $dy)
    if ($d -lt 1) { $d = 1 }
    $ux = $dx / $d
    $uy = $dy / $d
    $u = $h / 270.0 * $sc

    $hand = New-Object System.Drawing.SolidBrush((New-Color '#C99A78'))
    $g.FillEllipse($hand, [single]($ax - 26 * $u), [single]($ay - 8 * $u), [single](60 * $u), [single](40 * $u))
    $hand.Dispose()

    $body = New-Object System.Drawing.Pen((New-Color '#2B2F36'), [single](24 * $u))
    $body.StartCap = 'Round'; $body.EndCap = 'Round'
    $g.DrawLine($body, [single]$ax, [single]$ay, [single]($ax + $ux * 120 * $u), [single]($ay + $uy * 120 * $u))
    $body.Dispose()
    $barrel = New-Object System.Drawing.Pen((New-Color '#454B55'), [single](9 * $u))
    $barrel.EndCap = 'Round'
    $g.DrawLine($barrel, [single]($ax + $ux * 100 * $u), [single]($ay + $uy * 100 * $u), [single]($ax + $ux * 230 * $u), [single]($ay + $uy * 230 * $u))
    $barrel.Dispose()
    $mag = New-Object System.Drawing.Pen((New-Color '#1E2127'), [single](14 * $u))
    $g.DrawLine($mag, [single]($ax + $ux * 70 * $u), [single]($ay + $uy * 70 * $u + 6 * $u), [single]($ax + $ux * 62 * $u), [single]($ay + $uy * 62 * $u + 44 * $u))
    $mag.Dispose()
}

# --- crosshair page ---
function New-UiNum([double]$Min, [double]$Max, [double]$Step, [int]$Dec, [int]$X, [int]$Y, [int]$W = 90) {
    $n = New-Object System.Windows.Forms.NumericUpDown
    $n.DecimalPlaces = $Dec
    $n.Minimum = [decimal]$Min
    $n.Maximum = [decimal]$Max
    $n.Increment = [decimal]$Step
    $n.SetBounds($X, $Y, $W, 26)
    return $n
}

function Set-NumValue($n, $v) {
    $d = [decimal][Math]::Max([double]$n.Minimum, [Math]::Min([double]$n.Maximum, [double]$v))
    $n.Value = $d
}

function Update-XhFromControls {
    if ($script:XhBusy) { return }
    $c = $script:Ui.Xh
    $x = $script:Config.Crosshair
    if ($null -eq $c.Style.SelectedItem -or $c.Color.SelectedIndex -lt 0) { return }
    $x.Enabled = [bool]$c.Enabled.Checked
    $x.Style = [int](([string]$c.Style.SelectedItem).Split(' ')[0])
    $x.Size = [double]$c.Size.Value
    $x.Thickness = [double]$c.Thickness.Value
    $x.Gap = [double]$c.Gap.Value
    $x.Outline = [bool]$c.Outline.Checked
    $x.OutlineThickness = [double]$c.OutlineThickness.Value
    $x.Dot = [bool]$c.Dot.Checked
    $x.TStyle = [bool]$c.TStyle.Checked
    $x.Color = [int]$c.Color.SelectedIndex
    $x.Alpha = [int]$c.Alpha.Value
    Save-Config
    Sync-XhSwatch
    $script:Ui.XhPreview.Invalidate()
}

function Sync-XhSwatch {
    $rgb = Get-XhRgb $script:Config.Crosshair
    $script:Ui.Xh.Swatch.BackColor = [System.Drawing.Color]::FromArgb($rgb[0], $rgb[1], $rgb[2])
}

function Set-XhControls {
    $c = $script:Ui.Xh
    if (-not $c -or -not $c.Style) { return }
    $x = $script:Config.Crosshair
    $script:XhBusy = $true
    try {
        $c.Enabled.Checked = [bool]$x.Enabled
        $idx = -1
        for ($i = 0; $i -lt $c.Style.Items.Count; $i++) { if ([int](([string]$c.Style.Items[$i]).Split(' ')[0]) -eq [int]$x.Style) { $idx = $i } }
        if ($idx -lt 0) { [void]$c.Style.Items.Add("$([int]$x.Style) - Custom"); $idx = $c.Style.Items.Count - 1 }
        $c.Style.SelectedIndex = $idx
        Set-NumValue $c.Size $x.Size
        Set-NumValue $c.Thickness $x.Thickness
        Set-NumValue $c.Gap $x.Gap
        $c.Outline.Checked = [bool]$x.Outline
        Set-NumValue $c.OutlineThickness $x.OutlineThickness
        $c.Dot.Checked = [bool]$x.Dot
        $c.TStyle.Checked = [bool]$x.TStyle
        $c.Color.SelectedIndex = [Math]::Max(0, [Math]::Min(5, [int]$x.Color))
        Set-NumValue $c.Alpha $x.Alpha
    } finally { $script:XhBusy = $false }
    Sync-XhSwatch
    $script:Ui.XhPreview.Invalidate()
}

function Build-CrosshairPage {
    $page = New-UiPage 'Crosshair'
    $U = $script:Ui
    $U.Xh = @{}
    $c = $U.Xh

    $left = New-UiCard 'Crosshair' 24 16 470 560
    $left.Anchor = 'Top,Left'
    $c.Enabled = New-UiCheck 'Write these crosshair commands into autoexec.cfg' 16 42 430
    $c.Enabled.Font = New-UiFont 9.5 $true
    $left.Controls.Add($c.Enabled)

    $rows = @(
        @{ K = 'Style'; T = 'Style' }, @{ K = 'Size'; T = 'Size' }, @{ K = 'Thickness'; T = 'Thickness' }, @{ K = 'Gap'; T = 'Gap' },
        @{ K = 'Outline'; T = 'Outline' }, @{ K = 'OutlineThickness'; T = 'Outline thickness' }, @{ K = 'Dot'; T = 'Center dot' },
        @{ K = 'TStyle'; T = 'T-style (no top arm)' }, @{ K = 'Color'; T = 'Color' }, @{ K = 'Alpha'; T = 'Opacity (0-255)' }
    )
    $y = 82
    foreach ($r in $rows) {
        $left.Controls.Add((New-UiLabel $r.T 16 ($y + 3) 170 22 9.5))
        switch ($r.K) {
            'Style' {
                $c.Style = New-Object System.Windows.Forms.ComboBox
                $c.Style.DropDownStyle = 'DropDownList'
                $c.Style.SetBounds(190, $y, 250, 26)
                foreach ($s in @('4 - Classic static (most used)', '3 - Classic dynamic', '2 - Classic', '1 - Default static', '0 - Default', '5 - Legacy')) { [void]$c.Style.Items.Add($s) }
                $left.Controls.Add($c.Style)
            }
            'Size'             { $c.Size = New-UiNum 0 20 0.5 1 190 $y; $left.Controls.Add($c.Size) }
            'Thickness'        { $c.Thickness = New-UiNum 0 6 0.5 1 190 $y; $left.Controls.Add($c.Thickness) }
            'Gap'              { $c.Gap = New-UiNum -10 10 0.5 1 190 $y; $left.Controls.Add($c.Gap) }
            'Outline'          { $c.Outline = New-UiCheck 'Draw outline' 190 $y 200; $left.Controls.Add($c.Outline) }
            'OutlineThickness' { $c.OutlineThickness = New-UiNum 0 3 0.5 1 190 $y; $left.Controls.Add($c.OutlineThickness) }
            'Dot'              { $c.Dot = New-UiCheck 'Show dot' 190 $y 200; $left.Controls.Add($c.Dot) }
            'TStyle'           { $c.TStyle = New-UiCheck 'T-style' 190 $y 200; $left.Controls.Add($c.TStyle) }
            'Color' {
                $c.Color = New-Object System.Windows.Forms.ComboBox
                $c.Color.DropDownStyle = 'DropDownList'
                $c.Color.SetBounds(190, $y, 120, 26)
                foreach ($s in @('Red', 'Green', 'Yellow', 'Blue', 'Cyan', 'Custom')) { [void]$c.Color.Items.Add($s) }
                $c.Swatch = New-Object System.Windows.Forms.Panel
                $c.Swatch.SetBounds(318, ($y + 1), 24, 24)
                $c.Swatch.BorderStyle = 'FixedSingle'
                $pick = New-UiButton 'Pick color...' 350 ($y - 2) 100 30
                $pick.Add_Click({
                    $cd = New-Object System.Windows.Forms.ColorDialog
                    $cd.FullOpen = $true
                    $cur = Get-XhRgb $script:Config.Crosshair
                    $cd.Color = [System.Drawing.Color]::FromArgb($cur[0], $cur[1], $cur[2])
                    if ($cd.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
                        $script:Config.Crosshair.R = [int]$cd.Color.R
                        $script:Config.Crosshair.G = [int]$cd.Color.G
                        $script:Config.Crosshair.B = [int]$cd.Color.B
                        $script:Config.Crosshair.Color = 5
                        Set-XhControls
                        Update-XhFromControls
                    }
                    $cd.Dispose()
                })
                $left.Controls.AddRange(@($c.Color, $c.Swatch, $pick))
            }
            'Alpha' { $c.Alpha = New-UiNum 0 255 5 0 190 $y; $left.Controls.Add($c.Alpha) }
        }
        $y += 34
    }

    # presets
    $left.Controls.Add((New-UiLabel 'Presets' 16 ($y + 10) 100 22 10 $true))
    $c.Preset = New-Object System.Windows.Forms.ComboBox
    $c.Preset.DropDownStyle = 'DropDownList'
    $c.Preset.SetBounds(16, ($y + 38), 270, 26)
    foreach ($p in $script:XhPresets) { [void]$c.Preset.Items.Add($p.Name) }
    $c.Preset.SelectedIndex = 0
    $bLoad = New-UiButton 'Load preset' 294 ($y + 35) 110 32 $true
    $c.PresetNote = New-UiLabel '' 16 ($y + 74) 438 44 9 $false $script:C.Muted
    $c.PresetNote.Text = $script:XhPresets[0].Note
    $c.Preset.Add_SelectedIndexChanged({
        $i = $script:Ui.Xh.Preset.SelectedIndex
        if ($i -ge 0) { $script:Ui.Xh.PresetNote.Text = $script:XhPresets[$i].Note }
    })
    $bLoad.Add_Click({
        $i = $script:Ui.Xh.Preset.SelectedIndex
        if ($i -lt 0) { return }
        Apply-PresetValues $script:Config.Crosshair $script:XhPresets[$i].V
        $script:Config.Crosshair.Enabled = $true
        Save-Config
        Set-XhControls
    })
    $left.Controls.AddRange(@($c.Preset, $bLoad, $c.PresetNote))
    $left.Height = $y + 130
    $page.Controls.Add($left)

    # right: preview
    $right = New-UiCard 'Preview' 510 16 420 420
    $right.Anchor = 'Top,Left'
    $U.XhPreview = New-Object System.Windows.Forms.PictureBox
    $U.XhPreview.SetBounds(16, 46, 388, 270)
    Set-DoubleBuffered $U.XhPreview
    $U.XhPreview.Add_Paint({ param($s, $e) try { Paint-Crosshair $e.Graphics $s.ClientSize $script:Config.Crosshair } catch { } })
    $right.Controls.Add($U.XhPreview)
    $right.Controls.Add((New-UiLabel 'Background' 16 330 90 22 9.5))
    $c.Bg = New-Object System.Windows.Forms.ComboBox
    $c.Bg.DropDownStyle = 'DropDownList'
    $c.Bg.SetBounds(106, 327, 110, 26)
    foreach ($s in @('Dark', 'Sky', 'Wall', 'Grass', 'White')) { [void]$c.Bg.Items.Add($s) }
    $c.Bg.SelectedIndex = 0
    $right.Controls.Add((New-UiLabel 'Zoom' 236 330 50 22 9.5))
    $c.Zoom = New-UiNum 1 10 1 0 286 327 70
    $c.Zoom.Value = 4
    $right.Controls.AddRange(@($c.Bg, $c.Zoom))
    $right.Controls.Add((New-UiLabel 'Approximate: sizes are scaled like a 1080p screen and magnified by the zoom. Dynamic styles are drawn as static. The in-game result can differ slightly.' 16 362 388 46 8.5 $false $script:C.Muted))
    $page.Controls.Add($right)

    $act = New-UiCard 'Apply' 510 ($right.Bottom + 16) 420 170
    $bCopy = New-UiButton 'Copy console commands' 16 46 190 34 $true
    $bImp = New-UiButton 'Import pasted commands...' 214 46 190 34
    $bWrite = New-UiButton 'Write autoexec.cfg now' 16 90 190 34
    $bCopy.Add_Click({
        try {
            [System.Windows.Forms.Clipboard]::SetText(((Get-CrosshairCommands) -join '; '))
            Show-Info 'Copied. In CS2 open the console, paste and press Enter to try it right away.'
        } catch { }
    })
    $bImp.Add_Click({
        $t = Show-ImportDialog
        if ($null -ne $t) {
            $r = Import-ConsoleText $t
            Set-XhControls
            Set-VmControls
            Show-Info "Imported $($r.Crosshair) crosshair and $($r.Viewmodel) viewmodel value(s)."
        }
    })
    $bWrite.Add_Click({ Write-AutoexecFile })
    $act.Controls.AddRange(@($bCopy, $bImp, $bWrite))
    $act.Controls.Add((New-UiLabel 'Tick "Write these crosshair commands" on the left first. CS2 runs autoexec.cfg at startup, so it overrides the crosshair saved in your Steam account.' 16 130 388 36 8.5 $false $script:C.Muted))
    $page.Controls.Add($act)

    $h = { Update-XhFromControls }
    foreach ($n in @('Size', 'Thickness', 'Gap', 'OutlineThickness', 'Alpha')) { $c[$n].Add_ValueChanged($h) }
    foreach ($n in @('Enabled', 'Outline', 'Dot', 'TStyle')) { $c[$n].Add_CheckedChanged($h) }
    foreach ($n in @('Style', 'Color')) { $c[$n].Add_SelectedIndexChanged($h) }
    $c.Bg.Add_SelectedIndexChanged({ $script:Ui.XhPreview.Invalidate() })
    $c.Zoom.Add_ValueChanged({ $script:Ui.XhPreview.Invalidate() })

    Set-XhControls
    $script:PageOnShow['Crosshair'] = { Set-XhControls }
}

# --- viewmodel / FOV page ---
function Update-VmCmdText {
    if ($script:Ui.VmCmd) { $script:Ui.VmCmd.Text = ((Get-ViewmodelCommands) -join '; ') }
}

# Dragging the gun in the preview: left-drag moves it (X / Z), mouse wheel changes FOV, Shift + wheel changes Y
$script:VmDrag = $null

function Get-VmAnchor($size, $v) {
    return @{ X = ($size.Width * 0.66 + [double]$v.X * $size.Width * 0.045); Y = ($size.Height * 0.80 - [double]$v.Z * $size.Height * 0.045) }
}

function Move-VmTo($size, [double]$px, [double]$py) {
    $v = $script:Config.Viewmodel
    $x = ($px - $size.Width * 0.66) / ($size.Width * 0.045)
    $z = ($size.Height * 0.80 - $py) / ($size.Height * 0.045)
    $v.X = [Math]::Round([Math]::Max(-2.5, [Math]::Min(2.5, $x)), 2)
    $v.Z = [Math]::Round([Math]::Max(-2.0, [Math]::Min(2.0, $z)), 2)
    Set-VmControls
}

function Update-VmFromControls {
    if ($script:XhBusy) { return }
    $c = $script:Ui.Vm
    $v = $script:Config.Viewmodel
    $v.Enabled = [bool]$c.Enabled.Checked
    $v.Fov = [double]$c.Fov.Value
    $v.X = [double]$c.X.Value
    $v.Y = [double]$c.Y.Value
    $v.Z = [double]$c.Z.Value
    Save-Config
    Update-VmCmdText
    $script:Ui.VmPreview.Invalidate()
}

function Set-VmControls {
    $c = $script:Ui.Vm
    if (-not $c -or -not $c.Fov) { return }
    $v = $script:Config.Viewmodel
    $script:XhBusy = $true
    try {
        $c.Enabled.Checked = [bool]$v.Enabled
        Set-NumValue $c.Fov $v.Fov
        Set-NumValue $c.X $v.X
        Set-NumValue $c.Y $v.Y
        Set-NumValue $c.Z $v.Z
    } finally { $script:XhBusy = $false }
    Update-VmCmdText
    $script:Ui.VmPreview.Invalidate()
}

function Build-ViewmodelPage {
    $page = New-UiPage 'Viewmodel'
    $U = $script:Ui
    $U.Vm = @{}
    $c = $U.Vm

    $note = New-UiLabel 'CS2 fixes your real field of view at 90 degrees in matchmaking, Premier and FACEIT, so it cannot be changed there. What you can change is the weapon (viewmodel) FOV and where the gun sits on screen. The game limits the values to the ranges shown.' 24 12 906 44 9.5 $false $script:C.Muted
    $page.Controls.Add($note)

    $left = New-UiCard 'Viewmodel' 24 64 470 400
    $left.Anchor = 'Top,Left'
    $c.Enabled = New-UiCheck 'Write these viewmodel commands into autoexec.cfg' 16 42 430
    $c.Enabled.Font = New-UiFont 9.5 $true
    $left.Controls.Add($c.Enabled)
    $items = @(
        @{ K = 'Fov'; T = 'Viewmodel FOV (54 to 68)'; Min = 54; Max = 68; Step = 1; Dec = 0 },
        @{ K = 'X'; T = 'Offset X, left / right (-2.5 to 2.5)'; Min = -2.5; Max = 2.5; Step = 0.1; Dec = 2 },
        @{ K = 'Y'; T = 'Offset Y, back / forward (-2 to 2)'; Min = -2; Max = 2; Step = 0.1; Dec = 2 },
        @{ K = 'Z'; T = 'Offset Z, down / up (-2 to 2)'; Min = -2; Max = 2; Step = 0.1; Dec = 2 }
    )
    $y = 84
    foreach ($it in $items) {
        $left.Controls.Add((New-UiLabel $it.T 16 ($y + 3) 270 22 9.5))
        $c[$it.K] = New-UiNum $it.Min $it.Max $it.Step $it.Dec 330 $y 100
        $left.Controls.Add($c[$it.K])
        $y += 38
    }
    $left.Controls.Add((New-UiLabel 'Presets' 16 ($y + 10) 100 22 10 $true))
    $c.Preset = New-Object System.Windows.Forms.ComboBox
    $c.Preset.DropDownStyle = 'DropDownList'
    $c.Preset.SetBounds(16, ($y + 38), 300, 26)
    foreach ($p in $script:VmPresets) { [void]$c.Preset.Items.Add($p.Name) }
    $c.Preset.SelectedIndex = 0
    $bLoad = New-UiButton 'Load preset' 324 ($y + 35) 110 32 $true
    $c.PresetNote = New-UiLabel $script:VmPresets[0].Note 16 ($y + 74) 438 44 9 $false $script:C.Muted
    $c.Preset.Add_SelectedIndexChanged({
        $i = $script:Ui.Vm.Preset.SelectedIndex
        if ($i -ge 0) { $script:Ui.Vm.PresetNote.Text = $script:VmPresets[$i].Note }
    })
    $bLoad.Add_Click({
        $i = $script:Ui.Vm.Preset.SelectedIndex
        if ($i -lt 0) { return }
        Apply-PresetValues $script:Config.Viewmodel $script:VmPresets[$i].V
        $script:Config.Viewmodel.Enabled = $true
        Save-Config
        Set-VmControls
    })
    $left.Controls.AddRange(@($c.Preset, $bLoad, $c.PresetNote))
    $left.Height = $y + 130
    $page.Controls.Add($left)

    $right = New-UiCard 'Preview (schematic) - drag the gun' 510 64 420 400
    $right.Anchor = 'Top,Left'
    $U.VmPreview = New-Object System.Windows.Forms.PictureBox
    $U.VmPreview.SetBounds(16, 46, 388, 218)
    Set-DoubleBuffered $U.VmPreview
    $U.VmPreview.Add_Paint({ param($s, $e) try { Paint-Viewmodel $e.Graphics $s.ClientSize $script:Config.Viewmodel } catch { } })
    $U.VmPreview.Cursor = [System.Windows.Forms.Cursors]::Hand
    $U.VmPreview.Add_MouseEnter({ $script:Ui.VmPreview.Focus() })
    $U.VmPreview.Add_MouseDown({
        param($s, $e)
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $a = Get-VmAnchor $s.ClientSize $script:Config.Viewmodel
        $script:VmDrag = @{ DX = ($e.X - $a.X); DY = ($e.Y - $a.Y) }
        $s.Cursor = [System.Windows.Forms.Cursors]::SizeAll
    })
    $U.VmPreview.Add_MouseMove({
        param($s, $e)
        if ($script:VmDrag) { Move-VmTo $s.ClientSize ($e.X - $script:VmDrag.DX) ($e.Y - $script:VmDrag.DY) }
    })
    $U.VmPreview.Add_MouseUp({
        param($s, $e)
        if ($script:VmDrag) {
            $script:VmDrag = $null
            $s.Cursor = [System.Windows.Forms.Cursors]::Hand
            $script:Config.Viewmodel.Enabled = $true
            Set-VmControls
            Save-Config
        }
    })
    $U.VmPreview.Add_MouseWheel({
        param($s, $e)
        $v = $script:Config.Viewmodel
        if ([System.Windows.Forms.Control]::ModifierKeys -band [System.Windows.Forms.Keys]::Shift) {
            $v.Y = [Math]::Round([Math]::Max(-2.0, [Math]::Min(2.0, [double]$v.Y + ($(if ($e.Delta -gt 0) { 0.1 } else { -0.1 })))), 2)
        } else {
            $v.Fov = [Math]::Max(54.0, [Math]::Min(68.0, [double]$v.Fov + ($(if ($e.Delta -gt 0) { 1 } else { -1 }))))
        }
        $v.Enabled = $true
        Set-VmControls
        Save-Config
    })
    $right.Controls.Add($U.VmPreview)
    $U.VmCmd = New-Object System.Windows.Forms.TextBox
    $U.VmCmd.SetBounds(16, 272, 388, 26)
    $U.VmCmd.ReadOnly = $true
    $U.VmCmd.BackColor = (New-Color '#F6F7F9')
    $U.VmCmd.Font = New-UiFont 9 $false 'Consolas'
    $right.Controls.Add($U.VmCmd)
    $right.Controls.Add((New-UiLabel 'Drag the gun to move it (X / Z). Mouse wheel changes the FOV, Shift + wheel moves it back or forward (Y). The commands above update as you go and are written to autoexec.cfg once "Write these viewmodel commands" is ticked (dragging ticks it for you). The sketch shows direction and relative size, not the exact in-game model.' 16 306 388 84 8.5 $false $script:C.Muted))
    $page.Controls.Add($right)

    $act = New-UiCard 'Apply' 510 ($right.Bottom + 16) 420 176
    $bCopy = New-UiButton 'Copy console commands' 16 46 190 34 $true
    $bWrite = New-UiButton 'Write autoexec.cfg now' 214 46 190 34
    $bWeb = New-UiButton 'See it on a real 3D gun (opens a website)' 16 90 388 34
    $bWeb.Add_Click({
        $v = $script:Config.Viewmodel
        $url = 'https://www.steamanalyst.com/tools/viewmodel-generator?fov={0}&x={1}&y={2}&z={3}' -f (Format-Num $v.Fov), (Format-Num $v.X), (Format-Num $v.Y), (Format-Num $v.Z)
        try { Start-Process $url } catch { Show-Info "Could not open the browser:`n$url" }
    })
    $bCopy.Add_Click({
        try {
            [System.Windows.Forms.Clipboard]::SetText(((Get-ViewmodelCommands) -join '; '))
            Show-Info 'Copied. In CS2 open the console, paste and press Enter to try it right away.'
        } catch { }
    })
    $bWrite.Add_Click({ Write-AutoexecFile })
    $act.Controls.AddRange(@($bCopy, $bWrite, $bWeb))
    $act.Controls.Add((New-UiLabel 'Pro settings sites often also list viewmodel_presetpos; the offsets above already replace it. The website is a third-party tool and receives only the four numbers.' 16 132 388 40 8.5 $false $script:C.Muted))
    $page.Controls.Add($act)

    $h = { Update-VmFromControls }
    foreach ($n in @('Fov', 'X', 'Y', 'Z')) { $c[$n].Add_ValueChanged($h) }
    $c.Enabled.Add_CheckedChanged($h)
    Set-VmControls
    $script:PageOnShow['Viewmodel'] = { Set-VmControls }
}

# ---------- Tray menu ----------
$showManager = {
    Write-Log 'Manager window opened.' 'Debug'
    Refresh-List
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('Open / Manage list')
$miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
$miRegions = $menu.Items.Add('CS2 Region Selector...')
$miSettings = $menu.Items.Add('Settings...')
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('Exit')
$script:Tray.ContextMenuStrip = $menu

$miOpen.Add_Click($showManager)
$miRegions.Add_Click({ try { Show-RegionSelector } catch { Write-Log "Region selector error: $($_.Exception.Message)" } })
$miSettings.Add_Click({ try { Show-SettingsDialog } catch { Write-Log "Settings error: $($_.Exception.Message)" } })
$script:Tray.Add_DoubleClick($showManager)
$miExit.Add_Click({ Exit-App })

# ---------- Monitor loop ----------
$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:Timer.Add_Tick({ try { Check-Apps } catch { Write-Log "Tick error: $($_.Exception.Message)" } })

# Replace the old "NV Vibrance Monitor" Startup shortcut (if any) with one for cs2tility
$oldLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'NVVibranceMonitor.lnk'
if (Test-Path $oldLnk) {
    try {
        Remove-Item $oldLnk -Force
        Set-Startup $true
        Write-Log 'Replaced the old NV Vibrance Monitor startup shortcut with cs2tility.'
    } catch { Write-Log "Startup shortcut migration failed: $($_.Exception.Message)" }
}

Refresh-List
try { Initialize-Shell } catch { Write-Log "Window setup failed: $($_.Exception.Message)" }
Write-Log "Started v$($script:AppVersion). Watching $(@($script:Config.Apps).Count) app(s). Log level: $($script:Config.LogLevel)."
Write-Log "Environment: PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString), $([Environment]::ProcessorCount) logical processor(s), script: $(if ($PSCommandPath) { $PSCommandPath } else { '(in memory)' })" 'Debug'
Invoke-FirstRun
Check-Apps
$script:Timer.Start()
Trim-Memory

# Optional silent update check shortly after startup (Settings > Check for updates at startup)
if ([bool]$script:Config.AutoCheckUpdates) {
    $script:UpdateTimer = New-Object System.Windows.Forms.Timer
    $script:UpdateTimer.Interval = 15000
    $script:UpdateTimer.Add_Tick({
        $script:UpdateTimer.Stop()
        Check-ForUpdate $true
    })
    $script:UpdateTimer.Start()
}

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    if ($script:Active) { Set-Vibrance $false }   # safety net (e.g. logoff)
    try { $script:Mutex.ReleaseMutex() } catch { }
    Write-Log 'Exited.'
}
