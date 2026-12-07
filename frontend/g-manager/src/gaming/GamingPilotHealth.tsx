import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { gamingSessionApi } from '../api/gamingSessionApi'
import { Alert, Badge, type StatusTone } from '../components/ui'
import { formatBusinessDateTime } from '../reservations/dateTime'
import { GamingOperationsIcon } from './GamingStationViews'

function healthStatus(value: string): { tone: StatusTone; label: string } {
  if (value === 'UP') return { tone: 'success', label: 'U redu' }
  if (value === 'DEGRADED') return { tone: 'warning', label: 'Potrebna provera' }
  if (value === 'DOWN' || value === 'OUT_OF_SERVICE') return { tone: 'danger', label: 'Greška' }
  return { tone: 'neutral', label: 'Podaci nisu dostupni' }
}

export function GamingPilotHealth({ visible }: { visible: boolean }) {
  const [open, setOpen] = useState(true)
  const health = useQuery({ queryKey: ['gaming-pilot-health'], queryFn: gamingSessionApi.health,
    enabled: open && visible, refetchInterval: open && visible ? 30000 : false, refetchIntervalInBackground: false, retry: 1 })
  const data = health.isError ? undefined : health.data
  const checks = data ? [
    { name: 'Server', ...healthStatus(data.backend) },
    { name: 'Baza', ...healthStatus(data.database) },
    { name: 'Finansijska evidencija', ...healthStatus(data.financialLedger) },
    ...(data.backup ? [{ name: 'Rezervne kopije', ...healthStatus(data.backup) }] : []),
  ] : []
  let summary = healthStatus('UNKNOWN')
  if (health.isError) summary = { tone: 'danger', label: 'Provera nije uspela' }
  else if (checks.some(check => check.tone === 'danger')) summary = { tone: 'danger', label: 'Kritičan problem' }
  else if (checks.some(check => check.tone === 'warning')) summary = healthStatus('DEGRADED')
  else if (checks.length && checks.every(check => check.tone === 'success')) summary = healthStatus('UP')
  else if (health.isLoading) summary = { tone: 'neutral', label: 'Provera je u toku…' }

  return <details open={open} onToggle={event => setOpen(event.currentTarget.open)}
    className="ui-secondary-section ops-diagnostics" data-tone={summary.tone}>
    <summary><span className="ops-diagnostics-title"><GamingOperationsIcon kind={summary.tone === 'danger' || summary.tone === 'warning' ? 'alert' : 'connection'} />
      Dijagnostika sistema</span> <span className="ops-diagnostics-status" role="status"><Badge tone={summary.tone}>{summary.label}</Badge></span></summary>
    {health.isError ? <Alert tone="danger" role="alert">Stanje servera i baze nije potvrđeno. Proverite vezu i servis.</Alert>
      : data ? <>
        <dl className="ops-diagnostics-checks">{checks.map(check => <div key={check.name}>
          <dt>{check.name}</dt><dd><Badge tone={check.tone}>{check.label}</Badge></dd>
        </div>)}</dl>
        <p className="ops-diagnostics-time">Provereno <time dateTime={data.checkedAt}>{formatBusinessDateTime(data.checkedAt)}</time>
          {!visible && ' · Provera je pauzirana'}</p>
      </> : !visible && <p className="ops-diagnostics-time">Provera je pauzirana.</p>}
  </details>
}
