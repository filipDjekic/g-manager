using System.IO;
using System.Diagnostics;
using System.IO.Pipes;
using System.Text.Json;
using System.Text;
using System.Security.Principal;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using GManager.Client.Domain;

namespace GManager.Client.Shell;

public partial class MainWindow : Window
{
    readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(1) };
    readonly Stopwatch countdownClock = new();
    readonly SemaphoreSlim requestGate = new(1);
    Guid? sessionId;
    DateTimeOffset? trackedEnd;
    TimeSpan countdownBaseline;
    IReadOnlyList<ClientApplication> apps = [];
    bool refreshing, acting, sessionExpired;
    long actionVersion;
    readonly bool development = Environment.GetCommandLineArgs().Contains("--development", StringComparer.OrdinalIgnoreCase);
    bool maintenance;
    ClientViewState currentState = ClientViewState.Locked();
    ClientMode? displayedMode;
    Guid? displayedSessionId;
    bool serviceAvailable, serviceUnavailable, loggingIn, syncingPassword;
    long lastPipeFailure;
    int reconnectDelaySeconds;
    readonly StationShortcutHook shortcuts = new();
    bool shortcutsAuthorized;

    public MainWindow()
    {
        InitializeComponent();
        using var installed = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\GManagerClient");
        if (development && installed is not null) throw new InvalidOperationException("Development Shell nije dozvoljen na produkcionoj stanici.");
        if (development) { WindowStyle = WindowStyle.SingleBorderWindow; WindowState = WindowState.Normal; ResizeMode = ResizeMode.CanResize; Topmost = false; Width = 900; Height = 780; Title = "G-Manager · Development"; }
        Closing += (_, e) => { if (!development && !maintenance) e.Cancel = true; };
        StateChanged += (_, _) =>
        {
            if (!development && !maintenance && WindowState == WindowState.Minimized &&
                (currentState.Mode != ClientMode.AdministrativeSession || sessionExpired || !serviceAvailable))
                WindowState = WindowState.Maximized;
        };
        ClientVersion.Text = (development ? "DEVELOPMENT (simulirano) ? v" : "v") + (typeof(MainWindow).Assembly.GetName().Version?.ToString(3) ?? "1.0.0");
        Deactivated += (_, _) => MaskPassword();
        Dashboard.LaunchRequested += Dashboard_LaunchRequested;
        Dashboard.LogoutRequested += Dashboard_LogoutRequested;
        Dashboard.OrderRequestAsync = SendOrder;
        RenderView();
        timer.Tick += async (_, _) => { UpdateSessionClock(); if (shortcuts.Status == "InstallFailed") RenderView(); await RefreshStatus(); };
        timer.Start();
        Loaded += async (_, _) => await RefreshStatus();
        Closed += (_, _) => { timer.Stop(); shortcuts.Dispose(); Dashboard.EndSession(); ClearCredentials(); };
    }

    async Task<LocalResponse> Send(LocalRequest request)
    {
        await requestGate.WaitAsync();
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(request switch
            {
                { Type: "administrative-operation", AdministrativeAction: AdministrativeAction.DESKTOP } => 35,
                { Type: "order-products" or "order" or "order-history" or "administrative-login" or "administrative-operation" } => 12,
                _ => 5
            }));
            using var identity = development ? WindowsIdentity.GetCurrent() : null;
            string name = development ? "GManager.Client.Dev." + identity!.User!.Value : "GManager.Client";
            await using var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous, TokenImpersonationLevel.Identification);
            await pipe.ConnectAsync(2000, timeout.Token);
            if (!development) VerifyService(pipe);
            using var writer = new StreamWriter(pipe, new UTF8Encoding(false), 4096, true) { AutoFlush = true };
            using var reader = new StreamReader(pipe, new UTF8Encoding(false), false, 4096, true);
            await writer.WriteLineAsync(JsonSerializer.Serialize(request).AsMemory(), timeout.Token);
            string line = await reader.ReadLineAsync(timeout.Token) ?? throw new EndOfStreamException("Empty service response");
            return JsonSerializer.Deserialize<LocalResponse>(line)
                ?? throw new InvalidDataException("Empty service response");
        }
        finally { requestGate.Release(); }
    }

    async Task<LocalResponse> SendOrder(LocalRequest request)
    {
        if (acting || !serviceAvailable || sessionExpired || currentState.Mode != ClientMode.Active || request.SessionId != sessionId)
            return new(false, "Naručivanje trenutno nije dostupno.", currentState, OrderOutcomeUnknown: request.Type == "order");
        if (request.Type == "order-history")
        {
            try { return await Send(request); }
            catch { ServiceUnavailable(); throw; }
        }
        acting = true;
        actionVersion++;
        UpdateControls();
        try
        {
            var response = await Send(request);
            Render(response.State);
            return response;
        }
        catch
        {
            ServiceUnavailable();
            throw;
        }
        finally
        {
            acting = false;
            UpdateControls();
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint processId);
    [DllImport("kernel32.dll", SetLastError = true)] static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int processId);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder path, ref uint size);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenSCManager(string? machine, string? database, uint access);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenService(IntPtr manager, string name, uint access);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool QueryServiceStatusEx(IntPtr service, int level, out ServiceStatus status, int size, out int needed);
    [DllImport("advapi32.dll")] static extern bool CloseServiceHandle(IntPtr handle);
    [StructLayout(LayoutKind.Sequential)] struct ServiceStatus { public uint ServiceType, State, Controls, Win32Exit, ServiceExit, CheckPoint, WaitHint, ProcessId, Flags; }
	[DllImport("advapi32.dll", EntryPoint = "QueryServiceConfigW",
    SetLastError = true)]
	[return: MarshalAs(UnmanagedType.Bool)]
	static extern bool QueryServiceConfig(
		IntPtr service,
		IntPtr config,
		uint bufferSize,
		out uint bytesNeeded);

	[StructLayout(LayoutKind.Sequential)]
	struct ServiceConfig
	{
		public uint ServiceType;
		public uint StartType;
		public uint ErrorControl;
		public IntPtr BinaryPathName;
		public IntPtr LoadOrderGroup;
		public uint TagId;
		public IntPtr Dependencies;
		public IntPtr ServiceStartName;
		public IntPtr DisplayName;
	}
