# G-Manager Windows Client — verifikovan plan implementacije ograničenja

**Datum provere izvora:** 23. decembar 2026.  
**Cilj:** Windows 10/11, uključujući Home; bez AD/Intune/MDM servera, plaćenih komponenti, test-signing režima i kernel drajvera.  
**Status dokumenta:** arhitektonski plan sa proverom javne dokumentacije; **nije izveštaj o fizičkom testiranju**.

## 0. Sažetak zaključaka i status dokaza

| Pretpostavka | Nalaz | Status |
|---|---|---|
| Microsoft Shell Launcher radi na Home | Microsoft ga navodi za Enterprise, Education i IoT Enterprise; Home i Pro nisu podržani | **POBIJENO za ugrađeni Shell Launcher** [1] |
| Klasični alternativni shell može se podesiti bez Shell Launcher-a | Microsoft dokumentuje *Custom User Interface* politiku koja menja Explorer, ali CSP izdanje navodi Pro/Enterprise/Education/IoT; mehanizam per-user registry podešavanja postoji u literaturi | **DELIMIČNO POTVRĐENO**, rad i podrška na Home **NEPOTVRĐENI** [2][3] |
| Pokretanje `explorer.exe` nakon custom shell-a vraća kompletan taskbar, Start i desktop | Nije pronađena Microsoft garancija za taj scenario i sve Home buildove | **NEPOTVRĐENO**; samo fizički prototip |
| AppLocker enforcement ne zahteva Enterprise | Microsoft navodi Windows 10 2004+ uz KB5024351 i sva Windows 11 izdanja | **POTVRĐENO kao pravilo o edicijama** [4] |
| AppLocker CSP je dokumentovano dostupan na Home | Aktuelna CSP tabela primenljivosti navodi Pro/Enterprise/Education/IoT, ali ne Home | **NIJE POTVRĐENO; dokumentaciona neusaglašenost sa opštim AppLocker enforcement uslovima** [5] |
| MDM Bridge omogućava lokalnu SYSTEM interakciju sa CSP klasama | Microsoft dokumentuje klase i izvršavanje device operacija u LocalSystem kontekstu | **POTVRĐENO za API mehanizam**, ne i konkretno AppLocker Home enforcement bez enrolment-a [6][7] |
| WMI `Win32_ProcessStartTrace` prijavljuje start procesa | Microsoft dokumentuje događaj i PID, ParentPID, SID, SessionID i vreme | **POTVRĐENO** [8] |
| WMI nadzor može garantovati blokadu pre prvog izvršavanja | Događaj označava već započet proces, nije pre-execution gate | **NE MOŽE GARANTOVATI**, po prirodi post-start nadzora [8] |
| WMI/ETW ima zanemarljiv overhead pri svim igrama | Ne postoji jedinstvena garancija za G-Manager hardware/workload | **NEPOTVRĐENO**, izmeriti na stanici [9][10] |

**Arhitektonska odluka:** graditi `BasicRestrictionEnforcer` kao osnovni, best-effort mehanizam ograničenja sa procesnim nadzorom, a `StrictRestrictionEnforcer` uključiti tek nakon merljivog AppLocker testa *na konkretnom izdanju, buildu i konfiguraciji*. Ne označavati Basic kao bezbednosno ekvivalentan preventivnom application allowlisting-u.

**Dodatni operativni rizik:** standardna Windows 10 podrška je prestala **14. oktobra 2025**. Kompatibilnost sa Windows 10 ostaje cilj projekta, ali plan mora odvojiti funkcionalnu podršku od statusa sigurnosnih ažuriranja i eventualnog ESU programa. [11]

## 1. Pretpostavke za prvi fizički prototip

