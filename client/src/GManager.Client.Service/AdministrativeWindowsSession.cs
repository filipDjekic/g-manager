using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace GManager.Client.Service;

internal sealed class AdministrativeWindowsSession(ClientEnvironment environment)
{
    const uint AccountDisabled = 2;
    const int NoToken = 1008;
    string Journal => Path.Combine(environment.StateDirectory, "administrative-desktop.json");
    public bool Configured => !environment.Development && environment.PlayerSid != null;
    public bool Pending => File.Exists(Journal);
    public void Arm(DateTimeOffset deadline, bool forLogoff = false)
    {
        if (!Configured || !forLogoff && File.Exists(Path.Combine(environment.StateDirectory,"startup-review.json")))
            throw new InvalidOperationException("Potrebna je provera trajnih postavki naloga igrača.");
        ProtectedIdentityStore.AtomicWrite(Journal, JsonSerializer.SerializeToUtf8Bytes(new { deadline, playerSid=environment.PlayerSid }));
    }
    public void Close(Action verifyLocked)
    {
        if (!Pending) return;
        if (!Configured) throw new InvalidOperationException("Identitet naloga za oporavak nije potvrđen.");
        using var record=JsonDocument.Parse(File.ReadAllBytes(Journal));
        if(record.RootElement.TryGetProperty("playerSid",out var player))
        {
            if(player.GetString()!=environment.PlayerSid) throw new InvalidOperationException("SID u dnevniku održavanja je promenjen.");
            LogOffPlayer(environment.PlayerSid!);
            verifyLocked();
            File.Delete(Journal);
            return;
        }
        // Complete the cleanup of an already-open session from an older installation.
        var (sid, name, flags) = Account();
        if ((flags & AccountDisabled) == 0) SetUserInfo(name, 1008, flags | AccountDisabled);
        foreach (int session in Sessions(sid))
            if (!WTSLogoffSession(IntPtr.Zero, session, true)) throw Failure("Odjava namenske Windows sesije nije potvrđena.");
        if (Sessions(sid).Count > 0) throw new InvalidOperationException("Namenska Windows sesija je i dalje otvorena.");
        verifyLocked();
        File.Delete(Journal);
    }

    internal static void LogOffPlayer(string playerSid)
    {
        var sid = new SecurityIdentifier(playerSid);
        foreach (int session in Sessions(sid))
            if (!WTSLogoffSession(IntPtr.Zero, session, true)) throw Failure("Odjava naloga igrača nije potvrđena.");
        if (Sessions(sid).Count != 0) throw new InvalidOperationException("Windows sesija igrača je i dalje otvorena.");
    }

