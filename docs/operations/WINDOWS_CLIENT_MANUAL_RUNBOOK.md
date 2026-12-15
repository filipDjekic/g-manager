# Ručni prijem na jednom Windows laptopu

Sve komande imaju status **NOT RUN**. Prvi cilj je Windows 10 Home 19045 x64, Windows PowerShell 5.1 x64 i SDK 10.0.401. Faze D–H menjaju Windows politiku i mogu odjaviti igrača. Koristite namenski izdvojen laptop sa nezavisnim administratorskim pristupom. Sve komponente rade na istom računaru.

**Pravila za svaku komandu.** Svi blokovi su za Windows PowerShell 5.1, uključujući pozive programa sa nastavkom .cmd. Nalog, elevacija, direktorijum, očekivanje i evidencija navedeni uz blok važe za svaki njegov red. Komande izvršavajte jednu po jednu. Posle spoljnog programa proverite `$LASTEXITCODE`. Izlaz različit od nule, PowerShell greška ili izostanak očekivanog dokaza zaustavljaju sledeću zavisnu fazu. Čitanje dijagnostike i predviđeni rollback mogu da se nastave. Izuzeci za opciona čitanja su posebno navedeni.

Ponovite uvodne definicije u svakom novom prozoru tehničara i posle restarta. Isti Windows korisnik može biti tehničar sa običnim i povišenim tokenom. Igrač ima zaseban standardni Windows nalog. Verzija `1.0.0` je primer za prvo lokalno testno izdanje. Za novo izdanje izaberite novu verziju i radnu fasciklu.

```powershell
$ErrorActionPreference = 'Stop'
$repo = 'C:\Users\cofid\Desktop\GITHUB\g-manager-fresh'
$version = '1.0.0'
$work = Join-Path $env:LOCALAPPDATA "GManager-Prijem\$version"
$pkg = Join-Path $work 'paket'
$state = Join-Path $env:ProgramData 'GManager\Client'
$probe = Join-Path $env:ProgramData 'GManager\CspProbe'
$ctl = Join-Path $env:ProgramFiles 'GManager Client\gmanagerctl.cmd'
$recovery = Join-Path $state 'recovery\gmanagerctl.ps1'
$player = 'Igrac'
$compose = @('-f','docker-compose.yml','-f','compose.client-https.yml')
New-Item -ItemType Directory -Path $work -Force | Out-Null
Set-Location $repo
```

## A — Automatizovani testovi

**Obavezni Client testovi.** Razvojni nalog, bez elevacije, `$repo\client`. Očekuju se nativan PowerShell 5.1, SDK iz linije 10.0.x, uspešan restore, Release build sa upozorenjima kao greškama i prolaz svih testova. Konzola beleži restore/build, TRX je u `$work\client-tests`. Zbirna PowerShell skripta uključuje `windows-policy-transaction.Tests.ps1` i proverava packaging, politiku i recovery uz zamene za Windows API-je. CI poziva skriptu direktno. Ovaj checkout nema posebnu Pester suite.

```powershell
Set-Location "$repo\client"
$PSVersionTable.PSVersion
[Environment]::Is64BitProcess
dotnet --info
dotnet --list-sdks
dotnet --version
dotnet restore GManager.Client.slnx
dotnet build GManager.Client.slnx -c Release --no-restore -warnaserror
dotnet test GManager.Client.slnx -c Release --no-build --logger trx --results-directory "$work\client-tests"
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\tests\windows-enforcement.Tests.ps1 *> "$work\windows-contracts.log"
$LASTEXITCODE
Get-Content "$work\windows-contracts.log" -Tail 20
```

Za izdvojeni packaging contract iz istog direktorijuma očekuje se jedan izvršen test. Greška blokira potpisivanje.

```powershell
dotnet test GManager.Client.slnx -c Release --no-build --filter FullyQualifiedName~WindowsPackagingAndEnforcementContracts --logger trx --results-directory "$work\packaging-tests"
```

**Regresije za prijem celog sistema.** Razvojni nalog bez elevacije sa pristupom Docker Engine-u. Direktorijumi su prikazani u bloku. Potrebni su Java 21, Linux kontejneri, Compose v2, Node 22.23.3 i npm 11.19.1 prema CI. Prvi Maven poziv proverava OpenAPI, autentifikaciju i H2 migracije. Drugi koristi CI profil `mysql-it` i MySQL 8.4 preko Testcontainers. Oba moraju završiti uspešno. Izveštaji su u `gm\target\surefire-reports` i `gm\target\failsafe-reports`. Vitest prikazuje rezultat na konzoli. Greška u relevantnom ugovoru blokira funkcionalni prijem. Šira opciona frontend provera je `npm.cmd run test:coverage` iz istog frontend direktorijuma.

