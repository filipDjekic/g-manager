import { accountInitials } from '../components/AccountAvatar.model'
import { Badge, Card } from '../components/ui'
import { reservationLabels, reservationTones } from '../components/ui/statusPresentation'
import { ReservationIcon } from '../reservations/ReservationIcon'
import { formatBusinessDateTime, formatBusinessIntervalEnd, formatBusinessTime } from '../reservations/dateTime'
import { ResourceIcon } from '../resources/ResourceIcon'
import type { ReservationDetail, ReservationStatus } from '../types/reservation.types'
import type { ResourceType } from '../types/resource.types'

export type CalendarResourceDetails = { type: ResourceType; areaName?: string }

const locale = 'sr-Latn-RS'
const reservationDate = new Intl.DateTimeFormat(locale, { timeZone: 'Europe/Belgrade', dateStyle: 'long' })
const statusIcon = {
  PENDING: 'clock', CONFIRMED: 'check', REJECTED: 'cancel', CANCELLED: 'cancel',
  COMPLETED: 'check', REALIZED: 'check', NO_SHOW: 'cancel',
} as const satisfies Record<ReservationStatus, string>

export function CalendarReservationOverview({ value, resource }: { value: ReservationDetail; resource?: CalendarResourceDetails }) {
  const resourceName = value.resourceId ? value.resourceName || 'Dodeljeni resurs'
    : value.resourceRequired ? 'Resurs nije dodeljen' : 'Usluga ne zahteva resurs'
  const resourceIdentification = [value.resourceCode, resource?.areaName].filter(Boolean).join(' · ')
  const duration = value.durationMinutes ?? Math.round((Date.parse(value.endTime) - Date.parse(value.startTime)) / 60000)

  return <>
    <div className="gm-calendar-detail-identity">
      <span className="gm-calendar-detail-symbol"><ResourceIcon type={resource?.type} /></span>
      <div><h3>{value.serviceName}</h3>
        <small>{[value.resourceCode, resourceName].filter(Boolean).join(' · ')}</small></div>
      <Badge tone={reservationTones[value.status]}>{reservationLabels[value.status]}</Badge>
    </div>
    <Card className="gm-calendar-detail-slot" aria-label="Termin rezervacije">
      <div>
        <small><ReservationIcon /> <time dateTime={value.startTime}>{reservationDate.format(new Date(value.startTime))}</time></small>
        <strong>{formatBusinessTime(value.startTime)} – {formatBusinessIntervalEnd(value.startTime, value.endTime, locale)}</strong>
      </div>
      <div><small><ReservationIcon kind="clock" /> Trajanje</small><strong>{duration} min</strong></div>
    </Card>
    <section className="gm-calendar-detail-section">
      <h3><ReservationIcon kind="users" /> Klijent</h3>
      <div className="gm-calendar-detail-row">
        <span className="gm-calendar-detail-avatar" aria-hidden="true">{accountInitials(value.customerName || '')}</span>
        <div><strong>{value.customerName || 'Klijent nije naveden'}</strong>
          {value.customerContact && <small>{value.customerContact}</small>}</div>
      </div>
    </section>
    <section className="gm-calendar-detail-section">
      <h3><ReservationIcon kind="pin" /> Resurs i lokacija</h3>
      <div className="gm-calendar-detail-row"><ResourceIcon type={resource?.type} />
        <div><strong>{resourceName}</strong>{resourceIdentification && <small>{resourceIdentification}</small>}</div>
      </div>
      <div className="gm-calendar-detail-row"><ReservationIcon kind="pin" />
        <div><small>Lokacija</small>{value.locationName || 'Lokacija nije dodeljena'}</div>
      </div>
      <div className="gm-calendar-detail-row"><ReservationIcon kind="users" />
        <div><small>Zaposleni</small>{value.employeeName || 'Zaposleni nije dodeljen'}</div>
      </div>
    </section>
    {!value.readOnly && value.note?.trim() && <section className="gm-calendar-detail-section">
      <h3><ReservationIcon kind="note" /> Napomena</h3>
      <p className="gm-calendar-detail-note">{value.note}</p>
    </section>}
  </>
}

export function CalendarReservationHistory({ value }: { value: ReservationDetail }) {
  const history = [...value.history].sort((a, b) => Date.parse(b.occurredAt) - Date.parse(a.occurredAt))
  return <section className="gm-calendar-detail-section">
      <h3><ReservationIcon kind="clock" /> Istorija rezervacije</h3>
      <ol className="gm-calendar-detail-timeline">
        {history.map((item, index) => {
          const tone = item.toStatus === 'CONFIRMED' ? 'success' : item.toStatus === 'CANCELLED' ? 'danger' : reservationTones[item.toStatus]
          return <li key={`${item.occurredAt}-${index}`}>
            <span className="gm-calendar-detail-marker" data-tone={tone}><ReservationIcon kind={statusIcon[item.toStatus]} /></span>
            <div><strong>{reservationLabels[item.toStatus]}</strong>
              <small><time dateTime={item.occurredAt}>{formatBusinessDateTime(item.occurredAt, false, locale)}</time></small>
              <small>Prethodni status: {reservationLabels[item.fromStatus]}</small>
              {item.reason && <small>Razlog: {item.reason}</small>}</div>
          </li>
        })}
        {value.createdAt && <li>
          <span className="gm-calendar-detail-marker"><ReservationIcon /></span>
          <div><strong>Rezervacija je kreirana</strong>
            <small><time dateTime={value.createdAt}>{formatBusinessDateTime(value.createdAt, false, locale)}</time></small></div>
        </li>}
      </ol>
  </section>
}

export function CalendarReservationUpdated({ updatedAt }: { updatedAt: string }) {
  if (!updatedAt) return null
  return <div className="gm-calendar-detail-updated"><ReservationIcon kind="info" />
    <small>Poslednja izmena · <time dateTime={updatedAt}>{formatBusinessDateTime(updatedAt, false, locale)}</time></small>
  </div>
}
