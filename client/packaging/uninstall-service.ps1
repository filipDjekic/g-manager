param([switch]$PurgeData,[switch]$Resume,[string]$PurgeConfirmation)
. (Join-Path $PSScriptRoot 'client-management.ps1')
Assert-Administrator
$mutex=[Threading.Mutex]::new($false,'Global\GManager.Client.Deployment')
if(!(Enter-ClientMutex $mutex)){throw 'Druga administratorska operacija je u toku.'}
try{
    $journalPath=Join-Path $script:ClientState 'uninstall.json'
    if(Test-Path -LiteralPath $journalPath){
        $plan=Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw|ConvertFrom-Json
        if($plan.phase -in @('Restoring','PolicyRemoved')){$Resume=$true}
    }
    if($Resume){
        if($plan.phase -eq 'Complete'){return}
        $PurgeData=[bool]$plan.purgeData
    }else{
        if($PurgeData){
            if(!$PurgeConfirmation){$PurgeConfirmation=Read-Host 'Brisanje lokalnog identiteta i podataka zahteva novi enrollment. Unesite OBRISI'}
            if($PurgeConfirmation -cne 'OBRISI'){throw 'Brisanje podataka nije potvrđeno.'}
        }
        $plan=@{phase='Restoring';purgeData=[bool]$PurgeData;timestamp=[DateTimeOffset]::UtcNow.ToString('o')}
        Write-AtomicJson $journalPath $plan
    }
    Write-Operation 'UNINSTALL_BEGIN' 'LOCAL_ADMIN'
    if($plan.phase -eq 'Restoring'){
        $config=Read-ClientConfig
        Stop-ClientService -Force
        Stop-PlayerSessions $config.Client.PlayerSid
        if(Test-Path -LiteralPath (Join-Path $script:ClientState 'station-shell.json')){
            . (Join-Path $PSScriptRoot 'station-shell.ps1')
            Set-StationShell $config $false $false @()
        }
        Suspend-LocalSession
        Stop-ClientShell
        $policyJournalPath=Join-Path $script:ClientState 'policy-journal.json'
        if(Test-Path -LiteralPath $policyJournalPath){
            Invoke-Policy 'Remove'
            $restored=Get-Content -Encoding UTF8 -Raw -LiteralPath $policyJournalPath|ConvertFrom-Json
            if($restored.phase -ne 'Removed' -or @($restored.owned).Count -or @($restored.pending).Count -or $restored.appIdService){throw 'Uklanjanje politike nije potvrđeno.'}
        }elseif(!$config.PSObject.Properties['Restrictions'] -or !$config.Restrictions -or
            !$config.Restrictions.PSObject.Properties['Mode'] -or $config.Restrictions.Mode -ne 'Basic' -or
            (Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-ownership.json')) -or
            (Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-inflight.json'))){
            throw 'Deinstalacija zahteva dnevnik instalirane Windows politike.'
        }
        [IO.File]::Delete((Join-Path $script:ClientState 'strict-acceptance.json'))
        $plan.phase='PolicyRemoved';Write-AtomicJson $journalPath $plan
    }
    foreach($name in @('GManagerClientShell','GManagerClientUpdate','GManagerClientMaintenanceExpiry')){Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue}
    if(Get-Service GManagerClient -ErrorAction SilentlyContinue){Invoke-Native 'sc.exe' @('delete','GManagerClient')}
    $deadline=[DateTime]::UtcNow.AddSeconds(15)
    while((Get-Service GManagerClient -ErrorAction SilentlyContinue) -and [DateTime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 500}
    if(Get-Service GManagerClient -ErrorAction SilentlyContinue){throw 'Windows još drži servis otvoren. Zatvorite Services prozor i ponovite uninstall.'}
    Remove-ClientTree $script:ClientRoot
    Remove-ClientTree ($script:ClientRoot+'.candidate')
    Remove-ClientTree ($script:ClientRoot+'.previous')
    Remove-ClientTree (Join-Path $script:ClientState 'downloads')
    Remove-ClientTree (Join-Path $script:ClientState 'repair-source')
    if(Test-Path -LiteralPath (Join-Path $script:ClientState 'maintenance.json')){Remove-Item -LiteralPath (Join-Path $script:ClientState 'maintenance.json') -Force}
    Remove-OwnedCa
    Remove-OwnedSetupHosts
    if($PurgeData){
        # Only our recorded files are removed. Audit and policy ownership journal remain for review/recovery.
        foreach($name in @('identity.dpapi','snapshot.dpapi','snapshot.dpapi.tmp','snapshot.json','station-policy.json','client.json','health.json','allowed-paths.json','trusted-applications.json','dll-paths.json','windows-capabilities.json','enforcement-verification.json','deployment.json','update-status.json')){
            $path=Join-Path $script:ClientState $name;Assert-NoReparse $path;if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}
        }
    }
    Remove-OwnedPublisher
    $plan.phase='Complete';Write-AtomicJson $journalPath $plan
    Unregister-ScheduledTask -TaskName 'GManagerClientRecovery' -Confirm:$false -ErrorAction SilentlyContinue
    Write-Operation 'UNINSTALL_COMPLETE' 'WINDOWS_POLICY_RESTORED'
    Write-Host 'G-Manager servis, zadaci, instalacija i sopstvena Windows pravila su uklonjeni. Backend podaci stanice nisu menjani.'
    $policyJournalPath=Join-Path $script:ClientState 'policy-journal.json'
    if(Test-Path -LiteralPath $policyJournalPath){
        $policyJournal=Get-Content -Encoding UTF8 -LiteralPath $policyJournalPath -Raw|ConvertFrom-Json
        if($policyJournal.PSObject.Properties.Name -contains 'serviceRestoreNeedsReboot' -and $policyJournal.serviceRestoreNeedsReboot){Write-Host 'Originalni AppIDSvc startup je vraćen za sledeći restart Windows-a. Trenutni zaštićeni Windows servis nije prisilno zaustavljan.'}
    }
    if(!$PurgeData){Write-Host 'DPAPI identitet i lokalni podaci su sačuvani za ponovnu instalaciju.'}
}catch{Write-Operation 'UNINSTALL_FAILED' $_.Exception.GetType().Name;throw}
finally{$mutex.ReleaseMutex();$mutex.Dispose()}
