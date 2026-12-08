using System.Security.Cryptography;
using System.Text.Json;
using GManager.Client.Protocol;
using GManager.Client.Service;
using Microsoft.Extensions.Configuration;
using NSec.Cryptography;
using Xunit;

namespace GManager.Client.Tests;

public class AdministrativeLeaseTests
{
    [Fact]
    public void SignedAccessIsBoundToStationAndDoesNotActivateGamingOrGrantOfflineGrace()
    {
        var now = DateTimeOffset.UtcNow;
        var station = Guid.NewGuid();
        var access = new AdministrativeLease(Guid.NewGuid(), "ACTIVE", "Ana", "PC 1", "Održavanje",
            now.AddMinutes(5), now, Guid.NewGuid(), Guid.NewGuid(), true, null, "4.0.0");
        var lease = new SessionLease(Guid.NewGuid(), station, null, null, null, 1, now,
            now.AddSeconds(20), now.AddSeconds(20), 2, "LOCK", AdministrativeAccess: access);
        var algorithm = SignatureAlgorithm.Ed25519;
        using var key = Key.Create(algorithm);
        var verifier = new SessionLeaseVerifier(new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["Policy:SigningKeyId"] = "admin-test",
            ["Policy:SigningPublicKey"] = Convert.ToBase64String(key.PublicKey.Export(KeyBlobFormat.PkixPublicKey))
        }).Build());

        SignedSessionLease Sign(SessionLease value)
        {
            var bytes = JsonSerializer.SerializeToUtf8Bytes(value, new JsonSerializerOptions(JsonSerializerDefaults.Web));
            return new(Url(bytes), "Ed25519", "admin-test", Url(algorithm.Sign(key, bytes)));
        }

        var signed = Sign(lease);
        Assert.Equal(access, verifier.Verify(signed, station).AdministrativeAccess);
        Assert.True(LeaseDeadlinePolicy.MustLock(lease, now));
        Assert.Throws<CryptographicException>(() => verifier.Verify(signed, Guid.NewGuid()));
        Assert.Throws<CryptographicException>(() => verifier.Verify(Sign(lease with { GraceEndsAt = now.AddSeconds(21) }), station));
        Assert.Throws<CryptographicException>(() => verifier.Verify(Sign(lease with { SessionId = Guid.NewGuid() }), station));
        Assert.Throws<CryptographicException>(() => verifier.Verify(Sign(lease with { AdministrativeAccess = access with { RuntimeId = Guid.Empty } }), station));
        Assert.Throws<CryptographicException>(() => verifier.Verify(signed with { Payload = Sign(lease with { AdministrativeAccess = access with { StationName = "Druga stanica" } }).Payload }, station));
    }

    [Fact]
    public void AdministrativeLockCommandUsesTheExistingStationSequenceAndScope()
    {
        var station = Guid.NewGuid();
        var access = Guid.NewGuid();
        var command = new MachineCommand(6, "ADMIN_ACCESS_LOCK", 1,
            JsonSerializer.Serialize(new { stationId = station, sessionId = access }), DateTimeOffset.UtcNow);
        Assert.Equal(access, MachineCommandValidation.Validate(command, station));
        Assert.Equal(SequenceDecision.Gap, CommandSequenceReducer.Decide(4, command.Sequence));
        Assert.Throws<CryptographicException>(() => MachineCommandValidation.Validate(command, Guid.NewGuid()));
    }

    static string Url(byte[] value) => Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_');
}
