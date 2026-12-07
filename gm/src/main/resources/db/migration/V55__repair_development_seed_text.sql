-- Restore known development fixtures whose native seed input was converted to ASCII.
-- Every update requires a demo ID and the matching damaged value.

UPDATE users SET name = 'Miloš Jovanović'
WHERE id = '10000000-0000-0000-0000-000000000001' AND name = 'Milo? Jovanovi?' AND email = 'owner.demo@gmanager.test';

UPDATE users SET name = 'Ana Petrović'
WHERE id = '10000000-0000-0000-0000-000000000002' AND name = 'Ana Petrovi?' AND email = 'admin.demo@gmanager.test';

UPDATE users SET name = 'Marko Ilić - menadžer smene'
WHERE id = '10000000-0000-0000-0000-000000000003' AND name = 'Marko Ili? - menad?er smene' AND email = 'marko.employee@gmanager.test';

UPDATE users SET name = 'Jelena Nikolić'
WHERE id = '10000000-0000-0000-0000-000000000004' AND name = 'Jelena Nikoli?' AND email = 'jelena.employee@gmanager.test';

UPDATE users SET name = 'Stefan Savić'
WHERE id = '10000000-0000-0000-0000-000000000005' AND name = 'Stefan Savi?' AND email = 'stefan.employee@gmanager.test';

UPDATE users SET name = 'Milica Ristić'
WHERE id = '10000000-0000-0000-0000-000000000006' AND name = 'Milica Risti?' AND email = 'milica.employee@gmanager.test';

UPDATE users SET name = 'Bivši zaposleni'
WHERE id = '10000000-0000-0000-0000-000000000007' AND name = 'Biv?i zaposleni' AND email = 'inactive.employee@gmanager.test';

UPDATE users SET name = 'Nikola Lukić'
WHERE id IN ('10000000-0000-0000-0000-000000000101', '10000000-0000-0000-0000-000000000113', '10000000-0000-0000-0000-000000000125')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Nikola Luki?';

UPDATE users SET name = 'Sara Živković'
WHERE id IN ('10000000-0000-0000-0000-000000000102', '10000000-0000-0000-0000-000000000114', '10000000-0000-0000-0000-000000000126')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Sara ?ivkovi?';

UPDATE users SET name = 'Luka Stojanović'
WHERE id IN ('10000000-0000-0000-0000-000000000103', '10000000-0000-0000-0000-000000000115', '10000000-0000-0000-0000-000000000127')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Luka Stojanovi?';

UPDATE users SET name = 'Teodora Popović'
WHERE id IN ('10000000-0000-0000-0000-000000000104', '10000000-0000-0000-0000-000000000116', '10000000-0000-0000-0000-000000000128')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Teodora Popovi?';

UPDATE users SET name = 'Vuk Đorđević'
WHERE id IN ('10000000-0000-0000-0000-000000000105', '10000000-0000-0000-0000-000000000117', '10000000-0000-0000-0000-000000000129')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Vuk ?or?evi?';

UPDATE users SET name = 'Mina Kostić'
WHERE id IN ('10000000-0000-0000-0000-000000000106', '10000000-0000-0000-0000-000000000118', '10000000-0000-0000-0000-000000000130')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Mina Kosti?';

UPDATE users SET name = 'Aleksa Radić'
WHERE id IN ('10000000-0000-0000-0000-000000000107', '10000000-0000-0000-0000-000000000119', '10000000-0000-0000-0000-000000000131')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Aleksa Radi?';

UPDATE users SET name = 'Una Milošević'
WHERE id IN ('10000000-0000-0000-0000-000000000108', '10000000-0000-0000-0000-000000000120', '10000000-0000-0000-0000-000000000132')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Una Milo?evi?';

UPDATE users SET name = 'Filip Matić'
WHERE id IN ('10000000-0000-0000-0000-000000000109', '10000000-0000-0000-0000-000000000121', '10000000-0000-0000-0000-000000000133')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Filip Mati?';

UPDATE users SET name = 'Iva Pavlović'
WHERE id IN ('10000000-0000-0000-0000-000000000110', '10000000-0000-0000-0000-000000000122', '10000000-0000-0000-0000-000000000134')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Iva Pavlovi?';

