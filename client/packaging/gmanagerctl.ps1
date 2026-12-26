param(
    [ValidateSet('status','manage','exit','maintenance','update','repair','restart','uninstall','diagnostics','watchdog','station-shell','strict')][string]$Command='status',
    [ValidateSet('enable','disable')][string]$Action,
    [ValidateRange(1,60)][int]$Minutes=15,
    [switch]$Recovery,
    [switch]$PurgeData,
    [string]$PurgeConfirmation,
    [switch]$PrototypeValidated,
    [ValidateSet('Shell','TaskManager','CommandPrompt','RegistryTools')][string[]]$ShellFeatures=@('Shell','TaskManager','CommandPrompt','RegistryTools')
)
. (Join-Path $PSScriptRoot 'client-management.ps1')
try {
    if($Command -eq 'status'){
        try{$status=Invoke-ClientPipe 'status';$labels=@('Zaključano','Prijava','Aktivna sesija','Offline','Održavanje','Administratorska prijava','Administratorska sesija');[pscustomobject]@{Stanje=$labels[[int]$status.State.Mode];Poruka=$status.State.Heading;Veza=$status.State.Connectivity}|Format-List}
        catch{$service=Get-Service GManagerClient -ErrorAction SilentlyContinue;if($service){Write-Output "Lokalni servis nije dostupan. Windows servis: $($service.Status). Administrator može pokrenuti repair -Recovery."}else{Write-Output 'G-Manager Windows servis nije instaliran.'}}
        return
    }
    if($Command -eq 'diagnostics'){
        Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"|Select-Object Name,State,StartMode,ExitCode|Format-List
        Get-ScheduledTask -TaskName 'GManagerClient*' -ErrorAction SilentlyContinue|Select-Object TaskName,State|Format-Table
        Get-Service AppIDSvc -ErrorAction SilentlyContinue|Select-Object Name,Status,StartType|Format-List
        foreach ($file in @('station-shell.json','health.json')) {
            $path=Join-Path $script:ClientState $file
            if(Test-Path -LiteralPath $path -ErrorAction SilentlyContinue){
                try{
                    $record=Get-Content -Encoding UTF8 -Raw -LiteralPath $path|ConvertFrom-Json
                    if($file -eq 'station-shell.json'){$record|Select-Object phase,sid|Format-List}
                    elseif($record.PSObject.Properties.Name -contains 'shell'){
                        $record|Select-Object timestamp,servicePid,operationalMode,lockedVerified,errorCode,
                            @{n='recovery';e={$_.recovery|ConvertTo-Json -Compress}},
                            @{n='ipc';e={$_.ipc|ConvertTo-Json -Compress}},
                            @{n='processSupervisor';e={$_.processSupervisor|ConvertTo-Json -Compress}},
                            @{n='shell';e={$_.shell|ConvertTo-Json -Compress}}|Format-List
                    }
                }catch{Write-Output 'Shell diagnostics unavailable.'}
            }
        }
        Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'|Select-Object EditionID,CurrentBuildNumber,UBR|Format-List
        foreach($name in @('windows-capabilities.json','enforcement-verification.json')){
            $path=Join-Path $script:ClientState $name
            if(Test-Path -LiteralPath $path -ErrorAction SilentlyContinue){try{Get-Content -Encoding UTF8 -LiteralPath $path -Raw -ErrorAction Stop|Write-Output}catch{Write-Output 'Za enforcement dijagnostiku koristite zaseban administratorski nalog.'}}
        }
        $ownership=Join-Path $script:ClientState 'policy-journal.json'
        if(Test-Path -LiteralPath $ownership -ErrorAction SilentlyContinue){
            Get-Content -Encoding UTF8 -LiteralPath $ownership -Raw|ConvertFrom-Json|Select-Object provider,group,phase,serviceRestoreNeedsReboot|Format-List
        }
        if(Test-Path -LiteralPath (Join-Path $script:ClientState 'startup-review.json') -ErrorAction SilentlyContinue){Write-Output 'Promenjene su korisničke postavke prijave. Potreban je pregled pre sledeće sesije.'}
        try{[void](Invoke-ClientPipe 'status');Write-Output 'Lokalna komunikacija: dostupna'}catch{Write-Output 'Lokalna komunikacija: nije dostupna'}
        return
    }
    Assert-Administrator
    if($Command -eq 'manage'){& (Join-Path $PSScriptRoot 'GManager-Management.ps1');return}
    if($Command -eq 'update'){& (Join-Path $PSScriptRoot 'update-client.ps1');return}
    if($Command -eq 'uninstall'){& (Join-Path $PSScriptRoot 'uninstall-service.ps1') -PurgeData:$PurgeData -PurgeConfirmation $PurgeConfirmation;return}
    $mutex=[Threading.Mutex]::new($false,'Global\GManager.Client.Deployment')
    if(!(Enter-ClientMutex $mutex)){if($Command -eq 'watchdog'){return};throw 'Druga administratorska operacija je u toku.'}
    try{
        $uninstall=Join-Path $script:ClientState 'uninstall.json'
        if($Command -eq 'watchdog' -and (Test-Path -LiteralPath $uninstall) -and
            (Get-Content -Encoding UTF8 -LiteralPath $uninstall -Raw|ConvertFrom-Json).phase -in @('Restoring','PolicyRemoved')){
            & (Join-Path $PSScriptRoot 'uninstall-service.ps1') -Resume;return
        }
        if($Command -eq 'watchdog'){
            # The deployment journal is written before client.json on first install.
            Resolve-ClientTransaction
            Complete-SetupTrust
            Remove-PendingSetupTrust
            if(!(Test-Path -LiteralPath (Join-Path $script:ClientState 'client.json')) -and !(Get-Service GManagerClient -ErrorAction SilentlyContinue)){return}
        }
        if($Command -eq 'station-shell' -and $Action -eq 'disable' -and $Recovery){
            $journalPath=Join-Path $script:ClientState 'station-shell.json'
            if(!(Test-Path -LiteralPath $journalPath)){return}
            $saved=Get-Content -Raw -Encoding UTF8 -LiteralPath $journalPath|ConvertFrom-Json
            . (Join-Path $PSScriptRoot 'station-shell.ps1')
            Set-StationShell @{Client=@{PlayerSid=$saved.sid}} $false $false @()
            Write-Operation 'STATION_SHELL' 'RECOVERY_DISABLED'
            return
        }
        $config=Read-ClientConfig
        if($config.Client.Mode -ne 'Production'){throw 'Produkcioni CLI odbija development konfiguraciju.'}
        if($Command -eq 'strict'){
            if(!$Action){throw 'Navedite strict enable ili strict disable.'}
            $actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $maintenanceSid=if($config.Client.PSObject.Properties['MaintenanceSid']){$config.Client.MaintenanceSid}
            if($actor -in @('S-1-5-18',$config.Client.PlayerSid,$maintenanceSid)){
                throw 'Pokrenite strict komandu iz zasebnog lokalnog administratorskog naloga.'
            }
            if($Action -eq 'enable'){
                $module=Join-Path $script:ClientRoot 'service\windows-enforcement.ps1'
                Assert-Signature $module $config.Package.SigningSubject $config.Package.SigningThumbprint
                . $module
                if((Get-GManagerRestrictionMode $config) -ne 'Basic' -or $actor -ne $config.Client.VerificationSid){
                    throw 'Uključivanje zahteva Basic režim i isti lokalni recovery nalog koji je potvrdio izolovanu probu.'
                }
                if(Get-Maintenance){throw 'Završite održavanje pre uključivanja Strict CSP režima.'}
                $journalPath=Join-Path $script:ClientState 'policy-journal.json'
                if((Test-Path -LiteralPath $journalPath) -and
                    (Get-Content -LiteralPath $journalPath -Raw -Encoding UTF8|ConvertFrom-Json).phase -ne 'Removed'){
                    throw 'Prvo završite rollback prethodne Windows politike komandom strict disable.'
                }
                # Validate the independent report before disturbing the running Basic installation.
                $null=Get-GManagerStrictQualification $script:ClientState (Get-GManagerWindowsCapabilities -Basic) $config
            }
            Stop-ClientService -Force
            Stop-PlayerSessions $config.Client.PlayerSid
            Suspend-LocalSession
            Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
            $acceptance=Join-Path $script:ClientState 'strict-acceptance.json'
            $failure=$null
            if(!$config.PSObject.Properties['Restrictions'] -or !$config.Restrictions){
                $config|Add-Member -NotePropertyName Restrictions -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            if($Action -eq 'enable'){
                try{
                    [IO.File]::Delete($acceptance)
                    Invoke-Policy 'EnableStrict'
                    if(!(Test-Path -LiteralPath $acceptance)){throw 'Nedostaje završna Strict CSP potvrda.'}
                    $config.Restrictions.Mode='StrictCsp'
                    Write-AtomicJson (Join-Path $script:ClientState 'client.json') $config
                    Start-ClientService
                    Assert-Healthy
                    Write-Operation 'STRICT_CSP_ENABLED' 'VERIFIED'
                    return
                }catch{
                    $failure=$_
                    Write-Warning "Strict CSP nije uključen. Započet je rollback. $($failure.Exception.Message)"
                    Stop-ClientService -Force
                }
            }
            Invoke-Policy 'Remove'
            [IO.File]::Delete($acceptance)
            $config.Restrictions|Add-Member -NotePropertyName Mode -NotePropertyValue 'Basic' -Force
            Write-AtomicJson (Join-Path $script:ClientState 'client.json') $config
            Invoke-Policy 'Apply'
            Start-ClientService
            Assert-Healthy
            Write-Operation 'STRICT_CSP_DISABLED' 'BASIC'
            $journalPath=Join-Path $script:ClientState 'policy-journal.json'
            if((Test-Path -LiteralPath $journalPath) -and
                (Get-Content -LiteralPath $journalPath -Raw -Encoding UTF8|ConvertFrom-Json).serviceRestoreNeedsReboot){
                Write-Warning 'Za završetak vraćanja AppIDSvc stanja potreban je restart Windows-a.'
            }
            if($failure){throw $failure}
            return
        }
        if($Command -eq 'station-shell'){
            if(!$Action){throw 'Specify station-shell enable or station-shell disable.'}
            . (Join-Path $PSScriptRoot 'station-shell.ps1')
            $hadShellJournal=Test-Path -LiteralPath (Join-Path $script:ClientState 'station-shell.json')
            try{Set-StationShell $config ($Action -eq 'enable') $PrototypeValidated.IsPresent $ShellFeatures}
            catch{
                $failure=$_
                if($Action -eq 'enable' -and !$hadShellJournal -and (Test-Path -LiteralPath (Join-Path $script:ClientState 'station-shell.json'))){
                    try{Set-StationShell $config $false $false @()}catch{Write-Warning "Rollback pending: $($_.Exception.Message)"}
                }
                throw $failure
            }
            Write-Operation 'STATION_SHELL' $Action
            return
        }
        $leasePath=Join-Path $script:ClientState 'maintenance.json'
        if($Command -eq 'watchdog'){
            $healthPath=Join-Path $script:ClientState 'health.json'
            $service=Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"
            if(!$service){return}
            $stale=$true
            if(Test-Path -LiteralPath $healthPath){
                try{
                    $health=Get-Content -Encoding UTF8 -LiteralPath $healthPath -Raw|ConvertFrom-Json
                    $age=[DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($health.timestamp)
                    $stale=$age.TotalSeconds -lt 0 -or $age.TotalSeconds -gt 30
                    if($health.PSObject.Properties.Name -contains 'servicePid' -and $health.servicePid -ne $service.ProcessId){$stale=$true}
                }catch{$stale=$true}
            }
            if($service.State -ne 'Running'){$stale=$true}
            if($stale -and $service.State -in @('Start Pending','Running') -and $service.ProcessId -gt 0){
                $starting=Get-Process -Id $service.ProcessId -ErrorAction SilentlyContinue
                if($starting -and ([DateTime]::UtcNow-$starting.StartTime.ToUniversalTime()).TotalSeconds -lt 30){return}
            }
            $desktopJournal=Join-Path $script:ClientState 'administrative-desktop.json'
            if(Test-Path -LiteralPath $desktopJournal){
                $expired=$true
                try{$desktop=Get-Content -Encoding UTF8 -LiteralPath $desktopJournal -Raw|ConvertFrom-Json;$expired=[DateTimeOffset]::Parse($desktop.deadline) -le [DateTimeOffset]::UtcNow}catch{}
                if($expired -or $stale -or (Get-Service GManagerClient).Status -ne 'Running'){
                    Stop-ClientService -Force
                    $runtime=Join-Path $script:ClientRoot 'service\GManager.Client.Service.exe'
                    Assert-Signature $runtime $config.Package.SigningSubject $config.Package.SigningThumbprint
                    Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
                    Invoke-Native $runtime @('--restore-administrative-desktop')
                    $stale=$true
                }
            }
            if(Get-Maintenance){if($stale -and (Get-Service GManagerClient).Status -ne 'Running'){Start-ClientService};return}
            $shellJournal=Join-Path $script:ClientState 'station-shell.json'
            if(Test-Path -LiteralPath $shellJournal){
                try{
                    $shellProfile=Get-Content -Raw -Encoding UTF8 -LiteralPath $shellJournal|ConvertFrom-Json
                    if($shellProfile.sid -ne $config.Client.PlayerSid){throw 'Station shell SID mismatch.'}
                    if($shellProfile.phase -in @('Preparing','Applying','Restoring') -and
                        !(Test-Path "Registry::HKEY_USERS\$($config.Client.PlayerSid)")){
                        . (Join-Path $PSScriptRoot 'station-shell.ps1')
                        Set-StationShell $config $false $false @()
                        Write-Operation 'STATION_PROFILE_RECOVERY' 'ROLLED_BACK'
                    }
                }catch{Write-Operation 'STATION_PROFILE_RECOVERY' 'REVIEW_REQUIRED'}
            }
            if(!$stale -and !(Test-Path -LiteralPath $desktopJournal) -and $health.PSObject.Properties.Name -contains 'shell' -and
                (Test-Path "Registry::HKEY_USERS\$($config.Client.PlayerSid)")){
                $shellMissing=if($health.shell.PSObject.Properties.Name -contains 'alive'){!$health.shell.alive}else{!$health.shell.responsive}
                if($shellMissing){
                    $task=Get-ScheduledTask -TaskName 'GManagerClientShell' -ErrorAction SilentlyContinue
                    if($task -and $task.State -eq 'Ready'){
                        try{
                            Start-ScheduledTask -TaskName 'GManagerClientShell'
                            Write-Operation 'SHELL_RECOVERY' 'START_REQUESTED'
                        }catch{Write-Operation 'SHELL_RECOVERY' 'START_FAILED'}
                    }
                }
            }
            Restore-ExpiredClientMaintenance $config.Client.PlayerSid
            if($stale){
                $workerPath=Join-Path $script:ClientState 'policy-worker.json'
                if(!(Test-Path -LiteralPath $desktopJournal) -and (Test-Path -LiteralPath $workerPath) -and (Get-Service GManagerClient).Status -eq 'Running'){
                    try{
                        $worker=Get-Content -Raw -Encoding UTF8 -LiteralPath $workerPath|ConvertFrom-Json
                        $process=Get-Process -Id $worker.pid -ErrorAction SilentlyContinue
                        if($worker.action -eq 'Apply' -and $process -and $process.Path -eq $script:PowerShell -and
                            $process.StartTime.ToUniversalTime().Ticks -eq $worker.processStart -and [datetimeoffset]::Parse($worker.deadline) -gt [datetimeoffset]::UtcNow){return}
                    }catch{Write-Operation 'POLICY_WORKER_RECOVERY' 'JOURNAL_REJECTED'}
                }
                Stop-ClientService -Force
                Stop-PlayerSessions $config.Client.PlayerSid
                Suspend-LocalSession
                Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
                Invoke-Policy 'Apply'
                Start-ClientService
                Write-Operation 'WATCHDOG_RECOVERY' 'LOCKED'
            }
            return
        }
        Write-Operation ($Command.ToUpperInvariant()+'_BEGIN') 'LOCAL_ADMIN'
        if($Command -eq 'exit'){
            if([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq $config.Client.PlayerSid){throw 'Exit zahteva zasebnu Windows administratorsku sesiju.'}
            $Action='enable'
        }
        if($Command -in @('maintenance','exit')){
            if(!$Action){throw 'Navedite maintenance enable ili maintenance disable.'}
            if($Action -eq 'enable'){
                try{[void](Invoke-ClientPipe 'prepare-maintenance' -Admin)}catch{if(!$Recovery){throw 'Servis nije spreman. Za nezavisni recovery upotrebite maintenance enable -Recovery.'};Stop-ClientService -Force}
                # Resolve every player process/session before releasing OS restrictions. Admin sessions remain intact.
                Stop-PlayerSessions $config.Client.PlayerSid
                Suspend-LocalSession
                $expiry=[DateTimeOffset]::UtcNow.AddMinutes($Minutes)
                Register-RecoveryTasks
                Register-MaintenanceExpiry $expiry
                Write-AtomicJson $leasePath @{ExpiresAt=$expiry.ToString('o');Actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
                try{Invoke-Policy 'Suspend'}catch{Write-AtomicJson $leasePath @{ExpiresAt=[DateTimeOffset]::MinValue.ToString('o')};Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @();Invoke-Policy 'Apply';throw}
                Write-Operation 'MAINTENANCE_ENABLED' $expiry.ToString('o')
                if($Command -eq 'exit'){Stop-ClientShell;Write-Operation 'SHELL_EXIT_COMPLETE' 'SERVICE_RUNNING_MAINTENANCE'}
                Write-Host "Održavanje je uključeno do $($expiry.LocalDateTime). Za rad koristite zaseban Windows administratorski nalog."
            }else{
                Restore-ClientLockdown $config.Client.PlayerSid
                Start-ClientService
                Write-Operation 'MAINTENANCE_DISABLED' 'LOCKED'
                Write-Host 'Održavanje je završeno. Zaštita je ponovo aktivna.'
            }
        }
        if($Command -in @('repair','restart')){
            Resolve-ClientTransaction
            try{[void](Invoke-ClientPipe 'prepare-maintenance' -Admin)}catch{if(!$Recovery){throw 'Servis nije dostupan. Navedite -Recovery za nezavisni oporavak.'}}
            Stop-ClientService -Force
            Stop-PlayerSessions $config.Client.PlayerSid
            Suspend-LocalSession
            if($Command -eq 'repair'){
                $cache=Join-Path $script:ClientState 'dll-paths.json';Assert-NoReparse $cache
                if(Test-Path -LiteralPath $cache){Remove-Item -LiteralPath $cache -Force}
                Repair-ClientFiles $config
            }
            Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
            Invoke-Policy 'Apply'
            Register-RecoveryTasks
            Set-ClientServiceRecovery
            Start-ClientService
            Assert-Healthy
            if($Command -eq 'repair'){$deployment=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'deployment.json') -Raw|ConvertFrom-Json;$deployment.phase='Complete';Write-AtomicJson (Join-Path $script:ClientState 'deployment.json') $deployment}
            Write-Operation ($Command.ToUpperInvariant()+'_COMPLETE') 'HEALTHY'
            Write-Host 'Servis je pokrenut. Identitet stanice je sačuvan.'
        }
    }finally{$mutex.ReleaseMutex();$mutex.Dispose()}
}catch{$failure=$_;if($Command -notin @('status','diagnostics') -and (Test-Path -LiteralPath $script:ClientState)){try{Write-Operation ($Command.ToUpperInvariant()+'_FAILED') $failure.Exception.GetType().Name}catch{}};Write-Error ("G-Manager: "+$failure.Exception.Message);exit 1}