    (SecurityIdentifier Sid, string Name, uint Flags) Account()
    {
        if (environment.MaintenanceSid is null) throw new InvalidOperationException("Namenski Windows nalog za održavanje nije podešen.");
        var sid = new SecurityIdentifier(environment.MaintenanceSid!);
        var account = ((NTAccount)sid.Translate(typeof(NTAccount))).Value.Split('\\');
        if (sid.Value == environment.PlayerSid || sid.Value.EndsWith("-500", StringComparison.Ordinal)
            || account.Length != 2 || !account[0].Equals(Environment.MachineName, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Namenski Windows nalog nije ispravno podešen.");
        uint status = NetUserGetInfo(null, account[1], 23, out var data);
        if (status != 0) throw Failure("Nalog za održavanje nije dostupan.", checked((int)status));
        try
        {
            var value = Marshal.PtrToStructure<UserInfo>(data);
            if (new SecurityIdentifier(value.Sid) != sid) throw new InvalidOperationException("SID naloga za održavanje je promenjen.");
            return (sid, account[1], value.Flags);
        }
        finally { NetApiBufferFree(data); }
    }

    // Resolve and read Startup under the player's token. SYSTEM never follows a player-controlled path.
    internal static string StartupDigest(string playerSid)
    {
        using var caller = WindowsIdentity.GetCurrent();
        if (!caller.IsSystem) throw new UnauthorizedAccessException();
        var sid = new SecurityIdentifier(playerSid);
        int session = Sessions(sid).Single();
        if (!WTSQueryUserToken((uint)session, out var userToken)) throw Failure("Nedostaje token naloga igrača.");
        using (userToken)
        using (var user = new WindowsIdentity(userToken.DangerousGetHandle()))
        {
            if (user.User != sid) throw new UnauthorizedAccessException();
            return WindowsIdentity.RunImpersonated(userToken, () =>
            {
                Guid id = new("B97D20BB-F46A-4C97-BA10-5E3608430854"); // FOLDERID_Startup
                int hr = SHGetKnownFolderPath(ref id, 0x4000, userToken, out var data);
                string path;
                try { Marshal.ThrowExceptionForHR(hr); path = Marshal.PtrToStringUni(data)!; }
                finally { Marshal.FreeCoTaskMem(data); }
                if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\", StringComparison.Ordinal) ||
                    new DriveInfo(Path.GetPathRoot(path)!).DriveType != DriveType.Fixed)
                    throw new InvalidDataException("Startup direktorijum nije na lokalnom disku.");
                // Walk top-down, detecting redirection before entering any child directory.
                var root = new DirectoryInfo(path);
                var parents = new Stack<DirectoryInfo>();
                for (var parent = root; parent != null; parent = parent.Parent) parents.Push(parent);
                foreach (var parent in parents)
                {
                    FileAttributes attrs;
                    try { attrs = File.GetAttributes(parent.FullName); }
                    catch (DirectoryNotFoundException) { return "ABSENT"; }
                    catch (FileNotFoundException) { return "ABSENT"; }
                    if ((attrs & FileAttributes.ReparsePoint) != 0) throw new InvalidDataException("Preusmeren Startup direktorijum.");
                }
                using var hash = System.Security.Cryptography.IncrementalHash.CreateHash(System.Security.Cryptography.HashAlgorithmName.SHA256);
                int count = 0;
                long bytes = 0;
                foreach (var entry in root.EnumerateFileSystemInfos().OrderBy(e => e.Name, StringComparer.Ordinal))
                {
                    if (++count > 512 || entry is not FileInfo file || (entry.Attributes & FileAttributes.ReparsePoint) != 0)
                        throw new InvalidDataException("Sadržaj Startup direktorijuma zahteva lokalnu proveru.");
                    using var stream = file.Open(FileMode.Open, FileAccess.Read, FileShare.Read);
                    bytes += stream.Length;
                    if (bytes > 64 * 1024 * 1024) throw new InvalidDataException("Startup direktorijum zahteva lokalnu proveru.");
                    hash.AppendData(System.Text.Encoding.UTF8.GetBytes(entry.Name + "\0"));
                    hash.AppendData(System.Security.Cryptography.SHA256.HashData(stream));
                }
                return Convert.ToHexString(hash.GetHashAndReset());
            });
        }
    }
    [DllImport("shell32.dll", ExactSpelling=true)]
    static extern int SHGetKnownFolderPath(ref Guid folder, uint flags, SafeAccessTokenHandle token, out IntPtr path);

    static List<int> Sessions(SecurityIdentifier sid)
    {
        if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out var data, out int count))
            throw Failure("Windows sesije nisu dostupne za proveru.");
        var result = new List<int>();
        try
        {
            for (int index = 0; index < count; index++)
            {
                var session = Marshal.PtrToStructure<SessionInfo>(IntPtr.Add(data, index * Marshal.SizeOf<SessionInfo>()));
                if (session.Id == 0) continue;
                if (!WTSQueryUserToken((uint)session.Id, out var token))
                {
                    if (Marshal.GetLastWin32Error() == NoToken) continue;
                    throw Failure("Identitet Windows sesije nije potvrđen.");
                }
                using (token)
                using (var identity = new WindowsIdentity(token.DangerousGetHandle()))
                    if (identity.User == sid) result.Add(session.Id);
            }
            return result;
        }
        finally { WTSFreeMemory(data); }
    }

    static void SetUserInfo(string name, uint level, uint value)
    {
        uint status = NetUserSetInfo(null, name, level, ref value, out _);
        if (status != 0) throw Failure("Promena statusa namenskog naloga nije potvrđena.", checked((int)status));
    }

    static InvalidOperationException Failure(string message, int? code = null) =>
        new(message, new Win32Exception(code ?? Marshal.GetLastWin32Error()));

    [StructLayout(LayoutKind.Sequential)] struct UserInfo { public IntPtr Name, FullName, Comment; public uint Flags; public IntPtr Sid; }
    [StructLayout(LayoutKind.Sequential)] struct SessionInfo { public int Id; public IntPtr StationName; public int State; }
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern uint NetUserGetInfo(string? server, string name, uint level, out IntPtr data);
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern uint NetUserSetInfo(string? server, string name, uint level, ref uint data, out uint parameterError);
    [DllImport("netapi32.dll")] static extern uint NetApiBufferFree(IntPtr data);
    [DllImport("wtsapi32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr data, out int count);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr data);
    [DllImport("wtsapi32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool WTSQueryUserToken(uint sessionId, out SafeAccessTokenHandle token);
    [DllImport("wtsapi32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool WTSLogoffSession(IntPtr server, int sessionId, [MarshalAs(UnmanagedType.Bool)] bool wait);
}
