# Shared implementation. This file and all production scripts must be Authenticode signed at release.
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$script:ClientRoot=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GManager Client'
$script:ClientState=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GManager\Client'
$script:PowerShell=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
function Assert-Administrator {
    if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Otvorite CMD ili PowerShell kao administrator (Run as administrator / UAC).'}
}
function Enter-ClientMutex($Mutex,[int]$Timeout=0) {
    try{return $Mutex.WaitOne($Timeout)}catch [Threading.AbandonedMutexException]{return $true}
}
function Assert-NoReparse([string]$Path) {
    $item=[IO.Path]::GetFullPath($Path)
    while($item){if(Test-Path -LiteralPath $item){if((Get-Item -LiteralPath $item -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw "Reparse putanja nije dozvoljena: $item"}};$parent=Split-Path -Path $item -Parent;if($parent -eq $item){break};$item=$parent}
}
function New-ProtectedDirectory([string]$Path,[switch]$Readable) {
    Assert-NoReparse $Path
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach($sid in @('S-1-5-18','S-1-5-32-544')){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))}
    if($Readable){$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'),'ReadAndExecute','ContainerInherit,ObjectInherit','None','Allow'))}
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    if(!(Test-Path -LiteralPath $Path)){[IO.DirectoryInfo]::new($Path).Create($acl)}else{Set-Acl -LiteralPath $Path -AclObject $acl}
}
function Write-AtomicJson([string]$Path,$Value) {
    Assert-NoReparse $Path
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth 30))
    $stream=[IO.FileStream]::new($Path+'.tmp',[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    for($attempt=0;;$attempt++){
        try{if(Test-Path -LiteralPath $Path){[IO.File]::Replace($Path+'.tmp',$Path,[System.Management.Automation.Language.NullString]::Value)}else{[IO.File]::Move($Path+'.tmp',$Path)};break}
        catch [IO.IOException]{if($attempt -ge 9){throw};Start-Sleep -Milliseconds 25}
    }
}
function Read-ClientConfig { Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'client.json') -Raw|ConvertFrom-Json }
function Write-Operation([string]$Operation,[string]$Result) {
    $record=@{timestamp=[DateTimeOffset]::UtcNow.ToString('o');eventCode=$Operation;state=$Result;actor=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}|ConvertTo-Json -Compress
    Add-Content -LiteralPath (Join-Path $script:ClientState 'management.jsonl') -Value $record -Encoding UTF8
}
function Invoke-Native([string]$File,[string[]]$Arguments) { & $File @Arguments | Out-Host;if($LASTEXITCODE -ne 0){throw "Windows komanda nije uspela: $File (kod $LASTEXITCODE)"} }
function Invoke-ClientPipe([string]$Type,[switch]$Admin) {
    $name='GManager.Client';if($Admin){$name+='.Admin'}
    $pipe=[IO.Pipes.NamedPipeClientStream]::new('.',$name,[IO.Pipes.PipeDirection]::InOut,[IO.Pipes.PipeOptions]::Asynchronous,[Security.Principal.TokenImpersonationLevel]::Impersonation)
    $reader=$null;$writer=$null
    try{
        $pipe.Connect(3000)
        if(-not ('GManager.PipePeer' -as [type])){
            Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; namespace GManager { public static class PipePeer { [DllImport("kernel32.dll",SetLastError=true)] public static extern bool GetNamedPipeServerProcessId(IntPtr pipe,out uint pid); } }'
        }
        [uint32]$serverPid=0
        $service=Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"
        if(!$service -or ![GManager.PipePeer]::GetNamedPipeServerProcessId($pipe.SafePipeHandle.DangerousGetHandle(),[ref]$serverPid) -or $service.ProcessId -ne $serverPid -or $service.State -ne 'Running'){throw 'Lokalni IPC server nije instalirani G-Manager Windows servis.'}
        $reader=[IO.StreamReader]::new($pipe,[Text.UTF8Encoding]::new($false),$false,4096,$true)
        $writer=[IO.StreamWriter]::new($pipe,[Text.UTF8Encoding]::new($false),4096,$true);$writer.AutoFlush=$true
        $writer.WriteLine((@{Type=$Type;RequestId=[guid]::NewGuid().ToString('N')}|ConvertTo-Json -Compress))
        $read=$reader.ReadLineAsync();if(!$read.Wait(15000)){throw 'Lokalni servis nije odgovorio na vreme.'}
        $result=$read.Result|ConvertFrom-Json
        if(!$result.Success){throw $result.Error}
        return $result
    }finally{if($reader){$reader.Dispose()};if($writer){$writer.Dispose()};$pipe.Dispose()}
}
function Assert-Https([string]$Url) {
    $uri=[uri]$Url
    if(!$uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Fragment){throw 'Adresa mora biti apsolutni HTTPS URL bez kredencijala.'}
    return $uri
}
function Assert-ReleaseCompatibility($Manifest,[int]$WindowsBuild) {
    if($Manifest.PSObject.Properties.Name -notcontains 'minimumWindowsBuild' -or $WindowsBuild -lt [int]$Manifest.minimumWindowsBuild){throw 'Ova verzija zahteva noviji Windows build. Instalacija nije započeta.'}
    if($Manifest.PSObject.Properties.Name -notcontains 'enforcementProtocol' -or $Manifest.enforcementProtocol -ne 1){throw 'Paket koristi nepodržan enforcement protokol.'}
}
function Get-HttpsJson([string]$Url) {
    [void](Assert-Https $Url)
    Invoke-RestMethod -Uri $Url -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 20
}
function Get-HttpsFile([string]$Url,[string]$Output) {
    [void](Assert-Https $Url)
    Invoke-WebRequest -Uri $Url -OutFile $Output -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 120
}
function Assert-SetupOrigin([string]$Url) {
    $uri=Assert-Https $Url
    if($uri.AbsolutePath -ne '/' -or $uri.Query){throw 'Unesite samo HTTPS adresu servera, bez putanje ili parametara.'}
    return $uri
}
function Get-SetupServer([uri]$Origin,[string]$Subject,[string]$Thumbprint) {
    $data=Get-HttpsJson ([uri]::new($Origin,'api/v1/stations/client-package').AbsoluteUri)
    if($data.status -ne 'RELEASED' -or $data.signingSubject -cne $Subject -or $data.signingThumbprint -ine $Thumbprint -or
        $data.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $data.version -notmatch '^\d+\.\d+\.\d+(\.\d+)?$'){
        throw 'Server nema objavljeno produkciono izdanje očekivanog izdavača.'
    }
    $key=[Convert]::FromBase64String($data.policySigningPublicKey)
    if(!$data.policySigningKeyId -or $key.Length -ne 44 -or [BitConverter]::ToString($key,0,12).Replace('-','') -ne '302A300506032B6570032100'){
        throw 'Server nema ispravan javni Ed25519 policy ključ.'
    }
    return $data
}
function Get-LocalCaCertificate([string]$Path,[string]$ExpectedSha256) {
    $pin=$ExpectedSha256.Replace(':','').Trim()
    if($pin -notmatch '^[a-fA-F0-9]{64}$'){throw 'Unesite SHA-256 fingerprint CA dobijen pouzdanim kanalom.'}
    $bytes=[IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
    if($bytes.Length -gt 64KB -or [Security.Cryptography.X509Certificates.X509Certificate2]::GetCertContentType($bytes) -ne 'Cert'){
        throw 'Izaberite jedan javni root CA sertifikat (.cer ili .crt).'
    }
    $certificate=[Security.Cryptography.X509Certificates.X509Certificate2]::new($bytes)
    try{
        $sha=[Security.Cryptography.SHA256]::Create()
        try{$actual=[BitConverter]::ToString($sha.ComputeHash($certificate.RawData)).Replace('-','')}finally{$sha.Dispose()}
        if($actual -ine $pin){throw 'SHA-256 fingerprint lokalnog CA sertifikata se ne podudara.'}
        $now=Get-Date
        $constraints=$certificate.Extensions['2.5.29.19']
        $usage=$certificate.Extensions['2.5.29.15']
        if(!$constraints -or !$constraints.CertificateAuthority -or $certificate.HasPrivateKey -or
            [Convert]::ToBase64String($certificate.SubjectName.RawData) -cne [Convert]::ToBase64String($certificate.IssuerName.RawData) -or
            $certificate.NotBefore -gt $now -or $certificate.NotAfter -le $now -or
            ($usage -and !($usage.KeyUsages -band [Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign))){
            throw 'Datoteka nije važeći root CA sertifikat.'
        }
        return @{Certificate=$certificate;Sha256=$actual}
    }catch{$certificate.Dispose();throw}
}
function Test-SetupTcp([string]$Address,[int]$Port) {
    $tcp=[Net.Sockets.TcpClient]::new()
    try{
        $connect=$tcp.ConnectAsync($Address,$Port)
        return $connect.Wait(4000) -and $tcp.Connected
    }catch{return $false}finally{$tcp.Dispose()}
}
function Read-SetupHosts([string]$Path) {
    Assert-NoReparse $Path
    $bytes=[IO.File]::ReadAllBytes($Path)
    $encoding=[Text.Encoding]::GetEncoding(28591)
    $text=$encoding.GetString($bytes)
    if($text.Contains([char]0)){throw 'Windows hosts koristi nepodržano kodiranje. Proverite datoteku ručno.'}
    return $text
}
function Get-SetupHostsPath { Join-Path $env:WINDIR 'System32\drivers\etc\hosts' }
function Get-SetupHostEntries([string]$Text,[string]$HostName) {
    $body=$Text -replace '^\xEF\xBB\xBF',''
    foreach($line in ($body -split '\r?\n')){
        $fields=($line -split '#',2)[0].Trim() -split '\s+'
        if($fields.Count -gt 1 -and $HostName -in $fields[1..($fields.Count-1)]){$fields[0]}
    }
}
function Resolve-SetupAddresses([string]$Name) {
    try{[Net.Dns]::GetHostAddresses($Name) | ForEach-Object IPAddressToString}
    catch [Net.Sockets.SocketException] {
        if($_.Exception.GetBaseException().SocketErrorCode -notin @('HostNotFound','NoData')){throw}
    }
}
function Get-SetupNetworkPlan([uri]$Origin,[string]$LanIPv4,[switch]$AllowHostsFallback) {
    $addresses=@(Resolve-SetupAddresses $Origin.DnsSafeHost)
    if($LanIPv4 -and @($addresses | Where-Object {$_ -ne $LanIPv4}).Count){
        throw 'DNS ili hosts pokazuje na drugu adresu. Administrator prvo mora da razreši sukob.'
    }
    $addHosts=!$addresses.Count -and $AllowHostsFallback -and $Origin.DnsSafeHost -eq 'gmanager.test' -and $Origin.Port -eq 8443
    if($addHosts){
        if($LanIPv4 -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or [ipaddress]::Parse($LanIPv4).ToString() -ne $LanIPv4 -or $LanIPv4 -match '^(0\.|127\.|169\.254\.|22[4-9]\.|23\d\.|2[4-9]\d\.)'){
            throw 'Pripremljena LAN IPv4 adresa nije ispravna.'
        }
        $hostsPath=Get-SetupHostsPath
        if(@(Get-SetupHostEntries (Read-SetupHosts $hostsPath) $Origin.DnsSafeHost).Count){throw 'Zatečen je postojeći hosts zapis. Proverite ga ručno.'}
    }elseif(!$addresses.Count){throw 'DNS ime servera nije dostupno.'}
    $target=if($addHosts){$LanIPv4}else{$Origin.DnsSafeHost}
    if(!(Test-SetupTcp $target $Origin.Port)){throw 'TCP veza nije dostupna. Proverite LAN, Docker mapiranje porta i Windows Firewall.'}
    return @{AddHosts=$addHosts;Target=$target}
}
function Set-SetupHostsText([string]$Path,[string]$Before,[string]$After) {
    if((Read-SetupHosts $Path) -cne $Before){throw 'Windows hosts je izmenjen tokom provere. Pokušajte ponovo.'}
    $pending=$Path+'.'+[guid]::NewGuid().ToString('N')+'.gmanager'
    try{
        [IO.File]::WriteAllBytes($pending,[Text.Encoding]::GetEncoding(28591).GetBytes($After))
        [IO.File]::Replace($pending,$Path,[System.Management.Automation.Language.NullString]::Value)
    }finally{if([IO.File]::Exists($pending)){[IO.File]::Delete($pending)}}
    Clear-DnsClientCache
}
function Register-SetupHosts([string]$Address) {
    $path=Get-SetupHostsPath
    $journal=Join-Path $script:ClientState 'installed-hosts.json'
    if(Test-Path -LiteralPath $journal){
        $record=Get-Content -LiteralPath $journal -Encoding UTF8 -Raw | ConvertFrom-Json
        if($record.phase -ne 'Removed'){throw 'Postoji aktivna G-Manager hosts evidencija. Prvo završite recovery ili deinstalaciju.'}
    }
    $before=Read-SetupHosts $path
    if(@(Get-SetupHostEntries $before 'gmanager.test').Count){throw 'Postojeći hosts zapis nije izmenjen.'}
    $token=[guid]::NewGuid().ToString('N')
    $line="$Address gmanager.test # G-Manager Setup $token"
    $separator=if($before.Length -and !$before.EndsWith("`n")){"`r`n"}else{''}
    Write-AtomicJson $journal @{line=$line;token=$token;phase='Pending'}
    Set-SetupHostsText $path $before ($before+$separator+$line+"`r`n")
    Write-Operation 'LOCAL_HOSTS_ADDED' $Address
}
function Remove-OwnedSetupHosts {
    $journal=Join-Path $script:ClientState 'installed-hosts.json'
    if(!(Test-Path -LiteralPath $journal)){return}
    $record=Get-Content -LiteralPath $journal -Encoding UTF8 -Raw | ConvertFrom-Json
    if($record.phase -eq 'Removed'){return}
    if($record.token -notmatch '^[a-f0-9]{32}$' -or $record.line -cnotmatch ('^\d{1,3}(?:\.\d{1,3}){3} gmanager\.test # G-Manager Setup '+$record.token+'$')){throw 'Neispravna G-Manager hosts evidencija.'}
    $path=Get-SetupHostsPath
    $before=Read-SetupHosts $path
    $pattern='(?m)^'+[regex]::Escape($record.line)+'(?:\r?\n|$)'
    $lines=[regex]::Matches($before,$pattern)
    $markers=[regex]::Matches($before,[regex]::Escape($record.token))
    if($lines.Count -gt 1 -or $lines.Count -ne $markers.Count){throw 'G-Manager hosts zapis je ručno izmenjen. Razrešite zapis bez uklanjanja tuđih unosa.'}
    if($lines.Count){Set-SetupHostsText $path $before ([regex]::Replace($before,$pattern,''))}
    $record.phase='Removed';Write-AtomicJson $journal $record
    Write-Operation 'LOCAL_HOSTS_REMOVED' 'OWNED_ENTRY_ONLY'
}
function Assert-Signature([string]$Path,[string]$Subject,[string]$Thumbprint) {
    $sig=Get-AuthenticodeSignature -LiteralPath $Path
    if($sig.Status -ne 'Valid' -or !$sig.SignerCertificate -or $sig.SignerCertificate.Subject -cne $Subject -or $sig.SignerCertificate.Thumbprint -ine $Thumbprint){throw "Nevažeći ili nepouzdan digitalni potpis: $([IO.Path]::GetFileName($Path))"}
}
function Assert-Package([string]$Directory,[string]$Subject,[string]$Thumbprint) {
    Assert-NoReparse $Directory
    $manifestPath=Join-Path $Directory 'release.json'
    $signaturePath=Join-Path $Directory 'release.p7s'
    Add-Type -AssemblyName System.Security
    $cms=[Security.Cryptography.Pkcs.SignedCms]::new([Security.Cryptography.Pkcs.ContentInfo]::new([IO.File]::ReadAllBytes($manifestPath)),$true)
    $cms.Decode([IO.File]::ReadAllBytes($signaturePath));$cms.CheckSignature($false)
    if($cms.SignerInfos.Count -ne 1 -or $cms.SignerInfos[0].Certificate.Subject -cne $Subject -or $cms.SignerInfos[0].Certificate.Thumbprint -ine $Thumbprint){throw 'Release manifest nema očekivani potpis izdavača.'}
    $manifest=Get-Content -Encoding UTF8 -LiteralPath $manifestPath -Raw|ConvertFrom-Json
    if($manifest.mode -ne 'Production' -or $manifest.version -notmatch '^\d+\.\d+\.\d+(\.\d+)?$'){throw 'Produkcioni paket ne sme sadržati development konfiguraciju.'}
    $expected=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    [void]$expected.Add('release.json');[void]$expected.Add('release.p7s')
    foreach($item in Get-ChildItem -LiteralPath $Directory -Recurse -Force){Assert-NoReparse $item.FullName}
    foreach($entry in $manifest.files){
        if([IO.Path]::IsPathRooted($entry.path) -or $entry.path -match '(^|[\\/])\.\.([\\/]|$)|:'){throw 'Neispravna putanja u manifestu.'}
        $path=Join-Path $Directory $entry.path;Assert-NoReparse $path
        if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $entry.sha256){throw "SHA-256 se ne podudara: $($entry.path)"}
        if([IO.Path]::GetExtension($path) -in @('.exe','.ps1') -or [IO.Path]::GetFileName($path) -like 'GManager.*.dll'){Assert-Signature $path $Subject $Thumbprint}
        if(!$expected.Add($entry.path.Replace('/','\'))){throw 'Manifest sadrži dupliranu putanju.'}
    }
    foreach($file in Get-ChildItem -LiteralPath $Directory -Recurse -Force -File){Assert-NoReparse $file.FullName;$relative=$file.FullName.Substring($Directory.TrimEnd('\').Length+1);if(!$expected.Contains($relative)){throw "Datoteka nije navedena u potpisanom manifestu: $relative"}}
    foreach($required in @('service\GManager.Client.Service.exe','shell\GManager.Client.Shell.exe','service\apply-policy.ps1','service\windows-enforcement.ps1','gmanagerctl.ps1','client-management.ps1','update-client.ps1','uninstall-service.ps1','GManager-Setup.ps1','gmanagerctl.cmd')){if($required -notin $expected){throw "Nedostaje obavezna datoteka: $required"}}
    $settings=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $Directory 'service\appsettings.json') -Raw|ConvertFrom-Json
    if($settings.Client.Mode -ne 'Production' -or $settings.Client.Version -ne $manifest.version){throw 'Release konfiguracija nije produkciona.'}
    return $manifest
}
function Expand-ClientPackage([string]$Archive,[string]$Directory) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip=[IO.Compression.ZipFile]::OpenRead($Archive)
    try{
        $seen=@{};[long]$size=0
        foreach($entry in $zip.Entries){$name=$entry.FullName.Replace('/','\');$size+=$entry.Length
            if($name -match '(^|\\)\.\.($|\\)|:|^[\\/]|[. ]($|\\)' -or $seen.ContainsKey($name.ToLowerInvariant()) -or $size -gt 4GB -or (($entry.ExternalAttributes -shr 16) -band 0xF000) -eq 0xA000){throw 'Paket sadrži nedozvoljene putanje, linkove ili je prevelik.'};$seen[$name.ToLowerInvariant()]=$true
        }
    }finally{$zip.Dispose()}
    Expand-Archive -LiteralPath $Archive -DestinationPath $Directory
}
function Remove-ClientTree([string]$Path) {
    $full=[IO.Path]::GetFullPath($Path).TrimEnd('\')
    $allowed=@($script:ClientRoot,($script:ClientRoot+'.candidate'),($script:ClientRoot+'.previous'),(Join-Path $script:ClientState 'downloads'),(Join-Path $script:ClientState 'repair-source'))
    if($full -notin $allowed){throw "Brisanje nije dozvoljeno izvan instalacionih direktorijuma: $full"}
    Assert-NoReparse $full
    if(Test-Path -LiteralPath $full){foreach($item in Get-ChildItem -LiteralPath $full -Recurse -Force){Assert-NoReparse $item.FullName};Remove-Item -LiteralPath $full -Recurse -Force}
}
function Stop-ClientShell {
    foreach($process in Get-Process -Name 'GManager.Client.Shell' -ErrorAction SilentlyContinue){if($process.Path -eq (Join-Path $script:ClientRoot 'shell\GManager.Client.Shell.exe')){Stop-Process -Id $process.Id -Force -ErrorAction Stop;if(!$process.WaitForExit(10000)){throw 'Shell se nije zaustavio na vreme.'}}}
}
function Set-ClientServiceRecovery {
    Invoke-Native 'sc.exe' @('failure','GManagerClient','reset=','86400','actions=','restart/5000/restart/15000/restart/60000')
    Invoke-Native 'sc.exe' @('failureflag','GManagerClient','1')
}
function Stop-ClientService([switch]$Force) {
    $service=Get-Service GManagerClient -ErrorAction SilentlyContinue
    if(!$service){return}
    if($Force){Set-Service GManagerClient -StartupType Disabled}
    if($service.Status -eq 'Stopped'){return}
    $record=Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"
    & sc.exe stop GManagerClient|Out-Null
    try{$service.WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped,[TimeSpan]::FromSeconds(20))}
    catch{
        if(!$Force){throw 'Servis se nije zaustavio. Koristite administratorski repair -Recovery.'}
        $process=Get-Process -Id $record.ProcessId -ErrorAction SilentlyContinue
        if($process){if($process.Path -ne (Join-Path $script:ClientRoot 'service\GManager.Client.Service.exe')){throw 'Recovery odbija zaustavljanje nepoznatog SYSTEM procesa.'};Stop-Process -Id $process.Id -Force;if(!$process.WaitForExit(10000)){throw 'Client proces ne može biti bezbedno zaustavljen.'}}
        $service.Refresh()
        $service.WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped,[TimeSpan]::FromSeconds(10))
        Write-Operation 'SERVICE_FORCE_STOP' 'LOCAL_RECOVERY'
    }
}
function Start-ClientService {
    Set-Service GManagerClient -StartupType Automatic
    Start-Service GManagerClient
}
function Clear-ProbePolicyWorker([ValidateSet('Apply','Remove')][string]$Action){
    $receipt=Join-Path $script:ClientState ("probe-worker-"+$Action+".json")
    if(!(Test-Path -LiteralPath $receipt)){return}
    $worker=Get-Content -Raw -Encoding UTF8 -LiteralPath $receipt|ConvertFrom-Json
    $probe=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'probe-result.json')|ConvertFrom-Json
    if($worker.runId -ne $probe.runId -or $worker.task -notmatch '^GManagerClientPolicy-[0-9a-f]{32}$'){throw 'Invalid worker ownership receipt.'}
    $task=try{Get-ScheduledTask -TaskPath '\' -TaskName $worker.task -ErrorAction Stop}catch{if($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*'){throw}}
    if($task){
        if(@($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne $script:PowerShell -or $task.Actions[0].Arguments -cne $worker.arguments -or
            $task.Principal.UserId -notin @('SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM')){throw 'SYSTEM worker ownership mismatch.'}
        if($task.State -notin @('Ready','Disabled')){throw "SYSTEM worker still active: $($worker.task)."}
        Unregister-ScheduledTask -InputObject $task -Confirm:$false -ErrorAction Stop
    }
    [IO.File]::Delete($receipt)
}
function Invoke-Policy([string]$Action,[scriptblock]$OnProgress) {
    $scriptPath=Join-Path $script:ClientState 'recovery\apply-policy.ps1'
    if($Action -notin @('Apply','Remove','Suspend','Reconcile','EnableStrict')){throw 'Nepoznata operacija politike.'}
    if($Action -eq 'Reconcile'){
        $scriptPath=Join-Path $script:ClientRoot 'service\apply-policy.ps1'
        $config=Read-ClientConfig
        Assert-Signature $scriptPath $config.Package.SigningSubject $config.Package.SigningThumbprint
    }
    $probeArgs=@()
    if((Split-Path $script:ClientState -Leaf) -eq 'CspProbe' -and $Action -in @('Apply','Remove')){
        $probe=Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'probe-result.json')|ConvertFrom-Json
        $probeArgs=@('-ProbeRunId',([guid]$probe.runId).ToString())
    }
    $task='GManagerClientPolicy-'+[guid]::NewGuid().ToString('N')
    $arguments='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "{0}" -Action {1} -StateDirectory "{2}" -VerifyEnforcement' -f $scriptPath,$Action,$script:ClientState
    if($probeArgs.Count){$arguments+=' '+($probeArgs -join ' ')}
    $deadline=[DateTime]::UtcNow.AddMinutes(12)
    # A resumed rollback can still have the previous signed worker on disk.
    if((Get-Command -Name $scriptPath -CommandType ExternalScript).Parameters.ContainsKey('DeadlineUtcTicks')){
        $arguments+=' -DeadlineUtcTicks '+$deadline.Ticks
    }
    $job=New-ScheduledTaskAction -Execute $script:PowerShell -Argument $arguments
    # Give the worker time to persist a failure and release the policy lock.
    # The scheduler is the final backstop if the coordinator itself disappears.
    $settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $isolated=$probeArgs.Count -and $probe.PSObject.Properties.Name -contains 'collection' -and $probe.collection
    if($isolated){
        Clear-ProbePolicyWorker $Action
        Write-AtomicJson (Join-Path $script:ClientState ("probe-worker-"+$Action+".json")) @{runId=$probe.runId;task=$task;arguments=$arguments}
    }
    $registered=$false
    $info=$null
    $failure=$null
    try{
        Register-ScheduledTask -TaskName $task -Action $job -User SYSTEM -RunLevel Highest -Settings $settings|Out-Null
        $registered=$true
        $previous=Get-ScheduledTaskInfo -TaskName $task
        $nextUpdate=[datetime]::MinValue
        Start-ScheduledTask -TaskName $task
        # The SYSTEM task has a 15-minute hard limit. A probe coordinator observes
        # that terminal state instead of killing the task at the bridge deadline.
        $limit=if($isolated){[DateTime]::UtcNow.AddMinutes(16)}else{$deadline.AddMinutes(1)}
        do{
            Start-Sleep -Milliseconds 300
            $info=Get-ScheduledTaskInfo -TaskName $task
            $state=(Get-ScheduledTask -TaskName $task).State
            if($probeArgs.Count -and [datetime]::UtcNow -ge $nextUpdate){
                Write-Host ("CSP {0} | SYSTEM {1} | {2} | 0x{3:X8}" -f $Action,$task,$state,$info.LastTaskResult)
                if($OnProgress){
                    try{& $OnProgress}catch{Write-Warning "Čitanje ili upis napretka probe nije uspeo. $($_.Exception.Message)"}
                }
                $nextUpdate=[datetime]::UtcNow.AddSeconds(10)
            }
            $finished=$info.LastRunTime -ne $previous.LastRunTime
            $launchFailed=$info.LastTaskResult -ne 0 -and $info.LastTaskResult -ne $previous.LastTaskResult
            if(($finished -or $launchFailed) -and $state -eq 'Ready' -and $info.LastTaskResult -notin @(267009,267011,267045)){
                if($info.LastTaskResult -eq 0){return}
                $proof=Get-Content -Encoding UTF8 -LiteralPath (Join-Path $script:ClientState 'enforcement-verification.json') -Raw -ErrorAction SilentlyContinue|ConvertFrom-Json
                throw "SYSTEM $Action ($task) nije uspeo (0x$('{0:X8}' -f $info.LastTaskResult)). $($proof | Select-Object -ExpandProperty reason -ErrorAction SilentlyContinue)"
            }
        }while([DateTime]::UtcNow -lt $limit)
        $timeout=[TimeoutException]::new("Isteklo je vreme za SYSTEM $Action ($task, $state, rezultat $($info.LastTaskResult)). Završetak CSP operacije nije potvrđen.")
        throw $timeout
    }catch{
        $failure=$_
        $failure.Exception.Data['task']=$task
        if($info){$failure.Exception.Data['taskResult']=$info.LastTaskResult}
        Write-AtomicJson (Join-Path $script:ClientState ("scheduler-"+$Action+".json")) @{
            runId=$(if($probeArgs.Count){$probe.runId}else{$null});action=$Action;task=$task
            workerDeadline=$deadline.ToString('o');observedAt=[datetime]::UtcNow.ToString('o')
            taskResult=$(if($info){$info.LastTaskResult});exception=$failure.Exception.GetType().FullName;reason=$failure.Exception.Message
        }
        throw
    }finally{
        if($isolated){Clear-ProbePolicyWorker $Action}
        elseif($registered){
            try{
                $state=(Get-ScheduledTask -TaskName $task -ErrorAction Stop).State
                if($state -in @('Running','Queued')){
                    Stop-ScheduledTask -TaskName $task -ErrorAction Stop
                    $stopDeadline=[DateTime]::UtcNow.AddSeconds(15)
                    do{
                        Start-Sleep -Milliseconds 300
                        $state=(Get-ScheduledTask -TaskName $task -ErrorAction Stop).State
                    }while($state -in @('Running','Queued') -and [DateTime]::UtcNow -lt $stopDeadline)
                    if($state -notin @('Ready','Disabled')){throw "SYSTEM zadatak $task još nije potvrđeno zaustavljen ($state)."}
                }
                Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction Stop
            }catch{
                if(!$failure){throw}
                $failure.Exception.Data['cleanupError']=$_.Exception.Message
            }
        }
    }
}
function Get-Maintenance {
    $path=Join-Path $script:ClientState 'maintenance.json'
    if(!(Test-Path -LiteralPath $path)){return $false}
    try{return [DateTimeOffset]::Parse((Get-Content -Encoding UTF8 -LiteralPath $path -Raw|ConvertFrom-Json).ExpiresAt) -gt [DateTimeOffset]::UtcNow}
    catch{return $false}
}
function Restore-ClientLockdown([string]$PlayerSid) {
    Stop-PlayerSessions $PlayerSid
    Suspend-LocalSession
    $leasePath=Join-Path $script:ClientState 'maintenance.json'
    Write-AtomicJson $leasePath @{ExpiresAt=[DateTimeOffset]::MinValue.ToString('o')}
    Write-AtomicJson (Join-Path $script:ClientState 'allowed-paths.json') @()
    Invoke-Policy 'Apply'
    # A failed policy application leaves an expired lease and retryable recovery state.
    Remove-Item -LiteralPath $leasePath -Force
}
function Restore-ExpiredClientMaintenance([string]$PlayerSid) {
    if((Test-Path -LiteralPath (Join-Path $script:ClientState 'maintenance.json')) -and !(Get-Maintenance)){
        Restore-ClientLockdown $PlayerSid
        Write-Operation 'MAINTENANCE_EXPIRED' 'LOCKED'
    }
}
function Register-RecoveryTasks {
    $cli=Join-Path $script:ClientState 'recovery\gmanagerctl.ps1'
    $action=New-ScheduledTaskAction -Execute $script:PowerShell -Argument "-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File `"$cli`" watchdog"
    $trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $boot=New-ScheduledTaskTrigger -AtStartup
    $settings=New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 20)
    Register-ScheduledTask -TaskName 'GManagerClientRecovery' -Action $action -Trigger @($trigger,$boot) -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force|Out-Null
}
function Register-MaintenanceExpiry([DateTimeOffset]$Expiry) {
    $action=New-ScheduledTaskAction -Execute $script:PowerShell -Argument "-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File `"$(Join-Path $script:ClientState 'recovery\gmanagerctl.ps1')`" watchdog"
    $trigger=New-ScheduledTaskTrigger -Once -At $Expiry.LocalDateTime
    $settings=New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName 'GManagerClientMaintenanceExpiry' -Action $action -Trigger $trigger -Settings $settings -User SYSTEM -RunLevel Highest -Force|Out-Null
}
function Save-RecoveryTools([string]$PackageDirectory,[string]$Subject,[string]$Thumbprint) {
    $recovery=Join-Path $script:ClientState 'recovery';New-ProtectedDirectory $recovery
    $sources=@('service\windows-enforcement.ps1','service\apply-policy.ps1','client-management.ps1','gmanagerctl.ps1','update-client.ps1','uninstall-service.ps1','support-bundle.ps1')
    foreach($optional in @('pilot-diagnostics.ps1','GManager-Management.ps1','station-shell.ps1')){
        if(Test-Path -LiteralPath (Join-Path $PackageDirectory $optional)){$sources+=$optional}
    }
    foreach($source in $sources){
        $destination=Join-Path $recovery ([IO.Path]::GetFileName($source))
        $pending=$destination+'.pending.ps1'
        Assert-NoReparse $pending;Assert-NoReparse $destination
        try{
            Copy-Item -LiteralPath (Join-Path $PackageDirectory $source) -Destination $pending -Force
            Assert-Signature $pending $Subject $Thumbprint
            if([IO.File]::Exists($destination)){[IO.File]::Replace($pending,$destination,[System.Management.Automation.Language.NullString]::Value)}
            else{[IO.File]::Move($pending,$destination)}
        }finally{if([IO.File]::Exists($pending)){[IO.File]::Delete($pending)}}
    }
}
function Invoke-WithIdlePolicy([scriptblock]$Operation){
    # Deployment already stopped the service. Its last policy worker or WMI
    # bridge can survive it. Hold both locks across the binary/config swap.
    if(Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-inflight.json')){Invoke-Policy 'Reconcile'}
    $policy=[Threading.Mutex]::new($false,'Global\GManager.Client.Policy')
    $bridge=[Threading.Mutex]::new($false,'Global\GManager.Client.CspBridge')
    $held=$false;$bridgeHeld=$false
    try{
        $held=Enter-ClientMutex $policy 180000
        if(!$held){throw 'Prethodni proces politike još radi.'}
        $bridgeHeld=Enter-ClientMutex $bridge 180000
        if(!$bridgeHeld){throw 'Prethodni CSP proces još radi.'}
        if(Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-inflight.json')){throw 'Pre zamene instalacije potreban je završen oporavak CSP poziva.'}
        & $Operation
    }finally{
        if($bridgeHeld){$bridge.ReleaseMutex()};$bridge.Dispose()
        if($held){$policy.ReleaseMutex()};$policy.Dispose()
    }
}
function Resolve-ClientTransaction {
    $path=Join-Path $script:ClientState 'deployment.json'
    if(!(Test-Path -LiteralPath $path)){return}
    $journal=Get-Content -Encoding UTF8 -LiteralPath $path -Raw|ConvertFrom-Json
    if($journal.phase -in @('Complete','RolledBack')){return}
    Write-Operation 'DEPLOYMENT_RECOVERY' $journal.phase
    Stop-ClientShell
    Stop-ClientService -Force
    $previous=$script:ClientRoot+'.previous';$candidate=$script:ClientRoot+'.candidate'
    Assert-NoReparse $previous;Assert-NoReparse $candidate;Assert-NoReparse $script:ClientRoot
    if(Test-Path -LiteralPath $previous){
        Invoke-WithIdlePolicy {Remove-ClientTree $script:ClientRoot;Move-Item -LiteralPath $previous -Destination $script:ClientRoot}
    }
    elseif(!$journal.hadInstallation){
        # Restore owned policies before removing the recovery tasks. A failed policy restore must remain retryable.
        if((Test-Path -LiteralPath (Join-Path $script:ClientState 'policy-journal.json')) -or (Test-Path -LiteralPath (Join-Path $script:ClientState 'csp-ownership.json'))){Invoke-Policy 'Remove'}
        Invoke-WithIdlePolicy {Remove-ClientTree $script:ClientRoot}
        foreach($name in @('GManagerClientShell','GManagerClientUpdate','GManagerClientRecovery','GManagerClientMaintenanceExpiry')){Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue}
        if(Get-Service GManagerClient -ErrorAction SilentlyContinue){Invoke-Native 'sc.exe' @('delete','GManagerClient')}
    }
    Remove-ClientTree $candidate
    if($journal.previousConfig){Write-AtomicJson (Join-Path $script:ClientState 'client.json') $journal.previousConfig}
    elseif(!$journal.hadInstallation -and !(Test-Path -LiteralPath (Join-Path $script:ClientState 'identity.dpapi'))){
        $configPath=Join-Path $script:ClientState 'client.json'
        Assert-NoReparse $configPath
        [IO.File]::Delete($configPath)
    }
    if($journal.hadInstallation -and $journal.previousConfig -and (Test-Path -LiteralPath (Join-Path $script:ClientState 'recovery\gmanagerctl.ps1'))){
        Save-RecoveryTools $script:ClientRoot $journal.previousConfig.Package.SigningSubject $journal.previousConfig.Package.SigningThumbprint
    }
    foreach($entry in $journal.tasks.PSObject.Properties){Register-ScheduledTask -TaskName $entry.Name -Xml $entry.Value -Force|Out-Null}
    if($journal.hadInstallation){Start-ClientService}
    Write-AtomicJson (Join-Path $script:ClientState 'update-status.json') @{status='ROLLED_BACK';timestamp=[DateTimeOffset]::UtcNow.ToString('o')}
    # Commit last so an interrupted or failed service start remains retryable by the watchdog.
    $journal.phase='RolledBack';Write-AtomicJson $path $journal
}
function Assert-Healthy([int]$TimeoutSeconds=840,[switch]$RequireConnected,[switch]$RequireInstallationHeartbeat,[guid]$ExpectedStationId) {
    $until=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $expectedVersion=(Read-ClientConfig).Client.Version
    do{
        $healthPath=Join-Path $script:ClientState 'health.json'
        $service=Get-Service GManagerClient -ErrorAction SilentlyContinue
        if($service -and $service.Status -eq 'Running' -and (Test-Path -LiteralPath $healthPath)){
            $health=Get-Content -Encoding UTF8 -LiteralPath $healthPath -Raw|ConvertFrom-Json
            $verified=$health.PSObject.Properties.Name -contains 'enforcementVerified' -and $health.enforcementVerified
            $sameProcess=$true
            if($health.PSObject.Properties.Name -contains 'servicePid'){
                $running=Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"
                $sameProcess=$running -and $running.State -eq 'Running' -and $health.servicePid -eq $running.ProcessId
            }
            if($sameProcess -and [DateTimeOffset]::Parse($health.timestamp) -gt [DateTimeOffset]::UtcNow.AddSeconds(-5) -and $health.initialized -and $health.version -eq $expectedVersion -and !$health.development -and $verified -and (!$RequireConnected -or ($health.PSObject.Properties.Name -contains 'serverConnected' -and $health.serverConnected -eq $true)) -and $health.errorCode -in @($null,'BACKEND_UNAVAILABLE','BACKEND_TIMEOUT','SESSION_RECONCILIATION_REQUIRED')){
                if(!$RequireInstallationHeartbeat){return}
                if($health.PSObject.Properties['servicePid'] -and $health.PSObject.Properties['installationHeartbeat'] -and $health.installationHeartbeat -and
                    !$health.errorCode -and (Test-Path -LiteralPath (Join-Path $script:ClientState 'identity.dpapi'))){
                    $heartbeat=$health.installationHeartbeat
                    if([guid]$heartbeat.identityId -ne [guid]::Empty -and [guid]$heartbeat.stationId -ne [guid]::Empty -and
                        [DateTimeOffset]::Parse($heartbeat.acknowledgedAt) -ge [DateTimeOffset]::Parse($health.startedAt)){
                        if($ExpectedStationId -ne [guid]::Empty -and [guid]$heartbeat.stationId -ne $ExpectedStationId){throw 'Backend heartbeat potvrđuje drugu stanicu. Instalacija je prekinuta.'}
                        return $heartbeat
                    }
                }
            }
        }
        Start-Sleep -Seconds 1
    }while([DateTime]::UtcNow -lt $until)
    throw 'Servis nema svež, ispravan health signal. Pokrenut je rollback.'
}
function Install-ClientFiles([string]$PackageDirectory,$Config,[switch]$Recovery,[switch]$Setup) {
    Resolve-ClientTransaction
    $candidate=$script:ClientRoot+'.candidate';$previous=$script:ClientRoot+'.previous'
    Remove-ClientTree $candidate;Remove-ClientTree $previous
    New-ProtectedDirectory $candidate -Readable
    Copy-Item -Path (Join-Path $PackageDirectory '*') -Destination $candidate -Recurse -Force
    $packageManifest=Assert-Package $candidate $Config.Package.SigningSubject $Config.Package.SigningThumbprint
    $ownershipPath=Join-Path $script:ClientState 'policy-journal.json'
    if(Test-Path -LiteralPath $ownershipPath){
        $ownership=Get-Content -Encoding UTF8 -LiteralPath $ownershipPath -Raw|ConvertFrom-Json
        if($ownership.PSObject.Properties.Name -contains 'provider' -and $ownership.provider -eq 'CSP' -and
            ($packageManifest.PSObject.Properties.Name -notcontains 'policyProviders' -or 'CSP' -notin $packageManifest.policyProviders)){throw 'Izabrani paket ne može da oporavi instaliranu CSP politiku.'}
    }
    $tasks=@{}
    foreach($name in @('GManagerClientShell','GManagerClientUpdate','GManagerClientRecovery')){if(Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue){$tasks[$name]=Export-ScheduledTask -TaskName $name}}
    $journal=@{phase='Prepared';hadInstallation=(Test-Path -LiteralPath $script:ClientRoot);previousConfig=$null;tasks=$tasks}
    $configPath=Join-Path $script:ClientState 'client.json'
    if(Test-Path -LiteralPath $configPath){$journal.previousConfig=Read-ClientConfig}
    Write-AtomicJson (Join-Path $script:ClientState 'deployment.json') $journal
    try{
        if($Setup){Register-RecoveryTasks}
        if($Recovery){Stop-ClientService -Force;Stop-PlayerSessions $Config.Client.PlayerSid}
        elseif(Get-Service GManagerClient -ErrorAction SilentlyContinue){[void](Invoke-ClientPipe 'prepare-update' -Admin);Stop-ClientService}
        else{Stop-PlayerSessions $Config.Client.PlayerSid}
        Stop-ClientShell
        $journal.phase='Replacing';Write-AtomicJson (Join-Path $script:ClientState 'deployment.json') $journal
        Assert-NoReparse $script:ClientRoot;Assert-NoReparse $previous;Assert-NoReparse $candidate
        Invoke-WithIdlePolicy {
            if(Test-Path -LiteralPath $script:ClientRoot){Move-Item -LiteralPath $script:ClientRoot -Destination $previous}
            Move-Item -LiteralPath $candidate -Destination $script:ClientRoot
            Write-AtomicJson $configPath $Config
        }
        $journal.phase='Installed';Write-AtomicJson (Join-Path $script:ClientState 'deployment.json') $journal
    }catch{Resolve-ClientTransaction;throw}
}
function Assert-InstalledClientTasks([string]$PlayerSid) {
    $service=Get-CimInstance Win32_Service -Filter "Name='GManagerClient'"
    if(!$service -or $service.State -ne 'Running' -or $service.StartName -notin @('LocalSystem','NT AUTHORITY\SYSTEM')){
        throw 'G-Manager servis nije pokrenut pod LocalSystem nalogom.'
    }
    $shell=Get-ScheduledTask -TaskName 'GManagerClientShell'
    $shellAccount=$shell.Principal.UserId
    if($shellAccount -notmatch '^S-1-'){
        $shellAccount=[Security.Principal.NTAccount]::new($shellAccount).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    if($shell.State -eq 'Disabled' -or !$shell.Settings.Enabled -or $shellAccount -ne $PlayerSid -or $shell.Principal.RunLevel -ne 'Limited' -or
        $shell.Principal.LogonType -ne 'Interactive' -or
        (@($shell.Actions).Count -ne 1) -or $shell.Actions[0].Execute -ine (Join-Path $script:ClientRoot 'shell\GManager.Client.Shell.exe') -or
        !@($shell.Triggers | Where-Object {$_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger'}).Count){
        throw 'Shell zadatak nije potvrđen za izabrani standardni nalog.'
    }
    Assert-GManagerRecoveryTask $script:ClientState
}

function Stop-PlayerSessions([string]$PlayerSid) {
    if(!$PlayerSid){throw 'SID naloga igrača nije konfigurisan.'}
    if(-not ('GManager.NativeSessions' -as [type])){
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace GManager {
 public static class NativeSessions {
  [DllImport("wtsapi32.dll",SetLastError=true)] public static extern bool WTSLogoffSession(IntPtr server,int session,bool wait);
 }
}
"@
    }
    $sessionIds=@()
    foreach($process in Get-CimInstance Win32_Process){
        if($process.SessionId -le 0){continue}
        $owner=Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
        if($owner -and $owner.Sid -eq $PlayerSid){$sessionIds+=[int]$process.SessionId}
    }
    foreach($id in @($sessionIds|Select-Object -Unique)){
        if(![GManager.NativeSessions]::WTSLogoffSession([IntPtr]::Zero,$id,$true)){throw "Odjava Windows sesije igrača nije uspela (Win32 $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))."}
    }
}

function Suspend-LocalSession {
    # Only the rollback release consumes the legacy journal. The current service always
    # blocks interrupted sessions at startup and owns writes to its DPAPI snapshot.
    $path=Join-Path $script:ClientState 'snapshot.json'
    if(Test-Path -LiteralPath $path){
        try{
            $snapshot=Get-Content -Encoding UTF8 -LiteralPath $path -Raw|ConvertFrom-Json
            $sessionId=$snapshot.Lease.SessionId
        }catch{
            Write-Operation 'LEGACY_RECOVERY_REJECTED' 'LOCKED'
            return
        }
        if($sessionId){
            $snapshot|Add-Member -MemberType NoteProperty -Name BlockedSessionId -Value $sessionId -Force
            $snapshot|Add-Member -MemberType NoteProperty -Name LocallyLocked -Value $true -Force
            Write-AtomicJson $path $snapshot
            Write-Operation 'SESSION_RECONCILIATION_REQUIRED' 'LOCAL_ADMIN'
        }
    }
}
function Remove-OwnedCa {
    $recordPath=Join-Path $script:ClientState 'installed-ca.json'
    if(!(Test-Path -LiteralPath $recordPath)){return}
    $record=Get-Content -Encoding UTF8 -LiteralPath $recordPath -Raw|ConvertFrom-Json
    if($record.phase -eq 'Removed'){return}
    if($record.thumbprint -notmatch '^[A-Fa-f0-9]{40}$'){throw 'Neispravna evidencija CA sertifikata.'}
    $path="Cert:\LocalMachine\Root\$($record.thumbprint)"
    if(Test-Path -LiteralPath $path){
        $cert=Get-Item -LiteralPath $path;$sha=[Security.Cryptography.SHA256]::Create()
        try{$hash=([BitConverter]::ToString($sha.ComputeHash($cert.RawData))).Replace('-','')}finally{$sha.Dispose()}
        if($hash -ine $record.sha256.Replace(':','')){throw 'CA sertifikat je promenjen nakon instalacije; zahteva administratorsko razrešenje.'}
        Remove-Item -LiteralPath $path -Force
    }
    $record.phase='Removed';Write-AtomicJson $recordPath $record
    Write-Operation 'LOCAL_CA_REMOVED' 'OWNED_CERTIFICATE_ONLY'
}
function Trust-PackagePublisher([string]$PackageDirectory,[string]$Subject,[string]$Thumbprint) {
    $file=Join-Path $PackageDirectory 'gmanagerctl.ps1';Assert-Signature $file $Subject $Thumbprint
    $certificate=(Get-AuthenticodeSignature -LiteralPath $file).SignerCertificate
    $store=[Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher','LocalMachine')
    $store.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try{
        if($store.Certificates.Find([Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint,$Thumbprint,$false).Count -eq 0){
            Write-AtomicJson (Join-Path $script:ClientState 'publisher.json') @{thumbprint=$Thumbprint;phase='Pending'}
            $store.Add($certificate)
            Write-Operation 'PUBLISHER_TRUSTED' $Thumbprint
        }
    }finally{$store.Close()}
}
function Remove-OwnedPublisher {
    $path=Join-Path $script:ClientState 'publisher.json'
    if(!(Test-Path -LiteralPath $path)){return}
    $record=Get-Content -Encoding UTF8 -LiteralPath $path -Raw|ConvertFrom-Json
    if($record.phase -eq 'Removed'){return}
    if($record.thumbprint -notmatch '^[a-fA-F0-9]{40}$'){throw 'Neispravna evidencija izdavača.'}
    $cert="Cert:\LocalMachine\TrustedPublisher\$($record.thumbprint)"
    if(Test-Path -LiteralPath $cert){Remove-Item -LiteralPath $cert -Force}
    if(Test-Path -LiteralPath $cert){throw 'Uklanjanje privremenog poverenja izdavaču nije potvrđeno.'}
    $record.phase='Removed';Write-AtomicJson $path $record
    Write-Operation 'PUBLISHER_REMOVED' 'OWNED_CERTIFICATE_ONLY'
}
function Remove-PendingSetupTrust {
    foreach($entry in @(
        @{File='installed-ca.json';Remove={Remove-OwnedCa}}
        @{File='installed-hosts.json';Remove={Remove-OwnedSetupHosts}}
        @{File='publisher.json';Remove={Remove-OwnedPublisher}}
    )){
        $path=Join-Path $script:ClientState $entry.File
        if((Test-Path -LiteralPath $path) -and (Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json).phase -eq 'Pending'){
            & $entry.Remove
        }
    }
}
function Complete-SetupTrust {
    $journalPath=Join-Path $script:ClientState 'deployment.json'
    if(!(Test-Path -LiteralPath $journalPath)){return}
    $journal=Get-Content -Encoding UTF8 -LiteralPath $journalPath -Raw | ConvertFrom-Json
    if($journal.phase -ne 'Complete' -or !$journal.PSObject.Properties['setupTrustPending'] -or !$journal.setupTrustPending){return}
    foreach($name in @('installed-ca.json','installed-hosts.json','publisher.json')){
        $path=Join-Path $script:ClientState $name
        if(Test-Path -LiteralPath $path){
            $record=Get-Content -Encoding UTF8 -LiteralPath $path -Raw | ConvertFrom-Json
            if($record.phase -eq 'Pending'){$record.phase='Added';Write-AtomicJson $path $record}
        }
    }
    $journal.setupTrustPending=$false
    Write-AtomicJson $journalPath $journal
}
function Repair-ClientFiles($Config) {
    try{[void](Assert-Package $script:ClientRoot $Config.Package.SigningSubject $Config.Package.SigningThumbprint);return}
    catch{Write-Operation 'REPAIR_FILES_REQUIRED' 'INTEGRITY_FAILED'}
    foreach($source in @(($script:ClientRoot+'.previous'),(Join-Path $script:ClientState 'downloads\package'))){
        if(!(Test-Path -LiteralPath $source)){continue}
        try{$manifest=Assert-Package $source $Config.Package.SigningSubject $Config.Package.SigningThumbprint}catch{continue}
        $repair=Join-Path $script:ClientState 'repair-source';Remove-ClientTree $repair;New-ProtectedDirectory $repair
        Copy-Item -Path (Join-Path $source '*') -Destination $repair -Recurse -Force
        [void](Assert-Package $repair $Config.Package.SigningSubject $Config.Package.SigningThumbprint)
        $Config.Client.Version=$manifest.version
        Install-ClientFiles $repair $Config -Recovery
        Write-Operation 'REPAIR_FILES_RESTORED' $manifest.version
        return
    }
    throw 'Nema potpune lokalne kopije sa pouzdanim potpisom. Pokrenite novi potpisani GManager-Setup paket; sačuvani identitet i administratorski recovery ostaju dostupni.'
}
