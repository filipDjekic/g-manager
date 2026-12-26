# Lokalno razvojno okruženje

Za razvoj sa hot reload-om koristite [README Quick Start](../../README.md#quick-start-backend-i-frontend-na-hostu). Za lokalni server sa potpisanim Client-om na drugom računaru koristite automatizovani postupak ispod.

## Priprema laptopa za instalaciju Client-a na drugom računaru

Pokrenite Docker Desktop u Linux containers režimu i koristite nativni Windows PowerShell 5.1. Instalirajte .NET 10 SDK i OpenSSL sa podrškom za Ed25519. Skripta nalazi i OpenSSL iz standardne Git for Windows instalacije ili prihvata `-OpenSslPath`. Potreban je odobreni code-signing sertifikat sa privatnim ključem u `Cert:\CurrentUser\My` i pristup serveru za vremenski žig. Ciljni računar mora unapred verovati njegovom lancu izdavača u Windows-u.

U root `.env` postavite `DB_PASSWORD` i `JWT_SECRET` od najmanje 32 UTF-8 bajta. Za novu bazu postavite i `INITIAL_OWNER_EMAIL` i `INITIAL_OWNER_PASSWORD` za web administraciju. Pokrenite komandu iz korena repozitorijuma, iz Windows naloga koji ima pristup code-signing ključu.

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\setup-local-server.ps1 -CertificateThumbprint '<40-heksadecimalnih-znakova>' -Version '1.0.0' -AllowLocalDatabaseMigrations -InitializeLocalSigningKey
```

`-AllowLocalDatabaseMigrations` dozvoljava standardni Flyway pri pokretanju lokalnog profila. `-InitializeLocalSigningKey` dozvoljava generisanje samo kada ključ nedostaje i nema postojeće Compose instalacije ili relevantnih volume-a. Postojeći ključ se proverava i ponovo koristi. Ako je izgubljen uz postojeću bazu ili Caddy podatke, vratite ga iz sopstvene rezervne kopije. Postojeći MySQL i Caddy volume-i ostaju u upotrebi. Ako su build ulazi isti, skripta ponovo proverava prethodno potpisano izdanje bez nove objave. Svaki uspešan setup priprema zaseban transfer direktorijum. Za ARM64 ili x86 stanicu dodajte `-Runtime win-arm64` ili `-Runtime win-x86`.

Skripta prepoznaje aktivnu fizičku LAN IPv4 adresu. Uz više adaptera možete izabrati adresu pomoću `-LanIPv4`. Koristi provereno DNS ime računara kada je dostupno ili ime koje navedete pomoću `-LanDnsName`. Bez odgovarajućeg DNS-a koristi `gmanager.test` i priprema opciju za potvrđeni hosts zapis na stanici. Rezervacija adrese u DHCP-u olakšava ponovljeno povezivanje. Skripta vezuje MySQL, backend HTTP i frontend za loopback, a Caddy HTTPS na portu 8443 za odabranu LAN adresu. Web administracija na laptopu je dostupna na `http://localhost:5173/`.

Skripta ispisuje stanje Docker servisa, adresu i Windows Firewall profil. Ako pristup sa stanice zahteva firewall izmenu, iz povišene sesije istog naloga dodajte opciju `-AllowLanFirewallRule`. Pravilo važi za TCP 8443 na izabranom interfejsu i njegovom IPv4 subnetu, samo za profil Private. Vlasništvo je evidentirano u namenskom persistent pravilu. Uklanjanje je dostupno pomoću `powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\setup-local-server.ps1 -RemoveLanFirewallRule`. Konačna provera sa stanice obuhvata DNS, TCP i Windows TLS.

Prenesite samo ispisani direktorijum `client/artifacts/local-client-…`, sa poddirektorijumima `GManager` i `GManager.Local`. Zasebnim pouzdanim kanalom dostavite adresu servera, subject i thumbprint izdavača i ispisani SHA-256 fingerprint Caddy root CA. [Instalacija na stanici](../operations/WINDOWS_CLIENT.md#grafička-instalacija-na-windows-stanici)

Dodajte `-SeedDevelopmentData` samo ako želite demo podatke u potvrđenoj lokalnoj Compose bazi. Seed koristi postojeći guard i vezuje upis za provereni MySQL kontejner.

Ovaj postupak pokreće Spring profil `local` sa internim Caddy CA, a na stanici instalira potpisani Client u režimu `Production`. Za produkcioni server koristite [deployment postupak](../operations/DEPLOYMENT.md).

## Alati i dva režima rada

| Režim | Na hostu | U Docker-u |
| --- | --- | --- |
| Razvoj sa hot reload-om | JDK 21, Maven Wrapper backend, Node/npm, Vite | Samo MySQL 8.4; opciono nijedan kontejner ako MySQL već postoji |
| Lokalni Compose stack | Docker Engine/Desktop i Compose v2 | MySQL, backend i frontend Nginx; nema Vite hot reload-a |

Za frontend pratiti `engines` i `packageManager` u [package.json](../../frontend/g-manager/package.json). CI koristi Node 22.23.3/npm 11.19.1. Java je 21; Maven se preuzima kroz `gm/mvnw` ili `gm/mvnw.cmd`. Preuzimanje dependencies zahteva pristup odgovarajućim registrima.

## Backend konfiguracija

Napravite root `.env` prema README-u, bez navodnika oko placeholder-a nakon zamene. [application-local.yml](../../gm/src/main/resources/application-local.yml) uvozi `.env` iz working directory-ja i njegovog roditelja kao Java properties. Pokretanje iz `gm/` ili korena zato nalazi root fajl. Prod profil to ne radi. Vrednosti iz environment-a procesa mogu nadjačati konfiguraciju.

Kod host backend-a i Compose MySQL-a koristite `DB_URL` sa `localhost:3307` i `DB_USERNAME=root`. Compose ne kreira ugrađeni backend default nalog. U celom Compose stack-u backend dobija `mysql:3306` i svoje promenljive kroz `environment` blok; promenljiva iz root `.env` se ne prosleđuje automatski kontejneru ako nije navedena u tom bloku.

`INITIAL_OWNER_EMAIL` i `INITIAL_OWNER_PASSWORD` zajedno uključuju bootstrap. Lozinka ima najmanje 8 znakova; ime nije prazno. Provisioner kreira OWNER samo ako email još ne postoji. Promena bootstrap lozinke kasnije ne menja postojeći nalog. Bez bootstrap-a ili postojećeg naloga nema javnog signup puta: `/auth/register` vraća 403.

Lokalni profil postavlja `secure-cookie: false`. Samo postavljanje `COOKIE_SECURE` u root fajlu ne menja ovu profile vrednost; za lokalni HTTPS eksperiment koristite eksplicitno Spring podešavanje, a za produkciju profil `prod`. Pregled svih razlika je u [konfiguraciji](../reference/CONFIGURATION.md).

## Pokretanje na hostu

Iz korena, nakon pripreme `.env`:

```powershell
docker compose up -d mysql
Set-Location gm
.\mvnw.cmd spring-boot:run
```

Flyway pri startu migrira bazu, a Hibernate validira šemu. U drugom terminalu iz korena:

```powershell
Set-Location frontend/g-manager
npm ci
npm run dev
```

Frontend `.env` je opcion; [primer](../../frontend/g-manager/.env.example) koristi `/api/v1`. Vite proxy je eksplicitno usmeren na `http://localhost:8080` za `/api` i `/media`. Promena backend porta zahteva i odgovarajuće proxy podešavanje u razvojnom okruženju. Ne pokretati host backend i Compose backend istovremeno na 8080, niti Vite i Compose frontend na 5173.

Za sopstveni MySQL napravite praznu bazu i development nalog sa DDL/DML pravima potrebnim Flyway-u, pa postavite `DB_URL`, `DB_USERNAME`, `DB_PASSWORD`. Ne koristiti testni H2 kao razvojnu ili produkcionu bazu.

## Lokalni policy signing ključ

Host backend može pokrenuti obične web funkcije bez policy signing ključa, ali potpisivanje policy-ja i lease-a tada vraća 503. Kontejnerski entrypoint zahteva ključ i pre starta JVM-a. Root Compose očekuje ignorisani fajl `gm/config/local/station-policy-signing-private-key.base64`, sa Base64 **PKCS#8 DER Ed25519** privatnim ključem.

Ako takav lokalni par još nemate, sledeće komande koriste instalirani OpenSSL i PowerShell, iz korena repozitorijuma. Ne prepisivati postojeći par kojim su već pinovani Client-i. Komande generišu novi development par; njegov javni ključ neće odgovarati postojećem javnom ključu iz checkout-a.

```powershell
if (Test-Path -LiteralPath gm/config/local/station-policy-signing-private-key.base64) {
    throw 'Lokalni policy ključ već postoji; sačuvajte postojeći par.'
}
openssl genpkey -algorithm ED25519 -outform DER -out gm/config/local/policy-development.key
if ($LASTEXITCODE -ne 0) { throw 'Generisanje ključa nije uspelo.' }
openssl pkey -inform DER -in gm/config/local/policy-development.key -pubout -outform DER -out gm/config/local/policy-development-public.key
if ($LASTEXITCODE -ne 0) { throw 'Izvoz javnog ključa nije uspeo.' }
[IO.File]::WriteAllText(
    (Join-Path (Get-Location) 'gm/config/local/station-policy-signing-private-key.base64'),
    [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path (Get-Location) 'gm/config/local/policy-development.key')))
)
$localPolicyPublicKey = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path (Get-Location) 'gm/config/local/policy-development-public.key')))
Remove-Item -LiteralPath gm/config/local/policy-development.key,gm/config/local/policy-development-public.key
```

Sačuvajte `$localPolicyPublicKey` kao javni deployment podatak za razvojni Client. Root Compose fiksira key ID na `local-development-ed25519-v2`; Client-u prosledite isti ID. Za host backend postavite `STATION_POLICY_SIGNING_PRIVATE_KEY` u environment procesa ili ignorisani root `.env` i `STATION_POLICY_SIGNING_KEY_ID` na isti ID. Promenljiva sa sufiksom `_FILE` radi kroz kontejnerski entrypoint, ne kroz direktni Maven start. Ne ispisivati privatni ključ niti ga kopirati na Client.

## Lokalni Compose i HTTPS za Client

Posle pripreme root `.env` i signing fajla:

```powershell
docker compose up --build -d
docker compose ps
docker compose logs -f backend
docker compose down
```

Nazivi volume-a u konfiguraciji su `gmanager_mysql` i `gmanager_uploads`; Docker ih obično prefiksuje Compose project imenom. `down` ih čuva. Promena `DB_PASSWORD` ne menja lozinku već inicijalizovanog MySQL volume-a.

Opcioni [compose.client-https.yml](../../compose.client-https.yml) dodaje Caddy sa internim CA:

```powershell
docker compose -f docker-compose.yml -f compose.client-https.yml up -d client-https
```

Za ovaj ručni, podrazumevani Compose start na laptopu koristite `https://localhost:8443/`. Caddy prosleđuje API backendu i putanju `/downloads/gmanager-client/GManager.Client.zip` postojećem frontend serveru sa release artefaktima. Web aplikacija ostaje na portu 5173. Za drugi računar koristite automatizovani postupak i adresu koju skripta ispiše. [Lokalna konfiguracija](../../Caddyfile.client-local)

## Početni podaci i razvoj Client-a

Migracije kreiraju šemu i ugrađene referentne podatke, ali ne pune kompletnu demo igraonicu. [Development seed](../DEVELOPMENT_SEED.md) zahteva aktivan bootstrap OWNER sa adresom iz `INITIAL_OWNER_EMAIL`. Posle seed-a proverite konkretne dodele resursa zaposlenima pre gaming operative.

Skripta `start-development.ps1` priprema Debug Service i Shell i koristi simulirani enforcement. Za pripremu development stanice i pokretanje pogledajte [Windows Client vodič](../operations/WINDOWS_CLIENT.md).

Provere za kasnije izvršavanje su u [TESTING.md](TESTING.md); dijagnostika starta u [TROUBLESHOOTING.md](../operations/TROUBLESHOOTING.md).
