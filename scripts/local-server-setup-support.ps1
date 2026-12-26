function Invoke-LocalDocker {
    & docker.exe @args | Out-Host
    if($LASTEXITCODE -ne 0){throw 'Docker Compose operation failed. Inspect the local Compose service status.'}
}
function Find-LocalOpenSsl([string]$Path) {
    $command=Get-Command $Path -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if($command){return $command.Source}
    if($Path -eq 'openssl.exe'){
        $gitOpenSsl=Join-Path $env:ProgramFiles 'Git\usr\bin\openssl.exe'
        if(Test-Path -LiteralPath $gitOpenSsl -PathType Leaf){return $gitOpenSsl}
    }
    throw 'OpenSSL with Ed25519 support is required. Specify -OpenSslPath if it is outside PATH.'
}

function Get-LocalSetupLan([string]$Address) {
    $adapterIndices=@(Get-NetAdapter -Physical | Where-Object Status -eq Up | Select-Object -ExpandProperty ifIndex)
    $addresses=@(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.InterfaceIndex -in $adapterIndices -and $_.AddressState -eq 'Preferred' -and !$_.SkipAsSource -and
        $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.PrefixLength -in (1..30)
    })
    if($Address){
        $selected=@($addresses | Where-Object IPAddress -eq $Address)
        if($selected.Count -ne 1){throw '-LanIPv4 must identify one active physical LAN interface.'}
        return $selected[0]
    }
    $indices=@($addresses | Select-Object -ExpandProperty InterfaceIndex)
    $candidates=@(Get-NetIPConfiguration | Where-Object {
        $_.IPv4DefaultGateway -and $_.InterfaceIndex -in $indices
    } | Sort-Object { $_.NetIPv4Interface.InterfaceMetric })
    if($candidates.Count){
        $selected=@($addresses | Where-Object InterfaceIndex -eq $candidates[0].InterfaceIndex)
        if($selected.Count -eq 1){return $selected[0]}
    }
    if($addresses.Count -eq 1){return $addresses[0]}
    throw 'Could not select one active IPv4 address. Specify -LanIPv4.'
}
function Test-LocalLanDns([string]$Name,[string]$Address) {
    try{$records=@(Resolve-DnsName -Name $Name -Type A_AAAA -DnsOnly -NoHostsFile -ErrorAction Stop)}
    catch{return $false}
    $a=@($records | Where-Object Type -eq A | Select-Object -ExpandProperty IPAddress -Unique)
    return $a.Count -eq 1 -and $a[0] -eq $Address -and !($records | Where-Object Type -eq AAAA)
}

function Get-LocalCodeSigningCertificate([string]$Thumbprint) {
    $cert=Get-Item -LiteralPath "Cert:\CurrentUser\My\$Thumbprint" -ErrorAction SilentlyContinue
    $now=Get-Date
    if(!$cert -or !$cert.HasPrivateKey -or $cert.NotBefore -gt $now -or $cert.NotAfter -le $now -or
        '1.3.6.1.5.5.7.3.3' -notin @($cert.EnhancedKeyUsageList | ForEach-Object {$_.ObjectId})){
        throw 'Install a currently valid code-signing certificate with its private key in CurrentUser\My.'
    }
    return $cert
}
function Get-LocalReleaseFingerprint([string]$ClientDirectory,[string[]]$BuildSettings) {
    $sourcePaths=@('src','packaging','Directory.Build.props','global.json') | ForEach-Object {Join-Path $ClientDirectory $_}
    $files=Get-ChildItem -LiteralPath $sourcePaths -Recurse -File | Where-Object {
        $_.FullName.Substring($ClientDirectory.Length+1) -notmatch '(?:^|\\)(?:bin|obj)(?:\\|$)'
    } | Sort-Object FullName
    $entries=@($BuildSettings)
    $entries+=@($files | ForEach-Object {
        Assert-NoReparse $_.FullName
        $_.FullName.Substring($ClientDirectory.Length+1)+' '+(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    })
    $sha=[Security.Cryptography.SHA256]::Create()
    try{return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($entries -join "`n"))).Replace('-','')}
    finally{$sha.Dispose()}
}

