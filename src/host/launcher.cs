// Directory-based, STA PowerShell host. This file is ASCII for csc.exe.
using System;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public static class Launcher
{
    [STAThread]
    public static int Main(string[] args)
    {
        try
        {
            EventWaitHandle existing;
            if (EventWaitHandle.TryOpenExisting("Local\\SwopWay.ShowSettings", out existing) ||
                EventWaitHandle.TryOpenExisting("Local\\LiteGatewayForAIAgent.ShowSettings", out existing))
            {
                using (existing) { existing.Set(); }
                return 0;
            }
            string root = AppDomain.CurrentDomain.BaseDirectory;
            if (root.Length > 3) root = root.TrimEnd('\\', '/');
            string trayDir = Path.Combine(root, "src", "tray");
            string uiDir = Path.Combine(root, "runtime", "ui");
            string gatewayDir = Path.Combine(root, "runtime", "gateway");
            string config = Path.Combine(root, "config", "config.thin.yaml");
            string script = File.ReadAllText(Path.Combine(trayDir, "tray.ps1"), Encoding.UTF8);
            using (Runspace rs = RunspaceFactory.CreateRunspace())
            {
                rs.ApartmentState = ApartmentState.STA;
                rs.ThreadOptions = PSThreadOptions.UseCurrentThread;
                rs.Open();
                rs.SessionStateProxy.SetVariable("lgInstallRoot", root);
                rs.SessionStateProxy.SetVariable("lgTrayDir", trayDir);
                rs.SessionStateProxy.SetVariable("lgNativeUiDir", uiDir);
                rs.SessionStateProxy.SetVariable("lgGatewayDir", gatewayDir);
                rs.SessionStateProxy.SetVariable("lgClaudeConfigPath", config);
                rs.SessionStateProxy.SetVariable("mpscAppDir", trayDir);
                rs.SessionStateProxy.SetVariable("mpscNativeUiDir", uiDir);
                rs.SessionStateProxy.SetVariable("mpscGatewayDir", gatewayDir);
                using (PowerShell ps = PowerShell.Create())
                {
                    ps.Runspace = rs;
                    ps.AddScript(script);
                    ps.Invoke();
                    foreach (ErrorRecord error in ps.Streams.Error)
                        Log("PowerShell: " + error.ToString());
                }
            }
            return 0;
        }
        catch (Exception ex)
        {
            if (ex.GetType().Name == "ExitException" || ex is PipelineStoppedException) return 0;
            Log("Fatal: " + ex.ToString());
            try { MessageBox.Show("SwopWay failed to start. See host.log for details.",
                "SwopWay", MessageBoxButtons.OK, MessageBoxIcon.Error); }
            catch { }
            return 1;
        }
    }

    private static void Log(string message)
    {
        try
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SwopWay");
            Directory.CreateDirectory(dir);
            File.AppendAllText(Path.Combine(dir, "host.log"), DateTime.Now.ToString("s") + " " + message + Environment.NewLine, Encoding.UTF8);
        }
        catch { }
    }
}
