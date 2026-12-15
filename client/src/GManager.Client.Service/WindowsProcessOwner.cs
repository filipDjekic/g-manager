using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
namespace GManager.Client.Service;

internal static class WindowsProcessOwner
{
    [DllImport("kernel32.dll",SetLastError=true)] static extern SafeProcessHandle OpenProcess(uint access,bool inherit,int processId);
    [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out SafeAccessTokenHandle token);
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
