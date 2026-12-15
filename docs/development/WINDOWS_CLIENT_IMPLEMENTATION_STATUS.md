# Nastavak implementacije Windows klijenta

## Produkciona CSP proba na Windows 10 Home Core 19045.7943 x64

**Prethodni paket.** Korisnik potvrđuje uspešan build, automatizovane testove, paket i potpisivanje. Ručni `windows-enforcement.Tests.ps1` završio je kodom 0. **FAILED** — fizička proba pod SYSTEM završila je kodom 1 uz `Access is denied`. Dnevnik je ostao u `Prepared`, bez započetog upisa pravila. Uzrok odbijanja na računaru i ishod starog rollback-a su **NOT VERIFIED**. Uspešno čitanje pet WMI klasa nije dokaz enforcement-a.

**Popravke.** U `windows-enforcement.ps1` registracija koristi kvalifikovano ime potvrđeno iz SID-a, proverava registrovani S4U principal i zadržava trag neuspelog pokretanja pre uklanjanja zadatka. Proba proverava svoj watchdog. Rani Remove čisti sačuvani nonce. U `Test-CspCompatibility.ps1` i `client-management.ps1` SYSTEM izvršava Remove pod postojećim policy mutex-om, vezano za runId. Koordinator prikazuje napredak i čuva odvojenu dijagnostiku primene i oporavka. `AppLockerCspProvider.cs` prenosi WMI operaciju, klasu, tip izuzetka, HRESULT i eventualnu drugu grešku tokom vraćanja.

**NOT RUN** — build, publish i izmenjeni testovi `windows-enforcement.Tests.ps1`, `windows-policy-transaction.Tests.ps1` i `CspPolicyTests.cs` za ovu reviziju. **NOT VERIFIED** — stvarna primena i rollback na Windows 10/11 Home. Sledeći korak je proveriti i oporaviti prethodnu probu, zatim ponoviti faze A, C i D i sačuvati izveštaj za novi runId. [Ručni postupak](../operations/WINDOWS_CLIENT_MANUAL_RUNBOOK.md)

## Prethodna celina — ponovni pokušaj pokretanja servisa pri rollback-u ažuriranja

**IMPLEMENTED.** Oporavak je ranije zapisivao završnu fazu `RolledBack` pre pokretanja vraćenog servisa. Ako pokretanje ne uspe ili nestane napajanje u tom trenutku, sledeći poziv bi preskočio nezavršenu transakciju. Završni zapis sada sledi posle pokretanja prethodnog servisa i upisa lokalnog statusa. Dodata je izolovana regresija koja simulira neuspeh pokretanja posle vraćanja fajlova, proverava da je dnevnik otvoren i ponavlja oporavak.

Izmene ove celine su u `client/packaging/client-management.ps1` i `client/tests/windows-enforcement.Tests.ps1`. **PASSED (ručno, prema rezultatu korisnika)** — prošireni `windows-enforcement.Tests.ps1`, uključujući regresiju za ponovni pokušaj pokretanja servisa, završio je sa izlaznim kodom 0.

Prema trenutnoj evidenciji preostaju verifikacija izdanja i fizički prijem. **NOT RUN** — puni Release build i kompletna .NET suite za ovu reviziju. **NOT VERIFIED** — stvarno CSP sprovođenje, rollback i oporavak servisa na Windows 10 Home 19045. Sledeći korak je faza A, zatim faze B–H iz [hronološkog spiska komandi za jedan laptop](../operations/WINDOWS_CLIENT_MANUAL_RUNBOOK.md). Samostalni PowerShell ugovor iz faze A već je potvrđen za ovo stanje koda.

## Prethodna celina — nastavak izbora providera posle restarta

**IMPLEMENTED.** Prva instalacija koja je uklonila CSP pravila, ali zahteva restart radi vraćanja AppIDSvc, sada atomski čuva grupu, boot i prethodni startup režim. Ponovljeni Setup u istom boot-u staje. Posle restarta, ako je PowerShell provider dostupan, proverava startup servisa, vlasništvo i stvarno praznu CSP grupu pre pune nove enforcement probe. Aktivna instalacija i samostalna CSP proba zadržavaju prethodni izbor providera.

