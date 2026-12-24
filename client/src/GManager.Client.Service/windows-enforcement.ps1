# Shared, signed Windows capability/policy implementation. Dot-sourcing has no side effects.
Set-StrictMode -Version Latest
$script:gmanagerTrace=$null

# Provider operations run under the station transaction mutex. Only the PowerShell
# implementation has an effective GPO view. CSP reads always use the WMI Bridge.
class AppLockerPolicyProvider {
    [xml] Read([bool]$effective) { throw 'Nepoznat provider.' }
    [void] Write([xml]$policy) { throw 'Nepoznat provider.' }
}
class AppLockerPowerShellProvider : AppLockerPolicyProvider {
    [string]$File
    [string]$ExpectedLocal
    [xml] Read([bool]$effective) {
        if($effective){return [xml](Get-AppLockerPolicy -Effective -Xml)}
        $local=[xml](Get-AppLockerPolicy -Local -Xml)
        $this.ExpectedLocal=$local.OuterXml
        return $local
    }
    [void] Write([xml]$policy) {
        if(([xml](Get-AppLockerPolicy -Local -Xml)).OuterXml -cne $this.ExpectedLocal){throw "Lokalna politika je promenjena tokom pripreme."}
        $policy.Save($this.File)
        Set-AppLockerPolicy -XmlPolicy $this.File -ErrorAction Stop
    }
}
class CspServiceAdapter : AppLockerPolicyProvider {
    [string]$File
    [string]$Service
    [string]$Scope
    [bool]$CommandFiles
    [xml] Read([bool]$effective) {
        return (Invoke-GManagerBridgeCommand $this 'read')
    }
    [void] Write([xml]$policy) {
        Invoke-GManagerBridgeCommand $this 'write' $policy
    }
}
function Write-GManagerTraceRecord($Record){
    $path=Join-Path $gmanagerTrace.directory 'csp-policy.jsonl'
    $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Record -Compress)+[char]10)
    $gate=[Threading.Mutex]::new($false,'Global\GManager.Client.PolicyTrace')
    $held=$false
    try{
        try{$held=$gate.WaitOne(5000)}catch [Threading.AbandonedMutexException]{$held=$true}
        if(!$held){throw 'Dnevnik dijagnostike je zauzet.'}
        if([IO.File]::Exists($path) -and [IO.FileInfo]::new($path).Length -ge 4MB){
            if([IO.File]::Exists($path+'.1')){[IO.File]::Replace($path,$path+'.1',[Management.Automation.Language.NullString]::Value)}
            else{[IO.File]::Move($path,$path+'.1')}
        }
        $stream=[IO.File]::Open($path,'Append','Write','Read')
        try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    }finally{if($held){$gate.ReleaseMutex()};$gate.Dispose()}
}
function Start-GManagerOperation([string]$Name,[string]$Class,[string]$Collection,[string]$Instance,[string]$Root){
    if(!$script:gmanagerTrace){return}
    $record=[ordered]@{runId=$gmanagerTrace.run;transactionId=$gmanagerTrace.transaction;phase=$gmanagerTrace.phase
        operation=$Name;operationId=[guid]::NewGuid().ToString();collection=$Collection;wmiClass=$Class;instanceId=$Instance
        pid=$PID;root=$Root;startedAt=[DateTimeOffset]::UtcNow.ToString('o');endedAt=$null;durationMs=$null
        ruleCount=$null;xmlBytes=$null;result='Started';hresult=$null;exception=$null;message=$null}
    Write-GManagerTraceRecord $record
    return @{record=$record;clock=[Diagnostics.Stopwatch]::StartNew()}
}
function Complete-GManagerOperation($Span,$Failure){
    if(!$Span){return}
    $record=$Span.record
    $record.durationMs=$Span.clock.ElapsedMilliseconds
    $record.endedAt=[DateTimeOffset]::UtcNow.ToString('o')
    $record.result='Succeeded';$record.hresult='0x00000000'
    if($Failure){
        $record.result='Failed';$record.hresult='0x{0:X8}' -f $Failure.Exception.HResult
        $record.exception=$Failure.Exception.GetType().FullName
        $message=$Failure.Exception.Message
        if($message -notmatch '<|&lt;'){$record.message=$message.Substring(0,[Math]::Min(512,$message.Length))}
    }
    try{Write-GManagerTraceRecord $record}catch{Write-Warning "Završni dijagnostički zapis nije sačuvan za $($record.operationId)."}
}
function Invoke-GManagerBridgeCommand($Adapter,[string]$Operation,[xml]$Policy){
    $id=[guid]::NewGuid().ToString('N')
    $file=if($Adapter.CommandFiles){Join-Path (Split-Path $Adapter.File -Parent) ("policy-"+$id+".xml")}else{$Adapter.File}
    $info=[Diagnostics.ProcessStartInfo]::new($Adapter.Service,"--applocker-csp $Operation "+$Adapter.Scope)
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true;$info.RedirectStandardError=$true
    if($Adapter.CommandFiles){$info.EnvironmentVariables['GM_CSP_COMMAND']=$id}
    $info.EnvironmentVariables['GM_POLICY_TRANSACTION']=$gmanagerTrace.transaction
    $info.EnvironmentVariables['GM_POLICY_RUN']=$gmanagerTrace.run
    $info.EnvironmentVariables['GM_POLICY_PHASE']=$gmanagerTrace.phase
    $info.EnvironmentVariables['GM_POLICY_DEADLINE']=[string]$gmanagerTrace.deadline.Ticks
    $process=$null
    $span=Start-GManagerOperation "Bridge-$Operation"
    try{
        if($Operation -eq 'write'){
            $serialization=Start-GManagerOperation 'SerializePolicyXml'
            try{
                $settings=[Xml.XmlWriterSettings]::new();$settings.Encoding=[Text.UTF8Encoding]::new($false);$settings.Indent=$false
                $writer=[Xml.XmlWriter]::Create($file,$settings)
                try{$Policy.Save($writer)}finally{$writer.Dispose()}
                $serialization.record.xmlBytes=[IO.FileInfo]::new($file).Length
                $serialization.record.ruleCount=$Policy.SelectNodes('/AppLockerPolicy/RuleCollection/*').Count
            }catch{Complete-GManagerOperation $serialization $_;throw}
            Complete-GManagerOperation $serialization
        }
        $ms=[Math]::Floor(($gmanagerTrace.deadline-[datetime]::UtcNow).TotalMilliseconds)
        if($ms -le 0){throw [TimeoutException]::new('Istekao je rok pre pokretanja CSP procesa.')}
        $process=[Diagnostics.Process]::Start($info)
        $stderr=$process.StandardError.ReadToEndAsync()
        if(!$process.WaitForExit([int]$ms)){
            throw [TimeoutException]::new("Isteklo je čekanje na CSP $Operation (PID $($process.Id), transakcija $id). Završetak WMI poziva nije potvrđen.")
        }
        if($process.ExitCode -ne 0){throw "CSP $Operation nije uspeo. $($stderr.GetAwaiter().GetResult())"}
        if($Operation -eq 'read'){
            $doc=[xml]::new();$doc.Load($file)
            return ,$doc
        }
    }catch{Complete-GManagerOperation $span $_;$span=$null;throw}
    finally{
        if($process){$process.Dispose()}
        if($Adapter.CommandFiles -and [IO.File]::Exists($file)){[IO.File]::Delete($file)}
        Complete-GManagerOperation $span
    }
}
function New-GManagerPolicyProvider([string]$Selected,[string]$StateDirectory,$Config){
    if($selected -eq 'CSP'){
        $provider=[CspServiceAdapter]::new()
        $provider.Service=Join-Path $config.Client.InstallRoot 'service\GManager.Client.Service.exe'
        $provider.Scope=Split-Path $StateDirectory -Leaf
        $release=Get-Content -LiteralPath (Join-Path $config.Client.InstallRoot 'release.json') -Raw -Encoding UTF8|ConvertFrom-Json
        $provider.CommandFiles=$release.PSObject.Properties.Name -contains 'cspBridgeProtocol' -and $release.cspBridgeProtocol -eq 2
    }elseif($selected -eq 'PowerShell'){
        $provider=[AppLockerPowerShellProvider]::new()
    }else{throw 'Nepoznat provider u dnevniku politike.'}
    $provider.File=Join-Path $StateDirectory 'policy-transaction.xml'
    return $provider
}
function Get-GManagerWindowsCapabilities([switch]$Basic) {
    $os=Get-CimInstance Win32_OperatingSystem
    $version=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    if($Basic){
        return [pscustomobject]@{WindowsVersion=$os.Version;Edition=[string]$version.EditionID;Build=[int]$os.BuildNumber;Revision=[int]$version.UBR
            Architecture=[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
            NativeProcess=([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -eq [Runtime.InteropServices.RuntimeInformation]::OSArchitecture)
            ProductType=[int]$os.ProductType;PowerShellMajor=$PSVersionTable.PSVersion.Major;SelectedProvider='Basic';EnforcementVerified=$false}
    }
    $missing=@()
    foreach($name in @('Get-LocalUser','Get-LocalGroupMember','Register-ScheduledTask','Unregister-ScheduledTask','Start-ScheduledTask','Stop-ScheduledTask','Get-ScheduledTask','Get-ScheduledTaskInfo','New-ScheduledTaskAction','New-ScheduledTaskSettingsSet','New-ScheduledTaskPrincipal','Export-ScheduledTask','Get-AppxPackage','Get-AppxPackageManifest','Get-WinEvent')){
        if(!(Get-Command $name -ErrorAction SilentlyContinue)){$missing+=$name}
    }
    $policyReadable=$false;$policyError=$null
    try{[xml]$local=Get-AppLockerPolicy -Local -Xml;[xml]$effective=Get-AppLockerPolicy -Effective -Xml;$policyReadable=$null -ne $local.AppLockerPolicy -and $null -ne $effective.AppLockerPolicy}catch{$policyError=$_.Exception.Message}
    $psAvailable=$policyReadable -and (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue) -and (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)
    $cspAvailable=$true;$cspClasses=[ordered]@{};$cspErrors=@()
    foreach($suffix in @('ApplicationLaunchRestrictions01_EXE03','DLL03','Script03','MSI03','ApplicationLaunchRestrictions01_StoreApps03')){
        $class='MDM_AppLocker_'+$suffix
        try{
            $span=Start-GManagerOperation 'GetCimClass' $class $suffix
            try{$definition=Get-CimClass -Namespace 'root\cimv2\mdm\dmmap' -ClassName $class -OperationTimeoutSec 60 -ErrorAction Stop}
            catch{Complete-GManagerOperation $span $_;throw}
            Complete-GManagerOperation $span
            if(!$definition -or @('ParentID','InstanceID','Policy' | Where-Object {$_ -notin $definition.CimClassProperties.Name}).Count){
                throw 'WMI klasa nema očekivani interfejs politike.'
            }
            $cspClasses[$class]=$true
        }catch{$cspClasses[$class]=$false;$cspAvailable=$false;$cspErrors+="$class - $($_.Exception.Message)"}
    }
    $cspError=$cspErrors -join ' / '
    $probeTaskLogDisabled=$false
    $missingLogs=@(foreach($channel in @('Microsoft-Windows-AppLocker/EXE and DLL','Microsoft-Windows-AppLocker/MSI and Script','Microsoft-Windows-AppLocker/Packaged app-Execution','Microsoft-Windows-TaskScheduler/Operational')){
        try{
            if(!(Get-WinEvent -ListLog $channel -ErrorAction Stop).IsEnabled){
                if($channel -eq 'Microsoft-Windows-TaskScheduler/Operational'){$probeTaskLogDisabled=$true}else{$channel}
            }
        }catch{$channel}
    })
    [pscustomobject]@{WindowsVersion=$os.Version;Architecture=[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString();NativeProcess=([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -eq [Runtime.InteropServices.RuntimeInformation]::OSArchitecture);Edition=[string]$version.EditionID;CspAvailable=$cspAvailable;CspClasses=$cspClasses;CspError=$cspError;PowerShellAvailable=[bool]$psAvailable;SelectedProvider=$null;ApplicationIdentityStatus=[string](Get-Service AppIDSvc -ErrorAction SilentlyContinue|Select-Object -ExpandProperty Status);Build=[int]$os.BuildNumber;Revision=[int]$version.UBR;BootTime=([DateTimeOffset]$os.LastBootUpTime).ToUniversalTime().ToString('o');ProductType=[int]$os.ProductType;Is64Bit=[Environment]::Is64BitProcess;PowerShellMajor=$PSVersionTable.PSVersion.Major;MissingCommands=$missing;ApplicationIdentityAvailable=($null -ne (Get-Service AppIDSvc -ErrorAction SilentlyContinue));PolicyReadable=$policyReadable;PolicyError=$policyError;EventLogEnabled=($missingLogs.Count -eq 0);MissingLogs=$missingLogs;ProbeTaskLogDisabled=$probeTaskLogDisabled;EnforcementVerified=$false}
}
function Assert-GManagerEnforcementEvidence($Evidence,$Capabilities,$Config) {
    if(!$Evidence.verified -or $Evidence.schema -ne 3 -or $Evidence.provider -ne $Capabilities.SelectedProvider -or $Evidence.playerSid -ne $Config.Client.PlayerSid -or $Evidence.clientVersion -ne $Config.Client.Version -or $Evidence.bootTime -ne $Capabilities.BootTime -or $Evidence.build -ne $Capabilities.Build -or $Evidence.revision -ne $Capabilities.Revision){throw 'Nedostaje važeća stvarna enforcement proba za ovaj boot, Windows build, nalog i verziju Client-a. Potreban je repair/recovery.'}
}
function Assert-GManagerWindowsCapabilities($Capabilities,[switch]$Basic) {
    # Edition and installed KB names are diagnostics, never evidence of enforcement.
    # KB5024351 is also superseded by cumulative updates; the live probe is authoritative.
    if($Capabilities.Build -lt 14393 -or $Capabilities.ProductType -ne 1 -or !$Capabilities.NativeProcess -or $Capabilities.PowerShellMajor -ne 5){throw 'Potreban je Windows 10 od build-a 14393 (primarni scenario je 22H2/19045) ili Windows 11 i Windows PowerShell 5.1.'}
    if($Basic){return}
    if(@($Capabilities.MissingCommands).Count){throw ('Nedostaju ugrađene Windows komponente: '+($Capabilities.MissingCommands -join ', '))}
    if(!$Capabilities.ApplicationIdentityAvailable -or (!$Capabilities.CspAvailable -and !$Capabilities.PowerShellAvailable) -or !$Capabilities.EventLogEnabled){throw "Nije potvrđena dostupnost Windows zaštite. CSP: $($Capabilities.CspError). PowerShell: $($Capabilities.PolicyError). AppIDSvc: $($Capabilities.ApplicationIdentityAvailable). Potrebni dnevnici događaja: $($Capabilities.MissingLogs -join ', ')."}
}
function Get-GManagerRestrictionMode($Config) {
    if($Config.PSObject.Properties['Restrictions'] -and $Config.Restrictions -and $Config.Restrictions.PSObject.Properties['Mode']){
        return $Config.Restrictions.Mode
    }
}
function Assert-GManagerStrictPlatform($Capabilities,$Config) {
    Assert-GManagerWindowsCapabilities $Capabilities
    if(!$Capabilities.CspAvailable){throw "Nedostaju CSP WMI interfejsi. $($Capabilities.CspError)"}
    foreach($name in @('Winmgmt','Schedule','EventLog')){
        if((Get-Service -Name $name -ErrorAction Stop).Status -ne 'Running'){throw "Servis $name nije aktivan."}
    }
    $machine=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    if($machine.PartOfDomain){throw 'Strict CSP zahteva samostalnu Windows stanicu.'}
    $admin=[string]$Config.Client.VerificationSid
    $adminIds=@((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)
    if(!$admin -or $admin -eq $Config.Client.PlayerSid -or $admin -notin $adminIds -or
        !(Get-LocalUser -SID ([Security.Principal.SecurityIdentifier]::new($admin))).Enabled){
        throw 'Potreban je zaseban aktivan lokalni administrator za oporavak.'
    }
}
function Get-GManagerStrictQualification($StateDirectory,$Capabilities,$Config) {
    $directory=Join-Path (Split-Path $StateDirectory -Parent) 'CspProbe'
    $path=Join-Path $directory 'probe-result.json'
    Assert-GManagerProtectedPath $path
    $report=Get-Content -LiteralPath $path -Raw -Encoding UTF8|ConvertFrom-Json
    $evidence=$report.evidence
    $release=Join-Path $Config.Client.InstallRoot 'release.json'
    if($report.collection -cne 'Exe' -or !$report.testPassed -or !$report.rollback -or $report.restoring -or $report.restartRequired -or
        $report.version -ne $Config.Client.Version -or $report.signingThumbprint -ine $Config.Package.SigningThumbprint -or
        !$report.PSObject.Properties['releaseSha256'] -or $report.releaseSha256 -ne (Get-FileHash -LiteralPath $release -Algorithm SHA256).Hash -or
        !$evidence.enforced -or $report.runId -ne $evidence.runId -or
        $evidence.windows.edition -ne $Capabilities.Edition -or $evidence.windows.build -ne $Capabilities.Build -or
        $evidence.windows.revision -ne $Capabilities.Revision -or
        $evidence.beforePlayer.result -ne 0 -or $evidence.beforeAdmin.result -ne 0 -or
        $evidence.activeAdmin.result -ne 0 -or $evidence.activeAdmin.sid -ne $Config.Client.VerificationSid -or
        $evidence.activePlayer.sid -ne $Config.Client.PlayerSid -or $evidence.activePlayer.result -ne 42 -or
        $evidence.activePlayer.event.id -ne 8004 -or $evidence.activePlayer.event.sid -ne $Config.Client.PlayerSid){
        throw 'Strict CSP zahteva uspešnu izolovanu interaktivnu EXE probu i potvrđen rollback na ovoj stanici.'
    }
    return $report.runId
}
function Assert-GManagerStrictAcceptance($Evidence,$Capabilities,$Config,$Group) {
    if($Evidence.schema -ne 1 -or $Evidence.provider -ne 'CSP' -or $Evidence.group -ne $Group -or
        $Evidence.playerSid -ne $Config.Client.PlayerSid -or $Evidence.adminSid -ne $Config.Client.VerificationSid -or
        $Evidence.build -ne $Capabilities.Build -or $Evidence.revision -ne $Capabilities.Revision -or
        $Evidence.edition -ne $Capabilities.Edition -or $Evidence.architecture -ne $Capabilities.Architecture -or
        $Evidence.signingThumbprint -ine $Config.Package.SigningThumbprint -or !$Evidence.probeRun -or !$Evidence.blockEvent.recordId){
        throw 'Strict CSP potvrda ne odgovara trenutnoj stanici ili CSP grupi. Potreban je lokalni oporavak.'
    }
}
function Read-GManagerPathList([string]$LiteralPath) {
    $json=Get-Content -Encoding UTF8 -LiteralPath $LiteralPath -Raw -ErrorAction Stop
    $document=ConvertFrom-Json -InputObject ('{"paths":'+$json+'}') -ErrorAction Stop
    $paths=$document.paths
    if(@($document.PSObject.Properties).Count -ne 1 -or $paths -isnot [array]){throw "Očekivan je JSON niz putanja u $LiteralPath."}
    foreach($path in $paths){
        if($path -isnot [string] -or [string]::IsNullOrWhiteSpace($path)){throw "Neispravan element niza putanja u $LiteralPath."}
    }
    return ,$paths
}
function Assert-GManagerProtectedPath([string]$Path,[switch]$Directory,[hashtable]$AncestorCache,$Item,[switch]$AncestorOnly) {
    if($Path -notmatch '^[A-Za-z]:\\' -or $Path.Substring(2) -match '[:*?"%/]|[. ]($|\\)'){throw "Nedozvoljena lokalna putanja: $Path"}
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $native=$null -ne $Item
    if(!$native){$Item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop}
    if($Directory -and $item -is [IO.FileInfo]){throw "Očekivan je direktorijum: $Path"}
    $first=$true;$checkedParents=@()
    while($item){
        if(!$first -and $null -ne $AncestorCache -and $AncestorCache.ContainsKey($item.FullName)){break}
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Reparse putanja nije dozvoljena: $($item.FullName)"}
        $acl=if($native){$item.GetAccessControl([Security.AccessControl.AccessControlSections]'Owner,Access')}else{Get-Acl -LiteralPath $item.FullName}
        if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted){throw "Putanja nije u pouzdanom vlasništvu: $($item.FullName)"}
        # InheritOnly ACEs do not grant access to this object. Ancestors may allow
        # creating unrelated files, but must not allow replacing this protected child.
        $mask=if($first -and !$AncestorOnly){0xD0156}else{0xD0040}
        foreach($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
            if(($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0){continue}
            if($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and ([int]$rule.FileSystemRights -band $mask)){throw "Putanja je upisiva neprivilegovanom nalogu: $($item.FullName)"}
        }
        if(!$first -or $Directory){$checkedParents+=$item.FullName}
        $first=$false
        $parent=[IO.Path]::GetDirectoryName($item.FullName)
        if(!$parent -or ($null -ne $AncestorCache -and $AncestorCache.ContainsKey($parent))){break}
        $item=if($native){[IO.DirectoryInfo]::new($parent)}else{Get-Item -LiteralPath $parent -Force}
    }
    if($null -ne $AncestorCache){foreach($parent in $checkedParents){$AncestorCache[$parent]=$true}}
}
function Get-GManagerDllPaths([string[]]$Applications,[string]$InstallRoot,[string]$StateDirectory) {
    $comparer=[StringComparer]::OrdinalIgnoreCase
    $roots=[Collections.Generic.HashSet[string]]::new($comparer)
    foreach($name in @('shell','service')){[void]$roots.Add([IO.Path]::GetFullPath((Join-Path $InstallRoot $name)))}
    foreach($app in $Applications){[void]$roots.Add([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($app)))}
    $files=[Collections.Generic.HashSet[string]]::new($comparer)
    $audited=[Collections.Generic.HashSet[string]]::new($comparer)
    $canaryRoot=[IO.Path]::GetFullPath((Join-Path $InstallRoot 'service\enforcement-probe'))+'\'
    $ancestors=@{}
    $count=0
    # Audit application trees first. An unsafe application entry is fatal, whereas
    # an unsafe Windows DLL must stay out of the list of exact exceptions.
    foreach($tree in @($roots)+@('System32','SysWOW64','WinSxS','Microsoft.NET','assembly')){
        $application=$roots.Contains($tree)
        $recursive=$application -or $tree -in @('WinSxS','Microsoft.NET','assembly')
        $root=if($application){$tree}else{Join-Path $env:WINDIR $tree}
        if(!$application -and ![IO.Directory]::Exists($root)){continue}
        $pending=[Collections.Generic.Stack[IO.DirectoryInfo]]::new()
        $pending.Push([IO.DirectoryInfo]::new($root))
        $scan=Start-GManagerOperation 'ScanDllDirectoryTree' -Root $root
        $beforeCount=$count;$beforeFiles=$files.Count
        try{
            while($pending.Count){
                $dir=$pending.Pop()
                if($application -and !$audited.Add($dir.FullName)){continue}
                try{Assert-GManagerProtectedPath $dir.FullName -Directory -Item $dir -AncestorCache $ancestors -AncestorOnly:(!$application)}
                catch{if($application){throw};continue}
                try{
                    foreach($item in $dir.EnumerateFileSystemInfos()){
                        if((++$count % 128) -eq 0 -and $gmanagerTrace -and [datetime]::UtcNow -ge $gmanagerTrace.deadline){throw [TimeoutException]::new('Istekao je rok za inventar DLL putanja.')}
                        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){
                            if($application){throw "Reparse putanja nije dozvoljena: $($item.FullName)"}
                            continue
                        }
                        if($item -is [IO.DirectoryInfo]){if($recursive){$pending.Push($item)};continue}
                        if($item.Extension -notin @('.dll','.ocx') -or $files.Contains($item.FullName)){continue}
                        if($item.FullName.StartsWith($canaryRoot,[StringComparison]::OrdinalIgnoreCase)){continue}
                        try{Assert-GManagerProtectedPath $item.FullName -Item $item -AncestorCache $ancestors}
                        catch{if($application){throw};continue}
                        [void]$files.Add($item.FullName)
                    }
                }catch [UnauthorizedAccessException]{if($application){throw}}
            }
        }catch{Complete-GManagerOperation $scan $_;throw}
        if($scan){$scan.record['entriesInspected']=$count-$beforeCount;$scan.record['pathsAdded']=$files.Count-$beforeFiles}
        Complete-GManagerOperation $scan
    }
    $result=[string[]]::new($files.Count)
    $files.CopyTo($result)
    [Array]::Sort($result,$comparer)
    return $result
}
function ConvertTo-GManagerCanonicalRule([string]$Xml) {
    Add-Type -AssemblyName System.Security
    [xml]$document=$Xml;$transform=[Security.Cryptography.Xml.XmlDsigC14NTransform]::new();$transform.LoadInput($document)
    $reader=[IO.StreamReader]::new($transform.GetOutput([IO.Stream]));try{$reader.ReadToEnd()}finally{$reader.Dispose()}
}
function Remove-GManagerOwnedRules([xml]$Policy,$Journal,[hashtable]$PreviousRules) {
    $affected=@{}
    foreach($id in @($Journal.owned)+@($Journal.pending)){
        $node=$Policy.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")
        if($node){
            if(!$Journal.ruleXml.ContainsKey($id) -or !(Test-GManagerRuleXml $node $Journal.ruleXml[$id])){throw 'G-Manager pravilo je promenjeno; administrator mora razrešiti konflikt.'}
            $affected[$node.ParentNode.Type]=$true
            if($null -ne $PreviousRules){
                $key=$node.ParentNode.Type+'|'+$node.LocalName+'|'+$node.UserOrGroupSid+'|'+$node.Action
                $PreviousRules[$key]=@{id=$id;xml=$Journal.ruleXml[$id]}
            }
            [void]$node.ParentNode.RemoveChild($node)
        }
    }
    foreach($type in @($Journal.modes.Keys)){
        if(!$affected.ContainsKey($type)){continue} # A previous restore/write may already have finished.
        $collection=$Policy.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='$type']")
        if(!$collection -or $collection.EnforcementMode -ne 'Enabled'){throw 'AppLocker enforcement mode je promenjen; odbijen je rollback tuđih podešavanja.'}
        if($Journal.modes[$type] -eq '__Absent' -and @($collection.SelectNodes('*')).Count -eq 0){[void]$collection.ParentNode.RemoveChild($collection)}
        elseif($Journal.modes[$type] -eq '__Absent'){$collection.SetAttribute('EnforcementMode','Enabled')} # Preserve newly added foreign enforcement.
        else{$collection.SetAttribute('EnforcementMode',[string]$Journal.modes[$type])}
    }
}
function Add-GManagerRule([xml]$Policy,$Collection,[string]$Sid,[string]$Effect,[string[]]$Paths,[switch]$Publisher) {
    $rule=$Policy.CreateElement($(if($Publisher){'FilePublisherRule'}else{'FilePathRule'}))
    $attributes=[ordered]@{Id=[guid]::NewGuid().ToString();Name='GManager.Client';Description='Owned by G-Manager Client';UserOrGroupSid=$Sid;Action=$Effect}
    foreach($entry in $attributes.GetEnumerator()){$rule.SetAttribute($entry.Key,$entry.Value)}
    $conditions=$Policy.CreateElement('Conditions')
    $condition=$Policy.CreateElement($(if($Publisher){'FilePublisherCondition'}else{'FilePathCondition'}))
    if($Publisher){
        foreach($name in @('PublisherName','ProductName','BinaryName')){$condition.SetAttribute($name,'*')}
        $range=$Policy.CreateElement('BinaryVersionRange');$range.SetAttribute('LowSection','0.0.0.0');$range.SetAttribute('HighSection','*');[void]$condition.AppendChild($range)
    }else{$condition.SetAttribute('Path','*')}
    [void]$conditions.AppendChild($condition);[void]$rule.AppendChild($conditions)
    if(@($Paths).Count){$exceptions=$Policy.CreateElement('Exceptions');foreach($path in $Paths){$condition=$Policy.CreateElement('FilePathCondition');$condition.SetAttribute('Path',$path);[void]$exceptions.AppendChild($condition)};[void]$rule.AppendChild($exceptions)}
    [void]$Collection.AppendChild($rule)
}
function Add-GManagerRestrictions([xml]$Policy,[string]$Sid,[string[]]$Executables,[string[]]$Dlls,[hashtable]$PreviousRules) {
    $modes=@{};$rules=@{}
    foreach($type in @('Exe','Script','Msi','Dll','Appx')){
        $collection=$Policy.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='$type']")
        if(!$collection){$modes[$type]='__Absent';$collection=$Policy.CreateElement('RuleCollection');$collection.SetAttribute('Type',$type);[void]$Policy.AppLockerPolicy.AppendChild($collection)}
        else{
            $modes[$type]=$collection.GetAttribute('EnforcementMode')
            if($collection.EnforcementMode -ne 'Enabled' -and @($collection.SelectNodes('*')).Count){throw 'Tuđa neaktivna/AuditOnly AppLocker pravila zahtevaju administratorsku pripremu. G-Manager ih neće uključiti.'}
        }
        $before=@($collection.SelectNodes('*')|ForEach-Object {$_.Id})
        if($before.Count -eq 0){Add-GManagerRule $Policy $collection 'S-1-1-0' 'Allow' @() -Publisher:($type -eq 'Appx')}
        $collection.SetAttribute('EnforcementMode','Enabled')
        $exceptions=@()
        if($type -eq 'Exe'){$exceptions=$Executables}
        if($type -eq 'Dll'){$exceptions=$Dlls}
        Add-GManagerRule $Policy $collection $Sid 'Deny' $exceptions -Publisher:($type -eq 'Appx')
        # For a newly created rule set, Everyone already includes the player.
        # Existing foreign collections retain their original allow decisions.
        foreach($node in $collection.SelectNodes('*')){
            if($node.Id -in $before){continue}
            $key=$type+'|'+$node.LocalName+'|'+$node.UserOrGroupSid+'|'+$node.Action
            $old=if($PreviousRules){$PreviousRules[$key]}
            if($old){
                $freshId=$node.Id
                $node.SetAttribute('Id',$old.id)
                $xml=$node.OuterXml
                if([string]::Equals($xml,$old.xml,[StringComparison]::Ordinal)){$rules[$old.id]=$old.xml;continue}
                $node.SetAttribute('Id',$freshId)
            }
            $rules[$node.Id]=$node.OuterXml
        }
    }
    return @{modes=$modes;rules=$rules}
}
function Test-GManagerRuleXml($Node,[string]$Expected){
    $actual=$Node.OuterXml
    if([string]::Equals($actual,$Expected,[StringComparison]::Ordinal)){return $true}
    return ((ConvertTo-GManagerCanonicalRule $actual) -ceq (ConvertTo-GManagerCanonicalRule $Expected))
}
function Assert-GManagerEffectivePolicy([xml]$Effective,$Rules) {
    foreach($id in $Rules.Keys){
        $node=$Effective.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")
        if(!$node -or $node.ParentNode.EnforcementMode -ne 'Enabled' -or !(Test-GManagerRuleXml $node $Rules[$id])){throw 'Efektivna Windows politika ne sadrži aktivno, neizmenjeno G-Manager pravilo. Proverite GPO/MDM konflikte i Windows ažuriranja.'}
    }
}
function New-GManagerCanaryMsi([string]$Prefix){
    # A metadata-only MSI has no files, custom actions or installation sequence.
    $installer=New-Object -ComObject WindowsInstaller.Installer
    $db=$installer.OpenDatabase($Prefix+'.msi',3)
    try{
        $sql='CREATE TABLE `Property` ( `Property` CHAR(72) NOT NULL, `Value` CHAR(0) NOT NULL LOCALIZABLE PRIMARY KEY `Property`)'
        $view=$db.OpenView($sql);$view.Execute();$view.Close();[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        $properties=@{ProductCode=[guid]::NewGuid().ToString('B').ToUpperInvariant();ProductName='G-Manager proba';Manufacturer='G-Manager';ProductLanguage='1033';ProductVersion='1.0.0'}
        foreach($key in $properties.Keys){
            $view=$db.OpenView("INSERT INTO Property (Property, Value) VALUES ('$key', '$($properties[$key])')")
            $view.Execute();$view.Close();[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
        }
        $summary=$db.SummaryInformation(5)
        $summary.Property(7)='Intel;1033';$summary.Property(9)=[guid]::NewGuid().ToString('B').ToUpperInvariant()
        $summary.Property(14)=200;$summary.Persist();[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary);$db.Commit()
    }finally{[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($db);[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)}
}
function New-GManagerCollectionCanaries($Config,[string]$Prefix){
    New-GManagerCanaryMsi $Prefix
    [IO.File]::WriteAllText($Prefix+'.vbs','WScript.Quit 73')
    # No player token can open this file until the SYSTEM coordinator identifies the scheduled verifier.
    $hostPath=$Prefix+'.host.exe'
    $acl=[Security.AccessControl.FileSecurity]::new()
    $acl.SetSecurityDescriptorSddlForm('O:SYG:SYD:P(A;;FA;;;SY)(A;;FA;;;BA)')
    $stream=[IO.File]::Create($hostPath,4096,[IO.FileOptions]::None,$acl)
    try{
        $source=[IO.File]::OpenRead((Join-Path $env:WINDIR 'System32\cscript.exe'))
        try{$source.CopyTo($stream)}finally{$source.Dispose()}
    }finally{$stream.Dispose()}
    foreach($name in @('Microsoft.WindowsCalculator','Microsoft.WindowsNotepad','Microsoft.WindowsAlarms','Microsoft.ScreenSketch')){
        $package=Get-AppxPackage -User $Config.Client.PlayerSid -Name $name|Select-Object -First 1
        if($package){
            $manifest=Get-AppxPackageManifest -Package $package.PackageFullName -User $Config.Client.PlayerSid
            $app=@($manifest.Package.Applications.Application)[0]
            [IO.File]::WriteAllText($Prefix+'.aumid',$package.PackageFamilyName+'!'+$app.Id)
            return $name
        }
    }
    throw 'Za stvarnu Appx probu je potreban registrovani Kalkulator, Beležnica, Sat ili Alatka za isecanje pod nalogom igrača.'
}
function Test-GManagerBlockEvent([string]$Log,[int]$Id,[datetime]$Since,[string]$Sid,[string]$Target,[string]$RuleId,[switch]$ReturnRecord,[switch]$ExactPath){
    $events=@(Get-WinEvent -FilterHashtable @{LogName=('Microsoft-Windows-AppLocker/'+$Log);Id=$Id;StartTime=$Since} -ErrorAction SilentlyContinue)
    foreach($event in $events){
        [xml]$xml=$event.ToXml()
        $user=$xml.SelectNodes("//*[local-name()='TargetUser' or local-name()='UserId' or local-name()='UserSid' or @Name='TargetUser' or @Name='UserId' or @Name='UserSid']")
        if(!$user.Count){$user=$xml.SelectNodes("//*[local-name()='Security']/@UserID")}
        if(!@($user|Where-Object {$_.InnerText -eq $Sid}).Count){continue}
        $fields=$xml.SelectNodes("//*[local-name()='UserData' or local-name()='EventData']//*[not(*)]")
        if($RuleId -and !@($fields|Where-Object {$_.InnerText.Trim('{}') -ieq $RuleId}).Count){continue}
        foreach($field in $fields){
            $value=$field.InnerText
            $resolved=$value
            if($ExactPath){
                $resolved=[Environment]::ExpandEnvironmentVariables($value.Replace('%OSDRIVE%', $env:SystemDrive))
            }
            if($resolved -ieq $Target -or (!$ExactPath -and ($value.EndsWith(('\'+$Target),[StringComparison]::OrdinalIgnoreCase) -or
                ($Id -eq 8022 -and $value.StartsWith(($Target+'_'),[StringComparison]::OrdinalIgnoreCase))))){
                if($ReturnRecord){return @{id=$Id;recordId=$event.RecordId;time=$event.TimeCreated.ToUniversalTime().ToString('o');sid=$Sid;target=$value;ruleId=$RuleId}}
                return $true
            }
        }
    }
    return $false
}
function Set-GManagerProbeTaskLog([bool]$Enabled){
    $name='Microsoft-Windows-TaskScheduler/Operational'
    $log=[Diagnostics.Eventing.Reader.EventLogConfiguration]::new($name)
    try{
        if($log.IsEnabled -ne $Enabled){$log.IsEnabled=$Enabled;$log.SaveChanges()}
    }finally{$log.Dispose()}
    if((Get-WinEvent -ListLog $name -ErrorAction Stop).IsEnabled -ne $Enabled){throw 'Stanje dnevnika Task Scheduler nije potvrđeno.'}
}
function Grant-GManagerProbeLogon($Config,[string]$Exe,[string]$TaskName,[string]$Nonce,[datetime]$Started) {
    $xpath="*[System[EventID=129] and EventData[Data[@Name='TaskName']='\$TaskName']]"
    $launch=Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -FilterXPath $xpath -MaxEvents 1 -ErrorAction SilentlyContinue
    if(!$launch -or $launch.TimeCreated -lt $Started){return $false}
    $record=[xml]$launch.ToXml()
    $verifierPid=($record.Event.EventData.Data|Where-Object Name -eq 'ProcessID').'#text'
    & $Exe --authorize-probe $Config.Client.PlayerSid $Nonce $verifierPid ($launch.TimeCreated.ToUniversalTime().Ticks)
    if($LASTEXITCODE -ne 0){throw 'Identitet zakazane probe nije potvrđen.'}
    return $true
}
function Resolve-GManagerTaskAccount([string]$Sid) {
    $identifier=[Security.Principal.SecurityIdentifier]::new($Sid)
    $account=$identifier.Translate([Security.Principal.NTAccount])
    if($account.Translate([Security.Principal.SecurityIdentifier]).Value -ne $Sid){throw "Identitet zakazanog zadatka nije potvrđen za $Sid."}
    return $account.Value
}
function Invoke-GManagerPlayerTask($TaskName,$Sid,$Action,$Settings,[scriptblock]$Observe,[switch]$Interactive) {
    $registered=$false
    $failure=$null
    $started=Get-Date
    try{
        $account=Resolve-GManagerTaskAccount $Sid
        $logonType=if($Interactive){'Interactive'}else{'S4U'}
        $expectedLogonTypes=if($Interactive){@('Interactive','InteractiveToken','3')}else{@('S4U','2')}
        $userId=if($Interactive){$Sid}else{$account}
        $principal=New-ScheduledTaskPrincipal -UserId $userId -LogonType $logonType -RunLevel Limited
        Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -Action $Action -Principal $principal -Settings $Settings -ErrorAction Stop|Out-Null
        $registered=$true
        $actual=(Get-ScheduledTask -TaskPath '\' -TaskName $TaskName).Principal
        $actualSid=$Sid
        if($actual.UserId -notin @($account,$Sid)){
            $actualSid=([Security.Principal.NTAccount]::new($actual.UserId)).Translate([Security.Principal.SecurityIdentifier]).Value
        }
        if($actualSid -ne $Sid -or [string]$actual.LogonType -notin $expectedLogonTypes -or [string]$actual.RunLevel -notin @('Limited','0')){
            throw "Registrovani principal zadatka $TaskName ne odgovara očekivanom nalogu $Sid ($logonType, Limited)."
        }
        $started=Get-Date
        try{Start-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop}catch{
            if($Interactive -and ($_.FullyQualifiedErrorId -like '*0x80041320*' -or ('{0:X8}' -f $_.Exception.HResult) -eq '80041320')){
                throw [InvalidOperationException]::new("Za verifikaciju je potrebna prijavljena Windows sesija za $Sid.",$_.Exception)
            }
            throw
        }
        & $Observe
    }catch{
        $failure=$_
        $failure.Exception.Data['task']=$TaskName
        $failure.Exception.Data['targetSid']=$Sid
        try{
            $failure.Exception.Data['taskResult']=(Get-ScheduledTaskInfo -TaskPath '\' -TaskName $TaskName -ErrorAction Stop).LastTaskResult
        }catch{}
        try{
            $xpath="*[EventData[Data[@Name='TaskName']='\$TaskName']]"
            $events=Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -FilterXPath $xpath -MaxEvents 8 -ErrorAction Stop
            $failure.Exception.Data['taskEvents']=@($events|Where-Object TimeCreated -ge $started.AddSeconds(-1)|Select-Object TimeCreated,Id,RecordId)
        }catch{}
        throw
    }finally{
        if($registered){
            try{
                if((Get-ScheduledTask -TaskPath '\' -TaskName $TaskName).State -eq 'Running'){Stop-ScheduledTask -TaskPath '\' -TaskName $TaskName}
                Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false
            }catch{
                if(!$failure){throw}
                $failure.Exception.Data['cleanupError']=$_.Exception.Message
            }
        }
    }
}
function Invoke-GManagerEnforcementProbe($Config,[string]$Nonce,[string]$Package,[int]$TimeoutSeconds=50) {
    $taskName='GManagerClientProbe-'+$Nonce
    $exe=Join-Path $Config.Client.InstallRoot 'service\GManager.Client.Service.exe'
    $action=New-ScheduledTaskAction -Execute $exe -Argument ('--enforcement-probe '+$Config.Client.PlayerSid+' '+$Nonce)
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Invoke-GManagerPlayerTask $taskName $Config.Client.PlayerSid $action $settings {
        $deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        $authorized=$false
        do{
            if(!$authorized){
                $authorized=Grant-GManagerProbeLogon $Config $exe $taskName $Nonce $started
            }
            Start-Sleep -Milliseconds 250
            $info=Get-ScheduledTaskInfo -TaskPath '\' -TaskName $taskName
            if($info.LastRunTime -ge $started.AddSeconds(-1) -and (Get-ScheduledTask -TaskPath '\' -TaskName $taskName).State -eq 'Ready' -and $info.LastTaskResult -notin @(267009,267011,267045)){break}
        }while([DateTime]::UtcNow -lt $deadline)
        if(!$authorized -or $info.LastRunTime -lt $started.AddSeconds(-1) -or $info.LastTaskResult -ne 0 -or (Get-ScheduledTask -TaskPath '\' -TaskName $taskName).State -ne 'Ready'){throw "Stvarni AppLocker test pod nalogom igrača nije uspeo (Task result $($info.LastTaskResult)). Proverite AppIDSvc, ažuriranja uključujući KB5024351 i S4U/batch-logon prava. Instalacija nije bezbedno potvrđena."}
        $checks=@(
            @('EXE and DLL',8004,($Nonce+'.exe')),@('EXE and DLL',8004,($Nonce+'.dll')),
            @('MSI and Script',8007,($Nonce+'.vbs')),@('MSI and Script',8007,($Nonce+'.msi')),
            @('Packaged app-Execution',8022,$Package)
        )
        foreach($check in $checks){
            for($attempt=0;$attempt -lt 10;$attempt++){
                if(Test-GManagerBlockEvent $check[0] $check[1] $started $Config.Client.PlayerSid $check[2]){break}
                Start-Sleep -Milliseconds 250
            }
            if($attempt -eq 10){throw "Nedostaje događaj $($check[1]) za $($check[2]) pod nalogom igrača."}
        }
    }
}

function Get-GManagerStartupInventory([string]$Sid,$Config) {
    if($Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$'){throw 'Neispravan SID za proveru prijave.'}
    $hive="Registry::HKEY_USERS\$Sid"
    if(!(Test-Path -LiteralPath $hive)){throw 'Korisnički registar nije učitan.'}
    $result=[ordered]@{}
    foreach($key in @('Software\Microsoft\Windows\CurrentVersion\Run','Software\Microsoft\Windows\CurrentVersion\RunOnce','Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run','Software\Microsoft\Windows NT\CurrentVersion\Winlogon','Environment','Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders')){
        $path=Join-Path $hive $key
        if(Test-Path -LiteralPath $path){
            $item=Get-Item -LiteralPath $path
            foreach($name in ($item.GetValueNames()|Sort-Object)){
                $result["$key\$name"]=@($item.GetValueKind($name).ToString(),$item.GetValue($name,$null,'DoNotExpandEnvironmentNames'))
            }
        }
    }
    $helper=Join-Path $Config.Client.InstallRoot 'service\GManager.Client.Service.exe'
    $digest=& $helper --startup-digest $Sid
    if($LASTEXITCODE -ne 0 -or $digest -notmatch '^(ABSENT|[A-F0-9]{64})$'){throw 'Sadržaj korisničkog Startup direktorijuma nije potvrđen.'}
    $result['Startup']=$digest
    $user=([Security.Principal.SecurityIdentifier]::new($Sid)).Translate([Security.Principal.NTAccount]).Value
    foreach($task in (Get-ScheduledTask|Where-Object {$_.Principal.UserId -in @($Sid,$user,$user.Split('\')[-1])}|Sort-Object TaskPath,TaskName)){
        $result['Task\'+$task.TaskPath+$task.TaskName]=Export-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName
    }
    return (ConvertTo-Json $result -Depth 8 -Compress)
}
function Get-GManagerForeignPolicyStamp([string]$Group,[switch]$RejectForeignCsp,[switch]$RejectGroupPolicy,[ValidateRange(1,2)][int]$FormatVersion=1,[string]$IsolatedType) {
    $entries=[Collections.Generic.List[string]]::new()
    $namespace='root\cimv2\mdm\dmmap'
    foreach($suffix in @('ApplicationLaunchRestrictions01_EXE03','DLL03','MSI03','Script03','ApplicationLaunchRestrictions01_StoreApps03')){
        try{
            $class='MDM_AppLocker_'+$suffix
            $span=Start-GManagerOperation 'EnumerateForeignInstances' $class $suffix
            try{
                $seconds=180
                if($gmanagerTrace){
                    $seconds=[int][Math]::Min($seconds,[Math]::Ceiling(($gmanagerTrace.deadline-[datetime]::UtcNow).TotalSeconds))
                    if($seconds -le 0){throw [TimeoutException]::new('CIM inventory deadline expired.')}
                }
                $rows=Get-CimInstance -Namespace $namespace -ClassName $class -OperationTimeoutSec $seconds -ErrorAction Stop
            }
            catch{Complete-GManagerOperation $span $_;throw}
            Complete-GManagerOperation $span
            foreach($row in $rows){
                $ourParent=$row.ParentID -eq ('./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-'+$Group)
                if($IsolatedType -and $ourParent){
                    $selected=@{Exe='ApplicationLaunchRestrictions01_EXE03';Dll='DLL03';Script='Script03';Msi='MSI03';Appx='ApplicationLaunchRestrictions01_StoreApps03'}[$IsolatedType]
                    $key=@{Exe='EXE';Dll='DLL';Script='Script';Msi='MSI';Appx='StoreApps'}[$IsolatedType]
                    if($selected -ne $suffix -or $row.InstanceID -cne $key){throw 'Unexpected sibling instance in isolated group.'}
                }
                if(!$ourParent){
                    if($RejectForeignCsp -and !$IsolatedType -and ($row.Policy -or $row.EnforcementMode)){throw 'Postojeća MDM AppLocker politika zahteva proveru administratora.'}
                    if($IsolatedType -and $RejectForeignCsp -and @($row.CimInstanceProperties|Where-Object {$_.Name -notin @('ParentID','InstanceID') -and $null -ne $_.Value -and [string]$_.Value -ne ''}).Count){throw 'Postojeća MDM AppLocker politika zahteva proveru administratora. Primena je zaustavljena.'}
                    $entries.Add("$($row.ParentID)|$($row.InstanceID)|$($row.Policy)")
                    if($FormatVersion -eq 2){
                        foreach($property in $row.CimInstanceProperties){
                            if($property.Name -notin @('Policy','InstanceID','ParentID')){
                                $entries.Add("$class|$($row.ParentID)|$($row.InstanceID)|$($property.Name)|$($property.Value)")
                            }
                        }
                    }
                }
            }
        }catch [Microsoft.Management.Infrastructure.CimException]{
            if($IsolatedType -or $_.Exception.StatusCode -notin @('InvalidNamespace','InvalidClass','NotFound')){throw}
        }
    }
    $root='HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    if(Test-Path -LiteralPath $root){
        $keys=@(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction Stop)
        if($RejectGroupPolicy -or $IsolatedType){$keys+=Get-Item -LiteralPath $root -ErrorAction Stop}
        foreach($key in $keys){
            if($RejectGroupPolicy -and $key.GetValueNames().Count){throw 'Postojeća lokalna ili domenska AppLocker politika može biti proširena CSP pravilom. Primena je zaustavljena.'}
            foreach($name in $key.GetValueNames()){$entries.Add("$($key.Name)|$name|$($key.GetValue($name))")}
        }
    }
    $entries.Sort([StringComparer]::Ordinal)
    $sha=[Security.Cryptography.SHA256]::Create()
    try{return [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($entries -join [char]0))))}finally{$sha.Dispose()}
}
function Assert-GManagerDesktopRecovery($Config,[string]$StateDirectory){
    $record=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'administrative-desktop.json') -Raw|ConvertFrom-Json
    if($record.playerSid -ne $Config.Client.PlayerSid -or [DateTimeOffset]::Parse($record.deadline) -le [DateTimeOffset]::UtcNow){throw 'Dozvola za radnu površinu je istekla.'}
    Assert-GManagerRecoveryTask $StateDirectory
}
function Test-GManagerPlayerExplorer([string]$Sid){
    $expected=Join-Path $env:WINDIR 'explorer.exe'
    foreach($process in Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -OperationTimeoutSec 10 -ErrorAction Stop){
        if($process.SessionId -gt 0 -and $process.ExecutablePath -eq $expected){
            $owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -OperationTimeoutSec 10 -ErrorAction Stop
            if($owner.ReturnValue -eq 0 -and $owner.Sid -eq $Sid){return $true}
        }
    }
    return $false
}
function Assert-GManagerRecoveryTask([string]$StateDirectory){
    if((Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
        $task=Get-ScheduledTask -TaskName GManagerCspProbeRollback -ErrorAction Stop
        $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json')|ConvertFrom-Json
        $run=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'probe-result.json')|ConvertFrom-Json
        $tool=Join-Path $config.Client.InstallRoot 'Test-CspCompatibility.ps1'
        $expectedExe=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+$tool+'" -Rollback -RunId '+([guid]$run.runId).ToString()
        if($run.PSObject.Properties.Name -contains 'signingThumbprint'){
            $expectedExe=Join-Path $config.Client.InstallRoot 'service\GManager.Client.Service.exe'
            $arguments='--csp-probe-watchdog '+([guid]$run.runId).ToString()
        }
        if($task.State -eq 'Disabled' -or !$task.Settings.Enabled -or !$task.Settings.StartWhenAvailable -or $task.Settings.DisallowStartIfOnBatteries -or $task.Settings.StopIfGoingOnBatteries -or
            $task.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or @($task.Actions).Count -ne 1 -or
            $task.Actions[0].Execute -ne $expectedExe -or $task.Actions[0].Arguments -ne $arguments -or
            !@($task.Triggers|Where-Object {$_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger'}).Count -or
            !@($task.Triggers|Where-Object {$_.Enabled -and $_.Repetition -and $_.Repetition.Interval -eq 'PT5M'}).Count){throw 'Nezavisni rollback probne transakcije nije spreman.'}
        return
    }
    $task=Get-ScheduledTask -TaskName GManagerClientRecovery -ErrorAction Stop
    $arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+(Join-Path $StateDirectory 'recovery\gmanagerctl.ps1')+'" watchdog'
    if($task.State -eq 'Disabled' -or !$task.Settings.Enabled -or $task.Settings.DisallowStartIfOnBatteries -or $task.Settings.StopIfGoingOnBatteries -or $task.Principal.UserId -notin @('SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM') -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -or $task.Actions[0].Arguments -ne $arguments -or !@($task.Triggers|Where-Object {$_.Enabled -and $_.Repetition -and $_.Repetition.Interval -eq 'PT1M'}).Count){throw 'Nezavisni SYSTEM oporavak nije spreman.'}
    if(!@($task.Triggers|Where-Object {$_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger'}).Count){throw 'SYSTEM oporavak pri pokretanju nije spreman.'}
}
function Test-GManagerDesktopTaskCompletion($TaskName,[datetime]$Started,$Sid,$Account,$Executable) {
    $xpath="*[System[EventID=100 or EventID=201 or EventID=102] and EventData[Data[@Name='TaskName']='\$TaskName']]"
    $records=@(Get-WinEvent -LogName 'Microsoft-Windows-TaskScheduler/Operational' -FilterXPath $xpath -ErrorAction SilentlyContinue |
        Where-Object {$_.TimeCreated -ge $Started} | ForEach-Object {
            $fields=@{}
            foreach($field in ([xml]$_.ToXml()).Event.EventData.Data){$fields[$field.Name]=$field.InnerText}
            @{id=$_.Id;recordId=$_.RecordId;fields=$fields}
        })
    foreach($launch in $records){
        $instance=$launch.fields['InstanceId']
        if($launch.id -ne 100 -or !$instance -or $launch.fields['UserContext'] -notin @($Sid,$Account)){continue}
        foreach($action in $records){
            if($action.id -ne 201 -or $action.recordId -le $launch.recordId -or $action.fields['TaskInstanceId'] -ne $instance -or
                $action.fields['ActionName'] -ne $Executable -or $action.fields['ResultCode'] -ne '0'){continue}
            if(@($records|Where-Object {$_.id -eq 102 -and $_.recordId -gt $action.recordId -and $_.fields['InstanceId'] -eq $instance}).Count){return $true}
        }
    }
    return $false
}
function Confirm-GManagerFinalPolicy($Config,[string]$Nonce,[switch]$OtherUser,[switch]$Desktop,[switch]$Interactive,[string]$RuleId) {
    # The service helper was temporarily allowed during the full test. It must now be denied.
    # Running it with an invalid probe nonce is side-effect free if access is unexpectedly allowed.
    $sid=$Config.Client.PlayerSid
    $file=Join-Path $Config.Client.InstallRoot 'service\GManager.Client.Service.exe'
    $action=New-ScheduledTaskAction -Execute $file -Argument '--enforcement-probe'
    if($OtherUser){
        if($Config.Client.PSObject.Properties.Name -contains 'VerificationSid'){$sid=$Config.Client.VerificationSid}
        else{
            $adminIds=@((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)
            $sid=(Get-LocalUser|Where-Object {$_.Enabled -and $_.SID.Value -in $adminIds}|Select-Object -First 1).SID.Value
        }
        if(!$sid -or $sid -eq $Config.Client.PlayerSid){throw 'Nedostaje drugi Windows nalog za proveru.'}
    }
    if($OtherUser -or $Desktop){$action=New-ScheduledTaskAction -Execute (Join-Path $env:WINDIR 'System32\whoami.exe')}
    $task='GManagerClientProbe-'+$Nonce
    $settings=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 1)
    Invoke-GManagerPlayerTask $task $sid $action $settings -Interactive:$Interactive -Observe {
        $start=$started
        $limit=[DateTime]::UtcNow.AddSeconds(20)
        do{
            Start-Sleep -Milliseconds 250
            $info=Get-ScheduledTaskInfo -TaskPath '\' -TaskName $task
            if($Interactive -and ('{0:X8}' -f $info.LastTaskResult) -eq '80041320'){
                throw "Za verifikaciju je potrebna prijavljena Windows sesija za $sid."
            }
            if($info.LastRunTime -ge $start.AddSeconds(-1) -and $info.LastTaskResult -notin @(267009,267011,267045) -and (Get-ScheduledTask -TaskPath '\' -TaskName $task).State -eq 'Ready'){
                if($OtherUser -or $Desktop){
                    if($info.LastTaskResult -eq 0){return}
                    throw "Provera whoami.exe za $sid završila se sa 0x$('{0:X8}' -f $info.LastTaskResult)."
                }
                if(!$OtherUser -and !$Desktop -and $info.LastTaskResult -ne 0){
                    $target=if($RuleId){$file}else{'GManager.Client.Service.exe'}
                    $event=Test-GManagerBlockEvent 'EXE and DLL' 8004 $start $sid $target $RuleId -ReturnRecord -ExactPath:([bool]$RuleId)
                    if($event){if($RuleId){return $event};return}
                }
            }
        }while([DateTime]::UtcNow -lt $limit)
        if($Interactive -and $Desktop -and (Get-ScheduledTask -TaskPath '\' -TaskName $task).State -eq 'Ready' -and
            (Test-GManagerDesktopTaskCompletion $task $start $sid $account (Join-Path $env:WINDIR 'System32\whoami.exe'))){return}
        throw "Završna provera pristupa za SID $sid nije uspela."
    }
}
function Invoke-GManagerApplicationIdentitySc([string]$Start) {
    & "$env:WINDIR\System32\sc.exe" config AppIDSvc start= $Start|Out-Null
    return $LASTEXITCODE
}
function Set-GManagerApplicationIdentityStartup {
    param([ValidateSet('auto','delayed-auto','demand','disabled')][string]$Start,[switch]$Restore)
    $result=Invoke-GManagerApplicationIdentitySc $Start
    if($result -eq 0){return $false}
    if(!$Restore){throw 'Application Identity startup konfiguracija nije sačuvana.'}
    # Windows protects AppIDSvc and may reject changing Auto back to Manual via SCM.
    # Only the uninstall ownership/conflict checks authorize this exact-value undo.
    # Persist the original startup for the next boot; never disable/stop the live engine.
    $key='HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
    $value=switch($Start){'auto'{2}'delayed-auto'{2}'demand'{3}'disabled'{4}}
    Set-ItemProperty -LiteralPath $key -Name Start -Value ([int]$value)
    if($Start -eq 'delayed-auto'){New-ItemProperty -LiteralPath $key -Name DelayedAutoStart -PropertyType DWord -Value 1 -Force|Out-Null}
    elseif((Get-ItemProperty -LiteralPath $key).PSObject.Properties.Name -contains 'DelayedAutoStart'){Set-ItemProperty -LiteralPath $key -Name DelayedAutoStart -Value 0}
    if((Get-ItemProperty -LiteralPath $key).Start -ne $value){throw 'Originalni AppIDSvc startup nije vraćen ni za sledeći restart.'}
    return $true
}
function Disconnect-GManagerPlayerSessions([string]$Sid) {
    if($Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$'){throw 'Neispravan player SID za fail-closed odjavu.'}
    if(-not ('GManager.PolicySessions' -as [type])){
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; namespace GManager { public static class PolicySessions { [DllImport("wtsapi32.dll",SetLastError=true)] public static extern bool WTSLogoffSession(IntPtr server,int session,bool wait); } }'
    }
    $sessions=@()
    foreach($process in Get-CimInstance Win32_Process){
        if($process.SessionId -le 0){continue}
        $owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
        if($owner -and $owner.Sid -eq $Sid){$sessions+=[int]$process.SessionId}
    }
    foreach($session in @($sessions|Sort-Object -Unique)){
        if(![GManager.PolicySessions]::WTSLogoffSession([IntPtr]::Zero,$session,$true)){throw 'Fail-closed odjava igrača nije uspela.'}
    }
}
function Remove-GManagerProbeArtifacts($Config,[string]$Nonce) {
    $parsed=[guid]::Empty
    if(![guid]::TryParseExact($Nonce,'N',[ref]$parsed)){throw 'Neispravan ownership zapis enforcement probe.'}
    $taskName='GManagerClientProbe-'+$Nonce
    $task=try{Get-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction Stop}catch{
        if($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*'){throw}
        $null
    }
    if($task){Stop-ScheduledTask -TaskPath '\' -TaskName $taskName -ErrorAction SilentlyContinue;Unregister-ScheduledTask -TaskPath '\' -TaskName $taskName -Confirm:$false}
    foreach($extension in @('.exe','.dll','.msi','.vbs','.host.exe','.aumid')){
        $path=Join-Path $Config.Client.InstallRoot ('service\enforcement-probe\'+$Nonce+$extension)
        if(Test-Path -LiteralPath $path){Assert-GManagerProtectedPath $path;Remove-Item -LiteralPath $path -Force}
    }
}
function Get-GManagerFailureDetail($Failure,[string]$Stage){
    $invocation=$Failure.InvocationInfo
    $origin=([string]$Failure.ScriptStackTrace -split "[`r`n]")[0]
    $detail=@{phase=$Stage;exceptionType=$Failure.Exception.GetType().FullName;hresult=('0x{0:X8}' -f $Failure.Exception.HResult)
        errorId=$Failure.FullyQualifiedErrorId;stack=$Failure.ScriptStackTrace;actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        function=$origin;file=$invocation.ScriptName;line=$invocation.ScriptLineNumber;command=$invocation.InvocationName;operation=$Failure.CategoryInfo.Activity}
    foreach($key in @('task','targetSid','taskResult','taskEvents','cleanupError')){
        if($Failure.Exception.Data.Contains($key)){$detail[$key]=$Failure.Exception.Data[$key]}
    }
    return $detail
}
function Write-GManagerPolicyJson([string]$Path,$Value) {
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 30 -Compress))
    $stream=[IO.FileStream]::new($Path+'.tmp',[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    for($attempt=0;;$attempt++){
        try{
            if(Test-Path -LiteralPath $Path){[IO.File]::Replace($Path+'.tmp',$Path,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($Path+'.tmp',$Path)}
            break
        }catch [IO.IOException]{if($attempt -ge 9){throw};Start-Sleep -Milliseconds 25}
    }
}
function Read-GManagerIsolatedInstance($Directory,$Group,$Type,$Stage,[xml]$Expected){
    $classes=@{Exe='ApplicationLaunchRestrictions01_EXE03';Dll='DLL03';Script='Script03';Msi='MSI03';Appx='ApplicationLaunchRestrictions01_StoreApps03'}
    $instance=@{Exe='EXE';Dll='DLL';Script='Script';Msi='MSI';Appx='StoreApps'}[$Type]
    $class='MDM_AppLocker_'+$classes[$Type]
    $parent='./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-'+$Group
    $span=Start-GManagerOperation ('IndependentEnumeration-'+$Stage) $class $Type $instance
    try{
        $remaining=[int][Math]::Ceiling(($gmanagerTrace.deadline-[datetime]::UtcNow).TotalSeconds)
        if($remaining -lt 1){throw [TimeoutException]::new('CIM deadline expired.')}
        $rows=@(Get-CimInstance -Namespace 'root\cimv2\mdm\dmmap' -ClassName $class -OperationTimeoutSec ([Math]::Min(90,$remaining)) -ErrorAction Stop)
        $snapshot=@(foreach($row in $rows){
            $props=[ordered]@{}
            foreach($p in $row.CimInstanceProperties){$props[$p.Name]=@{type=[string]$p.CimType;flags=[string]$p.Flags;value=$p.Value}}
            @{path=[string]$row.CimSystemProperties.Path;parent=$row.ParentID;instance=$row.InstanceID;properties=$props}
        })
        Write-GManagerPolicyJson (Join-Path $Directory ("instance-"+$Stage+".json")) @{runId=$Group;collection=$Type;class=$class;rows=$snapshot}
    }catch{Complete-GManagerOperation $span $_;throw}
    Complete-GManagerOperation $span
    $span=Start-GManagerOperation ('IndependentVerification-'+$Stage) $class $Type $instance
    try{
        $mine=@($rows|Where-Object ParentID -eq $parent)
        if(!$Expected){
            if($mine.Count){throw 'The isolated group is not empty.'}
        }else{
            if($mine.Count -ne 1 -or $mine[0].InstanceID -cne $instance){throw 'Actual CSP keys differ from the expected collection.'}
            $value=[string]$mine[0].Policy
            if(!$value.TrimStart().StartsWith('<')){$value=[Net.WebUtility]::HtmlDecode($value)}
            [xml]$actual=$value
            $span.record.xmlBytes=[Text.Encoding]::UTF8.GetByteCount($value)
            $span.record.ruleCount=$actual.DocumentElement.SelectNodes('*').Count
            $reference=$Expected.DocumentElement.FirstChild.CloneNode($true)
            foreach($r in @($reference.SelectNodes('*'))){
                $found=@($actual.DocumentElement.SelectNodes('*')|Where-Object {$_.GetAttribute('Id') -ceq $r.GetAttribute('Id')})
                if($found.Count -ne 1 -or !(Test-GManagerRuleXml $found[0] $r.OuterXml)){throw 'Independent CSP rule mismatch.'}
                [void]$actual.DocumentElement.RemoveChild($found[0])
                [void]$reference.RemoveChild($r)
            }
            if(!(Test-GManagerRuleXml $actual.DocumentElement $reference.OuterXml)){throw 'Independent CSP XML mismatch.'}
        }
    }catch{Complete-GManagerOperation $span $_;throw}
    Complete-GManagerOperation $span
}
function Invoke-GManagerIsolatedWitness($Config,$Entry,$Sid,[switch]$Blocked){
    $nonce=([guid]$Entry.group).ToString('N')
    $name='GManagerClientProbe-'+$nonce
    $exe=Join-Path $Config.Client.InstallRoot 'service\GManager.Client.Service.exe'
    $action=New-ScheduledTaskAction -Execute $exe -Argument ("--collection-canary $Sid $nonce "+$Entry.collection)
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $span=Start-GManagerOperation 'InteractiveCanary' '' $Entry.collection
    try{
        $witness=Invoke-GManagerPlayerTask $name $Sid $action $settings -Interactive -Observe {
            $limit=(Get-Date).AddSeconds(35)
            do{
                Start-Sleep -Milliseconds 250
                $info=Get-ScheduledTaskInfo -TaskPath '\' -TaskName $name
                $ready=(Get-ScheduledTask -TaskPath '\' -TaskName $name).State -eq 'Ready' -and $info.LastRunTime -ge $started.AddSeconds(-1) -and $info.LastTaskResult -notin @(267009,267011,267045)
            }until($ready -or (Get-Date) -ge $limit -or [datetime]::UtcNow -ge $gmanagerTrace.deadline)
            if(!$ready){throw "Interactive canary timed out for $Sid."}
            $rc=$info.LastTaskResult
            $event=$null
            if($Blocked){
                if($rc -ne 42 -and !($Entry.collection -eq 'Script' -and $rc -eq 44)){
                    $errorDetail=[InvalidOperationException]::new("Canary was not denied ($rc).")
                    if($rc -in @(0,43)){$errorDetail.Data['propagation']=$true}
                    throw $errorDetail
                }
                for($i=0;$i -lt 12 -and !$event;$i++){
                    $event=Test-GManagerBlockEvent $Entry.log $Entry.eventId $started $Sid $Entry.target $Entry.ruleId -ReturnRecord
                    if(!$event){Start-Sleep -Milliseconds 250}
                }
                if(!$event){throw 'No AppLocker block event for the exact target, rule and SID.'}
            }elseif($rc -ne 0){
                if($Entry.collection -ne 'Msi' -or $rc -ne 43){
                    $errorDetail=[InvalidOperationException]::new("Positive canary failed for $Sid ($rc).")
                    if($rc -in @(42,44)){$errorDetail.Data['propagation']=$true}
                    throw $errorDetail
                }
                if($Entry.phase -eq 'Active'){
                    $event=Test-GManagerBlockEvent $Entry.log 8005 $started $Sid $Entry.target -ReturnRecord
                    if(!$event){throw 'Windows Installer did not confirm an allowed package.'}
                }
            }
            @{sid=$Sid;task=$name;started=$started.ToUniversalTime().ToString('o');result=$rc;event=$event}
        }
    }catch{Complete-GManagerOperation $span $_;throw}
    Complete-GManagerOperation $span
    return $witness
}
function Confirm-GManagerIsolatedWitness($Config,$Entry,$Sid,[switch]$Blocked){
    # The engine may publish or withdraw a collection after its CIM readback.
    # Retry only an actual behavioral observation, never the policy write.
    $limit=[datetime]::UtcNow.AddSeconds(30)
    do{
        try{return Invoke-GManagerIsolatedWitness $Config $Entry $Sid -Blocked:$Blocked}
        catch{
            if(!$_.Exception.Data.Contains('propagation') -or [datetime]::UtcNow -ge $limit -or [datetime]::UtcNow -ge $gmanagerTrace.deadline){throw}
            Start-Sleep -Milliseconds 500
        }
    }while($true)
}
function Get-GManagerProbeService {
    $svc=Get-CimInstance -ClassName Win32_Service -Filter "Name='AppIDSvc'" -OperationTimeoutSec 20 -ErrorAction Stop
    if(!$svc -or $svc.State -notin @('Running','Stopped')){throw 'AppIDSvc is not in a stable state.'}
    return @{state=$svc.State;start=$svc.StartMode}
}
function Invoke-GManagerIsolatedCollection($Action,$Directory,$Run){
    $type=$Run.collection
    if($type -cnotin @('Exe','Dll','Script','Msi','Appx')){throw 'Invalid isolated collection.'}
    $group=([guid]$Run.runId).ToString()
    $nonce=([guid]$group).ToString('N')
    $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $Directory 'client.json')|ConvertFrom-Json
    $player=$config.Client.PlayerSid
    $admin=$config.Client.VerificationSid
    $adapter=New-GManagerPolicyProvider CSP $Directory $config
    if(!$adapter.CommandFiles -or $admin -eq $player){throw 'Independent administrator and isolated bridge required.'}
    $path=Join-Path $Directory 'policy-journal.json'
    $restoredPath=Join-Path $Directory 'probe-restored.json'
    $root=Join-Path $config.Client.InstallRoot 'service\enforcement-probe'
    $prefix=Join-Path $root $nonce
    $extension=@{Exe='.exe';Dll='.dll';Script='.vbs';Msi='.msi';Appx='.aumid'}[$type]
    $target=$prefix+$extension
    if($Action -eq 'Remove'){
        if(!(Test-Path -LiteralPath $path)){
            if((Test-Path -LiteralPath (Join-Path $Directory 'csp-inflight.json')) -or (Test-Path -LiteralPath (Join-Path $Directory 'csp-ownership.json'))){throw 'Transport state without probe journal.'}
            return
        }
        $entry=Get-Content -Raw -Encoding UTF8 -LiteralPath $path|ConvertFrom-Json
        if($entry.group -cne $group -or $entry.collection -cne $type){throw 'Probe journal ownership mismatch.'}
        if($entry.mutationRequested){
            $policy=$adapter.Read($false)
            if($policy.DocumentElement.SelectNodes('*').Count){
                [xml]$wanted=$entry.policy
                if(!(Test-GManagerRuleXml $policy.DocumentElement $wanted.DocumentElement.OuterXml)){throw 'Unexpected owned policy. Rollback paused.'}
                $adapter.Write([xml]'<AppLockerPolicy Version="1"/>')
            }
            if($adapter.Read($false).DocumentElement.SelectNodes('*').Count){throw 'Bridge still observes an active policy.'}
        }
        Read-GManagerIsolatedInstance $Directory $group $type 'restored'
        $stamp=Get-GManagerForeignPolicyStamp $group -FormatVersion 2 -IsolatedType $type
        if($stamp -cne $entry.foreign){throw 'Foreign policy differs from baseline.'}
        Remove-GManagerIsolatedArtifacts $config $entry $target -TaskOnly
        $restored=if(Test-Path -LiteralPath $restoredPath){Get-Content -Raw -Encoding UTF8 -LiteralPath $restoredPath|ConvertFrom-Json}
        if(!$restored -or $restored.reason){
            $restored=@{runId=$group;collection=$type;foreign=$stamp;empty=$true;player=$null;admin=$null;reason=$null}
            if($entry.mutationRequested){
                try{
                    $entry.phase='Restoring'
                    $restored.admin=Confirm-GManagerIsolatedWitness $config $entry $admin
                    $restored.player=Confirm-GManagerIsolatedWitness $config $entry $player
                }catch{$restored.reason=$_.Exception.Message}
            }
            Write-GManagerPolicyJson $restoredPath $restored
        }
        if(!$restored.reason){Remove-GManagerIsolatedArtifacts $config $entry $target}
        $service=Get-GManagerProbeService
        if($service.start -ne $entry.service.start){throw 'AppIDSvc startup changed externally.'}
        if($service.state -ne $entry.service.state){
            if($entry.startedService -and $entry.service.state -eq 'Stopped' -and (Get-Service AppIDSvc).CanStop){
                try{Stop-Service AppIDSvc -ErrorAction Stop}catch{Write-Warning $_.Exception.Message}
                $service=Get-GManagerProbeService
            }
            if($service.state -ne $entry.service.state){
                $entry.serviceRestoreNeedsReboot=$true
                Write-GManagerPolicyJson $path $entry
                throw 'AppIDSvc runtime state still differs. Restart Windows to finish rollback.'
            }
        }
        $summary=Get-Content -Raw -Encoding UTF8 -LiteralPath $restoredPath|ConvertFrom-Json
        $summary|Add-Member -Force -NotePropertyName service -NotePropertyValue $service
        Write-GManagerPolicyJson $restoredPath $summary
        $entry.serviceRestoreNeedsReboot=$false
        if($restored.reason){
            Write-GManagerPolicyJson $path $entry
            throw "Restored user access still requires confirmation: $($restored.reason)"
        }
        $entry.pending=@();$entry.owned=@();$entry.phase='Removed'
        Write-GManagerPolicyJson $path $entry
        return
    }
    if(Test-Path -LiteralPath $path){throw 'An isolated Apply cannot be replayed.'}
    Assert-GManagerRecoveryTask $Directory
    $stamp=Get-GManagerForeignPolicyStamp $group -RejectForeignCsp -RejectGroupPolicy -FormatVersion 2 -IsolatedType $type
    Read-GManagerIsolatedInstance $Directory $group $type 'baseline'
    $service=Get-GManagerProbeService
    if($service.start -eq 'Disabled'){throw 'AppIDSvc is disabled.'}
    if(!(Test-Path -LiteralPath $root)){New-Item -ItemType Directory -Path $root|Out-Null}
    Assert-GManagerProtectedPath $root -Directory
    if(Test-Path -LiteralPath $target){throw 'Canary path is occupied.'}
    $task='GManagerClientProbe-'+$nonce
    if(Get-ScheduledTask -TaskPath '\' -TaskName $task -ErrorAction SilentlyContinue){throw 'Canary task name is occupied.'}
    $entry=[ordered]@{group=$group;provider='CSP';collection=$type;phase='Prepared';foreign=$stamp;service=$service;startedService=$false
        mutationRequested=$false;policy=$null;canaryHash=$null;pending=@();owned=@();appIdService=$null;serviceRestoreNeedsReboot=$false;ruleId=$null
        target=$nonce+$extension;eventId=8004;log='EXE and DLL'}
    Write-GManagerPolicyJson $path $entry
    [xml]$xml='<AppLockerPolicy Version="1"><RuleCollection EnforcementMode="Enabled"/></AppLockerPolicy>'
    $node=$xml.DocumentElement.FirstChild
    $node.SetAttribute('Type',$type)
    Add-GManagerRule $xml $node 'S-1-1-0' Allow @() -Publisher:($type -eq 'Appx')
    Add-GManagerRule $xml $node $player Deny @() -Publisher:($type -eq 'Appx')
    $rule=$node.LastChild
    $entry.ruleId=$rule.GetAttribute('Id')
    $condition=$rule.SelectSingleNode('Conditions/*')
    if($type -ne 'Appx'){$condition.SetAttribute('Path',$target)}
    switch($type){
        Exe {[IO.File]::Copy((Join-Path $env:WINDIR 'System32\whoami.exe'),$target)}
        Dll {[IO.File]::Copy((Join-Path $env:WINDIR 'System32\version.dll'),$target)}
        Script {[IO.File]::WriteAllText($target,'WScript.Quit 73')}
        Msi {New-GManagerCanaryMsi $prefix}
        Appx {
            $package=Get-AppxPackage -User $player -Name Microsoft.WindowsCalculator|Select-Object -First 1
            if(!$package -or !(Get-AppxPackage -User $admin -Name $package.Name|Where-Object PackageFullName -eq $package.PackageFullName)){throw 'Both users need the same registered Calculator package.'}
            $manifest=Get-AppxPackageManifest -Package $package.PackageFullName -User $player
            $id=@($manifest.Package.Applications.Application)[0].Id
            [IO.File]::WriteAllLines($target,[string[]]@(($package.PackageFamilyName+'!'+$id),$package.InstallLocation))
            $condition.SetAttribute('PublisherName',$package.Publisher);$condition.SetAttribute('ProductName',$package.Name)
            $entry.target=$package.Name;$entry.log='Packaged app-Execution';$entry.eventId=8022
        }
    }
    if($type -in @('Msi','Script')){$entry.eventId=8007;$entry.log='MSI and Script'}
    Assert-GManagerProtectedPath $target
    $entry.canaryHash=(Get-FileHash -Algorithm SHA256 -LiteralPath $target).Hash
    $entry.policy=$xml.OuterXml
    Write-GManagerPolicyJson $path $entry
    $evidence=@{runId=$group;collection=$type;enforced=$false;beforeAdmin=$null;beforePlayer=$null;activeAdmin=$null;activePlayer=$null}
    $os=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $evidence.windows=@{edition=$os.EditionID;build=$os.CurrentBuildNumber;revision=$os.UBR}
    $evidence.serviceBefore=$service
    $evidencePath=Join-Path $Directory 'isolated-evidence.json'
    $evidence.beforeAdmin=Invoke-GManagerIsolatedWitness $config $entry $admin
    $evidence.beforePlayer=Invoke-GManagerIsolatedWitness $config $entry $player
    Write-GManagerPolicyJson $evidencePath $evidence
    if($service.state -eq 'Stopped'){
        $entry.startedService=$true
        Write-GManagerPolicyJson $path $entry
        Start-Service AppIDSvc -ErrorAction Stop
    }
    if((Get-GManagerProbeService).state -ne 'Running'){throw 'AppIDSvc is not running.'}
    if((Get-GManagerForeignPolicyStamp $group -RejectForeignCsp -RejectGroupPolicy -FormatVersion 2 -IsolatedType $type) -cne $stamp){throw 'Policy changed during preflight.'}
    Assert-GManagerRecoveryTask $Directory
    $entry.phase='Applying';$entry.mutationRequested=$true;$entry.pending=@($node.ChildNodes|ForEach-Object {$_.GetAttribute('Id')})
    Write-GManagerPolicyJson $path $entry
    $adapter.Write($xml)
    $null=$adapter.Read($false)
    Read-GManagerIsolatedInstance $Directory $group $type 'active' $xml
    $entry.phase='Active';$entry.owned=$entry.pending;$entry.pending=@()
    Write-GManagerPolicyJson $path $entry
    Write-GManagerPolicyJson (Join-Path $Directory 'probe-applied.json') @{runId=$group;collection=$type}
    $evidence.activePlayer=Confirm-GManagerIsolatedWitness $config $entry $player -Blocked
    Write-GManagerPolicyJson $evidencePath $evidence
    $evidence.activeAdmin=Confirm-GManagerIsolatedWitness $config $entry $admin
    $evidence.enforced=$true
    Write-GManagerPolicyJson $evidencePath $evidence
}
function Remove-GManagerIsolatedArtifacts($Config,$Entry,$Target,[switch]$TaskOnly){
    $nonce=([guid]$Entry.group).ToString('N')
    $name='GManagerClientProbe-'+$nonce
    $task=try{Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction Stop}catch{if($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*'){throw}}
    if($task){
        $exe=Join-Path $Config.Client.InstallRoot 'service\GManager.Client.Service.exe'
        $mine=$false
        foreach($sid in @($Config.Client.PlayerSid,$Config.Client.VerificationSid)){
            if($task.Principal.UserId -in @($sid,(Resolve-GManagerTaskAccount $sid)) -and $task.Actions[0].Arguments -ceq ("--collection-canary $sid $nonce "+$Entry.collection)){$mine=$true}
        }
        if(!$mine -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne $exe){throw 'Canary task ownership mismatch.'}
        if($task.State -in @('Queued','Running')){Stop-ScheduledTask -InputObject $task}
        Unregister-ScheduledTask -InputObject $task -Confirm:$false
    }
    if(!$TaskOnly -and (Test-Path -LiteralPath $Target)){
        Assert-GManagerProtectedPath $Target
        if($Entry.canaryHash -and (Get-FileHash -Algorithm SHA256 -LiteralPath $Target).Hash -cne $Entry.canaryHash){throw 'Canary ownership conflict.'}
        [IO.File]::Delete($Target)
    }
}
function Invoke-GManagerPolicyTransaction {
    param([string]$Action,[string]$StateDirectory,[switch]$VerifyEnforcement,[guid]$ProbeRunId=[guid]::Empty,[long]$DeadlineUtcTicks)
    $deadline=if($DeadlineUtcTicks){[datetime]::new($DeadlineUtcTicks,[DateTimeKind]::Utc)}else{[datetime]::UtcNow.AddMinutes(12)}
    $previousTrace=$script:gmanagerTrace
    $transaction=[guid]::NewGuid().ToString()
    $script:gmanagerTrace=@{directory=$StateDirectory;run=$(if($ProbeRunId -ne [guid]::Empty){$ProbeRunId.ToString()}else{$transaction})
        transaction=$transaction;phase=$Action;deadline=$deadline}
    $lock=[Threading.Mutex]::new($false,'Global\GManager.Client.Policy')
    $held=$false
    $workerPath=Join-Path $StateDirectory 'policy-worker.json'
    $workerRecorded=$false
    try{
        foreach($gate in @('Policy','CspBridge')){
            $span=Start-GManagerOperation ('Wait'+$gate+'Mutex')
            try{
                $mutex=if($gate -eq 'Policy'){$lock}else{[Threading.Mutex]::new($false,'Global\GManager.Client.CspBridge')}
                $acquired=$false
                try{
                    $remaining=[int][Math]::Max(0,[Math]::Min(180000,($deadline-[datetime]::UtcNow).TotalMilliseconds))
                    try{$acquired=$mutex.WaitOne($remaining)}catch [Threading.AbandonedMutexException]{$acquired=$true}
                    if(!$acquired){throw [TimeoutException]::new("Prethodna operacija još drži $gate.")}
                    if($gate -eq 'Policy'){$held=$true}
                }finally{if($gate -eq 'CspBridge'){if($acquired){$mutex.ReleaseMutex()};$mutex.Dispose()}}
                if([datetime]::UtcNow -ge $deadline){throw [TimeoutException]::new('Zahtev za politiku je istekao tokom čekanja.')}
            }catch{Complete-GManagerOperation $span $_;throw}
            Complete-GManagerOperation $span
        }
        Write-GManagerPolicyJson $workerPath @{pid=$PID;processStart=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks;deadline=$deadline.ToString('o');action=$Action}
        $workerRecorded=$true
        if($Action -in @('Apply','Remove') -and (Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
            $run=Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $StateDirectory 'probe-result.json')|ConvertFrom-Json
            if($ProbeRunId -eq [guid]::Empty -or $run.runId -ne $ProbeRunId.ToString() -or
                ($Action -eq 'Apply' -and (!$run.applyRequested -or $run.restoring -or ($run.PSObject.Properties.Name -contains 'rollback' -and $run.rollback))) -or ($Action -eq 'Remove' -and !$run.restoring)){
                throw 'Zahtev pripada prethodnoj ili završenoj probi.'
            }
            if($run.PSObject.Properties.Name -contains 'collection' -and $run.collection){
                try{Invoke-GManagerIsolatedCollection $Action $StateDirectory $run}
                catch{
                    $detail=Get-GManagerFailureDetail $_ $Action
                    Write-GManagerPolicyJson (Join-Path $StateDirectory ("probe-failure-"+$Action+".json")) @{runId=$run.runId;diagnostic=$detail;reason=$_.Exception.Message}
                    throw
                }
                return
            }
        }
        $journalPath=Join-Path $StateDirectory 'policy-journal.json'
        if((Split-Path $StateDirectory -Leaf) -eq 'Client'){
            $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json')|ConvertFrom-Json
            $mode=Get-GManagerRestrictionMode $config
            $loaded=if(Test-Path -LiteralPath $journalPath){Get-Content -Raw -Encoding UTF8 -LiteralPath $journalPath|ConvertFrom-Json}
            if($Action -eq 'EnableStrict'){
                if($mode -ne 'Basic' -or ($loaded -and $loaded.phase -ne 'Removed')){
                    throw 'Za uključivanje Strict CSP prvo završite prelazak na Basic i uklanjanje postojeće politike.'
                }
                Invoke-GManagerPolicyWrite Apply $StateDirectory -VerifyEnforcement -EnableStrict
                return
            }
            if($mode -eq 'StrictCsp' -and $Action -in @('Apply','Suspend','Desktop')){
                if(!$loaded -or $loaded.phase -eq 'Removed' -or $loaded.provider -ne 'CSP'){throw 'Nedostaje aktivan dnevnik Strict CSP grupe.'}
                Invoke-GManagerPolicyWrite $Action $StateDirectory
                return
            }
            if($Action -in @('Apply','Suspend','Desktop') -and
                ($mode -notin @($null,'Basic') -or ($null -eq $mode -and $loaded -and $loaded.phase -ne 'Removed' -and
                    $loaded.PSObject.Properties['restrictionMode'] -and $loaded.restrictionMode -eq 'StrictCsp'))){
                throw 'Nedostaje odgovarajuća konfiguracija režima Windows zaštite.'
            }
            if($Action -eq 'Remove' -and !$loaded -and
                !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')) -and
                !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-inflight.json'))){return}
            if(($mode -eq 'Basic' -or ($null -eq $mode -and (!$loaded -or $loaded.phase -eq 'Removed'))) -and $Action -in @('Apply','Suspend','Desktop')){
                if(($loaded -and $loaded.phase -ne 'Removed') -or
                    (Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-inflight.json')) -or
                    (!$loaded -and (Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')))){
                    throw 'Pre Basic režima završite rollback postojeće Windows politike.'
                }
                $startupFile=Join-Path $StateDirectory 'administrative-startup.json'
                if($Action -eq 'Desktop'){
                    Assert-GManagerDesktopRecovery $config $StateDirectory
                    Write-GManagerPolicyJson $startupFile @{baseline=(Get-GManagerStartupInventory $config.Client.PlayerSid $config)}
                }elseif(Test-Path -LiteralPath $startupFile){
                    $baseline=(Get-Content -Encoding UTF8 -LiteralPath $startupFile -Raw|ConvertFrom-Json).baseline
                    try{$changes=Get-GManagerStartupInventory $config.Client.PlayerSid $config}catch{$changes=$_.Exception.Message}
                    if($changes -cne $baseline){Write-GManagerPolicyJson (Join-Path $StateDirectory 'startup-review.json') @{sid=$config.Client.PlayerSid;before=$baseline;after=$changes}}
                    Remove-Item -LiteralPath $startupFile
                }
                return
            }
        }
        if($Action -eq 'Reconcile'){
            if((Split-Path $StateDirectory -Leaf) -ne 'Client' -or !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json'))){
                throw 'Usklađivanje zahteva vlasnički dnevnik produkcione instalacije.'
            }
            $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json')|ConvertFrom-Json
            $adapter=New-GManagerPolicyProvider 'CSP' $StateDirectory $config
            if(!$adapter.CommandFiles){throw 'Instalirani paket ne podržava oporavak nedovršenog WMI poziva.'}
            $null=$adapter.Read($false)
            return
        }
        $receiptPath=Join-Path $StateDirectory 'csp-install-rollback.json'
        if($Action -eq 'Apply' -and $VerifyEnforcement -and (Split-Path $StateDirectory -Leaf) -ne 'CspProbe' -and
            (Test-Path -LiteralPath $receiptPath) -and (Test-Path -LiteralPath $journalPath)){
            $receipt=Get-Content -Raw -Encoding UTF8 -LiteralPath $receiptPath|ConvertFrom-Json
            $current=Get-Content -Raw -Encoding UTF8 -LiteralPath $journalPath|ConvertFrom-Json
            if($receipt.PSObject.Properties.Name -contains 'retryAfterBoot' -and $current.provider -eq 'CSP' -and
                $current.group -eq $receipt.group -and $current.phase -eq 'Removed'){
                $caps=Get-GManagerWindowsCapabilities
                if($caps.BootTime -eq $receipt.retryAfterBoot){throw 'Pre nastavka instalacije potreban je restart Windows-a.'}
                if($caps.PowerShellAvailable){
                    $ownership=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')|ConvertFrom-Json
                    if($ownership.Group -ne $receipt.group -or $null -ne $ownership.Pending){throw 'CSP dnevnik ne potvrđuje završenu transakciju ove grupe.'}
                    $serviceSettings=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                    $delayed=if($serviceSettings.PSObject.Properties.Name -contains 'DelayedAutoStart'){[int]$serviceSettings.DelayedAutoStart}else{0}
                    if([int]$serviceSettings.Start -ne $receipt.originalStart -or $delayed -ne $receipt.originalDelayed){
                        throw 'Početna startup konfiguracija AppIDSvc nije potvrđena posle restarta.'
                    }
                    $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json')|ConvertFrom-Json
                    $adapter=New-GManagerPolicyProvider 'CSP' $StateDirectory $config
                    $observed=$adapter.Read($false)
                    if($observed.SelectNodes('/AppLockerPolicy/*').Count -or @($current.owned).Count -or @($current.pending).Count -or $current.appIdService){
                        throw 'Pre promene providera potrebno je potvrditi praznu CSP grupu i završen rollback.'
                    }
                    Invoke-GManagerPolicyWrite Apply $StateDirectory -VerifyEnforcement -PowerShellRetry
                    return
                }
            }
        }
        $firstInstall=$Action -eq 'Apply' -and $VerifyEnforcement -and !(Test-Path -LiteralPath $journalPath)
        try{Invoke-GManagerPolicyWrite $Action $StateDirectory -VerifyEnforcement:$VerifyEnforcement}
        catch{
            $failure=$_
            if([datetime]::UtcNow -ge $deadline -or (Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-inflight.json'))){throw}
            if(!$firstInstall -or (Split-Path $StateDirectory -Leaf) -eq 'CspProbe' -or !(Test-Path -LiteralPath $journalPath)){throw}
            $entry=Get-Content -Encoding UTF8 -Raw -LiteralPath $journalPath|ConvertFrom-Json
            if($entry.provider -ne 'CSP' -or !(Get-GManagerWindowsCapabilities).PowerShellAvailable){throw}
            # A missing transport journal means the first WMI inventory never completed.
            # No collection may be written before that journal is persisted.
            if(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')){
                Invoke-GManagerPolicyWrite Remove $StateDirectory
                $restored=Get-Content -Raw -Encoding UTF8 -LiteralPath $journalPath|ConvertFrom-Json
                if($restored.phase -ne 'Removed'){throw 'Vraćanje CSP politike nije potvrđeno.'}
                if($restored.serviceRestoreNeedsReboot){
                    $restored|Add-Member -NotePropertyName retryAfterBoot -NotePropertyValue (Get-GManagerWindowsCapabilities).BootTime
                    $restored|Add-Member -NotePropertyName originalStart -NotePropertyValue $entry.appIdService.start
                    $restored|Add-Member -NotePropertyName originalDelayed -NotePropertyValue $entry.appIdService.delayedAutoStart
                    Write-GManagerPolicyJson $receiptPath $restored
                    throw "CSP nije dostupan ($($failure.Exception.Message)). Restartujte Windows pre nastavka instalacije."
                }
            }elseif($entry.phase -ne 'Prepared' -or $entry.appIdService){throw}
            Copy-Item -LiteralPath $journalPath -Destination (Join-Path $StateDirectory 'csp-install-rollback.json') -Force
            try{Invoke-GManagerPolicyWrite Apply $StateDirectory -VerifyEnforcement -PowerShellRetry}
            catch{throw "CSP provera nije uspela ($($failure.Exception.Message)). PowerShell provera nije uspela ($($_.Exception.Message))."}
        }
    }finally{
        try{if($workerRecorded){[IO.File]::Delete($workerPath)}}
        finally{if($held){$lock.ReleaseMutex()};$lock.Dispose();$script:gmanagerTrace=$previousTrace}
    }
}
function Invoke-GManagerPolicyWrite {
    param([string]$Action,[string]$StateDirectory,[switch]$VerifyEnforcement,[switch]$PowerShellRetry,[switch]$EnableStrict)
    $mutex=[Threading.Mutex]::new($false,'Global\GManager.Client.Policy')
    $acquired=$false
    try{$acquired=$mutex.WaitOne(180000)}catch [Threading.AbandonedMutexException]{$acquired=$true}
    if(!$acquired){$mutex.Dispose();throw 'Druga promena politike je u toku.'}
    function Write-PolicyEvent([string]$Result) {
        @{timestamp=[DateTimeOffset]::UtcNow.ToString('o');eventCode=('POLICY_'+$Action.ToUpperInvariant());state=$Result;actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}|ConvertTo-Json -Compress|Add-Content -LiteralPath (Join-Path $StateDirectory 'policy-events.jsonl') -Encoding UTF8
    }
    function Write-ProbeStage([string]$Name){
        if($gmanagerTrace){
            Complete-GManagerOperation $gmanagerTrace.span
            $gmanagerTrace.phase=$Name
            $gmanagerTrace.span=Start-GManagerOperation $Name
            if([datetime]::UtcNow -ge $gmanagerTrace.deadline){throw [TimeoutException]::new("Istekao je rok operacije $Name.")}
        }
        if((Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'probe-progress.json') @{action=$Action;phase=$Name;time=[DateTimeOffset]::UtcNow.ToString('o')}
        }
        return $Name
    }
    if($gmanagerTrace){$gmanagerTrace.span=$null;$gmanagerTrace.phase=$Action}
    $stage=$Action
    $probeFiles=@();$config=$null;$journalPath=Join-Path $StateDirectory 'policy-journal.json'
    try {
        $config=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json') -Raw|ConvertFrom-Json
        if($config.Client.Mode -ne 'Production'){throw 'Windows restrikcije nisu dostupne u development režimu.'}
        $capabilities=Get-GManagerWindowsCapabilities
        $strict=$EnableStrict -or (Get-GManagerRestrictionMode $config) -eq 'StrictCsp'
        $acceptancePath=Join-Path $StateDirectory 'strict-acceptance.json'
        $probeRun=$null
        $fresh=$PowerShellRetry -or !(Test-Path -LiteralPath $journalPath)
        if((Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-inflight.json')) -and
            ($fresh -or !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')))){
            throw 'Nedostaje odgovarajući dnevnik za nedovršeni CSP poziv.'
        }
        if($fresh -and $Action -ne 'Apply'){
            if(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json')){throw 'Nedostaje glavni dnevnik postojeće CSP grupe.'}
            return
        }
        $loaded=if(!$fresh){Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw|ConvertFrom-Json}
        if($strict -and $Action -in @('Apply','Suspend','Desktop')){
            Assert-GManagerStrictPlatform $capabilities $config
            Assert-GManagerRecoveryTask $StateDirectory
            if($EnableStrict){
                $probeRun=Get-GManagerStrictQualification $StateDirectory $capabilities $config
                if($loaded -and $loaded.phase -eq 'Removed' -and
                    (!$loaded.PSObject.Properties['provider'] -or $loaded.provider -ne 'CSP') -and
                    !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json'))){
                    $fresh=$true
                    $loaded=$null
                }
            }else{
                $acceptance=Get-Content -LiteralPath $acceptancePath -Raw -Encoding UTF8|ConvertFrom-Json
                Assert-GManagerStrictAcceptance $acceptance $capabilities $config $loaded.group
            }
        }
        if($loaded -and $loaded.PSObject.Properties.Name -contains 'restoreTaskLog' -and $loaded.restoreTaskLog){
            Set-GManagerProbeTaskLog $false
            $loaded.restoreTaskLog=$false
            Write-GManagerPolicyJson $journalPath $loaded
            $capabilities=Get-GManagerWindowsCapabilities
        }
        $scope=Split-Path $StateDirectory -Leaf
        if($strict -and $Action -ne 'Remove'){$selected='CSP'}
        elseif($loaded){
            $selected=if($loaded.PSObject.Properties.Name -contains 'provider'){$loaded.provider}else{'PowerShell'}
        }elseif($PowerShellRetry){$selected='PowerShell'}
        elseif($capabilities.CspAvailable -or $scope -eq 'CspProbe'){$selected='CSP'}
        else{$selected='PowerShell'}
        $capabilities.SelectedProvider=$selected
        $stage=Write-ProbeStage 'RecoveryTask'
        $recoveryError=$null
        $recoveryStatus=try{Assert-GManagerRecoveryTask $StateDirectory;'READY'}catch{$recoveryError=$_;'UNVERIFIED'}
        $capabilities|Add-Member -NotePropertyName RecoveryStatus -NotePropertyValue $recoveryStatus
        Write-GManagerPolicyJson (Join-Path $StateDirectory 'windows-capabilities.json') $capabilities
        if($scope -eq 'CspProbe' -and $Action -eq 'Apply' -and $recoveryError){throw $recoveryError}
        if($Action -in @('Apply','Suspend')){
            Assert-GManagerWindowsCapabilities $capabilities
            if($selected -eq 'CSP' -and !$capabilities.CspAvailable){throw "Nedostaju CSP WMI klase. $($capabilities.CspError)"}
            if($selected -eq 'PowerShell' -and !$capabilities.PowerShellAvailable){throw "Izabrani PowerShell provider nije dostupan. $($capabilities.PolicyError)"}
        }
        $provider=New-GManagerPolicyProvider $selected $StateDirectory $config
        if($strict -and $Action -ne 'Remove' -and !$provider.CommandFiles){throw 'Strict CSP zahteva podržani protokol WMI Bridge adaptera.'}
        if($fresh -and (Test-Path (Join-Path $StateDirectory 'csp-ownership.json')) -and !$PowerShellRetry){
            throw 'Postoji CSP dnevnik bez glavnog dnevnika. Pre primene je potrebno razrešiti vlasništvo.'
        }
        $stage=Write-ProbeStage 'Inventory'
        if($fresh -and $selected -eq 'CSP'){
            # Record the selected interface before even the first WMI operation.
            $current=[xml]'<AppLockerPolicy Version="1"/>'
        }elseif($Action -eq 'Remove' -and $selected -eq 'CSP' -and $loaded.phase -in @('Prepared','Removed') -and !$loaded.appIdService -and !(Test-Path -LiteralPath (Join-Path $StateDirectory 'csp-ownership.json'))){
            if(@($loaded.owned).Count -or @($loaded.pending).Count){throw 'Vlasnički dnevnik nedostaje za evidentirana CSP pravila.'}
            if($loaded.PSObject.Properties.Name -contains 'probeNonce' -and $loaded.probeNonce){
                Remove-GManagerProbeArtifacts $config $loaded.probeNonce
                $loaded.probeNonce=$null
            }
            $loaded.phase='Removed';Write-GManagerPolicyJson $journalPath $loaded;return
        }else{$current=$provider.Read($false)}
        if($fresh){
            if($Action -ne 'Apply'){return}
            $journal=@{group=[guid]::NewGuid().ToString();provider=$selected;baseline=$current.OuterXml;owned=@();modes=@{};pending=@();ruleXml=@{};phase='Prepared';appIdService=$null;probeNonce=$null;serviceRestoreNeedsReboot=$false}
            if($EnableStrict){$journal.restrictionMode='StrictCsp'}
            Write-GManagerPolicyJson $journalPath $journal
        }else{
            $journal=@{provider=$selected;group=$null;baseline=$loaded.baseline;owned=@($loaded.owned);pending=@($loaded.pending);modes=@{};ruleXml=@{};phase=$loaded.phase;appIdService=$null;probeNonce=$null;serviceRestoreNeedsReboot=$false}
            if($loaded.PSObject.Properties.Name -contains 'group'){$journal.group=$loaded.group}
            foreach($entry in $loaded.modes.PSObject.Properties){$journal.modes[$entry.Name]=$entry.Value}
            foreach($entry in $loaded.ruleXml.PSObject.Properties){$journal.ruleXml[$entry.Name]=$entry.Value}
            if($loaded.PSObject.Properties.Name -contains 'appIdService'){$journal.appIdService=$loaded.appIdService}
            if($loaded.PSObject.Properties.Name -contains 'probeNonce' -and $loaded.probeNonce){Remove-GManagerProbeArtifacts $config $loaded.probeNonce}
            if($loaded.PSObject.Properties.Name -contains 'serviceRestoreNeedsReboot'){$journal.serviceRestoreNeedsReboot=[bool]$loaded.serviceRestoreNeedsReboot}
            if($EnableStrict -or $loaded.PSObject.Properties['restrictionMode']){$journal.restrictionMode='StrictCsp'}
        }
        # Reconcile an interrupted write from the Local store, never from Effective/domain GPO.
        if($fresh -and $selected -eq 'CSP'){$current=$provider.Read($false)}
        if($Action -in @('Apply','Suspend')){
            $foreign=Get-GManagerForeignPolicyStamp $journal.group -RejectForeignCsp -RejectGroupPolicy:($selected -eq 'CSP') -FormatVersion 2
            if($scope -eq 'CspProbe' -and $fresh){
                $journal.probeNonce=[guid]::NewGuid().ToString('N')
                Write-GManagerPolicyJson $journalPath $journal
                $stage=Write-ProbeStage 'BaselineDesktop'
                $enableLog=$capabilities.ProbeTaskLogDisabled
                $baselineFailure=$null
                try{
                    if($enableLog){
                        $journal.restoreTaskLog=$true
                        Write-GManagerPolicyJson $journalPath $journal
                        Set-GManagerProbeTaskLog $true
                    }
                    Confirm-GManagerFinalPolicy $config $journal.probeNonce -Desktop -Interactive
                }catch{
                    $baselineFailure=$_
                    throw
                }finally{
                    if($enableLog){
                        try{
                            Set-GManagerProbeTaskLog $false
                            $journal.restoreTaskLog=$false
                            Write-GManagerPolicyJson $journalPath $journal
                        }catch{
                            if(!$baselineFailure){throw}
                            $baselineFailure.Exception.Data['cleanupError']=$_.Exception.Message
                        }
                    }
                }
                Write-GManagerPolicyJson (Join-Path $StateDirectory 'probe-baseline.json') @{group=$journal.group;foreign=$foreign;foreignStampVersion=2;playerExplorer=(Test-GManagerPlayerExplorer $config.Client.PlayerSid)}
            }
        }
        $stage=Write-ProbeStage 'PreparePolicy'
        $previousRules=@{}
        Remove-GManagerOwnedRules $current $journal $previousRules
        $startupFile=Join-Path $StateDirectory 'administrative-startup.json'
        if($Action -eq 'Desktop'){
            if($journal.phase -ne 'Applied' -or !$journal.owned.Count){throw 'Potrebna je potvrđena zaključana politika.'}
            Assert-GManagerDesktopRecovery $config $StateDirectory
            Write-GManagerPolicyJson $startupFile @{baseline=(Get-GManagerStartupInventory $config.Client.PlayerSid $config)}
        }
        $maintenance=Join-Path $StateDirectory 'maintenance.json'
        $maintenanceActive=$Action -eq 'Suspend'
        if($Action -eq 'Apply' -and (Test-Path -LiteralPath $maintenance)){
            $maintenanceActive=[DateTimeOffset]::Parse((Get-Content -Encoding UTF8 -LiteralPath $maintenance -Raw|ConvertFrom-Json).ExpiresAt) -gt [DateTimeOffset]::UtcNow
        }
        $rules=@{};$modes=@{};$blockEvent=$null
        if($Action -in @('Apply','Suspend')){
            if($selected -eq 'PowerShell'){
                $localIds=@(([xml]$provider.ExpectedLocal).SelectNodes('/AppLockerPolicy/RuleCollection/*[@Id]')|ForEach-Object {$_.Id})
                if(@($provider.Read($true).SelectNodes('/AppLockerPolicy/RuleCollection/*[@Id]')|Where-Object {$_.Id -notin $localIds}).Count){throw 'Dodatna pravila efektivne GPO politike zahtevaju izdvojenu CSP grupu.'}
            }
            $sid=[string]$config.Client.PlayerSid
            if($sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$'){throw 'Neispravan SID standardnog Windows naloga.'}
            $player=Get-LocalUser -SID ([Security.Principal.SecurityIdentifier]::new($sid))
            if(!$player.Enabled -or $sid -in @((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)){throw 'Nalog igrača mora biti aktivan standardni lokalni nalog.'}
            $paths=@();$allowedPath=Join-Path $StateDirectory 'allowed-paths.json'
            if(Test-Path -LiteralPath $allowedPath){$paths=Read-GManagerPathList $allowedPath}
            if($maintenanceActive){$paths=@()} # Admin sessions remain unrestricted; player enforcement persists across reboot.
            $shell=Join-Path $config.Client.InstallRoot 'shell\GManager.Client.Shell.exe'
            $essentials=@('LogonUI.exe','userinit.exe','winlogon.exe','dwm.exe','fontdrvhost.exe','ctfmon.exe','RuntimeBroker.exe','sihost.exe','taskhostw.exe')|ForEach-Object {Join-Path $env:WINDIR "System32\$_"}
            $executables=@([Collections.Generic.HashSet[string]]::new([string[]](@($paths)+@($shell)+@($essentials|Where-Object {Test-Path -LiteralPath $_})),[StringComparer]::OrdinalIgnoreCase) | Sort-Object)
            foreach($path in $executables){Assert-GManagerProtectedPath $path}
            $trustedPaths=$paths
            $trustedFile=Join-Path $StateDirectory 'trusted-applications.json'
            if(Test-Path -LiteralPath $trustedFile){$trustedPaths=Read-GManagerPathList $trustedFile}
            foreach($path in $trustedPaths){if($path -notin $executables){Assert-GManagerProtectedPath $path}}
            $stage=Write-ProbeStage 'InventoryDllPaths'
            $dlls=@(Get-GManagerDllPaths $trustedPaths $config.Client.InstallRoot $StateDirectory)
            $evidence=$null
            if(!$VerifyEnforcement -and !$strict){
                $evidence=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'enforcement-verification.json') -Raw|ConvertFrom-Json
                Assert-GManagerEnforcementEvidence $evidence $capabilities $config
            }
            if($VerifyEnforcement){
                $stage=Write-ProbeStage 'PrepareCanaries'
                # Prepare immutable, valid canaries before changing policy. Missing files cannot pass.
                $nonce=[guid]::NewGuid().ToString('N')
                $journal.probeNonce=$nonce;Write-GManagerPolicyJson $journalPath $journal
                $probeRoot=Join-Path $config.Client.InstallRoot 'service\enforcement-probe'
                if(!(Test-Path -LiteralPath $probeRoot)){New-Item -ItemType Directory -Path $probeRoot|Out-Null}
                Assert-GManagerProtectedPath $probeRoot -Directory
                foreach($extension in @('.exe','.dll')){
                    $destination=Join-Path $probeRoot ($nonce+$extension)
                    $source=if($extension -eq '.exe'){Join-Path $env:WINDIR 'System32\whoami.exe'}else{Join-Path $env:WINDIR 'System32\version.dll'}
                    Copy-Item -LiteralPath $source -Destination $destination
                    $probeFiles+=$destination
                }
                $prefix=Join-Path $probeRoot $nonce
                foreach($ext in @('.msi','.vbs','.host.exe','.aumid')){$probeFiles+=($prefix+$ext)}
                $package=New-GManagerCollectionCanaries $config $prefix
                $probeExe=Join-Path $config.Client.InstallRoot 'service\GManager.Client.Service.exe'
                $positive=Join-Path $env:WINDIR 'System32\whoami.exe'
                $stage=Write-ProbeStage 'GenerateProbeXml'
                $artifact=Add-GManagerRestrictions $current $sid (@($executables)+@($probeExe,$positive,($prefix+'.host.exe'))) $dlls $previousRules
                $rules=$artifact.rules;$modes=$artifact.modes
                $stage=Write-ProbeStage 'JournalProbePolicy'
                $journal.owned=@((@($journal.owned)+@($journal.pending))|Select-Object -Unique)
                $journal.pending=@($rules.Keys);$journal.modes=$modes
                foreach($entry in $rules.GetEnumerator()){$journal.ruleXml[$entry.Key]=$entry.Value}
                $journal.phase='Applying'
                if(!$journal.appIdService){
                    $serviceSettings=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                    $delayed=if($serviceSettings.PSObject.Properties.Name -contains 'DelayedAutoStart'){[int]$serviceSettings.DelayedAutoStart}else{0}
                    $journal.appIdService=@{foreignPolicyStamp=(Get-GManagerForeignPolicyStamp $journal.group -RejectForeignCsp -RejectGroupPolicy:($selected -eq 'CSP') -FormatVersion 2);foreignStampVersion=2;start=[int]$serviceSettings.Start;delayedAutoStart=$delayed;delayedPresent=($serviceSettings.PSObject.Properties.Name -contains 'DelayedAutoStart');wasRunning=((Get-Service AppIDSvc).Status -eq 'Running')}
                }
                Write-GManagerPolicyJson $journalPath $journal
                # AppIDSvc is protected on recent Windows; use the supported SCM command, not Set-Service.
                $stage=Write-ProbeStage 'StartApplicationIdentity'
                $null=Set-GManagerApplicationIdentityStartup 'auto'
                $journal.serviceRestoreNeedsReboot=$false
                Start-Service AppIDSvc
                (Get-Service AppIDSvc).WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running,[TimeSpan]::FromSeconds(15))
                $stage=Write-ProbeStage 'WriteProbePolicy'
                $provider.Write($current)
                Assert-GManagerEffectivePolicy ($provider.Read($false)) $rules
                if($scope -eq 'CspProbe'){
                    Write-GManagerPolicyJson (Join-Path $StateDirectory 'probe-applied.json') @{group=$journal.group;at=[DateTimeOffset]::UtcNow.ToString('o')}
                }
                if($selected -eq 'PowerShell'){Assert-GManagerEffectivePolicy ($provider.Read($true)) $rules}
                $restoreTaskLog=$capabilities.PSObject.Properties.Name -contains 'ProbeTaskLogDisabled' -and $capabilities.ProbeTaskLogDisabled
                try{
                    if($restoreTaskLog){
                        $journal.restoreTaskLog=$true
                        Write-GManagerPolicyJson $journalPath $journal
                        Set-GManagerProbeTaskLog $true
                    }
                    $stage=Write-ProbeStage 'VerifyCollections'
                    Invoke-GManagerEnforcementProbe $config $nonce $package
                }finally{
                    if($restoreTaskLog){
                        Set-GManagerProbeTaskLog $false
                        $journal.restoreTaskLog=$false
                        Write-GManagerPolicyJson $journalPath $journal
                    }
                }
                $stage=Write-ProbeStage 'GenerateFinalXml'
                # Only the player EXE deny rule contains the temporary exceptions.
                # Give its replacement a fresh ID so recovery recognizes either generation.
                $collection=$current.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']")
                $ownedDeny=@($collection.SelectNodes("*[@Action='Deny' and @UserOrGroupSid='$sid']")|Where-Object {$rules.ContainsKey($_.Id)})
                if($ownedDeny.Count -ne 1){throw 'Vlasništvo probnog EXE pravila nije potvrđeno.'}
                $rules.Remove($ownedDeny[0].Id)
                [void]$collection.RemoveChild($ownedDeny[0])
                Add-GManagerRule $current $collection $sid 'Deny' $executables
                $replacement=$collection.LastChild
                $rules[$replacement.Id]=$replacement.OuterXml
            }else{
                $stage=Write-ProbeStage 'GenerateFinalXml'
                $artifact=Add-GManagerRestrictions $current $sid $executables $dlls $previousRules
                $rules=$artifact.rules;$modes=$artifact.modes
                Start-Service AppIDSvc
            }
            # Union remains recoverable if power is lost on either side of this second write.
            $stage=Write-ProbeStage 'JournalFinalPolicy'
            $journal.owned=@((@($journal.owned)+@($journal.pending))|Select-Object -Unique);$journal.pending=@($rules.Keys);$journal.modes=$modes
            foreach($entry in $rules.GetEnumerator()){$journal.ruleXml[$entry.Key]=$entry.Value}
            $journal.phase='Verifying';Write-GManagerPolicyJson $journalPath $journal
            $stage=Write-ProbeStage 'WriteFinalPolicy'
            $provider.Write($current)
            Assert-GManagerEffectivePolicy ($provider.Read($false)) $rules
            if($strict -and (Get-Service AppIDSvc).Status -ne 'Running'){throw 'AppIDSvc nije aktivan posle primene.'}
            if($selected -eq 'PowerShell'){Assert-GManagerEffectivePolicy ($provider.Read($true)) $rules}
            if($selected -eq 'PowerShell'){
                $effective=Get-AppLockerPolicy -Effective
                foreach($path in $executables){
                    $decision=@(Test-AppLockerPolicy -PolicyObject $effective -Path $path -User $sid)
                    if($decision.Count -ne 1 -or $decision[0].PolicyDecision -ne 'Allowed'){throw "Efektivna politika ne dozvoljava potrebnu aplikaciju: $path"}
                }
                $denyTargets=if($VerifyEnforcement){@($probeExe,$positive,($prefix+'.host.exe'),($prefix+'.exe'),($prefix+'.dll'))}else{@(Join-Path $env:WINDIR 'System32\cmd.exe')}
                foreach($path in $denyTargets){
                    $decision=@(Test-AppLockerPolicy -PolicyObject $effective -Path $path -User $sid)
                    if($decision.Count -ne 1 -or $decision[0].PolicyDecision -notin @('Denied','DeniedByDefault')){throw "Efektivna politika nije opozvala test dozvolu: $path"}
                }
            }
            $witness=if($VerifyEnforcement){$nonce}else{[guid]::NewGuid().ToString('N')}
            $stage=Write-ProbeStage 'VerifyFinalAccess'
            $journal.probeNonce=$witness;Write-GManagerPolicyJson $journalPath $journal
            if($strict){
                $ruleId=$current.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']/*[@Action='Deny' and @UserOrGroupSid='$sid']").Id
                $blockEvent=Confirm-GManagerFinalPolicy $config $witness -RuleId $ruleId
                if(!$blockEvent -or !$blockEvent.recordId){throw 'Nedostaje AppLocker događaj za aktivno EXE pravilo igrača.'}
            }else{Confirm-GManagerFinalPolicy $config $witness -Interactive:($scope -eq 'CspProbe')}
            if($VerifyEnforcement){Confirm-GManagerFinalPolicy $config $witness -OtherUser -Interactive:($scope -eq 'CspProbe')}
            $stage=Write-ProbeStage 'CommitVerifiedPolicy'
            if(Test-Path -LiteralPath $startupFile){
                $baseline=(Get-Content -Encoding UTF8 -LiteralPath $startupFile -Raw|ConvertFrom-Json).baseline
                try{$changes=Get-GManagerStartupInventory $sid $config}catch{$changes=$_.Exception.Message}
                if($changes -cne $baseline){Write-GManagerPolicyJson (Join-Path $StateDirectory 'startup-review.json') @{sid=$sid;before=$baseline;after=$changes}}
                Remove-Item -LiteralPath $startupFile
            }
            $capabilities.EnforcementVerified=$true
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'windows-capabilities.json') $capabilities
            $physicalTime=if($VerifyEnforcement){[DateTimeOffset]::UtcNow.ToString('o')}elseif($strict){$acceptance.physicalProbeTime}else{$evidence.physicalProbeTime}
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'enforcement-verification.json') @{schema=3;provider=$selected;verified=$true;timestamp=[DateTimeOffset]::UtcNow.ToString('o');physicalProbeTime=$physicalTime;bootTime=$capabilities.BootTime;build=$capabilities.Build;revision=$capabilities.Revision;playerSid=$sid;clientVersion=$config.Client.Version;collections=@('Exe','Script','Msi','Dll','Appx');physicalProbe=@('EXE_ALLOW','EXE_DENY','DLL_ALLOW','DLL_DENY','SCRIPT_DENY','MSI_DENY','APPX_DENY');interactiveAcceptance=$(if($strict){'EXE_CONFIRMED'}else{'REQUIRED'});blockEvent=$blockEvent}
        }else{
            $stage=Write-ProbeStage 'RestorePolicy'
            if($Action -eq 'Desktop'){Assert-GManagerDesktopRecovery $config $StateDirectory}
            $journal.phase='Restoring';Write-GManagerPolicyJson $journalPath $journal
            if($previousRules.Count){
                Start-Service AppIDSvc
                (Get-Service AppIDSvc).WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running,[TimeSpan]::FromSeconds(15))
            }
            $provider.Write($current)
            $restored=if($selected -eq 'CSP'){$current}else{$provider.Read($false)}
            foreach($id in @($journal.owned)+@($journal.pending)){if($restored.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")){throw 'Windows nije uklonio G-Manager pravilo.'}}
            if($Action -eq 'Desktop'){
                $journal.probeNonce=[guid]::NewGuid().ToString('N');Write-GManagerPolicyJson $journalPath $journal
                Confirm-GManagerFinalPolicy $config $journal.probeNonce -Desktop
            }
            $baselinePath=Join-Path $StateDirectory 'probe-baseline.json'
            if($Action -eq 'Remove' -and $scope -eq 'CspProbe' -and (Test-Path -LiteralPath $baselinePath)){
                $baseline=Get-Content -Raw -Encoding UTF8 -LiteralPath $baselinePath|ConvertFrom-Json
                $format=if($baseline.PSObject.Properties.Name -contains 'foreignStampVersion'){$baseline.foreignStampVersion}else{1}
                if($baseline.group -ne $journal.group -or $baseline.foreign -cne (Get-GManagerForeignPolicyStamp $journal.group -FormatVersion $format)){throw 'Nezavisna Windows politika se razlikuje od početnog stanja probe.'}
            }
            if($Action -eq 'Remove' -and $journal.appIdService){
                $settings=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                $originalDelayed=if($journal.appIdService.PSObject.Properties.Name -contains 'delayedAutoStart'){[int]$journal.appIdService.delayedAutoStart}else{0}
                $currentDelayed=if($settings.PSObject.Properties.Name -contains 'DelayedAutoStart'){[int]$settings.DelayedAutoStart}else{0}
                $alreadyRestored=$settings.Start -eq $journal.appIdService.start -and $originalDelayed -eq $currentDelayed
                if(!$alreadyRestored -and ($settings.Start -ne 2 -or $currentDelayed -ne 0)){throw 'AppIDSvc konfiguracija je promenjena izvan Client-a; potrebno je administratorsko razrešenje.'}
                if(!$alreadyRestored){
                    # Do not disable enforcement required by rules installed by somebody else.
                    if($journal.appIdService.start -ne 2 -and @($restored.SelectNodes('/AppLockerPolicy/RuleCollection/*')).Count -and (ConvertTo-GManagerCanonicalRule $restored.OuterXml) -ne (ConvertTo-GManagerCanonicalRule $journal.baseline)){throw 'Nove tuđe AppLocker politike zavise od AppIDSvc; administrator mora razrešiti start konfiguraciju.'}
                    $format=if($journal.appIdService.PSObject.Properties.Name -contains 'foreignStampVersion'){$journal.appIdService.foreignStampVersion}else{1}
                    if($journal.appIdService.start -ne 2 -and $journal.appIdService.PSObject.Properties.Name -contains 'foreignPolicyStamp' -and
                        (Get-GManagerForeignPolicyStamp $journal.group -FormatVersion $format) -cne $journal.appIdService.foreignPolicyStamp){throw 'Tuđe politike su se promenile. AppIDSvc ostaje aktivan do lokalne provere.'}
                    $start= switch([int]$journal.appIdService.start){2{'auto'}3{'demand'}4{'disabled'}default{throw 'Nepoznata originalna AppIDSvc konfiguracija.'}}
                    if($start -eq 'auto' -and $originalDelayed -eq 1){$start='delayed-auto'}
                    $journal.serviceRestoreNeedsReboot=$true;Write-GManagerPolicyJson $journalPath $journal
                    $journal.serviceRestoreNeedsReboot=[bool](Set-GManagerApplicationIdentityStartup $start -Restore)
                    if($journal.serviceRestoreNeedsReboot){Write-PolicyEvent 'APPIDSVC_STARTUP_RESTORED_REBOOT_REQUIRED'}
                }
                if($journal.appIdService.PSObject.Properties.Name -contains 'delayedPresent' -and !$journal.appIdService.delayedPresent){
                    $settings=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                    if($settings.PSObject.Properties.Name -contains 'DelayedAutoStart' -and $settings.DelayedAutoStart -eq 0){Remove-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc' -Name DelayedAutoStart}
                }
                $confirmed=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                $hasDelay=$confirmed.PSObject.Properties.Name -contains 'DelayedAutoStart'
                if(!$hasDelay -and $originalDelayed -eq 0 -and $journal.appIdService.PSObject.Properties.Name -contains 'delayedPresent' -and $journal.appIdService.delayedPresent){
                    New-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc' -Name DelayedAutoStart -PropertyType DWord -Value 0 -ErrorAction Stop|Out-Null
                    $confirmed=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                    $hasDelay=$confirmed.PSObject.Properties.Name -contains 'DelayedAutoStart'
                }
                $delay=if($hasDelay){[int]$confirmed.DelayedAutoStart}else{0}
                if([int]$confirmed.Start -ne $journal.appIdService.start -or $delay -ne $originalDelayed -or
                    ($journal.appIdService.PSObject.Properties.Name -contains 'delayedPresent' -and $hasDelay -ne $journal.appIdService.delayedPresent)){
                    throw 'Originalne AppIDSvc postavke nisu potvrđene posle vraćanja.'
                }
                if(!$journal.appIdService.wasRunning -and (Get-Service AppIDSvc).Status -eq 'Running'){
                    $journal.serviceRestoreNeedsReboot=$true
                }
            }
            if($Action -eq 'Remove' -and $scope -eq 'CspProbe' -and (Test-Path -LiteralPath $baselinePath)){
                $stage=Write-ProbeStage 'VerifyRestoredDesktop'
                $journal.probeNonce=[guid]::NewGuid().ToString('N')
                Write-GManagerPolicyJson $journalPath $journal
                $enableLog=$capabilities.ProbeTaskLogDisabled
                $desktopFailure=$null
                try{
                    if($enableLog){
                        $journal.restoreTaskLog=$true
                        Write-GManagerPolicyJson $journalPath $journal
                        Set-GManagerProbeTaskLog $true
                    }
                    Confirm-GManagerFinalPolicy $config $journal.probeNonce -Desktop -Interactive
                    if($baseline.PSObject.Properties.Name -contains 'playerExplorer' -and $baseline.playerExplorer -and !(Test-GManagerPlayerExplorer $config.Client.PlayerSid)){
                        throw 'Explorer početne radne površine igrača još nije potvrđen. Prijavite igrača radi završne provere.'
                    }
                }catch{
                    $desktopFailure=$_
                    throw
                }finally{
                    if($enableLog){
                        try{
                            Set-GManagerProbeTaskLog $false
                            $journal.restoreTaskLog=$false
                            Write-GManagerPolicyJson $journalPath $journal
                        }catch{
                            if(!$desktopFailure){throw}
                            $desktopFailure.Exception.Data['cleanupError']=$_.Exception.Message
                        }
                    }
                }
            }
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'enforcement-verification.json') @{verified=$false;timestamp=[DateTimeOffset]::UtcNow.ToString('o');state=$Action}
        }
        $journal.owned=@($rules.Keys);$journal.pending=@();$journal.modes=$modes;$journal.ruleXml=$rules
        $journal.probeNonce=$null
        $journal.phase=if($Action -eq 'Desktop'){'Administrative'}elseif($maintenanceActive){'MaintenanceLocked'}elseif($Action -eq 'Apply'){'Applied'}else{'Removed'}
        if($Action -eq 'Remove'){$journal.appIdService=$null}
        Write-GManagerPolicyJson $journalPath $journal
        if($EnableStrict){
            Write-GManagerPolicyJson $acceptancePath @{schema=1;provider='CSP';group=$journal.group;probeRun=$probeRun;playerSid=$sid;adminSid=$config.Client.VerificationSid
                build=$capabilities.Build;revision=$capabilities.Revision;edition=$capabilities.Edition;architecture=$capabilities.Architecture
                signingThumbprint=$config.Package.SigningThumbprint;physicalProbeTime=$physicalTime;blockEvent=$blockEvent}
        }
        Write-PolicyEvent 'COMPLETE'
    }catch{
        $failure=$_
        if($gmanagerTrace){$stage=$gmanagerTrace.phase;Complete-GManagerOperation $gmanagerTrace.span $failure;$gmanagerTrace.span=$null}
        $diagnostic=Get-GManagerFailureDetail $failure $stage
        $proof=@{verified=$false;timestamp=[DateTimeOffset]::UtcNow.ToString('o');state='FAILED';reason=$failure.Exception.Message;diagnostic=$diagnostic}
        Write-GManagerPolicyJson (Join-Path $StateDirectory 'enforcement-verification.json') $proof
        if((Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
            Write-GManagerPolicyJson (Join-Path $StateDirectory ("probe-failure-"+$Action+".json")) $proof
        }
        Write-PolicyEvent 'FAILED'
        # Never leave an interactive player using a partially applied/previous active policy.
        if($config -and $stage -ne 'VerifyRestoredDesktop'){try{Disconnect-GManagerPlayerSessions $config.Client.PlayerSid}catch{Write-PolicyEvent 'PLAYER_LOGOFF_FAILED'}}
        throw $failure
    }finally{
        try{if($gmanagerTrace){Complete-GManagerOperation $gmanagerTrace.span;$gmanagerTrace.span=$null};foreach($path in $probeFiles){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}}}
        finally{$mutex.ReleaseMutex();$mutex.Dispose()}
    }
}
