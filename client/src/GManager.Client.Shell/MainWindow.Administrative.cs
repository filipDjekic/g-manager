using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Windows;
using System.Windows.Controls;
using GManager.Client.Domain;

namespace GManager.Client.Shell;

public partial class MainWindow
{
    string? administrativeResult;
    bool administrativePanelOpen;


    [DllImport("user32.dll")] static extern IntPtr GetShellWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string className, string? title);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out int pid);

    static (int Pid, long Created) ExplorerDesktop()
    {
        if (GetWindowThreadProcessId(GetShellWindow(), out int pid) == 0 ||
            GetWindowThreadProcessId(FindWindow("Shell_TrayWnd", null), out int tray) == 0 || pid != tray) return default;
        try
        {
            using var process = Process.GetProcessById(pid);
            return (pid, process.StartTime.ToUniversalTime().ToFileTimeUtc());
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        { return default; }
    }

    async Task<LocalResponse> EstablishDesktop(Guid access, Guid ticket, ClientViewState approved)
    {
        var desktop = ExplorerDesktop();
        try
        {
            using var user = WindowsIdentity.GetCurrent();
            if (development || user.IsSystem || new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator) ||
                approved.Administrative?.LeaseDeadline is not DateTimeOffset deadline || DateTimeOffset.UtcNow + approved.ServerOffset >= deadline)
                throw new InvalidOperationException();
            if (desktop.Pid == 0)
            {
                string windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
                using var launch = Process.Start(new ProcessStartInfo(System.IO.Path.Combine(windows, "explorer.exe"))
                    { UseShellExecute = false, WorkingDirectory = windows });
                for (int i = 0; i < 20 && desktop.Pid == 0; i++)
                {
                    await Task.Delay(200);
                    desktop = ExplorerDesktop();
                }
            }
        }
        catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception or UnauthorizedAccessException)
        { desktop = default; }
        return await Send(new("desktop-confirm", ticket.ToString(), SessionId: access, DesktopPid: desktop.Pid, DesktopCreated: desktop.Created));
    }

    async void Administrative_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name } || !Enum.TryParse<AdministrativeAction>(name, out var action)
            || currentState.Mode != ClientMode.AdministrativeSession || currentState.SessionId is not Guid accessId
            || !serviceAvailable || sessionExpired || acting) return;

        string? confirmation = action switch
        {
            AdministrativeAction.DESKTOP => "Otvoriće se Windows radna površina pod standardnim nalogom igrača. Sačuvajte rad pre isteka dozvole.",
            AdministrativeAction.MAINTENANCE_START => "Aktivirati održavanje ove stanice?",
            AdministrativeAction.MAINTENANCE_END => "Završiti održavanje i odjaviti Windows sesiju igrača? Sačuvajte otvorene datoteke.",
            AdministrativeAction.RESTART => "Završiti administratorsku sesiju i ponovo pokrenuti Client?",
            AdministrativeAction.UPDATE => "Završiti administratorsku sesiju i instalirati odobreno izdanje?",
            AdministrativeAction.REPAIR => "Završiti administratorsku sesiju i pokrenuti popravku instalacije?",
            AdministrativeAction.SUPPORT_BUNDLE => "Sačuvati dijagnostički paket u zaštićenoj fascikli stanice?",
            AdministrativeAction.END or AdministrativeAction.LOCK => "Završiti pristup i zaključati stanicu? Sačuvajte otvorene datoteke.",
            _ => null
        };
        if (confirmation is not null && MessageBox.Show(this, confirmation, "Potvrda administratorske akcije",
                MessageBoxButton.OKCancel, MessageBoxImage.Warning, MessageBoxResult.Cancel) != MessageBoxResult.OK) return;

        acting = true;
        actionVersion++;
        UpdateControls();
        try
        {
            bool confirmed = confirmation is not null;
            var response = await Send(new("administrative-operation", Guid.NewGuid().ToString("N"), SessionId: accessId,
                AdministrativeAction: action, Confirmed: confirmed, SupportsDesktopConfirmation: true));
            if (action == AdministrativeAction.DESKTOP && response.Success && response.DesktopTicket is Guid ticket)
                response = await EstablishDesktop(accessId, ticket, response.State);
            administrativeResult = response.AdministrativeResult ?? administrativeResult;
            Render(response.State);
            AdministrativeNotice.Text = response.Error ?? "";
            if (!response.Success || response.State.Mode != ClientMode.AdministrativeSession) return;
            if (action == AdministrativeAction.MINIMIZE) WindowState = WindowState.Minimized;
            if (action == AdministrativeAction.PANEL) { administrativePanelOpen = true; RenderAdministration(); }
            if (action == AdministrativeAction.DESKTOP && response.State.Administrative?.DesktopActive == true)
                WindowState = WindowState.Minimized;
        }
        catch
        {
            ServiceUnavailable();
            AdministrativeNotice.Text = "Ishod administratorske operacije nije potvrđen.";
        }
        finally { acting = false; UpdateControls(); }
    }

    void RenderAdministration()
    {
        if (currentState.Administrative is not { } view || currentState.Mode != ClientMode.AdministrativeSession
            || sessionExpired || !serviceAvailable) return;
        AdministrativeHeading.Text = $"{view.Name} · {view.StationName}";
        AdministrativeReason.Text = view.Reason ?? "";
        AdministrativeHealth.Text = string.Join("\n", new[] {
            $"Backend  ·  {(currentState.ServerConnected == true ? "Povezan" : "Veza nije potvrđena")}",
            "Windows servis  ·  Radi",
            $"Windows zaštita  ·  {(view.ProtectionVerified ? "Potvrđena" : "Nepotvrđena")}",
            $"Identitet stanice  ·  {(view.IdentityReady ? "Registrovan" : "Nije dostupan")}",
            $"Client  ·  Instalirano {view.InstalledVersion}  /  Dostupno {view.AvailableVersion ?? "Nije potvrđeno"}",
            $"Ažuriranje  ·  {UpdateLabel(view.UpdateStatus)}",
            $"Windows radna površina  ·  {(view.DesktopActive ? "Potvrđena" : "Zatvorena")}",
            $"Održavanje  ·  {(view.MaintenanceActive ? "Aktivno" : "Isključeno")}",
            view.Warning is null ? "" : $"Sistemsko upozorenje  ·  {UpdateLabel(view.Warning)} ({view.Warning})"
        }).TrimEnd();
        AdministrativePanel.Visibility = administrativePanelOpen ? Visibility.Visible : Visibility.Collapsed;
        AdministrativeResult.Text = administrativeResult ?? "";
        AdministrativeResult.Visibility = string.IsNullOrWhiteSpace(administrativeResult) ? Visibility.Collapsed : Visibility.Visible;
    }

    void UpdateAdministrativeControls(bool available)
    {
        var view = currentState.Administrative;
        bool enabled = available && currentState.Mode == ClientMode.AdministrativeSession && currentState.ServerConnected == true;
        AdministrativeActions.IsEnabled = AdministrativeTools.IsEnabled = enabled;
        foreach (var child in AdministrativeTools.Children.OfType<Button>())
            child.IsEnabled = view?.SystemOperations == true || Equals(child.Tag, "DIAGNOSTICS");
        AdministrativeDesktopButton.IsEnabled = view is { SystemOperations: true, DesktopAvailable: true };
        AdministrativeMaintenanceStart.IsEnabled = view is { SystemOperations: true, MaintenanceActive: false };
        AdministrativeMaintenanceEnd.IsEnabled = view is { SystemOperations: true, MaintenanceActive: true };
        AdministrativeUpdateButton.IsEnabled = view?.SystemOperations == true && Version.TryParse(view.AvailableVersion, out var availableVersion)
            && Version.TryParse(view.InstalledVersion, out var installedVersion) && availableVersion > installedVersion;
    }

    static string UpdateLabel(string? code) => code switch
    {
        "CURRENT" => "Ažuran", "DEFERRED" => "Odloženo", "DOWNLOADING" => "Preuzimanje", "FAILED" => "Neuspešno",
        "ROLLED_BACK" => "Vraćena prethodna verzija", null or "UNKNOWN" => "Nije potvrđeno", _ => "Potrebna je provera servisa"
    };
}
