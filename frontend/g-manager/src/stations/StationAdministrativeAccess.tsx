import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { apiClient } from '../api/client'
import { Alert, Badge, Button, Select, Skeleton } from '../components/ui'
import { formatBusinessDateTime } from '../reservations/dateTime'
import type { GamingStationCard } from '../types/gamingSession.types'
import { useGamingCommands } from '../gaming/useGamingCommands'
import { ConfirmDialog } from '../components/ui/ConfirmDialog'
import { stationTimer } from '../gaming/operationsPresentation'
import { stationError } from './stationPresentation.model'

type AccessStatus = 'ASSIGNED' | 'ACTIVE' | 'LOCKING' | 'ENDED'
interface Access {
  id: string; administratorName: string; reason: string; status: AccessStatus
  grantedAt: string; expiresAt: string; loggedInAt?: string
}
interface Panel {
  canManage: boolean; canGrant: boolean; access?: Access
  candidates: { id: string; name: string; role: 'ADMIN' | 'OWNER'; inScope: boolean }[]
}
const labels: Record<AccessStatus, string> = {
  ASSIGNED: 'Dodeljena administratoru', ACTIVE: 'Aktivna administratorska sesija', LOCKING: 'Čeka potvrdu zaključavanja', ENDED: 'Završena',
}