```powershell
Set-Location "$repo\gm"
java -version
.\mvnw.cmd -v
docker version
docker compose version
.\mvnw.cmd '-Dtest=OpenApiContractIntegrationTest,GamingSessionIntegrationTest,GamingTimeMigrationTest' test
.\mvnw.cmd verify -Pmysql-it
Set-Location "$repo\frontend\g-manager"
node --version
npm.cmd --version
npm.cmd ci
npm.cmd test -- src/stations/StationAdministrativeAccess.test.tsx src/stations/StationClientUpdates.test.tsx
```

## B — Windows mogućnosti i povratna tačka

**Tehničar, povišen PowerShell, `$repo`.** Očekuju se odgovarajući build/arhitektura, AppIDSvc i Task Scheduler. Inventar klasa iz administratorske sesije može prijaviti ograničenje pristupa. Sačuvajte izlaz i nastavite ostala čitanja. Merodavan je rezultat pod SYSTEM u D. Odsustvo PowerShell modula na Home dozvoljava nastavak na CSP probu. Evidencija je u konzoli, dva XML izvoza kada je modul dostupan i GPO izveštaju u `$work`.

```powershell
Set-Location $repo
Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' | Select-Object EditionID,DisplayVersion,CurrentBuildNumber,UBR
Get-CimInstance Win32_OperatingSystem | Select-Object Caption,BuildNumber,OSArchitecture,LastBootUpTime
Get-CimInstance Win32_Service -Filter "Name='AppIDSvc' OR Name='Schedule'" | Select-Object Name,State,StartMode | Export-Clixml "$work\services-before.xml"
Get-Service AppIDSvc,Schedule
$ns = 'root\cimv2\mdm\dmmap'
Get-CimClass -Namespace $ns -ClassName MDM_AppLocker_DLL03 -ErrorAction Continue
$classes = 'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03','MDM_AppLocker_DLL03','MDM_AppLocker_Script03','MDM_AppLocker_MSI03','MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'
foreach ($name in $classes) { Get-CimClass -Namespace $ns -ClassName $name -ErrorAction Continue | Select-Object CimClassName }
Get-Module -ListAvailable AppLocker
Get-Command Get-AppLockerPolicy,Set-AppLockerPolicy,Test-AppLockerPolicy -ErrorAction SilentlyContinue
if (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue) {
    Get-AppLockerPolicy -Local -Xml | Set-Content -Encoding UTF8 "$work\local-before.xml"
    Get-AppLockerPolicy -Effective -Xml | Set-Content -Encoding UTF8 "$work\effective-before.xml"
}
gpresult.exe /scope computer /h "$work\gpo-before.html" /f
Get-LocalGroupMember -SID 'S-1-5-32-544'
```

Prijavite se kao nezavisni lokalni administrator i proverite elevaciju.

Pripremite aktivan standardni lokalni nalog. Očekuju se različit SID od tehničara i članstvo u Users. Ne menjajte članstvo postojećeg administratorskog naloga. Jednom se prijavite kao igrač, otvorite registrovani Appx Kalkulator, Beležnicu, Sat ili Alatku za isecanje, zatim se odjavite. Poslednja komanda se izvršava opet kao tehničar. Prazan rezultat zahteva pripremu testne Appx aplikacije.

```powershell
if (!(Get-LocalUser -Name $player -ErrorAction SilentlyContinue)) {
    New-LocalUser -Name $player -Password (Read-Host 'Lozinka testnog naloga' -AsSecureString)
}
$user = Get-LocalUser -Name $player
if (!$user.Enabled -or $user.SID.Value -in @((Get-LocalGroupMember -SID 'S-1-5-32-544').SID.Value)) { throw 'Potreban je aktivan standardni nalog.' }
if ($user.SID.Value -notin @((Get-LocalGroupMember -SID 'S-1-5-32-545').SID.Value)) {
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user
}
Get-AppxPackage -User $user.SID.Value | Where-Object Name -in 'Microsoft.WindowsCalculator','Microsoft.WindowsNotepad','Microsoft.WindowsAlarms','Microsoft.ScreenSketch' | Select-Object Name,PackageFamilyName
```

## C — Potpisani paket

**Tehničar, povišen PowerShell, `$repo`.** Koristite postojeći code-signing sertifikat sa privatnim ključem ili kreirajte namenski lokalni sertifikat. Uvoz samopotpisanog sertifikata u LocalMachine Root proširuje poverenje laptopa. Privatni ključ ostaje u korisničkom skladištu izdavača. Za organizacioni sertifikat koristite njegov odobreni lanac poverenja. Publish zamenjuje prethodni ZIP i metapodatke u `client\artifacts`. Pre poziva sačuvajte prethodne artefakte ako su potrebni.

