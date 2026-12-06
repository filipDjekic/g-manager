import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { http, HttpResponse } from 'msw'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { useAuthStore } from '../auth/authStore'
import { authUser } from '../test/fixtures'
import { server } from '../test/server'
import type { GamingStationCard } from '../types/gamingSession.types'
import { StartSessionDialog } from './StartSessionDialog'

const station: GamingStationCard = { resourceId: 'pc-1', resourceCode: 'PC-01', resourceName: 'First PC', locationId: 'loc-1', status: 'AVAILABLE', clientEnabled: true, staleHeartbeat: false, enforcementStatus: 'LOCKED', remainingSeconds: 0, allowedActions: ['START'] }
const quote = { token: 'quote-1', customerName: 'Ada', resourceName: 'First PC', locationName: 'Lokal', areaName: 'Zona',
  accessUntil: '2030-01-02T12:00:00Z', requiredMinutes: 60, balanceSeconds: 3600, shortfallMinutes: 0,
  purchaseMinutes: 0, pricePerMinute: 2.5, total: 0, ready: true }
const customer = { id: 'customer-1', name: 'Ada', email: 'ada@example.test', active: true }
function form(fixed = false) {
  const onClose = vi.fn(), onStarted = vi.fn()
  render(<QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
    <StartSessionDialog station={fixed ? station : undefined} customer={fixed ? customer : undefined} onClose={onClose} onStarted={onStarted} />
  </QueryClientProvider>)
  return { onClose, onStarted }
}
describe('station assignments', () => {
  beforeEach(() => {
    useAuthStore.setState({ user: authUser('OWNER'), accessToken: 'token', isInitializing: false })
    server.use(http.get('/api/v1/gaming-billing/access-quote', () => HttpResponse.json(quote)),
      http.get('/api/v1/customers', () => HttpResponse.json({ content: [customer], totalPages: 1 })),
      http.get('/api/v1/gaming-operations/board', () => HttpResponse.json({ serverTime: new Date().toISOString(), stations: [station] })))
  })
  it('assigns the requested duration without recording a zero-value receipt', async () => {
    let body: unknown
    server.use(http.post('/api/v1/gaming-billing/access', async ({ request }) => { body = await request.json(); expect(request.headers.get('Idempotency-Key')).toBeTruthy(); return HttpResponse.json({ id: 'assignment-1' }) }))
    const { onClose } = form(true), user = userEvent.setup()
    const button = screen.getByRole('button', { name: 'Dodeli računar' })
    await waitFor(() => expect(button).toBeEnabled())
    expect(screen.queryByLabelText('Primljeni iznos (RSD)')).not.toBeInTheDocument()
    expect(screen.getByLabelText('Trajanje igranja (min)')).toHaveValue(60)
    await user.click(button); await waitFor(() => expect(onClose).toHaveBeenCalledOnce())
    expect(body).toEqual({ access: { customerId: customer.id, resourceId: station.resourceId, minutes: 60 }, quote: 'quote-1', cashReceived: false })
  })
  it('retains the original body and key after an uncertain response', async () => {
    const calls: { body: unknown; key: string | null }[] = []
    server.use(http.post('/api/v1/gaming-billing/access', async ({ request }) => { calls.push({ body: await request.json(), key: request.headers.get('Idempotency-Key') }); return calls.length === 1 ? HttpResponse.error() : HttpResponse.json({ id: 'assignment-1' }) }))
    const { onClose } = form(true), user = userEvent.setup(), button = screen.getByRole('button', { name: 'Dodeli računar' })
    await waitFor(() => expect(button).toBeEnabled()); await user.click(button)
    await user.click(await screen.findByRole('button', { name: 'Proveri prethodni zahtev' }))
    await waitFor(() => expect(onClose).toHaveBeenCalledOnce()); expect(calls[1]).toEqual(calls[0])
  })
  it('asks for cash receipt and renewed confirmation when the quote changes', async () => {
    const user = userEvent.setup(), requests: unknown[] = []
    let changed = false
    server.use(http.get('/api/v1/gaming-billing/access-quote', () => HttpResponse.json({ ...quote,
      token: changed ? 'quote-2' : 'quote-1', balanceSeconds: 3000, shortfallMinutes: 10,
      purchaseMinutes: 30, total: changed ? 90 : 75,
    })), http.post('/api/v1/gaming-billing/access', async ({ request }) => {
      requests.push(await request.json())
      if (!changed) { changed = true; return HttpResponse.json({ message: 'Quote changed' }, { status: 409 }) }
      return HttpResponse.json({ id: 'assignment-1' })
    }))
    const { onClose } = form(true)
    const button = await screen.findByRole('button', { name: 'Naplati i dodeli računar' })
    const cash = screen.getByRole('checkbox', { name: /primio\/la sam/i })
    expect(button).toBeDisabled()
    await user.click(cash); await user.click(button)
    expect(await screen.findByText(/podaci su se promenili/i)).toBeVisible()
    expect(cash).not.toBeChecked()
    await waitFor(() => expect(cash).toBeEnabled())
    await user.click(cash); await user.click(button)
    await waitFor(() => expect(onClose).toHaveBeenCalledOnce())
    expect(requests).toMatchObject([{ quote: 'quote-1', cashReceived: true }, { quote: 'quote-2', cashReceived: true }])
  })
})
