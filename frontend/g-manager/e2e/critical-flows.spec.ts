import AxeBuilder from '@axe-core/playwright'
import { expect, test } from '@playwright/test'
import { installApi, login, revealResponsiveNavigation } from './fixtures'

for (const role of ['OWNER', 'ADMIN', 'EMPLOYEE', 'CUSTOMER'] as const) {
  test(`${role} auth and navigation smoke`, async ({ page }, testInfo) => {
    await installApi(page, role)
    await login(page, role)
    await page.locator('main h1').first().waitFor()
    await page.screenshot({ path:testInfo.outputPath(`${role.toLowerCase()}-workspace.png`),fullPage:true })
    await revealResponsiveNavigation(page)
    const mobile = (page.viewportSize()?.width ?? 1280) <= 800
    const navigation = (mobile ? page.getByRole('dialog', { name: 'Navigacija' }) : page.locator('.desktop-navigation'))
      .getByRole('navigation', { name: 'Glavna navigacija', exact: true })
    await expect(navigation).toBeVisible()
    const labels = role === 'CUSTOMER' ? ['Početna', 'Rezerviši', 'Moji termini', 'Ponuda']
      : role === 'EMPLOYEE' ? ['Radni ekran', 'Rezervacije', 'Narudžbine', 'Klijenti', 'Alati']
        : ['Pregled', 'Radni ekran', 'Rezervacije', 'Narudžbine', 'Klijenti', 'Oprema', 'Upravljanje']
    await expect(navigation.getByRole('link')).toHaveText(labels)
    if (mobile) {
      await page.keyboard.press('Escape')
      await expect(page.getByRole('dialog', { name: 'Navigacija' })).toBeHidden()
      await expect(page.getByRole('button', { name: 'Meni', exact: true })).toBeFocused()
    }
    if (role === 'CUSTOMER' && mobile) await expect(page.getByRole('navigation', { name: 'Brza navigacija' }).getByRole('link')).toHaveText(labels)
    else await expect(page.getByRole('navigation', { name: 'Brza navigacija' })).toHaveCount(0)
    const account = page.getByRole('button', { name: /^Moj nalog:/ })
    await account.click()
    await expect(page.getByRole('dialog', { name: 'Moj nalog' }).getByRole('link', { name: 'Lični podaci', exact: true })).toBeVisible()
    await page.keyboard.press('Escape')
    await expect(account).toBeFocused()
    await account.click()
    await page.getByRole('dialog', { name: 'Moj nalog' }).getByRole('button', { name: 'Zatvori', exact: true }).click()
    await expect(page.getByRole('dialog', { name: 'Moj nalog' })).toBeHidden()
    await expect(account).toBeFocused()
    const results = await new AxeBuilder({ page }).analyze()
    expect(results.violations.filter(({ impact }) => impact === 'serious' || impact === 'critical')).toEqual([])
  })
}

test('customer creates an order and reservation with visible success states', async ({ page }) => {
  await installApi(page, 'CUSTOMER')
  await login(page, 'CUSTOMER')

  await page.goto('/my-orders')
  await page.getByRole('button', { name: 'Dodaj Test proizvod u korpu' }).click()
  if ((page.viewportSize()?.width ?? 1280) < 900) await page.getByRole('button', { name: /Korpa/ }).first().click()
  await page.getByRole('button', { name: 'Pošalji narudžbinu' }).click()
  await page.getByRole('dialog', { name: 'Potvrda narudžbine' }).getByRole('button', { name: 'Potvrdi slanje' }).click()
  await expect(page.getByText(/Narudžbina je uspešno poslata/)).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Stavke narudžbine' })).toBeVisible()

  await page.goto('/my-reservations')
  await page.getByRole('button', { name: '+ Nova rezervacija' }).first().click()
  await page.getByLabel('Usluga').selectOption('service-1')
  await page.getByText('Izbor zaposlenog i ponavljajući termin', { exact: true }).click()
  await page.getByLabel('Zaposleni').selectOption('employee-1')
  await page.getByRole('dialog', { name: 'Nova rezervacija' }).getByLabel('Datum', { exact: true }).fill('2028-03-16')
  const slot = page.getByRole('radio')
  await slot.focus()
  await slot.press('Space')
  await page.getByRole('button', { name: 'Pošalji rezervaciju' }).click()
  await expect(page.getByRole('dialog', { name: 'Nova rezervacija' })).toBeHidden()
  const drawer = page.getByRole('dialog', { name: /Test usluga/ })
  await expect(drawer.getByText('EMPLOYEE E2E')).toBeVisible()
  await expect(drawer.getByText('customer-1')).toHaveCount(0)
  await drawer.getByRole('button', { name: 'Otkaži' }).click()
  const confirmation = page.getByRole('dialog', { name: 'Otkaži rezervaciju' })
  await confirmation.getByLabel('Razlog', { exact: true }).fill('Promena plana')
  await confirmation.getByRole('button', { name: 'Otkaži', exact: true }).click()
  await expect(confirmation).not.toBeVisible()
})

