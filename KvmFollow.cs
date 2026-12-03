// KvmFollow - makes a Logitech mouse and a DDC/CI monitor follow the keyboard's Easy-Switch.
//
// The Easy-Switch keys never reach Windows, so the trigger is the keyboard's Bluetooth link
// dropping on this PC. When that happens the app:
//   1. tells the mouse to jump to another Easy-Switch channel (HID++ 2.0 feature 0x1814), and
//   2. tells the monitor to change input (DDC/CI VCP code 0x60).
// Run one copy on each laptop, each with its own config.ini.
//
// Written for the C# 5 compiler that ships with Windows (see build.cmd) - no SDK needed.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

public static class Config
{
    // Set by KvmFollow.ps1 when the code is hosted in PowerShell instead of built as an exe.
    public static string Dir = AppDomain.CurrentDomain.BaseDirectory;
    public static string LaunchCommand = null;

    public static string KeyboardPid = "B367";
    public static string MousePid = "B023";
    public static int TargetHost = 2;        // Easy-Switch channel (1-3) the mouse is sent to
    public static int MonitorInput = 0x11;   // VCP 0x60 value the monitor is switched to
    public static bool SwitchMouse = true;
    public static bool SwitchMonitor = true;
    public static int PollMs = 250;
    // Dell PiP/PBP mode register: 0 = off. When it is on, both laptops are on screen, so only the mouse moves.
    public static bool PbpCheck = true;
    public static int PbpCode = 0xE9;
    // Toggle shortcut (assign it to a mouse button in Logi Options+):
    // PBP off -> PBP on;  PBP on -> PBP off and full screen on this laptop's own input.
    public static string ToggleHotkey = "Ctrl+Alt+Shift+P";
    public static int PbpOnValue = 0x24;
    public static int OwnInput = 0x19;

    public static string FilePath { get { return Path.Combine(Dir, "config.ini"); } }

    public static void Load()
    {
        if (!File.Exists(FilePath)) return;
        foreach (string raw in File.ReadAllLines(FilePath))
        {
            string line = raw.Trim();
            if (line.Length == 0 || line[0] == '#' || line[0] == ';') continue;
            int eq = line.IndexOf('=');
            if (eq < 1) continue;
            string k = line.Substring(0, eq).Trim().ToLowerInvariant();
            string v = line.Substring(eq + 1).Trim();
            try
            {
                if (k == "keyboardpid") KeyboardPid = v.ToUpperInvariant();
                else if (k == "mousepid") MousePid = v.ToUpperInvariant();
                else if (k == "targethost") TargetHost = ParseInt(v);
                else if (k == "monitorinput") MonitorInput = ParseInt(v);
                else if (k == "switchmouse") SwitchMouse = ParseBool(v);
                else if (k == "switchmonitor") SwitchMonitor = ParseBool(v);
                else if (k == "pollms") PollMs = Math.Max(50, ParseInt(v));
                else if (k == "pbpcheck") PbpCheck = ParseBool(v);
                else if (k == "pbpcode") PbpCode = ParseInt(v);
                else if (k == "togglehotkey") ToggleHotkey = v;
                else if (k == "pbponvalue") PbpOnValue = ParseInt(v);
                else if (k == "owninput") OwnInput = ParseInt(v);
            }
            catch (Exception) { Log.Write("config: bad value for " + k + ": " + v); }
        }
    }

    public static int ParseInt(string v)
    {
        if (v.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
            return int.Parse(v.Substring(2), NumberStyles.HexNumber, CultureInfo.InvariantCulture);
        return int.Parse(v, CultureInfo.InvariantCulture);
    }

    static bool ParseBool(string v)
    {
        v = v.ToLowerInvariant();
        return v == "true" || v == "1" || v == "yes" || v == "on";
    }
}

static class Log
{
    static readonly object Gate = new object();
    public static bool Echo;
    public static string FilePath { get { return Path.Combine(Config.Dir, "KvmFollow.log"); } }

