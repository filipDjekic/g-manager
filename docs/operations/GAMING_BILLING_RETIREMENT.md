# Uklanjanje starog gaming billing sistema — V51

Aktuelne ispravke i izvršne provere za CI #146 opisane su u [izveštaju provere](CI_146_REMEDIATION.md). Raniji rezultati pre V51 nisu dokaz ispravnosti ove migracije.

## Aktivni sistem

Aktivni režim `TIME_BALANCE` koristi ručno primljenu gotovinsku uplatu za najmanje 30 celih minuta po verzionisanoj ceni u RSD. Backend dodeljuje oznaku `CASH` svakoj novoj uplati. Dodela računara i potvrđena prijava registrovanog korisnika pokreću korišćenje kupljenog vremena.

`GamingTimeService` zadržava postojeće zaključavanje korisnika, stanice, sesije i vremenskog računa, obračun u sekundama, jedinstvene izvore u ledger-u i granicu potpisanog lease-a. Ključ idempotentnosti dopune vezan je za minute i verziju cene. Nepotrošeno vreme nema rok.

## Uklonjeni backend delovi

- `GamingBillingService`: stari session account, dugovanja i novčani wallet saldo.
- `MeteredSessionRuntime` i `MeteredSessionTicker`: preostali adapteri starog imenovanja; pozivaoci koriste postojeći `GamingTimeService`, a periodično obračunavanje radi `GamingTimeTicker`.
- `GamingSessionTransitionPolicy` i test fiksnog početnog trajanja/produženja.
- Enum vrednosti `FIXED_DURATION` i `PREPAID_METERED`, kao i tarifni i novčani atributi aktivnog `GamingSession` modela i DTO odgovora.
- Guest machine prijava i njen UI/protokolski poziv. Aktivna sesija zahteva registrovani nalog.
- Operativni board više ne učitava novčani saldo niti dug po starim pravilima. Expiration worker koristi istu autoritativnu potrošnju vremena kao lease obnova.

Preostale granice trajanja u `GamingSessionProperties` koriste rezervacije; heartbeat/offline parametri služe zdravlju i enforcement-u stanice. Ne predstavljaju tarife niti kupovinu ograničene sesije.

## API

U ovoj izmeni uklonjeni su `GET /api/v1/gaming-billing/sessions/{id}` i `POST /api/v1/machine/guest-login`, kao i stari `report/packages` detalji. Nema preostalih kontrolera za tarife, quote, wallet top-up, kreditne korekcije, package sale, neposredni session start ili staro produženje sesije. Njihovi raniji endpointi ostaju nedostupni; nisu ponovo uvedeni.

Postojeće rute cene, time account-a, `time-grants`, dodela i završetka sesije zadržane su. `GET /gaming-billing/customers/{id}/time/historical-transactions` čita izdvojenu arhivu uz iste staff i resource scope provere kao istorija aktuelnih uplata. Finansijski izveštaj koristi `report/history` za arhivu; taj zbir ne ulazi u aktuelne prihode. Postojeći istorijski `TIME_REFUND` zapisi se čuvaju; nije uveden novi način povraćaja.

## Frontend

- `GamingWalletPanel` zamenjen je nazivom `GamingTimePanel`; prikazuje samo trajno vreme i ručnu dopunu. Profil klijenta i korisnička početna stranica koriste isti prikaz.
- `useGamingPurchase`, `PurchaseFields` i `gamingTimeApi` obračunavaju iznos u RSD i potvrđuju kupovinu slanjem minuta i verzije cene.
- `StationFinanceActions`, `GamingStationViews`, `GamingVisitList`, session tipovi i `gamingBillingApi`: uklonjeni wallet, tarifni i stari session-payment prikazi.
- `GamingPaymentHistory`: aktuelne uplate i zaseban izbor istorijske arhive.
- `GamingFinanceReport`: samo aktuelne ručne uplate/refundacije u tekućim tabelama; jasno odvojena istorijska evidencija.
- Uklonjeni stari testni API mockovi. Testovi panela preimenovani i prilagođeni novom zahtevu.

## Migracija i očuvanje podataka

