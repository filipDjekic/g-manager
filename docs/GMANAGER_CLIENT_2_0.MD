# **G-Manager Windows Client — plan implementacije pojednostavljenog sistema ograničenja**

**Preporučena arhitektura:** zadržati postojeći WPF klijent, .NET 10 servis pod `LocalSystem`, Named Pipes, potpisane politike i poslovnu logiku. Zameniti dinamičko upravljanje AppLocker politikama osnovnim sistemom koji kombinuje namenski Windows nalog, prilagođeni shell, nadzor procesa, Windows korisničke politike i kontrolisano pokretanje igara.

AppLocker postaje opcioni dodatni sloj, a ne preduslov za funkcionisanje klijenta.

**Ključna granica:** ovaj sistem može da spreči većinu uobičajenih pokušaja korišćenja računara van G-Manager okruženja, ali bez pouzdanog OS-level application allowlisting mehanizma ne može da garantuje da nijedan neodobren program neće biti izvršen.

## **1. Pretpostavke koje prvo moraju da se provere**

| Pretpostavka                            | Trenutno stanje                                                                                             | Neophodan prototip                                              |
| --------------------------------------- | ----------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| WPF kao Windows shell na Home izdanjima | Izvodljivo je eksperimentisati sa klasičnim shell podešavanjima, ali rezultat nije potvrđen                 | Zamena Explorer-a samo za namenski nalog, uz restart i oporavak |
| Privremeni povratak Explorer desktopa   | Pokretanje Explorer-a je moguće, ali potpun povratak taskbara i desktopa nije zagarantovan                  | Ulazak i izlazak iz admin režima bez odjavljivanja              |
| AppLocker enforcement na Home           | Microsoft dokumentuje sprovođenje politika na podržanim ažuriranim izdanjima; lokalni CSP put nije potvrđen | Direktno blokiranje test EXE-a i provera događaja               |
| Nadzor preko WMI/ETW                    | Postoje dokumentovani događaji pokretanja procesa                                                           | Izmeriti kašnjenje i izgubljene događaje                        |
| Zatvaranje svih procesa igre            | Job Objects pomažu, ali launcheri i anti-cheat mogu odstupati                                               | Steam/Epic/Riot testovi na fizičkom računaru                    |
| Keyboard hook                           | Koristan za obične prečice, ali nije sigurnosna granica                                                     | Test Win, Alt+Tab, Win+R, Ctrl+Alt+Del i pada hook-a            |

Microsoftov **Shell Launcher** nije podržan na Windows Home i Pro izdanjima kao namenska funkcija. Zato G-Manager ne treba da zavisi od njega. Za Home treba ispitati standardni Winlogon/custom-shell pristup, uz odvojenu konfiguraciju za korisnički i recovery nalog.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn+1



Microsoft takođe navodi da je izdanje Windows-a prestalo da bude ograničenje za AppLocker enforcement na odgovarajuće ažuriranim Windows 10/11 sistemima. Međutim, to **ne dokazuje** da konkretno postojeći G-Manager CSP/WMI mehanizam radi na Windows Home.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn+2



Nijedna od ovih funkcionalnosti nije ovde fizički testirana.

## **2. Ciljna arhitektura**

**G-Manager Backend**

Autorizacija • sesije • katalog igara • potpisane politike

HTTPS • offline cache

**GManager.Service — LocalSystem**

SessionCoordinator

PolicyManager

ProcessSupervisor

GameLaunchManager

RestrictionEnforcer

RecoveryManager

Named Pipes • autorizacija identiteta

**GManager.Client — WPF Shell**

Zaključani ekran

Katalog igara

Admin panel

**Windows operativni sistem**

Standardni nalog • Registry policies • Procesni događaji • Opcioni AppLocker

### **Windows servis**

Servis ostaje jedini autoritet za sprovođenje ograničenja. Odgovoran je za:

- Učitavanje i proveru potpisanih politika, lokalnog stanja i offline prava.
- Utvrđivanje režima rada i proveru dozvola za svaku promenu.
- Pokretanje dozvoljenih igara u interaktivnoj korisničkoj sesiji.
- Praćenje procesa, razlikovanje dozvoljenih i nedozvoljenih i kontrolisano gašenje.
- Održavanje korisničkih ograničenja i periodičnu proveru njihove ispravnosti.
- Oporavak nakon prekida rada klijenta, servisa ili računara.
- Čuvanje revizionih zapisa o administrativnom pristupu.

