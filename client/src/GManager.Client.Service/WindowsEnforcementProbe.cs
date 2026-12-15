using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Security.AccessControl;
using Microsoft.Win32.SafeHandles;

namespace GManager.Client.Service;

// Runs as the player through Task Scheduler S4U, without storing a player password.
// This entry point has no IPC, enrollment, configuration or privileged operations.
public static class WindowsEnforcementProbe
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr module);

    [DllImport("msi.dll", CharSet = CharSet.Unicode)]
    static extern uint MsiInstallProduct(string package, string commandLine);
    [DllImport("msi.dll")]
    static extern uint MsiSetInternalUI(uint level, IntPtr window);
    [ComImport, Guid("2e941141-7f97-4756-ba1d-9decde894a3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IApplicationActivationManager
    {
        [PreserveSig] int ActivateApplication([MarshalAs(UnmanagedType.LPWStr)] string id,
            [MarshalAs(UnmanagedType.LPWStr)] string arguments, uint options, out uint pid);
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(SafeProcessHandle process, uint access, out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(SafeAccessTokenHandle token, int infoClass, IntPtr data, int size, out int required);

    internal static SecurityIdentifier LogonSid(SafeAccessTokenHandle token)
    {
        const int tokenLogonSid = 28;
        GetTokenInformation(token, tokenLogonSid, IntPtr.Zero, 0, out int size);
        if (Marshal.GetLastPInvokeError() != 122 || size <= IntPtr.Size || size > 65536)
            throw new InvalidOperationException("Neispravan token zakazane prijave.");
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            if (!GetTokenInformation(token, tokenLogonSid, buffer, size, out _) || Marshal.ReadInt32(buffer) != 1)
                throw new InvalidOperationException("SID zakazane prijave nije dostupan.");
            var sid = new SecurityIdentifier(Marshal.ReadIntPtr(buffer, IntPtr.Size));
            if (!sid.Value.StartsWith("S-1-5-5-", StringComparison.Ordinal)) throw new InvalidDataException("Neispravan SID prijave.");
            return sid;
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }
    // SYSTEM obtains the action PID from Task Scheduler event 129 for the protected, nonce-specific task.
    // Grant RX to its batch logon SID, which is distinct from every interactive token of the same user.
    public static int AuthorizeScriptHost(string[] args)
    {
        try
        {
            using var caller = WindowsIdentity.GetCurrent();
            if (!caller.IsSystem || args.Length != 5 || !Guid.TryParseExact(args[2], "N", out _) ||
                !int.TryParse(args[3], out var pid) || !long.TryParse(args[4], out var launchTicks)) return 1;
            using var process = Process.GetProcessById(pid);
            var age = new TimeSpan(launchTicks - process.StartTime.ToUniversalTime().Ticks);
            if (age < TimeSpan.Zero || age > TimeSpan.FromSeconds(5) || process.HasExited ||
                !string.Equals(process.MainModule?.FileName, Environment.ProcessPath, StringComparison.OrdinalIgnoreCase) ||
                !OpenProcessToken(process.SafeHandle, 8, out var token)) return 2;
            using (token)
            using (var identity = new WindowsIdentity(token.DangerousGetHandle()))
            {
                if (identity.User?.Value != args[1] || identity.Groups == null ||
                    !identity.Groups.Contains(new SecurityIdentifier(WellKnownSidType.BatchSid, null))) return 3;
                var logon = LogonSid(token);
                var file = new FileInfo(Path.Combine(AppContext.BaseDirectory, "enforcement-probe", args[2] + ".host.exe"));
                var acl = file.GetAccessControl();
                if (!acl.AreAccessRulesProtected) return 4;
                acl.AddAccessRule(new FileSystemAccessRule(logon, FileSystemRights.ReadAndExecute, AccessControlType.Allow));
                file.SetAccessControl(acl);
            }
            return 0;
        }
        catch { return 5; }
    }

    static int ProbeOtherCollections(string prefix)
    {
        var host = new ProcessStartInfo(prefix + ".host.exe") { UseShellExecute=false, CreateNoWindow=true };
        host.ArgumentList.Add("//B");
        host.ArgumentList.Add("//NoLogo");
        host.ArgumentList.Add(prefix + ".vbs");
        var wait = Stopwatch.StartNew();
        while (true)
        {
            try { using var readable = File.OpenRead(host.FileName); break; }
            catch (UnauthorizedAccessException) when (wait.Elapsed < TimeSpan.FromSeconds(15)) { Thread.Sleep(100); }
        }
        using var script = Process.Start(host);
        if (script == null || !script.WaitForExit(5000) || script.ExitCode == 73) return 20;
        MsiSetInternalUI(2, IntPtr.Zero);
        if (MsiInstallProduct(prefix + ".msi", "REBOOT=ReallySuppress") != 1625) return 21;
        string aumid = File.ReadAllText(prefix + ".aumid").Trim();
        var cls = Type.GetTypeFromCLSID(new Guid("45BA127D-10A8-46EA-8AB7-56EA9078943C"), true)!;
        var activation = (IApplicationActivationManager)Activator.CreateInstance(cls)!;
        try { return activation.ActivateApplication(aumid, "", 0, out _) >= 0 ? 22 : 0; }
        finally { Marshal.FinalReleaseComObject(activation); }
    }

    public static int Run(string[] args)
    {
        if (args.Length != 3 || args[0] != "--enforcement-probe" || !Guid.TryParseExact(args[2], "N", out _)) return 10;
        using var identity = WindowsIdentity.GetCurrent();
        if (identity.User?.Value != args[1] || identity.IsSystem ||
            identity.Groups?.Contains(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null)) != false) return 11;
        string system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        string probeRoot = Path.Combine(AppContext.BaseDirectory, "enforcement-probe");
        try
        {
            using var positive = Process.Start(new ProcessStartInfo(Path.Combine(system, "whoami.exe"))
                { UseShellExecute = false, CreateNoWindow = true });
            if (positive is null || !positive.WaitForExit(5000) || positive.ExitCode != 0) return 12;
            var module = LoadLibraryEx(Path.Combine(system, "version.dll"), IntPtr.Zero, 0);
            if (module == IntPtr.Zero) return 13;
            FreeLibrary(module);

            foreach (string path in new[] { Path.Combine(probeRoot, args[2] + ".exe"),
                Path.Combine(system, "cmd.exe"), Path.Combine(system, "WindowsPowerShell", "v1.0", "powershell.exe"),
                Path.Combine(system, "wscript.exe"), Path.Combine(system, "cscript.exe"),
                Path.Combine(system, "msiexec.exe"), Path.Combine(system, "rundll32.exe"), Path.Combine(system, "mshta.exe") })
            {
                try
                {
                    using var denied = Process.Start(new ProcessStartInfo(path) { UseShellExecute = false, CreateNoWindow = true });
                    if (denied is not null) { denied.Kill(); denied.WaitForExit(5000); }
                    return 14; // A start, regardless of exit code, is a failed enforcement test.
                }
                catch (Win32Exception ex) when (ex.NativeErrorCode == 1260) { }
            }
            module = LoadLibraryEx(Path.Combine(probeRoot, args[2] + ".dll"), IntPtr.Zero, 0);
            int error = Marshal.GetLastPInvokeError();
            if (module != IntPtr.Zero) { FreeLibrary(module); return 15; }
            return error is 1260 or 577 or 5 ? ProbeOtherCollections(Path.Combine(probeRoot,args[2])) : 16; // Missing/broken files and other access errors do not prove AppLocker.
        }
        catch { return 17; }
    }
}
