namespace GManager.Client.Domain;
public enum ClientMode { Locked, Login, Active, Offline, Maintenance }
public enum GamingClientState { LOCKED_FREE, ASSIGNED, ACTIVE, LOCKING }
public sealed record SessionSnapshot(Guid StationId,Guid? SessionId,DateTimeOffset? EndsAt,DateTimeOffset ServerTime,long CommandCursor,string StationStatus);
public sealed record ClientViewState(ClientMode Mode,string Connectivity,string Heading,Guid? SessionId,string? CustomerName,DateTimeOffset? EndsAt,TimeSpan ServerOffset,bool? ServerConnected=null,string? BillingMode=null,DateTimeOffset? StartedAt=null,string? AccessEndReason=null,long? BalanceSeconds=null,DateTimeOffset? AccessUntil=null)
{
 public GamingClientState SessionState { get; init; } = GamingClientState.LOCKED_FREE;
 public static ClientViewState Locked(string connectivity="Povezivanje sa serverom")=>new(ClientMode.Locked,connectivity,"Stanica je zaključana",null,null,null,TimeSpan.Zero);
 public TimeSpan Remaining(DateTimeOffset localNow)=>EndsAt is null?TimeSpan.Zero:EndsAt.Value-(localNow+ServerOffset);
 public ClientViewState Apply(SessionSnapshot snapshot,DateTimeOffset receivedAt)=>this with{Mode=snapshot.SessionId is null?ClientMode.Locked:ClientMode.Login,Connectivity="Online",Heading=snapshot.SessionId is null?"Stanica je zaključana":"Prijavite se za nastavak",SessionId=snapshot.SessionId,CustomerName=null,EndsAt=snapshot.EndsAt,ServerOffset=snapshot.ServerTime-receivedAt};
 public ClientViewState Welcome(string name)=>this with{Mode=ClientMode.Active,SessionState=GamingClientState.ACTIVE,Heading=$"Welcome, {name}",CustomerName=name};
 public ClientViewState Disconnected()=>this with{Mode=ClientMode.Offline,Connectivity="Server nije dostupan",Heading="Veza sa serverom je prekinuta"};
}
public sealed record LocalRequest(string Type,string RequestId,string? Email=null,string? Password=null,Guid? SessionId=null,
    string? ApplicationCode=null,IReadOnlyList<ClientOrderItem>? OrderItems=null,decimal? ExpectedOrderTotal=null);
public sealed record ClientApplication(string Code,string Name,string Type);
public sealed record ClientLaunch(string ExecutablePath,string? Arguments);
public sealed record ClientOrderProduct(Guid Id,string Name,decimal Price);
public sealed record ClientOrderItem(Guid ProductId,int Quantity);
public sealed record ClientOrderReceipt(Guid Id,decimal TotalPrice);
public sealed record LocalResponse(bool Success,string? Error,ClientViewState State,IReadOnlyList<ClientApplication>? Applications=null,
    IReadOnlyList<ClientLaunch>? Launches=null,IReadOnlyList<ClientOrderProduct>? OrderProducts=null,
    ClientOrderReceipt? OrderReceipt=null,bool OrderOutcomeUnknown=false);
