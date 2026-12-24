# Invoked by windows-enforcement.Tests.ps1 in the same isolated test process.
# All OS policy/service/account/task entry points are mocked; only a private temp tree is written.
Add-Type -AssemblyName System.ServiceProcess
function Get-GManagerWindowsCapabilities {return (Capabilities)}
function Assert-GManagerProtectedPath {param($Path,[switch]$Directory) if($script:unsafePath){throw 'Unsafe test application'}}
function Get-GManagerDllPaths {param($Applications,$InstallRoot,$StateDirectory) return @(Join-Path $env:WINDIR 'System32\version.dll')}
function Get-LocalUser {param($SID) return @{Enabled=$true}}
function Get-LocalGroupMember {param($SID) return @{SID=@{Value='S-1-5-21-1-2-3-500'}}}
function Get-ItemProperty {param($Path,$LiteralPath) $settings=@{Start=$script:appIdStart};if($script:delayedPresent){$settings.DelayedAutoStart=$script:delayed};return [pscustomobject]$settings}
$script:startupImplementation=${function:Set-GManagerApplicationIdentityStartup}
function Invoke-GManagerApplicationIdentitySc {param($Start) return 5}
function Set-ItemProperty {param($LiteralPath,$Name,$Value) Check ($LiteralPath -eq 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc') 'Only owned AppIDSvc startup values may be restored';switch($Name){'Start'{$script:appIdStart=$Value}'DelayedAutoStart'{$script:delayed=$Value}default{throw 'Unexpected registry mutation'}}}
function New-ItemProperty {param($LiteralPath,$Name,$PropertyType,$Value,[switch]$Force) Check ($Name -eq 'DelayedAutoStart') 'Only delayed startup may be created during restore';$script:delayedPresent=$true;$script:delayed=$Value}
function Set-GManagerApplicationIdentityStartup {param($Start,[switch]$Restore) $script:appIdStart=switch($Start){'auto'{2}'delayed-auto'{2}'demand'{3}'disabled'{4}};$script:delayed=if($Start -eq 'delayed-auto'){1}else{0};$script:delayedPresent=$true;return $false}
function Remove-ItemProperty {param($LiteralPath,$Name) Check ($LiteralPath -eq 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc' -and $Name -eq 'DelayedAutoStart') 'Restore only owned AppIDSvc delayed-start value';$script:delayedPresent=$false}
function Start-Service {param($Name)}
function Get-Service {
    param($Name,$ErrorAction)
    $service=[pscustomobject]@{Status='Running'}
    $service|Add-Member -MemberType ScriptMethod -Name WaitForStatus -Value {param($Status,$Timeout)}
    return $service
}
function Get-AppLockerPolicy {
    param([switch]$Local,[switch]$Effective,[switch]$Xml)
    $policy=$script:localPolicy
    if($Effective -and $script:auditEffective){[xml]$policy=$policy.OuterXml;foreach($node in $policy.AppLockerPolicy.RuleCollection){$node.SetAttribute('EnforcementMode','AuditOnly')}}
    if($Xml){return $policy.OuterXml}
    return $policy
}
function Set-AppLockerPolicy {
    param($XmlPolicy)
    $script:policyWrites++
    if($script:failWriteAt -eq $script:policyWrites){throw 'Simulated policy store failure'}
    [xml]$script:localPolicy=Get-Content -Encoding UTF8 -LiteralPath $XmlPolicy -Raw
}
function Test-AppLockerPolicy {
    param($PolicyObject,$Path,$User)
    $type=if([IO.Path]::GetExtension($Path) -eq '.dll'){'Dll'}else{'Exe'}
    $node=$PolicyObject.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='$type']/*[@Action='Deny' and @UserOrGroupSid='$User']")
    $exceptions=@($node.SelectNodes('Exceptions/FilePathCondition')|ForEach-Object {$_.Path})
    return @{PolicyDecision=$(if($Path -in $exceptions){'Allowed'}else{'Denied'})}
}
function Assert-GManagerRecoveryTask {param($StateDirectory)}
function Get-GManagerForeignPolicyStamp {param($Group,[switch]$RejectForeignCsp,[switch]$RejectGroupPolicy) return "test"}
function Confirm-GManagerFinalPolicy {param($Config,$Nonce,[switch]$OtherUser)}
function New-GManagerCollectionCanaries {param($Config,$Prefix) return 'Test.App'}
function Invoke-GManagerEnforcementProbe {
    param($Config,$Nonce)
    $script:probeCalls++
    if($script:probeFails){throw 'Simulated missing physical enforcement'}
}
function Disconnect-GManagerPlayerSessions {param($Sid) $script:disconnected=$Sid}

$transactionRoot=Join-Path ([IO.Path]::GetTempPath()) ('GManager-PolicyContracts-'+[guid]::NewGuid().ToString('N'))
$state=Join-Path $transactionRoot 'state';$install=Join-Path $transactionRoot 'install'
foreach($directory in @($state,(Join-Path $install 'service'),(Join-Path $install 'shell'))){New-Item -ItemType Directory -Path $directory -Force|Out-Null}
$script:appIdStart=3;$script:delayedPresent=$false;$script:delayed=0;$script:policyWrites=0;$script:failWriteAt=-1;$script:probeCalls=0;$script:probeFails=$false;$script:unsafePath=$false;$script:auditEffective=$false;$script:disconnected=$null
$config=@{Client=@{Mode='Production';Version='1.2.3';PlayerSid=$sid;InstallRoot=$install}}
Write-AtomicJson (Join-Path $state 'client.json') $config
Write-AtomicJson (Join-Path $state 'allowed-paths.json') @()
[xml]$script:localPolicy=$foreign
try{
    Reject {& $script:startupImplementation -Start auto} 'SCM failure during installation must not use Registry enforcement fallback'
    $script:appIdStart=2
    Check ([bool](& $script:startupImplementation -Start demand -Restore)) 'Protected service restore records reboot requirement'
    Check ($script:appIdStart -eq 3) 'Protected service restore persists only original startup'
    Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement
    $proof=Get-Content (Join-Path $state 'enforcement-verification.json') -Raw|ConvertFrom-Json
    Check ($proof.verified -and $script:probeCalls -eq 1) 'Transaction requires actual probe before accepting enforcement'
    Check ($script:appIdStart -eq 2) 'Application Identity becomes automatic'
    $journal=Get-Content (Join-Path $state 'policy-journal.json') -Raw|ConvertFrom-Json
    Check ($journal.phase -eq 'Applied' -and $journal.pending.Count -eq 0) 'Policy transaction commits ownership'
    $exeDeny=$script:localPolicy.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']/*[@Action='Deny' and @UserOrGroupSid='$sid']")
    Check (!$exeDeny.OuterXml.Contains('whoami.exe') -and !$exeDeny.OuterXml.Contains('GManager.Client.Service.exe')) 'Probe executable exceptions must be revoked'
    Check (@(Get-ChildItem (Join-Path $install 'service\enforcement-probe') -File).Count -eq 0) 'Canary cleanup'
    Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state
    Check ($script:probeCalls -eq 1) 'Session transitions reuse verified current-boot evidence and revalidate effective policy'
    $unicodeGame='C:\Games\'+[char]0x010d+'game.exe'
    Write-AtomicJson (Join-Path $state 'allowed-paths.json') @('C:\Games\game.exe',$unicodeGame)
    Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state
    $exeDeny=$script:localPolicy.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']/*[@Action='Deny' and @UserOrGroupSid='$sid']")
    Check ($exeDeny.OuterXml.Contains('C:\Games\game.exe')) 'Active policy includes authorized concrete game'
    Check ($exeDeny.OuterXml.Contains($unicodeGame)) 'Windows PowerShell 5.1 reads UTF-8 allow paths without corrupting Unicode'
    Write-AtomicJson (Join-Path $state 'maintenance.json') @{ExpiresAt=[DateTimeOffset]::UtcNow.AddMinutes(5).ToString('o')}
    Invoke-GManagerPolicyTransaction -Action Suspend -StateDirectory $state -VerifyEnforcement
    $exeDeny=$script:localPolicy.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']/*[@Action='Deny' and @UserOrGroupSid='$sid']")
    Check (!$exeDeny.OuterXml.Contains('C:\Games\game.exe')) 'Maintenance keeps player locked; admin rules are unaffected'
    Check ($null -ne $script:localPolicy.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$foreignId']")) 'Maintenance preserves foreign rules'
    Write-AtomicJson (Join-Path $state 'maintenance.json') @{ExpiresAt=[DateTimeOffset]::MinValue.ToString('o')}
    Write-AtomicJson (Join-Path $state 'allowed-paths.json') @()
    Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement

    # Fault after Set-AppLockerPolicy leaves a retryable journal and an explicit failed proof.
    $script:probeFails=$true
    Reject {Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement} 'Failed physical enforcement rejects the whole transaction'
    Check (!(Get-Content (Join-Path $state 'enforcement-verification.json') -Raw|ConvertFrom-Json).verified) 'No success evidence after failed probe'
    Check ($script:disconnected -eq $sid) 'Enforcement failure logs off only the player'
    $script:probeFails=$false
    Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state
    Check ((ConvertTo-GManagerCanonicalRule $script:localPolicy.OuterXml) -eq (ConvertTo-GManagerCanonicalRule $foreign)) 'Uninstall after interrupted probe restores original local policy'
    Check ($script:appIdStart -eq 3) 'Uninstall restores owned AppIDSvc startup change'
    Check (!$script:delayedPresent) 'Uninstall restores absent delayed-start value'
    Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state
    Check ($script:appIdStart -eq 3) 'Repeated uninstall is idempotent'

    # Failures on each side of the two policy writes retain the union of old/pending IDs.
    foreach($offset in @(1,2)){
        Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement
        $script:failWriteAt=$script:policyWrites+$offset
        Reject {Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement} "Write $offset failure must reject installation"
        $script:failWriteAt=-1
        Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state
        Check ((ConvertTo-GManagerCanonicalRule $script:localPolicy.OuterXml) -eq (ConvertTo-GManagerCanonicalRule $foreign)) "Write $offset failure must not lose previous/pending ownership"
    }
    $script:auditEffective=$true
    Reject {Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement} 'Effective AuditOnly refuses installation even when local store accepted rules'
    $script:auditEffective=$false
    Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state
    $script:appIdStart=2;$script:delayedPresent=$true;$script:delayed=1
    Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement
    Check ($script:delayed -eq 0) 'AppIDSvc automatic enforcement removes delayed startup while installed'
    $script:appIdStart=4
    Reject {Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state} 'External service startup changes are not overwritten'
    $script:appIdStart=2
    Invoke-GManagerPolicyTransaction -Action Remove -StateDirectory $state
    Check ($script:appIdStart -eq 2 -and $script:delayed -eq 1) 'Uninstall preserves original delayed-auto startup'
    $script:unsafePath=$true
    Reject {Invoke-GManagerPolicyTransaction -Action Apply -StateDirectory $state -VerifyEnforcement} 'Unsafe paths must fail before policy mutation'
    Check ((ConvertTo-GManagerCanonicalRule $script:localPolicy.OuterXml) -eq (ConvertTo-GManagerCanonicalRule $foreign)) 'Unsafe path failure preserves foreign policy'
    # Exercise normal provider selection and lifecycle through an in-memory store.
    $script:factory=(Get-Command New-GManagerPolicyProvider).ScriptBlock
    $script:cspPresent=$true;$script:psPresent=$false;$script:cspFails=$false
    $script:selections=@()
    function Get-GManagerWindowsCapabilities {
        $data=Capabilities
        $data.CspAvailable=$script:cspPresent;$data.PowerShellAvailable=$script:psPresent
        $data|Add-Member -NotePropertyName Architecture -NotePropertyValue 'X64'
        return $data
    }
    function New-GManagerPolicyProvider($Selected,$StateDirectory,$Config){
        $script:selections+=@($Selected)
        $adapter=& $script:factory 'PowerShell' $StateDirectory $Config
        $adapter|Add-Member -NotePropertyName CommandFiles -NotePropertyValue $true
        if($Selected -eq 'CSP' -and $script:cspFails){
            $adapter|Add-Member -MemberType ScriptMethod -Name Read -Force -Value {param($effective) throw 'Simuliran prekid CSP čitanja.'}
        }
        return $adapter
    }
    function Assert-GManagerDesktopRecovery {param($Config,$StateDirectory)}
    function Get-GManagerStartupInventory {param($Sid) return $script:startupState}
    $script:startupState='početno';$script:unsafePath=$false
    $retryCase=Join-Path $transactionRoot 'retry-after-boot'
    New-Item -ItemType Directory $retryCase|Out-Null
    $group=[guid]::NewGuid().ToString()
    $receipt=@{group=$group;retryAfterBoot=(Capabilities).BootTime;originalStart=$script:appIdStart;originalDelayed=$script:delayed}
    Write-AtomicJson (Join-Path $retryCase 'policy-journal.json') @{group=$group;provider='CSP';phase='Removed';owned=@();pending=@();appIdService=$null}
    Write-AtomicJson (Join-Path $retryCase 'client.json') $config
    Write-AtomicJson (Join-Path $retryCase 'csp-ownership.json') @{Group=$group;Current='<AppLockerPolicy Version="1"/>';Pending=$null}
    Write-AtomicJson (Join-Path $retryCase 'csp-install-rollback.json') $receipt
    $script:psPresent=$true;$script:selections=@()
    Reject {Invoke-GManagerPolicyTransaction Apply $retryCase -VerifyEnforcement} 'Potreban je novi boot pre nastavka'
    Check ($script:selections.Count -eq 0) 'Isti boot ne sme pokrenuti provider'
    $receipt.retryAfterBoot='prethodni boot'
    Write-AtomicJson (Join-Path $retryCase 'csp-install-rollback.json') $receipt
    [xml]$script:localPolicy=$foreign
    Reject {Invoke-GManagerPolicyTransaction Apply $retryCase -VerifyEnforcement} 'Promenjena grupa blokira fallback'
    Check ('PowerShell' -notin $script:selections) 'Sačuvaj konflikt za pregled'
    [xml]$script:localPolicy='<AppLockerPolicy Version="1"/>'
    Invoke-GManagerPolicyTransaction Apply $retryCase -VerifyEnforcement
    $retryProof=Get-Content -Raw (Join-Path $retryCase 'enforcement-verification.json')|ConvertFrom-Json
    Check ($retryProof.verified -and $retryProof.provider -eq 'PowerShell') 'Posle restarta potrebna je nova provera drugog providera'
    $probeCase=Join-Path $transactionRoot 'CspProbe'
    New-Item -ItemType Directory $probeCase|Out-Null
    $run=[guid]::NewGuid()
    $runState=@{runId=$run.ToString();applyRequested=$true;restoring=$false}
    Write-AtomicJson (Join-Path $probeCase 'probe-result.json') $runState
    $writes=$script:policyWrites
    Reject {Invoke-GManagerPolicyTransaction Apply $probeCase -ProbeRunId ([guid]::NewGuid())} 'Zakasneli zahtev prethodne probe mora biti odbijen'
    $runState.restoring=$true
    Write-AtomicJson (Join-Path $probeCase 'probe-result.json') $runState
    Reject {Invoke-GManagerPolicyTransaction Apply $probeCase -ProbeRunId $run} 'Početak vraćanja zatvara probu za nove upise'
    Check ($script:policyWrites -eq $writes -and !(Test-Path (Join-Path $probeCase 'policy-journal.json'))) 'Odbijen zahtev ne menja politiku ni vlasništvo'
    $runState.restoring=$false
    $runState.rollback=$true
    Write-AtomicJson (Join-Path $probeCase 'probe-result.json') $runState
    Reject {Invoke-GManagerPolicyTransaction Apply $probeCase -ProbeRunId $run} 'Completed rollback rejects late Apply'
    Reject {Invoke-GManagerPolicyTransaction Remove $probeCase -ProbeRunId ([guid]::NewGuid())} 'Late Remove cannot affect a new run'
    $runState.restoring=$true
    $runState.rollback=$false
    Write-AtomicJson (Join-Path $probeCase 'probe-result.json') $runState
    Write-AtomicJson (Join-Path $probeCase 'client.json') $config
    $nonce=[guid]::NewGuid().ToString('N')
    Write-AtomicJson (Join-Path $probeCase 'policy-journal.json') @{provider='CSP';phase='Prepared';group=$group;probeNonce=$nonce;appIdService=$null;owned=@();pending=@()}
    Invoke-GManagerPolicyTransaction Remove $probeCase -ProbeRunId $run
    $clean=Get-Content -Raw (Join-Path $probeCase 'policy-journal.json')|ConvertFrom-Json
    Check ($clean.phase -eq 'Removed' -and !$clean.probeNonce -and $script:removed -eq ('GManagerClientProbe-'+$nonce)) 'Prepared cleanup removes the recorded task before committing'
    Check ($script:policyWrites -eq $writes) 'Prepared cleanup without a transport journal performs no policy writes'
    foreach($scenario in @('csp','fallback','absent')){
        $case=Join-Path $transactionRoot $scenario;New-Item -ItemType Directory $case|Out-Null
        Write-AtomicJson (Join-Path $case 'client.json') $config
        Write-AtomicJson (Join-Path $case 'allowed-paths.json') @()
        $script:cspFails=$scenario -eq 'fallback';$script:psPresent=$script:cspFails
        $script:cspPresent=$scenario -ne 'absent';$script:selections=@()
        if($scenario -eq 'absent'){
            Reject {Invoke-GManagerPolicyTransaction Apply $case -VerifyEnforcement} 'No provider cannot produce physical verification'
            continue
        }
        [xml]$script:localPolicy='<AppLockerPolicy Version="1"/>'
        Invoke-GManagerPolicyTransaction Apply $case -VerifyEnforcement
        $proof=Get-Content (Join-Path $case 'enforcement-verification.json') -Raw|ConvertFrom-Json
        $expected=if($script:cspFails){'PowerShell'}else{'CSP'}
        Check ($proof.provider -eq $expected) 'Provider selected after probe'
        if($script:cspFails){
            Check ($script:selections[0] -eq 'CSP' -and $script:selections[-1] -eq 'PowerShell') 'Clean initial CSP failure permits fallback'
        }
        Invoke-GManagerPolicyTransaction Desktop $case
        Check (!$script:localPolicy.SelectSingleNode('/AppLockerPolicy/RuleCollection')) 'Desktop removes only owned rules'
        Check (!(Get-Content (Join-Path $case 'enforcement-verification.json') -Raw|ConvertFrom-Json).verified) 'No lock proof during desktop'
        $script:startupState='promena'
        Invoke-GManagerPolicyTransaction Apply $case -VerifyEnforcement
        Check (Test-Path (Join-Path $case 'startup-review.json')) 'Startup changes survive relock for review'
        if($expected -eq 'CSP'){
            $script:cspFails=$true;$script:psPresent=$true;$script:selections=@()
            Reject {Invoke-GManagerPolicyTransaction Apply $case -VerifyEnforcement} 'Pinned CSP failure rejects station transition'
            Check ('PowerShell' -notin $script:selections) 'Never switch a pinned provider on failure'
            $script:cspFails=$false
        }
        Invoke-GManagerPolicyTransaction Remove $case
        Check ((Get-Content (Join-Path $case 'policy-journal.json') -Raw|ConvertFrom-Json).provider -eq $expected) 'Uninstall retains provider ownership'
        $script:startupState='početno'
    }

    $basicCase=Join-Path $transactionRoot 'Client'
    New-Item -ItemType Directory $basicCase|Out-Null
    $basicConfig=@{Client=$config.Client;Restrictions=@{Mode='Basic'}}
    Write-AtomicJson (Join-Path $basicCase 'client.json') $basicConfig
    $script:cspPresent=$false;$script:psPresent=$false;$script:selections=@()
    Invoke-GManagerPolicyTransaction Apply $basicCase -VerifyEnforcement
    Invoke-GManagerPolicyTransaction Suspend $basicCase -VerifyEnforcement
    Check ($script:selections.Count -eq 0 -and !(Test-Path (Join-Path $basicCase 'policy-journal.json'))) 'Basic does not require or select an AppLocker provider'

    function Assert-GManagerStrictPlatform {param($Capabilities,$Config)}
    Reject {Invoke-GManagerPolicyTransaction EnableStrict $basicCase} 'Explicit activation without a completed physical qualification is rejected'
    Check ($script:selections.Count -eq 0 -and !(Test-Path (Join-Path $basicCase 'policy-journal.json'))) 'Missing qualification leaves the Windows stores untouched'
    $basicConfig.Restrictions.Mode='StrictCsp'
    Write-AtomicJson (Join-Path $basicCase 'client.json') $basicConfig
    Reject {Invoke-GManagerPolicyTransaction Apply $basicCase -VerifyEnforcement} 'Strict config alone cannot bootstrap a CSP policy'
    Check ($script:selections.Count -eq 0) 'Strict has no fallback provider'

    $basicConfig.Restrictions.Mode='Basic'
    Write-AtomicJson (Join-Path $basicCase 'client.json') $basicConfig
    Write-AtomicJson (Join-Path $basicCase 'policy-journal.json') @{provider='CSP';phase='Applying';restrictionMode='StrictCsp'}
    Reject {Invoke-GManagerPolicyTransaction Apply $basicCase -VerifyEnforcement} 'Interrupted strict enablement requires rollback before Basic resumes'

    [IO.File]::Delete((Join-Path $basicCase 'policy-journal.json'))
    $admin='S-1-5-21-1-2-3-500'
    $basicConfig.Client.VerificationSid=$admin
    $basicConfig.Package=@{SigningThumbprint='test-publisher'}
    Write-AtomicJson (Join-Path $basicCase 'client.json') $basicConfig
    $release=Join-Path $install 'release.json'
    Write-AtomicJson $release @{version=$basicConfig.Client.Version}
    $physical=@{id=8004;sid=$sid;recordId=101}
    Write-AtomicJson (Join-Path $probeCase 'probe-result.json') @{
        collection='Exe';testPassed=$true;rollback=$true;restoring=$false;restartRequired=$false;version=$basicConfig.Client.Version
        signingThumbprint=$basicConfig.Package.SigningThumbprint;releaseSha256=(Get-FileHash $release).Hash;runId=$run.ToString()
        evidence=@{enforced=$true;runId=$run.ToString();windows=@{edition='Core';build=19045;revision=4046}
            beforePlayer=@{result=0};beforeAdmin=@{result=0};activeAdmin=@{result=0;sid=$admin}
            activePlayer=@{result=42;sid=$sid;event=$physical}}
    }
    $script:eventPresent=$true
    function Confirm-GManagerFinalPolicy {
        param($Config,$Nonce,[switch]$OtherUser,[string]$RuleId)
        if($RuleId -and $script:eventPresent){return @{id=8004;sid=$Config.Client.PlayerSid;recordId=102;ruleId=$RuleId}}
    }
    $script:cspPresent=$true;$script:selections=@()
    [xml]$script:localPolicy='<AppLockerPolicy Version="1"/>'
    Invoke-GManagerPolicyTransaction EnableStrict $basicCase
    $receipt=Get-Content -Raw (Join-Path $basicCase 'strict-acceptance.json')|ConvertFrom-Json
    Check ($receipt.provider -eq 'CSP' -and $receipt.probeRun -eq $run.ToString() -and $receipt.blockEvent.recordId -eq 102) 'Strict activation binds qualification and final event to the owned group'
    Check ('PowerShell' -notin $script:selections) 'Strict activation chooses CSP only'
    $basicConfig.Restrictions.Mode='StrictCsp'
    Write-AtomicJson (Join-Path $basicCase 'client.json') $basicConfig
    $script:eventPresent=$false
    Reject {Invoke-GManagerPolicyTransaction Apply $basicCase} 'Successful CSP reads and writes cannot replace the fresh block event'
    Check (!(Get-Content -Raw (Join-Path $basicCase 'enforcement-verification.json')|ConvertFrom-Json).verified) 'Loss of enforcement proof clears verification'
    Invoke-GManagerPolicyTransaction Remove $basicCase
    Check (!$script:localPolicy.DocumentElement.HasChildNodes) 'Removal succeeds even after runtime verification fails'
}finally{
    $resolved=[IO.Path]::GetFullPath($transactionRoot)
    if(!$resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()),[StringComparison]::OrdinalIgnoreCase) -or (Split-Path $resolved -Leaf) -notlike 'GManager-PolicyContracts-*'){throw 'Unsafe transaction test cleanup'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
