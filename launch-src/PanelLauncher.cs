using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
using System.Windows.Forms;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string root = dir;
        string script = Path.Combine(dir, "MAA监控面板.ps1");
        if (!File.Exists(script))
        {
            string trimmed = dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string parent = Path.GetDirectoryName(trimmed);
            if (!string.IsNullOrEmpty(parent))
            {
                string trial = Path.Combine(parent, "MAA监控面板.ps1");
                if (File.Exists(trial)) { root = parent; script = trial; }
            }
        }
        if (!File.Exists(script))
        {
            MessageBox.Show("找不到 MAA监控面板.ps1，请确认 exe 放在程序根目录的 bin 文件夹里，或与脚本放在同一个文件夹。", "MAA 监控面板");
            return 1;
        }
        bool created;
        using (Mutex mutex = new Mutex(true, "Local\\MAA_Monitor_Panel", out created))
        {
            if (!created) return 0;
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = "powershell.exe";
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            psi.WorkingDirectory = root;
            using (Process p = Process.Start(psi))
            {
                if (p == null) return 1;
                p.WaitForExit();
                return p.ExitCode;
            }
        }
    }
}