```powershell
Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert | Select-Object Subject,Thumbprint,NotAfter,HasPrivateKey
$existing = Read-Host 'Otisak postojećeg sertifikata ili Enter za novi testni sertifikat'
if ($existing) {
    $signer = Get-Item -LiteralPath "Cert:\CurrentUser\My\$existing"
} else {
    $signer = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=GManager Local Acceptance' -CertStoreLocation Cert:\CurrentUser\My -HashAlgorithm SHA256 -KeyExportPolicy NonExportable
}
$cer = Join-Path $work 'publisher.cer'
Export-Certificate -Cert $signer -FilePath $cer -Type CERT
if (!$existing) { Import-Certificate -FilePath $cer -CertStoreLocation Cert:\LocalMachine\Root }
$pin = $signer.Thumbprint
$subject = $signer.Subject
Set-Location $repo
.\client\packaging\publish.ps1 -Runtime win-x64 -CertificateThumbprint $pin -Version $version
$art = Join-Path $repo 'client\artifacts'
$meta = Get-Content -Raw -Encoding UTF8 "$art\GManager.Client.manifest.json" | ConvertFrom-Json
$zip = Join-Path $art 'GManager.Client.zip'
Get-Item $zip,"$art\GManager.Client.zip.sha256","$art\GManager.Client.manifest.json"
if ((Get-FileHash $zip).Hash -ine $meta.sha256 -or $meta.version -ne $version -or $meta.signingThumbprint -ine $pin) { throw 'Metapodaci paketa se razlikuju.' }
if (Test-Path -LiteralPath $pkg) { throw 'Izaberite nov prazan direktorijum za raspakivanje.' }
Expand-Archive -LiteralPath $zip -DestinationPath $pkg
$entry = Get-AuthenticodeSignature -LiteralPath "$pkg\client-management.ps1"
if ($entry.Status -ne 'Valid' -or $entry.SignerCertificate.Thumbprint -ine $pin) { throw 'Potpis modula nije potvrđen.' }
. "$pkg\client-management.ps1"
Assert-Package $pkg $subject $pin | Select-Object version,mode,runtime,policyProviders
```

Očekujte tri artefakta, poklapanje SHA-256, potpis Valid i uspešan `Assert-Package` koji proverava CMS, manifest i pojedinačne Authenticode potpise. Greška potpisa, timestamp servera, arhitekture ili hash-a blokira D. Posle otvaranja novog prozora obnovite javne promenljive.

```powershell
$pub = [Security.Cryptography.X509Certificates.X509Certificate2]::new("$work\publisher.cer")
$pin = $pub.Thumbprint
$subject = $pub.Subject
```

## D — Stvarna CSP proba i rollback

**Oporavak prethodnog pokušaja na 19045.7943.** U povišenom x64 Windows PowerShell-u 5.1 prvo sačuvajte postojeći rezultat i dijagnostiku. Za stari rollback koristite isti potpisani paket i ranije potvrđen otisak izdavača. Ostavite direktorijum probe i transakcione dnevnike na mestu. Ako je stari koordinator još aktivan, sačekajte njegov završetak ili nezavisni watchdog.

```powershell
$probe = Join-Path $env:ProgramData 'GManager\CspProbe'
$old = Get-Content -Raw -Encoding UTF8 "$probe\probe-result.json" | ConvertFrom-Json
$j = Get-Content -Raw -Encoding UTF8 "$probe\policy-journal.json" | ConvertFrom-Json
$save = Join-Path $env:LOCALAPPDATA ("GManager-Prijem\incident-" + $old.runId)
New-Item -ItemType Directory -Force $save | Out-Null
foreach ($name in 'probe-result.json','enforcement-verification.json','windows-capabilities.json','policy-events.jsonl','probe-baseline.json','probe-progress.json','probe-failure-Apply.json','probe-failure-Remove.json') {
    if (Test-Path "$probe\$name") { Copy-Item -LiteralPath "$probe\$name" -Destination $save }
}
$j | Select-Object group,provider,phase,probeNonce,appIdService
Get-ScheduledTask -TaskName 'GManagerClientPolicy-*','GManagerCspProbeRollback' -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo
if ($j.probeNonce) { Get-ScheduledTask -TaskName ("GManagerClientProbe-" + $j.probeNonce) -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo }
$oldPkg = (Get-Content -Raw -Encoding UTF8 "$probe\client.json" | ConvertFrom-Json).Client.InstallRoot
$pin = Read-Host 'Ranije potvrđen otisak izdavača'
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$oldPkg\Test-CspCompatibility.ps1" -Rollback -SigningThumbprint $pin
if ($LASTEXITCODE -ne 0) { throw 'Rollback nije potvrđen. Sačuvajte rollbackReason i dnevnik.' }
$r = Get-Content -Raw -Encoding UTF8 "$probe\probe-result.json" | ConvertFrom-Json
$end = Get-Content -Raw -Encoding UTF8 "$probe\policy-journal.json" | ConvertFrom-Json
if (!$r.rollback -or !$r.removed -or $end.phase -ne 'Removed' -or $end.group -ne $j.group) { throw 'Proverite dnevnik oporavka pre nove probe.' }
if (Get-ScheduledTask -TaskName GManagerCspProbeRollback -ErrorAction SilentlyContinue) { throw 'Watchdog još postoji.' }
if ($j.probeNonce -and (Get-ScheduledTask -TaskName ("GManagerClientProbe-" + $j.probeNonce) -ErrorAction SilentlyContinue)) { throw 'Zaostao je probni zadatak. Sačuvajte njegov XML za pregled vlasništva.' }
if ($r.restartRequired) { throw 'Potvrđeno je vraćanje startup konfiguracije. Restartujte računar i proverite AppIDSvc pre nove probe.' }
```

