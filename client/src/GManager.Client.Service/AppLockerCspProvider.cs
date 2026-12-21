using System.Management;
using System.Net;
using System.Security.Principal;
using System.Text.Json;
using System.Xml;
using System.Xml.Linq;

namespace GManager.Client.Service;

// The caller holds the station policy mutex throughout generation, verification and recovery.
internal interface ICspCollectionStore
{
    XElement? Read(Guid group, string type);
    void Replace(Guid group, string type, XElement? previous, XElement? next);
    bool TryRemoveIncompleteCreate(Guid group, string type, XElement pending) => false;
}

internal sealed class AppLockerCspProvider : ICspCollectionStore
{
    internal static readonly Dictionary<string, (string ClassName, string Instance)> Collections = new()
    {
        ["Dll"] = ("MDM_AppLocker_DLL03", "DLL"),
        ["Script"] = ("MDM_AppLocker_Script03", "Script"),
        ["Msi"] = ("MDM_AppLocker_MSI03", "MSI"),
        ["Appx"] = ("MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03", "StoreApps"),
        ["Exe"] = ("MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03", "EXE")
    };
    readonly ManagementScope scope = new(@"\\.\root\cimv2\mdm\dmmap");
    static string Parent(Guid group) => $"./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-{group:D}";

    ManagementObject? Find(Guid group, string type)
    {
        var (name, instance) = Collections[type];
        using var search = new ManagementObjectSearcher(scope, new ObjectQuery(
            $"SELECT * FROM {name} WHERE ParentID='{Parent(group)}' AND InstanceID='{instance}'"));
        using var rows = search.Get();
        return rows.Cast<ManagementObject>().SingleOrDefault(row =>
            string.Equals((string?)row["ParentID"], Parent(group), StringComparison.OrdinalIgnoreCase) &&
            string.Equals((string?)row["InstanceID"], instance, StringComparison.OrdinalIgnoreCase));
    }

    static XElement? Decode(ManagementObject? item)
    {
        if (item == null) return null;
        var value = (string?)item["Policy"] ?? throw new XmlException("CSP instanca nema XML pravila.");
        return DecodePolicy(value);
    }

    internal static XElement DecodePolicy(string value) =>
        XElement.Parse(value.TrimStart().StartsWith('<') ? value : WebUtility.HtmlDecode(value));

    internal static string EncodePolicy(XElement collection) =>
        System.Security.SecurityElement.Escape(collection.ToString(SaveOptions.DisableFormatting))!;

    internal static bool Equivalent(XElement? left, XElement? right)
    {
        if (XNode.DeepEquals(left, right)) return true;
        if (left == null || right == null) return false;
        return XNode.DeepEquals(Normalize(left), Normalize(right));
    }

    static XElement Normalize(XElement element)
    {
        var result = new XElement(element.Name,
            element.Attributes().OrderBy(a => a.Name.ToString(), StringComparer.Ordinal));
        foreach (var node in element.Nodes())
            result.Add(node is XElement child ? Normalize(child) : node);

        // Rule order and the order of path exceptions do not affect AppLocker decisions.
        // Retain duplicates, every attribute, and the order of unknown or mixed content.
        if ((result.Name == "RuleCollection" && result.Elements().All(e => e.Attribute("Id") != null)
            || result.Name == "Exceptions" && result.Elements().All(e => e.Name == "FilePathCondition"))
            && result.Nodes().All(n => n is XElement))
            result.ReplaceNodes(result.Elements().OrderBy(e => e.ToString(SaveOptions.DisableFormatting), StringComparer.Ordinal).ToArray());
        return result;
    }

    public XElement? Read(Guid group, string type)
    {
        try
        {
            using var item = Find(group, type);
            var policy = Decode(item);
            if (policy != null && (policy.Name != "RuleCollection" || (string?)policy.Attribute("Type") != type))
                throw new InvalidDataException($"Neočekivan XML CSP kolekcije {type}.");
            return policy;
        }
        catch (Exception ex)
        {
            ex.Data["WmiOperation"] = $"Read {Collections[type].ClassName}";
            throw;
        }
    }

    public bool TryRemoveIncompleteCreate(Guid group, string type, XElement pending)
    {
        try
        {
            if (pending.Name != "RuleCollection" || (string?)pending.Attribute("Type") != type)
                return false;
            using var item = Find(group, type);
            if (item == null) return true;
            var raw = (string?)item["Policy"];
            try
            {
                Decode(item);
                return false;
            }
            catch (XmlException)
            {
                // Only a new instance in the journal's exact group can reach this method.
                // A nonempty value must be a truncated representation of that pending write.
                var payload = pending.ToString(SaveOptions.DisableFormatting);
                var value = raw?.Trim();
                if (!string.IsNullOrEmpty(value) &&
                    !(value.StartsWith("<RuleCollection ", StringComparison.Ordinal) && payload.StartsWith(value, StringComparison.Ordinal)) &&
                    !(value.StartsWith("&lt;RuleCollection ", StringComparison.Ordinal) && EncodePolicy(pending).StartsWith(value, StringComparison.Ordinal)))
                    return false;
                item.Delete();
            }
            using var remaining = Find(group, type);
            if (remaining != null) throw new InvalidDataException($"Brisanje nepotpune CSP kolekcije {type} nije potvrđeno.");
            return true;
        }
        catch (Exception ex)
        {
            ex.Data["WmiOperation"] = $"Recover create {Collections[type].ClassName}";
            throw;
        }
    }