Servis ne sme da pokreće igre pod `LocalSystem` identitetom. Za interaktivno pokretanje koriste se token odgovarajuće korisničke sesije i Windows API, kao što su `WTSQueryUserToken` i `CreateProcessAsUser`.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn+1



### **WPF klijent**

Klijent je korisnički interfejs, a ne sigurnosni autoritet.

U režimu `LOCKED` prikazuje zaključan ekran i ne dozvoljava pokretanje igara. U režimu `GAMING` prikazuje postojeće sesijske informacije i odobreni katalog igara. U režimu `ADMINISTRATIVE` prikazuje postojeći administrativni interfejs i omogućava korišćenje Windows desktopa prema već postojećim dozvolama.

Klijent šalje zahteve servisu kroz Named Pipes, ali nijedna poruka `Unlock`, `LaunchGame`, `EnterAdmin` ili `ExitAdmin` ne sme biti prihvaćena samo zato što je stigla od klijenta. Servis proverava identitet povezane Windows sesije, stanje autorizacije i potpisana prava.

**Bitno:** trenutni dizajn sa namenskim standardnim Windows nalogom treba zadržati. Poslovni administrator G-Manager-a nije automatski lokalni Windows administrator.

## **3. Režimi rada**

**LOCKED**

Početno i sigurnosno stanje. Igre nisu dostupne. Nema Explorer desktopa.

Validna sesija / istek ili prekid sesije

**GAMING**

Aktivna odobrena sesija. Dozvoljene igre i potrebni pomoćni procesi.

Administrativna autorizacija / završetak

**ADMINISTRATIVE**

Privremeno omogućena administracija, Explorer i dozvoljeni sistemski alati.

Direktan prelaz `LOCKED → ADMINISTRATIVE` takođe treba da bude moguć nakon uspešne autorizacije zaposlenog sa odgovarajućim pravima.

| Događaj                         | Željeno ponašanje                                                           |
| ------------------------------- | --------------------------------------------------------------------------- |
| Uključivanje računara           | `LOCKED`                                                                    |
| Početak validne gaming sesije   | `GAMING`                                                                    |
| Istek vremena                   | Gašenje igara, zatim `LOCKED`                                               |
| Odobren administrativni pristup | `ADMINISTRATIVE`                                                            |
| Završetak administracije        | Zatvaranje administrativnog okruženja, zatim `LOCKED`                       |
| Pad WPF klijenta                | Servis zadržava kontrolu i ponovo pokreće shell                             |
| Pad servisa                     | Klijent zatvara mogućnost novih pokretanja; oporavak servisa vraća `LOCKED` |
| Restart ili nestanak struje     | Nakon pokretanja `LOCKED`, uz proveru prethodnog stanja                     |
| Gubitak interneta               | Važeća offline sesija nastavlja po postojećim pravilima                     |

### **Kritična odluka: šta se dešava sa aktivnom sesijom posle restarta?**

Potrebno je razdvojiti dva pojma:

- `OperationalMode`: trenutni nivo pristupa računaru.
- `BusinessSession`: poslovna gaming sesija i njeno preostalo vreme.

Posle restarta `OperationalMode` mora da bude `LOCKED`, čak i ako je poslovna sesija još validna.

Naknadna provera postojećih offline pravila može ponovo dozvoliti gaming režim. To ne sme automatski da zaobiđe već postojeću logiku G-Manager sesija.

### **Administrativni desktop**

Za prvu implementaciju preporučujem da G-Manager shell ostane aktivan, dok servis pokreće Explorer u istom interaktivnom nalogu.

Pri izlasku iz administracije servis vraća ograničenja i zatvara samo Explorer procese i druge procese koje je evidentirao kao deo administrativnog režima.

**Nije potvrđeno** da će na svim Windows 10/11 Home konfiguracijama pokretanje `explorer.exe` nakon alternativnog shell-a pouzdano kreirati kompletan desktop, taskbar i Start meni. Ovo mora biti izdvojeni prototip, a ne pretpostavka ugrađena duboko u aplikaciju.

Ako test ne uspe, rezervna varijanta je kontrolisano odjavljivanje i ponovno prijavljivanje u odgovarajući shell režim. To je manje praktično, ali predvidljivije od dinamičkog menjanja Winlogon podešavanja.