    public static void Write(string msg)
    {
        string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + "  " + msg;
        if (Echo) Console.WriteLine(msg);
        lock (Gate)
        {
            try
            {
                FileInfo fi = new FileInfo(FilePath);
                if (fi.Exists && fi.Length > 1024 * 1024) fi.Delete();
                File.AppendAllText(FilePath, line + Environment.NewLine);
            }
            catch (Exception) { }
        }
    }
}

// ---------------------------------------------------------------- Bluetooth link state

static class Bt
{
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_ID_List_SizeW(out uint len, string filter, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_ID_ListW(string filter, [Out] char[] buffer, uint len, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Locate_DevNodeW(out uint devInst, string deviceId, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_DevNode_PropertyW(uint devInst, ref DEVPROPKEY key, out uint type, [Out] byte[] buffer, ref uint size, uint flags);

    [StructLayout(LayoutKind.Sequential)]
    struct DEVPROPKEY { public Guid fmtid; public uint pid; }

    const uint CM_GETIDLIST_FILTER_ENUMERATOR = 1;
    const uint CM_LOCATE_DEVNODE_PHANTOM = 1;

    static List<string> Ids(string enumerator)
    {
        List<string> result = new List<string>();
        uint len;
        if (CM_Get_Device_ID_List_SizeW(out len, enumerator, CM_GETIDLIST_FILTER_ENUMERATOR) != 0 || len < 2) return result;
        char[] buf = new char[len];
        if (CM_Get_Device_ID_ListW(enumerator, buf, len, CM_GETIDLIST_FILTER_ENUMERATOR) != 0) return result;
        foreach (string s in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries)) result.Add(s);
        return result;
    }

    // Instance id of the paired Bluetooth LE device (BTHLE\DEV_<address>\...) with this Logitech product id.
    public static string FindDevice(string pid)
    {
        string addr = null;
        foreach (string id in Ids("BTHLEDEVICE"))
        {
            string up = id.ToUpperInvariant();
            if (!up.Contains("VID&02046D_PID&" + pid)) continue;
            Match m = Regex.Match(up, @"_([0-9A-F]{12})\\");
            if (m.Success) { addr = m.Groups[1].Value; break; }
        }
        if (addr == null) return null;
        foreach (string id in Ids("BTHLE"))
            if (id.ToUpperInvariant().StartsWith("BTHLE\\DEV_" + addr)) return id;
        return null;
    }

    // true / false, or null when Windows gives no answer.
    public static bool? IsConnected(string instanceId)
    {
        if (instanceId == null) return null;
        uint node;
        if (CM_Locate_DevNodeW(out node, instanceId, CM_LOCATE_DEVNODE_PHANTOM) != 0) return null;
        DEVPROPKEY key = new DEVPROPKEY();
        key.fmtid = new Guid("83DA6326-97A6-4088-9453-A1923F573B29"); // System.Devices.Aep.IsConnected
        key.pid = 15;
        byte[] buf = new byte[4];
        uint size = (uint)buf.Length, type;
        if (CM_Get_DevNode_PropertyW(node, ref key, out type, buf, ref size, 0) != 0) return null;
        return buf[0] != 0;
    }
}

// ---------------------------------------------------------------- Logitech HID++ 2.0

class HidDev
{
    public string Path;
    public int InLen;
    public int OutLen;
}

static class HidPP
{
    [DllImport("hid.dll")]
    static extern void HidD_GetHidGuid(out Guid guid);
    [DllImport("hid.dll")]
    static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr data);
    [DllImport("hid.dll")]
    static extern bool HidD_FreePreparsedData(IntPtr data);
    [DllImport("hid.dll")]
    static extern int HidP_GetCaps(IntPtr data, [Out] ushort[] caps);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_List_SizeW(out uint len, ref Guid guid, string deviceId, uint flags);
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    static extern int CM_Get_Device_Interface_ListW(ref Guid guid, string deviceId, [Out] char[] buffer, uint len, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);

    const uint GENERIC_RW = 0xC0000000;
    const uint FILE_FLAG_OVERLAPPED = 0x40000000;
    const byte SwId = 0x0B;          // tags our requests so replies to other software are ignored
    const byte DeviceIndex = 0xFF;   // device connected directly (Bluetooth)
    const ushort FeatureChangeHost = 0x1814;

    static SafeFileHandle Open(string path)
    {
        return CreateFileW(path, GENERIC_RW, 3, IntPtr.Zero, 3, FILE_FLAG_OVERLAPPED, IntPtr.Zero);
    }

    // The vendor collection (usage page 0xFF43) that takes 20-byte HID++ reports.
    public static HidDev Find(string pid)
    {
        Guid guid;
        HidD_GetHidGuid(out guid);
        uint len;
        if (CM_Get_Device_Interface_List_SizeW(out len, ref guid, null, 0) != 0 || len < 2) return null;
        char[] buf = new char[len];
        if (CM_Get_Device_Interface_ListW(ref guid, null, buf, len, 0) != 0) return null;
        foreach (string path in new string(buf).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries))
        {
            if (!path.ToUpperInvariant().Contains("VID&02046D_PID&" + pid)) continue;
            using (SafeFileHandle h = Open(path))
            {
                if (h.IsInvalid) continue;   // keyboard/mouse collections are owned by Windows
                IntPtr pp;
                if (!HidD_GetPreparsedData(h, out pp)) continue;
                ushort[] caps = new ushort[32];
                HidP_GetCaps(pp, caps);
                HidD_FreePreparsedData(pp);
                if (caps[1] == 0xFF43 && caps[3] >= 20)
                {
                    HidDev d = new HidDev();
                    d.Path = path;
                    d.InLen = caps[2];
                    d.OutLen = caps[3];
                    return d;
                }
            }
        }
        return null;
    }

