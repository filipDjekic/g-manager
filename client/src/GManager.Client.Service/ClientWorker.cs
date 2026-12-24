using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using Microsoft.Win32.SafeHandles;
using GManager.Client.Domain;
namespace GManager.Client.Service;

public sealed class ClientWorker(ClientRuntime runtime, ClientEnvironment environment, ILogger<ClientWorker> logger,
    IHostLifetime hostLifetime) : BackgroundService
{
    const int ErrorPipeLocal=229;
    const int ErrorExceptionInService=1064;
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool GetNamedPipeClientComputerName(SafePipeHandle pipe,StringBuilder name,uint length);
    [DllImport("kernel32.dll", SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint processId);

    (int Pid, long StartTicks) InstalledShell(NamedPipeServerStream pipe)
    {
        if (!GetNamedPipeClientProcessId(pipe.SafePipeHandle,out uint pid) || pid == 0 || pid > int.MaxValue) return default;
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById((int)pid);
            var output = new DirectoryInfo(AppContext.BaseDirectory);
            string path = environment.Development
                ? Path.GetFullPath(Path.Combine(output.FullName, "..", "..", "..", "..", "GManager.Client.Shell",
                    "bin", output.Parent!.Name, output.Name, "GManager.Client.Shell.exe"))
                : Path.GetFullPath(Path.Combine(output.FullName, "..", "shell", "GManager.Client.Shell.exe"));
            return string.Equals(path,process.MainModule?.FileName,StringComparison.OrdinalIgnoreCase)
                ? ((int)pid, process.StartTime.ToUniversalTime().Ticks) : default;
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { return default; }
    }
    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        try
        {
            await runtime.Recover(ct);
            using var lifetime=CancellationTokenSource.CreateLinkedTokenSource(ct);
            var tasks=new[]{RunPipe(false,lifetime.Token),RunPipe(true,lifetime.Token),RefreshLoop(lifetime.Token),DeadlineLoop(lifetime.Token)};
            try { await Task.WhenAny(tasks); lifetime.Cancel(); await Task.WhenAll(tasks); }
            finally { runtime.Shutdown(); }
            if(!ct.IsCancellationRequested) throw new InvalidOperationException("Client worker stopped unexpectedly.");
        }
        catch(OperationCanceledException) when(ct.IsCancellationRequested) { }
        catch
        {
            // SCM failure actions also cover a host that shuts down cleanly after a worker fault.
            if(hostLifetime is ServiceBase service) service.ExitCode=ErrorExceptionInService;
            Environment.ExitCode=1;
            throw;
        }
    }
    async Task RefreshLoop(CancellationToken ct)
    {
        using var timer=new PeriodicTimer(TimeSpan.FromSeconds(10));
        do { await runtime.Refresh(ct); } while(await timer.WaitForNextTickAsync(ct));
    }
    async Task DeadlineLoop(CancellationToken ct)
    {
        using var timer=new PeriodicTimer(TimeSpan.FromSeconds(1));
        while(await timer.WaitForNextTickAsync(ct)) runtime.Tick();
    }
    async Task RunPipe(bool admin,CancellationToken ct)
    {
        while(!ct.IsCancellationRequested)
        {
            try
            {
                await using var pipe=LocalPipeAcl.Create(environment,admin);
                runtime.SetPipeListening(admin,true);
                while(!ct.IsCancellationRequested)
                {
                    await pipe.WaitForConnectionAsync(ct);
                    try { await ServePipe(pipe,admin,ct); }
                    catch(OperationCanceledException) when(ct.IsCancellationRequested) { return; }
                    catch(Exception ex)
                    {
                        runtime.RecordPipeFailure(admin);
                        logger.LogDebug("Local IPC request ended: {Type}",ex.GetType().Name);
                    }
                    finally { pipe.Disconnect(); }
                }
            }
            catch(OperationCanceledException) when(ct.IsCancellationRequested) { return; }
            catch(Exception ex) { logger.LogWarning("Local IPC listener failed: {Type}",ex.GetType().Name); }
            finally { runtime.SetPipeListening(admin,false); }
            await Task.Delay(TimeSpan.FromSeconds(2),ct);
        }
    }
    async Task ServePipe(NamedPipeServerStream pipe,bool admin,CancellationToken ct)
    {
        var computer=new StringBuilder(256);
        if(GetNamedPipeClientComputerName(pipe.SafePipeHandle,computer,(uint)computer.Capacity))
        {
            if(!computer.ToString().TrimStart('\\').Equals(Environment.MachineName,StringComparison.OrdinalIgnoreCase)) return;
        }
        else if(Marshal.GetLastPInvokeError()!=ErrorPipeLocal) return;
        using var timeout=CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(15));
        using var reader=new StreamReader(pipe,new UTF8Encoding(false),false,4096,true);
        using var writer=new StreamWriter(pipe,new UTF8Encoding(false),4096,true) { AutoFlush=true };
        string line=await PipeLine.Read(reader,timeout.Token);
        bool authorized=false;
        string? caller=null;
        pipe.RunAsClient(()=> { using var identity=WindowsIdentity.GetCurrent(); caller=identity.User?.Value; authorized=new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator); });
        var request=JsonSerializer.Deserialize<LocalRequest>(line);
        if(request is null) return;
        if (request.Type == "administrative-operation" && request.AdministrativeAction == AdministrativeAction.DESKTOP)
            timeout.CancelAfter(TimeSpan.FromSeconds(35));
        bool playerCaller;
        using(var self=WindowsIdentity.GetCurrent()) playerCaller=caller==(environment.Development?self.User!.Value:environment.PlayerSid);
        if(!admin) authorized=request.Type=="status" || authorized || playerCaller;
        if(request.Type=="order-history" && (admin || !playerCaller))
        {
            await Reply(new(false,"Pregled narudžbina je dostupan u aktivnoj gaming sesiji.",ClientViewState.Locked()),reader,writer,timeout.Token);
            return;
        }
        var shell = !admin && playerCaller
            && request.Type is "status" or "login" or "launch" or "administrative-login" or "administrative-operation" or "desktop-confirm" ? InstalledShell(pipe) : default;
        var response=authorized ? await runtime.Handle(request,admin,timeout.Token,shell) : new LocalResponse(false,"Potrebna je administratorska autorizacija kroz UAC.",runtime.State);
        response=response with { State=response.State with { ServerConnected=runtime.ServerConnected } };
        if(request.Type=="status" && !playerCaller && !admin) response=response with { State=response.State with { CustomerName=null,SessionId=null,Heading=response.State.Mode==ClientMode.Active?"Aktivna gaming sesija":response.State.Heading } };
        await Reply(response,reader,writer,timeout.Token);
    }
    static async Task Reply(LocalResponse response,StreamReader reader,StreamWriter writer,CancellationToken ct)
    {
        await writer.WriteLineAsync(JsonSerializer.Serialize(response).AsMemory(),ct);
        // Reusing a server handle requires Disconnect, which discards unread output.
        // Give the one-request client time to consume its response and close the connection.
        using var drain=CancellationTokenSource.CreateLinkedTokenSource(ct);
        drain.CancelAfter(TimeSpan.FromSeconds(2));
        try { await reader.ReadAsync(new char[1].AsMemory(),drain.Token); }
        catch(OperationCanceledException) when(drain.IsCancellationRequested) { }
    }
}
public static class LocalPipeAcl
{
    public static NamedPipeServerStream Create(ClientEnvironment environment,bool admin)
    {
        var security=new PipeSecurity();
        security.SetAccessRuleProtection(true,false);
        security.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid,null),PipeAccessRights.FullControl,AccessControlType.Allow));
        security.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid,null),PipeAccessRights.FullControl,AccessControlType.Allow));
        if (environment.Development)
        {
            using var identity = WindowsIdentity.GetCurrent();
            security.AddAccessRule(new PipeAccessRule(identity.User!, PipeAccessRights.FullControl, AccessControlType.Allow));
        }
        else if(!admin) security.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid,null),PipeAccessRights.ReadWrite,AccessControlType.Allow));
        return NamedPipeServerStreamAcl.Create(environment.PipeName+(admin?".Admin":""),PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous|PipeOptions.FirstPipeInstance,4096,4096,security);
    }
}
internal static class PipeLine
{
    public static async Task<string> Read(StreamReader reader,CancellationToken ct)
    {
        var line=new StringBuilder(); var buffer=new char[1];
        while(await reader.ReadAsync(buffer.AsMemory(),ct)!=0) { if(buffer[0]=='\n') return line.ToString(); if(line.Length>=16384) throw new InvalidDataException("IPC message too large"); line.Append(buffer[0]); }
        throw new EndOfStreamException();
    }
}
