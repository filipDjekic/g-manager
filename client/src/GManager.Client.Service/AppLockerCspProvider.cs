using System.Management;
using System.Net;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Xml;
using System.Xml.Linq;

namespace GManager.Client.Service;

// The caller holds the station policy mutex throughout generation, verification and recovery.
internal interface ICspCollectionStore
{
    XElement? Read(Guid group, string type);
    XElement? Read(Guid group, string type, XElement? expected) => Read(group, type);
    void CheckPendingMutation() { }
    void Replace(Guid group, string type, XElement? previous, XElement? next);
    void Replace(Guid group, string type, XElement? previous, XElement? next, Action beforeMutation)
    {
        beforeMutation();
        Replace(group, type, previous, next);
    }
    bool TryRemoveIncompleteCreate(Guid group, string type, XElement pending) => false;
}

internal sealed class AppLockerCspProvider(CspDiagnostics? trace = null, CspMutationFence? fence = null, string? directory = null) : ICspCollectionStore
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
    public void CheckPendingMutation() => fence?.Check();
    internal static string Parent(Guid group) => $"./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-{group:D}";

    static string ExtraFields(ManagementBaseObject instance)
    {
        var fields = new SortedDictionary<string, object>(StringComparer.Ordinal);
        foreach (PropertyData p in instance.Properties)
            if (p.Name is not ("ParentID" or "InstanceID" or "Policy"))
                fields.Add(p.Name, new { type = p.Type.ToString(), p.IsArray, p.Value });
        return JsonSerializer.Serialize(fields);
    }

    string? FieldReceipt(Guid group, string type) => directory == null ? null :
        Path.Combine(directory, $"csp-instance-{group:D}-{type}.json");

    T Step<T>(string operation, string type, Func<T> call, CspDiagnostics.Payload? payload = null, int? encodedBytes = null)
        => trace == null ? call() : trace.Measure(operation, call, type, payload, encodedBytes);

    T Mutate<T>(string operation, string type, Func<T> call, CspDiagnostics.Payload? payload, int? encodedBytes = null)
    {
        T Invoke() => Step(operation, type, call, payload, encodedBytes);
        return fence == null ? Invoke() : fence.Run(type, operation, Invoke);
    }

    ManagementObject? Find(Guid group, string type, CspDiagnostics.Payload? payload)
    {
        var (name, instance) = Collections[type];
        using var search = new ManagementObjectSearcher(scope, new ObjectQuery(
            $"SELECT * FROM {name} WHERE ParentID='{Parent(group)}' AND InstanceID='{instance}'"),
            new System.Management.EnumerationOptions { ReturnImmediately = true, Rewindable = false, Timeout = CspPolicyTransaction.CallBudget() });
        using var rows = Step("QueryInstances", type, search.Get, payload);
        var item = Step("EnumerateInstances", type, () => rows.Cast<ManagementObject>().SingleOrDefault(row =>
            string.Equals((string?)row["ParentID"], Parent(group), StringComparison.OrdinalIgnoreCase) &&
            string.Equals((string?)row["InstanceID"], instance, StringComparison.OrdinalIgnoreCase)), payload);
        if (item == null) return null;
        try
        {
            var receipt = FieldReceipt(group, type);
            string expected;
            if (receipt != null && File.Exists(receipt)) expected = File.ReadAllText(receipt);
            else
            {
                // Legacy journals predate whole-instance receipts. Never adopt
                // a live value as the expected value for an additional field.
                using var definition = new ManagementClass(scope, new ManagementPath(name), null);
                using var defaults = definition.CreateInstance();
                expected = ExtraFields(defaults);
            }
            if (ExtraFields(item) != expected) throw new InvalidDataException($"CSP ownership conflict: {name}.");
            return item;
        }
        catch { item.Dispose(); throw; }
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
        if (left.Name == "RuleCollection" && right.Name == left.Name &&
            !left.Elements().Select(e => (string?)e.Attribute("Id")).ToHashSet(StringComparer.Ordinal)
            .SetEquals(right.Elements().Select(e => (string?)e.Attribute("Id")))) return false;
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
        if (!result.Nodes().All(n => n is XElement)) return result;
        if (result.Name == "RuleCollection" && result.Elements().All(e => e.Attribute("Id") != null))
        {
            var ids = new HashSet<string>(StringComparer.Ordinal);
            var unique = result.Elements().All(e => ids.Add(e.Attribute("Id")!.Value));
            result.ReplaceNodes(result.Elements().OrderBy(e => unique ? e.Attribute("Id")!.Value :
                e.ToString(SaveOptions.DisableFormatting), StringComparer.Ordinal).ToArray());
        }
        else if (result.Name == "Exceptions" && result.Elements().All(e => e.Name == "FilePathCondition"))
        {
            string Key(XElement e) => !e.Nodes().Any() && e.Attributes().Count() == 1 && e.Attribute("Path") is XAttribute path
                ? "P" + path.Value : "X" + e.ToString(SaveOptions.DisableFormatting);
            result.ReplaceNodes(result.Elements().OrderBy(Key, StringComparer.Ordinal).ToArray());
        }
        return result;
    }

    public XElement? Read(Guid group, string type) => Read(group, type, null);

    public XElement? Read(Guid group, string type, XElement? expected)
    {
        try
        {
            var payload = expected == null ? null : trace?.Metadata(expected);
            using var item = Find(group, type, payload);
            var policy = Step("DecodeReadback", type, () => Decode(item), payload);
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
            var metadata = trace?.Metadata(pending);
            using var item = Find(group, type, metadata);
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
                Mutate("DeleteIncompleteInstance", type, () => { item.Delete(new DeleteOptions { Timeout = CspPolicyTransaction.CallBudget() }); return true; }, metadata);
            }
            using var remaining = Find(group, type, null);
            if (remaining != null) throw new InvalidDataException($"Brisanje nepotpune CSP kolekcije {type} nije potvrđeno.");
            return true;
        }
        catch (Exception ex)
        {
            ex.Data["WmiOperation"] = $"Recover create {Collections[type].ClassName}";
            throw;
        }
    }

    public void Replace(Guid group, string type, XElement? previous, XElement? next) =>
        Replace(group, type, previous, next, () => { });

    public void Replace(Guid group, string type, XElement? previous, XElement? next, Action beforeMutation)
    {
        var operation = "Compare";
        var encodedLength = 0;
        try
        {
            var candidate = next ?? previous;
            var payload = candidate == null || trace == null ? null :
                Step("SerializeCollection", type, () => trace.Metadata(candidate));
            using var existing = Find(group, type, payload);
            if (!Step("CompareOwnership", type, () => Equivalent(Decode(existing), previous), payload))
                throw new InvalidDataException($"CSP kolekcija {type} je promenjena izvan transakcije.");
            if (next == null)
            {
                operation = "Delete";
                beforeMutation();
                if (existing != null) Mutate("DeleteInstance", type, () => { existing.Delete(new DeleteOptions { Timeout = CspPolicyTransaction.CallBudget() }); return true; }, payload);
                return;
            }
            operation = existing == null ? "Create" : "Update";
            var (name, instance) = Collections[type];
            using var definition = existing == null ? new ManagementClass(scope, new ManagementPath(name), null) : null;
            using var item = definition == null ? null : Step("CreateInstance", type, definition.CreateInstance, payload);
            var target = existing ?? item ?? throw new InvalidOperationException($"CSP ne može da napravi kolekciju {type}.");
            if (existing == null)
            {
                target["ParentID"] = Parent(group);
                target["InstanceID"] = instance;
            }
            var encoded = Step("EncodeCollection", type, () => payload == null ? EncodePolicy(next) :
                System.Security.SecurityElement.Escape(payload.Xml)!, payload);
            encodedLength = encoded.Length;
            target["Policy"] = encoded;
            beforeMutation();
            if (existing == null && FieldReceipt(group, type) is string receipt)
            {
                var fields = ExtraFields(target);
                if (File.Exists(receipt) && File.ReadAllText(receipt) != fields)
                    throw new InvalidDataException("CSP instance schema differs from ownership receipt.");
                ProtectedIdentityStore.AtomicWrite(receipt, Encoding.UTF8.GetBytes(fields));
            }
            Mutate(operation + "Put", type, () => target.Put(new PutOptions
                { Type = existing == null ? PutType.CreateOnly : PutType.UpdateOnly, Timeout = CspPolicyTransaction.CallBudget() }), payload, Encoding.UTF8.GetByteCount(encoded));
        }
        catch (Exception ex)
        {
            ex.Data["WmiOperation"] = $"{operation} {Collections[type].ClassName}";
            if (encodedLength != 0) ex.Data["EncodedChars"] = encodedLength;
            throw;
        }
    }
}