1. **Per-user custom shell na Windows Home:** testirati zasebno `HKCU\Software\Microsoft\Windows NT\CurrentVersion\Winlogon\Shell` i dokumentovanu `Custom User Interface` policy putanju. Postojanje registry putanje **nije dokaz zvanične Home podrške niti dugoročne stabilnosti**. Ne koristiti HKLM globalnu zamenu kao prvi pokušaj, jer može kompromitovati i recovery administratora.
2. **Explorer u admin režimu:** pod istim standardnim interaktivnim Windows nalogom pokrenuti `explorer.exe`, proveriti stvarni desktop/taskbar/Start, višestruki ulazak/izlazak, Windows 10/11 Home i multi-monitor. Proveriti da li se Explorer ponaša kao shell ili samo file-manager proces. Ne tvrditi podršku pre testa.
3. **AppLocker Home:** proveriti prisutnost CSP/WMI klase, upis politke, `Enforce` status, efekat na kontrolni test EXE i Event Log **8004**; odvojiti uspešan upis politike od stvarnog blokiranja. Izostanak AppLocker PowerShell cmdleta nije dokaz odsustva enforcement engine-a. [4][5][6][12]
4. **WMI događaji i oporavak:** proveriti prijavljivanje kreiranja i završetka procesa, latency, kratkotrajne procese, redosled događaja, pad/restart servisa, PID reuse i gubitak događaja.
5. **Kompatibilnost igara:** testirati konkretne Steam/Epic/Riot launchere, anti-cheat, update i helper-procese; ne pretpostavljati da se svako stablo procesa može zatvoriti jednim Job Object-om.
6. **Recovery:** sa lokalnim administratorskim nalogom proveriti oporavak ako je shell putanja pogrešna, WPF ne može da se pokrene ili servis ne radi. Recovery mora biti moguć bez backend mreže.

## 2. Odgovornosti komponenti

### 2.1 `GManager.Service` (`LocalSystem`)

- `SessionCoordinator`: izdaje efektivni režim na osnovu postojeće poslovne autorizacije, aktivne gaming sesije i offline pravila.
- `PolicyManager`: učitava, proverava potpis i verziju politike; kešira poslednju dozvoljenu konfiguraciju; ne prihvata nepotpisane lokalne izmene.
- `RestrictionCoordinator`: serijalizuje prelaze između `LOCKED`, `GAMING`, `ADMINISTRATIVE`; insistira na idempotentnoj primeni i `reconcile` operaciji.
- `ProcessSupervisor`: prima WMI/ETW događaje, klasifikuje proces, održava dozvoljeno stanje i radi retku kontrolnu proveru.
- `GameLaunchManager`: pokreće dozvoljene igre u **interaktivnoj korisničkoj sesiji**, ne u Session 0 / `LocalSystem` desktopu; prati ownership instanci i, gde je kompatibilno, Job Objects.
- `ShellRecoveryManager`: proverava da li namenski WPF shell radi u ciljnoj korisničkoj sesiji i obnavlja ga.
- `AdministrationCoordinator`: čuva ograničeno trajanje admin autorizacije, ne pretvara G-Manager poslovnu ulogu u lokalnog Windows administratora.
- `AuditLogger`: režimi, pokušaji pokretanja, pravila, padovi, rollback i neuspešna klasifikacija.

Named Pipes endpoint proverava identitet klijenta i caller token/SID, ACL endpoint-a, Windows session, server-side prava i važeće stanje. IPC poruka sama po sebi ne dodeljuje prava.

### 2.2 `GManager.Client` (WPF)

- Radi kao interaktivni UI za namenski standardni Windows nalog.
- U `LOCKED` prikazuje zaključan ekran i ne otkriva akcije pokretanja igara.
- U `GAMING` prikazuje postojeći katalog, sesiju i poslovne komande; svaki launch traži autorizaciju servisa.
- U `ADMINISTRATIVE` prikazuje postojeći administrativni panel; desktop restore je zasebna opciona funkcija koja mora proći prototip.
- Keyboard hook se izvršava u interaktivnoj sesiji i jeste pomoćni UX mehanizam, **ne sigurnosna granica**.
- Pri prekidu komunikacije ne daje novu lokalnu autorizaciju i ne oslobađa sistemska ograničenja.

### 2.3 Windows sloj

- Jedan namenski **standardni** korisnički nalog za stanicu; zaseban lokalni recovery administrator.
- Per-user policy ključevi za Task Manager, Registry Editor, CMD; nisu preventivna zaštita od svih izvršnih aplikacija.
- Custom shell samo ako konkretna Home konfiguracija prođe test; ne oslanjati se na nepostojeći Shell Launcher feature.
- AppLocker opciono, sa eksplicitnim detektovanjem sposobnosti, audit/enforce probom i mogućnošću rollback-a.