## **4. Kako prepoznati dozvoljene procese**

Najveća složenost ovog rešenja nije sam nadzor procesa, već **pouzdano utvrđivanje kom procesu se sme verovati**.

Nije dovoljno porediti samo naziv izvršne datoteke.

Predlažem tri odvojene kategorije.

| Kategorija        | Princip odlučivanja                                        |
| ----------------- | ---------------------------------------------------------- |
| Windows/system    | Sistemskim procesima ne pristupati kroz gaming enforcement |
| G-Manager trusted | Potpisani servis, klijent i neophodne komponente           |
| Game ecosystem    | Odobreni launcheri, igre i identifikovani pomoćni procesi  |

Za svaku novu instancu procesa potrebno je prikupiti:

- PID i vreme kreiranja, kao jedinstveni identitet instance.
- Parent PID i identitet roditeljske instance.
- Session ID i korisnički SID.
- Putanju do izvršne datoteke.
- Proveru potpisa/publisher-a kada je pravilo zahteva.
- Informaciju o tome da li proces pripada odobrenom pokretanju igre.
- Pravilo na osnovu kojeg je proces dozvoljen.

### **Igre, launcheri i anti-cheat**

Dozvoljeni katalog treba proširiti manifestom procesa po igri, bez promene postojeće poslovne logike kataloga.

Primer:

```
{
  "gameId": "example-game",
  "launcher": {
    "path": "C:\\Games\\Launcher\\launcher.exe",
    "publisher": "Verified Publisher"
  },
  "allowedExecutables": [
    {
      "path": "C:\\Games\\Example\\game.exe",
      "sha256": "EXPECTED_HASH"
    },
    {
      "path": "C:\\Games\\Example\\helper.exe",
      "publisher": "Verified Publisher"
    }
  ],
  "requiresAntiCheat": true
}
```

Vrednosti su ilustrativne.

Stvarni manifest treba da podrži pravila za promene verzija i automatska ažuriranja igara. Potpis publisher-a proverava se kriptografski, a ne čitanjem proizvoljnog stringa iz metapodataka datoteke.

**Ne treba automatski dozvoliti svakom potomku odobrenog launcher-a da radi neograničeno.** Kompromitovani launcher ili igra mogli bi da pokrenu `cmd.exe`, PowerShell ili proizvoljan program.

Zato je potrebno kombinovati poreklo pokretanja i dozvoljeni identitet izvršne datoteke.

### **Zaštita sistemskih procesa**

Proces se ne sme gasiti ako pripada zaštićenoj sistemskoj kategoriji. To uključuje procese kritične za Windows, procese izvan kontrolisanog korisničkog konteksta i procese čiji identitet nije moguće bezbedno utvrditi.

Nije bezbedno koristiti samo `C:\Windows` kao univerzalnu dozvolu. Zlonamerni ili neočekivani proces može se nalaziti na legitimnoj putanji, a korisnički proces može imati naziv identičan sistemskom.

Predloženi algoritam:

1. Proveriti Windows sesiju i korisnički identitet.
2. Utvrditi da li proces spada u sistemsku ili zaštićenu kategoriju.
3. Proveriti identitet izvršne datoteke i važeći manifest.
4. Proveriti vezu sa konkretnom odobrenom gaming sesijom.
5. Ukoliko proces nije dozvoljen, primeniti politiku zaustavljanja.
6. Ako identitet nije pouzdan ili je proces sistemski osetljiv, ne gasiti ga automatski; evidentirati događaj.

Ovaj poslednji korak je namerni kompromis: izbegava kvar sistema, ali znači da osnovna varijanta nije strogi preventivni allowlisting.

### **Job Objects**

Za igre koje G-Manager neposredno pokreće koristiti Windows Job Objects kako bi servis mogao da prati i zaustavi grupu procesa.

Microsoft dokumentuje i ograničenja: određeni potomci mogu da napuste Job Object, a pojedini launcheri stvaraju procese preko drugih mehanizama.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn



Zato Job Objects treba kombinovati sa procesnim događajima i kontrolnim proverama.

## **5. IRestrictionEnforcer i osnovni C# dizajn**

Najvažnije je da se sprovođenje ograničenja odvoji od poslovne logike.

