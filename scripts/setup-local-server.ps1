[CmdletBinding()]
param(
    [ValidatePattern('^[A-Fa-f0-9]{40}$')][string]$CertificateThumbprint,
    [ValidatePattern('^\d+\.\d+\.\d+(\.\d+)?$')][string]$Version,
    [ValidateSet('win-x64','win-arm64','win-x86')][string]$Runtime='win-x64',
    [ValidatePattern('^(?=.{1,253}$)(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z][a-zA-Z0-9-]{0,62}$')][string]$LanDnsName,
    [string]$LanIPv4,
    [string]$OpenSslPath='openssl.exe',
    [switch]$InitializeLocalSigningKey,
    [switch]$AllowLocalDatabaseMigrations,
    [switch]$SeedDevelopmentData,
    [switch]$AllowLanFirewallRule,
    [switch]$RemoveLanFirewallRule
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'local-server-setup-support.ps1')

if($RemoveLanFirewallRule){
    Set-LocalHttpsFirewall -Remove
    return
}
if(!$Version -or !$CertificateThumbprint -or !$AllowLocalDatabaseMigrations){
    throw 'Specify -Version, -CertificateThumbprint and -AllowLocalDatabaseMigrations to start the local stack and allow Flyway migrations.'
}
$root=Split-Path $PSScriptRoot -Parent
$client=Join-Path $root 'client'
. (Join-Path $client 'packaging\client-management.ps1')
$mutex=[Threading.Mutex]::new($false,'Local\GManager.LocalServer.Setup')
if(!(Enter-ClientMutex $mutex)){$mutex.Dispose();throw 'Local server setup is already running.'}
$stage=$null
$savedEnvironment=@{}
Push-Location $root
try{
    foreach($tool in @('docker.exe','dotnet.exe','curl.exe')){[void](Get-Command $tool -CommandType Application)}
    $openssl=Find-LocalOpenSsl $OpenSslPath
    if($env:DOCKER_HOST -or $env:DOCKER_CONTEXT){throw 'Clear DOCKER_HOST and DOCKER_CONTEXT and select the local Windows Docker context.'}
    $endpoint=(& docker.exe context inspect --format '{{.Endpoints.docker.Host}}' | Out-String).Trim()
    if($LASTEXITCODE -ne 0 -or $endpoint -notmatch '^npipe:/{4}\.\/pipe\/docker'){throw 'A local Windows Docker engine is required.'}
    if((& docker.exe info --format '{{.OSType}}') -ne 'linux' -or $LASTEXITCODE -ne 0){throw 'Start Docker Desktop in Linux containers mode.'}
    $composeHelp=& docker.exe compose up --help
    if($LASTEXITCODE -ne 0 -or !($composeHelp -match '--wait-timeout')){throw 'Docker Compose v2 with --wait-timeout is required.'}
    Push-Location $client
    try{
        $sdk=& dotnet.exe --version
        if($LASTEXITCODE -ne 0 -or $sdk -notmatch '^10\.'){throw 'The client requires the .NET 10 SDK selected by client/global.json.'}
    }finally{Pop-Location}

    $envPath=Join-Path $root '.env'
    if(!(Test-Path -LiteralPath $envPath -PathType Leaf)){throw '.env is missing. Required values: DB_PASSWORD, JWT_SECRET.'}
    foreach($name in @('DB_PASSWORD','JWT_SECRET')){
        if(Test-Path "Env:$name"){throw "Clear the process variable $name so Compose reads it from .env."}
    }
    $compose=@('compose','--project-directory',$root,'--env-file',$envPath,'-f','docker-compose.yml','-f','compose.client-https.yml')
    $envValues=@{}
    $lines="services:`n  check:`n    image: scratch" | & docker.exe compose --project-directory $root --env-file $envPath -f - config --environment 2>$null
    if($LASTEXITCODE -ne 0){throw 'Compose could not read .env. Check required values DB_PASSWORD and JWT_SECRET and verify the dotenv syntax.'}
    foreach($line in $lines){if($line -match '^(DB_PASSWORD|JWT_SECRET|INITIAL_OWNER_EMAIL|INITIAL_OWNER_PASSWORD)=(.*)$'){$envValues[$Matches[1]]=$Matches[2]}}
    $missing=@('DB_PASSWORD','JWT_SECRET' | Where-Object {[string]::IsNullOrWhiteSpace($envValues[$_])})
    if($missing.Count){throw ('Missing .env values: '+($missing -join ', '))}
    if([Text.Encoding]::UTF8.GetByteCount($envValues['JWT_SECRET']) -lt 32){throw 'JWT_SECRET must contain at least 32 UTF-8 bytes.'}
    if(([bool]$envValues['INITIAL_OWNER_EMAIL']) -ne ([bool]$envValues['INITIAL_OWNER_PASSWORD']) -or
        ($envValues['INITIAL_OWNER_PASSWORD'] -and $envValues['INITIAL_OWNER_PASSWORD'].Length -lt 8)){
        throw 'Set INITIAL_OWNER_EMAIL and INITIAL_OWNER_PASSWORD together. The password requires at least eight characters.'
    }
    $hasBootstrapOwner=[bool]$envValues['INITIAL_OWNER_EMAIL']
    $envValues.Clear()
    $lines=$null

    $lan=Get-LocalSetupLan $LanIPv4
    $serverName='gmanager.test'
    if($LanDnsName){
        if(!(Test-LocalLanDns $LanDnsName $lan.IPAddress)){
            throw 'The supplied DNS name must resolve exclusively to the selected LAN IPv4 address.'
        }
        $serverName=$LanDnsName.ToLowerInvariant()
    }else{
        $suffix=(Get-DnsClient -InterfaceIndex $lan.InterfaceIndex).ConnectionSpecificSuffix
        if($suffix -match '^(?:[a-zA-Z0-9-]+\.)+[a-zA-Z][a-zA-Z0-9-]*$'){
            $fqdn=($env:COMPUTERNAME+'.'+$suffix).ToLowerInvariant()
            if(Test-LocalLanDns $fqdn $lan.IPAddress){$serverName=$fqdn}
        }
    }
    $origin="https://${serverName}:8443/"
    $certificate=Get-LocalCodeSigningCertificate $CertificateThumbprint
    $model=(& docker.exe @compose config --format json 2>$null | Out-String)
    if($LASTEXITCODE -ne 0){throw 'Could not resolve the local Compose project.'}
    $model=$model | ConvertFrom-Json
    $volumes=@(& docker.exe volume ls --format '{{.Name}}')
    if($LASTEXITCODE -ne 0){throw 'Could not check existing Docker volumes.'}
    if($model.volumes.gmanager_mysql.name -notin $volumes -and !$hasBootstrapOwner){
        throw 'A fresh local MySQL volume requires INITIAL_OWNER_EMAIL and INITIAL_OWNER_PASSWORD in .env to enable enrollment administration.'
    }
    $artifacts=Join-Path $client 'artifacts'
    $stage=Join-Path $artifacts ('local-'+[guid]::NewGuid().ToString('N')+'.staging')
    $transfer=Join-Path $stage 'Transfer'
    $package=Join-Path $transfer 'GManager'
    $public=Join-Path $transfer 'GManager.Local'
    [void](New-Item -ItemType Directory -Path $public -Force)
    $signProbe=Join-Path $stage 'signing-probe.ps1'
    Set-Content -LiteralPath $signProbe -Value '# G-Manager signing preflight' -Encoding UTF8
    if((Set-AuthenticodeSignature -LiteralPath $signProbe -Certificate $certificate -HashAlgorithm SHA256).Status -ne 'Valid'){
        throw 'Authenticode signing preflight failed. Check private key access and the Windows publisher chain.'
    }

    $keyPath=Join-Path $root 'gm\config\local\station-policy-signing-private-key.base64'
    $fresh=$false
    if(!(Test-Path -LiteralPath $keyPath) -and $InitializeLocalSigningKey){
        $containers=& docker.exe @compose ps --all --quiet
        if($LASTEXITCODE -ne 0){throw 'Could not check existing Compose containers.'}
        $otherGManagerVolumes=& docker.exe volume ls --filter 'label=com.docker.compose.volume=gmanager_mysql' --format '{{.Name}}'
        if($LASTEXITCODE -ne 0){throw 'Could not check existing Docker volumes.'}
        $fresh=!$containers -and !$otherGManagerVolumes -and !($model.volumes.PSObject.Properties.Value.name | Where-Object {$_ -in $volumes})
    }
    $policyPublicKey=Get-LocalPolicyPublicKey $keyPath $openssl -Initialize:($InitializeLocalSigningKey -and $fresh)
    $policyPublicKey | Set-Content -LiteralPath (Join-Path $public 'policy-public.txt') -Encoding ASCII

    $inputs=Get-LocalReleaseFingerprint $client @($Version,$Runtime,$certificate.Thumbprint,$sdk)
    $receiptPath=Join-Path $artifacts 'GManager.LocalRelease.json'
    $releaseFiles=@('GManager.Client.zip','GManager.Client.manifest.json','GManager.Client.zip.sha256')
    $reused=$false
    if((Test-Path -LiteralPath $receiptPath) -and !($releaseFiles | Where-Object {
        !(Test-Path -LiteralPath (Join-Path $artifacts $_) -PathType Leaf)
    })){
        try{
            $receipt=Get-Content -LiteralPath $receiptPath -Encoding UTF8 -Raw | ConvertFrom-Json
            $reused=$receipt.inputs -eq $inputs -and
                $receipt.sha256 -eq (Get-FileHash -LiteralPath (Join-Path $artifacts 'GManager.Client.zip') -Algorithm SHA256).Hash
        }catch{$reused=$false}
    }
    if($reused){
        foreach($name in $releaseFiles){Copy-Item -LiteralPath (Join-Path $artifacts $name) -Destination $stage}
        Write-Host 'Rechecking the existing signed release for unchanged build inputs.'
    }else{
        Push-Location $client
        try{
            & (Join-Path $client 'packaging\publish.ps1') -Version $Version -Runtime $Runtime -CertificateThumbprint $CertificateThumbprint -OutputDirectory $stage
        }finally{Pop-Location}
    }
    $archive=Join-Path $stage 'GManager.Client.zip'
    $distribution=Get-Content -LiteralPath (Join-Path $stage 'GManager.Client.manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $hash=(Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksum=(Get-Content -LiteralPath (Join-Path $stage 'GManager.Client.zip.sha256') -Raw).Trim()
    if($distribution.sha256 -ne $hash -or $checksum -ne "$hash  GManager.Client.zip" -or $distribution.version -ne $Version -or
        $distribution.signingThumbprint -ne $certificate.Thumbprint -or $distribution.signingSubject -cne $certificate.Subject){
        throw 'ZIP hash or release distribution metadata does not match.'
    }
    Expand-ClientPackage $archive $package
    $release=Assert-Package $package $certificate.Subject $certificate.Thumbprint
    if($release.version -ne $Version -or $release.runtime -ne $Runtime){throw 'Unexpected signed version or runtime.'}

    $publicEnvironment=@{
        GMANAGER_DEV_BIND_IP='127.0.0.1'; GMANAGER_HTTPS_BIND_IP=$lan.IPAddress; GMANAGER_LAN_HOST=$serverName
        GAMING_CLIENT_VERSION=$Version; GAMING_CLIENT_STATUS='RELEASED'; GAMING_CLIENT_SHA256=$hash
        GAMING_CLIENT_DOWNLOAD_URL='/downloads/gmanager-client/GManager.Client.zip'
        GAMING_CLIENT_PACKAGE_SIGNING_SUBJECT=$certificate.Subject
        GAMING_CLIENT_PACKAGE_SIGNING_THUMBPRINT=$certificate.Thumbprint
        STATION_POLICY_SIGNING_PUBLIC_KEY=$policyPublicKey
    }
    foreach($name in $publicEnvironment.Keys){
        $savedEnvironment[$name]=[Environment]::GetEnvironmentVariable($name,'Process')
        [Environment]::SetEnvironmentVariable($name,$publicEnvironment[$name],'Process')
    }
    if(!$reused){
        if((Get-LocalReleaseFingerprint $client @($Version,$Runtime,$certificate.Thumbprint,$sdk)) -ne $inputs){
            throw 'Client build inputs changed during publish. Run setup again with a stable checkout.'
        }
        foreach($name in $releaseFiles){
            $target=Join-Path $artifacts $name
            $source=Join-Path $stage $name
            if([IO.File]::Exists($target)){[IO.File]::Replace($source,$target,[System.Management.Automation.Language.NullString]::Value)}
            else{[IO.File]::Move($source,$target)}
        }
        Write-AtomicJson $receiptPath @{inputs=$inputs;sha256=$hash}
    }
    Invoke-LocalDocker @compose up --build --wait --wait-timeout 360
    $mapping=(& docker.exe @compose port client-https 8443 | Out-String).Trim()
    if($LASTEXITCODE -ne 0 -or $mapping -ne "$($lan.IPAddress):8443"){throw 'Docker did not publish Caddy on the selected LAN IPv4 address.'}

    $pem=Join-Path $stage 'caddy-root.crt'
    $ready=$null
    $deadline=[DateTime]::UtcNow.AddSeconds(60)
    do{
        & docker.exe @compose cp 'client-https:/data/caddy/pki/authorities/local/root.crt' $pem 2>$null | Out-Null
        if($LASTEXITCODE -eq 0){
            try{
                $ready=Invoke-LocalHttpsProbe $serverName $lan.IPAddress $pem 'actuator/health/readiness' | ConvertFrom-Json
                if($ready.status -eq 'UP'){break}
            }catch{$ready=$null}
        }
        Start-Sleep -Seconds 2
    }while([DateTime]::UtcNow -lt $deadline)
    if(!$ready -or $ready.status -ne 'UP'){throw 'Caddy HTTPS readiness failed on the selected LAN address.'}
    $metadata=Invoke-LocalHttpsProbe $serverName $lan.IPAddress $pem 'api/v1/stations/client-package' | ConvertFrom-Json
    if($metadata.version -ne $Version -or $metadata.status -ne 'RELEASED' -or $metadata.sha256 -ne $hash -or
        $metadata.signingSubject -cne $certificate.Subject -or $metadata.signingThumbprint -ne $certificate.Thumbprint -or
        $metadata.policySigningPublicKey -cne $policyPublicKey -or $metadata.policySigningKeyId -ne 'local-development-ed25519-v2' -or
        $metadata.downloadUrl -ne $publicEnvironment.GAMING_CLIENT_DOWNLOAD_URL){throw 'HTTPS release metadata does not match the verified release.'}
    $remoteZip=Join-Path $stage 'served.zip'
    Invoke-LocalHttpsProbe $serverName $lan.IPAddress $pem 'downloads/gmanager-client/GManager.Client.zip' -Output $remoteZip
    if((Get-FileHash -LiteralPath $remoteZip -Algorithm SHA256).Hash -ne $hash){throw 'Caddy served a different ZIP.'}

    $ca=[Security.Cryptography.X509Certificates.X509Certificate2]::new($pem)
    try{
        $caPath=Join-Path $public 'caddy-root.cer'
        [IO.File]::WriteAllBytes($caPath,$ca.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert))
        $fingerprint=(Get-FileHash -LiteralPath $caPath -Algorithm SHA256).Hash
        $verifiedCa=Get-LocalCaCertificate $caPath $fingerprint
        $verifiedCa.Certificate.Dispose()
    }finally{$ca.Dispose()}
    @{backendUrl=$origin;lanIPv4=$lan.IPAddress;allowHostsFallback=(!$LanDnsName -and $serverName -eq 'gmanager.test');policySigningKeyId=$metadata.policySigningKeyId} |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $public 'deployment.json') -Encoding UTF8

    if($SeedDevelopmentData){
        $model=(& docker.exe @compose config --format json 2>$null | Out-String)
        if($LASTEXITCODE -ne 0){throw 'Could not verify the development database target.'}
        $model=$model | ConvertFrom-Json
        if($model.services.backend.environment.SPRING_PROFILES_ACTIVE -ne 'local' -or
            $model.services.backend.environment.DB_URL -notmatch '^jdbc:mysql://mysql:3306/gmanager(?:\?|$)' -or
            $model.services.mysql.environment.MYSQL_DATABASE -ne 'gmanager' -or
            ($model.volumes.gmanager_mysql.PSObject.Properties['external'] -and $model.volumes.gmanager_mysql.external)){throw 'Development seed requires the local Compose database.'}
        $mysql=(& docker.exe @compose ps --quiet mysql | Out-String).Trim()
        if($LASTEXITCODE -ne 0 -or !$mysql){throw 'Local Compose MySQL is not running.'}
        & (Join-Path $PSScriptRoot 'seed-development.ps1') -ExpectedMysqlContainer $mysql
    }
    if($AllowLanFirewallRule){Set-LocalHttpsFirewall -Lan $lan}
    Show-LocalFirewallStatus $lan

    $destination=Join-Path $artifacts ('local-client-'+$Version+'-'+[guid]::NewGuid().ToString('N'))
    [IO.Directory]::Move($transfer,$destination)
    Invoke-LocalDocker @compose ps
    Write-Host "Development server (local profile): $origin"
    Write-Host 'Web administration on the laptop: http://localhost:5173/'
    Write-Host "Verified signed production Client: $Version ($Runtime)"
    Write-Host "Transfer directory: $destination"
    Write-Host "Send these values separately over a trusted channel:"
    Write-Host "  Publisher: $($certificate.Subject)"
    Write-Host "  Publisher thumbprint: $($certificate.Thumbprint)"
    Write-Host "  Caddy CA SHA-256: $fingerprint"
    Write-Host 'The station verifies TCP and TLS from its own network during setup.'
}finally{
    try{
        foreach($name in $savedEnvironment.Keys){[Environment]::SetEnvironmentVariable($name,$savedEnvironment[$name],'Process')}
        if($stage -and (Test-Path -LiteralPath $stage)){
            Assert-NoReparse $stage
            Remove-Item -LiteralPath $stage -Recurse -Force
        }
    }finally{
        Pop-Location
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}
