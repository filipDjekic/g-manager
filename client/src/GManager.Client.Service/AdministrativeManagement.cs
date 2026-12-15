using System.Diagnostics;
using GManager.Client.Domain;

namespace GManager.Client.Service;

internal sealed class AdministrativeManagement(ClientEnvironment environment, OperationalEventWriter events)
{
    public string? Result { get; private set; }
    Task? operation;
    public bool Running => operation is { IsCompleted: false };

    public bool Start(AdministrativeAction action, Guid requestId)
    {
        if (Running) return false;
        if (environment.Development)
        {
            Result = "Simulacija razvojne operacije: " + action;
            return true;
        }
        string install = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, ".."));
        string script = action == AdministrativeAction.SUPPORT_BUNDLE ? "support-bundle.ps1" : "gmanagerctl.ps1";
        var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = install,
            RedirectStandardOutput = true, RedirectStandardError = true
        };
        foreach (string argument in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "AllSigned", "-File", Path.Combine(install, script) })
            info.ArgumentList.Add(argument);
        string? bundle = null;
        switch (action)
        {
            case AdministrativeAction.DIAGNOSTICS: info.ArgumentList.Add("diagnostics"); break;
            case AdministrativeAction.RESTART: info.ArgumentList.Add("restart"); break;
            case AdministrativeAction.UPDATE: info.ArgumentList.Add("update"); break;
            case AdministrativeAction.REPAIR: info.ArgumentList.Add("repair"); break;
            case AdministrativeAction.SUPPORT_BUNDLE:
                string folder = Path.Combine(environment.StateDirectory, "support");
                Directory.CreateDirectory(folder);
                bundle = Path.Combine(folder, $"GManager-Support-{requestId:N}.zip");
                info.ArgumentList.Add("-Output");
                info.ArgumentList.Add(bundle);
                break;
            default: throw new InvalidOperationException("Nepodržana operacija održavanja.");
        }
        var process = Process.Start(info) ?? throw new InvalidOperationException("Operacija održavanja nije pokrenuta.");
        Result = "Operacija je pokrenuta…";
        operation = Observe(process, action, bundle);
        return true;
    }

    public void Clear() => Result = null;

    async Task Observe(Process process, AdministrativeAction action, string? bundle)
    {
        using (process)
        {
            try
            {
                var output = process.StandardOutput.ReadToEndAsync();
                var error = process.StandardError.ReadToEndAsync();
                await process.WaitForExitAsync();
                var message = await output;
                await error;
                bool success = process.ExitCode == 0 && (bundle is null || File.Exists(bundle));
                Result = success ? bundle is not null ? $"Paket za podršku je sačuvan u {bundle}"
                    : action == AdministrativeAction.DIAGNOSTICS ? message.Trim()[..Math.Min(4000, message.Trim().Length)] : "Operacija je završena."
                    : "Operacija nije izvršena. Proverite zaštićeni dnevnik održavanja.";
                events.Write("ADMIN_MANAGEMENT_RESULT", $"{action}:{(success ? "COMPLETE" : "FAILED")}");
            }
            catch (Exception ex) when (ex is IOException or InvalidOperationException)
            {
                Result = "Ishod operacije nije potvrđen.";
                events.Write("ADMIN_MANAGEMENT_RESULT", $"{action}:UNKNOWN");
            }
        }
    }
}