**Tumačenje dijagnostike.** Prisustvo `probe-baseline.json` sa istim `group` potvrđuje prolaz početne Desktop provere. Novi paket u `probe-progress.json` upisuje poslednju fazu SYSTEM operacije. `probe-failure-Apply.json` čuva izvorni neuspeh i posle rollback-a. `probe-failure-Remove.json` beleži grešku SYSTEM uklanjanja. U `probe-result.json` proverite i `diagnostic`, `rollbackDiagnostic`, `reason` i `rollbackReason`. Kod `0x80070569` označava odbijeni tip prijave. S4U zahteva efektivno pravo batch prijave za ciljni nalog. Proverite lokalna i primenjena pravila, uključujući zabranu batch prijave. Kod `0x80070005` sam po sebi ne identifikuje odbijenu operaciju. [Microsoft Task Scheduler](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-contexts-for-running-tasks)

**Tehničar, povišen PowerShell, `$repo`, bez instaliranog GManagerClient servisa.** Koristite potpisani paket iz C. Pri AllSigned prompt-u proverite očekivanog izdavača. Skripta šalje policy operacije u SYSTEM proces. Probne aplikacije rade sa ograničenim tokenom igrača. Izvršite prvu komandu, zatim pročitajte rezultat i kad vrati grešku.

```powershell
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$pkg\Test-CspCompatibility.ps1" -PlayerAccount $player -SigningThumbprint $pin
$probeExit = $LASTEXITCODE
$r = Get-Content -Raw -Encoding UTF8 "$probe\probe-result.json" | ConvertFrom-Json
$r | ConvertTo-Json -Depth 8
Get-Content -Encoding UTF8 "$probe\policy-events.jsonl" -Tail 20 -ErrorAction SilentlyContinue
$begin = ([DateTimeOffset]::Parse($r.startedAt)).LocalDateTime
foreach ($log in 'EXE and DLL','MSI and Script','Packaged app-Execution') {
    Get-WinEvent -FilterHashtable @{LogName="Microsoft-Windows-AppLocker/$log";Id=8004,8007,8022;StartTime=$begin} -ErrorAction SilentlyContinue | Select-Object TimeCreated,Id,RecordId,Message
}
Get-ScheduledTask -TaskName GManagerCspProbeRollback -ErrorAction SilentlyContinue
```

Za prolaz su potrebni izlaz 0, svež `runId`, svih pet klasa, `policyApplied`, `verified`, `removed` i `rollback` sa vrednošću true, `evidence.provider=CSP`, događaji za isti SID i testni fajl ili paket i uklonjen probni zadatak. `reason` i `rollbackReason` razlikuju neuspeh primene od neuspeha vraćanja. Greška potpisa, zauzet mutex ili nebezbedan direktorijum mogu zaustaviti pokušaj pre novog izveštaja. Tada sačuvajte prvu poruku sa konzole i vreme pokušaja.

Za prekid, nepotvrđen povratak ili zasebnu proveru idempotencije izvršite sledeći blok iz istog naloga i direktorijuma:

```powershell
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$pkg\Test-CspCompatibility.ps1" -Rollback -SigningThumbprint $pin
Get-Content -Raw -Encoding UTF8 "$probe\probe-result.json"
if (Test-Path "$probe\policy-journal.json") {
    Get-Content -Raw -Encoding UTF8 "$probe\policy-journal.json" | ConvertFrom-Json | Select-Object provider,group,phase,serviceRestoreNeedsReboot
}
Get-CimInstance Win32_Service -Filter "Name='AppIDSvc' OR Name='Schedule'" | Select-Object Name,State,StartMode
Import-Clixml "$work\services-before.xml"
```

Posle upisa očekujte fazu `Removed` i potvrđen rollback. Pre prvog upisa policy dnevnik može izostati. Ako je `restartRequired` true, sačuvajte rad, izvršite `Restart-Computer`, obnovite promenljive i proverite početnu konfiguraciju servisa. Ponovite prijavu kao igrač i tehničar, pristup ranije dozvoljenim programima i prethodna nezavisna ograničenja. Na Home bez PowerShell modula, neuspešan CSP ili nepotvrđen rollback zaustavljaju instalaciju.

Za proveru ponovljivosti ponovite prvu komandu D, zatim ponovite C i D sa sledećim brojem verzije. Očekujte novu grupu i nov `runId`. Prethodne evidencije su u `%ProgramData%\GManager\CspProbe-history-*`, provereni paketi u `%ProgramFiles%\GManager CSP Probe Packages\<SHA-256 manifesta>`. Ako se proba prekine, prvo proverite rezultat SYSTEM zadatka na boot-u ili po isteku 15 minuta. Za ručni povratak koristite gornju komandu. Sačuvajte dnevnike i staging dok traje oporavak. Restart potreban pri svakom prelazu režima blokira prijem.

