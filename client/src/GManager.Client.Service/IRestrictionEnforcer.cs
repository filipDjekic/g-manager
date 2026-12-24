using GManager.Client.Domain;
using System.Text.Json;

namespace GManager.Client.Service;

/// <summary>Windows restriction operations. The station serializes mutations and polls health independently.</summary>
public interface IRestrictionEnforcer : IDisposable
{
    bool EnforcementVerified { get; }
    bool CheckHealth();
    void Invalidate();
    void Apply(ClientMode mode, string[] trustedPaths, CancellationToken ct);
    void ReleaseDesktop();

    internal static IRestrictionEnforcer Create(ClientEnvironment environment, IConfiguration settings)
    {
        var basic = new BasicRestrictionEnforcer(environment, settings);
        if (environment.Development) return basic;

        var mode = settings["Restrictions:Mode"];
        var path = Path.Combine(environment.StateDirectory, "policy-journal.json");
        bool owned = false;
        bool strictJournal = false;
        if (File.Exists(path))
        {
            using var journal = JsonDocument.Parse(File.ReadAllBytes(path));
            owned = journal.RootElement.GetProperty("phase").GetString() != "Removed";
            strictJournal = journal.RootElement.TryGetProperty("restrictionMode", out var recorded) && recorded.GetString() == "StrictCsp";
        }
        if (mode == "StrictCsp") return new StrictRestrictionEnforcer(environment, basic, legacy: false);
        if (mode == null && owned && !strictJournal) return new StrictRestrictionEnforcer(environment, basic, legacy: true);
        if (mode is not (null or "Basic") || owned ||
            File.Exists(Path.Combine(environment.StateDirectory, "csp-inflight.json")) ||
            (!File.Exists(path) && File.Exists(Path.Combine(environment.StateDirectory, "csp-ownership.json"))))
            throw new InvalidOperationException("Windows policy ownership requires administrator recovery.");
        return basic;
    }
}
