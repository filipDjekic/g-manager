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
    public bool Configured => !environment.Development && environment.MaintenanceSid is not null;

    public void Open(DateTimeOffset deadline)
    {
        var (_, name, flags) = Account();
        ProtectedIdentityStore.AtomicWrite(Journal, JsonSerializer.SerializeToUtf8Bytes(new { deadline }));
        SetUserInfo(name, 1017, checked((uint)deadline.ToUnixTimeSeconds()));
        if ((flags & AccountDisabled) != 0) SetUserInfo(name, 1008, flags & ~AccountDisabled);
    }

    public void Close()
    {
        if (!Configured) return;
        var (sid, name, flags) = Account();
        if ((flags & AccountDisabled) == 0) SetUserInfo(name, 1008, flags | AccountDisabled);
        foreach (int session in Sessions(sid))
            if (!WTSLogoffSession(IntPtr.Zero, session, true)) throw Failure("Odjava namenske Windows sesije nije potvrđena.");
        if (Sessions(sid).Count > 0) throw new InvalidOperationException("Namenska Windows sesija je i dalje otvorena.");
        File.Delete(Journal);
    }

    (SecurityIdentifier Sid, string Name, uint Flags) Account()
    {
        if (!Configured) throw new InvalidOperationException("Namenski Windows nalog za održavanje nije podešen.");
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
