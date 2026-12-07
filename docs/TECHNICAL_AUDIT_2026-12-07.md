# Tehnički audit G-Manager projekta — 7. decembar 2026.

## Nastavak čišćenja produkcionog koda

- **Nedostižne grane.** Proverena su oba poziva GamingOperationsWorkspace. Zaposleni na /dashboard i korisnici /gaming-sessions uvek dobijaju Radni ekran sa sažetkom rada. Uklonjen je prop workday i njegov neiskorišćeni podrazumevani režim. Kartice se koriste na dashboardu zaposlenih i ostaju. U detaljima stanice uklonjeno je prazno stanje jer oba poziva prosleđuju izabranu stanicu, kao i rezervni tekst koji se nalazio unutar već proverenog uslova za aktivnu sesiju.

- **Nedostižna grana u Windows klijentu.** `ClientRuntime` utvrđuje ID sesije za odjavu jednom i koristi ga pre i posle provere tokena. Uklonjena je druga provera prisutnosti ID-ja. Lokalno zaključavanje, verifikacija lease-a i ACK ostaju na istim mestima.
- **Mrtav i napušten kod.** Uklonjeni su `ResourceMenu.tsx` i stilovi prethodnog menija. `StationViews` koristi isti `ActionMenu` direktno, sa istim parametrima prikaza. Iz zajedničkog UI modula uklonjeni su nekorišćeni `AdvancedFilters` i `ListToolbar`, a iz klijentskih API modula nepozvani `gamingSessionApi.active/get`, `gamingTimeApi.assign` i `dashboardApi.summary` sa tipom `DashboardSummary`. Pretraga je uključila produkcione pozivaoce, testove i indirektne importe. HTTP endpointi i aktivni ugovori ostaju.
- **Backend.** `ResourceManagementService` koristi jedan poziv za projekciju filtera rezervacija umesto učitavanja entiteta, izdvajanja ID-jeva i ponovnog upita. `PhysicalResourceRepository` deli istu JPQL projekciju i spojeve sa upitom po ID-jevima. Ostaju isti ključevi sortiranja, javni DTO, transakcija i autorizacija. `bookingOptions` koristi već učitanu uslugu za pravila trajanja. Uklonjeni su nepozvani overload-i `bookingCandidates`, `bookingOptions` i `selectForBooking`, obe metode `isAvailableForBooking`, pomoćna `requireService` i nepozvani konstruktor `BookingResourceView` sa osam argumenata. Zadržan je konstruktor koji koristi JPQL.
- **Frontend.** Mapa povezuje dostupnost i metapodatke pomoću indeksa po ID-ju unutar zone, uz isti prioritet prvog pogotka. `DashboardPage` učitava Recharts preko postojećeg modula grafikona pri prikazu analitike, uz lokalni skeleton pri prvom učitavanju. Iz UI barrel-a uklonjen je nepozvani reexport funkcije `buttonClassName`, a interni tipovi u week modelu i UI navigaciji više nisu izvezeni. Veličina paketa nije merena u ovom nastavku.
- **Windows klijent.** `MainWindow` oslobađa `Process` objekat nakon pokretanja aplikacije. `MachineProtocolClient` vraća postojeće HTTP zadatke direktno u metodama bez dodatne obrade. Transport, format zahteva, otkazivanje i obrada odgovora ostaju u `Send`. Zadržano je ponašanje upisa kod enrolmenta, gde se pristupa svojstvu potpisnika.
- **Zavisnosti.** Uklonjen je direktni npm unos `postcss` iz manifesta i korena lock fajla. Zaključana verzija ostaje tranzitivno dostupna Vite-u. Uklonjen je NuGet `System.Management` iz projekta servisa. PowerShell reference su na `System.Management.Automation`, zaseban sklop. Za ostale Maven, npm, NuGet i Actions zavisnosti nije potvrđen bezbedan kandidat za uklanjanje.
- **Repozitorijum i stari sistemi.** Uklonjena su tri redundantna pravila iz `.gitignore`. Docker, CI, deployment i dokumentovani Flyway artefakti imaju aktivne ili istorijske potrošače. Aktivne kartice na dashboardu zaposlenih, prikazi kalendara, obrada naplate, notifikacije i poručivanje ostaju vezani za svoje ulazne tačke. Zasebni predlozi za arhivske tabele, V51 i proveru zastavice PWA_OFFLINE ostaju u odeljku o rizicima.
- **Stanje diff-a.** Kumulativno prema HEAD-u izmenjeno je 36 produkcionih fajlova i uklonjeno šest, uz **+137 / −289** linija koda i asseta. Četiri odvojena fajla manifesta i konfiguracije imaju **+1 / −75**. Nasleđeni diff testova obuhvata šest fajlova, bez novih izmena testova u ovom nastavku. Dokumentacija obuhvata dva ranije izmenjena vodiča i ovaj audit.
- **Sledeće.** Završnu validaciju vodi korisnik. Posebnu proveru zahtevaju JPQL projekcija na MySQL-u, odloženo učitavanje grafikona i Windows instalacioni paket nakon uklanjanja zavisnosti. Promene migratora, baze, autorizacije i mehanizama zaključavanja ostaju odvojeni zadaci. U ovom nastavku nisu pokretani buildovi, testovi, validacioni alati ni aplikacije.

