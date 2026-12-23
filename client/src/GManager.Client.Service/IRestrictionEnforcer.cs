using GManager.Client.Domain;

namespace GManager.Client.Service;

/// <summary>Windows restriction operations. The station serializes mutations and polls health independently.</summary>
public interface IRestrictionEnforcer
{
    bool EnforcementVerified { get; }
    bool CheckHealth();
    void Invalidate();
    void Apply(ClientMode mode, string[] trustedPaths, CancellationToken ct);
    void ReleaseDesktop();

    internal static IRestrictionEnforcer Create(ClientEnvironment environment, IConfiguration settings) =>
        new BasicRestrictionEnforcer(environment, settings);
}