    // Sends one request. Returns the reply report, or null if none arrived (or none was wanted).
    static byte[] Request(HidDev dev, byte featureIndex, byte function, byte[] pars, int timeoutMs)
    {
        SafeFileHandle h = Open(dev.Path);
        if (h.IsInvalid) throw new IOException("cannot open HID++ interface (error " + Marshal.GetLastWin32Error() + ")");
        using (FileStream fs = new FileStream(h, FileAccess.ReadWrite, 1, true))
        {
            byte[] o = new byte[dev.OutLen];
            byte fn = (byte)((function << 4) | SwId);
            o[0] = 0x11; o[1] = DeviceIndex; o[2] = featureIndex; o[3] = fn;
            Array.Copy(pars, 0, o, 4, pars.Length);
            fs.Write(o, 0, o.Length);
            fs.Flush();
            if (timeoutMs <= 0) return null;

            Stopwatch sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs)
            {
                byte[] i = new byte[Math.Max(dev.InLen, 20)];
                IAsyncResult ar = fs.BeginRead(i, 0, i.Length, null, null);
                int left = timeoutMs - (int)sw.ElapsedMilliseconds;
                if (left <= 0 || !ar.AsyncWaitHandle.WaitOne(left)) return null;   // closing the stream cancels the read
                if (fs.EndRead(ar) < 7 || i[0] != 0x11) continue;
                if (i[2] == featureIndex && i[3] == fn) return i;
                if (i[2] == 0xFF && i[3] == featureIndex && i[4] == fn)
                    throw new IOException("device answered HID++ error 0x" + i[5].ToString("X2"));
            }
            return null;
        }
    }

    static byte ChangeHostIndex(HidDev dev)
    {
        byte[] r = Request(dev, 0x00, 0, new byte[] { (byte)(FeatureChangeHost >> 8), (byte)(FeatureChangeHost & 0xFF) }, 1500);
        if (r == null) throw new IOException("no answer from device");
        if (r[4] == 0) throw new IOException("device has no Change Host feature");
        return r[4];
    }

    // Returns { number of channels, current channel (1-based) }.
    public static int[] GetHostInfo(HidDev dev)
    {
        byte idx = ChangeHostIndex(dev);
        byte[] r = Request(dev, idx, 0, new byte[0], 1500);
        if (r == null) throw new IOException("no answer from device");
        return new int[] { r[4], r[5] + 1 };
    }

    public static void SetHost(HidDev dev, int channel)
    {
        byte idx = ChangeHostIndex(dev);
        Request(dev, idx, 1, new byte[] { (byte)(channel - 1) }, 0);   // device leaves at once, no reply
    }
}

// ---------------------------------------------------------------- Monitor input over DDC/CI

