import { reservationLabels } from '../components/ui/statusPresentation'
import { todayInBusinessZone } from '../reservations/dateTime'
import type { CalendarReservation } from '../types/reservation.types'
import { dateLabel, monthDays, parseDate, weekdays } from './calendarModel'

export function CalendarMonth({month, selected, byDay, onSelect}: {
  month: string; selected: string; byDay: Record<string,CalendarReservation[]>
  onSelect: (day: string) => void
}) {
  const today = todayInBusinessZone()
  return <div className="gm-calendar-month">
    <div className="gm-calendar-month-grid">
      {weekdays.map(day => <span className="gm-calendar-weekday" key={day}>{day}</span>)}
      {monthDays(month).map(day => {
        const events = byDay[day] ?? [], statuses = [...new Set(events.map(item => item.status))]
        return <button type="button" key={day} aria-pressed={day === selected} aria-current={day === today ? 'date' : undefined}
          aria-label={`${dateLabel(day,true)}, ${events.length} rezervacija${statuses.length ? `, ${statuses.map(status => reservationLabels[status]).join(', ')}` : ''}`}
          className={`gm-calendar-date${day === today ? ' is-today' : ''}${day === selected ? ' is-selected' : ''}${day.slice(0,7) !== month.slice(0,7) ? ' is-outside' : ''}`}
          onClick={() => onSelect(day)}><span>{parseDate(day).getUTCDate()}</span>
          <small>{events.length ? `${events.length} rez.` : ''}</small>
          <span className="gm-calendar-dots" aria-hidden="true">{statuses.map(status => <i key={status} className={`gm-calendar-status-${status.toLowerCase()}`} />)}</span>
        </button>
      })}
    </div>
  </div>
}
