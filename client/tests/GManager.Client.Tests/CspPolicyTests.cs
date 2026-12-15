using System.Xml.Linq;
using GManager.Client.Service;
using Xunit;

namespace GManager.Client.Tests;

public sealed class CspPolicyTests : IDisposable
{
    readonly DirectoryInfo directory = Directory.CreateTempSubdirectory("GManager-Csp-");
    readonly Guid group = Guid.NewGuid();
    readonly MemoryStore store = new();
    const string Sid = "S-1-5-21-1-2-3-1001";

    sealed class MemoryStore : ICspCollectionStore
    {
        public readonly Dictionary<(Guid,string), XElement> Rows = [];
        public int Writes;
        public Func<int, bool> Fail = _ => false;
        public XElement? Read(Guid owner, string type) => Rows.GetValueOrDefault((owner,type));
        public void Replace(Guid owner, string type, XElement? previous, XElement? next)
        {
            Assert.True(XNode.DeepEquals(previous, Read(owner,type)));
            if(next == null) Rows.Remove((owner,type));
            else Rows[(owner,type)] = new XElement(next);
            // The WMI operation can succeed before the caller observes a transport error.
            if(Fail(++Writes)) throw new IOException("Prekinuta WMI veza.");
        }
    }

    CspPolicyTransaction Open() => new(store, directory.FullName, group);
    [Fact]
    public void BridgeEncodingPreservesUnicodeAndEscapedRuleValues()
    {
        var collection = Policy("Čaj & igre <1>").Elements().First();
        string encoded = AppLockerCspProvider.EncodePolicy(collection);
        Assert.StartsWith("&lt;RuleCollection", encoded);
        Assert.True(XNode.DeepEquals(collection, AppLockerCspProvider.DecodePolicy(encoded)));
        Assert.True(XNode.DeepEquals(collection, AppLockerCspProvider.DecodePolicy(collection.ToString())));
    }

    [Fact]
    public void ReadbackAcceptsReorderedRulesButDetectsChangedAuthorization()
    {
        var policy = Policy("Igrač");
        foreach (var rule in policy.Elements().Elements()) rule.SetAttributeValue("Id", Guid.NewGuid());
        Open().Write(policy, Sid);
        var collection = store.Rows[(group, "Dll")];
        collection.ReplaceNodes(collection.Elements().Reverse().ToArray());
        Assert.True(XNode.DeepEquals(policy, Open().Read()));
        collection.Elements().First().SetAttributeValue("UserOrGroupSid", "S-1-1-0");
        Assert.Throws<InvalidDataException>(() => Open().Read());
    }
    static XElement Empty => new("AppLockerPolicy", new XAttribute("Version","1"));
    static XElement Policy(string marker)
    {
        var policy = Empty;
        foreach(string type in AppLockerCspProvider.Collections.Keys)
        {
            var rules = new XElement("RuleCollection", new XAttribute("Type",type), new XAttribute("EnforcementMode","Enabled"));
            foreach(var (sid,action) in new[] { ("S-1-1-0","Allow"), (Sid,"Deny") })
                rules.Add(new XElement("FilePathRule",new XAttribute("Action",action),new XAttribute("Name",marker),new XAttribute("UserOrGroupSid",sid)));
            policy.Add(rules);
        }
        return policy;
    }

    [Theory]
    [InlineData(1)][InlineData(2)][InlineData(3)][InlineData(4)][InlineData(5)]
    public void PartialWriteRestoresAllPreviousCollections(int failed)
    {
        var locked=Policy("Locked");
        Open().Write(locked,Sid);
        int at=store.Writes+failed;
        store.Fail = n => n == at;
        Assert.Throws<IOException>(()=>Open().Write(Policy("Gaming"),Sid));
        Assert.True(XNode.DeepEquals(locked,Open().Read()));
    }

    [Fact]
    public void InterruptedRollbackResumesAfterRestartAndPreservesOtherGroups()
    {
        var foreign=Guid.NewGuid();
        store.Rows[(foreign,"Exe")] = new XElement("Foreign");
        var locked=Policy("Locked");
        Open().Write(locked,Sid);
        store.Fail=n=>n>=8;
        var failure = Assert.Throws<IOException>(() => Open().Write(Empty, Sid));
        Assert.Contains(nameof(IOException), Assert.IsType<string>(failure.Data["Rollback"]));
        store.Fail=_=>false;
        Assert.True(XNode.DeepEquals(locked,Open().Read()));
        Open().Write(Empty,Sid);
        Open().Write(Empty,Sid);
        Assert.Single(store.Rows);
        Assert.Equal("Foreign",store.Rows[(foreign,"Exe")].Name.LocalName);
    }

    [Fact]
    public void ScriptProbeUsesUniqueLogonSidInsteadOfPlayerAccount()
    {
        using var identity = System.Security.Principal.WindowsIdentity.GetCurrent();
        var logon = WindowsEnforcementProbe.LogonSid(identity.AccessToken);
        Assert.StartsWith("S-1-5-5-", logon.Value);
        Assert.NotEqual(identity.User, logon);
    }

    [Fact]
    public void RefusesChangedOwnershipEvenForUninstall()
    {
        Open().Write(Policy("Locked"),Sid);
        store.Rows[(group,"Exe")].SetAttributeValue("ExternalChange","1");
        int writes=store.Writes;
        Assert.Throws<InvalidDataException>(()=>Open().Write(Empty,Sid));
        Assert.Throws<InvalidDataException>(()=>new CspPolicyTransaction(store,directory.FullName,Guid.NewGuid()).Read());
        Assert.Equal(writes,store.Writes);
    }

    [Fact]
    public void EmptyOrIncompleteCollectionsAreNeverPublished()
    {
        var policy=Policy("Locked");
        policy.Elements().Last().RemoveNodes();
        Assert.Throws<InvalidDataException>(()=>Open().Write(policy,Sid));
        policy.Elements().Last().Remove();
        Assert.Throws<InvalidDataException>(()=>Open().Write(policy,Sid));
        Assert.Empty(store.Rows);
    }

    public void Dispose() => directory.Delete(true);
}
