using System.Text.Json.Serialization;

namespace GManager.Client.Domain;
public enum ClientMode { Locked, Login, Active, Offline, Maintenance, AdministrativeLogin, AdministrativeSession }
public enum GamingClientState { LOCKED_FREE, ASSIGNED, ACTIVE, LOCKING }
public sealed record SessionSnapshot(Guid StationId,Guid? SessionId,DateTimeOffset? EndsAt,DateTimeOffset ServerTime,long CommandCursor,string StationStatus);
public sealed record ClientViewState(ClientMode Mode,string Connectivity,string Heading,Guid? SessionId,string? CustomerName,DateTimeOffset? EndsAt,TimeSpan ServerOffset,bool? ServerConnected=null,string? BillingMode=null,DateTimeOffset? StartedAt=null,string? AccessEndReason=null,long? BalanceSeconds=null,DateTimeOffset? AccessUntil=null)
{
 public AdministrativeView? Administrative { get; init; }
 public GamingClientState SessionState { get; init; } = GamingClientState.LOCKED_FREE;
 public static ClientViewState Locked(string connectivity="Povezivanje sa serverom")=>new(ClientMode.Locked,connectivity,"Stanica je zaključana",null,null,null,TimeSpan.Zero);
 public TimeSpan Remaining(DateTimeOffset localNow)=>EndsAt is null?TimeSpan.Zero:EndsAt.Value-(localNow+ServerOffset);
 public ClientViewState Apply(SessionSnapshot snapshot,DateTimeOffset receivedAt)=>this with{Mode=snapshot.SessionId is null?ClientMode.Locked:ClientMode.Login,Connectivity="Online",Heading=snapshot.SessionId is null?"Stanica je zaključana":"Prijavite se za nastavak",SessionId=snapshot.SessionId,CustomerName=null,EndsAt=snapshot.EndsAt,ServerOffset=snapshot.ServerTime-receivedAt};
 public ClientViewState Welcome(string name)=>this with{Mode=ClientMode.Active,SessionState=GamingClientState.ACTIVE,Heading=$"Welcome, {name}",CustomerName=name};
 public ClientViewState Disconnected()=>this with{Mode=ClientMode.Offline,Connectivity="Server nije dostupan",Heading="Veza sa serverom je prekinuta"};
}
public sealed record LocalRequest(string Type,string RequestId,string? Email=null,string? Password=null,Guid? SessionId=null,
    string? ApplicationCode=null,IReadOnlyList<ClientOrderItem>? OrderItems=null,decimal? ExpectedOrderTotal=null,
    ClientOrderHistoryQuery? OrderHistoryQuery=null, AdministrativeAction? AdministrativeAction=null, bool Confirmed=false,
    bool StationShell=false, string? HookStatus=null, long? HookCallbackAgeSeconds=null, bool CustomShellEntry=false,
    int DesktopPid=0, long DesktopCreated=0, bool SupportsDesktopConfirmation=false);
public enum AdministrativeAction { MINIMIZE, DESKTOP, PANEL, MAINTENANCE_START, MAINTENANCE_END, RESTART, UPDATE, DIAGNOSTICS, SUPPORT_BUNDLE, REPAIR, END, LOCK, DESKTOP_LOGOFF }
public sealed record AdministrativeView(string StationName, string? Name, string? Reason, DateTimeOffset? LeaseDeadline,
    bool SystemOperations, bool DesktopAvailable, bool MaintenanceActive, bool ProtectionVerified,
    string InstalledVersion, string? AvailableVersion, string? UpdateStatus, bool IdentityReady, string? Warning, bool DesktopActive=false);
public sealed record ClientApplication(string Code,string Name,string Type);
public sealed record ClientLaunch(string ExecutablePath,string? Arguments);
public sealed record ClientOrderProduct(Guid Id,string Name,decimal Price,string? ImageUrl=null);
public sealed record ClientOrderItem(Guid ProductId,int Quantity);
public sealed record ClientOrderReceipt(Guid Id,decimal TotalPrice);
[JsonConverter(typeof(JsonStringEnumConverter<ClientOrderStatus>))]
public enum ClientOrderStatus { CREATED, IN_PROGRESS, READY, COMPLETED, CANCELLED }
public sealed record ClientOrderHistoryQuery(int Page, int Size, IReadOnlyList<ClientOrderStatus> Statuses);
public sealed record ClientOrderHistoryItem(Guid ProductId, string? ProductName, int Quantity, decimal UnitPrice, decimal LineTotal);
public sealed record ClientOrderHistoryEntry(Guid Id, ClientOrderStatus Status, DateTimeOffset CreatedAt,
    decimal TotalPrice, IReadOnlyList<ClientOrderHistoryItem> Items);
public sealed record ClientOrderHistoryPage(IReadOnlyList<ClientOrderHistoryEntry> Content, int Page, int TotalPages);
public sealed record LocalResponse(bool Success,string? Error,ClientViewState State,IReadOnlyList<ClientApplication>? Applications=null,
    IReadOnlyList<ClientLaunch>? Launches=null,IReadOnlyList<ClientOrderProduct>? OrderProducts=null,
    ClientOrderReceipt? OrderReceipt=null,bool OrderOutcomeUnknown=false,ClientOrderHistoryPage? OrderHistory=null, string? AdministrativeResult=null,
    bool StationShortcutsEnabled=false, Guid? DesktopTicket=null, DateTimeOffset? DesktopLaunchDeadline=null);
