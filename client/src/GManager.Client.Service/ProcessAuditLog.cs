using System.Text.Json;

namespace GManager.Client.Service;

// Single writer in the protected service state directory. Keep the current and previous segment.
internal sealed class ProcessAuditLog(string directory) : IDisposable
{
    private readonly string path = Path.Combine(directory, "process-audit.jsonl");
    private FileStream? stream;

    internal void Write<T>(T record)
    {
        byte[] line = JsonSerializer.SerializeToUtf8Bytes(record);
        try
        {
            stream ??= Open();
            if (stream.Position + line.Length + 1 > 8 * 1024 * 1024)
            {
                Close();
                File.Move(path, path + ".1", overwrite: true);
                stream = Open();
            }
            stream.Write(line);
            stream.WriteByte((byte)'\n');
        }
        catch (IOException)
        {
            Close();
            throw;
        }
    }

    internal void Flush() => stream?.Flush();

    private FileStream Open() => new(path, FileMode.Append, FileAccess.Write, FileShare.Read | FileShare.Delete);

    private void Close()
    {
        var previous = stream;
        stream = null;
        previous?.Dispose();
    }

    public void Dispose() => Close();
}
