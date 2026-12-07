import { useId, useMemo, useState, type MouseEvent } from 'react'
import { Badge, Button, Pagination, TableShell } from '../components/ui'
import { reservationLabels, reservationTones } from '../components/ui/statusPresentation'
import type { CalendarReservation } from '../types/reservation.types'
import { eventTime, parseDate } from './calendarModel'

const dateFormat = new Intl.DateTimeFormat('sr-Latn-RS', { dateStyle: 'full', timeZone: 'UTC' })
const pageSizes = [5, 10, 20]

export function CalendarMonthReservations({ date, reservations, pageSize, onPageSizeChange, onOpen }: {
  date: string
  reservations: CalendarReservation[]
  pageSize: number
  onPageSizeChange: (size: number) => void
  onOpen: (id: string, event: MouseEvent<HTMLButtonElement>) => void
}) {
  const headingId = useId()
  const [page, setPage] = useState(0)
  const sorted = useMemo(() => [...reservations].sort((a, b) =>
    Date.parse(a.startTime) - Date.parse(b.startTime) || a.id.localeCompare(b.id)), [reservations])
  const total = sorted.length
  const totalPages = Math.max(1, Math.ceil(total / pageSize))
  const first = Math.min(page, totalPages - 1) * pageSize

  return <section className="gm-calendar-month-agenda" aria-labelledby={headingId}>
    <h3 id={headingId}><time dateTime={date}>{dateFormat.format(parseDate(date))}</time> · Rezervacije ({total})</h3>
    {total === 0 ? <p>Nema rezervacija za izabrani datum.</p> :
      <TableShell label="Rezervacije za izabrani datum">
        <table className="ui-data-table gm-calendar-month-table">
          <thead><tr>
            <th scope="col">Vreme početka i završetka</th>
            <th scope="col">Klijent</th>
            <th scope="col">Usluga</th>
            <th scope="col">Trajanje</th>
            <th scope="col">Dodeljeni resurs</th>
            <th scope="col">Zaposleni</th>
            <th scope="col">Status rezervacije</th>
            <th scope="col">Akcije</th>
          </tr></thead>
          <tbody>{sorted.slice(first, first + pageSize).map(item => {
            const duration = Math.round((Date.parse(item.endTime) - Date.parse(item.startTime)) / 60_000)
            const resource = [item.resourceCode, item.resourceName].filter(Boolean).join(' · ')
            return <tr key={item.id}>
              <td>{eventTime(item, true)}</td>
              <th scope="row">{item.customerName}</th>
              <td>{item.serviceName}</td>
              <td className="gm-calendar-month-duration">{duration} min</td>
              <td>{resource || 'Bez dodeljenog resursa'}</td>
              <td>{item.employeeName || '—'}</td>
              <td className={`gm-calendar-status-${item.status.toLowerCase()}`}>
                <Badge tone={reservationTones[item.status]}>{reservationLabels[item.status]}</Badge>
                {item.readOnly && <small>Samo pregled</small>}
              </td>
              <td><Button size="small" variant="secondary" aria-label={`Detalji rezervacije za ${item.customerName}`}
                onClick={event => onOpen(item.id, event)}>Detalji</Button></td>
            </tr>
          })}</tbody>
        </table>
      </TableShell>}
    <Pagination label="Stranice rezervacija za izabrani datum" page={page} totalPages={totalPages}
      totalElements={total} pageSize={pageSize} pageSizes={pageSizes} onPageChange={setPage}
      onPageSizeChange={size => { setPage(0); onPageSizeChange(size) }} />
  </section>
}
