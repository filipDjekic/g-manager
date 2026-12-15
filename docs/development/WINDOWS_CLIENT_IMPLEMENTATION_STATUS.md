# Nastavak implementacije Windows klijenta

## Polazno stanje 13. decembra 2026.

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