    public void Replace(Guid group, string type, XElement? previous, XElement? next)
    {
        var operation = "Compare";
        var encodedLength = 0;
        try
        {
            using var existing = Find(group, type);
            if (!Equivalent(Decode(existing), previous))
                throw new InvalidDataException($"CSP kolekcija {type} je promenjena izvan transakcije.");
            if (next == null)
            {
                operation = "Delete";
                existing?.Delete();
                return;
            }
            operation = existing == null ? "Create" : "Update";
            var (name, instance) = Collections[type];
            using var definition = new ManagementClass(scope, new ManagementPath(name), null);
            using var item = existing == null ? definition.CreateInstance() : null;
            var target = existing ?? item ?? throw new InvalidOperationException($"CSP ne može da napravi kolekciju {type}.");
            if (existing == null)
            {
                target["ParentID"] = Parent(group);
                target["InstanceID"] = instance;
            }
            var encoded = EncodePolicy(next);
            encodedLength = encoded.Length;
            target["Policy"] = encoded;
            target.Put(new PutOptions { Type = existing == null ? PutType.CreateOnly : PutType.UpdateOnly });
        }
        catch (Exception ex)
        {
            ex.Data["WmiOperation"] = $"{operation} {Collections[type].ClassName}";
            if (encodedLength != 0) ex.Data["EncodedChars"] = encodedLength;
            throw;
        }
    }
}

internal sealed class CspPolicyTransaction(ICspCollectionStore store, string directory, Guid group)
{
    record Journal(Guid Group, string Current, string? Pending);
    string PathName => Path.Combine(directory, "csp-ownership.json");
    static XElement Empty => new("AppLockerPolicy", new XAttribute("Version", "1"));
    static IEnumerable<string> Types => AppLockerCspProvider.Collections.Keys;
    static XElement? Collection(XElement policy, string type) =>
        policy.Elements("RuleCollection").SingleOrDefault(c => (string?)c.Attribute("Type") == type);
    void Save(Journal journal) => ProtectedIdentityStore.AtomicWrite(PathName, JsonSerializer.SerializeToUtf8Bytes(journal));

    Journal Load()
    {
        if (File.Exists(PathName))
        {
            var existing = JsonSerializer.Deserialize<Journal>(File.ReadAllBytes(PathName));
            if (existing?.Group != group) throw new InvalidDataException("Nepodudaranje vlasništva CSP grupe.");
            return existing;
        }
        var journal = new Journal(group, Empty.ToString(), null);
        Verify(journal.Group, Empty);
        Save(journal);
        return journal;
    }

    void Verify(Guid group, XElement policy)
    {
        foreach (var type in Types)
            if (!AppLockerCspProvider.Equivalent(store.Read(group, type), Collection(policy, type)))
                throw new InvalidDataException($"Sadržaj CSP kolekcije {type} ne odgovara dnevniku vlasništva.");
    }

    Journal Recover(Journal journal)
    {
        var original = XElement.Parse(journal.Current);
        if (journal.Pending != null)
        {
            var pending = XElement.Parse(journal.Pending);
            foreach (var type in Types.Reverse())
            {
                var before = Collection(original, type);
                var intended = Collection(pending, type);
                XElement? actual;
                try { actual = store.Read(journal.Group, type); }
                catch (XmlException) when (before == null && intended != null)
                {
                    if (!store.TryRemoveIncompleteCreate(journal.Group, type, intended)) throw;
                    continue;
                }
                if (AppLockerCspProvider.Equivalent(actual, before)) continue;
                if (!AppLockerCspProvider.Equivalent(actual, intended))
                    throw new InvalidDataException($"Vraćanje je zaustavljeno zbog promene vlasništva kolekcije {type}.");
                store.Replace(journal.Group, type, actual, before);
            }
        }
        Verify(journal.Group, original);
        if (journal.Pending != null) Save(journal = journal with { Pending = null });
        return journal;
    }

    public XElement Read() => XElement.Parse(Recover(Load()).Current);

