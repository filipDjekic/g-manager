using System.Diagnostics;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace GManager.Client.Service;

internal static class CspProbeWatchdog
{
    internal static int Run(string id)
    {
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            if (!identity.IsSystem || !Guid.TryParseExact(id, "D", out _)) return 2;
            string directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "GManager", "CspProbe");
            string report = Path.Combine(directory, "probe-result.json");
            JsonNode Read(string path) => JsonNode.Parse(File.ReadAllText(path)) ?? throw new InvalidDataException(path);
            void Save(string path, JsonNode node) => ProtectedIdentityStore.AtomicWrite(path, JsonSerializer.SerializeToUtf8Bytes(node));
            string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            var launch = new ProcessStartInfo(shell) { UseShellExecute = false, CreateNoWindow = true };
            foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "AllSigned" }) launch.ArgumentList.Add(arg);
            using var gate = new Mutex(false, @"Global\GManager.Client.Deployment");
            try { if (!gate.WaitOne(0)) return 0; } catch (AbandonedMutexException) { }
            try
            {
                var state = Read(report);
                if ((string?)state["runId"] != id) return 0;
                var root = (string?)Read(Path.Combine(directory, "client.json"))["Client"]?["InstallRoot"] ?? throw new InvalidDataException();
                if (!string.Equals(Path.Combine(root, "service", "GManager.Client.Service.exe"), Environment.ProcessPath, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Recovery executable mismatch.");
                string receipt = Path.Combine(directory, "probe-finalize.json");
                var finalization = File.Exists(receipt) ? Read(receipt) : null;
                bool preparedOnly = (bool?)state["applyRequested"] == false &&
                    !File.Exists(Path.Combine(directory, "policy-journal.json")) && !File.Exists(Path.Combine(directory, "csp-ownership.json"));
                if (finalization != null || preparedOnly)
                {
                    if ((finalization != null && (string?)finalization["runId"] != id) ||
                        File.Exists(Path.Combine(directory, "csp-inflight.json"))) throw new InvalidDataException("Invalid recovery receipt.");
                    string publisherPath = Path.Combine(directory, "publisher.json");
                    if (File.Exists(publisherPath))
                    {
                        var publisher = Read(publisherPath);
                        if ((string?)publisher["thumbprint"] != (string?)state["signingThumbprint"] ||
                            (string?)publisher["phase"] is not ("Pending" or "Removed")) throw new InvalidDataException("Publisher ownership mismatch.");
                        if ((string?)publisher["phase"] == "Pending")
                        {
                            using var store = new X509Store(StoreName.TrustedPublisher, StoreLocation.LocalMachine);
                            store.Open(OpenFlags.ReadWrite);
                            var pin = (string)publisher["thumbprint"]!;
                            var owned = store.Certificates.Find(X509FindType.FindByThumbprint, pin, false);
                            store.RemoveRange(owned);
                            if (store.Certificates.Find(X509FindType.FindByThumbprint, pin, false).Count != 0) throw new IOException("Publisher cleanup incomplete.");
                            publisher["phase"] = "Removed";
                            Save(publisherPath, publisher);
                        }
                    }
                    state["phase"] = "RolledBack";
                    state["restoring"] = false;
                    state["rollback"] = true;
                    state["testPassed"] = (bool?)finalization?["testEvidenceComplete"] == true;
                    state["rollbackReason"] = null;
                    state["rollbackDiagnostic"] = null;
                    Save(report, state);
                    launch.Environment["GM_WATCHDOG_EXE"] = Environment.ProcessPath;
                    launch.Environment["GM_WATCHDOG_ARGS"] = "--csp-probe-watchdog " + id;
                    launch.ArgumentList.Add("-Command");
                    launch.ArgumentList.Add("""
                        $ErrorActionPreference='Stop'
                        $t=Get-ScheduledTask -TaskPath '\' -TaskName GManagerCspProbeRollback
                        if (@($t.Actions).Count -ne 1 -or $t.Actions[0].Execute -ne $env:GM_WATCHDOG_EXE -or $t.Actions[0].Arguments -cne $env:GM_WATCHDOG_ARGS -or $t.Principal.UserId -notin @('SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM')) {throw 'Recovery task ownership mismatch.'}
                        Unregister-ScheduledTask -InputObject $t -Confirm:$false
                        """);
                    int exit = Wait(launch);
                    if (exit != 0)
                    {
                        state["phase"] = "RollbackFailed";
                        state["testPassed"] = false;
                        state["rollback"] = false;
                        state["rollbackReason"] = "Could not retire the verified recovery task.";
                        Save(report, state);
                    }
                    return exit;
                }
                foreach (var arg in new[] { "-File", Path.Combine(root,"Test-CspCompatibility.ps1"), "-Rollback", "-RunId", id })
                    launch.ArgumentList.Add(arg);
            }
            finally { gate.ReleaseMutex(); }
            return Wait(launch);
        }
        catch (Exception ex) { Console.Error.WriteLine(ex.Message); return 1; }
    }

    static int Wait(ProcessStartInfo info)
    {
        using var process = Process.Start(info) ?? throw new IOException("Recovery launch failed.");
        process.WaitForExit();
        return process.ExitCode;
    }
}