```
public enum StationMode
{
    Locked,
    Gaming,
    Administrative
}

public interface IRestrictionEnforcer
{
    Task ApplyAsync(
        StationMode mode,
        CancellationToken ct);

    Task ReconcileAsync(
        CancellationToken ct);

    Task<RestrictionHealth> GetHealthAsync(
        CancellationToken ct);
}

public sealed record RestrictionHealth(
    bool ShellHealthy,
    bool ProcessMonitorHealthy,
    bool UserPoliciesHealthy,
    bool StrictEnforcementActive);
```

Dve implementacije:

```
public sealed class BasicRestrictionEnforcer
    : IRestrictionEnforcer
{
    // ProcessSupervisor
    // Windows user policies
    // Shell and recovery supervision
}

public sealed class StrictRestrictionEnforcer
    : IRestrictionEnforcer
{
    // BasicRestrictionEnforcer
    // Verified AppLocker CSP enforcement
}
```

Ovo je struktura, a ne kompletan izvršiv kod. Konkretna implementacija zavisi od postojećih G-Manager interfejsa i lifecycle-a.

### **Primer nadzora preko WMI**

Za prvi prototip WMI je jednostavniji od kompletnog ETW consumer-a.

```
using System.Management;

public sealed class ProcessEventMonitor : IDisposable
{
    private readonly ManagementEventWatcher _watcher;

    public event Action<int, int>? ProcessStarted;

    public ProcessEventMonitor()
    {
        _watcher = new ManagementEventWatcher(
            new WqlEventQuery(
                "SELECT * FROM Win32_ProcessStartTrace"));

        _watcher.EventArrived += (_, e) =>
        {
            int pid = Convert.ToInt32(
                e.NewEvent["ProcessID"]);

            int parentPid = Convert.ToInt32(
                e.NewEvent["ParentProcessID"]);

            ProcessStarted?.Invoke(pid, parentPid);
        };
    }

    public void Start() => _watcher.Start();

    public void Dispose() => _watcher.Dispose();
}
```

Ovaj kod samo prima događaje. Ne sprovodi bezbednu klasifikaciju, ne proverava PID reuse i ne gasi procese. Za .NET 10 potreban je odgovarajući `System.Management` paket i Windows target framework.

WMI `Win32_ProcessStartTrace` dokumentovano prijavljuje pokretanje novog procesa.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn



**Produkcijska implementacija:**

- Event callback samo prosleđuje podatke u bounded queue.
- Jedan ili ograničen broj worker-a obrađuje događaje.
- Proces se identifikuje preko PID-a i vremena kreiranja.
- Potpisi i hash vrednosti se keširaju uz proveru promene datoteke.
- Kontrolna provera periodično upoređuje stvarno i očekivano stanje.
- Pre svakog gašenja ponovo se proverava identitet instance.

Početna vrednost kontrolne provere može biti 30 sekundi, ali je potrebno izmeriti stvarnu cenu i pouzdanost.

WMI nije garantovana preventivna blokada. Proces može da izvrši instrukcije pre nego što stigne događaj i pre nego što ga servis zaustavi.

### **Primer bezbednijeg kriterijuma za zaustavljanje**

```
public static bool MayTerminate(
    ProcessIdentity process,
    EnforcementContext context)
{
    if (process.SessionId != context.CustomerSessionId)
        return false;

    if (process.IsProtectedOrSystem)
        return false;

    if (process.UserSid != context.CustomerSid)
        return false;

    if (process.IsTrustedGManagerComponent)
        return false;

    return process.IdentityVerified
        && !context.IsAllowed(process);
}
```

`ProcessIdentity` i `EnforcementContext` predstavljaju predložene domenske tipove, ne postojeće klase za koje je potvrđeno da se već nalaze u repozitorijumu.

Pre stvarnog `TerminateProcess` poziva moraju ponovo da se potvrde PID, vreme kreiranja i izvršna datoteka.

### **Primer korisničkih Windows politika**

```
using Microsoft.Win32;

public static void ApplyUserRestrictions()
{
    using var system = Registry.CurrentUser.CreateSubKey(
        @"Software\Microsoft\Windows\CurrentVersion\Policies\System");

    system?.SetValue(
        "DisableTaskMgr", 1, RegistryValueKind.DWord);

    system?.SetValue(
        "DisableRegistryTools", 1, RegistryValueKind.DWord);

    using var windows = Registry.CurrentUser.CreateSubKey(
        @"Software\Policies\Microsoft\Windows\System");

    windows?.SetValue(
        "DisableCMD", 1, RegistryValueKind.DWord);
}
```