## 3. Konkretni zaključci iz internet provere

### 3.1 Custom shell na Home

Microsoftov **Shell Launcher** nije rešenje za Home: dokumentacija navodi samo Enterprise, Education i IoT Enterprise edicije. [1] Microsoft posebno dokumentuje politiku `Custom User Interface` koja menja `explorer.exe`, ali njena CSP matrica ne uključuje Home. [2]

Postoje odvojeni klasični Winlogon/per-user registry načini konfigurisanja shell-a; opisani su u tehničkoj literaturi i praktičnim projektima, ali to **nije Microsoftova potvrda** da je isti setup stabilan i podržan na svakoj Windows 10/11 Home mašini. [3][13] Za cilj Home treba tretirati kao hipotezu i testirati. **Ne menjati globalni `HKLM ... Winlogon\Shell` pre obezbeđenog recovery scenarija.**

**Explorer povratak:** samo `Process.Start("explorer.exe")` nije pouzdano dokumentovana inverzna operacija koja restaurira kompletnu shell sesiju. Moguće je da samo otvori prozor Explorer-a, da postojeći Explorer proces preuzme zahtev ili da se taskbar inicijalizuje na način specifičan za build. Stoga bez fizičkog testa nijedan model „instant admin desktop na Home“ ne može biti označen kao potvrđen.

**Plan A:** zadržati WPF shell; u `ADMINISTRATIVE` pokušati kontrolisano pokretanje Explorer desktopa i meriti krajnje ponašanje. **Plan B:** ako prelaz nije stabilan, koristiti odjavljivanje/prijavljivanje u zaseban Windows administratorski nalog za održavanje ili drugačiji login/shell workflow, uz eksplicitnu autorizaciju; ne tvrditi da je in-place desktop vraćanje rešeno.

### 3.2 AppLocker enforcement naspram AppLocker CSP-a

Microsoft sada navodi da Windows 10 2004+ uz KB5024351 i sva Windows 11 izdanja mogu sprovoditi AppLocker pravila nezavisno od izdanja Windows-a. [4] To je **izjava o enforcement mogućnosti**, ne garancija da je svaki put za lokalni deployment prisutan na Home.

Aktuelna stranica **AppLocker CSP** navodi matricu Pro/Enterprise/Education/IoT, ne Home. [5] Nasuprot tome, Microsoft dokumentuje WMI Bridge klasu `MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03` sa `InPartition("local-system")` i read/write svojstvima `Policy`, `EnforcementMode`; Microsoftov vodič za WMI Bridge navodi da se device-level operacije obavljaju pod `LocalSystem` i daje namespace `root\cimv2\mdm\dmmap`. [6][7]

**Precizan zaključak:** (a) AppLocker engine može da postoji na Home; (b) relevantna WMI klasa je zvanično dokumentovana; (c) **nije verifikovano** da samostalni Home računar bez MDM enrolment-a prihvata EXE CSP politiku i *zaista je sprovodi*. Takođe nije dokazano da gašenje/pokretanje `AppIDSvc` ili uspešan CIM upis podrazumeva effective enforcement. Test mora potvrditi neodobren EXE koji se ne pokreće i blokiranje u događajima. [12]

**Važno:** `AppLocker/.../CodeIntegrity/Policy` ima poseban reboot behavior i predstavlja drugi tip politike; ne poistovećivati ga sa EXE AppLocker pravilima i ne primenjivati bez testa mogućeg restarta. [5]

### 3.3 WMI/ETW procesni nadzor

`Win32_ProcessStartTrace` je dokumentovana događajna WMI klasa i izlaže `ProcessID`, `ParentProcessID`, `ProcessName`, `SessionID`, `Sid` i `TIME_CREATED`. [8] Omogućava događajni monitoring bez brzog polling-a. Ne garantuje da je proces zaustavljen *pre prve instrukcije*. Za pouzdanu preventivnu blokadu potrebno je OS-enforced application control pravilo.

ETW podržava kernel procesne događaje uz `EVENT_TRACE_FLAG_PROCESS` i real-time potrošače; implementacija je složenija i zahteva pravilno upravljanje trace sesijama, bufferima i gubitkom događaja. [9][10] Za početni Basic prototip WMI je adekvatniji, a ETW ostaje moguća optimizacija nakon profilisanja.

