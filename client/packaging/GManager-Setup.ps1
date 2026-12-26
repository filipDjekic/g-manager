param(
    [string]$PackageDirectory=$PSScriptRoot,
    [string]$BackendUrl,
    [string]$PolicySigningPublicKey,
    [string]$PolicySigningKeyId,
    [string]$SigningSubject,
    [string]$SigningThumbprint,
    [string]$PlayerAccount,
    [string]$MaintenanceAccount,
    [string]$LocalCaCertificate,
    [string]$ExpectedCaSha256,
    [Security.SecureString]$EnrollmentToken,
    [guid]$ExpectedStationId,
    [string]$ExpectedLanIPv4,
    [switch]$ConfirmLocalHosts,
    [switch]$ConfirmLocalCaTrust,
    [switch]$InteractiveWizard
)
$ErrorActionPreference='Stop'
if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Pokrenite GManager-Setup.cmd kroz Run as administrator iz zasebnog Windows administratorskog naloga.'}
Write-Host 'G-MANAGER · Welcome / System Check'
Write-Host 'Pripremite odobrene javne deployment podatke. Lozinke i privatni ključevi se ne unose u paket.'
if(!$SigningSubject){$SigningSubject=Read-Host 'Očekivani code-signing subject izdavača'}
if(!$SigningThumbprint){$SigningThumbprint=Read-Host 'Očekivani code-signing thumbprint izdavača'}
$SigningThumbprint=$SigningThumbprint.Replace(' ','').Trim()
if(!$SigningSubject -or $SigningThumbprint -notmatch '^[a-fA-F0-9]{40}$'){throw 'Unesite odobreni subject i SHA-1 thumbprint code-signing sertifikata.'}
$bootstrap=Get-AuthenticodeSignature -LiteralPath (Join-Path $PSScriptRoot 'client-management.ps1')
if($bootstrap.Status -ne 'Valid' -or $bootstrap.SignerCertificate.Subject -cne $SigningSubject -or $bootstrap.SignerCertificate.Thumbprint -ine $SigningThumbprint){throw 'Installer modul nema očekivani potpis izdavača.'}
. (Join-Path $PSScriptRoot 'client-management.ps1')
Assert-Administrator
$mutex=[Threading.Mutex]::new($false,'Global\GManager.Client.Deployment')
if(!(Enter-ClientMutex $mutex)){throw 'Instalacija ili ažuriranje je već u toku.'}
$certificate=$null
$setupTrustStarted=$false
$setupCommitted=$false
try {
    if(Get-ScheduledTask -TaskName GManagerCspProbeRollback -ErrorAction SilentlyContinue){throw 'Prvo završite rollback nezavisne CSP probe.'}
    $probeReport=Join-Path (Split-Path $script:ClientState -Parent) 'CspProbe\probe-result.json'
    if(Test-Path -LiteralPath $probeReport){
        $probe=Get-Content -Raw -Encoding UTF8 -LiteralPath $probeReport|ConvertFrom-Json
        if($probe.restoring -or ($probe.applyRequested -and !$probe.rollback)){throw 'Nezavisna CSP proba nema potvrđen rollback.'}
    }
    $uninstallPath=Join-Path $script:ClientState 'uninstall.json'
    if((Test-Path -LiteralPath $uninstallPath) -and (Get-Content -Raw -Encoding UTF8 -LiteralPath $uninstallPath|ConvertFrom-Json).phase -ne 'Complete'){throw 'Prvo završite započetu deinstalaciju iz recovery direktorijuma.'}
    if(!(Test-Path -LiteralPath (Join-Path $script:ClientState 'client.json')) -and (Get-Service GManagerClient -ErrorAction SilentlyContinue)){
        throw 'Zatečena je legacy instalacija bez originalnog policy journal-a. Administrator prvo mora vratiti prethodne lokalne AppLocker/Chrome/NTFS postavke iz sopstvene rezervne kopije; identitet.dpapi sačuvajte. Installer neće nagađati originalnu Windows politiku.'
    }
    # Load only the capability module covered by the expected publisher signature.
    $capabilityModule=Join-Path $PackageDirectory 'service\windows-enforcement.ps1'
    Assert-Signature $capabilityModule $SigningSubject $SigningThumbprint
    . $capabilityModule
    $capabilities=Get-GManagerWindowsCapabilities -Basic
    Write-Host "Windows $($capabilities.WindowsVersion), $($capabilities.Edition), $($capabilities.Architecture), build $($capabilities.Build).$($capabilities.Revision)."
    Assert-GManagerWindowsCapabilities $capabilities -Basic
    if(!$PlayerAccount){$PlayerAccount=Read-Host 'Postojeći standardni lokalni Windows nalog igrača'}
    $player=Get-LocalUser -Name $PlayerAccount
    if(!$player.Enabled){throw 'Windows nalog igrača mora biti aktivan.'}
    $admins=Get-LocalGroupMember -SID 'S-1-5-32-544'
    if($player.SID.Value -in @($admins.SID.Value)){throw 'Nalog igrača ne sme biti lokalni administrator.'}
    if([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq $player.SID.Value){throw 'Instalaciju pokrenite iz zasebnog administratorskog naloga.'}
    $maintenanceSid=$null
    if($MaintenanceAccount){
        $maintenance=Get-LocalUser -Name $MaintenanceAccount
        $maintenanceSid=$maintenance.SID.Value
        if($maintenanceSid -eq $player.SID.Value -or $maintenanceSid.EndsWith('-500') -or $maintenanceSid -notin @($admins.SID.Value) -or
           $maintenanceSid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -or $maintenance.Enabled){
            throw 'Za održavanje izaberite zaseban, onemogućen lokalni administratorski nalog. Instalaciju pokrenite iz drugog naloga.'
        }
    }
    Write-Host 'G-MANAGER · Server Configuration'
    if(!$InteractiveWizard){
        if(!$PolicySigningPublicKey){$PolicySigningPublicKey=Read-Host 'Odobreni javni Ed25519 policy ključ (Base64)'}
        if(!$PolicySigningKeyId){$PolicySigningKeyId=Read-Host 'Policy signing key ID'}
        if(!$PolicySigningKeyId -or ([Convert]::FromBase64String($PolicySigningPublicKey)).Length -ne 44){
            throw 'Unesite policy key ID i javni Ed25519 X.509/SPKI ključ.'
        }
    }
    $PackageDirectory=(Resolve-Path -LiteralPath $PackageDirectory).Path
    $manifest=Assert-Package $PackageDirectory $SigningSubject $SigningThumbprint
    Assert-ReleaseCompatibility $manifest $capabilities.Build
    $existingConfigPath=Join-Path $script:ClientState 'client.json'
    if(Test-Path -LiteralPath $existingConfigPath){
        $installedConfig=Read-ClientConfig
        if($installedConfig.Package.SigningThumbprint -ine $SigningThumbprint){
            $uninstallPath=Join-Path $script:ClientState 'uninstall.json'
            if((Get-Service GManagerClient -ErrorAction SilentlyContinue) -or !(Test-Path -LiteralPath $uninstallPath) -or (Get-Content -Encoding UTF8 -LiteralPath $uninstallPath -Raw|ConvertFrom-Json).phase -ne 'Complete'){throw 'Promena signing sertifikata zahteva uninstall bez -PurgeData, zatim instalaciju novog pouzdanog izdanja. Identitet ostaje sačuvan.'}
        }
    }
    $architecture=(Get-CimInstance Win32_Processor|Select-Object -First 1).Architecture
    $runtimes=@{0='win-x86';9='win-x64';12='win-arm64'}
    if(!$capabilities.NativeProcess -or $manifest.runtime -ne $runtimes[[int]$architecture]){throw 'Potrebni su Windows PowerShell i paket koji odgovaraju arhitekturi Windows-a.'}
    New-ProtectedDirectory (Split-Path $script:ClientState -Parent)
    New-ProtectedDirectory $script:ClientState
    Write-AtomicJson (Join-Path $script:ClientState 'windows-capabilities.json') $capabilities
    Write-Operation 'INSTALL_BEGIN' 'LOCAL_ADMIN'
    if(!$BackendUrl){$BackendUrl=Read-Host 'HTTPS adresa G-Manager servera'}
    $backend=Assert-SetupOrigin $BackendUrl
    Resolve-ClientTransaction
    # Recover trust changes from an interrupted Setup before opening a new transaction.
    Complete-SetupTrust
    Remove-PendingSetupTrust
    $setupTrustStarted=$true
    $hasIdentity=Test-Path -LiteralPath (Join-Path $script:ClientState 'identity.dpapi')
    if($InteractiveWizard){
        if($ExpectedStationId -eq [guid]::Empty){throw 'Unesite ID očekivane stanice sa servera.'}
        if(!$hasIdentity -and (!$EnrollmentToken -or !$EnrollmentToken.Length)){throw 'Unesite jednokratni enrollment kod.'}
        $network=Get-SetupNetworkPlan $backend $ExpectedLanIPv4 -AllowHostsFallback:$ConfirmLocalHosts
        if($network.AddHosts){Register-SetupHosts $network.Target}
    }
    if($LocalCaCertificate){
        $ca=Get-LocalCaCertificate $LocalCaCertificate $ExpectedCaSha256
        $certificate=$ca.Certificate
        if($InteractiveWizard -and !$ConfirmLocalCaTrust){throw 'Administratorska potvrda CA poverenja nije data.'}
        $ownedCaPath=Join-Path $script:ClientState 'installed-ca.json'
        if(Test-Path -LiteralPath $ownedCaPath){$ownedCa=Get-Content -Encoding UTF8 -LiteralPath $ownedCaPath -Raw|ConvertFrom-Json;if($ownedCa.phase -ne 'Removed' -and $ownedCa.thumbprint -ine $certificate.Thumbprint){throw 'Rotacija lokalnog CA zahteva prethodnu deinstalaciju bez brisanja identiteta, pa novu instalaciju.'}}
        if(!(Test-Path -LiteralPath "Cert:\LocalMachine\Root\$($certificate.Thumbprint)")){
            if(!$InteractiveWizard){
                $confirmation=Read-Host "Uvoz CA '$($certificate.Subject)' omogućava poverenje svim sertifikatima koje izdaje. Za potvrdu unesite SHA-256 $($ca.Sha256)"
                if($confirmation.Replace(':','') -ine $ca.Sha256){throw 'Administratorska potvrda uvoza CA nije data.'}
            }
            $store=[Security.Cryptography.X509Certificates.X509Store]::new('Root','LocalMachine')
            try{
                $store.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
                if(!$store.Certificates.Find('FindByThumbprint',$certificate.Thumbprint,$false).Count){
                    Write-AtomicJson $ownedCaPath @{thumbprint=$certificate.Thumbprint;sha256=$ca.Sha256;phase='Pending'}
                    $store.Add($certificate)
                    Write-Operation 'LOCAL_CA_ADDED' $ca.Sha256
                }
            }finally{$store.Dispose()}
        }
    }
    if($InteractiveWizard){
        $serverRelease=Get-SetupServer $backend $SigningSubject $SigningThumbprint
        if($PolicySigningKeyId -and ($PolicySigningKeyId -cne $serverRelease.policySigningKeyId -or
            $PolicySigningPublicKey -cne $serverRelease.policySigningPublicKey)){throw 'Policy ključ servera je promenjen od provere.'}
        $PolicySigningKeyId=$serverRelease.policySigningKeyId
        $PolicySigningPublicKey=$serverRelease.policySigningPublicKey
    }else{[void](Get-HttpsJson ([uri]::new($backend,'api/v1/stations/client-package').AbsoluteUri))}
    Write-Host 'HTTPS provera servera je uspešna.'
    Trust-PackagePublisher $PackageDirectory $SigningSubject $SigningThumbprint
    $config=@{Client=@{Mode='Production';Version=$manifest.version;PlayerSid=$player.SID.Value;VerificationSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;InstallRoot=$script:ClientRoot};Backend=@{BaseUrl=$backend.AbsoluteUri};Policy=@{SigningKeyId=$PolicySigningKeyId;SigningPublicKey=$PolicySigningPublicKey};Package=@{SigningSubject=$SigningSubject;SigningThumbprint=$SigningThumbprint};Logging=@{LogLevel=@{Default='Warning'}}}
    $policyJournalPath=Join-Path $script:ClientState 'policy-journal.json'
    $policyJournal=if(Test-Path -LiteralPath $policyJournalPath){Get-Content -LiteralPath $policyJournalPath -Raw -Encoding UTF8|ConvertFrom-Json}
    $hasOwnedPolicy=$policyJournal -and $policyJournal.phase -ne 'Removed'
    if(Test-Path -LiteralPath (Join-Path $script:ClientState 'client.json')){
        $previous=Read-ClientConfig
        if($previous.PSObject.Properties['Restrictions']){$config.Restrictions=$previous.Restrictions}
        if($hasOwnedPolicy -and (Get-GManagerRestrictionMode $previous) -eq 'StrictCsp'){$config.Client.VerificationSid=$previous.Client.VerificationSid}
        if($previous.Client.PlayerSid -ne $player.SID.Value -or $previous.Backend.BaseUrl -ne $backend.AbsoluteUri){throw 'Promena naloga ili servera zahteva zasebnu administratorsku migraciju identiteta.'}
        if($previous.Client.PSObject.Properties.Name -contains 'MaintenanceSid' -and $previous.Client.MaintenanceSid){
            if($maintenanceSid -and $maintenanceSid -ne $previous.Client.MaintenanceSid){throw 'Promena namenskog naloga zahteva završetak održavanja i migraciju iz lokalnog administratorskog naloga.'}
            $maintenanceSid=$previous.Client.MaintenanceSid
        }
    }
    if(!$hasOwnedPolicy){
        if(!$config.ContainsKey('Restrictions') -or !$config.Restrictions){$config.Restrictions=[pscustomobject]@{}}
        $config.Restrictions|Add-Member -NotePropertyName Mode -NotePropertyValue 'Basic' -Force
    }
    if($maintenanceSid){$config.Client.MaintenanceSid=$maintenanceSid}
    $existingRecovery=Test-Path -LiteralPath (Join-Path $script:ClientState 'recovery\gmanagerctl.ps1')
    if(!$existingRecovery){Save-RecoveryTools $PackageDirectory $SigningSubject $SigningThumbprint}
    Write-Host 'G-MANAGER · Installation'
    Install-ClientFiles $PackageDirectory $config -Setup
    if($existingRecovery){Save-RecoveryTools $script:ClientRoot $SigningSubject $SigningThumbprint}
    if(!(Get-Service GManagerClient -ErrorAction SilentlyContinue)){
        New-Service -Name GManagerClient -BinaryPathName ('"'+(Join-Path $script:ClientRoot 'service\GManager.Client.Service.exe')+'"') -StartupType Automatic -DisplayName 'G-Manager Gaming Client'|Out-Null
    }
    # The system policy broker runs as SYSTEM. Games are launched only by the standard-account Shell.
    Invoke-Native 'sc.exe' @('config','GManagerClient','obj=','LocalSystem','start=','auto')
    Set-ClientServiceRecovery
    Invoke-Native 'sc.exe' @('sdset','GManagerClient','D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;BU)')
    Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
    Invoke-Policy 'Apply'
    if(!$hasIdentity){
        Write-Host 'G-MANAGER · Station Enrollment'
        $secret=$EnrollmentToken;if(!$secret){$secret=Read-Host 'Jednokratni enrollment token' -AsSecureString}
        $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
        try{
            $enrollArguments='--enroll-stdin'
            if($ExpectedStationId -ne [guid]::Empty){$enrollArguments+=' '+$ExpectedStationId.ToString('D')}
            $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $script:ClientRoot 'service\GManager.Client.Service.exe'),$enrollArguments);$info.UseShellExecute=$false;$info.CreateNoWindow=$true;$info.RedirectStandardInput=$true
            $process=[Diagnostics.Process]::Start($info)
            try{
                $process.StandardInput.WriteLine([Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr))
                $process.StandardInput.Close()
                if(!$process.WaitForExit(30000)){$process.Kill();throw 'Enrollment nije završen na vreme.'}
                if($process.ExitCode -eq 5){throw 'Enrollment token pripada drugoj stanici.'}
                if($process.ExitCode -ne 0){throw 'Enrollment nije uspeo. Proverite server, ID stanice i token.'}
            }finally{$process.Dispose()}
        }finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr);if(!$EnrollmentToken){$secret.Dispose()}}
    }else{Write-Host 'Zadržan je postojeći DPAPI identitet stanice.'}
    $shellAction=New-ScheduledTaskAction -Execute (Join-Path $script:ClientRoot 'shell\GManager.Client.Shell.exe')
    $shellTrigger=New-ScheduledTaskTrigger -AtLogOn -User "$env:COMPUTERNAME\$PlayerAccount"
    $shellPrincipal=New-ScheduledTaskPrincipal -UserId $player.SID.Value -LogonType Interactive -RunLevel Limited
    $shellSettings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName 'GManagerClientShell' -Action $shellAction -Trigger $shellTrigger -Principal $shellPrincipal -Settings $shellSettings -Force|Out-Null
    $updateAction=New-ScheduledTaskAction -Execute $script:PowerShell -Argument "-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File `"$(Join-Path $script:ClientState 'recovery\update-client.ps1')`" -Automatic"
    $updateTrigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskName 'GManagerClientUpdate' -Action $updateAction -Trigger $updateTrigger -User SYSTEM -RunLevel Highest -Force|Out-Null
    Start-ClientService
    Write-Host 'G-MANAGER · Verification'
    $heartbeat=Assert-Healthy -RequireConnected -RequireInstallationHeartbeat -ExpectedStationId $ExpectedStationId
    Assert-InstalledClientTasks $player.SID.Value
    Write-Host "Backend je prihvatio heartbeat stanice $($heartbeat.stationId) (identitet $($heartbeat.identityId)). Windows servis, Shell zadatak, recovery zadatak i lokalna zaštita su potvrđeni."
    Write-AtomicJson (Join-Path $script:ClientState 'update-status.json') @{status='CURRENT';timestamp=[DateTimeOffset]::UtcNow.ToString('o')}
    $journalPath=Join-Path $script:ClientState 'deployment.json'
    $journal=Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw | ConvertFrom-Json
    $journal.phase='Complete'
    $journal | Add-Member -NotePropertyName setupTrustPending -NotePropertyValue $true -Force
    Write-AtomicJson $journalPath $journal
    $setupCommitted=$true
    Complete-SetupTrust
    Write-Operation 'INSTALL_COMPLETE' $manifest.version
    Start-ScheduledTask -TaskName 'GManagerClientShell' -ErrorAction SilentlyContinue
    Write-Host "G-MANAGER · Finish. Instalacija je završena. Za upravljanje: `"$script:ClientRoot\gmanagerctl.cmd`" status"
}catch{
    $failure=$_
    try{if(Test-Path -LiteralPath $script:ClientState){Write-Operation 'INSTALL_FAILED' $failure.Exception.GetType().Name}}
    catch{Write-Host 'Zaštićeni zapis greške trenutno nije dostupan.'}
    if(!$setupCommitted){Write-Host 'Provera i oporavak prethodnog stanja instalacije…'}
    if(Test-Path -LiteralPath (Join-Path $script:ClientState 'deployment.json')){
        try{Resolve-ClientTransaction}catch{throw "Instalacija nije uspela ($($failure.Exception.Message)). Rollback čeka oporavak ($($_.Exception.Message)). Sačuvajte dnevnik i poverenje izdavača za recovery."}
    }
    if($setupTrustStarted -and !$setupCommitted){
        try{Remove-PendingSetupTrust}
        catch{throw "Instalacija nije uspela ($($failure.Exception.Message)). Uklanjanje nepotvrđenih Windows izmena čeka oporavak ($($_.Exception.Message))."}
    }
    throw $failure
}finally{if($certificate){$certificate.Dispose()};$mutex.ReleaseMutex();$mutex.Dispose()}