function ConvertFrom-LocalKeyPem($Lines,[string]$Label) {
    $pattern='\A-----BEGIN '+$Label+'-----\r?\n([a-zA-Z0-9+/=\r\n]+)-----END '+$Label+'-----\s*\z'
    if(($Lines -join "`n") -notmatch $pattern){throw 'OpenSSL did not return the expected Ed25519 key format.'}
    try{return ,([Convert]::FromBase64String($Matches[1]))}
    catch{throw 'OpenSSL returned invalid key encoding.'}
}

function Get-LocalPolicyPublicKey([string]$Path,[string]$OpenSsl,[switch]$Initialize) {
    Assert-NoReparse $Path
    $exists=Test-Path -LiteralPath $Path
    if(!$exists -and !$Initialize){
        throw 'The local policy key is missing. Restore the existing key, or use -InitializeLocalSigningKey with a fresh local Compose project.'
    }
    if($exists){
        try{$encoded=[Convert]::FromBase64String([IO.File]::ReadAllText($Path).Trim())}
        catch{throw 'The existing local policy private key is unreadable or has invalid Base64. Restore it from backup.'}
    }else{
        $pem=& $OpenSsl genpkey -algorithm ED25519 2>$null
        if($LASTEXITCODE -ne 0){throw 'OpenSSL could not generate an Ed25519 key.'}
        $encoded=ConvertFrom-LocalKeyPem $pem 'PRIVATE KEY'
    }
    try{
        $prefix='302E020100300506032B657004220420'
        if($encoded.Length -ne 48 -or [BitConverter]::ToString($encoded,0,16).Replace('-','') -ne $prefix){
            throw 'Local policy key must be PKCS#8 DER Ed25519 with a 32-byte seed.'
        }
        $base64=[Convert]::ToBase64String($encoded)
        $pub=@('-----BEGIN PRIVATE KEY-----',$base64,'-----END PRIVATE KEY-----') | & $OpenSsl pkey -pubout 2>$null
        if($LASTEXITCODE -ne 0){throw 'OpenSSL could not derive the Ed25519 public key.'}
        $publicDer=ConvertFrom-LocalKeyPem $pub 'PUBLIC KEY'
        if($publicDer.Length -ne 44 -or [BitConverter]::ToString($publicDer,0,12).Replace('-','') -ne '302A300506032B6570032100'){
            throw 'Invalid Ed25519 SPKI public key.'
        }
        if(!$exists){
            [void][IO.Directory]::CreateDirectory((Split-Path $Path -Parent))
            $pending=$Path+'.'+[guid]::NewGuid().ToString('N')+'.key'
            try{
                [IO.File]::WriteAllText($pending,'')
                $acl=[Security.AccessControl.FileSecurity]::new()
                $acl.SetAccessRuleProtection($true,$false)
                foreach($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value,'S-1-5-18','S-1-5-32-544') | Select-Object -Unique){
                    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),'FullControl','Allow'))
                }
                Set-Acl -LiteralPath $pending -AclObject $acl
                [IO.File]::WriteAllText($pending,$base64,[Text.Encoding]::ASCII)
                [IO.File]::Move($pending,$Path)
            }finally{if([IO.File]::Exists($pending)){[IO.File]::Delete($pending)}}
        }
        return [Convert]::ToBase64String($publicDer)
    }finally{[Array]::Clear($encoded,0,$encoded.Length)}
}

function Invoke-LocalHttpsProbe([string]$ServerName,[string]$Address,[string]$CaPath,[string]$Path,[string]$Output) {
    $options=@('--disable','--fail','--silent','--show-error','--noproxy','*','--proto','=https','--connect-timeout','5',
        '--cacert',$CaPath,'--resolve',"${ServerName}:8443:$Address")
    if($Output){$options+=@('--max-time','120','--output',$Output)}else{$options+=@('--max-time','10')}
    $response=& curl.exe @options "https://${ServerName}:8443/$Path"
    if($LASTEXITCODE -ne 0){throw 'HTTPS probe failed on the selected LAN address.'}
    $response
}