**Ne potvrđuje se iz dokumentacije:** da WMI prijavljuje 100% kratkotrajnih procesa za konkretno opterećenje, da se isporučuje u fiksnom vremenskom roku ili da nadzor ne utiče na frame-time. To mora biti predmet merenja.

## 4. Režimi i prelazi

| Trenutni režim | Okidač | Sledeći režim | Neophodna akcija |
|---|---|---|---|
| boot/recovery | učitavanje | `LOCKED` | primeni validnu politiku, rekonstruiši stanje |
| `LOCKED` | validna sesija prema postojećoj logici | `GAMING` | dozvoli samo odobrene igre |
| `GAMING` | istek, prekid, gubitak prava | `LOCKED` | zatvori evidentirane igre, zadrži nadzor |
| `LOCKED` / `GAMING` | autorizovani admin | `ADMINISTRATIVE` | aktiviraj admin prava po poslovnim pravilima; Explorer samo ako test uspe |
| `ADMINISTRATIVE` | odjava admina, timeout, pad, reboot | `LOCKED` | ponovno primeni ograničenja, opozovi privremene dozvole |
| bilo koji | neprovereno ili korumpirano lokalno stanje | `LOCKED` | audit, oporavak bez nove igre |

**Razlikovati `BusinessSession` od `OperationalMode`.** Gaming sesija može i dalje postojati po backend/offline pravilu kada se Windows posle restarta vrati u `LOCKED`. Ne vraćati automatski admin režim. Za nastavak gaming režima mora proći postojeća autorizacija.

**Gubitak interneta:** već odobrena sesija koristi tačno postojeća offline pravila; lokalni enforcer ne sme da uvodi novi bypass. **Pad WPF-a:** servis pokušava ponovo da podigne UI. **Pad servisa:** post-start nadzor prestaje, pa je Basic zaštita privremeno odsutna; Windows Service Recovery i watchdog smanjuju trajanje prekida, ali nisu sigurnosna garancija.

## 5. Model dozvoljenih procesa

Svaki proces klasifikovati po kombinaciji: korisnički SID, Session ID, PID + creation time, izvršna putanja, file identity, validan digitalni potpis ili hash, provenance dozvoljenog launch događaja i pravilo iz konkretnog manifesta. Ne koristiti naziv EXE-a kao jedini kriterijum.

- **System/protected**: nikad automatski ne gasiti kritične Windows procese, procese drugih sesija, sistemske servise ili procese za koje nema bezbedne identifikacije. `C:\Windows` putanja ili `SYSTEM` string nisu sami po sebi univerzalni allow rule.
- **G-Manager trusted**: samo poznate i validno identifikovane binarne komponente.
- **Game ecosystem**: dozvoljena igra, eksplicitno dozvoljeni launcher i dokumentovani helper/anti-cheat procesi. Ne dozvoljavati slepo sve child procese launcher-a.
- **Unknown**: u audit fazi samo evidentirati; u enforcement fazi zaustaviti samo ako je identitet potvrđen, proces pripada target standardnoj sesiji i nije sistemski osetljiv.

Primer manifesta (ilustrativno):

```json
{
  "gameId": "example-game",
  "launcher": {"path": "C:\\Games\\Launcher\\launcher.exe", "publisher": "Verified Publisher"},
  "allowedExecutables": [
    {"path": "C:\\Games\\Example\\game.exe", "publisher": "Verified Publisher"},
    {"path": "C:\\Games\\Example\\helper.exe", "sha256": "EXPECTED_HASH"}
  ],
  "requiresAntiCheat": true
}
```

Manifest ne menja poslovni katalog igara; proširuje samo tehnički način pokretanja. Potpis publisher-a mora se proveravati stvarnom WinTrust/Authenticode validacijom, ne prostim čitanjem `CompanyName` polja. Hash keš invalidirati kada se datoteka promeni. Launchere koji se automatski ažuriraju validirati po proverljivom potpisu/putanji i kontrolisanim verzionim pravilima.