Nova Java Flyway migracija je `gm/src/main/java/db/migration/V51__retire_legacy_gaming_billing.java`. Objavljeni SQL fajlovi V1–V50 nisu izmenjeni. Java migracija koristi JDBC da bi isti postupak bio dostupan MySQL-u i izolovanim H2 ugovornim testovima.

Pre prvog uklanjanja proverava aktivne stare sesije, usaglašenost vremenskog računa i ledger-a, granice starih paketa, već izvršenu V48/V50 konverziju i zavisnosti stranih ključeva. Nepodržane veze ili neusaglašeni podaci prekidaju migraciju jasnom porukom. Stari novac se nikada ne pretvara u minute.

| Izvor | Nezavisna istorijska kopija |
| --- | --- |
| `gaming_wallet_ledger` | `gaming_history_wallet_entries` |
| `gaming_time_packages` | `gaming_history_packages` |
| `gaming_tariffs` | `gaming_history_tariffs` |
| `gaming_charges` | `gaming_history_charges` |
| `gaming_business_policy` | `gaming_history_policy` |
| Stari redovi `gaming_sessions` | `gaming_history_sessions` |
| Stare finansijske operacije | `gaming_history_financial_operations` |

Kopije zadržavaju originalne identifikatore, tipove i nullability kolona, preciznost iznosa i mikrosekundi, snimke pravila i datume. Tabele se eksplicitno kreiraju iz JDBC metapodataka sa primarnim ključem pre unosa; CTAS nije dovoljan jer na H2 uklanja `NOT NULL` sa `id`. Generisane vrednosti sesija čuvaju se kao obične kolone. Pre uklanjanja izvora proveravaju se broj redova i null-safe jednakost svih kolona po originalnom ID-ju. Nemaju operativne strane ključeve ka korisnicima ili katalogu, pa kasnije poslovne promene ne brišu arhivu. Backend ne izlaže operacije pisanja u arhivske tabele.

Tek kada su sve kopije potpune, stare wallet/package/tariff/charge/policy tabele se uklanjaju. Cena i verzija prelaze u `gaming_time_price`. V51 izdvaja starije vrste finansijskih operacija. Ograničenja u `gaming_financial_operations` omogućavaju čuvanje ranijih `TIME_GRANT` i `TIME_REFUND` redova sa izvornim `CASH` ili `EXTERNAL_POS`. Backend upisuje nove uplate kao `CASH`.

Stari završeni session redovi ostaju pod istim ID-jem zbog veza sa komandama, audit-om i istorijom poseta. Dobijaju oznaku `HISTORICAL`, koja baznim ograničenjem ne može biti `ACTIVE`; izvorni režim i svi uklonjeni atributi sačuvani su u arhivi. Tarifne kolone, novčani obračun i `legacy_minutes` uklonjeni su iz operativne sesije. Default novih sesija je `TIME_BALANCE`.

`gaming_time_accounts` i `gaming_time_ledger` se ne prepisuju. V51 ne dodaje nijednu sekundu niti ponavlja V48/V50 konverzije. Audit, komande i potvrde zaključavanja se ne menjaju. Finansijski izveštaji ne sabiraju arhivirane operacije sa aktuelnim uplatama, niti knjiže migraciju vremena kao nov prihod.

## Windows Client kompatibilnost

Verzija potpisanog protokola ostaje v1. Ranije instalirani Client koji već podržava `TIME_BALANCE` može nastaviti da čita iste poruke. Backend izdaje samo taj aktivni režim; novi Client odbija stare/nepoznate aktivne režime i guest lease. `balance` i `chargedAmount` ostaju isključivo prazna v1 transportna polja, bez obračuna, prikaza i prava pristupa. Njihovo fizičko uklanjanje zahteva zasebnu promenu ugovora.

Nazivi kolona `billed_seconds`, `last_billed_at` i `metered_lease_until` ostali su jer ih koristi autoritativna potrošnja trajnog vremena. Nisu ostavljeni tarifni algoritmi. Lease potpis, monotoni sat, cursor, potvrda lokalnog zaključavanja i oporavak ostaju postojeći mehanizmi.

