param([string]$PackageDirectory=$PSScriptRoot)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    [void][Windows.MessageBox]::Show('Pokrenite GManager-Setup.cmd kroz Run as administrator iz zasebnog administratorskog naloga.','G-Manager Setup')
    exit 1
}
$PackageDirectory=(Resolve-Path -LiteralPath $PackageDirectory).Path.TrimEnd('\')
$signature=Get-AuthenticodeSignature -LiteralPath $PSCommandPath
if($signature.Status -ne 'Valid' -or !$signature.SignerCertificate){throw 'Setup nema pouzdan digitalni potpis.'}
$publisher=$signature.SignerCertificate
foreach($name in @('client-management.ps1','GManager-Setup.ps1','service\windows-enforcement.ps1')){
    $trusted=Get-AuthenticodeSignature -LiteralPath (Join-Path $PackageDirectory $name)
    if($trusted.Status -ne 'Valid' -or !$trusted.SignerCertificate -or $trusted.SignerCertificate.Thumbprint -ine $publisher.Thumbprint){throw 'Setup komponente nemaju isti pouzdan potpis.'}
}
. (Join-Path $PackageDirectory 'client-management.ps1')
. (Join-Path $PackageDirectory 'service\windows-enforcement.ps1')

[xml]$layout=@"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Title="G-Manager Setup" Width="740" Height="665" MinHeight="545" MinWidth="620" WindowStartupLocation="CenterScreen">
 <ScrollViewer VerticalScrollBarVisibility="Auto"><StackPanel Margin="28">
  <TextBlock Name="Heading" FontSize="25" FontWeight="Bold" TextWrapping="Wrap" Margin="0,0,0,16"/>
  <StackPanel Name="Welcome">
   <TextBlock TextWrapping="Wrap" Text="Instalirajte potpisani G-Manager Client na namenski Windows računar. Potrebni su podržani Windows 10 ili 11, paket odgovarajuće arhitekture, zaseban administratorski nalog i standardni lokalni nalog igrača."/>
   <TextBlock Name="Publisher" TextWrapping="Wrap" Margin="0,16,0,12"/>
   <TextBlock TextWrapping="Wrap" Text="Unesite thumbprint očekivanog izdavača dobijen od release administratora pouzdanim kanalom."/>
   <TextBox Name="PublisherPin" Height="28" Margin="0,5,0,0"/>
  </StackPanel>
  <StackPanel Name="SystemCheck"><TextBlock Name="Capabilities" TextWrapping="Wrap"/></StackPanel>
  <StackPanel Name="Connection">
   <TextBlock Text="HTTPS adresa servera"/><TextBox Name="Server" Height="28" Margin="0,5,0,12"/>
   <TextBlock Text="Javni root CA (opciono za server sa postojećim Windows poverenjem)" TextWrapping="Wrap"/>
   <DockPanel Margin="0,5,0,12"><Button Name="BrowseCa" DockPanel.Dock="Right" Content="Izaberi sertifikat" Padding="8,3"/><TextBox Name="CaPath" Height="28"/></DockPanel>
   <TextBlock Text="SHA-256 fingerprint CA dobijen od administratora pouzdanim kanalom" TextWrapping="Wrap"/>
   <TextBox Name="CaPin" Height="28" Margin="0,5,0,0"/>
  </StackPanel>
  <StackPanel Name="Security">
   <TextBlock Name="SecurityDetails" TextWrapping="Wrap"/>
   <CheckBox Name="ConfirmHosts" Margin="0,14,0,0"><TextBlock Name="HostsDetails" TextWrapping="Wrap"/></CheckBox>
   <CheckBox Name="ConfirmCa" Margin="0,14,0,0"><TextBlock TextWrapping="Wrap" Text="Potvrđujem uvoz ovog root CA u LocalMachine Root. Windows će verovati i drugim sertifikatima koje taj CA izdaje."/></CheckBox>
   <CheckBox Name="ConfirmInstall" Margin="0,14,0,0"><TextBlock TextWrapping="Wrap" Text="Potvrđujem prikazani server i izdavača, LocalSystem servis, Shell i recovery zadatke i primenu lokalne zaštite na namenskoj stanici."/></CheckBox>
  </StackPanel>
  <StackPanel Name="EnrollmentStep">
   <TextBlock Text="Očekivani UUID stanice iz administratorskog prikaza servera"/><TextBox Name="Station" Height="28" Margin="0,5,0,12"/>
   <TextBlock Text="Postojeći standardni Windows nalog igrača"/><ComboBox Name="Player" DisplayMemberPath="Name" Height="28" Margin="0,5,0,12"/>
   <TextBlock Name="EnrollmentLabel" Text="Jednokratni enrollment kod"/><PasswordBox Name="Enrollment" Height="28" Margin="0,5,0,0"/>
  </StackPanel>
  <StackPanel Name="Installation">
   <TextBox Name="Progress" Height="265" IsReadOnly="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
  </StackPanel>
  <StackPanel Name="Verification"><TextBlock Name="Verified" TextWrapping="Wrap"/></StackPanel>
  <TextBlock Name="Result" Margin="0,14,0,0" TextWrapping="Wrap" FontWeight="Bold"/>
  <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,20,0,0">
   <Button Name="Back" Content="Nazad" MinWidth="90" Padding="8,5" Margin="0,0,8,0"/>
   <Button Name="Next" Content="Dalje" MinWidth="100" Padding="8,5" IsDefault="True"/>
  </StackPanel>
 </StackPanel></ScrollViewer>
</Window>
"@
$window=[Windows.Markup.XamlReader]::Load([Xml.XmlNodeReader]::new($layout))
$controls=@{}
foreach($name in @('Heading','Publisher','PublisherPin','Capabilities','Server','BrowseCa','CaPath','CaPin','SecurityDetails','HostsDetails',
    'ConfirmHosts','ConfirmCa','ConfirmInstall','Station','Player','Enrollment','EnrollmentLabel','Progress','Verified','Result','Back','Next')){
    $controls[$name]=$window.FindName($name)
}
$panels=@('Welcome','SystemCheck','Connection','Security','EnrollmentStep','Installation','Verification')
$titles=@('Dobrodošlica','Provera računara','Povezivanje sa serverom','Bezbednosna potvrda','Povezivanje stanice','Instalacija','Završna provera')
$controls.Publisher.Text="$($publisher.Subject)
$($publisher.Thumbprint)"
$script:worker=$null
$script:invocation=$null
$script:enrollmentSecret=$null
$script:installationSucceeded=$false
$script:attemptFailed=$false
$script:informationCount=0
$script:prepared=$null
$script:metadata=$null
$script:origin=$null
$script:lanIPv4=''
$script:plan=$null
$script:hasIdentity=$false
$script:step=0
$sidecar=Join-Path (Split-Path $PackageDirectory -Parent) 'GManager.Local'
$deployment=Join-Path $sidecar 'deployment.json'
if(Test-Path -LiteralPath $deployment){
    Assert-NoReparse $deployment
    $script:prepared=Get-Content -LiteralPath $deployment -Encoding UTF8 -Raw | ConvertFrom-Json
    $controls.Server.Text=[string]$script:prepared.backendUrl
    $caPath=Join-Path $sidecar 'caddy-root.cer'
    if(Test-Path -LiteralPath $caPath){Assert-NoReparse $caPath;$controls.CaPath.Text=$caPath}
}

function Set-WizardStep([int]$Step){
    $script:step=$Step
    for($i=0;$i -lt $panels.Count;$i++){
        $window.FindName($panels[$i]).Visibility=if($i -eq $Step){'Visible'}else{'Collapsed'}
    }
    $controls.Heading.Text="$($Step+1). $($titles[$Step])"
    $controls.Result.Text=''
    $controls.Back.IsEnabled=$Step -gt 0 -and $Step -lt 5
    $controls.Next.IsEnabled=$Step -ne 5
    $controls.Next.Content=switch($Step){4{'Instaliraj'} 6{'Završi'} default{'Dalje'}}
}
function Update-EnrollmentStep {
    $script:hasIdentity=Test-Path -LiteralPath (Join-Path $script:ClientState 'identity.dpapi')
    $controls.Enrollment.IsEnabled=!$script:hasIdentity
    $controls.EnrollmentLabel.Text=if($script:hasIdentity){'Postojeći DPAPI identitet biće ponovo upotrebljen.'}else{'Jednokratni enrollment kod'}
}
function Check-WizardComputer {
    $setupRelease=Assert-Package $PackageDirectory $publisher.Subject $publisher.Thumbprint
    $os=Get-GManagerWindowsCapabilities -Basic
    Assert-GManagerWindowsCapabilities $os -Basic
    Assert-ReleaseCompatibility $setupRelease $os.Build
    if(!$os.NativeProcess -or $setupRelease.runtime -ne ('win-'+$os.Architecture.ToLowerInvariant())){throw 'Windows PowerShell i paket moraju odgovarati arhitekturi Windows-a.'}
    foreach($serviceName in @('Winmgmt','Schedule','EventLog')){
        if((Get-Service -Name $serviceName).Status -ne 'Running'){throw "Windows servis $serviceName mora biti pokrenut."}
    }
    [void](Get-Service -Name AppIDSvc)
    $currentSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $adminSids=@(Get-LocalGroupMember -SID 'S-1-5-32-544' | ForEach-Object {$_.SID.Value})
    $players=@(Get-LocalUser | Where-Object {$_.Enabled -and $_.SID.Value -ne $currentSid -and $_.SID.Value -notin $adminSids})
    if(!$players.Count){throw 'Potreban je postojeći, aktivan standardni lokalni Windows nalog igrača.'}
    $service=Get-Service GManagerClient -ErrorAction SilentlyContinue
    $configPath=Join-Path $script:ClientState 'client.json'
    if($service -and !(Test-Path -LiteralPath $configPath)){throw 'Zatečena je instalacija bez zaštićene konfiguracije. Prvo završite administratorski oporavak.'}
    $controls.Player.ItemsSource=$players
    if(Test-Path -LiteralPath $configPath){
        Assert-NoReparse $configPath
        $current=Read-ClientConfig
        $controls.Player.SelectedItem=$players | Where-Object {$_.SID.Value -eq $current.Client.PlayerSid} | Select-Object -First 1
        if(!$controls.Server.Text){$controls.Server.Text=$current.Backend.BaseUrl}
    }
    if(!$controls.Player.SelectedItem -and $players.Count -eq 1){$controls.Player.SelectedIndex=0}
    $serviceText=if($service){[string]$service.Status}else{'nova instalacija'}
    $controls.Capabilities.Text="Windows $($os.WindowsVersion), $($os.Edition), $($os.Architecture), build $($os.Build).$($os.Revision).
Administratorska sesija i potpisani paket $($setupRelease.version) su provereni.
G-Manager servis: $serviceText. Pronađenih standardnih naloga: $($players.Count)."
}
function Check-WizardConnection {
    $script:origin=Assert-SetupOrigin $controls.Server.Text.Trim()
    $script:lanIPv4=''
    $fallback=$false
    if($script:prepared -and $script:origin.AbsoluteUri -eq $script:prepared.backendUrl){
        $script:lanIPv4=[string]$script:prepared.lanIPv4
        $fallback=$script:prepared.allowHostsFallback -eq $true
    }
    $script:plan=Get-SetupNetworkPlan $script:origin $script:lanIPv4 -AllowHostsFallback:$fallback
    $script:metadata=$null
    $caDetails='Windows TLS poverenje je potvrđeno; uvoz CA nije potreban.'
    if($controls.CaPath.Text.Trim()){
        $ca=Get-LocalCaCertificate $controls.CaPath.Text.Trim() $controls.CaPin.Text
        try{$caDetails="Root CA izdavač: $($ca.Certificate.Issuer)
SHA-256: $($ca.Sha256)
Setup će proveriti Windows TLS posle potvrde poverenja."}
        finally{$ca.Certificate.Dispose()}
    }elseif(!$script:plan.AddHosts){
        $script:metadata=Get-SetupServer $script:origin $publisher.Subject $publisher.Thumbprint
    }else{
        $caDetails='Setup će proveriti Windows TLS sa postojećim Windows poverenjem posle potvrde hosts zapisa.'
    }
    $controls.SecurityDetails.Text="Server: $($script:origin.AbsoluteUri)
Izdavač: $($publisher.Subject)
Thumbprint: $($publisher.Thumbprint)

$caDetails"
    $controls.HostsDetails.Text="Dodaj lokalni hosts zapis $($script:lanIPv4) gmanager.test. Setup evidentira zapis za rollback i deinstalaciju."
    $controls.ConfirmHosts.Visibility=if($script:plan.AddHosts){'Visible'}else{'Collapsed'}
    $controls.ConfirmCa.Visibility=if($controls.CaPath.Text.Trim()){'Visible'}else{'Collapsed'}
    foreach($name in @('ConfirmHosts','ConfirmCa','ConfirmInstall')){$controls[$name].IsChecked=$false}
}
function Clear-WizardWorker {
    if($script:worker){$script:worker.Dispose();$script:worker=$null}
    if($script:enrollmentSecret){$script:enrollmentSecret.Dispose();$script:enrollmentSecret=$null}
    $script:invocation=$null
}
$timer=[Windows.Threading.DispatcherTimer]::new()
$timer.Interval=[TimeSpan]::FromMilliseconds(350)
$timer.Add_Tick({
    if(!$script:worker){return}
    while($script:informationCount -lt $script:worker.Streams.Information.Count){
        $controls.Progress.AppendText([string]$script:worker.Streams.Information[$script:informationCount].MessageData+"
")
        $script:informationCount++
    }
    $controls.Progress.ScrollToEnd()
    if($script:invocation.IsCompleted){
        $timer.Stop()
        try{
            [void]$script:worker.EndInvoke($script:invocation)
            if($script:worker.HadErrors){throw $script:worker.Streams.Error[0].Exception}
            $script:installationSucceeded=$true
            Set-WizardStep 6
            $controls.Verified.Text="Instalacija je završena za stanicu $($controls.Station.Text.Trim()).
Potvrđeni su LocalSystem servis, Shell i recovery zadaci, lokalni enforcement, DPAPI identitet i heartbeat prihvaćen na serveru.
Pre prijema kupaca izvršite fizičku proveru stanice."
        }catch{
            $script:attemptFailed=$true
            $controls.Result.Text="Instalacija nije završena. $($_.Exception.Message)
Za dijagnostiku pogledajte zaštićeni management.jsonl i deployment.json u ProgramData\GManager\Client."
            $controls.Back.IsEnabled=$true
        }finally{Clear-WizardWorker}
    }
})
function Start-WizardInstallation {
    $station=[guid]::Empty
    if(![guid]::TryParseExact($controls.Station.Text.Trim(),'D',[ref]$station) -or $station -eq [guid]::Empty){throw 'Unesite važeći UUID očekivane stanice.'}
    if(!$controls.Player.SelectedItem){throw 'Izaberite standardni Windows nalog igrača.'}
    $script:enrollmentSecret=$controls.Enrollment.SecurePassword
    if(!$script:hasIdentity -and !$script:enrollmentSecret.Length){Clear-WizardWorker;throw 'Unesite jednokratni enrollment kod.'}
    $controls.Enrollment.Clear()
    $parameters=@{
        PackageDirectory=$PackageDirectory; BackendUrl=$script:origin.AbsoluteUri; PlayerAccount=$controls.Player.SelectedItem.Name
        SigningSubject=$publisher.Subject; SigningThumbprint=$publisher.Thumbprint; ExpectedStationId=$station
        ExpectedLanIPv4=$script:lanIPv4; EnrollmentToken=$script:enrollmentSecret; InteractiveWizard=$true
    }
    if($script:metadata){
        $parameters.PolicySigningPublicKey=$script:metadata.policySigningPublicKey
        $parameters.PolicySigningKeyId=$script:metadata.policySigningKeyId
    }
    if($script:plan.AddHosts){$parameters.ConfirmLocalHosts=$true}
    if($controls.CaPath.Text.Trim()){
        $parameters.LocalCaCertificate=$controls.CaPath.Text.Trim()
        $parameters.ExpectedCaSha256=$controls.CaPin.Text.Trim()
        $parameters.ConfirmLocalCaTrust=$true
    }
    try{
        $script:worker=[PowerShell]::Create()
        [void]$script:worker.AddCommand((Join-Path $PackageDirectory 'GManager-Setup.ps1'))
        foreach($name in $parameters.Keys){[void]$script:worker.AddParameter($name,$parameters[$name])}
        $controls.Progress.Clear()
        $script:informationCount=0
        $script:invocation=$script:worker.BeginInvoke()
        Set-WizardStep 5
        $timer.Start()
    }catch{Clear-WizardWorker;throw}
}
$controls.BrowseCa.Add_Click({
    $file=[Microsoft.Win32.OpenFileDialog]::new()
    $file.Filter='Javni sertifikati (*.cer;*.crt)|*.cer;*.crt'
    if($file.ShowDialog($window)){$controls.CaPath.Text=$file.FileName}
})
$controls.Back.Add_Click({
    if($script:step -eq 5){Update-EnrollmentStep}
    Set-WizardStep ($script:step-1)
})
$controls.Next.Add_Click({
    try{
        switch($script:step){
            0 {
                if($controls.PublisherPin.Text.Replace(' ','').Replace(':','').Trim() -ine $publisher.Thumbprint){throw 'Thumbprint očekivanog izdavača se ne podudara.'}
                Check-WizardComputer
                Set-WizardStep 1
            }
            1 {Set-WizardStep 2}
            2 {Check-WizardConnection;Set-WizardStep 3}
            3 {
                if(!$controls.ConfirmInstall.IsChecked -or ($script:plan.AddHosts -and !$controls.ConfirmHosts.IsChecked) -or
                    ($controls.CaPath.Text.Trim() -and !$controls.ConfirmCa.IsChecked)){throw 'Potvrdite prikazane Windows promene.'}
                Update-EnrollmentStep
                Set-WizardStep 4
            }
            4 {Start-WizardInstallation}
            6 {$window.Close()}
        }
    }catch{$controls.Result.Text=$_.Exception.Message}
})
$window.Add_Closing({param($sender,$event)
    if($script:worker){$event.Cancel=$true;$controls.Result.Text='Sačekajte završetak instalacije ili rollback-a.'}
})
Set-WizardStep 0
[void]$window.ShowDialog()
if($script:attemptFailed -and !$script:installationSucceeded){exit 1}