internal sealed class CspPolicyTransaction(ICspCollectionStore store, string directory, Guid group, CspDiagnostics? trace = null, string? isolatedType = null)
{
    record Journal(Guid Group, string Current, string? Pending);
    static readonly JsonSerializerOptions JournalFormat = new()
    {
        // A private JSON data file. Keep the original XML recoverable without
        // expanding each markup character into a six-character HTML-safe escape.
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };
    string PathName => Path.Combine(directory, "csp-ownership.json");
    static XElement Empty => new("AppLockerPolicy", new XAttribute("Version", "1"));
    IEnumerable<string> Types => isolatedType == null ? AppLockerCspProvider.Collections.Keys : new[] { isolatedType };
    static XElement? Collection(XElement policy, string type) =>
        policy.Elements("RuleCollection").SingleOrDefault(c => (string?)c.Attribute("Type") == type);
    T Step<T>(string name, Func<T> work) => trace == null ? work() : trace.Measure(name, work);
    void Save(Journal journal) => Step("SaveOwnershipJournal", () =>
    {
        ProtectedIdentityStore.AtomicWrite(PathName, JsonSerializer.SerializeToUtf8Bytes(journal, JournalFormat));
        return true;
    });

    (Journal Journal, XElement Current) Load()
    {
        if (File.Exists(PathName))
        {
            var existing = JsonSerializer.Deserialize<Journal>(File.ReadAllBytes(PathName));
            if (existing?.Group != group) throw new InvalidDataException("Nepodudaranje vlasništva CSP grupe.");
            return Step("ReconcileOwnership", () => Recover(existing));
        }
        var journal = new Journal(group, Empty.ToString(), null);
        // Establish ownership only after verifying a previously unjournaled group.
        Verify(journal.Group, Empty);
        Save(journal);
        return (journal, Empty);
    }