**PASSED (ručno, prema rezultatu korisnika).** `client/tests/windows-enforcement.Tests.ps1`, uključujući `windows-policy-transaction.Tests.ps1`, završio je sa izlaznim kodom 0 pre dodavanja regresije za restart servisa. Rezultat pripada izolovanom ugovoru za izbor providera. **NOT VERIFIED** — fizički prelaz između providera i samostalna CSP proba na Home 19045. [Postupak fizičkog prijema A–H](../operations/WINDOWS_CLIENT_MANUAL_RUNBOOK.md).

## Nastavak od 916f302, 15. decembar 2026.

Početno radno stablo bilo je čisto. Za ovaj nastavak dozvoljen je samo statički pregled. Raniji rezultati niže pripadaju prethodnim verzijama.

- **IMPLEMENTED** — Administratorski DTO ima zasebno OpenAPI ime. Machine filter čuva korisnika kojeg je prethodni JWT filter autentifikovao. Pravilo `MACHINE_PROTOCOL` i provere station ID-a, verzije i opoziva ostaju na serveru. Migracioni ugovor sada obuhvata 57 migracija, sedam posle V50, tabelu V56 i nullable kolone V57.
- Izmenjeni su `AdministrativeAccessService.java`, `MachineAuthenticationFilter.java`, `OpenApiContractIntegrationTest.java` i `GamingTimeMigrationContract.java`. Regresija 401/403 pokrivena je postojećim `GamingSessionIntegrationTest`.
- **NOT RUN** — Ciljani Maven testovi, uključujući migracioni ugovor na H2 i MySQL-u. Iz dostupnog sažetka nije moguće pripisati preostala ponavljanja grešaka drugim testovima. Potrebni su Surefire/Failsafe izveštaji.
- Sledeći korak je dovršavanje CSP transporta, provere i ponovnog pokretanja probe. Sve fizičke kombinacije ostaju **NOT VERIFIED**.

### WMI i samostalna proba

- **IMPLEMENTED** — Pet WMI klasa koristi mapiranje iz referentnog adaptera. Upis jednom kodira XML, čitanje prihvata sirov i kodiran oblik. Poređenje prihvata promenu redosleda pravila i putanja izuzetaka, uz proveru svih vrednosti i duplikata. `AppLockerCspProvider.cs` i `CspPolicyTests.cs`.
- **IMPLEMENTED** — `Test-CspCompatibility.ps1`, `windows-enforcement.ps1`, `apply-policy.ps1` i `client-management.ps1` povezuju SYSTEM zahtev sa tekućom probom. Za novi manifest priprema se novi zaštićeni staging, prethodna evidencija se arhivira, a nedovršen rollback ima prednost. Izveštaj razdvaja klase, upis, izvršavanje, uklanjanje, restart i razlog greške pri proveri ili vraćanju. Vraćanje upoređuje i otisak spoljnih politika i prethodno dozvoljeno pokretanje pod nalogom igrača.
- **NOT RUN** — CspPolicyTests i izolovani PowerShell ugovor. **NOT VERIFIED** — fizički WMI readback, događaji svih pet kolekcija, prvi/prekinuti/ponovljeni pokušaj i promena paketa. Posle izolovanih testova potrebne su faze B–D na izdvojenom sistemu.

### Sesije i oporavak

- **IMPLEMENTED** — `ClientRuntime.cs` i `ClientRuntime.Administrative.cs` pre fizičkog ACK-a zahtevaju i pregled preostalih procesa. Rok za desktop je raniji od dva potpisana roka. Neuspešno ili predugo otvaranje pokreće zaključavanje. `MainWindow.xaml.cs` sprečava minimiziranje zaključanog prikaza. `MainWindow.Administrative.cs` opisuje završetak pristupa pod istim nalogom.
- **IMPLEMENTED** — `GManager-Setup.ps1`, `gmanagerctl.ps1`, `client-management.ps1`, `update-client.ps1` i `uninstall-service.ps1` pokrivaju rad recovery zadatka na bateriji, nečitljiv health, prekinuto uklanjanje i očuvanje poverenja kad rollback instalacije zakaže. `publish.ps1` ima ispravljenu poruku pri detekciji privatnog ključa.
- Statički pregledani su i WindowsEnforcementProbe, Program, ClientWorker, AdministrativeManagement, AdministrativeWindowsSession, WindowsProcessOwner, StationPolicyEnforcer, postojeća putanja heartbeat → V57 → detalji stanice i produkcioni i razvojni IPC. **NOT RUN** — Client suite, SQL integracije i frontend testovi. **NOT VERIFIED** — gaming, narudžbine i obračun, administratorski desktop, offline oporavak i stvarna deinstalacija. Slede testovi i fizički prijem iz operativnog postupka.

