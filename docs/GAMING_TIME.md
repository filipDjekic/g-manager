# Gaming vreme, naplata i sesije

Osnovni tok je **Dodaj vreme → Dodeli računar → Prijava korisnika → Trošenje vremena → Završetak sesije → Čuvanje preostalog vremena**. `TIME_BALANCE` je jedini aktivni režim.

## Podešavanje i naplata

OWNER/ADMIN prvo u Podešavanja → Gaming vreme postavlja cenu po minutu u RSD. Cena nema podrazumevanu vrednost. Bez podešene cene uplata nije dozvoljena.

Osoblje u profilu klijenta, ili preko dugmeta „Dodaj vreme“, unosi najmanje 30 celih minuta. Dozvoljeni su i 31, 45, 90 i drugi celi brojevi minuta. Prozor prikazuje raspoloživo vreme, iznos za plaćanje u RSD i novo stanje. Posle prijema gotovine na kasi radnik bira „Potvrdi uplatu“. Kupovina je dostupna sa aktivnom sesijom ili bez nje, kao i bez rezervacije i dodele računara.

Backend računa cenu kao `minuti × cena po minutu` koristeći decimalnu aritmetiku. JSON zahtev sadrži samo `minutes` i `priceVersion`. Dodatna polja se odbijaju sa `400`. Backend evidentira uplatu kao `CASH`. Promenjena cena zahteva pregled novog iznosa pre potvrde. Jedna transakcija upisuje uplatu, audit, stavku vremena i saldo. `Idempotency-Key` i trajno jedinstven izvor sprečavaju duplu dopunu. Pri ponavljanju zahteva pošaljite isti ključ, minute i verziju cene.

Istorija uplata je zaseban pregled za ovlašćeno osoblje. Zaposleni vidi finansijske stavke svojih dodeljenih resursa. Ranije finansijske operacije, uključujući ranije POS uplate i povraćaje, zadržavaju originalnu metodu i referencu u istoriji i izveštajima. Stari API-ji za tarife, pakete, novčane dopune, korekcije i neposredno pokretanje sesije uklonjeni su iz aktivnog API-ja.

## Dodela i igranje

Dodela vezuje slobodan računar za konkretnog registrovanog korisnika sa pozitivnim saldom. Ne kreira aktivnu gaming sesiju i ne troši vreme. Rok za prijavu je konfigurisan preko postojećeg `app.gaming-session.login-timeout-seconds` (podrazumevano 300 sekundi).

Samo dodeljeni korisnik može potvrditi prijavu lozinkom na toj stanici. Client proverava novi potpisani lease, konfiguraciju i redosled komandi pre pristupa Windows okruženju. Backend koristi postojeću gaming sesiju i evidenciju komandi. Jedinstvena ograničenja i zaključavanje korisnika/stanice/sesije sprečavaju istovremene sesije i dvostruki obračun.

Saldo se čuva u sekundama. Potrošnja teče samo tokom aktivne sesije, kumulativno u celim sekundama. Dopuna tokom igranja odmah povećava saldo i produžava dozvoljeni kraj, uz postojeća ograničenja rezervacija i radnog vremena.

Završetak preko Clienta, korisnikovog web naloga ili osoblja obračunava protekle sekunde, završava sesiju i šalje trajnu komandu zaključavanja. Preostalo vreme ostaje na nalogu bez kalendarskog isteka. Nova prijava zahteva novu dodelu.

## Windows Client i oporavak

Client izlaže stanja `LOCKED_FREE`, `ASSIGNED`, `ACTIVE` i prelazno `LOCKING` preko postojećeg lokalnog prikaza i health evidencije. Lokalno zaključavanje pri odjavi prethodi mrežnoj potvrdi, uključujući neuspešnu obnovu machine tokena.

Pri prekidu veze pristup traje najduže do isteka poslednjeg potpisanog lease-a; za saldo vremena nema dodatnog offline grace perioda. Backend obračunava najdalje do te granice. Posle restarta Client zatvara staru aktivaciju i usaglašava komande dok je lokalno zaključan. Stari lease ne može sam ponovo otključati računar.

Postojeće provere Windows politike, potpisa, fizičke potvrde zaključavanja i privatnosti profila ostaju obavezne. Završena stanica postaje raspoloživa za ponovnu dodelu tek kada su te provere zadovoljene. Development simulacija ne predstavlja fizičku potvrdu zaključavanja.

