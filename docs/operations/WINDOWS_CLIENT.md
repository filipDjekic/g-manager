# Upravljanje G-Manager Windows Client-om

Za ručne komande od restore-a do deinstalacije, sa stvarnom CSP probom i lokalnim serverom na jednom laptopu, koristite [postupak A–H](WINDOWS_CLIENT_MANUAL_RUNBOOK.md).

## Grafička instalacija na Windows stanici

1. Za lokalni server prenesite ceo direktorijum koji je ispisala [skripta za pripremu laptopa](../development/LOCAL_SETUP.md#priprema-laptopa-za-instalaciju-client-a-na-drugom-računaru). Raspakovan potpisani paket je u `GManager`, a javni lokalni CA i predlog adrese su pored njega, u `GManager.Local`. Za produkcioni server raspakujte odobreni potpisani ZIP i pripremite njegovu HTTPS adresu.
2. Iz zasebnog Windows administratorskog naloga pokrenite `GManager-Setup.cmd` preko **Run as administrator**. Proverite očekivanog izdavača u Windows promptu i unesite thumbprint koji ste dobili od release administratora pouzdanim kanalom. Lanac izdavača mora važiti i za LocalMachine radi pozadinskih zadataka.
3. Potvrdite HTTPS adresu. Ako server koristi lokalni CA, proverite ponuđeni sertifikat ili ga izaberite i unesite SHA-256 fingerprint dobijen od administratora laptopa zasebnim pouzdanim kanalom. Potvrdite prikazanog izdavača CA i proširenje Windows poverenja. Wizard posebno traži potvrdu za dodavanje zapisa kada lokalni `gmanager.test` nema DNS. Konfliktni DNS ili hosts rešava administrator pre ponovnog pokušaja.
4. U web aplikaciji dodajte stanicu ako je nova i uključite Gaming Client integraciju. Otvorite **Stanice → Identitet klijenta**, unesite prikazani ID stanice i jednokratni kod za upis u wizard i izaberite postojeći standardni lokalni nalog igrača. Kod se prenosi kao SecureString i preko stdin. Za ponovnu instalaciju sa očuvanim DPAPI identitetom potreban je isti ID stanice, uz postojeći nalog i server.
5. Sačekajte da wizard potvrdi LocalSystem servis, Shell i recovery zadatke, lokalnu zaštitu i heartbeat koji je backend prihvatio za taj identitet i stanicu. U web prikazu proverite poslednji kontakt stanice. Fizičku proveru Shell-a, zaključavanja i oporavka izvršite na ciljnoj stanici pre prijema kupaca.

Setup proverava HTTPS standardnom Windows TLS validacijom nakon potvrđenih mrežnih promena i eventualnog CA uvoza. Authenticode, CMS i hash manifest proveravaju potpisani paket. Potpisani paket, javni CA i javni Ed25519 ključ mogu se preneti na stanicu. Privatni ključevi ostaju na računaru koji ih koristi.

Ako instalacija ne uspe, pregledajte `management.jsonl` i `deployment.json` u zaštićenom `%ProgramData%\GManager\Client`. Kontrolisani rollback uklanja samo sopstvene nepotvrđene trust i hosts izmene, a retry čuva upisani DPAPI identitet. Ako je povratak nedovršen, prvo pokrenite postojeći recovery. Za neuspešan upis sa isteklim ili iskorišćenim kodom proverite identitet u web prikazu pre izdavanja novog koda. Deinstalacija uklanja tačno evidentirani hosts zapis i sopstveni CA unos.

## Administratorske sesije

Iz **Stanice → Detalji → Pregled**, OWNER dodeljuje stanicu u opseg ADMIN naloga i odobrava pristup izabranom administratoru. ADMIN može odobriti pristup drugom administratoru kada su oboje u opsegu te stanice. Dodela traje od 1 do 240 minuta od odobrenja i zahteva razlog. Aktivna gaming sesija, rezervisana dodela igraču i nepotvrđeno zaključavanje sprečavaju dodelu. Produkcioni klijent prikazuje prijavu kada obradi potpisanu dozvolu. Administrator koristi svoj G-Manager nalog.

Za svakodnevni rad koristite administratorski dashboard u Client Shell-u. **Otvori administratorski panel** prikazuje održavanje, dijagnostiku, restart, odobreno ažuriranje, izvoz paketa za podršku i popravku. Za promene koje utiču na računar dashboard traži potvrdu i serversku proveru dozvole. Restart, ažuriranje i popravka završavaju administratorsku sesiju. Paket za podršku čuva se u `%ProgramData%\GManager\Client\support` i dostupan je iz zasebnog Windows administratorskog naloga. Lokalni `gmanagerctl manage`, deinstalacija i emergency recovery dostupni su iz povišenog Windows naloga.

### Windows radna površina — FAZA 6

Sa zaključane stanice administrator ulazi u administratorski panel posle prijave dodeljenim G-Manager nalogom. Sa gaming stanice prvo završite sesiju ili oslobodite dodelu kroz postojeći Gaming Sessions tok i sačekajte potvrdu zaključavanja. Zatim dodelite administratorski pristup. Dodelu kontroliše `STATION_ADMIN_ACCESS`, a desktop i kontrolisanu odjavu `STATION_ADMIN_SYSTEM`. Windows nalog igrača ostaje standardni nalog.

**Pristupi Windows desktopu** traži odobrenje backend-a i Windows servisa. Servis proverava instalirani Shell, aktivnu konzolu, SID standardnog naloga i identitet konkretne Windows prijave. Pre privremenog uklanjanja sopstvenih pravila beleži rok u zaštićeni dnevnik i proverava nezavisni SYSTEM zadatak za oporavak pri pokretanju i svakog minuta.

Shell pokreće Explorer pod istim standardnim nalogom. Radna površina se prikazuje kao potvrđena tek kada Shell vidi desktop prozor i vidljiv taskbar istog procesa, a servis potvrdi putanju, PID, vreme pokretanja i pripadnost istoj Windows prijavi. File Explorer prozor, prethodno pokrenut Explorer i izostanak potvrde vode u povratak pod ograničenja. Lokalna Windows ovlašćenja i nezavisne politike važe tokom sesije. Ponašanje na Windows Home ostaje nepotvrđeno do fizičke provere desktopa, taskbara, Start menija i ponovljenih ulazaka i izlazaka na ciljnom izdanju.

**Završi pristup**, **Zaključaj**, kraj održavanja sa otvorenim desktopom, opoziv, istek, gubitak potvrde Shell-a ili veze sa backend-om pokreću obnovu zaključane politike i odjavu naloga igrača ako je desktop bio otvoren ili je njegovo otvaranje započeto. Servis proverava preostale procese i beleži promene u korisničkim Run ključevima, Startup sadržaju i zakazanim zadacima. `startup-review.json` zahteva lokalni pregled ako se stanje promenilo ili poređenje nije bilo moguće. `process-audit.jsonl` u zaštićenom direktorijumu povezuje evidentirane procese sa ID-jem administratorskog pristupa. Evidencija uključuje podatke o izgubljenim ili nepotvrđenim WMI opažanjima.

**Odjavi Windows radi održavanja** završava G-Manager pristup, vraća zaključanu politiku i odjavljuje nalog igrača bez pokretanja Explorer-a. Posle odjave se za održavanje ručno prijavite zasebnim postojećim Windows nalogom, uz njegove Windows akreditive. Ovaj postupak važi i ako pokušaj otvaranja desktopa već dovede do odjave. Po završetku odjavite taj nalog, ponovo prijavite nalog igrača i proverite da se Shell vratio u zaključano stanje. Za novi G-Manager administratorski pristup potrebna je nova dodela i prijava.

Ako Windows politika, odjava ili provera procesa ne uspeju, stanica ostaje u postupku zaključavanja. Sačuvajte `administrative-desktop.json` i proverite `GManagerClientRecovery`, servis `GManagerClient` i grešku `ADMIN_DESKTOP_LOCK_FAILED`. Ako se oporavak ne završi, koristite postojeći emergency recovery iz zasebnog Windows administratorskog naloga. Posle pada ili restarta servis prvo pokušava zatvaranje prethodnog pristupa. Sačuvani lease služi za usaglašavanje sa backend-om, a desktop zahteva novo odobrenje.

Backend sa migracijama V56 i V57 i podrškom za `DESKTOP_LOGOFF` instalirajte pre novog potpisanog Service/Shell paketa. Kompatibilan heartbeat omogućava dodelu. Završite aktivne sesije pre ažuriranja. Dnevnik otvorenog namenskog Windows naloga iz starijeg izdanja služi za jednokratni oporavak te instalacije.

Wizard koristi postojeći transakcioni Setup: capability proveru Home/Pro, potpis/CMS/SHA, Service/Shell, lokalne zaštite, autostart i rollback. Finish zahteva svežu potvrdu stvarne backend komunikacije i lokalnog enforcement-a. Neuspeh ostavlja kontrolisani recovery journal; pregledati rezultat pre ponavljanja. Fizičku lock/game/reboot proveru izvršiti pre kupaca.

Za staru instaliranu verziju koja još nema upravljanu signed-update direktivu prvo lokalno instalirati odobrenu verziju ove faze, pa potvrditi canary. Postojeći identitet se čuva. OWNER/ADMIN na stranici stanice, u konfiguraciji, vidi instaliranu/dostupnu verziju i istoriju poslednjih 20 zahteva. Unesite razlog i početno odlaganje za jednu canary stanicu. Sledeće stanice odobravati posle njenog uspeha. Zahtev nosi samo odobrenu verziju i vreme, nikakvu komandu ili proizvoljan URL.

Service čuva direktivu iz potpisanog lease-a; zaštićeni updater proverava raspored, HTTPS/SHA/Authenticode/CMS i Windows build/protocol. Pre zamene Service traži serverski claim koji se transakciono nadmeće sa session start-om: aktivna plaćena sesija odbija instalaciju, a kratkotrajni INSTALLING claim blokira novog kupca. Failed/rolled-back zahtev se automatski ne vrti u petlji. Novi zahtev ili lokalni administrator pokreće naredni kontrolisani pokušaj. Posle isteka claim-a ostale postojeće lock/readiness provere i dalje važe.

Dashboard i lokalni `gmanagerctl.cmd update` koriste isti potpisani updater i serversku proveru zauzetosti stanice. Health neuspeh pokreće rollback, power-loss koristi postojeći journal/candidate/previous oporavak, identitet ostaje izvan binarnog direktorijuma. UI status posle neuspelog osvežavanja nije potvrda uspeha.


Ovo je centralni vodič za kod u [client/](../../client), [packaging skripte](../../client/packaging) i njihov operativni ugovor. Izvorni kod nije dokaz da postojeći ZIP odgovara checkout-u ili da je fizička stanica proverena. Komande ispod nisu izvršavane tokom pregleda dokumentacije. Za backend preduslove pogledajte [deployment](DEPLOYMENT.md), a za prihvatanje izdanja [pilot rollout](GAMING_CLIENT_PRODUCTION_ROLLOUT.md).

## Arhitektura i priprema za razvoj

Solution `client/GManager.Client.slnx` sadrži Domain, Protocol, Service, Shell i test projekat. Target je `net10.0-windows10.0.19041.0`; SDK je u [global.json](../../client/global.json). Production Service `GManagerClient` radi kao **LocalSystem**; WPF Shell i odobrene igre rade u sesiji izabranog standardnog Windows naloga. Named pipes proveravaju Windows identitete i odvajaju korisničke od elevated administratorskih operacija.

Za pripremu razvojnih izvršnih datoteka, na Windows-u sa .NET 10 SDK, iz korena:

```powershell
dotnet build client/GManager.Client.slnx -c Debug
```

Development launcher pri pokretanju dodatno priprema oba Debug projekta iz tekućeg checkout-a i proverava njihov `runtime-capabilities.json`.

Konfiguracija instalirane verzije je u ACL-zaštićenom `%ProgramData%\GManager\Client\client.json`; proizvoljni environment/CLI parametri je ne nadjačavaju. Development koristi `%LOCALAPPDATA%\GManager\Development`, zaseban pipe i DPAPI CurrentUser. Production identity koristi DPAPI LocalMachine i zaštićene ACL-ove. Backend BaseUrl je origin sa završnom `/`, npr. `https://gmanager.example/`; Protocol sam dodaje `api/v1/machine/...`, pa mu ne dodavati `/api/v1/`.

## Razvoj, izdavanje i instalacija

Komande ispod pokreću se iz CMD-a. Zamenite vrednosti servera, javnog policy ključa, key ID-a, subject-a i thumbprint-a stvarnim deployment vrednostima. Privatni Ed25519 ključ ostaje isključivo na backendu.

**Razvojni laptop - bez administratora**

Potrebni su .NET 10 SDK, Desktop Runtime i pripremljen lokalni backend. Launcher izvodi javni ključ iz lokalnog backend ključa i proverava konfiguraciju pre pokretanja procesa.

```cmd
cd /d C:\putanja\g-manager
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File "client\packaging\start-development.ps1" -BackendUrl "https://localhost:8443/"
```

Za lokalni backend dozvoljen je i loopback HTTP, npr. `http://localhost:8080/`. HTTPS zahteva važeći sertifikat. Skripta traži jednokratni token kada razvojni identitet još ne postoji, pokreće Service skriveno i Shell u običnom prozoru. Zatvaranje Shell-a zaustavlja razvojni Service.

Razvojni podaci su u `%LOCALAPPDATA%\GManager\Development`, zaštićeni DPAPI CurrentUser. Koristite zasebnu test stanicu i njen enrollment token iz postojećeg administratorskog interfejsa. Posle pripreme konfiguracije dozvoljeno je i ručno pokretanje oba EXE-a sa `--development`. Nema servisa, UAC zahteva, AppLocker/WDAC/Chrome/Registry/NTFS promena, Windows zaključavanja ili zatvaranja tuđih procesa. Istek zaključava samo Client prikaz. Razvojni Client ne šalje fizički LOCK_ACK. Instalirani produkcioni servis onemogućava razvojni režim i Service-a i Shell-a.

**Prvo izdanje i instalacija - administrator**

Isti installer i izvorni kod koriste se na Windows 10 i 11. Donji tehnički prag je build 14393 za Windows 10; verzija .NET 10, podržan servisni kanal, odgovarajuća ažuriranja, nativna arhitektura i prolazak svih fizičkih proba određuju podobnost konkretnog računara. Za Windows 11 početni build je 22000. Status svake ciljne kombinacije naveden je u [matrici](WINDOWS_CLIENT_ACCEPTANCE.md).

Na release računaru pripremite izdanje sa važećim code-signing sertifikatom, zatim objavite ZIP i metapodatke na konfigurisanom HTTPS serveru:

```cmd
powershell.exe -NoProfile -File "client\packaging\publish.ps1" -CertificateThumbprint "%SIGNING_THUMBPRINT%" -Version "1.0.0"
```

Ova komanda radi publish i potpisivanje kada je administrator kasnije eksplicitno pokrene. Privatni code-signing ključ se ne kopira u paket. Paket sadrži detached CMS potpis `release.p7s` nad kompletnim SHA-256 manifestom `release.json`, kao i Authenticode potpise skripti, EXE-a i sopstvenih DLL-ova. Runtime biblioteke su obuhvaćene potpisanim hash manifestom. Postojeći ZIP u repozitorijumu nije automatski osvežen promenom izvornog koda.

Raspakujte novo izdanje npr. u `C:\Deploy\GManager`. U povišenom CMD-u:

```cmd
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "C:\Deploy\GManager\GManager-Setup.ps1" -PackageDirectory "C:\Deploy\GManager" -BackendUrl "https://gmanager.lan/" -PlayerAccount "Igrac" -PolicySigningPublicKey "%POLICY_PUBLIC_KEY%" -PolicySigningKeyId "%POLICY_KEY_ID%" -SigningSubject "%SIGNING_SUBJECT%" -SigningThumbprint "%SIGNING_THUMBPRINT%"
```

Pri prvom AllSigned pokretanju proverite Windows prompt za očekivanog izdavača. Installer za pozadinske SYSTEM zadatke evidentira i registruje samo lokalno pinovanog izdavača u LocalMachine TrustedPublisher. Njegov sertifikacioni lanac mora važiti i za LocalMachine, ne samo za korisnički certificate store.

Za lokalni CA dodajte `-LocalCaCertificate "C:\Deploy\root-ca.cer" -ExpectedCaSha256 "%CA_SHA256%"`. Installer proverava CA i očekivani SHA-256 i zahteva da administrator ponovo unese isti fingerprint pre uvoza. TLS validacija se nikada ne isključuje. Ranije postojeći CA/TrustedPublisher unosi ostaju tuđi; uklanjaju se samo unosi čije dodavanje je ovaj installer evidentirao.

U Stations napravite/izaberite stanicu, uključite Client, dodelite postojeći profil aplikacija i generišite jednokratni INITIAL token kroz „Identitet klijenta”. Unesite token u skrivenom installer prompt-u; prenosi se kroz stdin, bez fajla ili argumenta komandne linije. Ponovna instalacija na isti server i Windows nalog zadržava postojeći DPAPI identitet. Promena servera/naloga zahteva plansku migraciju/rotaciju identiteta.

Iz raspakovanog potpisanog paketa pokrenite `GManager-Setup.cmd` iz zasebnog lokalnog administratorskog naloga. Nova instalacija koristi Basic i prolazi kroz enrollment bez AppLocker probe. Ponovna instalacija zadržava režim postojeće stanice i vlasništvo prethodno primenjene politike.

Instalacioni direktorijum je `%ProgramFiles%\GManager Client`, a zaštićeni podaci `%ProgramData%\GManager\Client`. Servis je automatski SYSTEM policy broker; igre pokreće Shell kao standardni korisnik, bez elevacije. Shell task se pokreće pri prijavi izabranog Windows naloga. Update se proverava svakih 15 minuta; recovery na boot-u i svakog minuta.

**Status i bezbedna dijagnostika - bez elevacije gde Windows politika dozvoljava**

```cmd
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" status
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" diagnostics
```

Zaštićeni nalog igrača nema opšti pristup CMD/PowerShell-u. Druge standardne Windows sesije mogu čitati bezbedan status. Lokalne promene kroz `gmanagerctl` zahtevaju povišen Windows administratorski token.

**Rezervno lokalno održavanje iz povišenog CMD-a**

```cmd
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" maintenance enable
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" maintenance enable -Minutes 30
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" maintenance disable
```

Podrazumevani istek je 15 minuta, maksimum 60. Client zaustavlja customer rad i odjavljuje Windows sesije samo izabranog igrača. Tokom održavanja ostaje zaključana player politika bez dozvoljenih igara, uključujući reboot i Service outage. Pravila targetuju player SID, pa zasebna administratorska sesija ostaje dostupna bez uklanjanja ograničenja. Igre instalirajte iz zasebne administratorske sesije. Održavanje ne ukida tuđe GPO/MDM/WDAC politike.

Ako je gaming sesija prekinuta održavanjem/recovery postupkom, njen ID ostaje lokalno blokiran, a status prijavljuje `SESSION_RECONCILIATION_REQUIRED`. Osoblje zatvara/usaglašava serverovu sesiju kroz postojeći autorizovani Gaming Sessions interfejs pre nastavka rada. Lokalni CLI ne menja naplatu, backend identitet ni poslovne podatke bez ovlašćenja. Najbolje je prethodno završiti gaming sesiju tim interfejsom.

Po isteku servis odmah vraća lokalno zaključano stanje; zaseban expiry task i recovery task ponavljaju povratak kada servis ne radi ili je računar bio ugašen. Standardni korisnik ne može pisati maintenance lease niti pozvati administratorski pipe bez povišenog tokena.

**Update, popravka i restart - administrator**

```cmd
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" update
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" repair
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" restart
```

Update zahteva server. Pri aktivnoj sesiji se odlaže; koristiti završenu sesiju ili lokalno autorizovano održavanje. Nema opcije za proizvoljan ZIP ili drugi server. HTTPS, SHA-256, potpisani file manifest i lokalni publisher/thumbprint pin proveravaju se pre zamene. Konfiguracija, DPAPI identitet, potpisani lease, command cursor i poslovno stanje ostaju u ProgramData. Binarni direktorijumi se menjaju kroz candidate/previous transakciju; neuspešan health signal vraća prethodne fajlove i konfiguraciju. Boot recovery nastavlja prekinut rollback. Repair/restart bez preuzimanja rade bez backenda; lokalni health razlikuje nedostupan backend od neispravne instalacije.

**Deinstalacija - administrator, server nije potreban**

```cmd
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" uninstall
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" uninstall -PurgeData
```

Uklanjaju se customer Shell/sesije, servis, svi G-Manager task-ovi, binarni direktorijumi i isključivo evidentirana G-Manager pravila/trust unosi. Default čuva lokalni identitet za ponovnu instalaciju. `-PurgeData` zahteva eksplicitno `OBRISI` i briše identitet, konfiguraciju i sesijsko stanje. Zaštićeni audit/policy journal i recovery alati ostaju kao trag oporavka. Backend stanica se ne briše. Ako rollback zapne, ostaje recovery task koji ponavlja završavanje deinstalacije.

**Emergency recovery - zaseban lokalni administrator, bez servera/Service-a**

Prijavite se zasebnim Windows administratorskim nalogom (po potrebi Ctrl+Alt+Del → promena korisnika). Recovery kopija nije u direktorijumu koji update menja:

```cmd
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "%ProgramData%\GManager\Client\recovery\gmanagerctl.ps1" maintenance enable -Recovery
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "%ProgramData%\GManager\Client\recovery\gmanagerctl.ps1" repair -Recovery
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "%ProgramData%\GManager\Client\recovery\gmanagerctl.ps1" maintenance disable
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "%ProgramData%\GManager\Client\recovery\gmanagerctl.ps1" uninstall
```

Audit: `management.jsonl`, `policy-events.jsonl`, `operational.jsonl`; transakcije: `deployment.json`, `policy-journal.json`, `uninstall.json`. Ne brišite journal pre završetka oporavka. Izmenjeno pravilo sa istim ownership GUID-em zaustavlja automatski rollback i traži razrešenje konflikta, bez brisanja administratorove izmene.

Za CSP se identifikator grupe i sadržaj pet kolekcija čuvaju u zaštićenom dnevniku. PowerShell provider čuva lokalnu početnu politiku, XML svojih pravila i režime kolekcija. Pre promene oba proveravaju vlasništvo. Nezavisne GPO i MDM restrikcije ostaju u vlasništvu njihovih administratora.

Windows može odbiti vraćanje zaštićenog AppIDSvc servisa na Manual preko SCM-a. Tada uninstall, posle uklanjanja sopstvenih pravila i provere ownership-a/konflikata, vraća samo originalne AppIDSvc startup vrednosti u Registry-ju za sledeći boot i prijavljuje potreban restart. Ne zaustavlja prisilno zaštićeni Windows servis. Ovo je vraćanje evidentiranog podešavanja, bez Registry fallback-a za AppLocker enforcement.

Legacy instalacije starih skripti, koje su već globalno menjale Chrome/NTFS/AppLocker bez originalnog journal-a, zahtevaju administratorsko vraćanje iz originalnog backup-a. Installer to prepoznaje i odbija nagađanje izgubljenih prethodnih podešavanja; sačuvajte `identity.dpapi`. Nova instalacija i njene naredne reinstalacije/rollback koriste trajni ownership journal.

Backend šema mora uključiti migraciju `V41__client_management_telemetry.sql`. Stations prikazuje poslednje prijavljeno stanje i označava offline podatke. Pravo `STATION_READ` proverava backend; lokalno održavanje nema udaljeni flag za isključivanje zaštite.

Offline repair proverava instalirani potpisani file manifest i, ako su fajlovi oštećeni, koristi samo kompletnu pouzdanu kopiju iz prethodne instalacije ili zaštićenog update cache-a. Ako takva kopija ne postoji, potreban je novi potpisani Setup paket; nijedan zamenski paket se ne konstruiše. Rotacija pinovanog signing sertifikata/lokalnog CA radi se deinstalacijom bez `-PurgeData`, pa instalacijom novog pouzdanog izdanja uz očuvan identitet.


## Setup i zaseban administratorski panel

Potpisani ZIP uključuje `GManager-Setup.cmd` i `GManager-Management.ps1`. Wizard prikazuje dobrodošlicu, proveru računara, povezivanje sa serverom, bezbednosnu potvrdu, povezivanje stanice, instalaciju i završnu proveru. Parametarski Setup ostaje podržan za postojeće deployment procedure.

Rezervni panel pokrenite iz povišene Windows administratorske sesije kada je potreban lokalni oporavak.

```cmd
"%ProgramFiles%\GManager Client\gmanagerctl.cmd" manage
```

Panel prikazuje verziju, Windows servis, poslednju potvrđenu backend vezu, postojanje enrollment identiteta, maintenance lease i update status. Dostupne su akcije Update, Restart, Exit, Enable/Disable Maintenance, Diagnostics i Uninstall. Panel odbija nalog igrača i ne koristi web OWNER/ADMIN ulogu kao Windows ovlašćenje. Sve promene izvršavaju postojeće lokalne CLI/pipe provere; korisnik ne može uneti proizvoljnu komandu ili zamenski update paket. Prozor ostaje otvoren dok traje operacija i prikazuje razumljiv rezultat.

`Exit Client` / `gmanagerctl.cmd exit` aktivira ograničeni maintenance lease, odjavljuje nalog igrača i zatvara Shell. Service ostaje aktivan u normalnom toku; expiry/recovery zadaci vraćaju zaštitu. Aktivnu gaming sesiju prethodno završite u autorizovanom web interfejsu. Prekinuta sesija ostaje blokirana za lokalni nastavak do usaglašavanja sa backendom.

Uninstall u panelu traži potvrdu i podrazumevano čuva identitet i konfiguraciju. Trajno brisanje zahteva poseban izbor, unos `OBRISI` i dodatni confirmation dialog. CLI `-PurgeData` zadržava interaktivnu potvrdu; panel prosleđuje `-PurgeConfirmation OBRISI` tek nakon lokalne eksplicitne potvrde. To nije kredencijal i ne zamenjuje obaveznu Windows administratorsku proveru.

Updater dodatno odbija promenu arhitekture u odnosu na instalirani potpisani manifest. Rollback prve instalacije vraća sopstvena Windows pravila pre uklanjanja recovery zadataka; neuspešan povratak zato ostaje ponovljiv.

Izvorne izmene ne ažuriraju raniji ZIP. Novo izdanje i dalje mora napraviti release administrator sa odobrenim code-signing sertifikatom preko `publish.ps1`. Instalaciju, AppLocker, restart stanice, update/rollback i deinstalaciju proveriti na namenskoj test stanici; razvojni računar nije korišćen za primenu tih Windows promena.

## Application policy i tri vrste signing materijala

1. Machine Ed25519 par nastaje na stanici; privatni ključ je u njenom DPAPI identity store-u, backend čuva javni ključ i key verziju.
2. Backend policy/lease Ed25519 par je zaseban: backend dobija Base64 PKCS#8 private key i key ID, Client samo odgovarajući Base64 X.509/SPKI public key i ID.
3. Windows code-signing sertifikat potpisuje paket, sopstvene izvršne fajlove i skripte; publisher/subject/thumbprint i CMS manifest čine distribucioni trust.

Ne kopirati nijedan private key u dokumentaciju ili Client paket. Backend nema automatski multi-key policy keyring: Client konfiguracija pin-uje jedan public key/key ID. Promenu planirati uz kompatibilnu Client konfiguraciju i proveru na stanici; machine identity overlap nije policy-signing key overlap.

Profil eksplicitno navodi `LAUNCHER`, `GAME` i `HELPER` izvršne fajlove. Dozvoljeni launcher ne dozvoljava automatski child igru. Svaka putanja mora biti apsolutna, imati publisher ili SHA-256 trust uslov, opcion minimum file version, i nalaziti se u direktorijumu koji nije upisiv neprivilegovanom korisniku. Dependency group povezuje launcher, igre i helpers; Shell šalje application code, a putanje/argumente Service uzima iz verifikovanog snapshot-a.

### Basic i opcioni Strict CSP

Basic koristi nadzor procesa, pravila potpisanog kataloga i postojeće zaključavanje, gašenje praćenih igara i odjavu naloga. Basic počinje u audit režimu. Zatvaranje pregledanih procesa ostaje iza postojećeg fizičkog prihvata za Basic. Dijagnostika razlikuje `BASIC_AUDIT`, `BASIC_ENFORCE` i potvrđenu AppLocker zaštitu. Postojeća instalacija sa aktivnim AppLocker dnevnikom zadržava raniji provider do administratorskog prelaska na Basic.

Strict nadograđuje Basic pravilima za EXE, DLL, Script, MSI i StoreApps u sopstvenoj CSP grupi. Potreban je samostalan Windows 10 klijent od build-a 14393 ili Windows 11, nativni Windows PowerShell 5.1, standardni lokalni igrač, aktivan odvojen lokalni recovery administrator, AppIDSvc, WMI, Task Scheduler i Event Log. LocalSystem proverava prisustvo potrebnih CIM klasa i svojstava, AppLocker dnevnike i sukobe sa postojećom politikom. Windows Home CSP podrška ostaje nepotvrđena dok konkretna konfiguracija ne prođe fizičku probu. [Microsoft AppLocker CSP](https://learn.microsoft.com/windows/client-management/mdm/applocker-csp)

#### Fizička proba i uključivanje

1. Na namenskoj fizičkoj stanici bez instaliranog G-Manager servisa, iz potpisanog raspakovanog paketa pokrenite izolovanu probu sa `-Collection EXE`. Prijavite standardnog igrača i odvojenog lokalnog administratora. Koristite iste naloge i isti paket za kasniju instalaciju. Za postojeći klijent prvo koristite podržanu deinstalaciju bez `-PurgeData` da biste zadržali identitet stanice. [Windows acceptance postupak](WINDOWS_CLIENT_ACCEPTANCE.md)

   ```powershell
   .\Test-CspCompatibility.ps1 -Collection EXE -PlayerAccount 'Igrac' -SigningThumbprint '<otisak izdavača>'
   ```

2. Proba prvo proverava izvršavanje bezazlene kopije `whoami.exe` pod oba naloga. Privremena CSP grupa mora zatim blokirati samo tu kopiju za SID igrača. Uspeh zahteva događaj AppLocker 8004 za isti SID, cilj i ID pravila, uspešno izvršavanje pod administratorom i vraćanje pristupa pod oba naloga posle uklanjanja grupe. Proverite `testPassed=true` i `rollback=true` u lokalnom `%ProgramData%\GManager\CspProbe\probe-result.json`. Ako se proba prekine, koristite potpisanu skriptu sa `-Rollback -SigningThumbprint '<otisak izdavača>'`.
3. Instalirajte Basic iz istog paketa. U planiranom prekidu rada, sa stanice bez aktivne plaćene sesije, iz istog lokalnog recovery naloga pokrenite `gmanagerctl.cmd strict enable`. Komanda odjavljuje igrača i proverava lokalni izveštaj, izdanje i build Windows-a, SID-ove, potpisnika i SHA-256 manifesta. SYSTEM zatim proverava svih pet produkcionih kolekcija, uključujući dozvoljeni pristup administratora. Režim se upisuje tek posle potvrđenog ishoda.
4. Posle uključivanja proverite `gmanagerctl.cmd diagnostics`, `strict-acceptance.json` i `enforcement-verification.json`. Na svakom prelazu servis proverava CSP kolekcije čitanjem i traži svež događaj 8004 za finalno pravilo igrača. CSP adapter upisuje samo kolekcije čiji se sadržaj promenio. Promena gaming sesije tipično menja samo EXE izuzetke. PowerShell `Get-AppLockerPolicy -Effective` koristi se za raniji GPO provider, dok se CSP verifikuje preko WMI stanja i stvarnog izvršavanja. [AppLocker događaji](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/using-event-viewer-with-applocker) i [ograničenja PowerShell komande](https://learn.microsoft.com/en-us/powershell/module/applocker/get-applockerpolicy)

#### Povratak na Basic

Iz zasebne lokalne Windows administratorske sesije, u planiranom prekidu rada, pokrenite `gmanagerctl.cmd strict disable`. Ova komanda radi i iz potpisanog `%ProgramData%\GManager\Client\recovery\gmanagerctl.ps1` ako servis ne može da se podigne. Komanda zaustavlja servis, odjavljuje igrača, usklađuje nedovršene WMI operacije i potvrđuje uklanjanje G-Manager pravila pre upisa Basic konfiguracije. Ako prijavi potreban restart radi vraćanja AppIDSvc, restartujte Windows i proverite svež `health.json`. Kod konflikta zadržite dnevnike, rešite konflikt iz recovery naloga i ponovite istu komandu. Posle promene Windows build-a ili revizije obavite novu kvalifikaciju pre ponovnog uključivanja Strict režima.

## Prekidi i oporavak

| Situacija | Implementirano ponašanje i operatorov postupak |
| --- | --- |
| Prekid interneta | Već autorizovana gaming sesija u istom procesu servisa i pod istim potvrđenim Shell-om može da radi po poslednjem potvrđenom lease-u do ranijeg od `graceEndsAt` i `sessionEndsAt`. Offline vreme se troši po postojećim pravilima. Prijava i usaglašavanje zahtevaju backend. |
| Istek lease-a | Servis vraća zaključanu politiku, zatvara praćene procese igre i odjavljuje Windows nalog igrača. Backend primenjuje postojeće `recovery` i LOCK ACK tokove. |
| Pad WPF Shell-a | Servis zaključava aktivnu sesiju vezanu za ugašeni Shell i odjavljuje igrača. Postojeći `GManagerClientShell` zadatak može ponovo da pokrene Shell u prijavljenom nalogu igrača. Posle odjave Shell se podiže pri narednoj Windows prijavi. |
| Prekid Named Pipes veze | Shell prikazuje zaključani ekran i ponavlja samo status upit uz pauzu do pet sekundi. Servis odbacuje nepotpun zahtev i zadržava listener za novu konekciju. Aktivni režim zahteva kontakt potvrđenog Shell-a u roku od 45 sekundi. Gubitak odgovora na korisničku akciju može ostaviti njen ishod nepoznatim. |
| Duplikat ili zakašnjela komanda | Cursor i pending ACK se čuvaju; već primenjena komanda se ne izvršava ponovo |
| Sequence gap | Ne preskakati cursor ručno; poll/reconnect mora doneti nedostajuću komandu |
| Istekla komanda | Backend je vraća sa `expired`; Client persistuje/ACK-uje sequence bez ponavljanja efekta i ne dozvoljava login pre potpisanog lease cursor-a |
| Pad ili restart servisa | SCM koristi postojeće restart akcije od 5, 15 i 60 sekundi. Postojeći zakazani recovery pokušava oporavak pri zastoju ili neuspešnom podizanju. Servis počinje u `LOCKED`, vraća Windows politiku za nalog igrača, zatvara prekinut pristup i podiže WMI praćenje sa inventarom postojećih procesa. |
| Restart Windows-a ili nestanak struje | Pri startu važi ista `LOCKED` procedura. Učitava se poslednji atomskim upisom završen zapis. Snapshot služi za postojeće usaglašavanje poslovne sesije. Pristup `ADMINISTRATIVE` zahteva novu autorizaciju, a lokalni maintenance lease se pri pokretanju servisa ukida. Započeta transakcija korisničkog profila vraća prethodne vrednosti kroz postojeći recovery zadatak kada je igrač odjavljen. |
| Oštećena ili nepotpuna lokalna evidencija | Servis odbacuje neispravan zapis, vraća zaključanu politiku i prijavljuje razlog u lokalnom auditu. Sveže stanje dolazi kroz potpisanu politiku, potpisani lease i redosled komandi sa backenda. Ako nedostaje potrebna istorija komandi, operater mora da usaglasi stanicu. |
| Neispravan potpis/ID/verzija | Fail closed; proveriti deployment ključa i pin-a, ne isključivati verifikaciju |
| Prekid update-a | Write-through journal i candidate/previous direktorijumi omogućavaju rollback; identity/config/recovery su izvan binarnog direktorijuma |
| Prekid uninstall-a | Recovery task ponavlja owned-policy restore i završavanje; ne brisati journal |

Gaming board „Ponovo pošalji force-lock” kreira novu ordered komandu, ali ne potvrđuje fizičko stanje. „Potvrdi fizički lock” koristiti samo posle stvarne provere da player desktop i procesi ne rade. Obe radnje imaju `station_reconciliation_audit` trag. Development nema fizičko sprovođenje ni fizički LOCK_ACK, pa njime ne sertifikovati produkcioni oporavak.

`snapshot.dpapi` čuva potpisani poslovni lease, prethodni lokalni status zaključavanja, trusted UTC floor, cursor i ACK stanje. Windows DPAPI u opsegu naloga servisa i ProgramData ACL štite zapis. Pri prvom pokretanju može se uvesti prethodni ACL-zaštićeni `snapshot.json` uz proveru potpisa, stanice i metapodataka. Stari fajl ostaje dostupan prethodnom izdanju pri rollback-u. Ako postoji neispravan `snapshot.dpapi`, servis odbacuje zapis bez učitavanja starog fajla. Nijedan lokalni snapshot samostalno ne obnavlja gaming ili administratorski pristup.

`health.json` odvojeno prikazuje poslovni lease, efektivni Windows režim i potvrdu zaključane politike. Sadrži PID i vreme pokretanja servisa, ishod recovery-ja, stanje IPC listenera, prijavu Shell-a i stanje WMI praćenja i inventara. Koristiti svež zapis odgovarajućeg PID-a. `operational.jsonl` i `management.jsonl` beleže oporavak, uključujući razliku između zahteva za start Shell-a i kontakta kada se podigne.

Setup, repair i updater iz ovog izdanja postavljaju SCM `failureflag`. Posle sledećeg pokretanja Windows-a restart akcije obuhvataju i servis koji SCM-u prijavi neuspešan izlaz. [Microsoft SCM dokumentacija](https://learn.microsoft.com/en-us/windows/win32/api/winsvc/ns-winsvc-service_failure_actions_flag)

Dok LocalSystem servis ne radi, Basic nadzor i zatvaranje procesa ne rade. Sačuvana AppLocker pravila zavise od aktivnog Windows enforcement-a i prethodno primenjene politike. WMI događaji mogu kasniti ili izostati, a inventar je naknadna provera. Zaglavljen Shell može zahtevati odjavu ili lokalni recovery. DPAPI štiti integritet zapisa u okviru Windows naloga, dok privilegovani korisnik ili vraćanje ranije slike diska mogu vratiti stariji važeći zapis. Fizički pristup disku, Safe Mode i boot van instaliranog Windows-a zahtevaju zasebnu zaštitu.

## Dashboard i lokalne preference

Shell prikazuje DashboardView samo za aktivnu, identifikovanu i neisteklu sesiju. MainWindow ostaje IPC granica: dashboard šalje application code ili logout, a Service ponavlja authorization/policy/lease proveru. Countdown koristi isti monotoni/server-offset izvor; lokalni prikaz ne produžava pravo na rad. Zakasneli status odgovor pokrenut pre korisničke akcije ne sme vratiti star ekran.

Dashboard koristi `Environment.MachineName`, ne potvrđeno backend ime/lokaciju stanice. Lokalni prikaz nema pouzdan početak/ukupno trajanje, stabilni customer ID ili image assets aplikacija; ne izmišlja vreme početka i ne prikazuje izveden procenat sesije. `ServerConnected` je opciona telemetry, ne authorization signal.

Preference su u `%LOCALAPPDATA%\GManager\Client\UiProfiles` ili development `UiProfiles`. Normalizovani login email se hash-uje radi izbora profila; bez opaženog login-a profil je session-scoped. Čuvaju se appearance/audio/notification podešavanja i approved application codes, ne email, lozinka, token, putanja aplikacije ili pravo na sesiju. Upisi su debounced/serialized/atomic; late load prethodne sesije se odbacuje, logout uklanja njen view state. Favorit ne može proširiti dozvoljenu listu.

Theme, neon intenzitet, density, countdown veličina, expiry alert i zvukovi su lokalni. Na manjoj širini grid smanjuje kolone i skroluje; ispod 1150 logical px desni panel se skriva, a detalji ostaju kroz Information. Produkcioni fullscreen/topmost/close ugovor pripada Shell-u, ne preference fajlu.

## Support i provera

Za ograničen support ZIP, iz elevated CMD-a gde Windows prava to zahtevaju:

```cmd
powershell.exe -NoProfile -ExecutionPolicy AllSigned -File "%ProgramFiles%\GManager Client\support-bundle.ps1" -Output "C:\Support\GManager-Support.zip"
```

Output roditeljski direktorijum mora postojati. Skripta uzima service state, verzije/hash-eve, event metapodatke i poslednje operational zapise; pregledati ZIP pre deljenja. Ne uključuje `identity.dpapi` niti sirove session snapshot-e. Ne slati private keys ili customer credentials.

Automatske .NET provere i ručna acceptance matrica su u [TESTING.md](../development/TESTING.md) i [rollout vodiču](GAMING_CLIENT_PRODUCTION_ROLLOUT.md). Stvarni AppLocker, NTFS, reboot, network/power loss i game/anti-cheat ponašanje ostaju proverljivi tek na namenskom hardveru.

**Enforcement dijagnostika i provere**

`windows-capabilities.json` beleži izdanje/build i dostupnost komponenti; `enforcement-verification.json` razlikuje stvarnu EXE/DLL/host probu od obavezne interaktivne acceptance provere. Dokaz je vezan za boot, OS build/revision, player SID i Client verziju. Service pri oporavku ponavlja fizičku probu; promene sesije proveravaju efektivnu politiku i koriste samo važeći dokaz. Health, heartbeat i LOCK_ACK ne potvrđuju enforcement kada provera nije uspešna. Neuspeh primene odjavljuje player sesije i zadržava retryable ownership journal.

AppLocker sastavlja listu tačnih DLL putanja iz zaštićenih direktorijuma pri primeni politike. Upisivi poddirektorijumi igara zaustavljaju primenu i zahtevaju administratorsku proveru ACL-ova. Repair uklanja stari `dll-paths.json` kako bi i stariji paket, ako se vrati iz lokalne kopije, ponovo proverio putanje.

Izolovani PowerShell testovi pokreću se i kroz .NET suite; proveravaju capability matricu, sva pravila, stvarni transakcioni kod uz mockovane Windows API-je, obe write-failure tačke, rollback, održavanje i health gate. Njihov prolaz ne predstavlja fizičku Home/Pro sertifikaciju. Konkretne preostale provere i rezultat lokalne read-only capability provere navedeni su u [acceptance dokumentu](WINDOWS_CLIENT_ACCEPTANCE.md).