Reference na stare režime u nepromenjenim V1–V50 migracijama, arhiviranim ugovorima i negativnim regresionim testovima ostaju namerno. Nijedna ne omogućava kreiranje ili korišćenje nove sesije po starim pravilima. Raniji generisani API inventari i rezultati merenja su istorijski snimci, ne novi ugovor.

## Primena i kasnije provere

V51 koristi DDL koji na MySQL-u nije transakcion. Primenu raditi u održavanju: završiti stare aktivne sesije prethodnom podržanom verzijom, zaustaviti sve backend instance koje mogu pisati i imati konzistentnu rezervnu kopiju. Migracija namerno odbija aktivnu staru sesiju umesto da pretpostavi pravilo konverzije. Ako DDL prekine izvršavanje, ne pokretati slepi `repair`/ponavljanje; sačuvati arhive i utvrditi tačan korak, odnosno vratiti konzistentnu kopiju pre ponovnog pokušaja. Ne startovati stari backend na V51 šemi.

### Baze na kojima je V51 već uspešna

Ova Java migracija nasleđuje `BaseJavaMigration.getChecksum()` koji vraća `null`; ranija V51 takođe nije imala checksum. Ispravka ne uvodi checksum, ne menja naziv/verziju migracije i ne menja nijedan V1–V50 SQL fajl. Flyway validacija ostaje uključena. Za postojeći uspešan zapis `version=51, success=1` normalan `migrate` validira istoriju i ne izvršava V51 ponovo. Ne pokretati arhiviranje niti konverziju minuta ručno.

Uspešno napravljene ranije CTAS arhive ostaju čitljive i kompatibilne: imaju originalne podatke i PK, a dodatni `NOT NULL` atributi novih arhiva nisu uslov za njihovo čitanje. Nije potrebna nova migracija niti prepisivanje takve arhive. Posle standardne nadogradnje proveriti svih sedam arhiva, saldo naspram vremenskog ledger-a i restore u izolovanoj bazi.

Za bazu na V50 ili ranijoj verziji primenjuje se gore opisan offline postupak. Ako prethodni pokušaj ima neuspešan zapis V51 ili delimično napravljene arhive, to nije uspešno primenjena V51: zaustaviti nadogradnju, sačuvati stanje radi analize i vratiti proverenu konzistentnu kopiju u kontrolisanom recovery postupku. Ispravka ne briše delimične arhive, ne koristi `repair` i ne isključuje validaciju.

Restore alat bira finansijsku proveru prema stvarnoj obnovljenoj Flyway verziji: pre V51 proverava izvorne legacy tabele, a od V51 proverava `gaming_history_*` i odvojene aktuelne ručne uplate. Od V48 dodatno zahteva tabele trajnog vremena i usaglašen saldo/ledger. Nijedna od tih provera ne menja finansijske podatke.

Naknadno izvršiti:

- `GamingTimeMigrationTest` i `GamingTimeMigrationIT`: V47/V48/V49 → V50 → V51, nepromenjeni checksum-ovi, arhiva, bez duplih minuta i prekid za nerešene stare sesije.
- `GamingTimeIntegrationTest`, `GamingTimeMySqlIT` i `PilotGamingCenterIT` pokrivaju cene, gotovinske uplate, odbijanje drugih metoda, idempotentnost, ovlašćenja, konkurentne dopune i potrošnju, istek, odjavu, nastavak sledeće posete i finansijski izveštaj.
- Session, resource, reconciliation, performance i report regresije zbog uklonjenih DTO polja i novih ograničenja.
- `GamingTimePanel.test.tsx`, `e2e/gaming-time.spec.ts` i frontend regresije pokrivaju dopunu bez izbora metode, neizvestan odgovor, istorijske reference, profile i finansijski pregled.
- Client `TimeBalanceLeaseTests`, `SessionLeaseFailureTests`, `PilotRecoveryTests` i ostatak Client regresije; fizičko zaključavanje, odjava, mrežni prekid, restart i obnova na stvarnoj Windows stanici.
- Backend/frontend/Client build i ostale projektne kontrole: aktuelni izvršni rezultati i ograničenja su u [CI #146 izveštaju](CI_146_REMEDIATION.md).
