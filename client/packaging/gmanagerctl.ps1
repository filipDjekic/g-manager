param(
    [ValidateSet('status','manage','exit','maintenance','update','repair','restart','uninstall','diagnostics','watchdog')][string]$Command='status',
    [ValidateSet('enable','disable')][string]$Action,
    [ValidateRange(1,60)][int]$Minutes=15,
    [switch]$Recovery,
    [switch]$PurgeData,
    [string]$PurgeConfirmation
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
            if(!(Test-Path -LiteralPath (Join-Path $script:ClientState 'client.json')) -and !(Get-Service GManagerClient -ErrorAction SilentlyContinue)){return}
        }
        $config=Read-ClientConfig
        if($config.Client.Mode -ne 'Production'){throw 'Produkcioni CLI odbija development konfiguraciju.'}
        $leasePath=Join-Path $script:ClientState 'maintenance.json'
        if($Command -eq 'watchdog'){
            $healthPath=Join-Path $script:ClientState 'health.json'
            $stale=$true
            if(Test-Path -LiteralPath $healthPath){
                try{
                    $health=Get-Content -Encoding UTF8 -LiteralPath $healthPath -Raw|ConvertFrom-Json
                    $age=[DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($health.timestamp)
                    $stale=$age.TotalSeconds -lt 0 -or $age.TotalSeconds -gt 30
                }catch{$stale=$true}
            }
            if((Get-Service GManagerClient).Status -ne 'Running'){$stale=$true}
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
            Restore-ExpiredClientMaintenance $config.Client.PlayerSid
            if($stale){
                $workerPath=Join-Path $script:ClientState 'policy-worker.json'
                if(!(Test-Path -LiteralPath $desktopJournal) -and (Test-Path -LiteralPath $workerPath) -and (Get-Service GManagerClient).Status -eq 'Running'){
                    $worker=Get-Content -Raw -Encoding UTF8 -LiteralPath $workerPath|ConvertFrom-Json
                    $process=Get-Process -Id $worker.pid -ErrorAction SilentlyContinue
                    if($worker.action -eq 'Apply' -and $process -and $process.Path -eq $script:PowerShell -and
                        $process.StartTime.ToUniversalTime().Ticks -eq $worker.processStart -and [datetimeoffset]::Parse($worker.deadline) -gt [datetimeoffset]::UtcNow){return}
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
            Start-ClientService
            Assert-Healthy
            if($Command -eq 'repair'){$deployment=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'deployment.json') -Raw|ConvertFrom-Json;$deployment.phase='Complete';Write-AtomicJson (Join-Path $script:ClientState 'deployment.json') $deployment}
            Write-Operation ($Command.ToUpperInvariant()+'_COMPLETE') 'HEALTHY'
            Write-Host 'Servis je pokrenut. Identitet stanice je sačuvan.'
        }
    }finally{$mutex.ReleaseMutex();$mutex.Dispose()}
}catch{$failure=$_;if($Command -notin @('status','diagnostics') -and (Test-Path -LiteralPath $script:ClientState)){try{Write-Operation ($Command.ToUpperInvariant()+'_FAILED') $failure.Exception.GetType().Name}catch{}};Write-Error ("G-Manager: "+$failure.Exception.Message);exit 1}
