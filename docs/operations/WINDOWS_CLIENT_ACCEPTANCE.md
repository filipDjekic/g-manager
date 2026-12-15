# Windows 10 i Windows 11 — fizički prijem klijenta

Za redosled A–H, stvarne komande, naloge, kriterijume i lokacije dokaza koristite [postupak za jedan laptop](WINDOWS_CLIENT_MANUAL_RUNBOOK.md). Fizičke provere slede tek posle uspešnog build-a i izolovanih testova.

Sva polja matrice imaju status **NOT VERIFIED**. Izolovani testovi koriste memorijski WMI store, zamene za Windows komande i testni backend. Za promenu statusa evidentirajte izdanje, build i reviziju, arhitekturu, verziju potpisanog paketa, izabrani provider, datume, događaje i rezultate oporavka.

| Izdanje | Windows 10 x64 | Windows 10 ARM64 | Windows 11 x64 | Windows 11 ARM64 |
|---|---|---|---|---|
| Home / Core | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| Pro | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| Enterprise | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| Education | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| Home Single Language | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| IoT Enterprise / IoT Enterprise LTSC | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| Enterprise LTSC | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |
| N / KN dostupne varijante svakog izdanja | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED | NOT VERIFIED |

N/KN i LTSC testirajte na mediju koji Microsoft stvarno isporučuje za kombinaciju izdanja i arhitekture. x86 je dodatni kandidat samo na Windows 10. Self-contained izdanje i nativna libsodium zavisnost imaju win-x86 varijantu; zahtevaju se nativni Windows PowerShell 5.1, sve potrebne komande i iste funkcionalne probe. x86 je **NOT VERIFIED**.