## E — Lokalni server i stanica

**Tehničar sa Docker pristupom, bez potrebne elevacije, `$repo`.** Potrebni su lokalni `.env` sa `DB_PASSWORD`, `JWT_SECRET` (najmanje 32 nasumična ASCII znaka) i postojećim OWNER nalogom ili vrednostima `INITIAL_OWNER_NAME`, `INITIAL_OWNER_EMAIL`, `INITIAL_OWNER_PASSWORD`. Ako fajl nedostaje, popunite ga u editoru i sačuvajte kao `.env`. Za postojeći MySQL volume zadržite iste kredencijale. Sačuvajte postojeći Ed25519 par ako ga koriste stanice. Sledeći blok generiše backend ključ samo ako fajl nedostaje. Potreban je OpenSSL sa podrškom za Ed25519. Privremeni DER je u privatnom profilu tehničara, van paketa. Posle upisa briše se isključivo taj novokreirani privremeni fajl.

```powershell
Set-Location $repo
if (!(Test-Path -LiteralPath .env)) { notepad.exe .env }
$keyFile = Join-Path $repo 'gm\config\local\station-policy-signing-private-key.base64'
if (!(Test-Path -LiteralPath $keyFile -PathType Leaf)) {
    $der = Join-Path $work ([guid]::NewGuid().ToString('N') + '.der')
    try {
        openssl genpkey -algorithm ED25519 -outform DER -out $der
        if ($LASTEXITCODE -ne 0) { throw 'Generisanje ključa nije uspelo.' }
        [IO.File]::WriteAllText($keyFile,[Convert]::ToBase64String([IO.File]::ReadAllBytes($der)))
    } finally { if (Test-Path -LiteralPath $der) { Remove-Item -LiteralPath $der } }
}
$helper = Join-Path $repo 'client\src\GManager.Client.Service\bin\Release\net10.0-windows10.0.19041.0\GManager.Client.Service.exe'
$public = & $helper --development --development-public-key $keyFile
if ($LASTEXITCODE -ne 0 -or [Convert]::FromBase64String($public).Length -ne 44) { throw 'Javni Ed25519 ključ nije potvrđen.' }
$public | Set-Content -Encoding ASCII "$work\policy-public.txt"
$keyId = 'local-development-ed25519-v2'
$meta = Get-Content -Raw -Encoding UTF8 "$repo\client\artifacts\GManager.Client.manifest.json" | ConvertFrom-Json
$env:GAMING_CLIENT_VERSION = $meta.version
$env:GAMING_CLIENT_STATUS = 'RELEASED'
$env:GAMING_CLIENT_SHA256 = $meta.sha256
$env:GAMING_CLIENT_PACKAGE_SIGNING_SUBJECT = $meta.signingSubject
$env:GAMING_CLIENT_PACKAGE_SIGNING_THUMBPRINT = $meta.signingThumbprint
$env:STATION_POLICY_SIGNING_PUBLIC_KEY = $public
docker compose @compose up --build -d mysql backend frontend client-https
docker compose @compose ps
docker compose @compose logs --tail 80 backend client-https
docker compose @compose cp client-https:/data/caddy/pki/authorities/local/root.crt "$work\caddy-root.crt"
$ca = [Security.Cryptography.X509Certificates.X509Certificate2]::new("$work\caddy-root.crt")
[IO.File]::WriteAllBytes("$work\caddy-root.cer",$ca.RawData)
$caSha = (Get-FileHash "$work\caddy-root.cer" -Algorithm SHA256).Hash
$caSha
Invoke-RestMethod http://localhost:8080/actuator/health/readiness
Start-Process 'http://localhost:5173/'
```

Očekujte zdrave mysql/backend/frontend, aktivan client-https, readiness UP i SHA-256 **DER sadržaja CA iz aktivnog Caddy volume-a**. Installer proverava `RawData`. Frontend se otvara na 5173, Client preko `https://localhost:8443/`. Caddy služi API i putanju za ZIP na istom origin-u. Ako kasnije ponovo kreirate backend u novom prozoru, vratite javne release promenljive iz ovog bloka ili ih sačuvajte u lokalnom `.env`. Zaustavljanje i pokretanje postojećeg kontejnera čuva njegovu konfiguraciju.

Kao OWNER u web-u kreirajte ili izaberite fizičku gaming stanicu, uključite Client i zabeležite resource UUID. Produkcionu stanicu držite izvan `DEVELOPMENT_STATION_IDS`. U konfiguraciji dodelite profil sa stvarno instaliranom igrom i potrebnim helperima. Unesite tačne putanje zaštićenih direktorijuma i odobreni SHA-256 ili izdavača. Proverite fajl komandom `Get-FileHash -Algorithm SHA256 -LiteralPath (Read-Host 'Puna putanja igre')`. Pripremite testnog kupca, cenu minuta i artikl za naručivanje. U „Identitet klijenta” generišite **INITIAL** token neposredno pre F. Unosi se u skriveni prompt instalera. Neuspeh pripreme podataka ili servera blokira F.