## Evidencija rada

Početno stanje je lokalni `main` sa prethodno pripremljenom korisničkom izmenom u `settings.css`. Osnova poređenja je Git indeks. Inventar uključuje Java backend, SPA, Windows rešenje, migracije, ops, CI, skripte i arhivsku dokumentaciju.

- [x] Popis praćenih fajlova, početnih provera i tačaka ulaska.
- [x] Provera grafa relativnih uvoza iz `main.tsx`, ruta, lazy importa, testova, konfiguracija i dokumentacionih referenci.
- [x] Pregled Java importa, .NET resursa, migracija i načina pokretanja izolovanih testova.
- [x] Primena potvrđenih izmena i beleženje rezultata po modulu.
- [ ] Završne provere i razvrstavanje preostalih nalaza.

## Status faza i evidencija odluka

| Faza | Ishod |
| --- | --- |
| 1. Inventar | Pregledano stablo praćenih fajlova, 2 workflow-a, SPA ulaz, Java paketi, .NET rešenje i konfiguracije. Statička dostižnost služi za nalaženje kandidata. Potvrda uklanjanja zahteva i proveru potrošača. |
| 2. Mrtav kod | Uklonjeni su privatni, nedostižni web moduli, stilovi i nepotrebni Java importi. |
| 3. Prethodne implementacije | Uklonjena je zamenjena tabela resursa. Testovi aktivne stranice sada otvaraju resurs tastaturom na mapi. Stari parametar `view=list` ostaje ulazni slučaj za proveru kompatibilnosti. |
| 4. Backend | Uklonjeni su importi i paketna metoda Spring Data repozitorijuma. Proces skeniranja dokumenata koristi dve ograničene serije po 50 verzija. Provereni su pozivi radnika, testovi i odsustvo Spring Data REST ekspozicije. |
| 5. Web | Pregledani su produkcioni i testni uvozi, lazy rute, stilovi i korisnici deljenih komponenti. Ispravljene su tri početne lint greške i jedna nepotrebna direktiva. |
| 6. Windows | Shell i Service oslobađaju `WindowsIdentity` nakon čitanja SID-a ili provere uloge. Ovo je naročito bitno kod ponavljanih lokalnih IPC poziva. Provereni su životni ciklusi tajmera, pipe tokova i povezanih cancellation tokena. |
| 7. Zavisnosti | Iz npm devDependencies i lockfile-a uklonjeni su `tailwindcss` i `autoprefixer`. Nema registracije plugina, konfiguracije, uvoza ili poziva CLI-ja. Vite koristi React plugin i posebno grupisanje D3. Maven, NuGet i pinned Actions ostaju zbog runtime integracija, testova i release procesa. |
| 8. Baza | Inventar verzija V1–V55 uključuje Java V51. Provereni su seed, istorijski finansijski podaci, verzionisanje, načini primene migracija i testni izvori podataka. Dokumentovan je nesklad u produkcionom migratoru. |
| 9. Repo i DevOps | Ažuriran je spisak migracija i arhivska referenca. Među praćenim fajlovima nije nađen sadržaj direktorijuma node_modules, dist, target, bin, obj i playwright-report. Trinaest fajlova u artifacts/ sadrži istoriju provere Flyway-a i zadržano je kao evidencija. |
| 10. Održavanje | Uklonjeno je konstruisanje akcije „Detalji” koju je jedini potrošač odmah filtrirao. Otvaranje drawera ostaje na čvoru mape. Lint ispravke koriste lokalni filtriran niz i eksplicitne nazive React ref promenljivih. |
| 11. Validacija | Rezultati i ograničenja su evidentirani u odeljku za proveru. |