## Polazno stanje 13. decembra 2026.

Sledeći odeljci su istorija ranijeg rada.

Osnova je commit `2929bd0` na grani `main`. Indeks je prazan. Radno stablo već sadrži CSP/WMI adapter i dnevnik u `AppLockerCspProvider.cs`, izbor providera i probe u `windows-enforcement.ps1`, izmene instalera, Shell-a i servisa, skriptu `Test-CspCompatibility.ps1` i izolovane testove. Ove izmene su osnova nastavka.

- **Završeno pre nastavka** — postoje potpisane dozvole, autorizacija administratorskih akcija, standardni nalog igrača i postojeći PowerShell provider.
- **Delimično** — životni ciklus sopstvene CSP grupe, izbor pod SYSTEM nalogom, verifikacija prelaza i radna površina. Treba proveriti stvarne WMI klase, operacije nad grupom, rešavanje konflikata i oporavak pri prekidu.
- **Preostalo** — dovršiti razvojnu administratorsku simulaciju i dijagnostiku od servisa do prikaza stanice, proveriti instalaciju i održavanje, ažurirati operativno uputstvo i matricu.
- **Dokazi** — rezultati iz ranijeg razgovora pripadaju drugačijem radnom stablu. Fizička kompatibilnost svih kombinacija je **NOT VERIFIED**. Na razvojnom računaru dozvoljene su provere čitanjem i izolovani testovi.
- **Sledeći korak** — proveriti mapiranje pet WMI kolekcija i vlasništvo nad njihovom roditeljskom grupom, zatim testirati povratak prethodnog stanja pri prekidu.

## CSP/WMI i izbor providera

Ispravljeno je ažuriranje WMI instance samo preko svojstva Policy. Novi zapis prenosi XML kolekcije, a oba ključa postavlja samo pri kreiranju. Dnevnik i poređenje pre promene ostaju obavezni. Lokalni Microsoft MOF sadrži pet traženih klasa i nema zasebnu WMI klasu za kreiranje grupe. Provider koristi nasumičan identifikator u ParentID i proverava rezultate čitanjem. Primena se zaustavlja pri konfliktu sa tuđom MDM politikom ili ako bi CSP mogao da proširi GPO pravila. Detektor proverava dodatne sistemske komande, dnevnike i nativnu arhitekturu procesa. Fajlovi su AppLockerCspProvider.cs i windows-enforcement.ps1. Izolovani testovi čekaju zbirno pokretanje. Stvarno kreiranje i brisanje grupe na svim izdanjima je NOT VERIFIED. Sledeće je ograničavanje privremenog pristupa skriptnoj probi.

## Bezbednost stvarne skriptne probe

Privremeni host nastaje sa NTFS pristupom samo za SYSTEM i administratore. Servis iz zaštićenog događaja Task Scheduler 129 proverava proces, vreme pokretanja, izvršni fajl, standardni SID i batch logon. Pravo čitanja i izvršavanja dobija samo SID te pojedinačne Windows prijave. Prekid ostavlja host nedostupnim interaktivnom nalogu. Fajlovi su WindowsEnforcementProbe.cs, Program.cs i windows-enforcement.ps1. Dnevnik TaskScheduler/Operational mora postojati. Ako je isključen, SYSTEM privremeno beleži i uključuje kanal za probu, pa vraća prvobitno stanje; oporavak čita isti dnevnik. Provera stvarnog događaja i ACL-a na VM je NOT VERIFIED. Sledeće su development simulacija i dijagnostika.

## Razvojna administratorska sesija

Isti Shell, prijava, potpisana dozvola i autorizacija operacija sada rade i za lokalnu razvojnu stanicu sa dozvoljene liste. Management akcije vraćaju simulirani rezultat. Stvarni desktop ostaje dostupan samo u produkciji. Zaseban završetak simulacije proverava stanicu, režim, identitet, lease i sekvencu, bez upisa fizičkog LOCK_ACK. Izmene obuhvataju ClientRuntime, ClientWorker, AdministrativeManagement, MachineProtocol i serverske AdministrativeAccess i MachineProtocolService. Testovi još nisu pokrenuti za ovu celinu. Sledeće je prenošenje dijagnostike kroz postojeći heartbeat.

