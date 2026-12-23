using System.Diagnostics;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using GManager.Client.Domain;
using GManager.Client.Protocol;
using NSec.Cryptography;

namespace GManager.Client.Service;

public sealed class StationPolicyEnforcer(IConfiguration configuration, ProtectedIdentityStore store, ClientEnvironment environment, IRestrictionEnforcer restrictions) : IDisposable
{
    public StationPolicyEnforcer(IConfiguration configuration, ProtectedIdentityStore store, ClientEnvironment environment)
        : this(configuration, store, environment, IRestrictionEnforcer.Create(environment, configuration)) { }

    static readonly SignatureAlgorithm Signature = SignatureAlgorithm.Ed25519;
    readonly Dictionary<string, PolicyApplication> allowed = new(StringComparer.OrdinalIgnoreCase);
    readonly object sync = new();
    readonly object osSync = new();
    internal GameLaunchTracker Games { get; } = new(environment, configuration);
    public void Dispose() => Games.Dispose();
    long version;
    bool active;
    bool? appliedActive;
    public bool EnforcementVerified => restrictions.EnforcementVerified;
    public bool LockedVerified { get { lock(osSync) return EnforcementVerified && !active && appliedActive == false; } }
    public bool CheckApplicationIdentity()
    {
        if (restrictions.CheckHealth()) return true;
        lock(osSync)
        {
            restrictions.Invalidate();
            appliedActive = null;
        }
        return false;
    }

    public void ResetDevelopmentCache()
    {
        if(!environment.Development) throw new InvalidOperationException("Development only");
        lock(sync) { version=0; allowed.Clear(); }
        if(File.Exists(store.PolicySnapshotPath)) File.Delete(store.PolicySnapshotPath);
    }
    public long CurrentVersion => version;
    public IReadOnlyList<ClientApplication> VisibleApplications { get { lock(sync) return allowed.Values.Where(x => x.Type is "GAME" or "LAUNCHER").OrderBy(x => x.LaunchOrder).Select(x => new ClientApplication(x.Code,x.Name,x.Type)).ToList(); } }

    public Task ApplyAsync(SignedStationPolicy signed, Guid stationId, CancellationToken ct)
    {
        var phase=CryptographicFailurePhase.ConfigurationSignature;
        try
        {
            if(string.IsNullOrEmpty(signed.Payload) || string.IsNullOrEmpty(signed.Signature)) throw new CryptographicException("Signed station policy is required");
            byte[] payload = Decode(signed.Payload);
            if (signed.Algorithm != "Ed25519" || signed.KeyId != configuration["Policy:SigningKeyId"])
                throw new CryptographicException("Station policy signing key is not trusted");
            var key = NSec.Cryptography.PublicKey.Import(Signature, Convert.FromBase64String(configuration["Policy:SigningPublicKey"] ?? ""), KeyBlobFormat.PkixPublicKey);
            if (!Signature.Verify(key, payload, Decode(signed.Signature))) throw new CryptographicException("Station policy signature is invalid");
            var policy = JsonSerializer.Deserialize<StationPolicy>(payload, new JsonSerializerOptions(JsonSerializerDefaults.Web)) ?? throw new InvalidDataException("Invalid station policy");
            phase=CryptographicFailurePhase.ConfigurationScope;
            if (policy.StationId != stationId) throw new CryptographicException("Station policy scope/version is invalid");
            phase=CryptographicFailurePhase.ConfigurationVersion;
            if (policy.ConfigurationVersion < version)
            {
                var exception=new CryptographicException("Station policy scope/version is invalid");
                if(environment.Development)
                {
                    exception.Data[OperationalEventWriter.CurrentVersionKey]=version;
                    exception.Data[OperationalEventWriter.ReceivedVersionKey]=policy.ConfigurationVersion;
                }
                throw exception;
            }
            if (policy.ConfigurationVersion == version) return Task.CompletedTask;
            foreach (var app in policy.Applications) Validate(app);
            phase=CryptographicFailurePhase.LocalPolicyUpdate;
            lock(osSync)
            {
                PolicyApplication[] previous; lock(sync) previous=allowed.Values.ToArray();
                try
                {
                    lock(sync) { allowed.Clear(); foreach (var app in policy.Applications) allowed.Add(app.Code,app); }
                    ApplyOsPolicy(ct);
                    store.SavePolicy(signed);
                    Games.SetManifest(policy.Applications);
                    version=policy.ConfigurationVersion;
                }
                catch
                {
                    lock(sync) { allowed.Clear(); foreach(var app in previous) allowed.Add(app.Code,app); }
                    appliedActive=null;
                    throw;
                }
            }
            return Task.CompletedTask;
        }
        catch(CryptographicException exception) when(environment.Development)
        {
            OperationalEventWriter.MarkCryptographicPhase(exception,phase);
            throw;
        }
    }

