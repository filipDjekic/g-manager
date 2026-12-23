using System.Runtime.InteropServices;

namespace GManager.Client.Shell;

// Installed on the interactive WPF dispatcher. The callback keeps no key history.
internal sealed class StationShortcutHook : IDisposable
{
    private delegate nint KeyboardProc(int code, nint message, nint data);
    private readonly KeyboardProc callback;
    private nint hook;
    private bool filter;
    private long lastCallback;
    private long retryAt;
    internal StationShortcutHook() => callback = OnKeyboard;
    internal string Status => !filter ? "Inactive" : hook == 0 ? "InstallFailed" :
        lastCallback == 0 ? "Installed" : "CallbackObserved";
    internal long? CallbackAgeSeconds => lastCallback == 0 ? null : (Environment.TickCount64 - lastCallback) / 1000;

    internal void SetEnabled(bool enabled)
    {
        filter = enabled;
        if (!enabled) { Dispose(); return; }
        if (hook != 0 || Environment.TickCount64 < retryAt) return;
        retryAt = Environment.TickCount64 + 5000;
        hook = SetWindowsHookEx(13, callback, GetModuleHandle(null), 0);
    }

    private nint OnKeyboard(int code, nint message, nint data)
    {
        if (code == 0 && filter)
        {
            lastCallback = Environment.TickCount64;
            int key = Marshal.ReadInt32(data);
            int flags = Marshal.ReadInt32(data, 8);
            // Windows keys and Alt+Tab. Delete and secure-attention input are never handled.
            if (key is 0x5B or 0x5C || key == 0x09 && (flags & 0x20) != 0) return 1;
        }
        return CallNextHookEx(0, code, message, data);
    }

    public void Dispose()
    {
        filter = false;
        if (hook != 0 && (UnhookWindowsHookEx(hook) || Marshal.GetLastWin32Error() == 1404)) hook = 0;
        lastCallback = 0;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint SetWindowsHookEx(int type, KeyboardProc callback, nint module, uint thread);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool UnhookWindowsHookEx(nint hook);
    [DllImport("user32.dll")] private static extern nint CallNextHookEx(nint hook, int code, nint message, nint data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern nint GetModuleHandle(string? name);
}
