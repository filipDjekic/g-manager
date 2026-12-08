import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { http, HttpResponse } from 'msw'
import { beforeEach, expect, it } from 'vitest'
import { useAuthStore } from '../auth/authStore'
import { authUser } from '../test/fixtures'
import { server } from '../test/server'
import { StationAdministrativeAccess } from './StationAdministrativeAccess'

const path = '/api/v1/stations/pc-1/administrative-access'
const now = Date.parse('2026-12-08T14:00:00Z')
const candidates = [{ id: 'admin-1', name: 'Ana', role: 'ADMIN', inScope: true },
  { id: 'admin-2', name: 'Marko', role: 'ADMIN', inScope: false }]

beforeEach(() => useAuthStore.setState({ user: authUser('OWNER'), accessToken: 'token', isInitializing: false }))

function setup() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(<QueryClientProvider client={queryClient}><StationAdministrativeAccess stationId="pc-1" owner disabled={false} now={now} /></QueryClientProvider>)
}

it('confirms a scoped grant and holds the station in locking after revoke', async () => {
  let status: string | undefined
  let body: Record<string, unknown> | undefined
  server.use(http.get(path, () => HttpResponse.json({ canManage: true, canGrant: !status, candidates,
    access: status ? { id: 'access-1', status, administratorName: 'Ana', grantedAt: new Date(now).toISOString(),
      expiresAt: new Date(now + 30 * 60000).toISOString(), reason: body?.reason } : null })),
  http.post(path, async ({ request }) => { body = await request.json() as Record<string, unknown>; status = 'ASSIGNED'; return HttpResponse.json({ id: 'access-1' }) }),
  http.delete(`${path}/access-1`, () => { status = 'LOCKING'; return new HttpResponse(null, { status: 204 }) }))
  setup()
  const user = userEvent.setup()
  await user.click(await screen.findByRole('button', { name: 'Odobri administratorski pristup' }))
  const administrator = screen.getByRole('combobox', { name: 'Administrator' })
  expect(within(administrator).queryByRole('option', { name: 'Marko' })).not.toBeInTheDocument()
  await user.selectOptions(administrator, 'admin-1')
  await user.type(screen.getByLabelText('Razlog'), 'Provera računara')
  await user.click(screen.getByRole('button', { name: 'Potvrdi dodelu' }))
  expect(await screen.findByText('Dodeljena administratoru')).toBeVisible()
  expect(body).toMatchObject({ administratorId: 'admin-1', minutes: 30, reason: 'Provera računara', requestId: expect.any(String) })
  await user.click(screen.getByRole('button', { name: 'Opozovi pristup' }))
  expect(status).toBe('ASSIGNED')
  await user.click(screen.getByRole('button', { name: 'Potvrdi završetak pristupa' }))
  expect(await screen.findByText('Čeka potvrdu zaključavanja')).toBeVisible()
  expect(screen.queryByRole('button', { name: 'Odobri administratorski pristup' })).not.toBeInTheDocument()
})

it('offers no grant controls when the server denies station scope', async () => {
  server.use(http.get(path, () => HttpResponse.json({ canManage: false, canGrant: false, candidates: [] })))
  setup()
  await waitFor(() => expect(screen.queryByLabelText('Učitavanje administratorskog pristupa')).not.toBeInTheDocument())
  expect(screen.queryByRole('button', { name: 'Odobri administratorski pristup' })).not.toBeInTheDocument()
})
