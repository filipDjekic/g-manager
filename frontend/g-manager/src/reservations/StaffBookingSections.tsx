import { useId, type ReactNode } from 'react'
import { Alert, Badge, Button, Card, ErrorState, Input, Select } from '../components/ui'
import { ResourceIcon } from '../resources/ResourceIcon'
import type { BookingResource } from '../types/resource.types'
import { ReservationIcon } from './ReservationIcon'
import { ReservationTimePicker } from './ReservationTimePicker'
import { validTime } from './ReservationTimePicker.model'
import { bookingConflictReason, reservationApiErrorMessage as apiErrorMessage } from './bookingConflictReason'
import { formatBusinessIntervalEnd } from './dateTime'
import { durationLabel, formatBusinessDateTime, intervalLabels, localRange, type useStaffBooking } from './useStaffBooking'

type Booking = ReturnType<typeof useStaffBooking>

export function BookingSection({ title, description, icon, children }: {
  title: string; description?: string; icon: ReactNode; children: ReactNode
}) {
  const id = useId()
  return <Card className="reservation-booking-section" aria-labelledby={id}>
    <header className="reservation-section-heading">
      <span className="reservation-section-icon">{icon}</span>
      <div><h3 id={id}>{title}</h3>{description && <p>{description}</p>}</div>
    </header>
    {children}
  </Card>
}

function isRestricted(resource: BookingResource) {
  return resource.unavailabilityReason === 'Resource or location is inactive or not bookable'
    || resource.unavailabilityReason === 'Station is unavailable for booking'
}

function resourceStatus(resource: BookingResource, checked: boolean) {
  if (!checked) return { label: 'Neproveren', tone: 'neutral' } as const
  if (resource.available) return { label: 'Slobodan', tone: 'success' } as const
  const reason = resource.unavailabilityReason
  if (reason === 'Resource is unavailable at this time' || reason === 'Resource has a reservation at this time'
    || reason === 'Resource has an active gaming session' || reason === 'Resource is assigned and waiting for login') return { label: 'Zauzet', tone: 'warning' } as const
  return { label: 'Nedostupan', tone: 'danger' } as const
}

export function BookingResourceSection({ booking }: { booking: Booking }) {
  const { resourceId, setResourceId, resource, compatible, intervalChecked, options, plan, locationId, areaId,
    service, blocked, validScope, rules, needsResource, settings } = booking
  const checked = intervalChecked && !!options.data && !options.error && validScope
  const automatic = needsResource && !resourceId
  const assigned = automatic && checked && !plan.error && plan.data?.available
    ? compatible.find(item => item.id === plan.data?.resourceId) : undefined
  const knownResource = rules?.resources.find(item => item.id === resourceId && item.locationId === locationId && item.areaId === areaId)
  const shown = resource ?? assigned ?? knownResource
  const status = shown && resourceStatus(shown, checked && !!(resource || assigned))
  return <BookingSection title="Resurs" icon={<ResourceIcon type="GAMING_PC" />}>
    <div className="reservation-resource-layout">
      <label>Fizički resurs
        <Select aria-label="Gaming računar / PlayStation / drugi resurs"
          disabled={blocked || !service || options.isFetching || !validScope || !!options.error}
          value={resourceId} onChange={event => setResourceId(event.target.value)}>
          <option value="">{needsResource ? 'Automatska dodela slobodnog resursa' : 'Bez fizičkog resursa'}</option>
          {resourceId && !compatible.some(item => item.id === resourceId) &&
            <option value={resourceId} disabled>{knownResource?.name ?? 'Prethodno izabrani resurs'}</option>}
          {compatible.map(item => {
            const state = resourceStatus(item, checked)
            return <option key={item.id} value={item.id} disabled={isRestricted(item)}>
              {item.code} · {item.name} · {state.label}
            </option>
          })}
        </Select>
      </label>
      <Card as="div" padding="none" className="reservation-resource-card" aria-live="polite">
        <span className="reservation-section-icon"><ResourceIcon type={shown?.type} /></span>
        <div>
          <strong>{shown?.name ?? (automatic ? 'Automatska dodela' : resourceId ? 'Izabrani resurs' : 'Bez izabranog resursa')}</strong>
          <small>{shown ? `${shown.code}${assigned ? ' · predlog dodele' : ''}`
            : automatic ? 'Slobodan resurs iz izabrane zone' : resourceId ? 'Proverite dostupne opcije' : 'Fizički resurs nije izabran'}</small>
        </div>
        {status && <Badge tone={status.tone}>{status.label}</Badge>}
        {shown && status && (status.tone === 'danger' || status.tone === 'warning') &&
          <p>{bookingConflictReason(shown.unavailabilityReason)}</p>}
      </Card>
    </div>
    {(options.error || settings.error) && <ErrorState message={apiErrorMessage(options.error || settings.error, 'Resurse i pravila trajanja nije moguće učitati.')}
      action={<Button variant="secondary" type="button" onClick={() => { void options.refetch(); void settings.refetch() }}>Pokušaj ponovo</Button>} />}
    {rules && needsResource && validScope && options.data && !options.error && !compatible.length &&
      <Alert tone="warning">U izabranoj zoni nema kompatibilnih resursa kojima možete upravljati.</Alert>}
  </BookingSection>
}