## F — Instalacija na istom laptopu

**Tehničar, povišen PowerShell, `$repo`.** Odjavite igrača. Potvrdite otisak CA iz E i odobrenog izdavača iz C. Token se interaktivno unosi posle provere politike.

```powershell
$pub = [Security.Cryptography.X509Certificates.X509Certificate2]::new("$work\publisher.cer")
$pin = $pub.Thumbprint
$subject = $pub.Subject
$public = (Get-Content -Raw "$work\policy-public.txt").Trim()
$keyId = 'local-development-ed25519-v2'
$caSha = (Get-FileHash "$work\caddy-root.cer").Hash
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$pkg\GManager-Setup.ps1" -PackageDirectory "$pkg" -BackendUrl 'https://localhost:8443/' -PlayerAccount $player -PolicySigningPublicKey $public -PolicySigningKeyId $keyId -SigningSubject $subject -SigningThumbprint $pin -LocalCaCertificate "$work\caddy-root.cer" -ExpectedCaSha256 $caSha
$LASTEXITCODE
Get-CimInstance Win32_Service -Filter "Name='GManagerClient' OR Name='AppIDSvc'" | Select-Object Name,State,StartMode,StartName,PathName
Get-ScheduledTask -TaskName GManagerClientShell,GManagerClientRecovery | Select-Object TaskName,State,Principal,Triggers,Settings
Get-ScheduledTaskInfo -TaskName GManagerClientRecovery
Test-Path -LiteralPath "$state\identity.dpapi"
Get-Content -Raw -Encoding UTF8 "$state\health.json"
Get-Content -Raw -Encoding UTF8 "$state\windows-capabilities.json"
Get-Content -Raw -Encoding UTF8 "$state\enforcement-verification.json"
& $ctl status
& $ctl diagnostics
```

Očekujte Finish, Automatic/Running LocalSystem servis, AppIDSvc Running, Shell task sa ograničenim pravima igrača, nezavisan SYSTEM watchdog na boot i svakog minuta, dokaz pet kolekcija i svež heartbeat za tačan UUID stanice. Na Home bez modula očekuje se CSP. DPAPI fajl proverite po postojanju i kroz potvrdu identiteta u web aplikaciji. Ako Setup ne uspe, sačuvajte konzolnu grešku i deployment/policy događaje. Utvrdite fazu rollback-a pre ponavljanja ili novog tokena.

## G — Funkcionalni prijem

Igrač i G-Manager administrator koriste **istu Windows prijavu igrača** u Shell-u. Staff/OWNER radnje u web-u i oporavak obavlja tehničar iz svoje Windows sesije na istom laptopu. Koristite promenu korisnika i zadržite Docker sesiju. Za svaki red zabeležite vreme, stanicu, ishod i odgovarajuće service/backend događaje. Pogrešan rezultat zaustavlja sledeći zavisni korak.

| Br. | Postupak | Očekivano ponašanje |
|---|---|---|
| 1 | Prijavite igrača bez dodele. Pokušajte zatvaranje i minimiziranje Shell-a. | Zaključan prikaz ostaje preko celog ekrana. |
| 2 | Pokušajte pokrenuti pripremljenu neodobrenu bezazlenu aplikaciju kao igrač. Proverite AppLocker događaj. | Windows odbija pokretanje za isti SID i fajl. Tehničar zadržava zaseban pristup. |
| 3 | Operater dodeljuje stanicu kupcu sa minutima. Kupac se prijavljuje u Shell. | Stanica prikazuje dodeljenog kupca i aktivnu sesiju. |
| 4 | Iz dashboard-a otvorite odobrenu igru i ponovite zabranjeno pokretanje iz koraka 2. | Igra i odobreni helperi rade. Neodobrena aplikacija ostaje blokirana. |
| 5 | Zabeležite vreme i saldo pre i posle merljivog intervala. | Countdown i serverska potrošnja odgovaraju proteklom vremenu. |
| 6 | Kroz staff billing dodajte minute istom kupcu dok traje sesija. | Jedna transakcija, nov saldo i osveženo dozvoljeno vreme. |
| 7 | Naručite artikl iz Shell-a i otvorite istoriju. | Iznos, stavke i status odgovaraju narudžbini tog kupca. |
| 8 | Završite gaming sesiju, zatim ponovite sa istekom vremena. | Prestaju pravo na igru i obračun za tu sesiju. Igra i helperi se zatvaraju. |
| 9 | Posle ponovne prijave igrača pokušajte pokrenuti istu igru. | Zaključan prikaz, OS blokada i serverski LOCK_ACK nakon provere. |
| 10 | OWNER u detaljima stanice dodeljuje opseg ADMIN nalogu i odobrava kratak pristup sa razlogom. | Slobodna i zaključana stanica prima vremenski ograničenu dodelu. |
| 11 | U istom Windows nalogu igrača prijavite dodeljeni G-Manager ADMIN i otvorite dashboard. | Identitet i stanica odgovaraju dodeli, bez trošenja gaming minuta. |
| 12 | Upotrebite dugme za minimiziranje i vratite Shell. | Minimiziranje je dostupno tokom važeće dozvole. |
| 13 | Otvorite Windows desktop, Explorer, Start, taskbar, Task Manager, CMD i PowerShell. Proverite `whoami /user` u tom terminalu. | Prikazan je isti standardni SID igrača. Aplikacije rade sa njegovim Windows pravima. |
| 14 | Ostavite otvoren bezazlen program do isteka dozvole. Ponovite sa opozivom i eksplicitnim završetkom. | Desktop se zatvara i prethodna prijava ne može produžiti pristup. |
| 15 | Proverite procese, ponovljeno pokretanje neodobrene aplikacije i status u web-u. Odvojeno ponovite sa bezazlenom izmenom korisničkog Startup direktorijuma. | Nedozvoljeni procesi nestaju. Promena autostarta ostavlja `startup-review.json` i blokira narednu gaming sesiju do lokalnog pregleda. |
| 16 | Zaustavite i vratite backend u praznom stanju i tokom testne sesije, komandama ispod. | Prikaz prijavljuje prekid. Važe lokalni rokovi i zaštita, bez novog odobrenja. Po povratku se usaglašavaju komande, ACK i saldo. |
| 17 | U zaključanom stanju izazovite prekid Shell-a i restart servisa iz administratorske sesije. Ponovite tokom aktivne sesije. | Pad Shell-a ne uklanja OS politiku. Shell task obnavlja prikaz. Servis vraća zaključavanje. |
| 18 | Sačuvajte rad i restartujte Windows jednom u zaključanom stanju i jednom tokom autorizovanog desktopa. | Recovery radi pre Shell-a i backenda. Prethodni desktop se ne otvara bez nove dozvole. Proverite novi boot dokaz, identitet i povratak veze posle prijave Docker korisnika. |
| 19 | Odjavite igrača i zaustavite backend i servis na praznoj stanici. Sačekajte nezavisan watchdog. | SYSTEM obnavlja lokalnu zaključanu politiku bez Shell-a i backenda. Po povratku servera stanica se ponovo javlja. Zabeležite vreme oporavka. |