test('customer recovers when a selected slot is taken concurrently', async ({ page }) => {
  await installApi(page, 'CUSTOMER', false, true)
  await login(page, 'CUSTOMER')
  await page.goto('/my-reservations')
  await page.getByRole('button', { name: '+ Nova rezervacija' }).first().click()
  await page.getByLabel('Usluga').selectOption('service-1')
  await page.getByText('Izbor zaposlenog i ponavljajući termin', { exact: true }).click()
  await page.getByLabel('Zaposleni').selectOption('ANY')
  await page.getByRole('dialog', { name: 'Nova rezervacija' }).getByLabel('Datum', { exact: true }).fill('2028-03-16')
  await page.getByRole('radio').check()
  await page.getByRole('button', { name: 'Pošalji rezervaciju' }).click()
  await expect(page.getByRole('alert')).toContainText('u međuvremenu zauzet')
  await expect(page.getByRole('radio')).toBeVisible()
  await expect(page.getByRole('radio')).not.toBeChecked()
})

test('employee navigates calendar ranges and opens reservation details', async ({ page }) => {
  await installApi(page, 'EMPLOYEE')
  await login(page, 'EMPLOYEE')
  await page.goto('/calendar?view=week&date=2028-03-16')
  await expect(page.getByRole('heading', { name: 'Kalendar', exact: true })).toBeVisible()
  await page.getByRole('button', { name: 'Sledeći period' }).click()
  await page.getByRole('button', { name: /Test usluga, CUSTOMER E2E/ }).click()
  const details = page.getByRole('dialog', { name: 'Detalji rezervacije' })
  await expect(details.getByRole('heading', { name: 'Test usluga' })).toBeVisible()
  await expect(details.locator('time[datetime="2028-03-16T10:00:00Z"]')).toBeVisible()
})

test('employee performs an order status transition', async ({ page }) => {
  await installApi(page, 'EMPLOYEE')
  await login(page, 'EMPLOYEE')
  await page.goto('/orders')
  await page.getByRole('button', { name: /Akcije za narudžbinu/ }).click()
  // Cover a scroll-into-view event queued before the opening click.
  await page.evaluate(() => document.dispatchEvent(new Event('scroll')))
  const takeOrder = page.getByRole('menuitem', { name: 'Preuzmi narudžbinu', exact: true })
  await expect(takeOrder).toBeVisible()
  await takeOrder.focus()
  await takeOrder.press('Enter')
  await expect(page.getByRole('table').getByText('U pripremi')).toBeVisible()
})

test('employee assigns a station without starting the gaming timer', async ({ page }, testInfo) => {
  await installApi(page, 'EMPLOYEE')
  await login(page, 'EMPLOYEE')
  await page.goto('/gaming-sessions')
  await expect(page.getByRole('heading', { name: 'Radni ekran' })).toBeVisible()
  const station = page.getByRole('row').filter({ has: page.getByRole('button', { name: 'Pregled stanice Arena PC 01' }) })
  await expect(station).toHaveCount(1)
  await page.screenshot({ path:testInfo.outputPath('gaming-board.png'),fullPage:true })
  await page.getByRole('button', { name: 'Dodeli ra\u010dunar', exact: true }).first().click()
  await page.getByRole('button', { name: 'Izaberi klijenta', exact: true }).click()
  const picker = page.getByRole('dialog', { name: 'Izaberi klijenta', exact: true })
  await picker.getByRole('searchbox', { name: 'Pretraga klijenata' }).fill('CUSTOMER')
  const customer = picker.getByRole('button', { name: 'Izaberi klijenta CUSTOMER E2E' })
  await expect(customer).toBeEnabled(); await customer.click()
  await page.getByLabel('Slobodna stanica').selectOption('station-1')
  const submitted = page.waitForRequest(request => request.url().endsWith('/api/v1/gaming-billing/assignments') && request.method() === 'POST')
  await page.getByRole('dialog', { name: 'Dodeli ra\u010dunar' }).getByRole('button', { name: 'Dodeli ra\u010dunar', exact: true }).click()
  const assignment = await submitted
  expect(assignment.headers()['idempotency-key']).toBeTruthy()
  expect(assignment.postDataJSON()).toMatchObject({ customerId:'customer-1', resourceId:'station-1' })
  expect(assignment.postDataJSON()).not.toHaveProperty('purchase')
  await expect(station.getByText('Čeka prijavu', { exact: true })).toBeVisible()
  await expect(station.getByText('Aktivna sesija')).toHaveCount(0)
})