Ovaj primer radi nad **HKCU nalogom procesa koji ga izvršava**. Ako se izvrši u LocalSystem servisu, neće automatski promeniti HKCU gaming naloga. Servis mora ciljano da pristupi profilu korisnika, odnosno njegovom SID-u, ili da koristi kontrolisani korisnički helper.

Registry vrednosti odgovaraju dokumentovanim Windows politikama.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn+1



Ove politike nisu zamena za application allowlisting. Ne blokiraju sve alternative za izvršavanje koda.

## **6. Keyboard hook i shell zaštita**

Keyboard hook mora biti u procesu interaktivne Windows sesije, ne u servisu u Session 0.

Koristiti `WH_KEYBOARD_LL` samo za ograničen skup prečica koje zaista treba presresti.

Ne pokušavati da se presretne `Ctrl+Alt+Del`, jer je to Windows Secure Attention Sequence i nije dostupna običnom korisničkom hook-u. Isto tako, hook ne može pouzdano da kontroliše sve sistemske ekrane i privilegovane površine.

Microsoft navodi da Windows može tiho ukloniti low-level keyboard hook ako callback prekorači dozvoljeno vreme.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn



Zato:

- Hook callback ne radi I/O, mrežne pozive ili skupe provere.
- Klijent proverava zdravlje hook-a.
- Hook se ponovo registruje ako je izgubljen.
- Sistem ne zavisi od hook-a kao jedine zaštite.
- Accessibility prečice i korisnički scenariji proveravaju se zasebno.

WPF prozor u `LOCKED` režimu treba da pokriva ekran, ali fullscreen prozor sam po sebi nije sigurnosna granica.

## **7. Offline rad, restart i oporavak**

Za režime i ograničenja preporučujem lokalnu evidenciju minimalnog stanja:

```
{
  "schemaVersion": 1,
  "desiredMode": "Locked",
  "lastStableMode": "Gaming",
  "generation": 42,
  "policyVersion": 18,
  "updatedAtUtc": "2026-12-23T00:00:00Z"
}
```

Ovo nije predlog zamene postojeće sesijske evidencije, već lokalni kontrolni zapis čije poreklo i integritet servis proverava.

Pri pokretanju servisa:

1. Učitaj poslednju validnu potpisanu politiku.
2. Postavi efektivni režim na `LOCKED`.
3. Primeni korisnička ograničenja.
4. Pokreni nadzor procesa.
5. Proveri i zatvori prethodno evidentirane gaming procese, bez gašenja sistemskih procesa.
6. Proveri interaktivnu korisničku sesiju.
7. Obezbedi pokretanje WPF shell-a.
8. Tek nakon toga proveri mogućnost nastavka poslovne sesije.

Za administrativni pristup ne čuvati trajno pravo na neograničeni desktop. Posle restarta ili pada potrebna je ponovna autorizacija.

**Ograničenje:** servis koji je prestao da radi ne može da spreči nove procese. Windows servisna recovery konfiguracija i watchdog smanjuju trajanje prekida, ali ne eliminišu taj period. Zato tvrdnja „svaki pad automatski ostavlja računar bez mogućnosti zaobilaženja“ nije opravdana za osnovnu varijantu.

## **8. Opcioni strogi režim — AppLocker CSP**

Strogi enforcer treba uključiti samo ako fizički test potvrdi odgovarajuće sprovođenje pravila.

Predloženi uslovi uključivanja:

1. OS verzija i potrebna ažuriranja su podržani.
2. AppLocker pravila su uspešno primenjena.
3. Potrebni servisi i komponente rade.
4. Test neodobrenog EXE-a je blokiran pre izvršavanja.
5. Windows Event Log potvrđuje blokiranje.
6. Test dozvoljenih igara, launcher-a i anti-cheat komponenti prolazi.
7. Recovery mehanizam ostaje funkcionalan.

AppLocker događaj **8004** označava blokiranu EXE/DLL datoteku.&#x20;

