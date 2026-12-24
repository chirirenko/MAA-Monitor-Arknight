using System;
using System.Diagnostics;
using System.IO;
using System.Text;

static class Program
{
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string root = dir;
        string script = Path.Combine(dir, "MAA监控中心.ps1");
        if (!File.Exists(script))
        {
            string trimmed = dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string parent = Path.GetDirectoryName(trimmed);
            if (!string.IsNullOrEmpty(parent))
            {
                string trial = Path.Combine(parent, "MAA监控中心.ps1");
                if (File.Exists(trial)) { root = parent; script = trial; }
            }
        }
        if (!File.Exists(script))
        {
            Console.Error.WriteLine("找不到 MAA监控中心.ps1，请确认 exe 放在程序根目录的 bin 文件夹里，或与脚本放在同一个文件夹。");
            return 1;
        }
        StringBuilder sb = new StringBuilder();
        sb.Append("-NoProfile -ExecutionPolicy Bypass -File \"").Append(script).Append("\"");
        foreach (string a in args)
        {
            sb.Append(" \"").Append(a.Replace("\"", "\\\"")).Append("\"");
        }
        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = "powershell.exe";
        psi.Arguments = sb.ToString();
        psi.UseShellExecute = false;
        psi.WorkingDirectory = root;
        using (Process p = Process.Start(psi))
        {
            if (p == null) return 1;
            p.WaitForExit();
            return p.ExitCode;
        }
    }
}