Job Objects koristiti samo za kompatibilne procese; launcheri, brokeri, anti-cheat servisi i breakout mehanizmi mogu značiti da se ne zatvara celo stablo. Ne nasilno gasiti kernel anti-cheat ili kritične servise.

## 6. C#/.NET 10 primeri

### 6.1 Enforcer apstrakcija

```csharp
public enum StationMode { Locked, Gaming, Administrative }

public sealed record RestrictionHealth(
    bool ProcessMonitorHealthy,
    bool ShellHealthy,
    bool UserPoliciesHealthy,
    bool StrictEnforcementActive);

public interface IRestrictionEnforcer
{
    Task ApplyAsync(StationMode mode, CancellationToken cancellationToken);
    Task ReconcileAsync(CancellationToken cancellationToken);
    Task<RestrictionHealth> GetHealthAsync(CancellationToken cancellationToken);
}

public sealed class RestrictionCoordinator(IRestrictionEnforcer enforcer)
{
    private readonly SemaphoreSlim _gate = new(1, 1);

    public async Task SetModeAsync(StationMode mode, CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try { await enforcer.ApplyAsync(mode, ct); }
        finally { _gate.Release(); }
    }
}
```

Konkretnu autentifikaciju, trajno stanje i postojeći G-Manager transition model treba integrisati na osnovu stvarnog repozitorijuma; ovaj primer nije drop-in zamena.

### 6.2 WMI događaji sa minimalnim callback-om

```csharp
using System.Management;
using System.Threading.Channels;

public sealed record ProcessStartNotice(uint Pid, uint ParentPid, uint SessionId);

public sealed class WmiProcessEvents : IDisposable
{
    private readonly ManagementEventWatcher _watcher;
    private readonly ChannelWriter<ProcessStartNotice> _writer;

    public WmiProcessEvents(ChannelWriter<ProcessStartNotice> writer)
    {
        _writer = writer;
        _watcher = new ManagementEventWatcher(
            new WqlEventQuery("SELECT * FROM Win32_ProcessStartTrace"));

        _watcher.EventArrived += (_, args) =>
        {
            var e = args.NewEvent;
            var notice = new ProcessStartNotice(
                Convert.ToUInt32(e["ProcessID"]),
                Convert.ToUInt32(e["ParentProcessID"]),
                Convert.ToUInt32(e["SessionID"]));

            // Na overflow samo evidentirati; full reconciliation mora popuniti propuste.
            if (!_writer.TryWrite(notice))
                OnEventDropped();
        };
    }

    private void OnEventDropped() { /* metric + audit */ }
    public void Start() => _watcher.Start();
    public void Dispose() => _watcher.Dispose();
}
```

Zahteva `System.Management` i Windows target framework. Ovaj kod **ne** radi autorizaciju, validaciju potpisa, gašenje procesa, niti garantuje isporuku događaja. Kanal ograničiti, procesirati van callback-a i meriti dropped-event metriku. Pre bilo kakvog gašenja ponovo otvoriti proces i utvrditi PID + creation time, identitet korisnika i executable identity.

### 6.3 Bezbednosna zaštita pri odluci o gašenju

```csharp
public static bool MayTerminate(ProcessIdentity p, EnforcementContext c)
{
    if (p.SessionId != c.CustomerSessionId) return false;
    if (p.UserSid != c.CustomerSid) return false;
    if (p.IsSystemOrProtected || p.IsTrustedGManager) return false;
    if (!p.IdentityVerified) return false;
    return !c.IsExplicitlyAllowed(p);
}
```

`ProcessIdentity` i `EnforcementContext` su predloženi domenski tipovi. Nikada ne koristiti samo PID iz starog događaja za `TerminateProcess`: proces se mogao završiti, a PID može biti ponovo dodeljen.

### 6.4 HKCU policies — važna SYSTEM zamka

```csharp
using Microsoft.Win32;

public static void ApplyPoliciesToCurrentUser()
{
    using var system = Registry.CurrentUser.CreateSubKey(
        @"Software\Microsoft\Windows\CurrentVersion\Policies\System");
    system?.SetValue("DisableTaskMgr", 1, RegistryValueKind.DWord);
    system?.SetValue("DisableRegistryTools", 1, RegistryValueKind.DWord);

    using var windows = Registry.CurrentUser.CreateSubKey(
        @"Software\Policies\Microsoft\Windows\System");
    windows?.SetValue("DisableCMD", 1, RegistryValueKind.DWord);
}
```

