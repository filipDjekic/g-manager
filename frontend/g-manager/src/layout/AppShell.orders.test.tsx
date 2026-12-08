import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { http, HttpResponse } from 'msw'
import { MemoryRouter } from 'react-router-dom'
import { expect, it, vi } from 'vitest'
import { connectNotificationStream } from '../api/notificationApi'
import { useAuthStore } from '../auth/authStore'
import { ToastProvider } from '../components/ui'
import { UiPreferencesProvider } from '../preferences/UiPreferences'
import { authUser } from '../test/fixtures'
import { server } from '../test/server'
import { AppShell } from './AppShell'

vi.mock('../api/notificationApi', () => ({
  connectNotificationStream: vi.fn(() => vi.fn()),
  notificationApi: { list: vi.fn().mockResolvedValue({ notifications: [], unreadCount: 0, totalPages: 0, totalElements: 0, page: 0 }) },
}))

it('refreshes the staff badge on SSE and keeps it visible in the collapsed sidebar', async () => {
  localStorage.removeItem('gmanager.sidebar-collapsed')
  useAuthStore.setState({ user: authUser('EMPLOYEE', { permissions: ['ORDER_READ_ALL'] }), accessToken: 'token' })
  let count = 0
  server.use(http.get('/api/v1/orders/unclaimed-count', () => HttpResponse.json({ unclaimedCount: count })))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const user = userEvent.setup()
  render(<QueryClientProvider client={client}><MemoryRouter><UiPreferencesProvider><ToastProvider>
    <AppShell />
  </ToastProvider></UiPreferencesProvider></MemoryRouter></QueryClientProvider>)
  await screen.findByRole('link', { name: 'Narudžbine' })
  expect(screen.queryByText('0')).not.toBeInTheDocument()

  const countChanged = vi.mocked(connectNotificationStream).mock.calls.at(-1)?.[2]
  expect(countChanged).toBeTypeOf('function')
  count = 2
  countChanged?.()
  const link = await screen.findByRole('link', { name: 'Narudžbine, nepreuzete: 2' })
  expect(link).toHaveTextContent('2')
  await user.click(screen.getByRole('button', { name: 'Sažmi navigaciju' }))
  expect(link.closest('.app-shell')).toHaveClass('sidebar-collapsed')
  expect(link.querySelector('.navigation-order-count')).toBeVisible()

  count = 0
  countChanged?.()
  const emptyLink = await screen.findByRole('link', { name: 'Narudžbine' })
  expect(emptyLink.querySelector('.navigation-order-count')).toBeNull()
  localStorage.removeItem('gmanager.sidebar-collapsed')
})