## Uklanjanja i dokaz upotrebe

Sledeće putanje su u privatnom frontend paketu, u direktorijumu `frontend/g-manager/src/`.

| Uklonjeni fajl | Sadržaj i razlog |
| --- | --- |
| resources/ResourceTable.tsx | Komponenta ResourceTable, lokalno filtriranje, sortiranje, straničenje, prikaz menija. Ruta ResourcesPage prikazuje ResourceFloorMap. Nijedan drugi produkcioni modul, dinamički uvoz ili registar ne učitava tabelu. |
| resources/ResourceTable.test.tsx | Izolovani testovi su neposredno konstruisali samo uklonjenu tabelu. Revizija integracionih testova čuva proveru dostupnosti, URL-a, tastature, dodela i dozvola na aktivnom putu. |
| api/documentApi.ts | Neizvezeni iz aplikacije HTTP omotač sa metodama list, upload, version, remove, restore i content. Jedine reference van modula bile su istorijski opisi. Serverski document API, preuzimanja i postojeći potrošači imaju odvojene ulazne tačke. |
| types/document.types.ts | AppDocument, DocumentVersion i ScanStatus koristio je samo uklonjeni omotač. |
| preferences/useReducedMotion.ts | Hook bez pozivalaca. Aktivna pravila prefers-reduced-motion nalaze se u CSS-u. |

## Preostali rizici i predlozi

- **HIGH — produkcione migracije.** Servis migrate iz ops/deploy/compose.yml postavlja FLYWAY_LOCATIONS na filesystem:/flyway/sql i montira samo direktorijum SQL migracija. V51 živi pod src/main/java/db/migration. Prolaz Maven testova na classpath-u ne potvrđuje primenu V51 iz te slike. Pre sledećeg prelaska sa starije šeme pripremiti migrator sa kompajliranom V51 i upravljačkim programom, potvrditi info/validate i kompletan prelaz V50→V55 na jednokratnoj kopiji, zatim uporediti istoriju i finansijske sume. Za postojeću bazu prvo utvrditi njeno stvarno stanje. Deployment zahteva odvojeno odobrenje i probu obnove.
- **HIGH — arhiva naplate i workflow tabele.** V48/V50 prenose vreme, V51 proverava ledger i arhivira stare tarife, pakete i finansijske operacije. Odsustvo SPA rute ne potvrđuje da se istorija ne čita kroz izveštaje ili spoljne alate. Preduslov za buduću promenu je popis potrošača, rokova čuvanja, FK-ova i povratne kopije. Audit ne predlaže konkretan DROP.
- **MEDIUM — performanse.** Prethodni nalazi o dvostrukom upitu u `reservationResources` i linearnom traženju metapodataka za svaki resurs rešeni su u ovom nastavku. Za preostale upite dostupnosti i velike lokacije potrebni su merenje na reprezentativnim podacima i poređenje planova izvršavanja pre menjanja opsega ili načina učitavanja.
- **MEDIUM — javni ugovori i bezbednost.** Potrošači izvan repozitorijuma nisu poznati. Feature flag PWA_OFFLINE je deo tipiziranog ugovora i testova. Ne zaključivati iz njega da je offline skladištenje isključeno. Proveriti stvarno ponašanje pre oslanjanja na zastavicu u operativnim ili sigurnosnim procedurama.
- **MEDIUM — Windows.** XAML događaji i binding, DI, rad servisnog naloga, policy, heartbeat i komande spadaju u posredne ulazne tačke. Unit testovi ne potvrđuju instalaciju, fizičko zaključavanje ili promenu naloga na upravljanoj stanici. Ovi scenariji pripadaju zasebnom pilotu.
- **LOW — razvojni seed.** Pretraga indikatora pogrešnog UTF-8 dekodiranja u seed_playground.sql nije našla znakove Ã, Ä ili �. V55 ograničava korekcije na poznate testne podatke. Stvarne korisničke vrednosti nisu analizirane.
- **Grane.** Lokalno je prisutan main i osam origin/dependabot grana za setup-java, dve CodeQL akcije, ArchUnit, Maven, CycloneDX, hookform/resolvers i MSW. Iz lokalnih referenci nije moguće utvrditi da li su odgovarajući PR-ovi otvoreni ili zamenjeni. Istorija nije menjana.