static class Ddc
{
    delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdc, IntPtr rect, IntPtr data);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PHYSICAL_MONITOR
    {
        public IntPtr Handle;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Description;
    }

    [DllImport("user32.dll")]
    static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc cb, IntPtr data);
    [DllImport("dxva2.dll")]
    static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, out uint count);
    [DllImport("dxva2.dll")]
    static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, uint count, [Out] PHYSICAL_MONITOR[] monitors);
    [DllImport("dxva2.dll")]
    static extern bool DestroyPhysicalMonitors(uint count, PHYSICAL_MONITOR[] monitors);
    [DllImport("dxva2.dll")]
    static extern bool GetVCPFeatureAndVCPFeatureReply(IntPtr h, byte code, IntPtr type, out uint current, out uint max);
    [DllImport("dxva2.dll")]
    static extern bool SetVCPFeature(IntPtr h, byte code, uint value);
    [DllImport("dxva2.dll")]
    static extern bool GetCapabilitiesStringLength(IntPtr h, out uint len);
    [DllImport("dxva2.dll")]
    static extern bool CapabilitiesRequestAndCapabilitiesReply(IntPtr h, [Out] byte[] buffer, uint len);

    const byte InputSelect = 0x60;

    delegate void MonitorAction(IntPtr handle, string description);

    static void ForEach(MonitorAction action)
    {
        List<IntPtr> hmons = new List<IntPtr>();
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr h, IntPtr dc, IntPtr rc, IntPtr d) { hmons.Add(h); return true; }, IntPtr.Zero);
        foreach (IntPtr hm in hmons)
        {
            uint n;
            if (!GetNumberOfPhysicalMonitorsFromHMONITOR(hm, out n) || n == 0) continue;
            PHYSICAL_MONITOR[] pm = new PHYSICAL_MONITOR[n];
            if (!GetPhysicalMonitorsFromHMONITOR(hm, n, pm)) continue;
            try { foreach (PHYSICAL_MONITOR m in pm) action(m.Handle, m.Description); }
            finally { DestroyPhysicalMonitors(n, pm); }
        }
    }

    // Switches every monitor that answers DDC/CI (a laptop's own panel does not). Returns how many accepted.
    public static int SetInput(int value)
    {
        int done = 0;
        ForEach(delegate(IntPtr h, string desc)
        {
            uint cur, max;
            if (!GetVCPFeatureAndVCPFeatureReply(h, InputSelect, IntPtr.Zero, out cur, out max)) return;
            bool ok = SetVCPFeature(h, InputSelect, (uint)value);
            if (!ok) { Thread.Sleep(100); ok = SetVCPFeature(h, InputSelect, (uint)value); }
            Log.Write("monitor '" + desc + "': input 0x" + (cur & 0xFF).ToString("X2") + " -> 0x" + value.ToString("X2") + (ok ? " ok" : " FAILED"));
            if (ok) done++;
        });
        return done;
    }

    // Sets a VCP code on the first monitor that answers DDC/CI. Returns true if it accepted.
    public static bool SetVcp(int code, int value)
    {
        bool done = false, tried = false;
        ForEach(delegate(IntPtr h, string desc)
        {
            if (tried) return;
            uint cur, max;
            if (!GetVCPFeatureAndVCPFeatureReply(h, (byte)code, IntPtr.Zero, out cur, out max)) return;
            tried = true;
            done = SetVCPFeature(h, (byte)code, (uint)value);
            if (!done) { Thread.Sleep(100); done = SetVCPFeature(h, (byte)code, (uint)value); }
            Log.Write("monitor '" + desc + "': VCP " + code.ToString("X2") + " 0x" + cur.ToString("X") + " -> 0x" + value.ToString("X") + (done ? " ok" : " FAILED"));
        });
        if (!tried) Log.Write("monitor: no DDC/CI answer for VCP " + code.ToString("X2"));
        return done;
    }

    // Value of a VCP code on the first monitor that answers DDC/CI, or -1 if none answers.
    public static int GetVcp(int code)
    {
        int result = -1;
        ForEach(delegate(IntPtr h, string desc)
        {
            if (result >= 0) return;
            uint cur, max;
            if (GetVCPFeatureAndVCPFeatureReply(h, (byte)code, IntPtr.Zero, out cur, out max)) result = (int)cur;
        });
        return result;
    }

    public static string Describe(bool withCapabilities)
    {
        StringBuilder sb = new StringBuilder();
        ForEach(delegate(IntPtr h, string desc)
        {
            uint cur, max;
            if (!GetVCPFeatureAndVCPFeatureReply(h, InputSelect, IntPtr.Zero, out cur, out max))
            {
                sb.AppendLine("Monitor '" + desc + "': no DDC/CI answer (ignored)");
                return;
            }
            sb.AppendLine("Monitor '" + desc + "': current input = 0x" + (cur & 0xFF).ToString("X2") + " (raw 0x" + cur.ToString("X") + ")");
            if (!withCapabilities) return;
            for (int attempt = 0; attempt < 3; attempt++)   // the capabilities request is flaky on many monitors
            {
                uint len;
                if (!GetCapabilitiesStringLength(h, out len) || len == 0) { Thread.Sleep(200); continue; }
                byte[] buf = new byte[len];
                if (!CapabilitiesRequestAndCapabilitiesReply(h, buf, len)) { Thread.Sleep(200); continue; }
                string caps = Encoding.ASCII.GetString(buf).TrimEnd('\0');
                Match m = Regex.Match(caps, @"[ (]60\(([0-9A-Fa-f ]+)\)");
                sb.AppendLine("  inputs it accepts (VCP 60): " + (m.Success ? m.Groups[1].Value : "not listed in: " + caps));
                return;
            }
            sb.AppendLine("  (monitor did not return its capabilities list)");
        });
        if (sb.Length == 0) sb.AppendLine("No monitors found.");
        return sb.ToString();
    }
}