## Migracija

Originalni `V48` prenosi tada raspoložive minute i zatvara stari pristup. Njegov distribuirani SQL i checksum ostaju nepromenljivi. `V49` dodaje nepodešenu cenu i snimak cene/verzije uz nove uplate. `V50` dodaje isključivo minute iz istorijskih paketa koje originalni V48 nije preneo zbog roka isteka, uz jedinstveni izvor i bez ponovnog dodavanja već prenetog vremena.

Stari novčani saldi ostaju finansijska istorija; ne pretvaraju se proizvoljno u vreme. Aktuelni postupak, ograničenja nadogradnje i kontrola checksum-a opisani su u [Flyway oporavku](operations/FLYWAY_RECOVERY.md). Pri rollout-u koristite postojeće procedure za backup i usaglašeno zaustavljanje starih backend/Client verzija.

`V51__retire_legacy_gaming_billing` izdvaja istoriju u `gaming_history_*`, uklanja stare operativne tabele i tarifne kolone, a cenu prenosi u `gaming_time_price`. Završene stare sesije ostaju povezane sa audit-om i komandama kao neaktivni `HISTORICAL` zapisi. V51 ne menja saldo ili ledger i ne ponavlja prethodnu konverziju. Aktivne stare sesije i neusaglašene zavisnosti zaustavljaju nadogradnju. [Detalji arhive, kompatibilnosti i primene](operations/GAMING_BILLING_RETIREMENT.md).

Aktuelni finansijski zbir i izvoz čitaju samo ručne uplate/refundacije vremena. Istorijska arhiva ima zaseban prikaz i nije uključena u tekuće prihode. Novčana polja v1 lease poruke ostaju prazna radi kompatibilnosti; novi Client prihvata samo `TIME_BALANCE` aktivaciju registrovanog korisnika.

## Provere

`GamingTimeIntegrationTest` pokriva dopune, cene, uloge, idempotentnost, konkurentne operacije, dodelu, prijavu, preciznu potrošnju, dopunu tokom igranja, završetak, istek, granice rezervacija i restart. `GamingTimeMigrationTest` proverava nadogradnju postojeće baze na H2; `GamingTimeMigrationIT` i `GamingTimeMySqlIT` proveravaju MySQL preko Testcontainers. Client testovi proveravaju potpisanu aktivaciju, lokalno zaključavanje, prekid veze i oporavak. Fizičku AppLocker/Windows logoff proveru izvršite na instaliranoj gaming stanici.

Istorijski rezultati ranijih provera, pre izmene V51:

| Provera | Rezultat |
| --- | --- |
| Backend `verify` i MySQL regresija (komanda u Flyway izveštaju) | 289 testova i 23 MySQL integracione provere prošle; build, Checkstyle i coverage provera prošli |
| Frontend `npm run test` | 222 testa prošla |
| Frontend `npm run build`, `npm run lint` | Prošli |
| Windows Client `dotnet test` | 73 testa prošla |
| Windows Client Release build | Prošao, bez upozorenja i grešaka |
| Playwright: plaćanje za tri uloge i dodela računara | 8 provera prošlo na desktopu i mobilnom prikazu |
| Nadogradnja V47/V48/V49 → V50, saldi i ponovljena migracija | Pokrivena zajedničkim H2/MySQL testovima, uključujući minute sa starim rokom |

Rezultati naknadne MySQL/Flyway provere i oporavka postojeće baze nalaze se u [Flyway izveštaju](operations/FLYWAY_RECOVERY.md). Fizičko zaključavanje na instaliranoj gaming stanici nije provereno ovim automatizovanim testovima. Logovi provera nalaze se u lokalnom direktorijumu `artifacts/gaming-*`.

Ti istorijski rezultati ne potvrđuju V51. Aktuelne ispravke i izvršne rezultate backend, MySQL, frontend, browser i infrastrukturnih provera pratite u [CI #146 izveštaju](operations/CI_146_REMEDIATION.md). Postupak nadogradnje i kompatibilnost već uspešne V51 opisani su u [operativnom uputstvu](operations/GAMING_BILLING_RETIREMENT.md).