Ovaj metod menja **HKCU identiteta koji ga poziva**. U `LocalSystem` servisu to nije gaming nalog. Produkcijski servis mora ciljati stvarni korisnički SID/hive kroz pažljivo kontrolisan registry pristup ili korisnički helper. Pre admin režima sačuvati prethodne vrednosti i vraćati samo G-Manager-om upravljane stavke; imati recovery put ako operacija nije završena. Navedene politike nisu OS application allowlisting.

## 7. Process supervision, opterećenje i stabilnost

Minimalna implementacija:

1. WMI start/stop pretplate uz kontrolu zdravlja subscription-a.
2. Bounded queue, mali broj workera i throttling skupih operacija.
3. Keš identiteta validiran promenom binarne datoteke.
4. Periodični `reconcile` (početna hipoteza **30 s**, podložno merenju).
5. Event-driven gašenje samo potvrđenih user-session procesa; zaštita od PID reuse.
6. Nema agresivnog enumerisanja svih procesa svakih 100–500 ms.
7. Ni jedna klasifikaciona greška ne sme automatski ugasiti `winlogon`, `csrss`, kritične servise, druge naloge ili anti-cheat drajvere.

Početni *ciljevi*, ne potvrđeni rezultati: <1% dodatnog prosečnog CPU u mirovanju i <50 MB inkrementalnog working set-a za Basic nadzor. Izmeriti p95/p99 frame-time igre, CPU spike, RAM, event latency, broj izgubljenih događaja i false-positive gašenja. ETW razmotriti ako WMI metrike ili pouzdanost nisu dovoljne; ETW i dalje nije automatski preventivni block API. [9][10]

## 8. Shell, admin desktop i oporavak

### Shell test (obavezan pre produkcije)

- Poseban standardni Windows nalog i netaknut recovery administrator.
- Potvrditi custom-shell pod istim nalogom pri prvom logon-u, odjavi, restartu i Windows update-u.
- Proveriti da Explorer nije automatski pokrenut kao puni shell u `LOCKED` i `GAMING`.
- Proveriti da WPF može da pokreće igre fullscreen, da alt-tab i OS dijalozi ne dovode do gubitka fokusa/kontrole.
- Testirati pad WPF-a, nedostajuću EXE putanju, nevažeći profil i servis koji se ne podiže.

### Admin desktop test (obavezan pre reklamiranja funkcije)

- Pokrenuti Explorer nakon custom shell-a, proveriti taskbar, Start, notification area, file explorer i višestruke monitore.
- Proveriti 20 uzastopnih ulazaka/izlazaka bez duplih Explorer instanci ili zaostalog UI-a.
- Ne koristiti masovni `taskkill /IM explorer.exe /F` bez provere instance/session ownership-a; Explorer može predstavljati desktop i file-manager u istom procesu.
- Ako desktop restore nije stabilan, preći na drugi, eksplicitan recovery/admin login tok umesto skrivene globalne promene shell-a.

### Recovery

Efektivni `OperationalMode = LOCKED` pri hladnom startu, nakon korumpiranog stanja ili nepoznatog recovery ishoda. Business session se čuva po postojećem API/offline ugovoru, zasebno. Pravila i verzije čuvati atomskim upisom, uz potpis/integrity proveru i rollback predviđenom konfiguracijom.

`ADMINISTRATIVE` nikada ne preživljava reboot ili pad bez nove autorizacije. Obnova servisa i WPF-a mora biti idempotentna. Windows Service Recovery smanjuje downtime, ali **ne garantuje** da se u međuvremenu nedozvoljeni program nije pokrenuo.

## 9. Strogi AppLocker režim — acceptance gate

Pripremiti benigni test EXE koji nije na allowlisti i drugi koji jeste; testirati oba na ciljnom Home/Pro buildu. Za svaki OS zabeležiti `winver`, edition, patch nivo, `AppIDSvc` status, klasu `MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03`, CIM upis, status pravila i Event Log. Bez fizičkog testa ništa nije potvrđeno za konkretan G-Manager.