export function BookingTimeSection({ booking }: { booking: Booking }) {
  const { range, setRange, changeStart, resourceId, rules, service, blocked, today, start, duration, options,
    inputError, errorField, nearestEnd, minimum, validScope, validResource, plan, applyAlternative } = booking
  const id = useId()
  const error = (field: typeof errorField) => (service || field === 'date') && errorField === field ? inputError : ''
  const intervals = rules && validScope && validResource && resourceId && !plan.error ? plan.data?.intervals : undefined
  const checking = !inputError && validScope && (options.isFetching || plan.isFetching)
  const availability = !service ? 'Izaberite uslugu za proveru dostupnosti.'
    : !validScope ? 'Izaberite lokal i zonu za proveru dostupnosti.'
      : inputError ? 'Unesite ispravan vremenski interval za proveru dostupnosti.'
        : checking ? 'Provera dostupnosti celog intervala…'
          : !validResource ? 'Izaberite kompatibilan resurs za proveru dostupnosti.'
            : plan.data?.available ? 'Izabrani period je dostupan. Pre čuvanja će biti ponovo proveren.'
              : plan.data ? bookingConflictReason(plan.data.reason) : 'Dostupnost intervala još nije proverena.'
  return <BookingSection title="Termin" icon={<ReservationIcon kind="clock" />}>
    <div className="reservation-interval-fields">
      <div className="reservation-date-field">
        <label>Datum rezervacije
          <Input aria-label="Datum rezervacije" type="date" required min={today} disabled={blocked} value={range.date}
            aria-invalid={!!error('date') || undefined} aria-describedby={error('date') ? `${id}-date` : undefined}
            onClick={event => { try { event.currentTarget.showPicker?.() } catch { /* native keyboard fallback */ } }}
            onChange={event => changeStart({ date: event.target.value })} />
        </label>
        {error('date') && <p id={`${id}-date`} className="reservation-field-error" role="alert">{error('date')}</p>}
      </div>
      <div className="reservation-date-field">
        <label>Datum završetka
          <Input aria-label="Datum završetka" type="date" required min={range.date || today} disabled={blocked || !rules?.variableDuration}
            value={range.endDate} aria-invalid={!!error('endDate') || undefined}
            aria-describedby={error('endDate') ? `${id}-end-date` : undefined}
            onChange={event => { const endDate = event.target.value; setRange(current => ({ ...current, endDate, endInstant: undefined })) }} />
        </label>
        {error('endDate') && <p id={`${id}-end-date`} className="reservation-field-error" role="alert">{error('endDate')}</p>}
      </div>
      <ReservationTimePicker label="Vreme početka" value={range.from} disabled={blocked || !service}
        error={error('from')} onChange={from => changeStart({ from })} />
      <ReservationTimePicker label="Vreme završetka" value={range.to} disabled={blocked || !rules?.variableDuration}
        error={error('to')} onChange={to => setRange(current => ({ ...current, to, endInstant: undefined }))} />
    </div>
    {rules && <p className="reservation-booking-help">{rules.variableDuration
      ? `Dozvoljeno trajanje je od ${rules.minimumDurationMinutes} do ${rules.maximumDurationMinutes} min. Vreme možete uneti ručno ili izabrati preko sata.`
      : `Usluga ima fiksno trajanje od ${rules.defaultDurationMinutes} min.`} Poslovna zona je Beograd.</p>}
    {error('to') && rules?.variableDuration && nearestEnd && (duration < minimum || !validTime(range.to)) &&
      <Button className="reservation-time-correction" type="button" size="small" variant="secondary" disabled={blocked}
        onClick={() => setRange(localRange(start, nearestEnd))}>Postavi kraj na {formatBusinessDateTime(nearestEnd)}</Button>}
    <div className="reservation-duration-note" aria-live="polite">
      <span><ReservationIcon kind="clock" /> Ukupno trajanje</span>
      <strong>{duration > 0 ? durationLabel(duration) : '—'}</strong>
    </div>
    <section className="reservation-booking-availability" aria-label="Dostupnost celog intervala">
      {plan.error && validScope && validResource && !inputError
        ? <ErrorState message={apiErrorMessage(plan.error, 'Dostupnost nije moguće proveriti.')}
          action={<Button variant="secondary" type="button" onClick={() => void plan.refetch()}>Pokušaj ponovo</Button>} />
        : <Alert tone={inputError || !validScope || !validResource || !plan.data || checking
          ? 'info' : plan.data.available ? 'success' : 'warning'}>
          {availability}
        </Alert>}
      {!inputError && validScope && validResource && !plan.error && !checking && plan.data && !plan.data.available
        && plan.data.alternatives.length > 0 && <div className="reservation-alternatives">
          <span>Dostupne alternative za isto trajanje:</span>
          {plan.data.alternatives.map(item => <Button key={item.startTime} type="button" size="small" variant="secondary" disabled={blocked}
            onClick={() => applyAlternative(item)}>{formatBusinessDateTime(item.startTime)} – {formatBusinessIntervalEnd(item.startTime, item.endTime, 'sr-Latn-RS')}</Button>)}
        </div>}
    </section>
    {!!intervals?.length && <section className="reservation-day-schedule" aria-label="Zauzetost resursa za izabrani dan">
      <h4>Zauzetost resursa za izabrani dan</h4>
      <div className="reservation-timeline" aria-hidden="true">
        {intervals.map(item => <span key={item.startTime} data-status={item.status}
          style={{ flexGrow: Date.parse(item.endTime) - Date.parse(item.startTime) }} />)}
      </div>
      <ol>{intervals.map(item => <li key={item.startTime} data-status={item.status}>
        <span>{intervalLabels[item.status]}</span>
        <span><time dateTime={item.startTime}>{formatBusinessDateTime(item.startTime)}</time> – <time dateTime={item.endTime}>
          {formatBusinessIntervalEnd(item.startTime, item.endTime, 'sr-Latn-RS')}</time></span>
      </li>)}</ol>
    </section>}
  </BookingSection>
}
