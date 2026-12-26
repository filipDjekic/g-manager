# Development seed

Seed se pokreće ručno nad lokalnim razvojnim MySQL-om, posle Flyway migracija V1–V57, uključujući Java migraciju V51. Potreban je aktivan OWNER sa BCrypt hash-om. PowerShell čita `INITIAL_OWNER_EMAIL` iz Compose konfiguracije, a podrazumevana adresa je `owner@elitegaming.com`. Ako je postojeći bootstrap nalog na drugoj adresi, prosledite `-OwnerEmail 'druga-adresa@example.test'`.

```powershell
powershell.exe -NoProfile -File .\scripts\seed-development.ps1
```

Novi demo korisnici dobijaju kopiju postojećeg hash-a bootstrap naloga. Pri ponovnom pokretanju postojeće lozinke ostaju važeće. Primeri demo naloga su `owner.demo@gmanager.test`, `admin.demo@gmanager.test`, `marko.employee@gmanager.test` i `kupac01@demo.gmanager.test`.

Za direktno izvršavanje SQL-a preko MySQL klijenta postavite `@gmanager_allow_dev_seed=1` i, kada je potrebno, `@gmanager_seed_owner_email` u istoj sesiji. Pokrenite skriptu u posebnoj konekciji bez otvorene transakcije. `CREATE PROCEDURE` i `DROP PROCEDURE` su odvojeni od transakcije nad podacima. Greška u proceduri aktivira `ROLLBACK` i vraća originalnu MySQL grešku. PowerShell potom uklanja pomoćnu proceduru kroz novu konekciju ako je klijent prekinuo obradu pre završnog `DROP PROCEDURE`. [SQL seed](../gm/src/main/resources/db/dev/seed_playground.sql)

Iz korena repozitorijuma, Bash komanda koristi podrazumevanu bootstrap adresu.

```bash
(printf 'SET @gmanager_allow_dev_seed = 1;\n'; cat gm/src/main/resources/db/dev/seed_playground.sql) \
  | docker compose exec -T mysql sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql --default-character-set=utf8mb4 -uroot gmanager'
```

## Podaci i ponovljeno izvršavanje

Seed upisuje 43 demo korisnika, 14 kataloških stavki, dve lokacije, tri zone, 16 resursa, 14 termina nedeljnog radnog vremena, dva izuzetka, 212 rezervacija (četiri iz ponavljajuće serije), 120 narudžbina i 180 stavki narudžbina. Uključuje i CRM, listu čekanja, odsustva, izveštaje, obaveštenja i podešavanja. Demo izuzeci pripadaju lokaciji Novi Beograd. Cena gaming vremena podešava se na 2,50 RSD po minutu kada nema podešene cene. Marko dobija dodelu za 12 demo gaming računara. Konfiguracija i enrollment klijenta ostaju zaseban korak.

Korisnici, katalog, lokacije, zone, stanice i CRM profili zadržavaju identitete. Tako ostaju postojeće reference iz sesija i gaming dodela, finansijskih evidencija, narudžbina, planova lokacija, stanica i klijentske telemetrije. Postojeće dodele i radno vreme lokacije zadržavaju svoje redove po poslovnom ključu, uključujući redove sa ranije generisanim UUID-ovima.

Ovo su dolazni strani ključevi u V57 za tabele iz kojih seed briše redove.

| Roditelj | Zavisne tabele | Postupak |
| --- | --- | --- |
| `waitlist_offers` | `waitlist_events` | Prvo događaji, zatim ponude. |
| `waitlist_entries` | `waitlist_events`, `waitlist_offers` | Prijava se briše posle njenih događaja i ponuda. Čišćenje zahteva determinističku demo prijavu i veze unutar demo skupa. |
| `station_administrative_access` | `station_commands`, `station_administrative_action` | Komande i akcije prethode završenom pristupu na demo stanici. Administrator i dodeljivač moraju biti demo OWNER ili ADMIN. |
| `notifications` | `notification_delivery_attempts` | Pokušaji dostave brišu se pre svog demo obaveštenja. |
| `orders` | `order_items` | Prvo determinističke demo stavke. Dodatna stavka blokira brisanje svoje narudžbine. |
| `reservations` | `waitlist_offers`, `gaming_sessions`, `gaming_station_assignments` | Demo ponude se čiste prve. Aplikativna ponuda, sesija ili dodela koja još upućuje na rezervaciju blokira brisanje. Time ostaju i posredne veze iz komandi, narudžbina i gaming finansijskih evidencija. |
| `reservation_recurrence_series` | `reservations` | Prvo rezervacije iz demo serije. |

Ako spoljašnja veza blokira brisanje, seed vraća fazu čišćenja i sporno MySQL ograničenje i poništava ceo upis. Primer je gaming sesija vezana za demo rezervaciju. Kolizija sa jedinstvenim ključem takođe prekida seed i čuva postojeći red.

## Regresioni test

Iz direktorijuma `gm` pokrenite fokusirani test na novom Testcontainers MySQL-u.

```powershell
.\mvnw.cmd -Pmysql-it test-compile failsafe:integration-test failsafe:verify "-Dit.test=DevelopmentSeedIT"
```