export function StationAdministrativeAccess({ stationId, owner, disabled, now, gaming }: {
  stationId: string; owner: boolean; disabled: boolean; now: number; gaming?: GamingStationCard
}) {
  const end = useGamingCommands()
  const client = useQueryClient()
  const key = ['stations', stationId, 'administrative-access']
  const path = `/stations/${stationId}/administrative-access`
  const panel = useQuery({ queryKey: key, queryFn: () => apiClient.get<Panel>(path).then(({ data }) => data), refetchInterval: 5000 })
  const [open, setOpen] = useState(false)
  const [administratorId, setAdministratorId] = useState('')
  const [minutes, setMinutes] = useState('30')
  const [reason, setReason] = useState('')
  const [requestId, setRequestId] = useState('')
  const [confirmEnd, setConfirmEnd] = useState<string>()
  const [scopeId, setScopeId] = useState('')
  const refresh = () => Promise.all([client.invalidateQueries({ queryKey: ['stations'] }), client.invalidateQueries({ queryKey: ['gaming-operations'] })])
  const grant = useMutation({
    mutationFn: () => apiClient.post(path, { administratorId, minutes: Number(minutes), reason: reason.trim(), requestId }),
    onSuccess: async () => { setOpen(false); setReason(''); setAdministratorId(''); await refresh() },
  })
  const revoke = useMutation({ mutationFn: (id: string) => apiClient.delete(`${path}/${id}`),
    onSuccess: async () => { setConfirmEnd(undefined); await refresh() } })
  const scopeChange = useMutation({ mutationFn: ({ id, enabled }: { id: string; enabled: boolean }) =>
    apiClient.put(`/stations/${stationId}/administrative-scope/${id}`, enabled, { headers: { 'Content-Type': 'application/json' } }), onSuccess: refresh })
  if (panel.isLoading) return <Skeleton lines={2} label="Učitavanje administratorskog pristupa" />
  if (panel.isError) return <Alert tone="danger">Status administratorskog pristupa nije dostupan.</Alert>
  if (!panel.data?.canManage) return null
  const { access, candidates, canGrant } = panel.data
  const scopeCandidate = candidates.find(candidate => candidate.id === scopeId)
  const busy = disabled || grant.isPending || revoke.isPending || scopeChange.isPending
  const error = grant.error || revoke.error || scopeChange.error
  return <section className="ui-secondary-section" aria-label="Administratorski pristup">
    <h3>Administratorski pristup</h3>
    {access ? <>
      <Badge tone={access.status === 'ACTIVE' ? 'success' : 'warning'}>{labels[access.status]}</Badge>
      <dl className="gm-stations-detail-fields">
        <div><dt>Administrator</dt><dd>{access.administratorName}</dd></div>
        <div><dt>Odobreno</dt><dd>{formatBusinessDateTime(access.grantedAt)}</dd></div>
        <div><dt>Prijava</dt><dd>{access.loggedInAt ? formatBusinessDateTime(access.loggedInAt) : 'Čeka se prijava'}</dd></div>
        <div><dt>Preostalo</dt><dd>{access.status === 'LOCKING' ? 'Zaključavanje' : stationTimer(Math.max(0, Math.ceil((Date.parse(access.expiresAt) - now) / 1000)))}</dd></div>
        <div className="gm-stations-full"><dt>Razlog</dt><dd>{access.reason}</dd></div>
      </dl>
      {access.status !== 'LOCKING' && (confirmEnd === access.id ? <div>
        <p>Stanica će čekati potvrdu Windows servisa.</p>
        <Button variant="danger" type="button" disabled={busy} onClick={() => revoke.mutate(access.id)}>Potvrdi završetak pristupa</Button>{' '}
        <Button variant="secondary" type="button" onClick={() => setConfirmEnd(undefined)}>Otkaži</Button>
      </div> : <Button type="button" variant="secondary" disabled={busy} onClick={() => setConfirmEnd(access.id)}>{access.status === 'ACTIVE' ? 'Završi administratorsku sesiju' : 'Opozovi pristup'}</Button>)}
    </> : <>
      {gaming && <Button type="button" variant="secondary" disabled={busy || end.busy} onClick={() => end.openEnd(gaming)}>
        Završi gaming sesiju radi administracije
      </Button>}
      <ConfirmDialog open={!!end.endStation} title="Završi gaming sesiju radi administracije" variant="danger"
        description={<><p>Sesija i njen obračun biće završeni. Posle potvrde zaključavanja i pripreme stanice možete dodeliti administratorski pristup.</p>{end.feedback}</>}
        reasonLabel="Razlog završetka" reasonRequired loading={end.busy} disabled={end.hasPending} autoClose={false}
        confirmLabel="Potvrdi završetak" onClose={() => { if (!end.busy && !end.hasPending) end.setEndStation(null) }}
        onConfirm={async reason => {
          if (end.endStation && !end.hasPending && reason) {
            await end.terminateRequest(end.endStation, reason)
            await refresh()
          }
        }} />
      {!open && <Button type="button" disabled={busy || !canGrant || !candidates.some(value => value.inScope)} onClick={() => { setRequestId(crypto.randomUUID()); setOpen(true) }}>Odobri administratorski pristup</Button>}
      {open && <form onSubmit={event => { event.preventDefault(); grant.mutate() }}>
        <label>Administrator <Select required value={administratorId} onChange={event => { setAdministratorId(event.target.value); setRequestId(crypto.randomUUID()) }}>
          <option value="">Izaberite administratora</option>{candidates.filter(value => value.inScope).map(value => <option key={value.id} value={value.id}>{value.name}</option>)}
        </Select></label>
        <label>Trajanje u minutima <input type="number" required min={1} max={240} value={minutes} onChange={event => { setMinutes(event.target.value); setRequestId(crypto.randomUUID()) }} /></label>
        <label>Razlog <input required maxLength={500} value={reason} onChange={event => { setReason(event.target.value); setRequestId(crypto.randomUUID()) }} /></label>
        <Button type="submit" disabled={busy || !canGrant || !administratorId || !reason.trim()}>Potvrdi dodelu</Button>{' '}
        <Button type="button" variant="secondary" onClick={() => setOpen(false)}>Otkaži</Button>
      </form>}
    </>}
    {owner && candidates.some(value => value.role === 'ADMIN') && <details>
      <summary>Opseg administratora za ovu stanicu</summary>
      <label>Administrator za opseg <Select value={scopeId} onChange={event => setScopeId(event.target.value)}><option value="">Izaberite administratora</option>
        {candidates.filter(value => value.role === 'ADMIN').map(value => <option key={value.id} value={value.id}>{value.name} {value.inScope ? '· u opsegu' : ''}</option>)}
      </Select></label>
      <Button type="button" variant="secondary" disabled={busy || !scopeCandidate} onClick={() => scopeCandidate && scopeChange.mutate({ id: scopeCandidate.id, enabled: !scopeCandidate.inScope })}>
        {scopeCandidate?.inScope ? 'Ukloni stanicu iz opsega' : 'Dodaj stanicu u opseg'}
      </Button>
    </details>}
    {error && <Alert tone="danger">{stationError(error, 'Zahtev nije potvrđen. Proverite stanje stanice.')}</Alert>}
  </section>
}
