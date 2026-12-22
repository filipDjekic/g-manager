using System.Diagnostics.Eventing.Reader;
using System.Management;
using System.Text.Json;

namespace GManager.Client.Service;

// A dead bridge releases its mutex even if the provider has not finished the
// remote mutation. Keep the uncertain collection fenced until a new kernel boot.
internal sealed class CspMutationFence(string directory, Guid group, CspDiagnostics trace)
{
    sealed record Pending(Guid Group, string Collection, string Operation, long BootUtcTicks, long? BootEvent, Guid? BootToken = null);
    // The application-owned volatile key disappears when the machine hive unloads.
    // LastBootUpTime independently guards against deletion of the key on the same boot.
    static Guid CurrentBootToken()
    {
        using var parent = Microsoft.Win32.Registry.LocalMachine.CreateSubKey(@"SOFTWARE\GManager");
        using var key = parent.CreateSubKey("CspBoot", Microsoft.Win32.RegistryKeyPermissionCheck.ReadWriteSubTree,
            Microsoft.Win32.RegistryOptions.Volatile);
        if (key.GetValue("Id") is string value) return Guid.ParseExact(value, "D");
        var id = Guid.NewGuid();
        key.SetValue("Id", id.ToString("D"));
        return id;
    }
    string FileName => Path.Combine(directory, "csp-inflight.json");
    readonly Lazy<long> boot = new(() => trace.Measure("ReadSystemBootTime", () =>
    {
        using var query = new ManagementObjectSearcher(@"root\cimv2", "SELECT LastBootUpTime FROM Win32_OperatingSystem");
        using var rows = query.Get();
        using var os = rows.Cast<ManagementObject>().Single();
        return ManagementDateTimeConverter.ToDateTime((string)os["LastBootUpTime"]).ToUniversalTime().Ticks;
    }));
    readonly Lazy<long?> bootEvent = new(() => trace.Measure("ReadKernelStartupEvent", () =>
    {
        const string xpath = "*[System[Provider[@Name='Microsoft-Windows-Kernel-General'] and EventID=12]]";
        using var reader = new EventLogReader(new EventLogQuery("System", PathType.LogName, xpath) { ReverseDirection = true });
        using var entry = reader.ReadEvent();
        return entry?.TimeCreated?.ToUniversalTime().Ticks;
    }));

    internal void Check()
    {
        if (!File.Exists(FileName)) return;
        var pending = JsonSerializer.Deserialize<Pending>(File.ReadAllBytes(FileName));
        if (pending == null || pending.Group != group || !AppLockerCspProvider.Collections.ContainsKey(pending.Collection) ||
            !File.Exists(Path.Combine(directory, "csp-ownership.json")))
            throw new InvalidDataException("Nepodudaranje vlasništva nedovršene CSP operacije.");
        // A clock adjustment alone is insufficient evidence of a restart.
        bool fresh;
        if (pending.BootToken is Guid token) fresh = token != CurrentBootToken();
        else
        {
            long? observed;
            try { observed = bootEvent.Value; } catch (EventLogException) { observed = null; }
            fresh = pending.BootEvent.HasValue && observed.HasValue && observed != pending.BootEvent &&
                Math.Abs(observed.Value - boot.Value) < TimeSpan.TicksPerMinute;
            if (!fresh || pending.BootUtcTicks == boot.Value)
            {
                // Legacy markers lack a boot token. Bind the existing fence to
                // this boot before asking for one more restart.
                ProtectedIdentityStore.AtomicWrite(FileName, JsonSerializer.SerializeToUtf8Bytes(
                    pending with { BootUtcTicks = boot.Value, BootToken = CurrentBootToken() }));
                fresh = false;
            }
        }
        if (pending.BootUtcTicks == boot.Value || !fresh)
            throw new InvalidOperationException($"Ishod {pending.Operation} ({pending.Collection}) nije potvrđen. Restartujte Windows pre oporavka.");
        File.Delete(FileName); // The ownership journal still contains the complete recovery XML.
    }

    internal T Run<T>(string type, string operation, Func<T> mutate)
    {
        Check();
        var pending = new Pending(group, type, operation, boot.Value, null, CurrentBootToken());
        CspPolicyTransaction.CheckDeadline();
        ProtectedIdentityStore.AtomicWrite(FileName, JsonSerializer.SerializeToUtf8Bytes(pending));
        var result = mutate(); // Every exceptional completion leaves the durable fence intact.
        File.Delete(FileName);
        return result;
    }
}
