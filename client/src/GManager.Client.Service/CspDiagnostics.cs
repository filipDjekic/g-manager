using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;

namespace GManager.Client.Service;

// One synchronous bridge command per process. Metadata always describes the expected
// collection or the payload being sent. Null denotes an unknown size before a read.
internal sealed class CspDiagnostics(string directory, Guid runId, Guid transactionId, Guid commandId, string phase)
{
    internal Guid Group { get; set; }
    internal string Phase { get; set; } = phase;
    readonly ConditionalWeakTable<XElement, Payload> payloads = new();
    internal sealed record Payload(string Xml, int Rules, int Bytes);
    internal Payload Metadata(XElement element) => payloads.GetValue(element, node =>
    {
        var xml = node.ToString(SaveOptions.DisableFormatting);
        return new(xml, node.Elements().Count(), Encoding.UTF8.GetByteCount(xml));
    });

    internal T Measure<T>(string operation, Func<T> work, string? type = null, Payload? payload = null, int? encodedBytes = null)
    {
        var id = Guid.NewGuid();
        var start = DateTimeOffset.UtcNow;
        var clock = Stopwatch.StartNew();
        void Record(string result, Exception? error = null)
        {
            var collection = type == null ? default : AppLockerCspProvider.Collections[type];
            string? message = error?.Message;
            if (message?.Length > 512) message = message[..512];
            if (message?.Contains('<') == true || message?.Contains("&lt;") == true) message = null;
            var line = JsonSerializer.SerializeToUtf8Bytes(new
            {
                runId, transactionId, commandId, phase = Phase, operation, operationId = id, collection = type,
                wmiClass = collection.ClassName, instanceId = collection.Instance,
                parentId = Group == Guid.Empty ? null : AppLockerCspProvider.Parent(Group),
                pid = Environment.ProcessId, startedAt = start,
                endedAt = result == "Started" ? (DateTimeOffset?)null : DateTimeOffset.UtcNow,
                durationMs = result == "Started" ? (long?)null : clock.ElapsedMilliseconds,
                ruleCount = payload?.Rules, xmlBytes = payload?.Bytes, encodedBytes, result,
                hresult = error != null ? $"0x{error.HResult:X8}" : result == "Succeeded" ? "0x00000000" : null,
                exception = error?.GetType().FullName, message,
                wmiStatus = error is System.Management.ManagementException wmi ? $"0x{(int)wmi.ErrorCode:X8}" : null
            });
            string path = Path.Combine(directory, "csp-bridge.jsonl");
            // Waiters also record the start of mutex acquisition. Serialize rotation
            // independently of the bridge lock which can be held inside WMI.
            using var gate = new Mutex(false, @"Global\GManager.Client.CspTrace");
            try { if (!gate.WaitOne(TimeSpan.FromSeconds(5))) throw new IOException("CSP diagnostic log is busy."); }
            catch (AbandonedMutexException) { }
            try
            {
                if (File.Exists(path) && new FileInfo(path).Length >= 4 * 1024 * 1024)
                    File.Move(path, path + ".1", true);
                using var file = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read);
                file.Write(line);
                file.WriteByte((byte)'\n');
                file.Flush(true);
            }
            finally { gate.ReleaseMutex(); }
        }
        Record("Started");
        void Finish(string result, Exception? error = null)
        {
            try { Record(result, error); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // A missing completion is visible in the report. Preserve the
                // actual result, particularly after a durable journal commit.
                Console.Error.WriteLine($"CSP diagnostic completion unavailable: {id} ({ex.GetType().Name})");
            }
        }
        T result;
        try { result = work(); }
        catch (Exception ex) { Finish("Failed", ex); throw; }
        Finish("Succeeded");
        return result;
    }
}
