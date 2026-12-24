using GManager.Client.Domain;using Xunit;
namespace GManager.Client.Tests;
public class StationPolicyTests {
 [Fact]public void ShellLaunchContractAcceptsCodeNeverExecutablePath(){var properties=typeof(LocalRequest).GetProperties().Select(x=>x.Name).ToList();Assert.Contains("ApplicationCode",properties);Assert.DoesNotContain("ExecutablePath",properties);Assert.DoesNotContain("Arguments",properties);}
}