// ---------------------------------------------------------------- Switching + tray app

static class Switcher
{
    public static string Status(bool withCapabilities)
    {
        StringBuilder sb = new StringBuilder();
        string kb = Bt.FindDevice(Config.KeyboardPid);
        string ms = Bt.FindDevice(Config.MousePid);
        sb.AppendLine("Keyboard (PID " + Config.KeyboardPid + "): " + Link(kb));
        sb.AppendLine("Mouse    (PID " + Config.MousePid + "): " + Link(ms));
        try
        {
            HidDev d = HidPP.Find(Config.MousePid);
            if (d == null) sb.AppendLine("  mouse HID++ interface: not found");
            else
            {
                int[] info = HidPP.GetHostInfo(d);
                sb.AppendLine("  mouse is on Easy-Switch channel " + info[1] + " of " + info[0]);
            }
        }
        catch (Exception ex) { sb.AppendLine("  mouse HID++: " + ex.Message); }
        sb.Append(Ddc.Describe(withCapabilities));
        if (Config.PbpCheck)
        {
            int pbp = Ddc.GetVcp(Config.PbpCode);
            sb.AppendLine("PBP/PiP mode (VCP " + Config.PbpCode.ToString("X2") + "): "
                + (pbp < 0 ? "unknown" : (pbp == 0 ? "off" : "ON (0x" + pbp.ToString("X") + ") - monitor will not be switched")));
        }
        sb.AppendLine("On keyboard disconnect: mouse -> channel " + Config.TargetHost + (Config.SwitchMouse ? "" : " (off)")
            + ", monitor -> input 0x" + Config.MonitorInput.ToString("X2") + (Config.SwitchMonitor ? "" : " (off)"));
        return sb.ToString();
    }

    static string Link(string id)
    {
        if (id == null) return "not paired with this PC";
        bool? c = Bt.IsConnected(id);
        return c == null ? "paired, link state unknown" : (c.Value ? "connected" : "disconnected");
    }

    public static void SwitchMouse(int channel)
    {
        try
        {
            HidDev d = HidPP.Find(Config.MousePid);
            if (d == null) { Log.Write("mouse: not connected here, nothing to move"); return; }
            HidPP.SetHost(d, channel);
            Log.Write("mouse: sent to channel " + channel);
        }
        catch (Exception ex) { Log.Write("mouse: FAILED - " + ex.Message); }
    }

    public static void SwitchMonitor(int input)
    {
        try
        {
            if (Ddc.SetInput(input) == 0) Log.Write("monitor: no DDC/CI monitor accepted the input change");
        }
        catch (Exception ex) { Log.Write("monitor: FAILED - " + ex.Message); }
    }