static void VerifyService(NamedPipeClientStream pipe)
{
    if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out uint pid)
        || pid == 0)
    {
        throw new UnauthorizedAccessException(
            "Service peer unavailable");
    }

    const uint SC_MANAGER_CONNECT = 0x0001;
    const uint SERVICE_QUERY_CONFIG = 0x0001;
    const uint SERVICE_QUERY_STATUS = 0x0004;
    const uint SERVICE_RUNNING = 0x0004;
    const uint SERVICE_WIN32_OWN_PROCESS = 0x0010;

    var manager = OpenSCManager(null, null, SC_MANAGER_CONNECT);

    if (manager == IntPtr.Zero)
        throw new UnauthorizedAccessException(
            "Service manager unavailable");

    try
    {
        var service = OpenService(
            manager,
            "GManagerClient",
            SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS);

        if (service == IntPtr.Zero)
            throw new UnauthorizedAccessException(
                "Installed Service unavailable");

        try
        {
            // 1. Confirm the pipe belongs to the running service.
            if (!QueryServiceStatusEx(
                    service,
                    0,
                    out var status,
                    Marshal.SizeOf<ServiceStatus>(),
                    out _)
                || status.State != SERVICE_RUNNING
                || status.ProcessId != pid)
            {
                throw new UnauthorizedAccessException(
                    "Untrusted pipe server");
            }

            // 2. Read the registered service configuration.
            QueryServiceConfig(
                service,
                IntPtr.Zero,
                0,
                out uint needed);

            int error = Marshal.GetLastWin32Error();

            if (error != 122
                || needed < Marshal.SizeOf<ServiceConfig>()
                || needed > 65536)
            {
                throw new UnauthorizedAccessException(
                    $"Service configuration unavailable. Win32: {error}");
            }

            IntPtr buffer = Marshal.AllocHGlobal((int)needed);

            try
            {
                if (!QueryServiceConfig(
                        service,
                        buffer,
                        needed,
                        out _))
                {
                    throw new UnauthorizedAccessException(
                        $"Cannot read Service configuration. Win32: {Marshal.GetLastWin32Error()}");
                }

                var config =
                    Marshal.PtrToStructure<ServiceConfig>(buffer);

                if (config.ServiceType != SERVICE_WIN32_OWN_PROCESS)
                {
                    throw new UnauthorizedAccessException(
                        "Unexpected Service type");
                }

                string? actual =
                    Marshal.PtrToStringUni(config.BinaryPathName);

                string expected = "\"" + Path.Combine(
                    Environment.GetFolderPath(
                        Environment.SpecialFolder.ProgramFiles),
                    "GManager Client",
                    "service",
                    "GManager.Client.Service.exe") + "\"";

                if (!string.Equals(
                        actual,
                        expected,
                        StringComparison.OrdinalIgnoreCase))
                {
                    throw new UnauthorizedAccessException(
                        "Untrusted Service configuration");
                }
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            CloseServiceHandle(service);
        }
    }
    finally
    {
        CloseServiceHandle(manager);
    }
}

    async Task RefreshStatus()
    {
        if (refreshing || acting || reconnectDelaySeconds>0 &&
            Stopwatch.GetElapsedTime(lastPipeFailure)<TimeSpan.FromSeconds(reconnectDelaySeconds)) return;
        refreshing = true;
        long version = actionVersion;
        try
        {
            var desktop = currentState.Administrative?.DesktopActive == true ? ExplorerDesktop() : default;
            var response = await Send(new("status", Guid.NewGuid().ToString("N"), StationShell: App.StationShell,
                HookStatus: shortcuts.Status, HookCallbackAgeSeconds: shortcuts.CallbackAgeSeconds, CustomShellEntry: App.CustomEntry, DesktopPid: desktop.Pid, DesktopCreated: desktop.Created));
            if (!acting && version == actionVersion)
            {
                apps = response.Applications ?? [];
                if (response.State.Mode == ClientMode.AdministrativeSession) administrativeResult = response.AdministrativeResult;
                shortcutsAuthorized = response.StationShortcutsEnabled;
                Render(response.State);
                UpdateShortcuts();
                if(development && response.Error is not null) Error.Text="Development: "+response.Error;
            }
        }
		catch (Exception ex)
		{
			if (!acting && version == actionVersion)
			{
				try
				{
					string directory = Path.Combine(
						Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
						"GManager", "Diagnostics");

					Directory.CreateDirectory(directory);

					File.AppendAllText(
						Path.Combine(directory, "shell-ipc.log"),
						$"{DateTimeOffset.UtcNow:O} | {ex.GetType().FullName} | {ex.Message}{Environment.NewLine}");
				}
				catch
				{
					// Dijagnostika ne sme prekinuti Shell.
				}

				ServiceUnavailable();
			}
		}
        finally { refreshing = false; }
    }

    async Task Act(LocalRequest request)
    {
        if (acting) return;
        acting = true;
        actionVersion++;
        loggingIn = request.Type is "login" or "administrative-login";
        MaskPassword();
        UpdateControls();
        Error.Text = "";
        bool serviceResponded = false;
        try
        {
            var response = await Send(request);
            serviceResponded = true;
            if (request.Type == "login" && response.Success && response.State.Mode == ClientMode.Active && request.Email is not null)
                Dashboard.PrepareAccount(request.Email);
            apps = response.Applications ?? apps;
            Render(response.State);
            Error.Text = response.Error ?? "";
            if (!response.Success && response.Error is not null) Dashboard.Notify(response.Error, true);
            if (response.Success && response.Launches is not null)
                foreach (var launch in response.Launches)
                {
                    using var process = Process.Start(new ProcessStartInfo(launch.ExecutablePath, launch.Arguments ?? "")
                    {
                        UseShellExecute = false,
                        WorkingDirectory = Path.GetDirectoryName(launch.ExecutablePath)!,
                    });
                }
        }
        catch
        {
            if (!serviceResponded) ServiceUnavailable();
            Error.Text = serviceResponded
                ? "Aplikaciju nije moguće pokrenuti. Za pomoć se obratite osoblju."
                : "Akcija nije potvrđena. Proverite vezu sa G-Manager servisom ili pozovite osoblje.";
            Dashboard.Notify(Error.Text, true);
        }
        finally
        {
            acting = false;
            loggingIn = false;
            MaskPassword();
            Password.Clear();
            UpdateControls();
        }
    }

    async void Login_Click(object sender, RoutedEventArgs e)
    {
        if (!Login.IsEnabled || !serviceAvailable) return;
        if (currentState.Mode == ClientMode.AdministrativeLogin)
            await Act(new("administrative-login", Guid.NewGuid().ToString("N"), Email.Text.Trim(), Password.Password, currentState.SessionId));
        else if (currentState.Mode == ClientMode.Login)
            await Act(new("login", Guid.NewGuid().ToString("N"), Email.Text.Trim(), Password.Password));
    }

    async void Dashboard_LogoutRequested()
    {
        if (sessionId is null || acting || !serviceAvailable || sessionExpired || currentState.Mode != ClientMode.Active) return;
        await Act(new("logout", Guid.NewGuid().ToString("N"), SessionId: sessionId));
    }

    async void Dashboard_LaunchRequested(string code)
    {
        if (acting || !serviceAvailable || sessionExpired || sessionId is null || currentState.Mode != ClientMode.Active || !apps.Any(x => x.Code == code)) return;
        await Act(new("launch", Guid.NewGuid().ToString("N"), ApplicationCode: code));
    }

    TimeSpan SafeRemaining(ClientViewState value)
    {
        var computed = value.Remaining(DateTimeOffset.UtcNow);
        if (value.EndsAt != trackedEnd) { trackedEnd = value.EndsAt; countdownBaseline = computed; countdownClock.Restart(); }
        var monotonic = countdownBaseline - countdownClock.Elapsed;
        if (computed < monotonic) { countdownBaseline = computed; countdownClock.Restart(); return computed; }
        return monotonic;
    }

    void Render(ClientViewState value)
    {
        bool changed = currentState != value || !serviceAvailable;
        bool endedAdministration = currentState.Mode == ClientMode.AdministrativeSession && value.Mode != ClientMode.AdministrativeSession;
        currentState = value;
        if (endedAdministration && !development) WindowState = WindowState.Maximized;
        serviceAvailable = true;
        serviceUnavailable = false;
        reconnectDelaySeconds=0;
        maintenance = value.Mode == ClientMode.Maintenance;
        if (!development) { if (maintenance) Hide(); else if (!IsVisible) Show(); }
        sessionId = value.SessionId;
        Dashboard.NotifyMode(value.Mode);
        if (value.Mode == ClientMode.Active)
        {
            var remaining = SafeRemaining(value);
            if (value.EndsAt is null || remaining > TimeSpan.Zero)
                Dashboard.UpdateSession(value, apps, remaining, serviceAvailable, acting);
        }
        else if (value.Mode == ClientMode.Offline) Dashboard.UpdateConnection(value, true);
        else if (value.Mode != ClientMode.Offline && Dashboard.HasSession) Dashboard.EndSession();
        UpdateSessionClock();
        if (changed) RenderView();
        RenderAdministration();
    }

    void UpdateSessionClock()
    {
        Dashboard.UpdateLocalClock(DateTimeOffset.Now);
        var remaining = SafeRemaining(currentState);
        bool admin = currentState.Mode is ClientMode.AdministrativeLogin or ClientMode.AdministrativeSession;
        bool expired = (currentState.Mode == ClientMode.Active || admin) && currentState.EndsAt is not null && remaining <= TimeSpan.Zero;
        if (admin && currentState.Administrative?.LeaseDeadline is DateTimeOffset deadline)
            expired |= DateTimeOffset.UtcNow + currentState.ServerOffset >= deadline;
        if (currentState.Mode == ClientMode.AdministrativeSession)
        {
            AdministrativeCountdown.Text = $"Preostalo vreme  ·  {TimeSpan.FromSeconds(Math.Max(0, Math.Ceiling(remaining.TotalSeconds))):hh\\:mm\\:ss}";
            if (expired && !development) WindowState = WindowState.Maximized;
        }
        if (expired && Dashboard.HasSession) Dashboard.EndSession();
        if (currentState.Mode == ClientMode.Active) Dashboard.UpdateCountdown(remaining, currentState.EndsAt is not null);
        if (expired == sessionExpired) return;
        sessionExpired = expired;
        RenderView();
    }

    private void UpdateShortcuts() => shortcuts.SetEnabled(App.StationShell && shortcutsAuthorized &&
        (serviceUnavailable || sessionExpired || currentState.Mode is ClientMode.Locked or ClientMode.Login or ClientMode.AdministrativeLogin));

    void ServiceUnavailable()
    {
        serviceAvailable = false;
        serviceUnavailable = true;
        lastPipeFailure=Stopwatch.GetTimestamp();
        reconnectDelaySeconds=Math.Min(5,Math.Max(1,reconnectDelaySeconds*2));
        if (!development)
        {
            maintenance = false;
            if (!IsVisible) Show();
            WindowState = WindowState.Maximized;
        }
        Dashboard.UpdateConnection(currentState, false);
        Dashboard.CloseLogout();
        RenderView();
    }

    void RenderView()
    {
        var mode = serviceUnavailable ? (development ? ClientMode.Offline : ClientMode.Locked) : sessionExpired || currentState.Mode == ClientMode.Active && sessionId is null
            ? ClientMode.Locked : currentState.Mode;
        UpdateShortcuts();
        if (displayedMode != mode || displayedSessionId != currentState.SessionId)
        {
            ClearCredentials();
            Error.Text = "";
            PanelScroll.ScrollToTop();
            if (mode != ClientMode.AdministrativeSession)
            {
                administrativeResult = null;
                administrativePanelOpen = false;
                AdministrativeResult.Clear();
                AdministrativeNotice.Text = "";
            }
            displayedMode = mode;
            displayedSessionId = currentState.SessionId;
        }

        bool login = mode is ClientMode.Login or ClientMode.AdministrativeLogin;
        bool admin = mode == ClientMode.AdministrativeSession;
        AdministrativeDashboard.Visibility = admin ? Visibility.Visible : Visibility.Collapsed;
        bool active = mode == ClientMode.Active;
        Dashboard.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
        if (!active) Dashboard.CloseLogout();
        LayoutRoot.Visibility = active || admin ? Visibility.Collapsed : Visibility.Visible;
        LoginForm.Visibility = login ? Visibility.Visible : Visibility.Collapsed;
        StationNotice.Visibility = login || active ? Visibility.Collapsed : Visibility.Visible;
        HelpText.Visibility = active ? Visibility.Collapsed : Visibility.Visible;

        // A successful local pipe request alone does not establish backend connectivity.
        bool online = serviceAvailable && mode != ClientMode.Offline && currentState.ServerConnected == true;
        bool disconnected = mode == ClientMode.Offline || currentState.ServerConnected == false;
        ConnectionDot.Fill = (Brush)FindResource(disconnected ? "Danger" : online ? "Connected" : "Primary");
        Connectivity.Text = serviceUnavailable
            ? "Lokalni servis nije dostupan. Ponovno povezivanje je u toku…"
            : disconnected ? "Server nije dostupan"
            : currentState.ServerConnected is null && currentState.Connectivity.Equals("Online", StringComparison.OrdinalIgnoreCase)
                ? "Servis je dostupan. Provera veze sa serverom…"
            : online ? "Server je povezan" : currentState.Connectivity;
        Connectivity.Foreground = (Brush)FindResource(disconnected ? "Danger" : "MutedText");

        Heading.Text = mode switch
        {
            ClientMode.Login => "Prijavi se",
            ClientMode.AdministrativeLogin => "Administratorski pristup",
            ClientMode.Active => string.IsNullOrWhiteSpace(currentState.CustomerName) ? "Tvoja sesija" : $"Zdravo, {currentState.CustomerName}",
            ClientMode.Offline => "Veza je prekinuta",
            ClientMode.Maintenance => "Održavanje stanice",
            ClientMode.Locked when currentState.SessionState == GamingClientState.LOCKING => "Čeka se zaključavanje stanice",
            _ => sessionExpired ? "Sesija je istekla" : "Stanica je zaključana"
        };
        PanelEyebrow.Text = mode switch
        {
            ClientMode.Active => "AKTIVNA SESIJA",
            ClientMode.Locked => "ČEKA AKTIVACIJU",
            ClientMode.Offline => "PROVERA KONEKCIJE",
            ClientMode.Maintenance => "G-MANAGER PODRŠKA",
            _ => "PRIJAVA NA STANICU"
        };
        Subtitle.Text = mode switch
        {
            ClientMode.Login => "Računar je dodeljen. Odbrojavanje počinje tek nakon uspešne prijave.",
            ClientMode.AdministrativeLogin => $"Pristup je odobren za stanicu {currentState.Administrative?.StationName}. Prijavite se dodeljenim G-Manager nalogom.",
            ClientMode.Active => "Uživaj u svom gaming prostoru.",
            ClientMode.Offline => "Sačekaj da se veza ponovo uspostavi.",
            ClientMode.Maintenance => "Stanica je privremeno van upotrebe.",
            ClientMode.Locked when currentState.SessionState == GamingClientState.LOCKING => "Windows servis proverava odjavu namenskog naloga.",
            _ => "Za početak zatraži dodelu računara od osoblja."
        };
        StateIcon.Data = (Geometry)FindResource(mode switch
        {
            ClientMode.Offline => "OfflineGeometry",
            ClientMode.Maintenance => "MaintenanceGeometry",
            _ => "LockGeometry"
        });
        StateIcon.Stroke = (Brush)FindResource(mode == ClientMode.Offline ? "Danger" : "Primary");
        StateTitle.Text = mode switch
        {
            ClientMode.Offline => "Povezivanje je u toku…",
            ClientMode.Maintenance => "Pripremamo stanicu za igru.",
            _ => sessionExpired ? "Vreme je isteklo." : "Obrati se osoblju za početak."
        };
        StateDescription.Text = mode switch
        {
            ClientMode.Offline => "Pristup stanici trenutno nije dostupan. Ako se veza uskoro ne vrati, obrati se osoblju.",
            ClientMode.Maintenance => "Osoblje obavlja održavanje računara. Pristup će biti dostupan po završetku održavanja.",
            _ => sessionExpired ? "Za novu gaming sesiju obrati se osoblju. Stanicom i aplikacijama i dalje upravlja Client Service."
                : "Za aktivaciju ove stanice obrati se osoblju. Ekran za prijavu pojaviće se kada sesija bude spremna."
        };
        UpdateControls();
    }

    void UpdateControls()
    {
        bool available = serviceAvailable && !acting && !sessionExpired;
		bool login = available &&
			(
				(currentState.Mode == ClientMode.Login &&
				 currentState.SessionId is not null)
				||
				(currentState.Mode == ClientMode.AdministrativeLogin &&
				 currentState.Administrative is not null)
			);
        UpdateAdministrativeControls(available);
        Email.IsEnabled = Password.IsEnabled = RevealedPassword.IsEnabled = RevealPassword.IsEnabled = Login.IsEnabled = login;
        Dashboard.SetBusy(acting, serviceAvailable && !sessionExpired && sessionId is not null && currentState.Mode == ClientMode.Active);
        LoginLabel.Text = loggingIn ? "PRIJAVA U TOKU…" : "PRIJAVI SE";
        LoginArrow.Visibility = loggingIn ? Visibility.Collapsed : Visibility.Visible;
    }

    void Password_Changed(object sender, RoutedEventArgs e)
    {
        using var secret = Password.SecurePassword;
        Password.Tag = secret.Length == 0 ? "Empty" : "Filled";
        if (syncingPassword || RevealPassword.IsChecked != true) return;
        syncingPassword = true;
        try { RevealedPassword.Text = Password.Password; }
        finally { syncingPassword = false; }
    }

    void RevealedPassword_Changed(object sender, TextChangedEventArgs e)
    {
        if (syncingPassword || RevealPassword.IsChecked != true) return;
        syncingPassword = true;
        try { Password.Password = RevealedPassword.Text; }
        finally { syncingPassword = false; }
    }

    void RevealPassword_Click(object sender, RoutedEventArgs e)
    {
        if (RevealPassword.IsChecked == true)
        {
            RevealedPassword.Text = Password.Password;
            RevealedPassword.Visibility = Visibility.Visible;
            Password.Visibility = Visibility.Collapsed;
            RevealPassword.ToolTip = "Sakrij lozinku";
            System.Windows.Automation.AutomationProperties.SetName(RevealPassword, "Sakrij lozinku");
            RevealedPassword.Focus();
            RevealedPassword.CaretIndex = RevealedPassword.Text.Length;
        }
        else
        {
            MaskPassword();
            Password.Focus();
        }
    }

    void MaskPassword()
    {
        syncingPassword = true;
        try
        {
            RevealPassword.IsChecked = false;
            RevealedPassword.Clear();
            RevealedPassword.Visibility = Visibility.Collapsed;
            Password.Visibility = Visibility.Visible;
            RevealPassword.ToolTip = "Prikaži lozinku";
            System.Windows.Automation.AutomationProperties.SetName(RevealPassword, "Prikaži lozinku");
        }
        finally { syncingPassword = false; }
    }

    void ClearCredentials()
    {
        MaskPassword();
        Password.Clear();
        Email.Clear();
    }

    void LayoutRoot_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (SessionCard is null) return;
        double width = LayoutRoot.ActualWidth, height = LayoutRoot.ActualHeight;
        bool compact = width < 1500 || height < 850;
        bool narrow = width < 1100;
        BrandColumn.Width = narrow ? new GridLength(0) : new GridLength(3, GridUnitType.Star);
        Branding.Visibility = narrow ? Visibility.Collapsed : Visibility.Visible;
        PanelColumn.Width = new GridLength(narrow ? 1 : 2, GridUnitType.Star);
        BrandContent.Margin = compact ? new Thickness(40, 34, 24, 30) : new Thickness(72, 60, 48, 46);
        PanelHost.Margin = compact ? new Thickness(16, 24, 32, 24) : new Thickness(28, 42, 64, 42);
        SessionCard.Padding = new Thickness(compact ? 28 : 40);
        Slogan.FontSize = compact ? 48 : width >= 2300 ? 84 : 72;
        Tagline.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        Slogan.LineHeight = Slogan.FontSize * 1.09;
        Tagline.FontSize = compact ? 16 : 19;
        Heading.FontSize = compact ? 32 : 38;
        Heading.LineHeight = compact ? 38 : 44;
        FormDivider.Margin = new Thickness(0, compact ? 22 : 28, 0, compact ? 22 : 28);
        // Constrain the card, so long names, errors and application lists scroll at high DPI.
        PanelHost.MaxHeight = Math.Max(120, height - PanelHost.Margin.Top - PanelHost.Margin.Bottom);
    }
}