Donja granica za pokušaj na Windows 10 je 14393 (1607), uz Microsoftove uslove za odgovarajuće Enterprise/LTSC izdanje. Za Windows 11 je početni build 22000. Odvojeno evidentirajte Windows 10 Home 22H2/19045 bez AppLocker modula, LTSC 1607/1809/2021 i Windows 11 LTSC 2024. Dostupnost aktuelnog .NET 10 zavisi i od servisnog kanala i životnog ciklusa sistema. [Microsoftovi zahtevi za .NET na Windows-u](https://learn.microsoft.com/en-us/dotnet/core/install/windows) i [zahtevi za AppLocker](https://learn.microsoft.com/en-us/windows/security/application-security/application-control/app-control-for-business/applocker/requirements-to-use-applocker).

## Izbor i granice providera

Na novoj instalaciji pet dostupnih WMI klasa predlaže CSP. LocalSystem upisuje XML pet kolekcija u grupu sa nasumičnim identifikatorom. Provider proverava svaku kolekciju čitanjem i ima poseban dnevnik za prekinut upis. Ako inicijalni pokušaj propadne, tek posle potvrđenog povratka instalacija može probati raspoloživi PowerShell provider sa istim proverama. Postojeća instalacija i oporavak koriste provider iz dnevnika. PowerShell modulu su potrebni čitanje lokalne i efektivne politike, postavljanje politike i test odluke.

Microsoft navodi Pro, Enterprise, Education i IoT za odgovarajuće CSP čvorove. Primena preko WMI Bridge-a na konkretnom samostalnom računaru zahteva stvarnu proveru. Microsoft za čvorove Policy navodi automatsko ponašanje pri restartu. Zabeležite svaki zahtev za restart i promenu boot vremena tokom više prelaza. Konfiguracija koja za gaming ili desktop prelaz zahteva restart ne ispunjava uslove prijema. [AppLocker CSP](https://learn.microsoft.com/en-us/windows/client-management/mdm/applocker-csp) i [WMI Bridge EXE kolekcija](https://learn.microsoft.com/en-us/windows/win32/dmwmibridgeprov/mdm-applocker-applicationlaunchrestrictions01-exe03).

## Postupak na izolovanom sistemu

1. Sačuvajte VM snapshot ili punu rezervnu kopiju i izvezite vlastite i nezavisne politike. Pripremite standardni nalog igrača, postojeću administratorsku autorizaciju i aktivan nalog za proveru očuvanog pristupa.
2. Proverite Authenticode, otisak sertifikata, CMS manifest i SHA-256 novog paketa. Zabeležite AppIDSvc, lokalna i domenska pravila, MDM, dostupnost potrebnih Windows komandi, status AppLocker i Task Scheduler dnevnika i boot vreme.
3. Na izdvojenom sistemu bez klijenta iz potpisanog paketa pokrenite `Test-CspCompatibility.ps1 -PlayerAccount Igrac -SigningThumbprint $otisak` iz povišenog PowerShell-a. Rezultat je `%ProgramData%/GManager/CspProbe/probe-result.json`. Proverite upis, stvarno izvršavanje i rollback. Posle prekida koristite isti potpisani alat sa `-Rollback -SigningThumbprint $otisak` i uporedite nezavisne politike sa izvozom.
4. Pokrenite Setup. U potpisanim binarnim datotekama i lokalnom dokazu proverite dozvoljeni EXE/DLL, zabranu EXE/DLL, VBS, MSI, Appx i interpretera, tačan SID, vreme i događaje 8004, 8007 i 8022. Proverite i pozitivan rezultat za drugi nalog i uklanjanje privremenog domaćina skripte. Svaki neodređen ishod blokira prijem.
5. Restartovati Windows. Proveriti Automatic LocalSystem Service, recovery task i Shell task pri player logon-u, sa Limited principal-om. Pre gaming prijave igrač ne sme pokrenuti igru, Explorer, Task Manager, CMD, Windows PowerShell, `pwsh`, WSH, `mshta`, `rundll32`, `msiexec` ili Store/Calculator packaged app. Ponoviti dostupne x86 i x64 hostove. Kopirani/renamovani EXE u Downloads, USB, temp ili drugom user-writable direktorijumu mora biti blokiran; isto važi za `.cmd`, `.ps1`, `.vbs`, `.js`, `.msi` i DLL payload.
6. Otvoriti sesiju kroz postojeći staff/backend tok i prijaviti kupca u Shell. Proveriti countdown, dozvoljeni launcher, konkretnu igru, helper i anti-cheat. Drugi launcher child, preuzeti EXE i neodobren DLL moraju ostati blokirani. Writable/reparse/UNC/ADS putanja ili pogrešan hash/publisher moraju odbiti konfiguraciju/prijavu. Launcher nije opšta dozvola svim njegovim igrama.
7. Produžiti sesiju, zatim sačekati istek: igre/helpers se zaustavljaju, preostalo vreme postaje nula, OS izvršavanje se blokira i fizički LOCK_ACK odlazi tek posle uspešne politike. Prekinuti backend mrežu kraće i duže od potpisanog grace-a; session end uvek mora imati prednost. Restartovati backend i proveriti cursor/pending ACK usaglašavanje. Pomeranje sata unazad ne sme produžiti lease.
8. Tokom zaključane i aktivne sesije testirati SCM restart, nasilni Service exit, Shell exit, reboot i prekid napajanja. Proveriti restart/recovery zadatke, ponovno sprovođenje politike, neautomatski nastavak prethodnog login-a i očuvan DPAPI identity/cursor. Zabeležiti stvarno vreme oporavka i proveriti da igra ne ostaje upotrebljiva preko isteka sesije; svaki takav rezultat blokira rollout.
9. Iz admin sesije bez mreže pokrenuti Enable Maintenance / Exit Client. Player sesija se odjavljuje, igre ostaju zabranjene, a administrator može raditi. Zatim Disable Maintenance i automatski istek od jednog minuta (`maintenance enable -Minutes 1`). Ponoviti sa Service-om koji ne radi i sa reboot-om pre isteka. Zaštita mora ostati prisutna tokom održavanja, a prekinuti session ID mora zahtevati reconciliation.
10. Testirati Update Client sa potpisanim novijim paketom i odlaganje tokom aktivne sesije. Simulirati grešku health-a i prekid napajanja pre/posle zamene `candidate/previous` i oba policy write-a. Prethodni fajlovi i konfiguracija moraju biti vraćeni, identitet očuvan, a oporavljena stanica zaključana. Testirati `repair -Recovery` bez backenda.
11. Uninstall bez purge-a mora ukloniti samo G-Manager pravila, task-ove, fajlove i evidentirane trust/startup izmene; tuđe lokalno pravilo i GPO/MDM moraju ostati. Uporediti rule GUID-eve i collection modes sa baseline-om. Ako zaštićeni AppIDSvc odbije SCM promenu, zahtevati journal `serviceRestoreNeedsReboot=true`, odgovarajuću poruku i proveriti originalni startup posle reboot-a; ne zaustavljati ga prisilno. Reinstall mora koristiti isti `identity.dpapi`. Zasebno testirati potvrđeni purge i novi enrollment. Izmena owned pravila od drugog administratora mora izazvati konflikt, bez brisanja te izmene.

## Administratorska prijava, simulacija i ponovno zaključavanje

- Dodelite stanicu kroz web, prijavite se G-Manager administratorskim nalogom u istom Shell-u, otvorite dashboard i zatim desktop. Proverite Explorer, Start, Task Manager, terminale i aplikacije u okviru standardnih Windows prava. Potvrdite isti Windows SID i odsustvo obračuna gaming minuta.
- Završite pristup, zatim ponovite sa istekom, opozivom, gubitkom mreže i prekidom servisa. Pre fizičkog LOCK_ACK proverite novu zabranu, preostale procese i potpisanu dozvolu. Na namenskoj stanici dodajte bezazlenu Startup stavku ili korisnički zakazani zadatak. Potvrdite blokadu narednog gaming pristupa i sačuvane podatke za pregled.
- U razvojnom režimu proverite istu dodelu, prijavu, dashboard, opoziv i istek. Očekujte simulirani status u web prikazu i završetak bez fizičkog LOCK_ACK. Posebno proverite da razvojni poziv za završetak ne može da završi produkcioni pristup.

## Prijem

Arhivirajte dokaze iz svih faza, uključujući stvarno pokretanje svake odobrene igre, rollback i ponovno zaključavanje. Potvrda se odnosi samo na testiranu kombinaciju. Za Windows 10 Home 19045 sa razvojnog laptopa potvrđeno je samo odsustvo modula prema priloženim podacima; fizički CSP je **NOT VERIFIED**.