UPDATE users SET name = 'Pavle Tomić'
WHERE id IN ('10000000-0000-0000-0000-000000000111', '10000000-0000-0000-0000-000000000123', '10000000-0000-0000-0000-000000000135')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Pavle Tomi?';

UPDATE users SET name = 'Nina Marković'
WHERE id IN ('10000000-0000-0000-0000-000000000112', '10000000-0000-0000-0000-000000000124', '10000000-0000-0000-0000-000000000136')
  AND email LIKE 'kupac%@demo.gmanager.test' AND name = 'Nina Markovi?';

UPDATE catalog_items SET description = 'PS5 stanica za do četiri igrača.'
WHERE id = '20000000-0000-0000-0000-000000000002' AND description = 'PS5 stanica za do ?etiri igra?a.';

UPDATE catalog_items SET description = 'Rashlađeno gazirano piće.'
WHERE id = '20000000-0000-0000-0000-000000000101' AND description = 'Rashla?eno gazirano pi?e.';

UPDATE catalog_items SET name = 'Energetsko piće'
WHERE id = '20000000-0000-0000-0000-000000000103' AND name = 'Energetsko pi?e';

UPDATE catalog_items SET description = 'Energetsko piće 0.25l.'
WHERE id = '20000000-0000-0000-0000-000000000103' AND description = 'Energetsko pi?e 0.25l.';

UPDATE catalog_items SET description = 'Sendvič, pomfrit i piće.'
WHERE id = '20000000-0000-0000-0000-000000000104' AND description = 'Sendvi?, pomfrit i pi?e.';

UPDATE physical_resources SET description = 'PS5, OLED ekran i četiri kontrolera'
WHERE id = '28200000-0000-0000-0000-000000000101' AND description = 'PS5, OLED ekran i ?etiri kontrolera';

UPDATE physical_resources SET description = 'PS5 stanica za četiri igrača'
WHERE id = '28200000-0000-0000-0000-000000000201' AND description = 'PS5 stanica za ?etiri igra?a';

UPDATE working_hours_exceptions SET description = 'Planirano održavanje'
WHERE id = '22000000-0000-0000-0000-000000000001' AND description = 'Planirano odr?avanje';

UPDATE working_hours_exceptions SET description = 'Produženo radno vreme za turnir'
WHERE id = '22000000-0000-0000-0000-000000000002' AND description = 'Produ?eno radno vreme za turnir';

UPDATE employee_time_off SET reason = 'Godišnji odmor'
WHERE id = '83000000-0000-0000-0000-000000000003' AND reason = 'Godi?nji odmor';

UPDATE saved_views SET name = 'Budući potvrđeni'
WHERE id = '85200000-0000-0000-0000-000000000001' AND name = 'Budu?i potvr?eni';

UPDATE saved_views SET name = 'Narudžbine u radu'
WHERE id = '85200000-0000-0000-0000-000000000002' AND name = 'Narud?bine u radu';

UPDATE report_templates SET name = 'Mesečni promet'
WHERE id = '86100000-0000-0000-0000-000000000001' AND name = 'Mese?ni promet';

UPDATE report_templates SET name = 'Opterećenje zaposlenih'
WHERE id = '86100000-0000-0000-0000-000000000002' AND name = 'Optere?enje zaposlenih';

UPDATE reservations SET note = 'Rođendanska ekipa'
WHERE id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
  AND note = 'Ro?endanska ekipa';

UPDATE customer_crm_notes SET body = 'Gost preferira večernje termine; kontaktirati samo u vezi postojeće rezervacije.'
WHERE id BETWEEN '82000000-0000-0000-0000-000000000003' AND '82000000-0000-0000-0000-000000000036'
  AND body = 'Gost preferira ve?ernje termine; kontaktirati samo u vezi postoje?e rezervacije.';

UPDATE notifications SET body = 'Vaš termin ima status CANCELLED.'
WHERE id BETWEEN '70000000-0000-0000-0000-000000000001' AND '70000000-0000-0000-0000-000000000024'
  AND body = 'Va? termin ima status CANCELLED.';

UPDATE notifications SET body = 'Vaš termin ima status COMPLETED.'
WHERE id BETWEEN '70000000-0000-0000-0000-000000000001' AND '70000000-0000-0000-0000-000000000024'
  AND body = 'Va? termin ima status COMPLETED.';