## Dijagnostika od servisa do detalja stanice

Opcioni heartbeat podaci prolaze kroz postojeći machine protocol, StationHeartbeat, ClientStatePort i prikaz detalja stanice. Obuhvataju OS, izdanje, arhitekturu, build/reviziju, provider, rezultat kontrole, zadatak za oporavak i razlog nedostupnosti. Stariji zahtevi ostaju važeći. Jedina nova migracija je V57__station_windows_diagnostics.sql. Simulacija i privremeno otvoren desktop imaju zasebne vrednosti. Telem­etrija nema ovlašćenje da potvrdi fizički LOCK_ACK. Preostaju testovi integracije i fizička provera koja je NOT VERIFIED. Sledeće je proveriti bezbedan povratak iz desktopa, instalaciju i lifecycle.

## Povratak iz administratorskog desktopa

Pri redovnom završetku ista Windows prijava ostaje otvorena kada je prisutan originalni Shell, ponovo potvrđena zaključana politika, ugašeni nedozvoljeni procesi i proverena nezavisna WTS lista svih procesa tog SID-a. Promena trajnih postavki, nestanak Shell-a ili prekid servisa koristi put oporavka sa odjavom igrača. Promene ostaju sačuvane za lokalni pregled, a gaming je tada blokiran. Fajlovi su AdministrativeWindowsSession.cs, ClientRuntime.Administrative.cs, WindowsProcessOwner.cs i StationPolicyEnforcer.cs. Fizički desktop i prekid struje su NOT VERIFIED. Sledeći korak je proveriti installer, update i probe rollback.

## Installer i održavanje

Wizard prikazuje Windows mogućnosti pre povezivanja sa serverom. Setup pokreće stvarnu SYSTEM proveru i čita potvrđene kolekcije i provider pre trošenja enrollment tokena. VM alat validira vlasništvo pre uklanjanja grupe, ACL postojećeg paketa i rezultat vraćanja; zaključavanje serijalizuje rad sa deployment operacijama. Fajlovi su GManager-SetupWizard.ps1, GManager-Setup.ps1 i Test-CspCompatibility.ps1. Postojeći update/repair zadržavaju identitet i dnevnik, a neuspeh prvog instaliranja obnavlja politiku pre uklanjanja alata. Web build je prošao; dva serverska integraciona testa za produkcioni administrativni pristup su prošla. Test instalacije i potpisani paket su NOT VERIFIED. Sledeći korak je proširenje regresionih testova i operativne matrice.

## Autostart i integritet povratka

Pored registra i XML definicija korisničkih zadataka, proverava se sadržaj stvarnog Startup direktorijuma preko Windows Known Folder API-ja i SHA-256. Čitanje se izvršava pod tokenom standardnog naloga; preusmereni, preveliki ili nečitljivi sadržaj zahteva lokalni pregled. Fajlovi su AdministrativeWindowsSession.cs, Program.cs i windows-enforcement.ps1. Povratak posle gubitka sesije ostaje NOT VERIFIED na fizičkom sistemu. Slede testovi.

## Dokumentacija i matrica

Operativno uputstvo sada opisuje isti standardni Windows nalog, oba providera, ponašanje Home 19045 i izmenu dijagnostike. WINDOWS_CLIENT_ACCEPTANCE.md sadrži matricu po izdanju/arhitekturi, uslove za LTSC i x86, postupak za CSP VM, primenu i rollback, rizik automatskog restarta i zahtevane dokaze. Svaka fizički neispitana kombinacija je NOT VERIFIED. Preostale su poslednje automatske provere i prenošenje rezultata u ovaj dnevnik.

## Svež dokaz za LOCK_ACK i priprema sistemskog dnevnika

Izlazni fizički gaming i administrativni LOCK_ACK zahtevaju novu proveru zaključane politike. Lokalno ažuriranje se odbija i dok je administratorski pristup aktivan ili čeka prijavu. Test host koristi TokenLogonSid direktno iz Windows tokena. Isključen postojeći Task Scheduler Operational kanal može se privremeno uključiti preko EventLogConfiguration. Zaštićen zapis prethodi izmeni i omogućava vraćanje i nakon prekida. Verzija dokaza je 3. Novi test razvojne sesije, odbijanja fizičkog ACK-a i čuvanja Windows dijagnostike je prošao, kao i 33 ciljana Client testa pre poslednje promene. Slede provere poslednje promene, migracije i izdanja.