function Get-LocalLanSubnet($Lan,[switch]$DottedMask) {
    [byte[]]$network=[ipaddress]::Parse($Lan.IPAddress).GetAddressBytes()
    $mask=@(0,0,0,0)
    $remaining=[int]$Lan.PrefixLength
    for($i=0;$i -lt $network.Length;$i++){
        $bits=[Math]::Min(8,[Math]::Max(0,$remaining))
        $mask[$i]=256-[int][Math]::Pow(2,8-$bits)
        $network[$i]=$network[$i] -band $mask[$i]
        $remaining-=8
    }
    $suffix=if($DottedMask){$mask -join '.'}else{$Lan.PrefixLength}
    return (($network -join '.')+'/'+$suffix)
}

function Set-LocalHttpsFirewall($Lan,[switch]$Remove) {
    if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
        throw 'Changing the G-Manager LAN firewall rule requires an elevated PowerShell.'
    }
    $name='GManager.LocalServer.Https.657c2c20-5593-491f-a324-1c2474626349'
    $group='G-Manager Local HTTPS Setup'
    $rule=Get-NetFirewallRule -Name $name -PolicyStore PersistentStore -ErrorAction SilentlyContinue
    if($rule -and ($rule.Group -ne $group -or $rule.Description -ne 'Owned by G-Manager setup-local-server.ps1')){
        throw 'Firewall rule name is already in use. Existing rule was preserved.'
    }
    if($Remove){
        if($rule){$rule | Remove-NetFirewallRule}
        return
    }
    if((Get-NetConnectionProfile -InterfaceIndex $Lan.InterfaceIndex).NetworkCategory -ne 'Private'){
        throw 'The scoped firewall rule requires a Private Windows network profile.'
    }
    $subnet=Get-LocalLanSubnet $Lan
    if($rule){
        $ports=$rule | Get-NetFirewallPortFilter
        $addresses=$rule | Get-NetFirewallAddressFilter
        $interface=$rule | Get-NetFirewallInterfaceFilter
        if($rule.Direction -ne 'Inbound' -or $rule.Action -ne 'Allow' -or $rule.Enabled -ne 'True' -or
            $rule.Profile -ne 'Private' -or $ports.Protocol -ne 'TCP' -or ($ports.LocalPort -join ',') -ne '8443' -or
            ($addresses.LocalAddress -join ',') -notin @($Lan.IPAddress,($Lan.IPAddress+'/32')) -or
            ($addresses.RemoteAddress -join ',') -notin @($subnet,(Get-LocalLanSubnet $Lan -DottedMask)) -or
            ($interface.InterfaceAlias -join ',') -ne $Lan.InterfaceAlias){
            throw 'The saved firewall rule differs from this LAN setup. Use -RemoveLanFirewallRule before reconfiguring it.'
        }
        return
    }
    New-NetFirewallRule -Name $name -DisplayName 'G-Manager local HTTPS (TCP 8443)' -Group $group `
        -Description 'Owned by G-Manager setup-local-server.ps1' -Direction Inbound -Action Allow -Profile Private `
        -Protocol TCP -LocalPort 8443 -LocalAddress $Lan.IPAddress -RemoteAddress $subnet `
        -InterfaceAlias $Lan.InterfaceAlias -EdgeTraversalPolicy Block | Out-Null
}

function Show-LocalFirewallStatus($Lan){
    try{
        $profile=(Get-NetConnectionProfile -InterfaceIndex $Lan.InterfaceIndex).NetworkCategory
        $name=if($profile -eq 'DomainAuthenticated'){'Domain'}else{[string]$profile}
        $settings=Get-NetFirewallProfile -Name $name -PolicyStore ActiveStore
        $ports=@(Get-NetFirewallPortFilter -PolicyStore ActiveStore | Where-Object {
            $_.Protocol -eq 'TCP' -and '8443' -in $_.LocalPort
        } | Get-NetFirewallRule | Where-Object {$_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound'})
        Write-Host "Windows Firewall: $profile, enabled=$($settings.Enabled), default inbound=$($settings.DefaultInboundAction), explicit inbound TCP 8443 rules=$($ports.Count)."
    }catch{Write-Warning 'Windows Firewall status could not be read. Confirm TCP 8443 from the station.'}
}
