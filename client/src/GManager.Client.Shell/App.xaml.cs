using System.IO;
using System.Security.Principal;
using System.Windows;
using Microsoft.Win32;
namespace GManager.Client.Shell;
public partial class App : Application
{
    FileStream? instance;
    Mutex? stationInstance;
    bool ownsStationInstance;
    internal static bool StationShell { get; private set; }
    internal static bool CustomEntry { get; private set; }
    protected override void OnStartup(StartupEventArgs e)
    {
        if (e.Args.Contains("--development",StringComparer.OrdinalIgnoreCase))
        {
            string directory=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"GManager","Development");
            Directory.CreateDirectory(directory);
            try { instance=new FileStream(Path.Combine(directory,"shell.instance"),FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None); }
            catch(IOException) { Shutdown(); return; }
        }
        else
        {
            using var caller = WindowsIdentity.GetCurrent();
            string? sid = caller.User?.Value;
            string command = $"\"{Environment.ProcessPath}\" --station-shell {sid}";
            StationShell = sid != null && !caller.IsSystem && !new WindowsPrincipal(caller).IsInRole(WindowsBuiltInRole.Administrator) &&
                IsConfiguredShell(command);
            CustomEntry = e.Args is ["--station-shell", var argumentSid] && argumentSid == sid && StationShell;
            if (e.Args.Contains("--station-shell") && !CustomEntry) { Shutdown(); return; }
            // Give Winlogon's entry priority over the existing logon/recovery task.
            if (StationShell && !CustomEntry) Thread.Sleep(TimeSpan.FromSeconds(5));
            if (sid is not null)
            {
                stationInstance = new Mutex(false, @"Local\GManager.Client.Shell." + sid);
                try { ownsStationInstance=stationInstance.WaitOne(0); }
                catch(AbandonedMutexException) { ownsStationInstance=true; }
                if (!ownsStationInstance) { Shutdown(); return; }
            }
        }
        base.OnStartup(e);
    }
    private static bool IsConfiguredShell(string command)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows NT\CurrentVersion\Winlogon");
            return string.Equals(key?.GetValue("Shell") as string, command, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException or System.Security.SecurityException) { return false; }
    }
    protected override void OnExit(ExitEventArgs e)
    {
        if(ownsStationInstance) stationInstance!.ReleaseMutex();
        stationInstance?.Dispose();
        instance?.Dispose();
        base.OnExit(e);
    }
}