**Prolaz samo ako:**

- Pravilo je uspešno upisano i read-back potvrđen.
- Neodobren EXE ne može da se pokrene, a dozvoljeni može.
- AppLocker EXE/DLL log pokazuje blocking **Event ID 8004**, ne samo audit event.
- Ispravne igre i anti-cheat rade, bez blokade sistemskih komponenti.
- Recovery admin ostaje funkcionalan i postoji rollback.
- Test prolazi nakon restarta, bez mreže i posle servisa recovery-ja.

Ako se CSP upis izvrši ali EXE i dalje startuje, rezultat je **FAIL: nema enforcement-a**. Ako API/klasa nisu dostupni ili Home ne prihvati politiku, ostati na Basic, bez marketing naziva „stroga zaštita“. Ne menjati AppLocker politiku pri svakoj gaming sesiji: pravila treba da budu što stabilnija. [4][5][6][12]

## 10. Migracija — male faze i testovi

| Faza | Promena | Test i acceptance kriterijum |
|---|---|---|
| 0 | Izolovan shell/Explorer/AppLocker/WMI prototip | Rezultat za svaki target build, logovi i rollback; bez promene postojećeg klijenta |
| 1 | `IRestrictionEnforcer`, feature flags | Postojeća poslovna logika, UI, potpisane politike i offline režim netaknuti |
| 2 | WMI audit-only nadzor | 1000 pokretanja benignih test procesa, metrike propusta i latencije, nema gašenja |
| 3 | Game manifest + ownership + Job Objects gde može | Steam/Epic/Riot test matrica; igra i update/anti-cheat rade, procesi sesije se mogu zatvoriti |
| 4 | Basic gašenje potvrđenih nedozvoljenih procesa | Nema false-positive za Windows i trusted komponente; pokušaji su evidentirani |
| 5 | HKCU pravila + WPF shell + hook | Zaključan standardni nalog kroz restart, drugi monitor i pad UI-a; recovery admin radi |
| 6 | Admin desktop ili alternativni admin login | Ponavljani prelazi bez zaostalog Explorer UI-a i bez admin privilegija korisniku |
| 7 | Offline + crash + power-loss | Reboot i nepoznato stanje daju `LOCKED`, bez regresije business session pravila |
| 8 | Opcioni AppLocker CSP | Stvarni block + Event 8004 + rollback na svakoj odobrenoj konfiguraciji |
| 9 | Uklanjanje legacy politike | Uklonjen isključivo dokazano mrtav kod; regresioni i oporavak testovi prolaze |

Testirati Windows 10 Home, Windows 11 Home i relevantne Pro buildove; za Windows 10 beležiti status ažuriranja zbog završetka podrške. Posebno testirati korisnički SID profil, različite jezike Windows-a, Windows Defender, gaming overlays i anti-cheat.

## 11. Granice garancija i načini zaobilaženja

- **Post-start race:** Basic dozvoljava da se novi proces izvršava do dolaska i obrade događaja; kratkotrajni proces može završiti pre reakcije.
- **Living-off-the-land:** dozvoljeni Windows alati, skript hostovi i proces injection ne moraju biti obuhvaćeni korisničkim policy ključevima.
- **Launcher children:** nije bezbedno bezuslovno verovati svim potomcima dozvoljenog procesa.
- **Hook bypass:** `Ctrl+Alt+Del` i Windows secure desktop ne mogu se pouzdano blokirati običnim keyboard hook-om.
- **SYSTEM/local admin:** korisnik sa lokalnim administratorskim pravima ili fizičkim pristupom može promeniti konfiguraciju; AppLocker sam to ne rešava.
- **Service downtime:** po padu servisa Basic procesno sprovođenje prestaje; WPF fullscreen i Registry policy nisu ekvivalentni preventivnom block-u.
- **Offline boot / recovery media / Safe Mode:** ovo rešenje nije fizička zaštita diska ili firmware-a.
- **Anti-cheat:** ne pokušavati nasilno uklanjanje njegovih kernel ili zaštićenih komponenti.

## 12. Konačna odluka

