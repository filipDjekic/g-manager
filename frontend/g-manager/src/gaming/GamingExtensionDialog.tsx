import { useState } from 'react'
import { Input } from '../components/ui'
import type { GamingStationCard } from '../types/gamingSession.types'
import { GamingAccessDialog } from './GamingAccessDialog'

export function GamingExtensionDialog({ station, initialMinutes, onClose }: {
  station: GamingStationCard
  initialMinutes: number
  onClose: () => void
}) {
  const [duration, setDuration] = useState(String(initialMinutes))
  const minutes = Number(duration)
  const access = station.sessionId && Number.isInteger(minutes) && minutes >= 1
    ? { sessionId: station.sessionId, minutes } : undefined
  return <GamingAccessDialog access={access} title="Produži sesiju" onClose={onClose} fields={locked =>
    <label>Produženje (min)<Input type="number" min={1} required disabled={locked}
      value={duration} onChange={event => setDuration(event.target.value)} /></label>} />
}
