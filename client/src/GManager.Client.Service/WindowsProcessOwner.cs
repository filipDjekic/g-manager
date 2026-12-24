using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using System.Text;
namespace GManager.Client.Service;

internal static class WindowsProcessOwner
{
    [DllImport("kernel32.dll",SetLastError=true)] static extern SafeProcessHandle OpenProcess(uint access,bool inherit,int processId);
    [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out SafeAccessTokenHandle token);
    [DllImport("kernel32.dll")]
    static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder path, ref int length);

    internal static SafeProcessHandle OpenForAudit(int pid) => OpenProcess(0x1000, false, pid);
    internal static SafeProcessHandle OpenForStop(int pid) => OpenProcess(0x1000 | 1, false, pid);
    [DllImport("kernel32.dll")]
    internal static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll")]
    private static extern bool WTSQueryUserToken(uint session, out SafeAccessTokenHandle token);
    private static bool IsPlayerConsole(int session, string? sid)
    {
        if (session <= 0 || WTSGetActiveConsoleSessionId() != (uint)session || !WTSQueryUserToken((uint)session, out var token)) return false;
        using (token)
        using (var owner = new WindowsIdentity(token.DangerousGetHandle())) return owner.User?.Value == sid;
    }

    internal static (int Session, long AuthenticationId)? PlayerConsoleLogon(SafeProcessHandle process, string sid)
    {
        if (TokenSession(process) is not int session || session <= 0 || WTSGetActiveConsoleSessionId() != (uint)session ||
            !WTSQueryUserToken((uint)session, out var consoleToken)) return null;
        using (consoleToken)
        {
            if (!OpenProcessToken(process.DangerousGetHandle(), 8, out var processToken)) return null;
            using (processToken)
            using (var console = new WindowsIdentity(consoleToken.DangerousGetHandle()))
            using (var owner = new WindowsIdentity(processToken.DangerousGetHandle()))
            {
                if (console.User?.Value != sid || owner.User != console.User || owner.IsSystem ||
                    !GetTokenInformation(processToken, 18, out int elevationType, sizeof(int), out _) || elevationType != 1 ||
                    !GetTokenInformation(processToken, 20, out int elevated, sizeof(int), out _) || elevated != 0 ||
                    !ReadTokenStatistics(processToken, 10, out var actual, Marshal.SizeOf<TokenStatistics>(), out _) ||
                    !ReadTokenStatistics(consoleToken, 10, out var current, Marshal.SizeOf<TokenStatistics>(), out _) ||
                    actual.AuthenticationId != current.AuthenticationId) return null;
                return (session, actual.AuthenticationId);
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct TokenStatistics
    {
        public long TokenId, AuthenticationId, ExpirationTime;
        public uint TokenType, ImpersonationLevel, DynamicCharged, DynamicAvailable, GroupCount, PrivilegeCount;
        public long ModifiedId;
    }

    [DllImport("advapi32.dll", EntryPoint = "GetTokenInformation")]
    [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool ReadTokenStatistics(SafeAccessTokenHandle token, int kind, out TokenStatistics value, int length, out int needed);
    [DllImport("kernel32.dll")]
    private static extern uint GetProcessId(SafeProcessHandle process);
    [DllImport("kernel32.dll")]
    private static extern bool IsProcessCritical(SafeProcessHandle process, out bool critical);
    [DllImport("kernel32.dll")]
    private static extern bool GetProcessInformation(SafeProcessHandle process, int kind, out uint protection, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool TerminateProcess(SafeProcessHandle process, uint exitCode);
    internal static bool IsOrdinary(SafeProcessHandle process) =>
        !process.IsInvalid && IsProcessCritical(process, out bool critical) && !critical &&
        GetProcessInformation(process, 7, out uint level, sizeof(uint)) && level == 0xfffffffe; // PROTECTION_LEVEL_NONE

    internal static bool MatchesPlayer(SafeProcessHandle handle, PlayerProcess observed, string? playerSid)
    {
        if (handle.IsInvalid || observed.SessionId <= 0 || observed.Sid != playerSid ||
            !IsPlayerConsole(observed.SessionId, playerSid) || GetProcessId(handle) != observed.Pid ||
            CreationTime(handle) != observed.Created || !IsOrdinary(handle) || TokenSession(handle) != observed.SessionId ||
            OwnerSid(handle) != playerSid || !string.Equals(ImagePath(handle), observed.Path, StringComparison.OrdinalIgnoreCase))
            return false;
        if (!OpenProcessToken(handle.DangerousGetHandle(), 8, out var token)) return false;
        using (token) return GetTokenInformation(token, 20, out int elevated, sizeof(int), out _) && elevated == 0;
    }
    internal static SafeProcessHandle OpenForJob(int pid) => OpenProcess(0x1000 | 0x0100 | 0x0001, false, pid);

    internal static bool AliveAt(SafeProcessHandle handle, long time) =>
        GetProcessTimes(handle, out long start, out long end, out _, out _) && start <= time && (end == 0 || time <= end);

    [DllImport("advapi32.dll")]
    static extern bool GetTokenInformation(SafeAccessTokenHandle token, int kind, out int value, int length, out int needed);

    internal static int? TokenSession(SafeProcessHandle process)
    {
        if (process.IsInvalid || !OpenProcessToken(process.DangerousGetHandle(), 8, out var token)) return null;
        using (token) return GetTokenInformation(token, 12, out int session, sizeof(int), out _) ? session : null;
    }

    internal static long? CreationTime(SafeProcessHandle process) =>
        !process.IsInvalid && GetProcessTimes(process, out long creation, out _, out _, out _) ? creation : null;

    internal static string? ImagePath(SafeProcessHandle process)
    {
        int length = 512;
        var path = new StringBuilder(length);
        if (QueryFullProcessImageName(process, 0, path, ref length)) return path.ToString();
        if (Marshal.GetLastWin32Error() != 122) return null; // ERROR_INSUFFICIENT_BUFFER
        length = 32768;
        path.EnsureCapacity(length);
        return QueryFullProcessImageName(process, 0, path, ref length) ? path.ToString() : null;
    }

    internal static string? OwnerSid(SafeProcessHandle process)
    {
        if (!OpenProcessToken(process.DangerousGetHandle(), 8, out var token)) return null;
        using (token)
        using (var identity = new WindowsIdentity(token.DangerousGetHandle())) return identity.User?.Value;
    }
    [DllImport("wtsapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool WTSEnumerateProcessesW(IntPtr server, int reserved, int version, out IntPtr buffer, out int count);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr buffer);
    [StructLayout(LayoutKind.Sequential)]
    struct WtsProcess { public int SessionId, ProcessId; public IntPtr ProcessName, UserSid; }

    public static List<int> PlayerProcesses(string sid)
    {
        if (!WTSEnumerateProcessesW(IntPtr.Zero, 0, 1, out var buffer, out int count))
            throw new InvalidOperationException("Nije moguće proveriti procese naloga igrača.");
        try
        {
            var ids = new List<int>();
            int size = Marshal.SizeOf<WtsProcess>();
            for (int index = 0; index < count; index++)
            {
                var row = Marshal.PtrToStructure<WtsProcess>(IntPtr.Add(buffer, index * size));
                if (row.UserSid != IntPtr.Zero && new SecurityIdentifier(row.UserSid).Value == sid) ids.Add(row.ProcessId);
            }
            return ids;
        }
        finally { WTSFreeMemory(buffer); }
    }
    public static bool IsPlayer(Process process,string sid)
    {
        using var handle=OpenProcess(0x1000,false,process.Id);
        if(handle.IsInvalid || !OpenProcessToken(handle.DangerousGetHandle(),8,out var token)) return false;
        using(token) using(var identity=new WindowsIdentity(token.DangerousGetHandle())) return identity.User?.Value == sid;
    }
}
