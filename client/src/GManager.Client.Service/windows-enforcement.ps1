# Shared, signed Windows capability/policy implementation. Dot-sourcing has no side effects.
Set-StrictMode -Version Latest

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
    [void] Invoke([string]$operation) {
        $output=& $this.Service --applocker-csp $operation $this.Scope 2>&1
        if($LASTEXITCODE -ne 0){throw "CSP operacija $operation nije uspela. $output"}
    }
    [xml] Read([bool]$effective) {
        $this.Invoke('read')
        $doc=[xml]::new()
        $doc.Load($this.File)
        return $doc
    }
    [void] Write([xml]$policy) {
        [IO.File]::WriteAllText($this.File,$policy.OuterXml,[Text.UTF8Encoding]::new($false))
        $this.Invoke('write')
    }
}
function New-GManagerPolicyProvider([string]$Selected,[string]$StateDirectory,$Config){
    if($selected -eq 'CSP'){
        $provider=[CspServiceAdapter]::new()
        $provider.Service=Join-Path $config.Client.InstallRoot 'service\GManager.Client.Service.exe'
        $provider.Scope=Split-Path $StateDirectory -Leaf
    }elseif($selected -eq 'PowerShell'){
        $provider=[AppLockerPowerShellProvider]::new()
    }else{throw 'Nepoznat provider u dnevniku politike.'}
    $provider.File=Join-Path $StateDirectory 'policy-transaction.xml'
    return $provider
}
function Get-GManagerWindowsCapabilities {
    $os=Get-CimInstance Win32_OperatingSystem
    $version=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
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
            $definition=Get-CimClass -Namespace 'root\cimv2\mdm\dmmap' -ClassName $class -ErrorAction Stop
            if(!$definition){throw 'WMI klasa nije pronađena.'}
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
function Assert-GManagerWindowsCapabilities($Capabilities,[switch]$Preflight) {
    # Edition and installed KB names are diagnostics, never evidence of enforcement.
    # KB5024351 is also superseded by cumulative updates; the live probe is authoritative.
    if($Capabilities.Build -lt 14393 -or $Capabilities.ProductType -ne 1 -or !$Capabilities.NativeProcess -or $Capabilities.PowerShellMajor -ne 5){throw 'Potreban je Windows 10 od build-a 14393 (primarni scenario je 22H2/19045) ili Windows 11 i Windows PowerShell 5.1.'}
    if(@($Capabilities.MissingCommands).Count){throw ('Nedostaju ugrađene Windows komponente: '+($Capabilities.MissingCommands -join ', '))}
    if(!$Capabilities.ApplicationIdentityAvailable -or (!$Preflight -and !$Capabilities.CspAvailable -and !$Capabilities.PowerShellAvailable) -or !$Capabilities.EventLogEnabled){throw "Nije potvrđena dostupnost Windows zaštite. CSP: $($Capabilities.CspError). PowerShell: $($Capabilities.PolicyError). AppIDSvc: $($Capabilities.ApplicationIdentityAvailable). Potrebni dnevnici događaja: $($Capabilities.MissingLogs -join ', ')."}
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
function Assert-GManagerProtectedPath([string]$Path,[switch]$Directory,[hashtable]$AncestorCache) {
    if($Path -notmatch '^[A-Za-z]:\\' -or $Path.Substring(2) -match '[:*?"%]|(^|\\)\.\.?($|\\)'){throw "Nedozvoljena lokalna putanja: $Path"}
    if(!(Test-Path -LiteralPath $Path)){throw "Putanja ne postoji: $Path"}
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $item=Get-Item -LiteralPath $Path -Force
    $first=$true;$checkedParents=@()
    while($item){
        if(!$first -and $null -ne $AncestorCache -and $AncestorCache.ContainsKey($item.FullName)){break}
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Reparse putanja nije dozvoljena: $($item.FullName)"}
        $acl=Get-Acl -LiteralPath $item.FullName
        if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted){throw "Putanja nije u pouzdanom vlasništvu: $($item.FullName)"}
        # InheritOnly ACEs do not grant access to this object. Ancestors may allow
        # creating unrelated files, but must not allow replacing this protected child.
        $mask=if($first){0xD0156}else{0xD0040}
        foreach($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
            if(($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0){continue}
            if($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and ([int]$rule.FileSystemRights -band $mask)){throw "Putanja je upisiva neprivilegovanom nalogu: $($item.FullName)"}
        }
        if(!$first){$checkedParents+=$item.FullName}
        $first=$false;$parent=Split-Path -Path $item.FullName -Parent
        $item=if($parent){Get-Item -LiteralPath $parent -Force}else{$null}
    }
    if($null -ne $AncestorCache){foreach($parent in $checkedParents){$AncestorCache[$parent]=$true}}
}
function Get-GManagerDllPaths([string[]]$Applications,[string]$InstallRoot,[string]$StateDirectory) {
    $roots=@((Join-Path $InstallRoot 'shell'),(Join-Path $InstallRoot 'service'))+@($Applications|ForEach-Object {Split-Path -Path $_ -Parent})|Sort-Object -Unique
    $version=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $clientVersion=(Get-Content -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json') -Raw|ConvertFrom-Json).Client.Version
    $appStamps=@($Applications|ForEach-Object { (Get-Item -LiteralPath $_).LastWriteTimeUtc.Ticks })
    $key=(@($roots)+@($appStamps)+@($version.CurrentBuildNumber,$version.UBR,$clientVersion) -join '|')
    $cachePath=Join-Path $StateDirectory 'dll-paths.json'
    $cache=@{}
    if(Test-Path -LiteralPath $cachePath){$loaded=Get-Content -Encoding UTF8 -LiteralPath $cachePath -Raw|ConvertFrom-Json;foreach($entry in $loaded.PSObject.Properties){$cache[$entry.Name]=@($entry.Value)}}
    if($cache.ContainsKey($key)){return $cache[$key]}
    $files=[Collections.Generic.List[string]]::new();$ancestors=@{}
    foreach($root in $roots){
        Assert-GManagerProtectedPath $root -Directory
        # Include directories in the audit: a writable subtree can supply an injected DLL.
        foreach($item in Get-ChildItem -LiteralPath $root -Recurse -Force){
            if($item.PSIsContainer -or $item.Extension -in @('.dll','.ocx') -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
                Assert-GManagerProtectedPath $item.FullName -AncestorCache $ancestors
                if(!$item.PSIsContainer -and $item.Extension -in @('.dll','.ocx')){$files.Add($item.FullName)}
            }
        }
    }
    # Exact OS DLL paths, never %WINDIR%\*: Windows contains user-writable subdirectories.
    foreach($relative in @('System32','SysWOW64','WinSxS','Microsoft.NET','assembly')){
        $root=Join-Path $env:WINDIR $relative
        if(!(Test-Path -LiteralPath $root)){continue}
        $recurse=$relative -in @('WinSxS','Microsoft.NET','assembly')
        foreach($file in Get-ChildItem -LiteralPath $root -Recurse:$recurse -File -Force|Where-Object {$_.Extension -in @('.dll','.ocx')}){
            try{Assert-GManagerProtectedPath $file.FullName -AncestorCache $ancestors;$files.Add($file.FullName)}catch{continue} # Unsafe OS DLL locations remain denied.
        }
    }
    $files=@($files|Sort-Object -Unique)
    if($cache.Count -ge 8){$cache=@{}}
    $cache[$key]=$files
    # Caller provides atomic, ACL-protected persistence (same implementation as the policy journal).
    Write-GManagerPolicyJson $cachePath $cache
    return $files
}
function ConvertTo-GManagerCanonicalRule([string]$Xml) {
    Add-Type -AssemblyName System.Security
    [xml]$document=$Xml;$transform=[Security.Cryptography.Xml.XmlDsigC14NTransform]::new();$transform.LoadInput($document)
    $reader=[IO.StreamReader]::new($transform.GetOutput([IO.Stream]));try{$reader.ReadToEnd()}finally{$reader.Dispose()}
}
function Remove-GManagerOwnedRules([xml]$Policy,$Journal) {
    $affected=@{}
    foreach($id in @($Journal.owned)+@($Journal.pending)){
        $node=$Policy.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")
        if($node){
            if(!$Journal.ruleXml.ContainsKey($id) -or (ConvertTo-GManagerCanonicalRule $node.OuterXml) -cne (ConvertTo-GManagerCanonicalRule $Journal.ruleXml[$id])){throw 'G-Manager pravilo je promenjeno; administrator mora razrešiti konflikt.'}
            $affected[$node.ParentNode.Type]=$true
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
    foreach($entry in @{Id=[guid]::NewGuid().ToString();Name='GManager.Client';Description='Owned by G-Manager Client';UserOrGroupSid=$Sid;Action=$Effect}.GetEnumerator()){$rule.SetAttribute($entry.Key,$entry.Value)}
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
function Add-GManagerRestrictions([xml]$Policy,[string]$Sid,[string[]]$Executables,[string[]]$Dlls) {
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
        # An exception to Deny is not an Allow when foreign collections already have rules.
        # Deny wins over Allow, including foreign broad Allow rules. A scoped wildcard
        # Allow supplies the exceptions without thousands of redundant Allow rules.
        if($exceptions.Count -and !$before.Count){Add-GManagerRule $Policy $collection $Sid 'Allow' @()}
        foreach($node in $collection.SelectNodes('*')){if($node.Id -notin $before){$rules[$node.Id]=$node.OuterXml}}
    }
    return @{modes=$modes;rules=$rules}
}
function Assert-GManagerEffectivePolicy([xml]$Effective,$Rules) {
    foreach($id in $Rules.Keys){
        $node=$Effective.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")
        if(!$node -or $node.ParentNode.EnforcementMode -ne 'Enabled' -or (ConvertTo-GManagerCanonicalRule $node.OuterXml) -cne (ConvertTo-GManagerCanonicalRule $Rules[$id])){throw 'Efektivna Windows politika ne sadrži aktivno, neizmenjeno G-Manager pravilo. Proverite GPO/MDM konflikte i Windows ažuriranja.'}
    }
}
function New-GManagerCollectionCanaries($Config,[string]$Prefix){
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
function Test-GManagerBlockEvent([string]$Log,[int]$Id,[datetime]$Since,[string]$Sid,[string]$Target){
    $events=@(Get-WinEvent -FilterHashtable @{LogName=('Microsoft-Windows-AppLocker/'+$Log);Id=$Id;StartTime=$Since} -ErrorAction SilentlyContinue)
    foreach($event in $events){
        [xml]$xml=$event.ToXml()
        $user=$xml.SelectNodes("//*[local-name()='TargetUser' or local-name()='UserId' or local-name()='UserSid' or @Name='TargetUser' or @Name='UserId' or @Name='UserSid']")
        if(!$user.Count){$user=$xml.SelectNodes("//*[local-name()='Security']/@UserID")}
        if(!@($user|Where-Object {$_.InnerText -eq $Sid}).Count){continue}
        $fields=$xml.SelectNodes("//*[local-name()='UserData' or local-name()='EventData']//*[not(*)]")
        foreach($field in $fields){
            $value=$field.InnerText
            if($value -ieq $Target -or $value.EndsWith(('\'+$Target),[StringComparison]::OrdinalIgnoreCase) -or
                ($Id -eq 8022 -and $value.StartsWith(($Target+'_'),[StringComparison]::OrdinalIgnoreCase))){return $true}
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
function Get-GManagerForeignPolicyStamp([string]$Group,[switch]$RejectForeignCsp,[switch]$RejectGroupPolicy) {
    $entries=[Collections.Generic.List[string]]::new()
    $namespace='root\cimv2\mdm\dmmap'
    foreach($suffix in @('ApplicationLaunchRestrictions01_EXE03','DLL03','MSI03','Script03','ApplicationLaunchRestrictions01_StoreApps03')){
        try{
            foreach($row in Get-CimInstance -Namespace $namespace -ClassName ('MDM_AppLocker_'+$suffix) -ErrorAction Stop){
                if($row.ParentID -ne ('./Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/GManager-'+$Group)){
                    if($RejectForeignCsp -and ($row.Policy -or $row.EnforcementMode)){throw 'Postojeća MDM AppLocker politika zahteva proveru administratora. Primena je zaustavljena.'}
                    $entries.Add("$($row.ParentID)|$($row.InstanceID)|$($row.Policy)")
                }
            }
        }catch [Microsoft.Management.Infrastructure.CimException]{
            if($_.Exception.StatusCode -notin @('InvalidNamespace','InvalidClass','NotFound')){throw}
        }
    }
    $root='HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    if(Test-Path -LiteralPath $root){
        foreach($key in Get-ChildItem -LiteralPath $root -Recurse -ErrorAction Stop){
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
function Assert-GManagerRecoveryTask([string]$StateDirectory){
    if((Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
        $task=Get-ScheduledTask -TaskName GManagerCspProbeRollback -ErrorAction Stop
        $config=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json')|ConvertFrom-Json
        $run=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'probe-result.json')|ConvertFrom-Json
        $tool=Join-Path $config.Client.InstallRoot 'Test-CspCompatibility.ps1'
        $arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+$tool+'" -Rollback -RunId '+([guid]$run.runId).ToString()
        if($task.State -eq 'Disabled' -or !$task.Settings.Enabled -or !$task.Settings.StartWhenAvailable -or $task.Settings.DisallowStartIfOnBatteries -or $task.Settings.StopIfGoingOnBatteries -or
            $task.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or @($task.Actions).Count -ne 1 -or
            $task.Actions[0].Execute -ne (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -or $task.Actions[0].Arguments -ne $arguments -or
            !@($task.Triggers|Where-Object {$_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger'}).Count -or
            !@($task.Triggers|Where-Object {$_.Enabled -and $_.Repetition -and $_.Repetition.Interval -eq 'PT5M'}).Count){throw 'Nezavisni rollback probne transakcije nije spreman.'}
        return
    }
    $task=Get-ScheduledTask -TaskName GManagerClientRecovery -ErrorAction Stop
    $arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+(Join-Path $StateDirectory 'recovery\gmanagerctl.ps1')+'" watchdog'
    if($task.State -eq 'Disabled' -or !$task.Settings.Enabled -or $task.Settings.DisallowStartIfOnBatteries -or $task.Settings.StopIfGoingOnBatteries -or $task.Principal.UserId -notin @('SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM') -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -or $task.Actions[0].Arguments -ne $arguments -or !@($task.Triggers|Where-Object {$_.Enabled -and $_.Repetition -and $_.Repetition.Interval -eq 'PT1M'}).Count){throw 'Nezavisni SYSTEM oporavak nije spreman.'}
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
function Confirm-GManagerFinalPolicy($Config,[string]$Nonce,[switch]$OtherUser,[switch]$Desktop,[switch]$Interactive) {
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
                if(!$OtherUser -and !$Desktop -and $info.LastTaskResult -ne 0 -and (Test-GManagerBlockEvent 'EXE and DLL' 8004 $start $sid 'GManager.Client.Service.exe')){return}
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
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 30))
    $stream=[IO.FileStream]::new($Path+'.tmp',[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    for($attempt=0;;$attempt++){
        try{
            if(Test-Path -LiteralPath $Path){[IO.File]::Replace($Path+'.tmp',$Path,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($Path+'.tmp',$Path)}
            break
        }catch [IO.IOException]{if($attempt -ge 9){throw};Start-Sleep -Milliseconds 25}
    }
}
function Invoke-GManagerPolicyTransaction {
    param([string]$Action,[string]$StateDirectory,[switch]$VerifyEnforcement,[guid]$ProbeRunId=[guid]::Empty)
    $lock=[Threading.Mutex]::new($false,'Global\GManager.Client.Policy')
    $held=$false
    try{
        try{$held=$lock.WaitOne(180000)}catch [Threading.AbandonedMutexException]{$held=$true}
        if(!$held){throw 'Druga promena politike je u toku.'}
        if($Action -in @('Apply','Remove') -and (Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
            $run=Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $StateDirectory 'probe-result.json')|ConvertFrom-Json
            if($ProbeRunId -eq [guid]::Empty -or $run.runId -ne $ProbeRunId.ToString() -or
                ($Action -eq 'Apply' -and (!$run.applyRequested -or $run.restoring -or ($run.PSObject.Properties.Name -contains 'rollback' -and $run.rollback))) -or ($Action -eq 'Remove' -and !$run.restoring)){
                throw 'Zahtev pripada prethodnoj ili završenoj probi.'
            }
        }
        $journalPath=Join-Path $StateDirectory 'policy-journal.json'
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
    }finally{if($held){$lock.ReleaseMutex()};$lock.Dispose()}
}
function Invoke-GManagerPolicyWrite {
    param([string]$Action,[string]$StateDirectory,[switch]$VerifyEnforcement,[switch]$PowerShellRetry)
    $mutex=[Threading.Mutex]::new($false,'Global\GManager.Client.Policy')
    $acquired=$false
    try{$acquired=$mutex.WaitOne(180000)}catch [Threading.AbandonedMutexException]{$acquired=$true}
    if(!$acquired){$mutex.Dispose();throw 'Druga promena politike je u toku.'}
    function Write-PolicyEvent([string]$Result) {
        @{timestamp=[DateTimeOffset]::UtcNow.ToString('o');eventCode=('POLICY_'+$Action.ToUpperInvariant());state=$Result;actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}|ConvertTo-Json -Compress|Add-Content -LiteralPath (Join-Path $StateDirectory 'policy-events.jsonl') -Encoding UTF8
    }
    function Write-ProbeStage([string]$Name){
        if((Split-Path $StateDirectory -Leaf) -eq 'CspProbe'){
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'probe-progress.json') @{action=$Action;phase=$Name;time=[DateTimeOffset]::UtcNow.ToString('o')}
        }
        return $Name
    }
    $stage=$Action
    $probeFiles=@();$config=$null;$journalPath=Join-Path $StateDirectory 'policy-journal.json'
    try {
        $config=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $StateDirectory 'client.json') -Raw|ConvertFrom-Json
        if($config.Client.Mode -ne 'Production'){throw 'Windows restrikcije nisu dostupne u development režimu.'}
        $capabilities=Get-GManagerWindowsCapabilities
        $fresh=$PowerShellRetry -or !(Test-Path -LiteralPath $journalPath)
        if($fresh -and $Action -ne 'Apply'){return}
        $loaded=if(!$fresh){Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw|ConvertFrom-Json}
        if($loaded -and $loaded.PSObject.Properties.Name -contains 'restoreTaskLog' -and $loaded.restoreTaskLog){
            Set-GManagerProbeTaskLog $false
            $loaded.restoreTaskLog=$false
            Write-GManagerPolicyJson $journalPath $loaded
            $capabilities=Get-GManagerWindowsCapabilities
        }
        $scope=Split-Path $StateDirectory -Leaf
        if($loaded){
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
            Write-GManagerPolicyJson $journalPath $journal
        }else{
            $journal=@{provider=$selected;group=$null;baseline=$loaded.baseline;owned=@($loaded.owned);pending=@($loaded.pending);modes=@{};ruleXml=@{};phase=$loaded.phase;appIdService=$null;probeNonce=$null;serviceRestoreNeedsReboot=$false}
            if($loaded.PSObject.Properties.Name -contains 'group'){$journal.group=$loaded.group}
            foreach($entry in $loaded.modes.PSObject.Properties){$journal.modes[$entry.Name]=$entry.Value}
            foreach($entry in $loaded.ruleXml.PSObject.Properties){$journal.ruleXml[$entry.Name]=$entry.Value}
            if($loaded.PSObject.Properties.Name -contains 'appIdService'){$journal.appIdService=$loaded.appIdService}
            if($loaded.PSObject.Properties.Name -contains 'probeNonce' -and $loaded.probeNonce){Remove-GManagerProbeArtifacts $config $loaded.probeNonce}
            if($loaded.PSObject.Properties.Name -contains 'serviceRestoreNeedsReboot'){$journal.serviceRestoreNeedsReboot=[bool]$loaded.serviceRestoreNeedsReboot}
        }
        # Reconcile an interrupted write from the Local store, never from Effective/domain GPO.
        if($fresh -and $selected -eq 'CSP'){$current=$provider.Read($false)}
        if($Action -in @('Apply','Suspend')){
            $foreign=Get-GManagerForeignPolicyStamp $journal.group -RejectForeignCsp -RejectGroupPolicy:($selected -eq 'CSP')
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
                Write-GManagerPolicyJson (Join-Path $StateDirectory 'probe-baseline.json') @{group=$journal.group;foreign=$foreign}
            }
        }
        $stage=Write-ProbeStage 'PreparePolicy'
        Remove-GManagerOwnedRules $current $journal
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
        $rules=@{};$modes=@{}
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
            foreach($path in $paths){Assert-GManagerProtectedPath $path}
            if($maintenanceActive){$paths=@()} # Admin sessions remain unrestricted; player enforcement persists across reboot.
            $shell=Join-Path $config.Client.InstallRoot 'shell\GManager.Client.Shell.exe'
            Assert-GManagerProtectedPath $shell
            $essentials=@('LogonUI.exe','userinit.exe','winlogon.exe','dwm.exe','fontdrvhost.exe','ctfmon.exe','RuntimeBroker.exe','sihost.exe','taskhostw.exe')|ForEach-Object {Join-Path $env:WINDIR "System32\$_"}
            $executables=@($paths)+@($shell)+@($essentials|Where-Object {Test-Path -LiteralPath $_})
            foreach($path in $executables){Assert-GManagerProtectedPath $path}
            $trustedPaths=$paths
            $trustedFile=Join-Path $StateDirectory 'trusted-applications.json'
            if(Test-Path -LiteralPath $trustedFile){$trustedPaths=Read-GManagerPathList $trustedFile}
            foreach($path in $trustedPaths){Assert-GManagerProtectedPath $path}
            $stage=Write-ProbeStage 'InventoryDllPaths'
            $dlls=@(Get-GManagerDllPaths $trustedPaths $config.Client.InstallRoot $StateDirectory)
            $evidence=$null
            if(!$VerifyEnforcement){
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
                $artifact=Add-GManagerRestrictions $current $sid (@($executables)+@($probeExe,$positive,($prefix+'.host.exe'))) $dlls
                $rules=$artifact.rules;$modes=$artifact.modes
                $journal.owned=@((@($journal.owned)+@($journal.pending))|Select-Object -Unique)
                $journal.pending=@($rules.Keys);$journal.modes=$modes
                foreach($entry in $rules.GetEnumerator()){$journal.ruleXml[$entry.Key]=$entry.Value}
                $journal.phase='Applying'
                if(!$journal.appIdService){
                    $serviceSettings=Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\AppIDSvc'
                    $delayed=if($serviceSettings.PSObject.Properties.Name -contains 'DelayedAutoStart'){[int]$serviceSettings.DelayedAutoStart}else{0}
                    $journal.appIdService=@{foreignPolicyStamp=(Get-GManagerForeignPolicyStamp $journal.group);start=[int]$serviceSettings.Start;delayedAutoStart=$delayed;delayedPresent=($serviceSettings.PSObject.Properties.Name -contains 'DelayedAutoStart');wasRunning=((Get-Service AppIDSvc).Status -eq 'Running')}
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
                # Revoke the two temporary executable exceptions before accepting the installation.
                Remove-GManagerOwnedRules $current @{owned=@($rules.Keys);pending=@();ruleXml=$rules;modes=$modes}
                $artifact=Add-GManagerRestrictions $current $sid $executables $dlls
                $rules=$artifact.rules;$modes=$artifact.modes
            }else{
                $artifact=Add-GManagerRestrictions $current $sid $executables $dlls
                $rules=$artifact.rules;$modes=$artifact.modes
                Start-Service AppIDSvc
            }
            # Union remains recoverable if power is lost on either side of this second write.
            $journal.owned=@((@($journal.owned)+@($journal.pending))|Select-Object -Unique);$journal.pending=@($rules.Keys);$journal.modes=$modes
            foreach($entry in $rules.GetEnumerator()){$journal.ruleXml[$entry.Key]=$entry.Value}
            $journal.phase='Verifying';Write-GManagerPolicyJson $journalPath $journal
            $stage=Write-ProbeStage 'WriteFinalPolicy'
            $provider.Write($current)
            Assert-GManagerEffectivePolicy ($provider.Read($false)) $rules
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
            Confirm-GManagerFinalPolicy $config $witness -Interactive:($scope -eq 'CspProbe')
            if($VerifyEnforcement){Confirm-GManagerFinalPolicy $config $witness -OtherUser -Interactive:($scope -eq 'CspProbe')}
            if(Test-Path -LiteralPath $startupFile){
                $baseline=(Get-Content -Encoding UTF8 -LiteralPath $startupFile -Raw|ConvertFrom-Json).baseline
                try{$changes=Get-GManagerStartupInventory $sid $config}catch{$changes=$_.Exception.Message}
                if($changes -cne $baseline){Write-GManagerPolicyJson (Join-Path $StateDirectory 'startup-review.json') @{sid=$sid;before=$baseline;after=$changes}}
                Remove-Item -LiteralPath $startupFile
            }
            $capabilities.EnforcementVerified=$true
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'windows-capabilities.json') $capabilities
            $physicalTime=if($VerifyEnforcement){[DateTimeOffset]::UtcNow.ToString('o')}else{$evidence.physicalProbeTime}
            Write-GManagerPolicyJson (Join-Path $StateDirectory 'enforcement-verification.json') @{schema=3;provider=$selected;verified=$true;timestamp=[DateTimeOffset]::UtcNow.ToString('o');physicalProbeTime=$physicalTime;bootTime=$capabilities.BootTime;build=$capabilities.Build;revision=$capabilities.Revision;playerSid=$sid;clientVersion=$config.Client.Version;collections=@('Exe','Script','Msi','Dll','Appx');physicalProbe=@('EXE_ALLOW','EXE_DENY','DLL_ALLOW','DLL_DENY','SCRIPT_DENY','MSI_DENY','APPX_DENY');interactiveAcceptance='REQUIRED'}
        }else{
            $stage=Write-ProbeStage 'RestorePolicy'
            $journal.phase='Restoring';Write-GManagerPolicyJson $journalPath $journal
            if((@($journal.owned)+@($journal.pending)).Count){
                Start-Service AppIDSvc
                (Get-Service AppIDSvc).WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running,[TimeSpan]::FromSeconds(15))
            }
            $provider.Write($current)
            $restored=$provider.Read($false)
            foreach($id in @($journal.owned)+@($journal.pending)){if($restored.SelectSingleNode("/AppLockerPolicy/RuleCollection/*[@Id='$id']")){throw 'Windows nije uklonio G-Manager pravilo.'}}
            if($Action -eq 'Desktop'){
                $journal.probeNonce=[guid]::NewGuid().ToString('N');Write-GManagerPolicyJson $journalPath $journal
                Confirm-GManagerFinalPolicy $config $journal.probeNonce -Desktop
            }
            $baselinePath=Join-Path $StateDirectory 'probe-baseline.json'
            if($Action -eq 'Remove' -and $scope -eq 'CspProbe' -and (Test-Path -LiteralPath $baselinePath)){
                $baseline=Get-Content -Raw -Encoding UTF8 -LiteralPath $baselinePath|ConvertFrom-Json
                if($baseline.group -ne $journal.group -or $baseline.foreign -cne (Get-GManagerForeignPolicyStamp $journal.group)){throw 'Nezavisna Windows politika se razlikuje od početnog stanja probe.'}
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
                    if($journal.appIdService.start -ne 2 -and $journal.appIdService.PSObject.Properties.Name -contains 'foreignPolicyStamp' -and
                        (Get-GManagerForeignPolicyStamp $journal.group) -ne $journal.appIdService.foreignPolicyStamp){throw 'Tuđe politike su se promenile. AppIDSvc ostaje aktivan do lokalne provere.'}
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
        Write-PolicyEvent 'COMPLETE'
    }catch{
        $failure=$_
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
        try{foreach($path in $probeFiles){if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path -Force}}}
        finally{$mutex.ReleaseMutex();$mutex.Dispose()}
    }
}
