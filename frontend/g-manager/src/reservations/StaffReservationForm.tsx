import { useEffect, useRef, useState } from 'react'
import { Alert, Button, Card, EmptyState, ErrorState, Input, Modal, Select, Skeleton, Textarea } from '../components/ui'
import type { RecurrenceConflictPolicy, RecurrenceFrequency } from '../types/reservation.types'
import { CustomerPicker } from './CustomerPicker'
import { RecurrencePreviewPanel, RecurrenceResultPanel } from './RecurrencePreviewPanel'
import { ReservationIcon } from './ReservationIcon'
import { BookingResourceSection, BookingSection, BookingTimeSection } from './StaffBookingSections'
import { reservationApiErrorMessage as apiErrorMessage } from './bookingConflictReason'
import { formatBusinessIntervalEnd } from './dateTime'
import { durationLabel, formatBusinessDateTime, useStaffBooking, type StaffBookingProps } from './useStaffBooking'
import './reservations.css'

const noteLimit = 500

export function StaffReservationForm(props: StaffBookingProps) {
  const { onClose, onCreated } = props
  const booking = useStaffBooking(props)
  const {
    formId, customerId, setCustomerId, customerName, setCustomerName, serviceId, setServiceId,
    employeeId, setEmployeeId, locationId, setLocationId, areaId, setAreaId, setResourceId,
    note, setNote, review, setReview, repeat, setRepeat, frequency, setFrequency, interval, setInterval,
    occurrences, setOccurrences, conflictPolicy, setConflictPolicy, seriesResult, submittingRef, initializedServiceRef,
    services, service, customer, gaming, employees, locations, areas, scope, needsResource, start, end, inputError,
    duration, resource, preview, frozen, create, blocked, dismiss, areaName, canSubmit, submitIssue,
  } = booking
  const reviewHeading = useRef<HTMLHeadingElement>(null)
  const result = useRef<HTMLDivElement>(null)
  const [advancedOpen, setAdvancedOpen] = useState(false)
  useEffect(() => { (seriesResult ? result.current : reviewHeading.current)?.focus() }, [review, seriesResult])
  const footerStatus = create.isPending ? 'Kreiranje rezervacije je u toku…' : frozen
    ? 'Ishod prethodnog zahteva nije potvrđen. Ponovite isti zahtev.' : !canSubmit ? submitIssue : ''

  const recurrencePreview = repeat && <section aria-label="Dostupnost ponavljajućih termina">
    {preview.isFetching ? <Skeleton lines={3} label="Provera termina serije" />
      : preview.error ? <ErrorState message={apiErrorMessage(preview.error, 'Pregled serije nije dostupan.')}
        action={<Button variant="secondary" type="button" onClick={() => void preview.refetch()}>Pokušaj ponovo</Button>} />
        : preview.data ? <RecurrencePreviewPanel preview={preview.data} policy={conflictPolicy} locale="sr-Latn-RS" />
          : <p className="reservation-booking-help">Unesite klijenta, uslugu, zaposlenog i termin za pregled serije.</p>}
  </section>

  return <>{dismiss.confirmationDialog}<Modal size="wide" open closeDisabled={blocked}
    title="Nova rezervacija" titleIcon={<span className="reservation-section-icon"><ReservationIcon /></span>}
    description="Kreirajte novu rezervaciju za klijenta, uslugu, resurs i termin."
    className="reservation-create-dialog" onClose={dismiss.close}
    footer={<div className="reservation-create-footer">
      {!seriesResult && <p className="reservation-submit-status" id={`${formId}-status`} role="status">{footerStatus}</p>}
      <div className="ui-actions dialog-actions reservation-create-actions">
        {seriesResult ? <>
          <Button variant="secondary" type="button" onClick={onClose}>Zatvori</Button>
          <Button type="button" onClick={() => onCreated(seriesResult.created[0].id,
            `Kreirano ${seriesResult.created.length}, preskočeno ${seriesResult.skipped.length} termina.`)}>Otvori kreiranu rezervaciju</Button>
        </> : <>
          <Button type="button" variant="secondary" disabled={blocked} onClick={dismiss.close}>Otkaži</Button>
          {review && !blocked && <Button type="button" variant="secondary" onClick={() => setReview(false)}>Izmeni podatke</Button>}
          <Button type="submit" form={formId} loading={create.isPending} disabled={!canSubmit && !frozen}
            aria-describedby={footerStatus ? `${formId}-status` : undefined}>
            {!create.isPending && <ReservationIcon />}
            {frozen ? 'Ponovi isti zahtev' : !repeat || review ? 'Kreiraj rezervaciju' : 'Pregled serije'}
          </Button>
        </>}
      </div>
    </div>}>
    {seriesResult ? <div ref={result} tabIndex={-1}>
      <RecurrenceResultPanel result={seriesResult} locale="sr-Latn-RS" />
    </div> : <form id={formId} className="ui-form-grid reservation-create-form" onSubmit={event => {
      event.preventDefault()
      if (submittingRef.current || create.isPending || (!canSubmit && !frozen)) return
      if (repeat && !review) { setReview(true); return }
      submittingRef.current = true
      create.mutate()
    }}>
      {create.error && <ErrorState message={apiErrorMessage(create.error, 'Rezervaciju nije moguće kreirati.')} />}
      {scope.error && <ErrorState message="Dodele stanica nisu dostupne."
        action={<Button variant="secondary" type="button" onClick={() => void scope.refetch()}>Pokušaj ponovo</Button>} />}
      {needsResource && scope.data && !scope.data.allResources && !scope.data.resourceIds.length &&
        <EmptyState title="Nemate dodeljene stanice" description="Administrator treba da vam dodeli stanicu pre kreiranja rezervacije." />}
      {!review ? <>
        <BookingSection title="Osnovne informacije" description="Izaberite klijenta, uslugu, zaposlenog i mesto rezervacije."
          icon={<ReservationIcon kind="users" />}>
          <CustomerPicker value={customerId} required disabled={blocked} onChange={(id, name) => {
            setCustomerId(id)
            setCustomerName(name ?? '')
          }} />
          <div className="reservation-booking-grid">
            <label>Usluga
              <Select required disabled={blocked || services.isLoading || !!services.error} value={serviceId} onChange={event => {
                initializedServiceRef.current = ''
                setServiceId(event.target.value)
                setResourceId('')
              }}>
                <option value="">Izaberite uslugu</option>
                {services.data?.map(item => <option key={item.id} value={item.id}>
                  {item.name}{item.durationMinutes ? ` · ${item.durationMinutes} min` : ''}
                </option>)}
              </Select>
            </label>
            {!gaming && <label>Zaposleni
              <Select disabled={blocked || employees.isLoading || !!employees.error} value={employeeId} onChange={event => setEmployeeId(event.target.value)}>
                <option value="">Automatska dodela zaposlenog</option>
                {employees.data?.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
              </Select>
            </label>}
            {services.error && <div className="reservation-booking-wide"><ErrorState message="Usluge nisu dostupne."
              action={<Button variant="secondary" type="button" onClick={() => void services.refetch()}>Pokušaj ponovo</Button>} /></div>}
            {!gaming && employees.error && <div className="reservation-booking-wide"><ErrorState message="Zaposleni nisu dostupni."
              action={<Button variant="secondary" type="button" onClick={() => void employees.refetch()}>Pokušaj ponovo</Button>} /></div>}
            <label>Lokal
              <Select required={needsResource} disabled={blocked || locations.isLoading || !!locations.error} value={locationId}
                onChange={event => { setLocationId(event.target.value); setAreaId(''); setResourceId('') }}>
                <option value="">{needsResource ? 'Izaberite lokal' : 'Bez određenog lokala'}</option>
                {locations.data?.filter(item => item.active).map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
              </Select>
            </label>
            <label>Zona
              <Select required={needsResource} disabled={blocked || !locationId || areas.isFetching || !!areas.error} value={areaId}
                onChange={event => { setAreaId(event.target.value); setResourceId('') }}>
                <option value="">{needsResource ? 'Izaberite zonu' : 'Bez određene zone'}</option>
                {areas.data?.filter(item => item.active).map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
              </Select>
            </label>
            {(locations.error || areas.error) && <div className="reservation-booking-wide"><ErrorState message="Lokal ili zone nije moguće učitati."
              action={<Button variant="secondary" type="button" onClick={() => {
                void locations.refetch()
                if (locationId) void areas.refetch()
              }}>Pokušaj ponovo</Button>} /></div>}
          </div>
        </BookingSection>
        <BookingResourceSection booking={booking} />
        <BookingTimeSection booking={booking} />
        <BookingSection title="Napomena i dodatne opcije" icon={<ReservationIcon kind="filter" />}>
          <div className="reservation-note-field">
            <div><label htmlFor={`${formId}-note`}>Napomena</label><small id={`${formId}-note-limit`}>{note.length} / {noteLimit}</small></div>
            <Textarea id={`${formId}-note`} aria-describedby={`${formId}-note-limit`} rows={3} maxLength={noteLimit} disabled={blocked}
              value={note} onChange={event => setNote(event.target.value)} />
          </div>
          <details className="ui-advanced-filters reservation-recurrence-options" open={advancedOpen}
            onToggle={event => setAdvancedOpen(event.currentTarget.open)}>
            <summary>Ponavljanje i napredne opcije</summary>
            <fieldset className="reservation-repeat-fields">
              <legend>Ponavljanje termina</legend>
              <label className="checkbox-field">
                <Input type="checkbox" disabled={blocked} checked={repeat} onChange={event => setRepeat(event.target.checked)} /> Ponavljajuća rezervacija
              </label>
              {repeat && <>
                <p className="reservation-booking-help">Izaberite zaposlenog. Automatska dodela resursa važi za izabranu zonu u svim terminima.</p>
                <label>Učestalost
                  <Select disabled={blocked} value={frequency} onChange={event => setFrequency(event.target.value as RecurrenceFrequency)}>
                    <option value="WEEKLY">Nedeljno</option><option value="MONTHLY">Mesečno</option>
                  </Select>
                </label>
                <label>Interval
                  <Input type="number" min={1} max={4} required disabled={blocked} value={interval} onChange={event => setInterval(Number(event.target.value))} />
                </label>
                <label>Broj termina
                  <Input type="number" min={2} max={20} required disabled={blocked} value={occurrences} onChange={event => setOccurrences(Number(event.target.value))} />
                </label>
                <label>Konflikti
                  <Select disabled={blocked} value={conflictPolicy} onChange={event => setConflictPolicy(event.target.value as RecurrenceConflictPolicy)}>
                    <option value="ALL_OR_NOTHING">Kreiraj samo ako su svi termini slobodni</option>
                    <option value="SKIP_CONFLICTS">Preskoči zauzete termine</option>
                  </Select>
                </label>
              </>}
            </fieldset>
            {recurrencePreview}
          </details>
        </BookingSection>
      </> : <>
        <Card className="reservation-review">
          <h3 ref={reviewHeading} tabIndex={-1}>Pregled pre kreiranja</h3>
          <p><strong>Klijent</strong>{customer.data?.customer.name ?? customerName}</p>
          <p><strong>Usluga</strong>{service?.name}</p>
          {!gaming && <p><strong>Zaposleni</strong>{employees.data?.find(item => item.id === employeeId)?.name ?? 'Automatska dodela zaposlenog'}</p>}
          <p><strong>Lokal</strong>{locations.data?.find(item => item.id === locationId)?.name ?? 'Bez određenog lokala'}</p>
          <p><strong>Zona</strong>{areaName ?? 'Bez određene zone'}</p>
          <p><strong>Resurs</strong>{resource ? `${resource.code} · ${resource.name}`
            : needsResource ? 'Automatska dodela slobodnog resursa u izabranoj zoni' : 'Bez fizičkog resursa'}</p>
          <p><strong>Početak</strong>{start && formatBusinessDateTime(start)}</p>
          <p><strong>Kraj</strong>{end && formatBusinessDateTime(end)}</p>
          <p><strong>Ukupno trajanje</strong>{durationLabel(duration)}</p>
          {note && <p><strong>Napomena</strong>{note}</p>}
        </Card>
        {recurrencePreview}
      </>}
      {!repeat && !inputError && start && end && service && customerName && <Alert className="reservation-booking-summary">
        <strong>{customerName} · {service.name}</strong>
        <span>{formatBusinessDateTime(start)} – {formatBusinessIntervalEnd(start, end, 'sr-Latn-RS')} · {durationLabel(duration)}</span>
        <small>Rezervacija čeka potvrdu osoblja.</small>
      </Alert>}
    </form>}
  </Modal></>
}
