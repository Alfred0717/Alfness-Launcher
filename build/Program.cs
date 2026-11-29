using System;
using System.IO;
using System.Diagnostics;
using System.Reflection;
using System.Text;

namespace AlfnessLauncher
{
    internal static class Program
    {
        private const string AppName = "Alfness-Launcher";

        // 随 exe 一起打进去的文件：{ 资源名, 释放出来的文件名, 是否用户可改 }
        private static readonly string[][] Embedded =
        {
            new[] { "McLauncher.ps1",      "McLauncher.ps1",      "0" },
            new[] { "AlfnessOverlay.ps1",  "AlfnessOverlay.ps1",  "0" },
            new[] { "config.ini",          "config.ini",          "1" },
            new[] { "README.md",           "README.md",           "1" },
            new[] { "Intro.md",            "介绍.md",             "1" },
            new[] { "start-minecraft.bat", "start-minecraft.bat", "0" }
        };

        private static int Main(string[] args)
        {
            try
            {
                string appDir = ResolveAppDir();
                ExtractAll(appDir);

                string ps = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.System),
                    @"WindowsPowerShell\v1.0\powershell.exe");
                if (!File.Exists(ps))
                {
                    Console.Error.WriteLine("找不到 powershell.exe");
                    Pause();
                    return 1;
                }

                string script = Path.Combine(appDir, "McLauncher.ps1");

                var sb = new StringBuilder();
                sb.Append("-NoLogo -NoProfile -ExecutionPolicy Bypass -File ");
                sb.Append('"').Append(script).Append('"');
                foreach (string a in args)
                {
                    sb.Append(' ').Append('"').Append(a.Replace("\"", "\\\"")).Append('"');
                }

                var psi = new ProcessStartInfo(ps, sb.ToString())
                {
                    UseShellExecute = false,
                    WorkingDirectory = appDir
                };

                using (Process p = Process.Start(psi))
                {
                    p.WaitForExit();
                    return p.ExitCode;
                }
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("启动失败: " + ex.Message);
                Pause();
                return 1;
            }
        }

        // 优先释放到 exe 旁边的 app 目录（便携：脚本、state、runtime、.minecraft 都在一起），
        // 那里不可写（比如放在 Program Files）才退到 %LOCALAPPDATA%
        private static string ResolveAppDir()
        {
            try
            {
                string exeDir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
                if (!string.IsNullOrEmpty(exeDir))
                {
                    string portable = Path.Combine(exeDir, "app");
                    Directory.CreateDirectory(portable);
                    string probe = Path.Combine(portable, ".writable");
                    File.WriteAllText(probe, "1");
                    File.Delete(probe);
                    return portable;
                }
            }
            catch { }

            string fallback = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), AppName, "app");
            Directory.CreateDirectory(fallback);
            return fallback;
        }

        private static void ExtractAll(string appDir)
        {
            Assembly asm = Assembly.GetExecutingAssembly();
            string[] names = asm.GetManifestResourceNames();

            foreach (string[] item in Embedded)
            {
                string wanted = item[0];
                string fileName = item[1];
                bool userEditable = item[2] == "1";

                string res = null;
                foreach (string n in names)
                {
                    if (string.Equals(n, wanted, StringComparison.OrdinalIgnoreCase) ||
                        n.EndsWith("." + wanted, StringComparison.OrdinalIgnoreCase))
                    {
                        res = n;
                        break;
                    }
                }
                if (res == null) continue;

                string target = Path.Combine(appDir, fileName);

                // config.ini / README / 介绍 是用户会改的，已存在就不覆盖；另外留一份模板方便对比
                if (userEditable && File.Exists(target))
                {
                    WriteResource(asm, res, Path.Combine(appDir, fileName + ".template"));
                    continue;
                }
                WriteResource(asm, res, target);
            }
        }

        private static void WriteResource(Assembly asm, string resName, string target)
        {
            using (Stream s = asm.GetManifestResourceStream(resName))
            {
                if (s == null) return;
                using (var fs = new FileStream(target, FileMode.Create, FileAccess.Write))
                {
                    s.CopyTo(fs);
                }
            }
        }

        private static void Pause()
        {
            try
            {
                Console.WriteLine("按任意键退出...");
                Console.ReadKey(true);
            }
            catch { }
        }
    }
}
