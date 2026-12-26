# Tests use a temporary filesystem, generated test keys and mocked network/OS entry points.
param([string]$OpenSslPath='openssl.exe')
$ErrorActionPreference='Stop'
$client=Split-Path $PSScriptRoot -Parent
$root=Split-Path $client -Parent
. (Join-Path $client 'packaging\client-management.ps1')
. (Join-Path $root 'scripts\local-server-setup-support.ps1')

$passed=0
function CheckSetup([bool]$Condition,[string]$Message){
    if(!$Condition){throw $Message}
    $script:passed++
}
function RejectSetup([scriptblock]$Operation,[string]$Message,[string]$Pattern){
    $failure=$null
    try{& $Operation | Out-Null}catch{$failure=$_.Exception}
    CheckSetup ($failure -and (!$Pattern -or $failure.Message -match $Pattern)) ($Message+' ('+$failure+')')
}
function Get-SetupHostsPath {return $hostsFixture}
function Clear-DnsClientCache {}
function Write-Operation {param($Operation,$Result)}
function Resolve-SetupAddresses {param($Name) $resolvedAddresses}
function Test-SetupTcp {param($Address,$Port) return $tcpAvailable}
function Get-HttpsJson {param($Url) throw 'Simulated TLS endpoint unavailable'}

$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$work=Join-Path $temp ('GManager-LocalSetupTests-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
try{
    $openssl=Find-LocalOpenSsl $OpenSslPath
    $clientFixture=Join-Path $work 'client-inputs'
    [void][IO.Directory]::CreateDirectory((Join-Path $clientFixture 'src\bin'))
    [void][IO.Directory]::CreateDirectory((Join-Path $clientFixture 'packaging'))
    foreach($file in @('src\Service.cs','src\bin\GManager.exe','packaging\Setup.ps1','Directory.Build.props','global.json')){
        [IO.File]::WriteAllText((Join-Path $clientFixture $file),'fixture')
    }
    $buildSettings=@('1.0.0','win-x64','publisher','10.0')
    $releaseInputs=Get-LocalReleaseFingerprint $clientFixture $buildSettings
    [IO.File]::WriteAllText((Join-Path $clientFixture 'src\bin\GManager.exe'),'built again')
    CheckSetup ((Get-LocalReleaseFingerprint $clientFixture $buildSettings) -ceq $releaseInputs) 'Repeated setup can reuse the same verified release'
    [IO.File]::WriteAllText((Join-Path $clientFixture 'packaging\Setup.ps1'),'source changed')
    CheckSetup ((Get-LocalReleaseFingerprint $clientFixture $buildSettings) -cne $releaseInputs) 'A changed installer must invalidate release reuse'
    $key=Join-Path $work 'local-policy.base64'
    RejectSetup {Get-LocalPolicyPublicKey $key $openssl} 'Initialization must be explicit' 'missing'
    $public=Get-LocalPolicyPublicKey $key $openssl -Initialize
    $hash=(Get-FileHash -LiteralPath $key -Algorithm SHA256).Hash
    $stamp=(Get-Item -LiteralPath $key).LastWriteTimeUtc
    CheckSetup ((Get-LocalPolicyPublicKey $key $openssl -Initialize) -ceq $public) 'Repeated preparation must keep the public pin'
    CheckSetup (((Get-FileHash -LiteralPath $key -Algorithm SHA256).Hash -eq $hash) -and
        ((Get-Item -LiteralPath $key).LastWriteTimeUtc -eq $stamp)) 'Repeated setup must neither replace nor rewrite a valid private key'
    [IO.File]::WriteAllText($key,'invalid')
    RejectSetup {Get-LocalPolicyPublicKey $key $openssl -Initialize} 'An invalid existing key must fail closed' 'Base64'
    CheckSetup ([IO.File]::ReadAllText($key) -ceq 'invalid') 'Existing malformed key must be preserved for recovery'

    $sourceCert=$null
    function Get-Item {
        param($LiteralPath,$ErrorAction)
        if($LiteralPath -like 'Cert:*'){return $sourceCert}
        Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath
    }
    $missingThumbprint='0000000000000000000000000000000000000000'
    RejectSetup {Get-LocalCodeSigningCertificate $missingThumbprint} 'Missing signing cert must stop setup' 'code-signing'
    $sourceCert=[pscustomobject]@{
        HasPrivateKey=$true; NotBefore=(Get-Date).AddDays(-1); NotAfter=(Get-Date).AddDays(1)
        EnhancedKeyUsageList=@([pscustomobject]@{ObjectId='1.3.6.1.5.5.7.3.1'})
    }
    RejectSetup {Get-LocalCodeSigningCertificate $missingThumbprint} 'A TLS-only certificate may not sign the release' 'code-signing'
    $sourceCert.EnhancedKeyUsageList[0].ObjectId='1.3.6.1.5.5.7.3.3'
    $sourceCert.NotAfter=(Get-Date).AddDays(-1)
    RejectSetup {Get-LocalCodeSigningCertificate $missingThumbprint} 'An expired code-signing certificate must be rejected' 'code-signing'
    Remove-Item Function:Get-Item

    $caKey=Join-Path $work 'ca.key'
    $caPath=Join-Path $work 'root.cer'
    & $openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj '/CN=GManager test only' `
        -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' -outform DER -keyout $caKey -out $caPath -quiet
    if($LASTEXITCODE -ne 0){throw 'Test CA generation failed'}
    $fingerprint=(Get-FileHash -LiteralPath $caPath -Algorithm SHA256).Hash
    $ca=Get-LocalCaCertificate $caPath $fingerprint
    $ca.Certificate.Dispose()
    CheckSetup ($ca.Sha256 -eq $fingerprint) 'Correct DER fingerprint accepted'
    RejectSetup {Get-LocalCaCertificate $caPath ('0'*64)} 'A CA with the wrong fingerprint must not be trusted' 'fingerprint'
    RejectSetup {Get-LocalCaCertificate $caKey $fingerprint} 'A private key file is never a public CA'

    $script:ClientState=Join-Path $work 'state'
    [void][IO.Directory]::CreateDirectory($script:ClientState)
    $hostsFixture=Join-Path $work 'hosts'
    $baseline="127.0.0.1 localhost`r`n192.0.2.8 other.test # existing`r`n"
    [IO.File]::WriteAllText($hostsFixture,$baseline)
    $origin=[uri]'https://gmanager.test:8443/'
    $resolvedAddresses=@('192.0.2.90')
    $tcpAvailable=$true
    RejectSetup {Get-SetupNetworkPlan $origin '192.0.2.10' -AllowHostsFallback} 'Conflicting DNS cannot be overwritten' 'drugu adresu'
    $resolvedAddresses=@()
    [IO.File]::WriteAllText($hostsFixture,$baseline+"192.0.2.90 gmanager.test`r`n")
    RejectSetup {Get-SetupNetworkPlan $origin '192.0.2.10' -AllowHostsFallback} 'Conflicting hosts entry cannot be overwritten' 'hosts'
    [IO.File]::WriteAllText($hostsFixture,$baseline)
    $tcpAvailable=$false
    RejectSetup {Get-SetupNetworkPlan $origin '192.0.2.10' -AllowHostsFallback} 'Unreachable LAN endpoint stops setup' 'TCP'
    $tcpAvailable=$true
    RejectSetup {Get-SetupServer $origin 'CN=Test Publisher' $missingThumbprint} 'Failed TLS must stop setup' 'TLS'
    $plan=Get-SetupNetworkPlan $origin '192.0.2.10' -AllowHostsFallback
    CheckSetup ($plan.AddHosts -and $plan.Target -eq '192.0.2.10') 'Setup proposes the discovered IPv4 for explicit confirmation'
    Register-SetupHosts $plan.Target
    RejectSetup {Register-SetupHosts $plan.Target} 'An owned hosts record cannot be duplicated' 'hosts'
    $foreign="192.0.2.30 retained.test`r`n"
    [IO.File]::AppendAllText($hostsFixture,$foreign)
    Remove-PendingSetupTrust
    CheckSetup ([IO.File]::ReadAllText($hostsFixture) -ceq ($baseline+$foreign)) 'Rollback removes only its own hosts line'
    Register-SetupHosts $plan.Target
    $journal=Join-Path $script:ClientState 'deployment.json'
    Write-AtomicJson $journal @{phase='Complete';setupTrustPending=$true}
    Complete-SetupTrust
    Remove-PendingSetupTrust
    CheckSetup (@(Get-SetupHostEntries (Read-SetupHosts $hostsFixture) 'gmanager.test').Count -eq 1) 'A completed reinstall retains its confirmed hosts entry'
    Remove-OwnedSetupHosts
    Remove-OwnedSetupHosts
    CheckSetup ([IO.File]::ReadAllText($hostsFixture) -ceq ($baseline+$foreign)) 'Repeated uninstall preserves unrelated hosts entries'
    CheckSetup ((Get-LocalLanSubnet @{IPAddress='192.0.2.110';PrefixLength=27}) -eq '192.0.2.96/27') 'Firewall scope matches the selected interface CIDR'
}finally{
    $resolved=[IO.Path]::GetFullPath($work)
    if(!(Split-Path $resolved -Parent).Equals($temp,[StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path $resolved -Leaf) -notlike 'GManager-LocalSetupTests-*'){throw 'Unsafe test cleanup'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Output "PASS: $passed isolated local setup assertions."