test('employee completes daily work from the Today workspace', async ({ page }) => {
  await installApi(page, 'EMPLOYEE')
  await login(page, 'EMPLOYEE')
  await expect(page.getByRole('heading', { name: 'Radni ekran' })).toBeVisible()
  await page.getByRole('button', { name: 'Potvrdi' }).click()
  await expect(page.getByText('Potvrđena')).toBeVisible()
  await page.getByRole('button', { name: 'Preuzmi' }).click()
  await expect(page.getByRole('heading', { name: 'Nema narudžbina za obradu' })).toBeVisible()
  await expect(page.getByRole('status').filter({ hasText: 'Novi termin' })).toBeVisible()
})

test('management attention item opens its authorized operational view', async ({ page }) => {
  await installApi(page, 'OWNER')
  await login(page, 'OWNER')
  const attention = page.getByRole('region', { name: 'Zahteva pažnju' }).locator('article').filter({ hasText: 'Rezervacije na čekanju' }).getByRole('link', { name: /Otvori pregled/ })
  await expect(attention).toBeVisible()
  await attention.click()
  await expect(page).toHaveURL(/\/reservations\?status=PENDING/)
  await expect(page.getByRole('heading', { name: 'Rezervacije' })).toBeVisible()
})

test('AI report pilot requires consent and exposes an accessible sourced fallback', async ({ page }) => {
  await installApi(page, 'OWNER', true)
  await login(page, 'OWNER')
  await page.goto('/reports')
  await expect(page.getByRole('button', { name: 'AI sažetak' })).toBeVisible()
  await page.getByRole('button', { name: 'AI sažetak' }).focus()
  await page.getByRole('button', { name: 'AI sažetak' }).press('Enter')
  const consent = page.getByRole('dialog', { name: 'AI sažetak ovog izveštaja' })
  await expect(page.getByRole('heading', { name: 'Sažetak bez AI-a' })).toHaveCount(0)
  await consent.getByRole('button', { name: 'Pristajem - napravi sažetak' }).click()
  await expect(page.getByRole('heading', { name: 'Sažetak bez AI-a' })).toBeVisible()
  await expect(page.getByText(/Izveštaj orders, 42 redova/)).toBeVisible()
  const results = await new AxeBuilder({ page }).analyze()
  expect(results.violations.filter(({ impact }) => impact === 'serious' || impact === 'critical')).toEqual([])
})

for (const role of ['OWNER', 'ADMIN', 'EMPLOYEE'] as const) {
  test(`${role} reports keep AI disabled by default`, async ({ page }) => {
    await installApi(page, role)
    await login(page, role)
    await page.goto('/reports')
    await expect(page.getByRole('heading', { name: 'Izveštaji', exact: true })).toBeVisible()
    await expect(page.getByRole('button', { name: 'Preuzmi', exact: true })).toBeVisible()
    await expect(page.getByRole('button', { name: 'AI sažetak', exact: true })).toHaveCount(0)
  })
}

test('disabled reports expose recovery without requesting report data', async ({ page }) => {
  const requests: string[] = []
  page.on('request', request => { if (new URL(request.url()).pathname.startsWith('/api/v1/reports')) requests.push(request.url()) })
  await installApi(page, 'OWNER', false, false, false)
  await login(page, 'OWNER')
  await page.goto('/management')
  await expect(page.getByRole('link', { name: /Izveštaji/ })).toHaveCount(0)
  await page.goto('/reports')
  await expect(page.getByRole('heading', { name: 'Funkcija trenutno nije dostupna' })).toBeVisible()
  await expect(page.getByRole('link', { name: 'Početna stranica', exact: true })).toBeVisible()
  expect(requests).toEqual([])
})

test('customer cannot enter staff reports even with both flags enabled', async ({ page }) => {
  await installApi(page, 'CUSTOMER', true)
  await login(page, 'CUSTOMER')
  await page.goto('/reports')
  await expect(page.getByRole('heading', { name: 'Pristup nije dozvoljen' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'AI sažetak', exact: true })).toHaveCount(0)
})

