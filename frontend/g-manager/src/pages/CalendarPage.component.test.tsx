import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { http, HttpResponse } from 'msw'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { useAuthStore } from '../auth/authStore'
import { authUser } from '../test/fixtures'
import { server } from '../test/server'
import { dateInBusinessZone } from '../reservations/dateTime'
import { CalendarPage } from './CalendarPage'

function renderPage(url = '/calendar?view=week&date=2026-03-29') {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(<QueryClientProvider client={client}><MemoryRouter initialEntries={[url]}><CalendarPage /></MemoryRouter></QueryClientProvider>)
}

describe('CalendarPage', () => {
  beforeEach(() => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    vi.setSystemTime(new Date('2026-03-29T08:00:00Z'))
    useAuthStore.setState({ user: authUser('OWNER'), accessToken: 'owner-token', isInitializing: false })
  })
  afterEach(() => vi.useRealTimers())

  it('renders repository events in business time and navigates bounded ranges', async () => {
    const ranges: string[] = []
    server.use(
      http.get('/api/v1/users/employees', () => HttpResponse.json({ content: [], page: 0, size: 100, totalElements: 0, totalPages: 0 })),
      http.get('/api/v1/reservations/calendar', ({ request }) => {
        const url = new URL(request.url); ranges.push(`${url.searchParams.get('from')}:${url.searchParams.get('to')}`)
        return HttpResponse.json([{
          id: 'reservation-1', employeeId: 'employee-1', employeeName: 'Ana', customerName: 'Mila',
          serviceName: 'Tretman', startTime: '2026-03-29T01:30:00Z', endTime: '2026-03-29T02:30:00Z', status: 'CONFIRMED',
        }])
      }),
    )
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime })
    renderPage()

    expect(await screen.findByRole('button', { name: /Tretman, Mila, Potvrđena/ })).toBeVisible()
    expect(ranges[0]).toBe('2026-03-23:2026-03-29')
    await user.click(screen.getByRole('button', { name: 'Sledeći period' }))
    await waitFor(() => expect(ranges).toContain('2026-03-30:2026-04-05'))
    await user.click(screen.getAllByRole('button', { name: 'Mesec' })[0])
    await waitFor(() => expect(ranges).toContain('2026-03-30:2026-05-10'))
  }, 20000)

  it('keeps DST instants on their business calendar date', () => {
    expect(dateInBusinessZone('2026-03-29T00:30:00Z')).toBe('2026-03-29')
    expect(dateInBusinessZone('2026-10-25T01:30:00Z')).toBe('2026-10-25')
  })

  it('keeps each resource row state when filters reload the daily timeline', async () => {
    server.use(
      http.get('/api/v1/reservations/calendar-context', () => HttpResponse.json({
        timezone: 'Europe/Belgrade', serverTime: '2026-03-29T08:00:00Z', rangeStart: '2026-03-29T00:00:00Z', rangeEnd: '2026-03-30T00:00:00Z',
        locations: [{id: 'loc-1', name: 'Arena', windows: []}], occupancy: [], employeeBlocks: [], occupiedStations: 0,
        areas: [{id: 'area-1', name: 'Zona', locationId: 'loc-1', locationName: 'Arena', active: true}],
        resources: ['PC-01', 'PC-02'].map(code => ({id: code, code, name: code, type: 'GAMING_PC', locationId: 'loc-1', areaId: 'area-1', canManage: true})),
      })),
      http.get('/api/v1/reservations/calendar', ({request}) => HttpResponse.json(new URL(request.url).searchParams.get('status') ? [] : [{
        id: 'reservation-1', resourceId: 'PC-01', resourceCode: 'PC-01', customerName: 'Mila', serviceName: 'Termin',
        startTime: '2026-03-29T10:00:00Z', endTime: '2026-03-29T11:00:00Z', status: 'CONFIRMED',
      }])),
    )
    const user = userEvent.setup({advanceTimers: vi.advanceTimersByTime})
    renderPage('/calendar?view=day&date=2026-03-29')
    expect(await screen.findByRole('button', {name: /PC-01.*Mila/})).toBeVisible()
    await user.click(screen.getByRole('button', {name: 'Skupi red PC-01'}))
    expect(screen.getByText('1 rezervacija')).toBeVisible()
    expect(screen.getByRole('button', {name: 'Skupi red PC-02'})).toHaveAttribute('aria-expanded', 'true')
    await user.click(screen.getByText('Filteri rasporeda', {exact: true}))
    await user.selectOptions(screen.getByLabelText('Status'), 'PENDING')

    const toggle = await screen.findByRole('button', {name: 'Proširi red PC-01'})
    expect(toggle).toHaveAttribute('aria-expanded', 'false')
    expect(screen.queryByText('1 rezervacija')).not.toBeInTheDocument()
    toggle.focus()
    await user.keyboard('{Enter}')
    const expanded = screen.getByRole('button', {name: 'Skupi red PC-01'})
    expect(expanded).toHaveFocus()
    expect(expanded).toHaveAttribute('aria-expanded', 'true')
    const track = document.getElementById(expanded.getAttribute('aria-controls')!)!
    expect(within(track).getByText('Nema rezervacija')).toBeVisible()
  })
})