Komande tehničara za korake 16–18, **povišen PowerShell iz `$repo`**. Izvršavajte pojedinačno i između komandi proverite efekat. Za prekid Shell-a uslov bira instaliranu putanju. Izvor dokaza su AppLocker, TaskScheduler/Operational, `health.json`, `policy-events.jsonl` i `operational.jsonl`. Stvarni nestanak napajanja ostaje otvoren do zasebnog prijema na obnovljivoj slici sa zaštićenim podacima lokalnog MySQL-a.

```powershell
docker compose @compose stop backend
docker compose @compose start backend
Get-Process 'GManager.Client.Shell' | Where-Object Path -eq "$env:ProgramFiles\GManager Client\shell\GManager.Client.Shell.exe" | Stop-Process -Force
Restart-Service GManagerClient
Get-Service AppIDSvc,GManagerClient
Restart-Computer
```

Posle restarta obnovite uvodne promenljive. Za korak 19 proverite ponašanje u toku dva uzastopna termina watchdog-a, uključujući `LastRunTime`. Ako oporavak izostane, snimite stanje pre ručnog restarta.

```powershell
docker compose @compose stop backend
Stop-Service GManagerClient
Get-ScheduledTaskInfo -TaskName GManagerClientRecovery
Get-Content "$state\management.jsonl" -Tail 20
Get-Service GManagerClient,AppIDSvc
Get-Content -Raw "$state\enforcement-verification.json"
docker compose @compose start backend
```

## H — Održavanje, deinstalacija i razvojni Client

**Tehničar, povišen PowerShell iz `$repo`, zasebna Windows sesija.** Završite gaming ili administratorsku sesiju. Za restart očekujte ponovni Running, za repair proverene potpisane fajlove i svež dokaz zaključavanja. Održavanje odjavljuje igrača i ima lokalni istek. Za recovery koristite zaštićenu kopiju iz ProgramData. Proverite povratak redovnog režima posle svake operacije. Na neuspeh prvo sačuvajte dijagnostiku.

```powershell
& $ctl status
& $ctl diagnostics
& $ctl restart
& $ctl repair
& $ctl maintenance enable -Minutes 1
& $ctl status
& $ctl maintenance disable
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$recovery" maintenance enable -Recovery
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$recovery" repair -Recovery
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$recovery" maintenance disable
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$env:ProgramFiles\GManager Client\support-bundle.ps1" -Output "$work\support.zip"
```

Za prijem update-a pripremite noviju verziju u C sa istim izdavačem/otiskom, ponovite javne release promenljive i Compose pokretanje iz E, pa proverite verziju i SHA-256 kroz `Invoke-RestMethod 'https://localhost:8443/api/v1/stations/client-package'`. U web-u odobrite update jednoj testnoj stanici ili iz povišenog prozora izvršite `& $ctl update`. Očekuju se odlaganje tokom aktivne sesije, potpisani paket, očuvan identitet i potvrđen health novog servisa. Pogledajte `update-status.json` i `deployment.json`. Pre ostalih stanica proverite i vraćanje prethodnog paketa pri neuspehu health-a na namenskoj stanici.

