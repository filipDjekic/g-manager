using System.Diagnostics;
using System.Security.Cryptography;
using GManager.Client.Domain;

namespace GManager.Client.Service;

internal sealed record PlayerProcess(int Pid, long Created, int SessionId, string Sid, string Path);
internal sealed record ProcessVerdict(string Decision, string Reason, string? GameHash = null, long Version = 0, Guid? Session = null);

internal sealed class BasicRestrictionEnforcer : IRestrictionEnforcer, IDisposable
{
    private readonly ClientEnvironment environment;
    private readonly Dictionary<string, string> reviewed = new(StringComparer.OrdinalIgnoreCase);
    // The supervisor has one consumer. A delayed trust provider must not spawn an unbounded set of verifiers.
    private Process? pendingVerifier;
    internal bool Enforcing { get; }

    internal BasicRestrictionEnforcer(ClientEnvironment environment, IConfiguration settings)
    {
        this.environment = environment;
        if (environment.Development) return;
        var basic = settings.GetSection("Restrictions:Basic");
        Enforcing = basic["Mode"] == "Enforce" && bool.TryParse(basic["PhysicallyValidated"], out bool validated) && validated;
        foreach (var item in basic.GetSection("ReviewedApplications").GetChildren())
            if (item["Path"] is string path && item["Sha256"] is { Length: 64 } hash && hash.All(Uri.IsHexDigit))
                reviewed[path] = hash;
    }

    public bool EnforcementVerified { get; private set; }
    public bool CheckHealth() => true;
    public void Invalidate() => EnforcementVerified = false;
    public void Apply(ClientMode mode, string[] trustedPaths, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (environment.Development) return;
        if (File.Exists(Path.Combine(environment.StateDirectory, "administrative-startup.json")))
            WindowsPolicyWorker.Run(environment, "Apply");
        EnforcementVerified = true;
    }
    public void ReleaseDesktop()
    {
        Invalidate();
        WindowsPolicyWorker.Run(environment, "Desktop");
    }

    internal string HandleDenial(PlayerProcess instance, ProcessVerdict initial, ClientRuntime runtime, ProcessAuditLog log)
    {
        string? expected = initial.GameHash ?? reviewed.GetValueOrDefault(instance.Path);
        if (expected == null) return "UnreviewedBinary";
        if (ExcludedPath(instance.Path)) return "ProtectedLocation";
        try
        {
            using var probe = WindowsProcessOwner.OpenForAudit(instance.Pid);
            if (!WindowsProcessOwner.MatchesPlayer(probe, instance, environment.PlayerSid)) return "ProtectedOrUnverified";
            ApplicationExecutionPolicy.ValidatePath(instance.Path);
            ApplicationExecutionPolicy.ValidateProgram(instance.Path, FileVersionInfo.GetVersionInfo(instance.Path).OriginalFilename);
            using var image = File.Open(instance.Path, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (File.GetLastWriteTimeUtc(instance.Path).ToFileTimeUtc() > instance.Created || !IsStableUserApplication(instance.Path))
                return "SystemOrUnverifiedImage";
            if (!Convert.ToHexString(SHA256.HashData(image)).Equals(expected, StringComparison.OrdinalIgnoreCase))
                return "HashMismatch";
            if (!Enforcing) return "AuditOnlyWouldStop";

            log.Write(new { kind = "BasicStopIntent", utc = DateTime.UtcNow, instance, initial.Reason, initial.Version, initial.Session });
            log.Flush();
            string result = "DecisionChanged";
            runtime.EvaluateProcess(instance, current =>
            {
                if (current != initial) return;
                using var target = WindowsProcessOwner.OpenForStop(instance.Pid);
                if (!WindowsProcessOwner.MatchesPlayer(target, instance, environment.PlayerSid)) { result = "IdentityChangedOrProtected"; return; }
                result = WindowsProcessOwner.TerminateProcess(target, 1) ? "StopRequested" : "StopFailed";
            });
            return result;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or InvalidOperationException or
            System.ComponentModel.Win32Exception or CryptographicException or ArgumentException or EntryPointNotFoundException)
        { return "VerificationUnavailable"; }
    }

    internal static bool ExcludedPath(string path)
    {
        string install = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, ".."));
        return Inside(Environment.GetFolderPath(Environment.SpecialFolder.Windows)) || Inside(install) ||
            Inside(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "WindowsApps"));
        bool Inside(string directory) => path.StartsWith(Path.TrimEndingDirectorySeparator(directory) + Path.DirectorySeparatorChar,
            StringComparison.OrdinalIgnoreCase);
    }

    private bool IsStableUserApplication(string path)
    {
        if (pendingVerifier != null)
        {
            if (!pendingVerifier.HasExited) return false;
            pendingVerifier.Dispose();
            pendingVerifier = null;
        }
        // Reuse the installed, signed ownership/ACL/reparse checks. Reject OS binaries,
        // Microsoft signers and indeterminate signature results (including catalog failures).
        var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"))
            { UseShellExecute = false, CreateNoWindow = true };
        foreach (string arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "AllSigned", "-Command",
            "$ErrorActionPreference='Stop'; . $env:GM_BASIC_MODULE; Assert-GManagerProtectedPath $env:GM_BASIC_IMAGE; " +
            "$s=Get-AuthenticodeSignature -LiteralPath $env:GM_BASIC_IMAGE; " +
            "if($null -eq $s -or $s.IsOSBinary -ne $false -or $s.Status -notin @('Valid','NotSigned') " +
            "-or ($s.SignerCertificate -and $s.SignerCertificate.Subject -match 'Microsoft')){exit 1}; exit 0" })
            info.ArgumentList.Add(arg);
        info.Environment["GM_BASIC_MODULE"] = Path.Combine(AppContext.BaseDirectory, "windows-enforcement.ps1");
        info.Environment["GM_BASIC_IMAGE"] = path;
        pendingVerifier = Process.Start(info);
        if (pendingVerifier == null || !pendingVerifier.WaitForExit(15000)) return false;
        bool valid = pendingVerifier.ExitCode == 0;
        pendingVerifier.Dispose();
        pendingVerifier = null;
        return valid;
    }

    public void Dispose()
    {
        pendingVerifier?.Dispose();
        pendingVerifier = null;
    }
}