## Datoteke i obim izmene

- Izmenjen `client/src/GManager.Client.Service/ClientEnvironment.cs`
- Izmenjen `client/src/GManager.Client.Service/ClientWorker.cs`
- Izmenjen `client/src/GManager.Client.Shell/MainWindow.xaml.cs`
- Izmenjen `docs/archive/ux/UI_UX_SIMPLIFICATION_PLAN.md`
- Izmenjen `docs/reference/DATABASE.md`
- Izmenjen `frontend/g-manager/package-lock.json`
- Izmenjen `frontend/g-manager/package.json`
- Uklonjen `frontend/g-manager/public/icons.svg`
- Uklonjen `frontend/g-manager/src/api/documentApi.ts`
- Izmenjen `frontend/g-manager/src/pages/ResourcesPage.populated.test.tsx`
- Izmenjen `frontend/g-manager/src/pages/ResourcesPage.tsx`
- Uklonjen `frontend/g-manager/src/preferences/useReducedMotion.ts`
- Izmenjen `frontend/g-manager/src/reports/GamingFinanceReport.tsx`
- Izmenjen `frontend/g-manager/src/reservations/StaffReservationForm.tsx`
- Izmenjen `frontend/g-manager/src/reservations/useStaffBooking.ts`
- Izmenjen `frontend/g-manager/src/resources/ResourceDetails.tsx`
- Uklonjen `frontend/g-manager/src/resources/ResourceTable.test.tsx`
- Uklonjen `frontend/g-manager/src/resources/ResourceTable.tsx`
- Izmenjen `frontend/g-manager/src/resources/resources.css`
- Uklonjen `frontend/g-manager/src/types/document.types.ts`
- Izmenjen `gm/src/main/java/com/game_manager/gm/auth/AuthController.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/common/error/ApiErrorFactory.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/document/DocumentVersionRepository.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/idempotency/IdempotencyService.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/machine/MachineProtocolObservability.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/report/ReportGenerator.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/report/ReportService.java`
- Izmenjen `gm/src/main/java/com/game_manager/gm/resource/ReservationDurationPolicy.java`
- Izmenjen `gm/src/test/java/com/game_manager/gm/gamingsession/PilotGamingCenterIT.java`
- Dodat `docs/TECHNICAL_AUDIT_2026-12-07.md` (izveštaj i kontrolna lista).

Git diff prema indeksu za prethodno praćene fajlove: **+49 / −285**. Novi izveštaj se vodi zasebno jer nije dodat u indeks.

SVG sprite icons.svg sadržao je ikone za društvene mreže iz početnog šablona. Provereni su URL, identifikatori simbola, HTML, aplikacija i PWA resursi.

Popis Java koda obuhvata 36 kontrolera, 50 anotacija Entity, 27 zakazanih metoda i 16 anotacija Lock. Svaka eksplicitno imenovana JPA tabela ima odgovarajući CREATE TABLE u istoriji migracija. Nisu nađene identične kombinacije tipa, tabele i liste kolona među eksplicitnim CREATE INDEX naredbama. Ova provera ne obuhvata implicitne indekse FK-ova, selektivnost ili planove izvršavanja na stvarnim podacima.

## Nastavak nakon prekida

Pregledani su originalni zahtev, indeks, diff, logovi i završeni procesi. Na HEAD-u 18bb9d0 indeks je prazan, a prethodna izmena settings.css je u istoriji. Svih 29 praćenih putanja iz gornjeg inventara odgovara radnom stablu. Faze 1–10 imaju evidentirane nalaze i implementaciju. Otvoreni su ostaci starog testa koordinata i razvrstavanje rezultata iz faze 11. Prekid je nastupio posle pregleda naslednih metered testova, pre beleženja izlaza iz završnih procesa.