**Standardna deinstalacija čuva identitet.** Pre uklanjanja zabeležite grupu i owned GUID-eve. Očekujete `uninstall.json` u fazi `Complete`, `policy-journal.json` u fazi `Removed`, prazan skup owned/pending, uklonjen servis/zadatke i prisutan `identity.dpapi`. CSP readback svih pet kolekcija radi pod SYSTEM pre uklanjanja binarnih fajlova. Ponovite proveru AppIDSvc posle restarta ako je prijavljen.

```powershell
$owned = Get-Content -Raw -Encoding UTF8 "$state\policy-journal.json" | ConvertFrom-Json
$owned | Select-Object provider,group,phase,owned
& $ctl uninstall
Get-Service GManagerClient -ErrorAction SilentlyContinue
Get-ScheduledTask -TaskName 'GManagerClient*' -ErrorAction SilentlyContinue
Get-Content -Raw -Encoding UTF8 "$state\uninstall.json"
Get-Content -Raw -Encoding UTF8 "$state\policy-journal.json" | ConvertFrom-Json | Select-Object provider,group,phase,owned,pending,serviceRestoreNeedsReboot
if (Test-Path "$state\csp-ownership.json") { Get-Content -Raw -Encoding UTF8 "$state\csp-ownership.json" | ConvertFrom-Json | Select-Object Group,Current,Pending }
Test-Path "$state\identity.dpapi"
Get-CimInstance Win32_Service -Filter "Name='AppIDSvc' OR Name='Schedule'" | Select-Object Name,State,StartMode
Import-Clixml "$work\services-before.xml"
gpresult.exe /scope computer /h "$work\gpo-after.html" /f
if (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue) {
    Get-AppLockerPolicy -Local -Xml | Set-Content -Encoding UTF8 "$work\local-after.xml"
    Get-AppLockerPolicy -Effective -Xml | Set-Content -Encoding UTF8 "$work\effective-after.xml"
}
```

Uporedite prethodna i sadašnja pravila po GUID-u, sadržaju i režimu kolekcije. Za CSP bez modula očekujte prethodnu grupu, praznu AppLockerPolicy u Current i Pending null. Proverite prethodno dozvoljen program posle prijave igrača i tehničara. Ako deinstalacija nije završena, ponovite je iz iste povišene sesije sa `powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "$recovery" uninstall`. Nerazrešen konflikt vlasništva ili preostala zabrana zaustavlja novi prijem.

**Destruktivna alternativa.** Samo kao zasebno planiran scenario na instaliranoj stanici umesto standardne deinstalacije izvršite `& $ctl uninstall -PurgeData`. Potvrda `OBRISI` briše lokalni DPAPI identitet, konfiguraciju i sesijsko stanje. Potreban je novi enrollment. Backend stanica i zaštićena evidencija oporavka ostaju.

**Povratak razvoju.** Razvojni Windows nalog, bez elevacije, `$repo`. Koristite postojeći razvojni identitet i njegov origin ili novu zasebnu razvojnu stanicu sa INITIAL tokenom. UUID razvojne stanice mora biti u `DEVELOPMENT_STATION_IDS` lokalnog backend-a. Posle promene liste ponovo učitajte environment kontejnera. Primer koristi lokalni HTTP koji je podržan i posle uklanjanja produkcionog Caddy CA. Ako imate razvojni identitet sa drugim origin-om, unesite njegovu postojeću adresu.

```powershell
Set-Location $repo
docker compose @compose up -d backend
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\client\packaging\start-development.ps1 -BackendUrl 'http://localhost:8080/'
```

Launcher priprema Debug Service i Shell. Proverite dodelu administratoru, login, dashboard, simulirane operacije i istek. Očekujte SIMULATED kroz heartbeat i web, bez fizičkog LOCK_ACK, instaliranog servisa ili promene Windows politika. Razvojni podaci i `operational.jsonl` su u `%LOCALAPPDATA%\GManager\Development`.

**Ako nešto ne radi.** Dostavite fazu, vreme, build/reviziju/arhitekturu, verziju paketa, izlazni kod i prvu konkretnu grešku. Za A priložite neuspešan TRX ili Surefire/Failsafe XML i konzolni izlaz. Za D priložite `probe-result.json`, `windows-capabilities.json`, sažetak policy dnevnika, odgovarajuće AppLocker događaje i TaskScheduler/Operational događaj 129. Za F–H priložite relevantne delove `health.json`, `enforcement-verification.json`, `deployment.json`, `uninstall.json`, `management.jsonl`, `policy-events.jsonl`, `operational.jsonl` i po potrebi pregledani support ZIP. Za E koristite `docker compose @compose logs --since 10m backend client-https`. Izostavite enrollment tokene, lozinke, privatne ključeve, `.env`, `identity.dpapi` i pune korisničke snimke.