    void Verify(Guid group, XElement policy)
    {
        foreach (var type in Types)
        {
            var expected = Collection(policy, type);
            var actual = store.Read(group, type, expected);
            bool Check()
            {
                if (AppLockerCspProvider.Equivalent(actual, expected)) return true;
                throw new InvalidDataException($"Sadržaj CSP kolekcije {type} ne odgovara dnevniku vlasništva.");
            }
            if (trace == null) Check();
            else trace.Measure("VerifyCollection", Check, type, actual == null ? null : trace.Metadata(actual));
        }
    }

    (Journal Journal, XElement Current) Recover(Journal journal)
    {
        store.CheckPendingMutation();
        var original = XElement.Parse(journal.Current);
        if (journal.Pending == null)
        {
            Verify(journal.Group, original);
            return (journal, original);
        }
        var phase = trace?.Phase;
        try
        {
            if (trace != null) trace.Phase += "/Rollback";
            var pending = XElement.Parse(journal.Pending);
            // An interrupted isolated Remove must only converge toward absence.
            // Recreating a successfully deleted canary policy during recovery
            // would unnecessarily re-enable enforcement.
            if (isolatedType != null && !pending.HasElements && original.HasElements)
            {
                var before = Collection(original, isolatedType) ?? throw new InvalidDataException("Missing isolated collection.");
                var live = store.Read(group, isolatedType, before);
                if (live != null)
                {
                    if (!AppLockerCspProvider.Equivalent(before, live)) throw new InvalidDataException("Isolated removal ownership conflict.");
                    store.Replace(group, isolatedType, live, null, CheckDeadline);
                }
                Verify(group, pending);
                journal = journal with { Current = journal.Pending, Pending = null };
                Save(journal);
                return (journal, pending);
            }
            foreach (var type in Types.Reverse())
            {
                var before = Collection(original, type);
                var intended = Collection(pending, type);
                XElement? actual;
                try { actual = store.Read(journal.Group, type, intended ?? before); }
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
            Verify(journal.Group, original);
            journal = journal with { Pending = null };
            Save(journal);
            return (journal, original);
        }
        finally { if (trace != null && phase != null) trace.Phase = phase; }
    }

    public XElement Read() => Load().Current;

    public void Write(XElement policy, string playerSid)
    {
        if (policy.Name != "AppLockerPolicy" || (string?)policy.Attribute("Version") != "1")
            throw new InvalidDataException("Neispravan format AppLocker politike.");
        if (policy.HasElements)
        {
            if (policy.Elements().Count() != Types.Count())
                throw new InvalidDataException("Unexpected number of CSP collections.");
            foreach (var type in Types)
            {
                var node = Collection(policy, type);
                if (node == null || (string?)node.Attribute("EnforcementMode") != "Enabled" ||
                    !node.Elements().Any(r => (string?)r.Attribute("UserOrGroupSid") == playerSid && (string?)r.Attribute("Action") == "Deny") ||
                    !node.Elements().Any(r => (string?)r.Attribute("UserOrGroupSid") == "S-1-1-0" && (string?)r.Attribute("Action") == "Allow"))
                    throw new InvalidDataException($"Nedostaju pravila za igrača i ostale naloge u kolekciji {type}.");
            }
        }
        var (journal, previous) = Load();
        if (AppLockerCspProvider.Equivalent(previous, policy)) return; // Recover already verified live contents.
        journal = journal with { Pending = policy.ToString(SaveOptions.DisableFormatting) };
        Save(journal);
        try
        {
            foreach (var type in Types)
            {
                var before = Collection(previous, type);
                var next = Collection(policy, type);
                if (!AppLockerCspProvider.Equivalent(before, next))
                {
                    CheckDeadline();
                    store.Replace(journal.Group, type, before, next, CheckDeadline);
                }
            }
            Verify(journal.Group, policy);
            CheckDeadline();
            Save(journal with { Current = journal.Pending, Pending = null });
        }
        catch (Exception apply)
        {
            try { Step("RecoverFailedWrite", () => Recover(journal)); }
            catch (Exception rollback) { apply.Data["Rollback"] = Describe(rollback); }
            throw;
        }
    }

    static string Describe(Exception ex)
    {
        var message = ex.Message.Contains('<') || ex.Message.Contains("&lt;") ? "XML CSP greška." :
            ex.Message.Length <= 2048 ? ex.Message : ex.Message[..2048] + " [skraćeno]";
        var size = ex.Data["EncodedChars"] is int length ? $" ({length} kodiranih znakova)" : "";
        return $"{ex.Data["WmiOperation"]}{size} {ex.GetType().Name} (0x{ex.HResult:X8}) {message}";
    }

    internal static void CheckDeadline()
    {
        if (long.TryParse(Environment.GetEnvironmentVariable("GM_POLICY_DEADLINE"), out long ticks) &&
            DateTime.UtcNow.Ticks >= ticks) throw new TimeoutException("Istekao je rok CSP zahteva.");
    }

    internal static TimeSpan CallBudget()
    {
        var cap = TimeSpan.FromMinutes(3);
        if (!long.TryParse(Environment.GetEnvironmentVariable("GM_POLICY_DEADLINE"), out var ticks)) return cap;
        long remaining = ticks - DateTime.UtcNow.Ticks;
        if (remaining <= 0) throw new TimeoutException("CSP deadline expired.");
        return TimeSpan.FromTicks(Math.Min(cap.Ticks, remaining));
    }

    static void UnderMutex(string name, Action operation, CspDiagnostics? trace = null)
    {
        using var mutex = new Mutex(false, name);
        var held = false;
        try
        {
            bool Acquire()
            {
                try { held = mutex.WaitOne(CallBudget()); }
                catch (AbandonedMutexException) { held = true; }
                if (!held) throw new TimeoutException($"Prethodna CSP operacija još drži zaključavanje {name}.");
                return true;
            }
            if (trace == null) Acquire();
            else trace.Measure("WaitBridgeMutex", Acquire);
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
        var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "GManager", scope);
        Guid.TryParse(Environment.GetEnvironmentVariable("GM_POLICY_RUN"), out var parentRun);
        Guid.TryParseExact(Environment.GetEnvironmentVariable("GM_CSP_COMMAND"), "N", out var command);
        Guid.TryParse(Environment.GetEnvironmentVariable("GM_POLICY_TRANSACTION"), out var parentTransaction);
        var trace = new CspDiagnostics(directory, runId ?? (parentRun == Guid.Empty ? Guid.NewGuid() : parentRun),
            parentTransaction == Guid.Empty ? Guid.NewGuid() : parentTransaction,
            command == Guid.Empty ? Guid.NewGuid() : command, Environment.GetEnvironmentVariable("GM_POLICY_PHASE") ?? operation);
        // The bridge can outlive a stopped PowerShell task. Serialize WMI operations in the bridge itself.
        UnderMutex(@"Global\GManager.Client.CspBridge", () =>
        {
            CheckDeadline();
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
            trace.Group = group;
            var fence = new CspMutationFence(directory, group, trace);
            trace.Measure("CheckIncompleteWmiCall", () => { fence.Check(); return true; });
            string? selected = null;
            if (scope == "CspProbe")
            {
                using var result = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(directory, "probe-result.json")));
                var state = result.RootElement;
                if (state.GetProperty("runId").GetGuid() != (runId ?? parentRun))
                    throw new InvalidOperationException("Stale probe worker.");
                if (state.TryGetProperty("collection", out var selector) && selector.ValueKind == JsonValueKind.String)
                {
                    selected = selector.GetString();
                    if (group != state.GetProperty("runId").GetGuid() || selected == null ||
                        !AppLockerCspProvider.Collections.ContainsKey(selected) ||
                        journal.RootElement.GetProperty("collection").GetString() != selected)
                        throw new InvalidDataException("Isolated collection ownership mismatch.");
                    if (operation != "recover" && state.GetProperty("restoring").GetBoolean() != (trace.Phase == "Remove"))
                        throw new InvalidOperationException("Stale probe phase.");
                }
            }
            var tx = new CspPolicyTransaction(new AppLockerCspProvider(trace, fence, directory), directory, group, trace, selected);
            var file = Path.Combine(directory, command == Guid.Empty ? "policy-transaction.xml" : $"policy-{command:N}.xml");
            if (operation == "recover") tx.Read();
            else if (operation == "read")
            {
                var verified = tx.Read();
                CheckDeadline();
                trace.Measure("SerializeVerifiedPolicy", () => { verified.Save(file, SaveOptions.DisableFormatting); return true; });
            }
            else
            {
                var policy = trace.Measure("LoadPolicyXml", () => XElement.Load(file));
                if (selected != null)
                {
                    if (policy.HasElements != (trace.Phase == "Apply") ||
                        policy.HasElements && !AppLockerCspProvider.Equivalent(policy,
                            XElement.Parse(journal.RootElement.GetProperty("policy").GetString()!)))
                        throw new InvalidDataException("Isolated payload differs from its recorded intent.");
                }
                tx.Write(policy, client.GetProperty("PlayerSid").GetString()!);
            }
        }, trace);
    }
}