    public static void SwitchAll()
    {
        if (Config.SwitchMouse) SwitchMouse(Config.TargetHost);
        if (Config.SwitchMonitor && !PbpActive()) SwitchMonitor(Config.MonitorInput);
    }

    static int toggling;

    // PBP off -> on.  PBP on -> off, then full screen on this laptop's own input.
    public static void TogglePbp()
    {
        if (Interlocked.Exchange(ref toggling, 1) == 1) return;   // ignore repeat presses while busy
        try
        {
            int pbp = Ddc.GetVcp(Config.PbpCode);
            if (pbp < 0) { Log.Write("toggle: monitor does not answer from this laptop"); return; }
            if (pbp == 0)
            {
                Log.Write("toggle: PBP on");
                Ddc.SetVcp(Config.PbpCode, Config.PbpOnValue);
                return;
            }
            Log.Write("toggle: PBP off, full screen on input 0x" + Config.OwnInput.ToString("X2"));
            Ddc.SetVcp(Config.PbpCode, 0);
            // The monitor re-syncs after a mode change; wait until it answers again.
            int input = -1;
            for (int i = 0; i < 20 && input < 0; i++) { Thread.Sleep(250); input = Ddc.GetVcp(0x60); }
            if (Config.OwnInput > 0 && (input < 0 || (input & 0xFF) != Config.OwnInput)) Ddc.SetInput(Config.OwnInput);
        }
        catch (Exception ex) { Log.Write("toggle: FAILED - " + ex.Message); }
        finally { Interlocked.Exchange(ref toggling, 0); }
    }

    static bool PbpActive()
    {
        if (!Config.PbpCheck) return false;
        try
        {
            int pbp = Ddc.GetVcp(Config.PbpCode);
            if (pbp > 0) { Log.Write("monitor: PBP/PiP is on (0x" + pbp.ToString("X") + "), input left as it is"); return true; }
        }
        catch (Exception ex) { Log.Write("monitor: PBP check failed - " + ex.Message); }
        return false;   // off or unreadable: behave as before
    }
}

class TrayContext : ApplicationContext
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string RunName = "KvmFollow";

    readonly NotifyIcon icon = new NotifyIcon();
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly MenuItem autostart;
    HotkeyWindow hotkey;
    string keyboardId;
    bool armed;   // true once the keyboard has been seen connected; a drop then triggers the switch

    public TrayContext()
    {
        autostart = new MenuItem("Start with Windows", delegate { ToggleAutostart(); });
        autostart.Checked = IsAutostart();
        icon.Icon = SystemIcons.Application;
        icon.Text = "KvmFollow";
        icon.ContextMenu = new ContextMenu(new MenuItem[] {
            new MenuItem("Status...", delegate { MessageBox.Show(Switcher.Status(false), "KvmFollow"); }),
            new MenuItem("Switch now", delegate { Log.Write("manual switch"); Switcher.SwitchAll(); }),
            new MenuItem("Toggle PBP / my screen", delegate { ThreadPool.QueueUserWorkItem(delegate { Switcher.TogglePbp(); }); }),
            new MenuItem("-"),
            autostart,
            new MenuItem("Open config", delegate { Process.Start("notepad.exe", "\"" + Config.FilePath + "\""); }),
            new MenuItem("Open log", delegate { if (File.Exists(Log.FilePath)) Process.Start("notepad.exe", "\"" + Log.FilePath + "\""); }),
            new MenuItem("-"),
            new MenuItem("Exit", delegate { icon.Visible = false; Application.Exit(); })
        });
        icon.Visible = true;

        // After sleep the keyboard reconnects late; that gap must not count as a switch.
        SystemEvents.PowerModeChanged += delegate(object s, PowerModeChangedEventArgs e) { armed = false; };

        Log.Write("started - " + Switcher.Status(false).Replace(Environment.NewLine, " | "));
        if (!string.IsNullOrEmpty(Config.ToggleHotkey))
        {
            try
            {
                hotkey = new HotkeyWindow(Config.ToggleHotkey, delegate { ThreadPool.QueueUserWorkItem(delegate { Switcher.TogglePbp(); }); });
                Log.Write("toggle shortcut " + Config.ToggleHotkey + (hotkey.Registered ? " registered" : " NOT registered (taken by another app?)"));
            }
            catch (Exception ex) { Log.Write("toggle shortcut: bad value '" + Config.ToggleHotkey + "' - " + ex.Message); }
        }
        timer.Interval = Config.PollMs;
        timer.Tick += delegate { Poll(); };
        timer.Start();
    }

    void Poll()
    {
        if (keyboardId == null) keyboardId = Bt.FindDevice(Config.KeyboardPid);
        bool? connected = Bt.IsConnected(keyboardId);
        if (connected == null) { keyboardId = null; return; }
        if (connected.Value) { armed = true; return; }
        if (!armed) return;
        armed = false;
        Log.Write("keyboard left this PC");
        Switcher.SwitchAll();
    }

    static bool IsAutostart()
    {
        using (RegistryKey k = Registry.CurrentUser.OpenSubKey(RunKey))
            return k != null && k.GetValue(RunName) != null;
    }

    void ToggleAutostart()
    {
        using (RegistryKey k = Registry.CurrentUser.OpenSubKey(RunKey, true))
        {
            if (autostart.Checked) k.DeleteValue(RunName, false);
            else k.SetValue(RunName, Config.LaunchCommand ?? "\"" + Application.ExecutablePath + "\"");
        }
        autostart.Checked = IsAutostart();
    }
}

