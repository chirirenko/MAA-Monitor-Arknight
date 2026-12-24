using System;
using System.Diagnostics;
using System.IO;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string stateDir = Path.Combine(dir, "maa-monitor-state");
        string lockFile = Path.Combine(stateDir, "service.lock");
        bool alive = IsServiceAlive(lockFile);
        if (!alive)
        {
            string center = Path.Combine(dir, "MAA监控中心.ps1");
            if (File.Exists(center))
            {
                ProcessStartInfo sp = new ProcessStartInfo();
                sp.FileName = "powershell.exe";
                sp.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + center + "\" start";
                sp.UseShellExecute = false;
                sp.CreateNoWindow = true;
                sp.WindowStyle = ProcessWindowStyle.Hidden;
                sp.WorkingDirectory = dir;
                using (Process p = Process.Start(sp))
                {
                    if (p != null) p.WaitForExit(15000);
                }
            }
        }
        string[] panelCandidates = new string[] {
            Path.Combine(dir, "bin\\MAA监控面板.exe"),
            Path.Combine(dir, "MAA监控面板.exe")
        };
        string panel = null;
        foreach (string c in panelCandidates) { if (File.Exists(c)) { panel = c; break; } }
        if (panel != null)
        {
            ProcessStartInfo pp = new ProcessStartInfo();
            pp.FileName = panel;
            pp.WorkingDirectory = dir;
            pp.UseShellExecute = true;
            Process.Start(pp);
        }
        else
        {
            string panelScript = Path.Combine(dir, "MAA监控面板.ps1");
            if (File.Exists(panelScript))
            {
                ProcessStartInfo pp = new ProcessStartInfo();
                pp.FileName = "powershell.exe";
                pp.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + panelScript + "\"";
                pp.UseShellExecute = false;
                pp.CreateNoWindow = true;
                pp.WindowStyle = ProcessWindowStyle.Hidden;
                pp.WorkingDirectory = dir;
                Process.Start(pp);
            }
        }
        return 0;
    }

    static bool IsServiceAlive(string lockFile)
    {
        try
        {
            if (!File.Exists(lockFile)) return false;
            string text = File.ReadAllText(lockFile).Trim();
            foreach (string part in text.Split(new char[] { ' ', '\t', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                int pid;
                if (int.TryParse(part, out pid))
                {
                    try
                    {
                        using (Process p = Process.GetProcessById(pid))
                        {
                            return !p.HasExited;
                        }
                    }
                    catch { return false; }
                }
            }
        }
        catch { }
        return false;
    }
}
