using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using GManager.Client.Domain;

namespace GManager.Client.Shell;

public partial class MainWindow
{
    string? administrativeResult;
    bool administrativePanelOpen;

    [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
    static extern bool LockWorkStation();

    async void Administrative_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name } || !Enum.TryParse<AdministrativeAction>(name, out var action)
            || currentState.Mode != ClientMode.AdministrativeSession || currentState.SessionId is not Guid accessId
            || !serviceAvailable || sessionExpired || acting) return;

        string? confirmation = action switch
        {
            AdministrativeAction.DESKTOP => "Windows će zaključati ovaj ekran. Na ekranu za prijavu izaberite drugog korisnika i prijavite se namenskim Windows nalogom za održavanje. Sačuvajte rad pre isteka dozvole.",
            AdministrativeAction.MAINTENANCE_START => "Aktivirati održavanje ove stanice?",
            AdministrativeAction.MAINTENANCE_END => "Završiti održavanje i odjaviti namenski Windows nalog? Sačuvajte otvorene datoteke.",
            AdministrativeAction.RESTART => "Završiti administratorsku sesiju i ponovo pokrenuti Client?",
            AdministrativeAction.UPDATE => "Završiti administratorsku sesiju i instalirati odobreno izdanje?",
            AdministrativeAction.REPAIR => "Završiti administratorsku sesiju i pokrenuti popravku instalacije?",
            AdministrativeAction.SUPPORT_BUNDLE => "Sačuvati dijagnostički paket u zaštićenoj fascikli stanice?",
            AdministrativeAction.END or AdministrativeAction.LOCK => "Završiti pristup i zaključati stanicu? Namenski Windows nalog će biti odjavljen.",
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
                AdministrativeAction: action, Confirmed: confirmed));
            administrativeResult = response.AdministrativeResult ?? administrativeResult;
            Render(response.State);
            AdministrativeNotice.Text = response.Error ?? "";
            if (!response.Success || response.State.Mode != ClientMode.AdministrativeSession) return;
            if (action == AdministrativeAction.MINIMIZE) WindowState = WindowState.Minimized;
            if (action == AdministrativeAction.PANEL) { administrativePanelOpen = true; RenderAdministration(); }
            if (action == AdministrativeAction.DESKTOP && !LockWorkStation())
                AdministrativeNotice.Text = "Windows nije potvrdio prelaz. Koristite Ctrl+Alt+Del i Promeni korisnika ili završite održavanje.";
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