    public void SetSessionActive(bool value)
    {
        lock(osSync)
        {
            if (!value) Games.End();
            lock(sync) { if(active == value && appliedActive == value) return; }
            if(value && File.Exists(Path.Combine(environment.StateDirectory,"startup-review.json"))) throw new InvalidOperationException("Potrebna je provera promena pri prijavi igrača.");
            if(value) { PolicyApplication[] applications; lock(sync) applications=allowed.Values.ToArray(); foreach(var app in applications) Validate(app); }
            lock(sync) active=value;
            try { ApplyOsPolicy(CancellationToken.None); }
            catch { lock(sync) { active=false; appliedActive=null; restrictions.Invalidate(); } throw; }
        }
    }
    public void ReapplyLocked()
    {
        lock(osSync) { appliedActive=null; SetSessionActive(false); }
    }

    public ClientLaunch Launch(string code)
    {
        lock(sync)
        {
            if (!active || appliedActive != true || !allowed.TryGetValue(code,out var app) || app.Type is not ("GAME" or "LAUNCHER")) throw new UnauthorizedAccessException("Application is not launchable");
            return PrepareLaunch(app);
        }
    }
    public IReadOnlyList<ClientLaunch> AutoApplications()
    {
        if(!active || appliedActive != true) throw new UnauthorizedAccessException("Windows policy has not authorized this session");
        lock(sync) return allowed.Values.Where(x => x.AutoStart).OrderBy(x => x.LaunchOrder).Select(PrepareLaunch).ToList();
    }
    ClientLaunch PrepareLaunch(PolicyApplication app)
    {
        Validate(app);
        Games.Expect(app);
        return new(app.ExecutablePath, app.Arguments);
    }
    internal static HashSet<string> LockedExecutables()
    {
        string shell = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory,"..","shell","GManager.Client.Shell.exe"));
        string[] essentials = ["LogonUI.exe","userinit.exe","winlogon.exe","dwm.exe","fontdrvhost.exe","ctfmon.exe","RuntimeBroker.exe","sihost.exe","taskhostw.exe"];
        return essentials.Select(name=>Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"System32",name)).Append(shell).ToHashSet(StringComparer.OrdinalIgnoreCase);
    }

    public void VerifyDesktopClosed()
    {
        if (!LockedVerified) throw new InvalidOperationException("Zaključana politika nije potvrđena.");
        var allowed = LockedExecutables();
        foreach (int pid in WindowsProcessOwner.PlayerProcesses(environment.PlayerSid!))
        {
            try
            {
                using var process = Process.GetProcessById(pid);
                if (!allowed.Contains(process.MainModule?.FileName ?? "") && !process.HasExited)
                    throw new InvalidOperationException("Proces iz administratorske sesije je još aktivan.");
            }
            catch (ArgumentException) { /* Process exited after enumeration. */ }
            catch (System.ComponentModel.Win32Exception ex) { throw new InvalidOperationException("Identitet preostalog procesa nije potvrđen.", ex); }
        }
    }

    public void StopCustomerProcesses() => Games.End();
    internal BasicRestrictionEnforcer? Basic => restrictions as BasicRestrictionEnforcer;

    internal ProcessVerdict EvaluateInstance(PlayerProcess instance, Guid? businessSession, Action<ProcessVerdict>? commit)
    {
        if (!Monitor.TryEnter(osSync)) return new("Unknown", "PolicyTransition");
        try
        {
            if (!EnforcementVerified || version == 0 || appliedActive != active || active != businessSession.HasValue)
                return new("Unknown", "PolicyUnconfirmed");
            var entries = allowed.Values.Where(app => string.Equals(app.ExecutablePath, instance.Path,
                StringComparison.OrdinalIgnoreCase)).Take(2).ToArray();
            if (entries.Length > 1) return new("Unknown", "AmbiguousManifest");
            var app = entries.SingleOrDefault();
            if (businessSession is Guid session)
            {
                bool? owned = Games.Owns(session, instance.SessionId, instance.Pid, instance.Created);
                if (owned is null) return new("OutsideScope", "DifferentGamingSession");
                if (owned == true && app != null) return new("Allow", "VerifiedLaunch");
                // Brokered or delayed launches may still acquire provenance at reconciliation.
                if (app != null) return new("Unknown", "ManifestWithoutVerifiedLaunch");
            }
            var denied = new ProcessVerdict("Deny", active ? "OutsideCatalog" : "StationLocked",
                app?.Type == "GAME" ? app.ExecutableSha256 : null, version, businessSession);
            commit?.Invoke(denied);
            return denied;
        }
        finally { Monitor.Exit(osSync); }
    }
    void ApplyOsPolicy(CancellationToken ct)
    {
        string[] paths;
        lock(sync) paths = allowed.Values.Select(app => app.ExecutablePath).ToArray();
        restrictions.Apply(active ? ClientMode.Active : ClientMode.Locked, paths, ct);
        appliedActive = active;
    }

    internal void ReleaseDesktop()
    {
        lock(osSync)
        {
            if(environment.Development || !EnforcementVerified || active)
                throw new InvalidOperationException("Zaključana zaštita nije potvrđena.");
            appliedActive=null;
            restrictions.ReleaseDesktop();
        }
    }

    void Validate(PolicyApplication app)
    {
        try { ValidateApplication(app); }
        catch(CryptographicException exception) when(environment.Development)
        {
            OperationalEventWriter.MarkCryptographicPhase(exception,CryptographicFailurePhase.ApplicationValidation);
            throw;
        }
    }
    internal static void ValidateApplication(PolicyApplication app)
    {
        if (app.Type is not ("GAME" or "LAUNCHER" or "HELPER")) throw new InvalidDataException("Unknown catalog application type.");
        ApplicationExecutionPolicy.ValidatePath(app.ExecutablePath);
        if(!File.Exists(app.ExecutablePath)) throw new FileNotFoundException("Configured executable is unavailable",app.ExecutablePath);
        for (FileSystemInfo? item = new FileInfo(app.ExecutablePath); item != null;
            item = item is FileInfo file ? file.Directory : ((DirectoryInfo)item).Parent)
            if ((item.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new InvalidDataException("Executable paths through reparse points are not supported.");
        ApplicationExecutionPolicy.ValidateProgram(app.ExecutablePath,FileVersionInfo.GetVersionInfo(app.ExecutablePath).OriginalFilename);
        using var stream = File.Open(app.ExecutablePath, FileMode.Open, FileAccess.Read, FileShare.Read);
        if(app.ExecutableSha256 is not null)
        {
            if(!Convert.ToHexString(SHA256.HashData(stream)).Equals(app.ExecutableSha256,StringComparison.OrdinalIgnoreCase)) throw new CryptographicException("Executable hash mismatch");
        }
        if(app.PublisherCertificateThumbprint is not null || app.Publisher is not null)
        {
#pragma warning disable SYSLIB0057
            using var signer=X509Certificate.CreateFromSignedFile(app.ExecutablePath);
#pragma warning restore SYSLIB0057
            using var certificate=X509CertificateLoader.LoadCertificate(signer.GetRawCertData());
            if(app.PublisherCertificateThumbprint is string pin && !certificate.Thumbprint.Equals(pin,StringComparison.OrdinalIgnoreCase) &&
                !certificate.GetCertHashString(HashAlgorithmName.SHA256).Equals(pin,StringComparison.OrdinalIgnoreCase)) throw new CryptographicException("Executable signer mismatch");
            if(app.Publisher is string publisher && !certificate.Subject.Equals(publisher,StringComparison.OrdinalIgnoreCase) &&
                !certificate.GetNameInfo(X509NameType.SimpleName,false).Equals(publisher,StringComparison.OrdinalIgnoreCase)) throw new CryptographicException("Executable publisher mismatch");
            var verify=new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"System32","WindowsPowerShell","v1.0","powershell.exe")) { UseShellExecute=false,CreateNoWindow=true };
            verify.ArgumentList.Add("-NoProfile");verify.ArgumentList.Add("-NonInteractive");verify.ArgumentList.Add("-Command");
            verify.ArgumentList.Add("$s=Get-AuthenticodeSignature -LiteralPath $env:GM_VERIFY_PATH; if($s.Status -ne 'Valid' -or $s.SignerCertificate.Thumbprint -ne $env:GM_VERIFY_SIGNER){exit 1}");
            verify.Environment["GM_VERIFY_PATH"]=app.ExecutablePath;
            verify.Environment["GM_VERIFY_SIGNER"]=certificate.Thumbprint;
            using var process=Process.Start(verify) ?? throw new CryptographicException("Authenticode verification unavailable");
            if(!process.WaitForExit(15000)) { process.Kill(); throw new CryptographicException("Authenticode verification timed out"); }
            if(process.ExitCode!=0) throw new CryptographicException("Executable Authenticode signature is invalid");
        }
        if(app.ExecutableSha256 is null && app.PublisherCertificateThumbprint is null && app.Publisher is null) throw new CryptographicException("Executable has no trust constraint");
        if(app.MinimumFileVersion is not null && Version.Parse(FileVersionInfo.GetVersionInfo(app.ExecutablePath).FileVersion ?? "0.0") < Version.Parse(app.MinimumFileVersion)) throw new CryptographicException("Executable is too old");
    }
    static byte[] Decode(string value) { var text=value.Replace('-','+').Replace('_','/'); return Convert.FromBase64String(text+new string('=',(4-text.Length%4)%4)); }
}