1. Održati postojeći C#/.NET 10 WPF + LocalSystem service + Named Pipes, poslovna prava, potpisane politike i offline logiku.
2. Uvesti Basic procesni supervision **kao uslovno i nepotpuno ograničenje**, ne kao ekvivalent AppLocker-u.
3. Custom shell na Home i kompletan Explorer povratak postaviti kao **go/no-go milestone faze 0**. Ukoliko in-place Explorer desktop ne radi, ne obećavati ga; koristiti zaseban login/admin tok.
4. AppLocker CSP na Home tretirati kao **nepotvrđen uprkos potvrđenoj opštoj AppLocker enforcement podršci**. Strogi enforcer uključivati samo nakon EXE block testa.
5. Pre stvarnih izmena klasifikacije procesa pogledati postojeće G-Manager klase, CLI/test infrastrukturu i listu stvarnih igara; ovaj plan ne tvrdi da poseduje uvid u repozitorijum.

## 13. Izvori (provereni online 23.12.2026)

1. Microsoft Learn — **Shell Launcher overview**, izdanja koja ga podržavaju: https://learn.microsoft.com/en-us/windows/configuration/shell-launcher/
2. Microsoft Learn — **ADMX_WinLogon / Custom User Interface**, ponašanje i edition tabela: https://learn.microsoft.com/en-us/windows/client-management/mdm/policy-csp-admx-winlogon
3. Windows Internals, stariji opis per-user Winlogon shell-a (istorijska potvrda mehanizma, ne savremena Home podrška): https://arato.inf.unideb.hu/fazekas.gabor/oktatas/prkorn/Mark_Russinovich%2C_David_A._Solomon%2C_Alex_Ionescu_Inside%20WIN.pdf (napomena: URL može biti nestabilan); sekundarna dokumentacija: https://gpsearch.extrememanual.net/en/user/System/CustomShell
4. Microsoft Learn — **Requirements to use AppLocker**, KB5024351 i edition pravilo: https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/requirements-to-use-applocker
5. Microsoft Learn — **AppLocker CSP**, edition tabela i CodeIntegrity reboot: https://learn.microsoft.com/en-us/windows/client-management/mdm/applocker-csp
6. Microsoft Learn — **MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03**, LocalSystem WMI Bridge klasa: https://learn.microsoft.com/en-us/windows/win32/dmwmibridgeprov/mdm-applocker-applicationlaunchrestrictions01-exe03
7. Microsoft Learn — **Using PowerShell scripting with the WMI Bridge Provider**, SYSTEM i CIM namespace: https://learn.microsoft.com/en-us/windows/client-management/using-powershell-scripting-with-the-wmi-bridge-provider
8. Microsoft Learn — **Win32_ProcessStartTrace**, WMI event i polja: https://learn.microsoft.com/en-us/previous-versions/windows/desktop/krnlprov/win32-processstarttrace
9. Microsoft Learn — **ETW Process**, kernel process flags: https://learn.microsoft.com/en-us/windows/desktop/ETW/process
10. Microsoft Learn — **StartTrace** (scope i performance considerations): https://learn.microsoft.com/en-us/windows/win32/api/evntrace/nf-evntrace-starttracea
11. Microsoft Learn — **Windows 10 release information / end of support**: https://learn.microsoft.com/en-us/windows/release-health/release-information/
12. Microsoft Learn — **Using Event Viewer with AppLocker**, Event ID 8004: https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/using-event-viewer-with-applocker
13. Primer implementacije per-user shell-a, **treća strana, nije dokaz kompatibilnosti Home**: https://github.com/tecno14/shelled

**Napomena o dokazima:** izvori dokumentuju API-je, scope i edition matrice. Nijedan citirani izvor ne predstavlja fizički rezultat testa G-Manager klijenta na ciljnoj Windows 10/11 Home stanici. Takvi rezultati ostaju otvoren acceptance kriterijum.

## Dopune
- Pri prelasku na Basic i pri deinstalaciji ukloni AppLocker politike koje je G-Manager ranije primenio.
- Instalater mora da postavi servis, shell i ACL dozvole; deinstalacija sve vraća u prethodno stanje.
- Standardni korisnik nema pravo izmene nad binarnim i konfiguracionim fajlovima.
- Testove iz plana izvodi čovek; Codex samo navodi šta treba proveriti.