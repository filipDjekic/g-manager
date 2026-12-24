param([string]$PlayerAccount,[string]$SigningThumbprint,[switch]$Rollback,[guid]$RunId=[guid]::Empty,[switch]$DiagnosticReport,
    [ValidateSet('EXE','DLL','Script','MSI','StoreApps')][string]$Collection)
$ErrorActionPreference='Stop'
$signature=Get-AuthenticodeSignature -LiteralPath $PSCommandPath
if($signature.Status -ne 'Valid'){throw 'Potpis probne skripte nije potvrđen.'}
$system=[Security.Principal.WindowsIdentity]::GetCurrent().IsSystem
if(!($system -and $Rollback) -and ($SigningThumbprint -notmatch '^[a-fA-F0-9]{40}$' -or $signature.SignerCertificate.Thumbprint -ine $SigningThumbprint)){
    throw 'Navedite potvrđen otisak izdavača potpisane probe.'
}
$subject=$signature.SignerCertificate.Subject
$pin=$signature.SignerCertificate.Thumbprint
$module=Join-Path $PSScriptRoot 'client-management.ps1'
$dependency=Get-AuthenticodeSignature -LiteralPath $module
if($dependency.Status -ne 'Valid' -or $dependency.SignerCertificate.Thumbprint -ine $pin){throw 'Potpis modula za upravljanje nije potvrđen.'}
. $module
Assert-Administrator
$enforcement=Join-Path $PSScriptRoot 'service\windows-enforcement.ps1'
Assert-Signature $enforcement $subject $pin
. $enforcement
$parent=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GManager'
$script:ClientState=Join-Path $parent 'CspProbe'
$taskName='GManagerCspProbeRollback'
$report=Join-Path $script:ClientState 'probe-result.json'
function Read-ProbeFile([string]$Name){
    $path=Join-Path $script:ClientState $Name
    if(Test-Path -LiteralPath $path){Get-Content -Raw -Encoding UTF8 -LiteralPath $path|ConvertFrom-Json}
}
function Get-ProbeRollbackTask {
    try{Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction Stop}
    catch{if($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*'){throw}}
}
function Read-ProbeTrace([string]$Id){
    $last=@{};$starts=@{};$malformed=0
    foreach($name in @('csp-policy.jsonl.1','csp-policy.jsonl','csp-bridge.jsonl.1','csp-bridge.jsonl')){
        $file=Join-Path $script:ClientState $name
        if(!(Test-Path -LiteralPath $file)){continue}
        $stream=[IO.File]::Open($file,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $reader=[IO.StreamReader]::new($stream,[Text.Encoding]::UTF8)
        try{while($null -ne ($line=$reader.ReadLine())){
            try{$record=$line|ConvertFrom-Json -ErrorAction Stop}
            catch{$malformed++;continue}
            if($record.runId -eq $Id){
                if($record.result -eq 'Started'){$starts[$record.operationId]=$true}
                $last[$record.operationId]=$record
            }
        }}finally{$reader.Dispose()}
    }
    $unpaired=@($last.Values|Where-Object {$_.result -eq 'Started' -or !$starts.ContainsKey($_.operationId)}).Count
    return @{operations=$last;malformed=$malformed;unpaired=$unpaired}
}
if($DiagnosticReport){
    $result=Read-ProbeFile 'probe-result.json'
    if(!$result){throw 'Nema sačuvanog rezultata CSP probe.'}
    $result|ConvertTo-Json -Depth 12
    foreach($name in @('probe-progress.json','scheduler-Apply.json','scheduler-Remove.json','probe-restored.json','probe-failure-Apply.json','probe-failure-Remove.json','csp-inflight.json')){
        $record=Read-ProbeFile $name
        if($record){$name;ConvertTo-Json -InputObject $record -Depth 12 -Compress}
    }
    $journal=Read-ProbeFile 'policy-journal.json'
    if($journal){
        "Policy journal $($journal.group) | $($journal.phase) | owned=$(@($journal.owned).Count) | pending=$(@($journal.pending).Count)"
    }
    $trace=Read-ProbeTrace $result.runId
    $operations=$trace.operations
    "CSP operations | run=$($result.runId) | count=$($operations.Count) | malformed=$($trace.malformed) | unpaired=$($trace.unpaired) | watchdogPresent=$([bool](Get-ProbeRollbackTask))"
    foreach($stage in @('baseline','active','restored')){
        $snapshot=Read-ProbeFile ("instance-"+$stage+".json")
        if($snapshot){
            $parentId='./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-'+$result.runId
            $keys=@($snapshot.rows|Where-Object parent -eq $parentId|ForEach-Object {$_.instance})
            "$stage | $($snapshot.class) | rows=$(@($snapshot.rows).Count) | group instances=$($keys -join ',')"
        }
    }
    $selected=$operations.Values
    if($result.PSObject.Properties.Name -contains 'collection' -and $result.collection){
        $selected=$selected|Where-Object {$_.result -ne 'Succeeded' -or $_.operation -in @('CreateInstance','CreatePut','UpdatePut','DecodeReadback','VerifyCollection','DeleteInstance','DeleteIncompleteInstance') -or $_.operation -like 'Independent*'}
    }
    foreach($op in ($selected|Sort-Object startedAt,operationId)){
        if($op.result -eq 'Started'){$op.result='EndNotRecorded'}
        ConvertTo-Json -InputObject $op -Depth 5 -Compress
    }
    return
}
function New-ProbeResult {
    [ordered]@{runId=[guid]::NewGuid().ToString();startedAt=[DateTimeOffset]::UtcNow.ToString('o');version=$null;releaseSha256=$null
        testPassed=$false;collection=$(if($Collection){@{EXE='Exe';DLL='Dll';Script='Script';MSI='Msi';StoreApps='Appx'}[$Collection]});signingThumbprint=$pin
        classes=$null;policyApplied=$false;applyRequested=$false;restoring=$false;verified=$false;evidence=$null;removed=$false;rollback=$false
        diagnostic=$null;coordinatorDiagnostic=$null;rollbackDiagnostic=$null;phase='Preparing';restartRequired=$null;reason=$null;rollbackReason=$null}
}
function Complete-ProbeRollback($Result){
    $task=Get-ProbeRollbackTask
    if($task){
        $root=(Read-ClientConfig).Client.InstallRoot
        $legacy='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+(Join-Path $root 'Test-CspCompatibility.ps1')+'" -Rollback'
        $native=$task.Actions[0].Execute -eq (Join-Path $root 'service\GManager.Client.Service.exe') -and
            $task.Actions[0].Arguments -ceq ('--csp-probe-watchdog '+$Result.runId)
        if(@($task.Actions).Count -ne 1 -or $task.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or
            !($native -or ($task.Actions[0].Execute -eq $script:PowerShell -and $task.Actions[0].Arguments -in @($legacy,($legacy+' -RunId '+$Result.runId))))){throw 'Rollback task ownership mismatch.'}
    }
    $publisher=Read-ProbeFile 'publisher.json'
    if($publisher -and ($publisher.thumbprint -ine $pin -or $publisher.phase -notin @('Pending','Removed'))){throw 'Publisher ownership mismatch.'}
    Remove-OwnedPublisher
    $Result.restoring=$false
    $Result.phase='RolledBack'
    $Result.rollbackDiagnostic=$null
    $Result.rollback=$true
    $Result.rollbackReason=$null
    $receipt=Read-ProbeFile 'probe-finalize.json'
    if($Result.collection){$Result.testPassed=[bool]$receipt.testEvidenceComplete}
    Write-AtomicJson $report $Result
    if($task){
        Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false -ErrorAction Stop
        if(Get-ProbeRollbackTask){throw 'Uklanjanje rollback zadatka nije potvrđeno.'}
    }
}
function Restore-Probe($Result){
    try{
        $receipt=Read-ProbeFile 'probe-finalize.json'
        if($receipt){
            if($receipt.runId -ne $Result.runId -or (Read-ProbeFile 'csp-inflight.json')){throw 'Neispravan zapis finalizacije.'}
            Complete-ProbeRollback $Result
            return
        }
        $Result.phase='Restoring'
        $Result.rollback=$false
        $Result.removed=$false
        Write-Host "CSP rollback | $($Result.runId)"
        $Result.restoring=$true
        Write-AtomicJson $report $Result
        if($Result.collection){
            foreach($workerAction in @('Apply','Remove')){Clear-ProbePolicyWorker $workerAction}
        }
        $before=Read-ProbeFile 'policy-journal.json'
        $ownership=Read-ProbeFile 'csp-ownership.json'
        if($ownership -and (!$before -or $ownership.Group -ne $before.group)){throw 'Nedostaje odgovarajući glavni dnevnik CSP grupe.'}
        if($before){
            if($before.provider -ne 'CSP' -or [guid]$before.group -eq [guid]::Empty){throw 'Vlasništvo probne CSP grupe nije potvrđeno.'}
        }
        # Remove runs under the same SYSTEM policy mutex as Apply. A queued Apply sees restoring=true.
        if($before -or $Result.applyRequested){
            # A previous successful cleanup may have removed our temporary machine
            # trust. Noninteractive AllSigned workers need it for a new live check.
            $source=(Read-ClientConfig).Client.InstallRoot
            Assert-GManagerProtectedPath (Join-Path $source 'gmanagerctl.ps1')
            Trust-PackagePublisher $source $subject $pin
            Invoke-Policy Remove
            Save-ProbeEvidence $Result
        }
        $after=Read-ProbeFile 'policy-journal.json'
        if($before -or $after){
            if(!$after -or $after.phase -ne 'Removed' -or @($after.owned).Count -or @($after.pending).Count -or $after.appIdService -or ($before -and $after.group -ne $before.group)){throw 'Uklanjanje probne politike nije potvrđeno.'}
            $Result.removed=$true
            $Result.restartRequired=[bool]$after.serviceRestoreNeedsReboot
        }
        $Result.phase='FinalizingRollback'
        Write-AtomicJson $report $Result
        $complete=$false
        if($Result.collection -and $Result.verified -and $Result.policyApplied -and $Result.removed -and !$Result.reason -and !$Result.restartRequired){
            $restored=Read-ProbeFile 'probe-restored.json'
            try{
                $trace=Read-ProbeTrace $Result.runId
                $done=@($trace.operations.Values|Where-Object result -eq 'Succeeded'|ForEach-Object {$_.operation})
                $required=@('IndependentEnumeration-baseline','CreateInstance','CreatePut','DecodeReadback','IndependentVerification-active','DeleteInstance','IndependentVerification-restored')
                $complete=$trace.malformed -eq 0 -and $trace.unpaired -eq 0 -and !@($required|Where-Object {$_ -notin $done}).Count -and
                    $restored -and $restored.runId -eq $Result.runId -and $restored.empty -and !$restored.reason -and $restored.admin -and $restored.player -and $restored.service
            }catch{Write-Warning "Trace verification failed: $($_.Exception.Message)"}
        }
        Write-AtomicJson (Join-Path $script:ClientState 'probe-finalize.json') @{runId=$Result.runId;testEvidenceComplete=[bool]$complete}
        Complete-ProbeRollback $Result
    }catch{
        $Result.rollback=$false
        $Result.testPassed=$false
        $Result.phase='RollbackFailed'
        $Result.rollbackDiagnostic=Get-GManagerFailureDetail $_ 'Rollback'
        $Result.rollbackReason=$_.Exception.Message
        if(Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-inflight.json')){
            $Result.restartRequired=$true
            $Result.rollbackDiagnostic.inFlight=Read-ProbeFile 'csp-inflight.json'
        }
        $entry=Read-ProbeFile 'policy-journal.json'
        if($entry -and $entry.PSObject.Properties.Name -contains 'serviceRestoreNeedsReboot' -and $entry.serviceRestoreNeedsReboot){$Result.restartRequired=$true}
        $removeFailure=Read-ProbeFile 'probe-failure-Remove.json'
        if($removeFailure){$Result.rollbackDiagnostic.system=$removeFailure.diagnostic}
        throw
    }finally{Write-AtomicJson $report $Result}
}
function Save-ProbeEvidence($Result){
    $caps=Read-ProbeFile 'windows-capabilities.json'
    if($caps -and $caps.PSObject.Properties.Name -contains 'CspClasses'){$Result.classes=$caps.CspClasses}
    if(Read-ProbeFile 'probe-applied.json'){$Result.policyApplied=$true}
    $applyFailure=Read-ProbeFile 'probe-failure-Apply.json'
    if($applyFailure){
        $Result.diagnostic=$applyFailure.diagnostic
        $Result.reason=$applyFailure.reason
    }
    if($Result.collection){
        $proof=Read-ProbeFile 'isolated-evidence.json'
        if($proof -and $proof.runId -eq $Result.runId -and $proof.collection -ceq $Result.collection){
            $Result.evidence=$proof
            $Result.verified=[bool]$proof.enforced
        }
        Write-AtomicJson $report $Result
        return
    }
    $proof=Read-ProbeFile 'enforcement-verification.json'
    if($proof -and $proof.verified -and $proof.provider -eq 'CSP'){
        $Result.evidence=$proof
        $Result.verified=$true
    }
    Write-AtomicJson $report $Result
}

$deployment=[Threading.Mutex]::new($false,'Global\GManager.Client.Deployment')
$held=Enter-ClientMutex $deployment 900000
if(!$held){$deployment.Dispose();throw 'Druga operacija nad instalacijom je aktivna.'}
try{
    if(Get-Service GManagerClient -ErrorAction SilentlyContinue){throw 'Nezavisna proba zahteva izdvojen računar bez instaliranog produkcionog Client-a.'}
    $productionJournal=Join-Path $parent 'Client\policy-journal.json'
    if(!$Rollback -and (Test-Path -LiteralPath $productionJournal)){
        $production=Get-Content -Raw -Encoding UTF8 -LiteralPath $productionJournal|ConvertFrom-Json
        if($production.phase -ne 'Removed' -or @($production.owned).Count -or @($production.pending).Count){throw 'Produkcioni dnevnik još zahteva oporavak.'}
    }
    if(!(Test-Path -LiteralPath $parent)){
        if($Rollback){throw 'Na računaru nema probnog direktorijuma.'}
        New-ProtectedDirectory $parent
    }
    Assert-GManagerProtectedPath $parent -Directory
    if(Test-Path -LiteralPath $script:ClientState){
        Assert-GManagerProtectedPath $script:ClientState -Directory
        foreach($item in Get-ChildItem -LiteralPath $script:ClientState -Recurse -Force){Assert-GManagerProtectedPath $item.FullName}
    }
    $previous=Read-ProbeFile 'probe-result.json'
    if($Rollback){
        if(!(Test-Path -LiteralPath $script:ClientState)){throw 'Na računaru nema probnog direktorijuma.'}
        if($RunId -ne [guid]::Empty -and (!$previous -or $previous.runId -ne $RunId.ToString())){return}
        if($system -and $RunId -ne [guid]::Empty -and $previous -and $previous.rollback -and !$previous.restoring){return} # A queued watchdog acquired Deployment after cleanup.
        $result=New-ProbeResult
        if($previous){foreach($prop in $previous.PSObject.Properties){$result[$prop.Name]=$prop.Value}}
        if(!$result.reason -and !$result.verified){$result.reason='Prekinuta proba. Pokrenut je oporavak.'}
        try{Save-ProbeEvidence $result}finally{Restore-Probe $result}
        Write-Output "Potvrđen je rollback. Rezultat je u $report."
        return
    }
    $oldJournal=Read-ProbeFile 'policy-journal.json'
    $publisher=Read-ProbeFile 'publisher.json'
    if((Get-ProbeRollbackTask) -or
        (Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-inflight.json')) -or
        ($oldJournal -and ($oldJournal.phase -ne 'Removed' -or !$previous -or !$previous.rollback)) -or
        ((Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-ownership.json')) -and !$oldJournal) -or
        ($publisher -and $publisher.phase -ne 'Removed')){
        throw 'Prethodna proba čeka oporavak. Pokrenite potpisanu probu sa -Rollback i otiskom izdavača.'
    }
    if(Test-Path -LiteralPath $script:ClientState){
        $archive=Join-Path $parent ('CspProbe-history-'+[guid]::NewGuid().ToString('N'))
        [IO.Directory]::Move($script:ClientState,$archive)
    }
    New-ProtectedDirectory $script:ClientState
    $result=New-ProbeResult
    Write-AtomicJson $report $result
    try{
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        $user=Get-LocalUser -Name $PlayerAccount
        if(!$user.Enabled -or $user.SID.Value -eq $identity.User.Value -or $user.SID.Value -in @((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)){throw 'Izaberite aktivan standardni lokalni nalog za probu.'}
        $manifest=Assert-Package $PSScriptRoot $subject $pin
        $runtime='win-'+[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
        if($manifest.runtime -ne $runtime -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -or
            $PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1){
            throw 'Proba zahteva izvorni Windows PowerShell 5.1 i potpisani paket za arhitekturu Windows-a.'
        }
        Assert-ReleaseCompatibility $manifest ([int](Get-CimInstance Win32_OperatingSystem).BuildNumber)
        $digest=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'release.json')).Hash
        $stageRoot=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GManager CSP Probe Packages'
        if(!(Test-Path -LiteralPath $stageRoot)){New-ProtectedDirectory $stageRoot -Readable}
        Assert-GManagerProtectedPath $stageRoot -Directory
        $staging=Join-Path $stageRoot $digest
        if(!(Test-Path -LiteralPath $staging)){
            $candidate=Join-Path $stageRoot ([guid]::NewGuid().ToString('N'))
            New-ProtectedDirectory $candidate -Readable
            Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination $candidate -Recurse
            [void](Assert-Package $candidate $subject $pin)
            if((Get-FileHash -LiteralPath (Join-Path $candidate 'release.json')).Hash -ne $digest){throw 'Paket je promenjen tokom kopiranja.'}
            [IO.Directory]::Move($candidate,$staging)
        }
        Assert-GManagerProtectedPath $staging -Directory
        $ancestors=@{}
        foreach($entry in Get-ChildItem -LiteralPath $staging -Recurse -Force){Assert-GManagerProtectedPath $entry.FullName -AncestorCache $ancestors}
        [void](Assert-Package $staging $subject $pin)
        if((Get-FileHash -LiteralPath (Join-Path $staging 'release.json')).Hash -ne $digest){throw 'Sačuvani probni paket ne odgovara izabranom manifestu.'}
        $result.version=$manifest.version
        $result.releaseSha256=$digest
        Write-AtomicJson $report $result
        $probeConfig=@{Client=@{Mode='Production';Version=$manifest.version;InstallRoot=$staging;PlayerSid=$user.SID.Value;VerificationSid=$identity.User.Value}}
        Write-AtomicJson (Join-Path $script:ClientState 'client.json') $probeConfig
        Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
        Save-RecoveryTools $staging $subject $pin
        $action=New-ScheduledTaskAction -Execute (Join-Path $staging 'service\GManager.Client.Service.exe') -Argument ('--csp-probe-watchdog '+$result.runId)
        $trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(15) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings=New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $taskName -User SYSTEM -RunLevel Highest -Action $action -Trigger @($trigger,(New-ScheduledTaskTrigger -AtStartup)) -Settings $settings|Out-Null
        Trust-PackagePublisher $staging $subject $pin
        Write-Host "CSP Apply | $($result.runId) | $($user.SID.Value)"
        $result.phase='Applying'
        $result.applyRequested=$true
        Write-AtomicJson $report $result
        Invoke-Policy Apply {
            $progress=Read-ProbeFile 'probe-progress.json'
            if($progress){Write-Host "  $($progress.phase)"}
            $failure=Read-ProbeFile 'probe-failure-Apply.json'
            if($failure -and !$result.reason){
                $result.phase='Failed'
                $result.reason=$failure.reason
                $result.diagnostic=$failure.diagnostic
                Write-AtomicJson $report $result
            }
        }
        Save-ProbeEvidence $result
        if(!$result.verified -or !$result.policyApplied){throw 'Nema potvrde upisa i stvarnog sprovođenja CSP politike.'}
    }catch{
        $result.reason=$_.Exception.Message
        $result.coordinatorDiagnostic=Get-GManagerFailureDetail $_ $result.phase
        $result.diagnostic=$result.coordinatorDiagnostic
        $result.phase='Failed'
        Write-AtomicJson $report $result
        throw
    }finally{
        try{Save-ProbeEvidence $result}finally{Restore-Probe $result}
    }
    if($result.collection -and !$result.testPassed){throw 'Oporavak je završen, ali nedostaje potpuni dokaz izolovane probe. Pogledajte dijagnostički izveštaj.'}
    Write-Output "Proba je završena. Rezultat i potvrda vraćanja su u $report."
}finally{$deployment.ReleaseMutex();$deployment.Dispose()}