Početni Vitest: 207/223, završni pre nastavka: 208/218. Svih deset završnih neuspeha imalo je isto ime i u početnom izlazu. Pet manje izvršenih testova pripada uklonjenoj izolovanoj tabeli. Sva četiri integraciona testa popunjene mape prošla su u završnom skupu. Sledeća operacija je ažuriranje dve zastarele provere ručnih koordinata uz očuvanje provera sadržaja HTTP zahteva, zatim izdvojena validacija i poređenje nepotvrđenih nalaza.

- Završena dopuna faze 5 u `frontend/g-manager/src/resources/ResourceEditor.test.tsx`. Testovi za kreiranje i izmenu šalju dimenzije i rotaciju, proveravaju odsustvo X i Y iz zahteva i zadržavaju proveru verzije. Izdvojeni rezultat je 8/8.
- Završena početna provera kvaliteta backenda na sačuvanom izvršenju. Checkstyle je prijavio 0 prekršaja, a JaCoCo je zadovoljio konfigurisani prag. MySQL IT je završio sa 15 grešaka pri inicijalizaciji. Pri nastavku Docker CLI potvrđuje da named pipe dockerDesktopLinuxEngine nije dostupan.
- Dopuna faze 8 odnosi se na `gm/src/test/java/com/game_manager/gm/testsupport/GamingTimeMigrationContract.java`. U zajedničkom testu H2 i MySQL očekivani broj je ostao na V52 iako postoje V53–V55. Test sada zahteva tačno 55 primenjenih migracija pri instalaciji, pet posle V50 i nulu pri ponavljanju. Sledeća operacija je pokretanje tog ugovora na izolovanom H2, pa poređenje preostalih neuspeha.

## Završetak implementacije i predaja validacije

Poslednja instrukcija korisnika obustavlja pokretanje novih provera. U ovom nastavku pročitani su postojeći diff, relevantni testovi, komponente i sačuvani izlazi. Prekinuti patch je primenio izmene u critical-flows.spec.ts, ali nije dopunio ovaj izveštaj. Ovde se beleži stvarno stanje.

- Implementacija faza 1–10 završena je u obimu potvrđeno bezbednih nalaza. Rizični predlozi ostaju u prethodnom odeljku.
- Faza 11 je delimična i predaje se korisniku. Ranija tvrdnja u tabeli da su svi rezultati već evidentirani bila je preuranjena.
- `GamingTimeMigrationContract.java` je nakon izmene prošao svih 7 H2 testova. Izlaz je sačuvan u privremenoj kopiji modula, audit-resumed-migration.log. SQL i Java migracije ostaju identične prethodnoj istoriji.
- `ResourceEditor.test.tsx` je nakon prilagođavanja aktivnom editoru prošao svih 8 testova.
- `frontend/g-manager/e2e/critical-flows.spec.ts` sada otvara aktuelni kalendarski drawer i proverava uslugu i termin. Provera dodele računara koristi red postojeće tabele i zadržava provere statusa, sadržaja HTTP zahteva i idempotency ključa. Ova poslednja izmena čeka ručnu validaciju.
- Dopunjeni spisak izmenjenih fajlova uključuje tri prethodne putanje, pored ranije navedenih 29. Ukupni Git diff praćenih fajlova je **+67 / −294 u 32 fajla**, uz ovaj novi izveštaj izvan indeksa. Raniji broj ostaje istorijski podatak.

### Sačuvani rezultati pre poslednje instrukcije

| Provera | Rezultat |
| --- | --- |
| Web TypeScript, ESLint, production build i bundle budget | Prošli pre poslednjih izmena testova |
| Web coverage, početno | 207/223 testa, 9 neuspešnih fajlova; funkcije 64,32%, grane 68,58% |
| Web coverage, završno pre dopune testova | 208/218 testa, 7 neuspešnih fajlova; grane 69,67% uz prag 70%; funkcije 65,96% |
| Playwright, pre poslednjeg E2E patch-a | 82 prošla, 5 pala, 7 preskočeno; kalendar i dodela računara po dva pada, UI audit 1280×720 jedan pad |
| PWA | 1/1 prošao |
| .NET Release build i testovi | 0 upozorenja, 72/72 testa; DPAPI zahteva pristup Windows korisničkom profilu |
| Maven compile i testCompile | Prošli na privremenoj kopiji |
| Maven kompletni H2 testovi | 296/307, 11 neuspeha; pun verify zaustavljen u Surefire fazi |
| Checkstyle i JaCoCo, zasebno na sačuvanom izvršenju | 0 prekršaja, konfigurisani prag zadovoljen |
| MySQL Testcontainers | 15 inicijalizacionih grešaka; pri nastavku nedostupan Docker engine named pipe |
| CI ugovor | 11 obaveznih provera potvrđeno, 18 neispravnih konfiguracija odbijeno |
| CodeQL SARIF validator | 20/20 testova prošlo; ovo nije novo CodeQL skeniranje |
| Compose konfiguracija | Osnovna i produkciona konfiguracija prošle; izdvojeni check_compose.py prošao 3/3 pri ponavljanju uz pristup Docker konfiguraciji |