// Receives a system-wide keyboard shortcut (RegisterHotKey) and runs an action when it is pressed.
class HotkeyWindow : NativeWindow
{
    [DllImport("user32.dll")]
    static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);

    const int WM_HOTKEY = 0x0312;
    readonly MethodInvoker action;
    public readonly bool Registered;

    public HotkeyWindow(string spec, MethodInvoker action)
    {
        this.action = action;
        uint mods = 0x4000;   // MOD_NOREPEAT
        Keys key = Keys.None;
        foreach (string part in spec.Split('+'))
        {
            string p = part.Trim().ToLowerInvariant();
            if (p == "ctrl" || p == "control") mods |= 0x2;
            else if (p == "alt") mods |= 0x1;
            else if (p == "shift") mods |= 0x4;
            else if (p == "win") mods |= 0x8;
            else key = (Keys)Enum.Parse(typeof(Keys), part.Trim(), true);
        }
        if (key == Keys.None) throw new ArgumentException("no key in shortcut");
        CreateHandle(new CreateParams());
        Registered = RegisterHotKey(Handle, 1, mods, (uint)key);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY) action();
        base.WndProc(ref m);
    }
}

public static class Program
{
    [STAThread]
    static int Main(string[] args) { return Run(args); }

    public static int Run(string[] args)
    {
        Config.Load();
        if (args.Length > 0) return Cli(args);

        bool first;
        Mutex mutex = new Mutex(true, "KvmFollow_SingleInstance", out first);
        if (!first) return 0;
        Application.EnableVisualStyles();
        // Log errors instead of dying silently, and log a clean stop so a kill is recognisable by its absence.
        Application.ThreadException += delegate(object s, ThreadExceptionEventArgs e) { Log.Write("ERROR: " + e.Exception); };
        Application.Run(new TrayContext());
        Log.Write("stopped (clean exit)");
        GC.KeepAlive(mutex);
        return 0;
    }

    // Test commands, e.g.  .\KvmFollow.ps1 --status
    static int Cli(string[] args)
    {
        Log.Echo = true;
        string cmd = args[0].ToLowerInvariant();
        if (cmd == "--status") { Console.Write(Switcher.Status(true)); return 0; }
        if (cmd == "--switch") { Switcher.SwitchAll(); return 0; }
        if (cmd == "--mouse" && args.Length > 1) { Switcher.SwitchMouse(Config.ParseInt(args[1])); return 0; }
        if (cmd == "--toggle") { Switcher.TogglePbp(); return 0; }
        if (cmd == "--input" && args.Length > 1) { Switcher.SwitchMonitor(Config.ParseInt(args[1])); return 0; }
        Console.WriteLine("usage: KvmFollow [--status | --switch | --mouse <channel 1-3> | --input <value, e.g. 0x11>]");
        return 1;
    }
}