[image](https://www.google.com/s2/favicons?domain=https://learn.microsoft.com\&sz=32)

Microsoft Learn



Ako bilo koji uslov ne prođe, konfiguracija se označava kao `Basic`, bez predstavljanja da ima strogi enforcement.

Posebno treba izbeći dinamičko prepisivanje kompletne AppLocker politike pri svakoj promeni sesije. To povećava broj rizičnih operacija i može izazvati blokiranje neophodnih komponenti.

Bolji dizajn je relativno stabilna, proverena AppLocker politika, sa minimalnim promenama pri administraciji. Ako nije moguće pouzdano obezbediti povratak u administrativni režim, strogi režim se ne uključuje.

Zvanična dokumentacija: [AppLocker CSP](https://learn.microsoft.com/windows/client-management/mdm/applocker-csp?utm_source=chatgpt.com) i [Windows edition availability](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/feature-availability?utm_source=chatgpt.com).

## **9. Plan migracije u malim fazama**

Ne uklanjati postojeću AppLocker implementaciju pre nego što alternativa prođe testove. Novi sistem prvo uvoditi paralelno, bez aktivnog gašenja procesa.

| Faza                             | Implementacija                                   | Kriterijum prihvatanja                                              |
| -------------------------------- | ------------------------------------------------ | ------------------------------------------------------------------- |
| 0. Prototip Windows funkcija     | Custom shell, Explorer, WMI, CSP probe           | Rezultati na Windows 10/11 Home i drugim ciljnim izdanjima          |
| 1. Enforcer apstrakcija          | `IRestrictionEnforcer` i izbor implementacije    | Postojeća poslovna logika radi bez promene                          |
| 2. Procesni audit                | Događaji, identiteti procesa i evidencija        | Svi test procesi klasifikovani; nema gašenja                        |
| 3. Kontrolisano pokretanje igara | Manifesti, launcheri, Job Objects                | Odabrane igre se pokreću i zatvaraju ispravno                       |
| 4. Basic enforcement             | Nadzor i gašenje nedozvoljenih procesa           | Nedozvoljene korisničke aplikacije se gase, Windows ostaje stabilan |
| 5. Shell i politike              | WPF shell, Registry policies, keyboard hook      | Standardni nalog nema uobičajen pristup desktopu                    |
| 6. Administrativni režim         | Autorizacija, Explorer, povratak                 | Višestruki prelazi bez blokiranja sistema                           |
| 7. Recovery/offline              | Restart, pad, prekid interneta                   | Po oporavku efektivni režim je bezbedno rekonstruisan               |
| 8. Strogi režim                  | CSP/AppLocker samo na potvrđenim konfiguracijama | Negativni EXE test blokiran pre izvršavanja                         |
| 9. Uklanjanje legacy koda        | Ukloniti samo dokazano nepotrebne grane          | Nema regresija, svi recovery testovi prolaze                        |

### **Predložena test-matrica**

Statusi ispod su planirani testovi, ne izvršeni rezultati.

**Kontrolna lista fizičkih testova**

0/9

Windows 10 Home

Shell, admin desktop, monitoring, offline, recovery

Windows 11 Home

Shell, admin desktop, monitoring, offline, recovery

Windows 10 Pro

Isti testovi i AppLocker probe

Windows 11 Pro

Isti testovi i AppLocker probe

Steam igra

Launcher, child procesi, update, gašenje

Epic igra

Launcher, child procesi, gašenje

Riot/Vanguard

Anti-cheat kompatibilnost i reboot

Nestanak struje

Povratak u LOCKED

Pad klijenta/servisa

Nadzor, recovery i audit

Kriterijume performansi treba utvrditi merenjem na najsporijoj ciljnoj stanici. Početni ciljevi za Basic nadzor mogu biti manje od 1% prosečne dodatne CPU potrošnje u mirovanju i manje od 50 MB dodatnog radnog memorijskog otiska. To su **projektni ciljevi**, ne potvrđeni rezultati.

Meriti i frame-time tokom igre, ne samo prosečni FPS. Pozadinsko hashiranje velikih EXE datoteka i agresivno skeniranje procesa mogu izazvati kratke zastoje.

## **10. Poznati načini zaobilaženja**

| Scenario                                            | Basic sistem                                | Strogi AppLocker sistem                           |
| --------------------------------------------------- | ------------------------------------------- | ------------------------------------------------- |
| Pokretanje neodobrenog EXE-a                        | Može ga ugasiti nakon starta                | Može sprečiti start, ako je pravilno konfigurisan |
| Izvršavanje koda kroz dozvoljeni proces             | Nije pouzdano sprečeno                      | Zavisi od obuhvata pravila                        |
| Alternativni terminal ili skript host               | Zavisi od klasifikacije                     | Zavisi od EXE/script pravila                      |
| Pokretanje iz launchera                             | Rizik ako je dozvoljeno celo stablo procesa | Rizik zavisi od pravila                           |
| Ubijanje WPF klijenta                               | Servis može obnoviti klijent                | Ista potreba za oporavkom                         |
| Zaustavljanje servisa                               | Nadzor prestaje                             | AppLocker pravila mogu ostati aktivna             |
| Safe Mode, alternativni boot, fizički pristup disku | Nije pouzdano sprečeno                      | AppLocker sam to ne rešava                        |
| Lokalni administratorski pristup                    | Ne može biti pouzdano ograničen             | Lokalni administrator može menjati konfiguraciju  |

Ovaj sistem nije namenjen zaštiti od napadača sa lokalnim administratorskim pristupom, offline pristupom disku ili sposobnošću menjanja samog operativnog sistema.

Zaštita od tih scenarija zahtevala bi dodatne OS i firmware mere, van planiranog pojednostavljenja.

## **11. Šta ostaje nepromenjeno u G-Manager-u**

Ne treba menjati:

- Poslovnu logiku rezervacija i gaming sesija.
- Trenutni model korisničkih uloga i dozvola.
- Postojeći API ugovor, osim ako je neophodno proširenje za manifest procesa.
- Potpisivanje politika i postojeće offline uslove.
- UI funkcionalnosti, osim integracije statusa i administrativnog desktopa.
- Logiku plaćanja, obračuna minuta i trajanja sesija.
- Postojeću autorizaciju radnika i administratora.

Novi sloj samo sprovodi odluku koju postojeća poslovna logika već donosi.

## **12. Konačna preporuka**

Za G-Manager bih implementirao sledeći minimum:

1. **Jedan namenski standardni Windows nalog** za svakodnevni rad stanice i odvojen recovery administrator.
2. **WPF kao prilagođeni shell**, pod uslovom da prototip potvrdi ponašanje na Home izdanjima.
3. **LocalSystem servis kao jedini autoritet** za režime, procese i autorizovane operacije.
4. **WMI nadzor za početnu implementaciju**, sa mogućnošću kasnijeg prelaska na ETW bez promene ostatka sistema.
5. **Job Objects i manifesti procesa** za kontrolisano pokretanje i gašenje igara.
6. **Registry policies i keyboard hook** kao dodatne korisničke restrikcije.
7. **AppLocker samo kao opcioni verifikovani sloj**, nikad kao obavezni uslov za rad.
8. **LOCKED kao podrazumevani režim nakon restarta i neproverenog oporavka**.

### **Procena složenosti**

| Komponenta                        | Složenost                        |
| --------------------------------- | -------------------------------- |
| `IRestrictionEnforcer`            | Niska                            |
| Osnovni WMI nadzor                | Niska–srednja                    |
| Pouzdana klasifikacija procesa    | Visoka                           |
| Podrška za launchere i anti-cheat | Visoka                           |
| Korisničke Windows politike       | Niska–srednja                    |
| Custom shell na Home              | Srednja, uz test kompatibilnosti |
| Privremeni Explorer desktop       | Srednja–visoka                   |
| Recovery mehanizam                | Srednja–visoka                   |
| Strogi AppLocker CSP              | Visoka dok se ne potvrdi         |

**Zaključak:** arhitektura je jednostavnija za održavanje od sistema koji dinamički menja AppLocker politike za svaku sesiju. Međutim, nije automatski jednostavnija za bezbedno sprovođenje zabrana: najveći deo složenosti premešta se na identifikaciju procesa, kompatibilnost igara i oporavak Windows okruženja.

Za precizan implementacioni plan nad postojećim kodom potrebna je analiza stvarnih klasa servisa, procesa pokretanja WPF klijenta, trenutnog AppLocker sloja i mehanizma za promenu režima. Bez tog pregleda ne bi bilo opravdano tvrditi koje konkretne klase treba izmeniti ili obrisati.