// Retained for existing policy preview consumers; OS deployment is owned by apply-policy.ps1.
public static class AppLockerXml
{
    public static string Create(StationPolicy policy)
    {
        var rules = policy.Applications.Select(app => new System.Xml.Linq.XElement("FilePathRule",new System.Xml.Linq.XAttribute("Id",Guid.NewGuid()),new System.Xml.Linq.XAttribute("Name",app.Code),new System.Xml.Linq.XAttribute("Description","G-Manager preview"),new System.Xml.Linq.XAttribute("UserOrGroupSid","S-1-5-32-545"),new System.Xml.Linq.XAttribute("Action","Allow"),new System.Xml.Linq.XElement("Conditions",new System.Xml.Linq.XElement("FilePathCondition",new System.Xml.Linq.XAttribute("Path",app.ExecutablePath)))));
        return new System.Xml.Linq.XElement("AppLockerPolicy",new System.Xml.Linq.XAttribute("Version","1"),new System.Xml.Linq.XElement("RuleCollection",new System.Xml.Linq.XAttribute("Type","Exe"),new System.Xml.Linq.XAttribute("EnforcementMode","Enabled"),rules),new System.Xml.Linq.XElement("RuleCollection",new System.Xml.Linq.XAttribute("Type","Script"),new System.Xml.Linq.XAttribute("EnforcementMode","Enabled")),new System.Xml.Linq.XElement("RuleCollection",new System.Xml.Linq.XAttribute("Type","Msi"),new System.Xml.Linq.XAttribute("EnforcementMode","Enabled"))).ToString();
    }
}