    public void Write(XElement policy, string playerSid)
    {
        if (policy.Name != "AppLockerPolicy" || (string?)policy.Attribute("Version") != "1")
            throw new InvalidDataException("Neispravan format AppLocker politike.");
        if (policy.HasElements)
        {
            if (policy.Elements().Count() != AppLockerCspProvider.Collections.Count)
                throw new InvalidDataException("CSP zahteva svih pet kolekcija.");
            foreach (var type in Types)
            {
                var node = Collection(policy, type);
                if (node == null || (string?)node.Attribute("EnforcementMode") != "Enabled" ||
                    !node.Elements().Any(r => (string?)r.Attribute("UserOrGroupSid") == playerSid && (string?)r.Attribute("Action") == "Deny") ||
                    !node.Elements().Any(r => (string?)r.Attribute("UserOrGroupSid") == "S-1-1-0" && (string?)r.Attribute("Action") == "Allow"))
                    throw new InvalidDataException($"Nedostaju pravila za igrača i ostale naloge u kolekciji {type}.");
            }
        }
        var journal = Recover(Load());
        var previous = XElement.Parse(journal.Current);
        journal = journal with { Pending = policy.ToString(SaveOptions.DisableFormatting) };
        Save(journal);
        try
        {
            foreach (var type in Types)
            {
                var before = Collection(previous, type);
                var next = Collection(policy, type);
                if (!AppLockerCspProvider.Equivalent(before, next)) store.Replace(journal.Group, type, before, next);
            }
            Verify(journal.Group, policy);
            Save(journal with { Current = journal.Pending, Pending = null });
        }
        catch (Exception apply)
        {
            try { Recover(journal); }
            catch (Exception rollback) { apply.Data["Rollback"] = Describe(rollback); }
            throw;
        }
    }

    static string Describe(Exception ex)
    {
        var message = ex.Message.Length <= 2048 ? ex.Message : ex.Message[..2048] + " [skraćeno]";
        var size = ex.Data["EncodedChars"] is int length ? $" ({length} kodiranih znakova)" : "";
        return $"{ex.Data["WmiOperation"]}{size} {ex.GetType().Name} (0x{ex.HResult:X8}) {message}";
    }

    static void UnderMutex(string name, Action operation)
    {
        using var mutex = new Mutex(false, name);
        var held = false;
        try
        {
            try { held = mutex.WaitOne(TimeSpan.FromMinutes(3)); }
            catch (AbandonedMutexException) { held = true; }
            if (!held) throw new TimeoutException($"Prethodna CSP operacija još drži zaključavanje {name}.");
            operation();
        }
        finally { if (held) mutex.ReleaseMutex(); }
    }

    internal static int Run(string[] args)
    {
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            if (!identity.IsSystem || args.Length is not (3 or 4) ||
                args[2] is not ("Client" or "CspProbe")) throw new UnauthorizedAccessException("CSP operacija zahteva LocalSystem.");
            if (args.Length == 4 && args[1] == "recover" && args[2] == "CspProbe" &&
                Guid.TryParseExact(args[3], "D", out var runId) && runId != Guid.Empty)
            {
                // A standalone repair does not inherit the policy lock from apply-policy.ps1.
                UnderMutex(@"Global\GManager.Client.Policy", () => Execute(args[2], args[1], runId));
                return 0;
            }
            if (args.Length != 3 || args[1] is not ("read" or "write"))
                throw new InvalidOperationException("Nepoznata CSP operacija.");
            Execute(args[2], args[1]);
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"AppLocker CSP: {Describe(ex)} {ex.Data["Rollback"]}");
            return 1;
        }
    }

    static void Execute(string scope, string operation, Guid? runId = null)
    {
        // The bridge can outlive a stopped PowerShell task. Serialize WMI operations in the bridge itself.
        UnderMutex(@"Global\GManager.Client.CspBridge", () =>
        {
            var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "GManager", scope);
            if (runId.HasValue)
            {
                using var result = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(directory, "probe-result.json")));
                if (result.RootElement.GetProperty("runId").GetGuid() != runId.Value ||
                    !result.RootElement.GetProperty("restoring").GetBoolean() ||
                    !File.Exists(Path.Combine(directory, "csp-ownership.json")))
                    throw new InvalidOperationException("Oporavak zahteva aktivan rollback i postojeći CSP dnevnik.");
            }
            using var config = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(directory, "client.json")));
            var client = config.RootElement.GetProperty("Client");
            if (client.GetProperty("Mode").GetString() != "Production") throw new InvalidOperationException("Potreban je produkcioni režim.");
            using var journal = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(directory, "policy-journal.json")));
            if (journal.RootElement.GetProperty("provider").GetString() != "CSP") throw new InvalidOperationException("CSP nije izabrani provider.");
            var group = journal.RootElement.GetProperty("group").GetGuid();
            if (group == Guid.Empty) throw new InvalidDataException("Neispravna CSP grupa.");
            var tx = new CspPolicyTransaction(new AppLockerCspProvider(), directory, group);
            var file = Path.Combine(directory, "policy-transaction.xml");
            if (operation == "recover") tx.Read();
            else if (operation == "read") tx.Read().Save(file, SaveOptions.DisableFormatting);
            else tx.Write(XElement.Load(file), client.GetProperty("PlayerSid").GetString()!);
        });
    }
}
