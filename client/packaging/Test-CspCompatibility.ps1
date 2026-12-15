param([string]$PlayerAccount,[string]$SigningThumbprint,[switch]$Rollback)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'client-management.ps1')
Assert-Administrator
$script:ClientState=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GManager\CspProbe'
$staging=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GManager CSP Probe'
$taskName='GManagerCspProbeRollback'
$report=Join-Path $script:ClientState 'probe-result.json'
function Restore-Probe {
    $journalPath=Join-Path $script:ClientState 'policy-journal.json'
    $before=Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw|ConvertFrom-Json
    if($before.provider -ne 'CSP' -or !([guid]::Parse($before.group) -ne [guid]::Empty)){throw 'Vlasništvo probne CSP grupe nije potvrđeno.'}
    Invoke-Policy Remove
    $journal=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'policy-journal.json') -Raw|ConvertFrom-Json
    if($journal.provider -ne 'CSP' -or $journal.phase -ne 'Removed'){throw 'Uklanjanje probne grupe nije potvrđeno.'}
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
}
# Serialize setup, repair, uninstall and the VM watchdog. A reboot releases the mutex.
$deployment=[Threading.Mutex]::new($false,'Global\GManager.Client.Deployment')
$held=Enter-ClientMutex $deployment 900000
if(!$held){$deployment.Dispose();throw 'Druga operacija nad instalacijom je aktivna.'}
try{
if($Rollback){
    if(!(Test-Path -LiteralPath (Join-Path $script:ClientState 'policy-journal.json'))){
        Remove-OwnedPublisher
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Output 'Proba je prekinuta pre pokušaja upisa politike.'
        return
    }
    Restore-Probe
    if(Test-Path -LiteralPath $report){$result=Get-Content -Raw -Encoding UTF8 -LiteralPath $report|ConvertFrom-Json;$result.rollback=$true;Write-AtomicJson $report $result}
    Remove-OwnedPublisher
    Write-Output 'Potvrđeno je uklanjanje probne politike.'
    return
}
if(Get-Service GManagerClient -ErrorAction SilentlyContinue){throw 'Za nezavisnu probu potreban je testni računar bez instaliranog produkcionog Client-a.'}
if(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue){throw 'Prethodna proba čeka oporavak. Pokrenite -Rollback.'}
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$user=Get-LocalUser -Name $PlayerAccount
if(!$user.Enabled -or $user.SID.Value -eq $identity.User.Value -or $user.SID.Value -in @((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)){throw 'Izaberite aktivan standardni lokalni nalog za probu.'}
$signature=Get-AuthenticodeSignature -LiteralPath $PSCommandPath
if($signature.Status -ne 'Valid' -or $SigningThumbprint -notmatch '^[0-9a-fA-F]{40}$' -or $signature.SignerCertificate.Thumbprint -ine $SigningThumbprint){throw 'Potpis probne skripte ne odgovara odobrenom izdavaču.'}
$subject=$signature.SignerCertificate.Subject
$manifest=Assert-Package $PSScriptRoot $subject $SigningThumbprint
. (Join-Path $PSScriptRoot 'service\windows-enforcement.ps1')
if(Test-Path -LiteralPath $staging){
    Assert-GManagerProtectedPath $staging -Directory
    foreach($entry in Get-ChildItem -LiteralPath $staging -Recurse -Force){Assert-GManagerProtectedPath $entry.FullName}
    [void](Assert-Package $staging $subject $SigningThumbprint)
    if((Get-FileHash (Join-Path $staging 'release.json')).Hash -ne (Get-FileHash (Join-Path $PSScriptRoot 'release.json')).Hash){throw 'Sačuvani probni paket pripada drugom izdanju.'}
}else{
    New-ProtectedDirectory $staging -Readable
    Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination $staging -Recurse
    [void](Assert-Package $staging $subject $SigningThumbprint)
}

# Never schedule SYSTEM against an existing user-writable tree.
$parent=Split-Path $script:ClientState -Parent
if(!(Test-Path -LiteralPath $parent)){New-ProtectedDirectory $parent}
Assert-GManagerProtectedPath $parent -Directory
if(!(Test-Path -LiteralPath $script:ClientState)){New-ProtectedDirectory $script:ClientState}
Assert-GManagerProtectedPath $script:ClientState -Directory
foreach($item in Get-ChildItem -LiteralPath $script:ClientState -Force -Recurse){Assert-GManagerProtectedPath $item.FullName}
$probeConfig=@{Client=@{Mode='Production';Version=$manifest.version;InstallRoot=$staging;PlayerSid=$user.SID.Value;VerificationSid=$identity.User.Value}}
Write-AtomicJson (Join-Path $script:ClientState 'client.json') $probeConfig
Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
Save-RecoveryTools $staging $subject $SigningThumbprint
$arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+(Join-Path $staging 'Test-CspCompatibility.ps1')+'" -Rollback'
$action=New-ScheduledTaskAction -Execute $script:PowerShell -Argument $arguments
$trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(15) -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
try{
    Trust-PackagePublisher $staging $subject $SigningThumbprint
    Register-ScheduledTask -TaskName $taskName -User SYSTEM -RunLevel Highest -Action $action -Trigger @($trigger,(New-ScheduledTaskTrigger -AtStartup)) -Settings $settings|Out-Null
    Invoke-Policy Apply
    $proof=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'enforcement-verification.json') -Raw|ConvertFrom-Json
    if(!$proof.verified -or $proof.provider -ne 'CSP'){throw 'Nema stvarnog dokaza CSP zaštite.'}
    Write-AtomicJson $report @{verified=$true;rollback=$false;evidence=$proof}
} catch {
    Write-AtomicJson $report @{verified=$false;rollback=$false;reason=$_.Exception.Message}
    throw
} finally {
    $attempted=Test-Path -LiteralPath (Join-Path $script:ClientState 'policy-journal.json')
    if($attempted){Restore-Probe}
    else{Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue}
    if(Test-Path -LiteralPath $report){
        $result=Get-Content -Encoding UTF8 -LiteralPath $report -Raw|ConvertFrom-Json
        $result.rollback=$attempted;Write-AtomicJson $report $result
    }
    Remove-OwnedPublisher
}
Write-Output "Proba je završena. Rezultat i potvrda vraćanja su u $report."
}finally{$deployment.ReleaseMutex();$deployment.Dispose()}