test('theme density and responsive navigation remain usable at configured viewport', async ({ page }) => {
  await installApi(page, 'CUSTOMER')
  await login(page, 'CUSTOMER')
  const width = page.viewportSize()?.width ?? 1280
  await page.getByRole('button', { name: /^Moj nalog:/ }).click()
  const preferences = page.getByRole('dialog', { name: 'Moj nalog' })
  await preferences.getByLabel('Tema').selectOption('light')
  await preferences.getByLabel('Gustina prikaza').selectOption('compact')
  await page.reload()
  await expect(page.locator('html')).toHaveAttribute('data-theme', 'light')
  await expect(page.locator('html')).toHaveAttribute('data-density', 'compact')

  if (width <= 800) {
    const menu = page.getByRole('button', { name: 'Meni', exact: true })
    await expect(menu).toBeVisible()
    await menu.click()
    await expect(page.getByRole('dialog', { name: 'Navigacija' })).toBeVisible()
    await page.getByRole('dialog', { name: 'Navigacija' }).getByRole('link', { name: 'Ponuda', exact: true }).click()
  } else {
    await page.getByRole('navigation', { name: 'Glavna navigacija' }).getByRole('link', { name: 'Ponuda', exact: true }).click()
  }
  await expect(page.getByRole('heading', { name: 'Ponuda', exact: true })).toBeVisible()
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth > document.documentElement.clientWidth)
  expect(overflow).toBe(false)
})

test('all MVP routes have no serious accessibility findings', async ({ page }) => {
  test.setTimeout(90_000)
  await installApi(page, 'OWNER')
  await login(page, 'OWNER')
  const routes = ['/sessions', '/profile', '/catalog', '/employees', '/settings', '/dashboard',
    '/reservations', '/orders', '/users', '/audit', '/customers', '/resources', '/stations', '/gaming-sessions', '/waitlist']
  for (const route of routes) {
    await page.goto(route)
    await expect(page.locator('main h1')).toBeVisible()
    await expect(page.getByRole('heading',{name:'Aplikacija trenutno nije dostupna.'})).toHaveCount(0)
    const results = await new AxeBuilder({ page }).analyze()
    expect(results.violations.filter(({ impact }) => impact === 'serious' || impact === 'critical'), route).toEqual([])
  }
})

test('skip navigation, route focus, reduced motion and 200 percent zoom layout work', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'reduce' })
  await page.setViewportSize({ width: 320, height: 640 })
  await installApi(page, 'CUSTOMER')
  await login(page, 'CUSTOMER')
  await page.goto('/catalog')
  await expect(page.locator('main h1')).toBeFocused()
  await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur())
  await page.keyboard.press('Tab')
  const skipLink = page.getByRole('link', { name: 'Preskoči na glavni sadržaj' })
  await expect(skipLink).toBeVisible()
  await skipLink.press('Enter')
  await expect(page.locator('main')).toBeFocused()
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth)).toBe(true)
  expect(await page.evaluate(() => matchMedia('(prefers-reduced-motion: reduce)').matches)).toBe(true)
})

test('deep link, refresh, back navigation and saved views preserve list context', async ({ page }) => {
  await installApi(page, 'OWNER')
  await login(page, 'OWNER')
  await page.goto('/orders?status=READY&page=2&sort=totalPrice&direction=DESC')
  await expect(page.getByLabel('Status')).toHaveValue('READY')
  await expect(page.getByText(/Stranica 1 od 1/)).toBeVisible()
  await page.reload()
  await expect(page.getByLabel('Status')).toHaveValue('READY')
  await page.getByText('Sačuvani prikazi', { exact: true }).click()
  await page.getByRole('button', { name: 'Sačuvaj prikaz', exact: true }).click()
  const saveDialog = page.getByRole('dialog', { name: 'Sačuvaj prikaz' })
  await saveDialog.getByLabel('Naziv prikaza', { exact: true }).fill('Spremne narudžbine')
  await saveDialog.getByRole('button', { name: 'Sačuvaj prikaz', exact: true }).click()
  await expect(page.getByRole('combobox', { name: /Sačuvani prikaz/ })).toContainText('Spremne narudžbine')
  await page.goto('/catalog')
  await page.goBack()
  await expect(page).toHaveURL(/status=READY/)
  await expect(page.getByLabel('Status')).toHaveValue('READY')
})
