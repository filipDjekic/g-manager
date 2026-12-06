import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useRef, useState } from 'react'
import { customerApi } from '../api/customerApi'
import { useAuthStore } from '../auth/authStore'
import { hasCapability } from '../auth/capabilities'
import { Alert, Button, ErrorState } from '../components/ui'
import { ClientSelectorModal } from '../customers/ClientSelectorModal'
import { CustomerFormDialog } from '../customers/CustomerFormDialog'
import type { CustomerChoice } from '../types/customer.types'
import { ReservationIcon } from './ReservationIcon'
import './reservations.css'

export function CustomerPicker({ value, onChange, required = false, disabled = false }: {
  value: string; onChange: (id: string, name?: string) => void; required?: boolean; disabled?: boolean
}) {
  const [chosen, setChosen] = useState<CustomerChoice | null>(null)
  const [open, setOpen] = useState(false)
  const [creating, setCreating] = useState(false)
  const trigger = useRef<HTMLButtonElement>(null)
  const createTrigger = useRef<HTMLButtonElement>(null)
  const actor = useAuthStore(state => state.user)
  const canCreate = hasCapability(actor, 'CUSTOMER_CREATE')
  const queryClient = useQueryClient()
  const selected = useQuery({queryKey: ['customers', 'reservation-selected', value], queryFn: () => customerApi.detail(value),
    enabled: !!value, refetchInterval: 15000})
  const customer = value ? selected.data?.customer ?? (chosen?.id === value ? chosen : { id: value, name: 'Izabrani klijent' }) : null
  function choose(choice: CustomerChoice) {
    setChosen(choice)
    onChange(choice.id, choice.name)
  }
  return <div className="reservation-customer-picker reservation-customer-picker--dialog">
    <span className="reservation-field-label">Klijent{required ? ' *' : ''}</span>
    <div className="reservation-customer-actions">
      <Button ref={trigger} className="reservation-customer-trigger" type="button" variant="secondary"
        disabled={disabled} aria-haspopup="dialog" aria-expanded={open}
        aria-label={customer ? `Promeni klijenta: ${customer.name}` : 'Izaberi klijenta'} onClick={() => setOpen(true)}>
        <ReservationIcon kind={customer ? 'users' : 'search'} />
        {customer ? <span><strong>{customer.name}</strong>{customer.email && <small>{customer.email}</small>}</span> : 'Pretraži i izaberi klijenta'}
        {customer && <span className="reservation-customer-change">Promeni</span>}
      </Button>
      {customer && <Button type="button" variant="ghost" disabled={disabled} onClick={() => {
        setChosen(null)
        onChange('')
        trigger.current?.focus()
      }}>Ukloni izbor</Button>}
      {canCreate && <Button ref={createTrigger} type="button" variant="secondary" disabled={disabled} onClick={() => setCreating(true)}>
        <span aria-hidden="true">+</span> Novi klijent
      </Button>}
    </div>
    <ClientSelectorModal open={open} selectedId={value} disabled={disabled} activeOnly={required}
      returnFocusRef={trigger} onSelect={choose} onClose={() => setOpen(false)} />
    {creating && canCreate && <CustomerFormDialog returnFocusRef={createTrigger} onClose={() => setCreating(false)}
      onSaved={() => void queryClient.invalidateQueries({ queryKey: ['customers'] })}
      continueLabel="Kod je predat – izaberi klijenta" onContinue={choice => { choose(choice); setCreating(false) }} />}
    {required && value && selected.data && !selected.data.customer.active && <Alert tone="warning" role="alert">Klijent je deaktiviran. Izaberite aktivnog klijenta za rezervaciju.</Alert>}
    {value && selected.error && <ErrorState message="Izabranog klijenta nije moguće proveriti." action={<Button variant="secondary" type="button" onClick={() => selected.refetch()}>Pokušaj ponovo</Button>} />}
  </div>
}
