import { useQuery } from '@tanstack/react-query'
import { useRef, useState } from 'react'
import { ClientSelector } from '../customers/ClientSelector'
import type { CustomerChoice } from '../types/customer.types'
import { CustomerFormDialog } from '../customers/CustomerFormDialog'
import { useAuthStore } from '../auth/authStore'
import { hasCapability } from '../auth/capabilities'
import { gamingSessionApi } from '../api/gamingSessionApi'
import { EmptyState, Input, Select } from '../components/ui'
import type { GamingStationCard } from '../types/gamingSession.types'
import { GamingAccessDialog } from './GamingAccessDialog'

export function StartSessionDialog({ station, customer, onClose, onStarted, reservation }: {
  station?: GamingStationCard
  customer?: CustomerChoice
  onClose: () => void
  onStarted?: () => void
  reservation?: { id: string }
}) {
  const actor = useAuthStore(state => state.user)
  const trigger = useRef<HTMLButtonElement>(null)
  const [creating, setCreating] = useState(false)
  const [selected, setSelected] = useState<CustomerChoice | null>(customer ?? null)
  const [resourceId, setResourceId] = useState(station?.resourceId ?? '')
  const [duration, setDuration] = useState('60')
  const stations = useQuery({ queryKey: ['gaming-operations', 'board'], queryFn: () => gamingSessionApi.board(),
    enabled: !station && !reservation })
  const available = stations.data?.stations.filter(value => value.allowedActions.includes('START')) ?? []
  const minutes = Number(duration)
  if (creating) return <CustomerFormDialog onClose={() => setCreating(false)} onSaved={() => {}}
    onContinue={value => { setSelected(value); setCreating(false) }} />
  const access = reservation ? { reservationId: reservation.id }
    : selected && resourceId && Number.isInteger(minutes) && minutes >= 1
      ? { customerId: selected.id, resourceId, minutes } : undefined
  return <GamingAccessDialog access={access} title={reservation ? 'Realizuj rezervaciju' : 'Dodeli računar'}
    onClose={onClose} onCompleted={onStarted} initialFocusRef={trigger} fields={locked => !reservation && <>
      {customer ? <p><strong>{customer.name}</strong></p> : <ClientSelector selected={selected} onSelect={setSelected}
        triggerRef={trigger} disabled={locked} onCreate={hasCapability(actor, 'CUSTOMER_CREATE') ? () => setCreating(true) : undefined} />}
      {!station && <label>Slobodan računar<Select required disabled={locked} value={resourceId} onChange={event => setResourceId(event.target.value)}>
        <option value="">Izaberite računar</option>
        {available.map(value => <option key={value.resourceId} value={value.resourceId}>{value.resourceName} · {value.locationName}</option>)}
      </Select></label>}
      {!station && !stations.isLoading && !available.length && <EmptyState title="Nema slobodnih računara" />}
      <label>Trajanje igranja (min)<Input type="number" min={1} required value={duration}
        disabled={locked} onChange={event => setDuration(event.target.value)} /></label>
    </>} />
}