Preostali web neuspešni scenariji pre dopune odnosili su se na GamingTimePanel, CalendarPage.filters, DashboardPage, GamingSessionsPage, MyReservationsPage, ReportsPage i ResourceEditor. Svih deset imalo je isto ime u početnom izvršenju. Dva ResourceEditor slučaja potom su ispravljena i izdvojeno prošla. Iz rezultata različitih pokretanja ne izvodi se novi zbir uspešnih testova.

Osam backend padova GamingTimeIntegrationTest/MeteredGamingIntegrationTest zabeleženo je i pre čišćenja. Preostala tri pada odnosila su se na dostupnost resursa i dva zastarela migraciona broja. Dva migraciona očekivanja potom su ispravljena i ugovor je prošao. Poređenje preostalog slučaja dostupnosti sa početnom revizijom nema sačuvan konačan rezultat i ostaje nepotvrđeno. Produkciona poslovna logika i autorizacija zahtevaju odvojenu analizu uzroka pre promene.

MeteredGamingIntegrationTest i MeteredGamingMySqlIT ponavljaju nasleđene ugovore. Njihovo moguće objedinjavanje ostaje predlog zbog dokumentovanih komandi i odvojenih MySQL konteksta. Testovi aktivnih ugovora sačuvani su.

Početni i završni uporedivi bundle izveštaji beleže initialBytes **343376 → 343376**, largestRouteBytes **393517 → 393517**. Potvrđeno čišćenje nije smanjilo ove metrike. Brisanje public sprite-a menja skup statičkih fajlova, a ne te JS metrike.

Kompatibilnost je pokrivena prethodnim kompilacijama, testovima klijenta i očuvanim HTTP ugovorima. Potpuna zajednička runtime provera i MySQL migracioni put ostaju otvoreni. Najvažniji odloženi HIGH nalaz je produkcioni SQL migrator bez kompajlirane V51.

### Tačna sledeća operacija

Korisnik pokreće završne provere ispod, čuva rezultate i proverava preostale padove prema gornjem početnom stanju. Poslednje izmene E2E scenarija imaju prioritet. Docker engine treba da bude dostupan za mysql-it. Test profili koriste izolovane H2 i Testcontainers baze.

Iz korena repozitorijuma, PowerShell:

```powershell
Push-Location frontend/g-manager
npm.cmd run typecheck
npm.cmd run lint
npm.cmd run test:coverage
npm.cmd run build:budget
npm.cmd run ci:validate
npm.cmd run ci:validate:self-test
npm.cmd run test:e2e
npm.cmd run test:e2e:pwa
Pop-Location

Push-Location gm
.\mvnw.cmd verify
.\mvnw.cmd verify -Pmysql-it
Pop-Location

Push-Location client
dotnet build GManager.Client.slnx -c Release -warnaserror
dotnet test GManager.Client.slnx -c Release --no-build
Pop-Location

python -B -m unittest discover -s scripts -p test_check_codeql_sarif.py
python -B ops/deploy/tests/check_compose.py
docker compose config --quiet
docker compose -f ops/deploy/compose.yml -f ops/deploy/compose.tls.yml -f ops/deploy/compose.monitoring.yml config --no-interpolate --quiet
git diff --check
```

Ako Windows Maven wrapper ponovi prethodnu lokalnu grešku inicijalizacije, koristiti lokalni Maven 3.9.14 prema wrapper manifestu. Novi buildovi, testovi, analizatori, kontejneri i aplikacije nisu pokretani u ovom poslednjem nastavku.
