using System.Diagnostics;
using System.Text.Json;
using GManager.Client.Domain;

namespace GManager.Client.Service;

internal sealed class StrictRestrictionEnforcer(ClientEnvironment environment, BasicRestrictionEnforcer basic, bool legacy)
    : IRestrictionEnforcer, IDisposable
{
    internal BasicRestrictionEnforcer Basic => basic;
    public bool EnforcementVerified { get; private set; }

    public bool CheckHealth()
    {
        if (!EnforcementVerified) return true;
        try
        {
            string[] serviceNames = legacy ? ["AppIDSvc"] : ["AppIDSvc", "Winmgmt", "EventLog", "Schedule"];
            foreach (string name in serviceNames)
            {
                using var service = new System.ServiceProcess.ServiceController(name);
                if (service.Status != System.ServiceProcess.ServiceControllerStatus.Running) return false;
            }
            return true;
        }
        catch (InvalidOperationException) { return false; }
    }

    public void Invalidate()
    {
        EnforcementVerified = false;
        basic.Invalidate();
    }

    public void Apply(ClientMode mode, string[] trustedPaths, CancellationToken ct)
    {
        string[] paths = mode == ClientMode.Active ? trustedPaths : [];
        ProtectedIdentityStore.AtomicWrite(Path.Combine(environment.StateDirectory, "allowed-paths.json"),
            JsonSerializer.SerializeToUtf8Bytes(paths));
        ProtectedIdentityStore.AtomicWrite(Path.Combine(environment.StateDirectory, "trusted-applications.json"),
            JsonSerializer.SerializeToUtf8Bytes(trustedPaths));

        bool requireProbe = legacy && !EnforcementVerified;
        Invalidate();
        ct.ThrowIfCancellationRequested();
        WindowsPolicyWorker.Run(environment, "Apply", requireProbe);
        using var verification = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(environment.StateDirectory, "enforcement-verification.json")));
        if (!verification.RootElement.GetProperty("verified").GetBoolean() ||
            !legacy && verification.RootElement.GetProperty("provider").GetString() != "CSP")
            throw new InvalidOperationException("Windows enforcement has not been verified");
        basic.Apply(mode, trustedPaths, ct);
        EnforcementVerified = basic.EnforcementVerified;
    }

    public void ReleaseDesktop()
    {
        Invalidate();
        WindowsPolicyWorker.Run(environment, "Desktop");
    }

    public void Dispose() => basic.Dispose();

}

internal static class WindowsPolicyWorker
{
    internal static void Run(ClientEnvironment environment, string action, bool verify = false)
    {
        var info = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"System32","WindowsPowerShell","v1.0","powershell.exe")) { UseShellExecute=false,CreateNoWindow=true };
        foreach(string arg in new[]{"-NoProfile","-NonInteractive","-ExecutionPolicy","AllSigned","-File",Path.Combine(AppContext.BaseDirectory,"apply-policy.ps1"),"-Action",action,"-StateDirectory",environment.StateDirectory}) info.ArgumentList.Add(arg);
        if(verify) info.ArgumentList.Add("-VerifyEnforcement");
        var deadline = DateTime.UtcNow.AddMinutes(12);
        info.ArgumentList.Add("-DeadlineUtcTicks");
        info.ArgumentList.Add(deadline.Ticks.ToString(System.Globalization.CultureInfo.InvariantCulture));
        using var process = Process.Start(info) ?? throw new InvalidOperationException("Policy process could not start");
        if(!process.WaitForExit(TimeSpan.FromMinutes(13)))
        {
            // The worker owns the station mutex. A bridge still in WMI owns a
            // second mutex until reconciliation finishes. Recovery waits on both.
            throw new InvalidOperationException($"Windows policy worker {process.Id} did not confirm completion.", new TimeoutException());
        }
        if(process.ExitCode != 0) { throw new InvalidOperationException("G-Manager Windows politika nije primenjena; koristite administratorski recovery."); }
    }
}
