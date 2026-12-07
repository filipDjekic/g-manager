import { StartSessionDialog } from '../gaming/StartSessionDialog'
import { useServerNow } from '../gaming/useServerNow'
import { useAuthStore } from '../auth/authStore'
import { hasCapability } from '../auth/capabilities'
import { CalendarReservationHistory, CalendarReservationOverview, CalendarReservationUpdated, type CalendarResourceDetails } from '../calendar/CalendarReservationDetails'
import { reservationArrival } from './reservationArrival'
import { useDirtyGuard } from '../forms/useDirtyGuard'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useEffect, useRef, useState, type RefObject } from 'react'
import { apiErrorMessage } from '../api/client'
import { resourceApi } from '../api/resourceApi'
import { reservationApi } from '../api/reservationApi'
import { ActionDialog } from '../components/ui/ActionDialog'
import { Badge, Button, Drawer, ErrorState, Modal, Skeleton, Select, Alert } from '../components/ui'
import { reservationLabels as labels, reservationTones } from '../components/ui/statusPresentation'
import { queryKeys } from '../query/queryKeys'
import { ReservationEditForm } from './ReservationEditForm'
import { formatBusinessDateTime as formatDateTime, formatBusinessIntervalEnd, formatBusinessTime } from './dateTime'
import type { ReservationDetailAction, ReservationStatus } from '../types/reservation.types'
import { ReservationIcon } from './ReservationIcon'
import { reservationActionLabels as actionLabels } from './ReservationIcon.model'
import './reservations.css'
import { CalendarClock, ReservationServiceMedia } from './customer/customerPresentation'
import { customerDate, customerReservationError, useReservationArea } from './customer/customerPresentation.model'

type ReservationDetailsProps = {
  reservationId: string | null
  onClose: () => void
  onChanged?: () => void | Promise<void>
  initialAction?: ReservationDetailAction
  appearance?: 'operations' | 'calendar' | 'customer'
  resourceDetails?: Record<string, CalendarResourceDetails>
  returnFocusRef?: RefObject<HTMLElement | null>
}
export function ReservationDetailsDrawer(props: ReservationDetailsProps) {
  return <ReservationDetailsContent key={props.reservationId??'closed'} {...props}/>
}
function ReservationDetailsContent({ reservationId, onClose, onChanged, initialAction, appearance, resourceDetails, returnFocusRef }: ReservationDetailsProps) {
  const isCalendar = appearance === 'calendar'
  const isCustomer = appearance === 'customer', isModal = isCustomer
  const errorMessage = isCustomer ? customerReservationError : apiErrorMessage
  const formatBusinessDateTime = (instant: string) => formatDateTime(instant, false, appearance ? 'sr-Latn-RS' : 'sr-RS')
  const client = useQueryClient()
  const actor = useAuthStore(state => state.user)
  const [realizeOpen, setRealizeOpen] = useState(false)
  const [action, setAction] = useState<ReservationStatus | null>(null)
  const [editId,setEditId]=useState<string|null>(null)
  const [editBusy,setEditBusy]=useState(false)
  const [requestedAction, setRequestedAction] = useState(initialAction)
  const assignment = useRef<HTMLElement>(null)
  const editSection = useRef<HTMLDivElement>(null)
  useEffect(() => {
    if ((!isModal && !isCalendar) || !editId) return
    editSection.current?.scrollIntoView({block:'nearest'})
    editSection.current?.querySelector<HTMLInputElement>('input')?.focus({preventScroll:true})
  },[isModal,isCalendar,editId])
  const detail = useQuery({
    queryKey: queryKeys.reservationDetail(reservationId ?? ''),
    queryFn: () => reservationApi.detail(reservationId!),
    enabled: Boolean(reservationId),refetchInterval:15000,
  })
  const transition = useMutation({
    mutationFn: ({ next, note }: { next: ReservationStatus; note?: string }) => {
      const value = detail.error ? undefined : detail.data
      if(!value || !value.allowedActions.includes(next))throw new Error('Ovlašćenje za ovu akciju više nije dostupno.')
      return reservationApi.changeStatus(value, next, note)
    },
    onSuccess: async () => {
      setAction(null)
      await Promise.all([
        client.invalidateQueries({ queryKey: ['reservations'] }),
        Promise.resolve(onChanged?.()),
      ])
    },
    onError: async () => { await Promise.all([detail.refetch(),client.invalidateQueries({queryKey:['reservations']})]) },
  })
  const [resourceChoice, setResourceChoice] = useState<{ reservationId: string; resourceId: string } | null>(null)
  const value = detail.error ? undefined : detail.data
  const now = useServerNow(detail.data?.serverTime)
  const arrival = value ? reservationArrival(value,now) : undefined
  const canRealize = !isCustomer && value?.canManage && !value.readOnly && hasCapability(actor,'GAMING_SESSION_START')
    && hasCapability(actor,'RESERVATION_CHANGE_STATUS') && (arrival === 'ready' || arrival === 'late')
  const customerArea = useReservationArea(isCustomer ? value?.serviceId : undefined, isCustomer ? value?.resourceId : undefined)
  useEffect(() => {
    if (!requestedAction || !value || detail.isFetching) return
    if (!value.readOnly) {
      // A deep-linked action can be applied only after the authorized reservation detail has arrived.
      // eslint-disable-next-line react-hooks/set-state-in-effect
      if (requestedAction === 'EDIT' && value.canEdit) setEditId(value.id)
      else if (requestedAction === 'ASSIGN_RESOURCE' && value.canAssignResource) {
        assignment.current?.scrollIntoView({ block: 'nearest' }); assignment.current?.focus({ preventScroll: true })
      } else if (requestedAction !== 'EDIT' && requestedAction !== 'ASSIGN_RESOURCE' && requestedAction !== 'REALIZE' && value.allowedActions.includes(requestedAction)) setAction(requestedAction)
    }
    setRequestedAction(undefined)
  }, [requestedAction, value, detail.isFetching])
  const resourceId = resourceChoice?.reservationId === reservationId ? resourceChoice.resourceId : ''
  const resourceOptions = useQuery({
    queryKey: ['reservation-resource-options', reservationId, value?.serviceId, value?.startTime, value?.endTime],
    queryFn: () => resourceApi.bookingOptions({ serviceId: value!.serviceId!, start: value!.startTime, end: value!.endTime }),
    enabled: Boolean(value?.serviceId && value?.resourceRequired && value?.canAssignResource), retry: false,
  })
  const assign = useMutation({
    mutationFn: () => reservationApi.assignResource(detail.data!, resourceId),
    onSuccess: async () => {
      setResourceChoice(null)
      await Promise.all([client.invalidateQueries({ queryKey: ['reservations'] }), Promise.resolve(onChanged?.())])
    },
    onError: async () => { await Promise.all([detail.refetch(),resourceOptions.refetch()]) },
  })
  const title = value && !isCalendar ? `${value.serviceName} · ${formatBusinessDateTime(value.startTime)}` : 'Detalji rezervacije'
  const busy = transition.isPending || assign.isPending || editBusy
  useDirtyGuard(busy, { pending: busy })
  const canAssign = value?.resourceRequired && !value.resourceId && value.canAssignResource
  const canOpenEdit = value && value.canEdit && !isCustomer && !value.readOnly && editId !== value.id
  const editButton = canOpenEdit && <Button variant="secondary" onClick={() => setEditId(value.id)}>Izmeni vreme ili stanicu</Button>
  const assignButton = canAssign && <Button type="button" loading={assign.isPending}
    disabled={resourceOptions.isFetching || !resourceOptions.data?.resources.some((resource) => resource.id === resourceId && resource.available)}
    onClick={() => assign.mutate()}>Dodeli resurs</Button>
  const realizeButton = canRealize && <Button type="button" onClick={() => setRealizeOpen(true)}>Realizuj rezervaciju</Button>
  const statusButtons = !isCustomer && value && value.allowedActions.length > 0 && value.allowedActions.map((next) =>
    <Button type="button" key={next} disabled={busy}
      variant={next === 'REJECTED' || next === 'CANCELLED' ? 'danger' : 'primary'}
      onClick={() => next === 'CONFIRMED' ? transition.mutate({ next }) : setAction(next)}>{actionLabels[next]}</Button>)
  const calendarFooter = isCalendar && value && (editButton || assignButton || realizeButton || statusButtons)
    ? <div className="gm-calendar-detail-footer">
      <CalendarReservationUpdated updatedAt={value.updatedAt} />
      <div className="ui-actions gm-calendar-detail-actions">{editButton}{assignButton}{realizeButton}{statusButtons}</div>
    </div> : undefined
  const content = <>
      {detail.isLoading && <Skeleton lines={7} label="Učitavanje detalja rezervacije" />}
      {detail.error && <ErrorState message={errorMessage(detail.error, 'Detalje rezervacije nije moguće učitati.')}
        action={<Button variant="secondary" onClick={() => detail.refetch()}>Pokušaj ponovo</Button>} />}
      {transition.error && <ErrorState message={errorMessage(transition.error, 'Status rezervacije nije moguće promeniti.')}/>}
      {value && <div className="reservation-detail">
        {isCustomer && <ReservationServiceMedia serviceId={value.serviceId} eager />}
        {isCalendar ? <CalendarReservationOverview value={value} resource={value.resourceId ? resourceDetails?.[value.resourceId] : undefined} />
          : <Badge tone={reservationTones[value.status]}>{labels[value.status]}</Badge>}
        {arrival === 'waiting' && <Badge tone="info">Čeka prijavu na Windows Client</Badge>}
        {arrival === 'late' && <Badge tone="warning">Klijent kasni</Badge>}
        {value.readOnly&&<p className="reservation-readonly-notice" role="status">Nemate ovlašćenje za upravljanje rezervacijama ove stanice.</p>}
        {!isCalendar && <dl>
          {!isCustomer && <div><dt>Klijent</dt><dd>{value.customerName}</dd></div>}
          {!isCustomer && value.customerContact && <div><dt>Kontakt</dt><dd>{value.customerContact}</dd></div>}
          <div><dt>Usluga</dt><dd>{value.serviceName}</dd></div>
          {!!value.employeeName && <div><dt>Zaposleni</dt><dd>{value.employeeName}</dd></div>}
          <div><dt>{isModal ? 'Lokal' : 'Lokacija'}</dt><dd>{value.locationName || 'Lokacija nije dodeljena'}</dd></div>
          {isCustomer && customerArea && <div><dt>Zona</dt><dd>{customerArea}</dd></div>}
          <div>
            <dt>Računar / resurs</dt>
            <dd>{value.resourceId
              ? isCustomer
                ? [value.resourceCode, value.resourceName].filter(Boolean).join(' · ') || 'Dodeljeni resurs'
                : `${value.resourceCode} · ${value.resourceName}`
              : value.resourceRequired ? 'Obavezni resurs nije dodeljen' : 'Usluga ne zahteva resurs'}</dd>
          </div>
          {isCustomer && <div><dt>Datum</dt><dd>{customerDate(value.startTime)}</dd></div>}
          <div><dt>Početak</dt><dd>{isModal ? formatBusinessTime(value.startTime) : formatBusinessDateTime(value.startTime)}</dd></div>
          <div><dt>Kraj</dt><dd>{isModal ? formatBusinessIntervalEnd(value.startTime,value.endTime,'sr-Latn-RS') : formatBusinessDateTime(value.endTime)}</dd></div>
          <div><dt>Trajanje</dt><dd>{value.durationMinutes ?? Math.round((Date.parse(value.endTime) - Date.parse(value.startTime)) / 60000)} min</dd></div>
          {!value.readOnly&&<div><dt>Napomena</dt><dd>{value.note || 'Nema napomene'}</dd></div>}
          {<><div><dt>Kreirano</dt><dd>{formatBusinessDateTime(value.createdAt)}</dd></div>
          <div><dt>Izmenjeno</dt><dd>{formatBusinessDateTime(value.updatedAt)}</dd></div></>}
        </dl>}
        {value.resourceRequired && !value.resourceId && <section ref={assignment} tabIndex={-1} className="reservation-resource-assignment">
          <Alert tone="danger" role="alert">Rezervacija nema zahtevan fizički resurs. Potrebna je ručna dodela; potvrđivanje nije dozvoljeno.</Alert>
          {value.canAssignResource && <>
            {resourceOptions.isLoading && <Skeleton lines={2} label="Učitavanje slobodnih resursa" />}
            {resourceOptions.error && <ErrorState message={errorMessage(resourceOptions.error, 'Slobodne resurse nije moguće učitati.')}
              action={<Button variant="secondary" onClick={() => resourceOptions.refetch()}>Pokušaj ponovo</Button>} />}
            <label>Slobodan računar / resurs<Select aria-label={"Slobodan računar / resurs"} value={resourceId} onChange={(event) =>
              setResourceChoice({ reservationId: value.id, resourceId: event.target.value })}>
              <option value="">Izaberite konkretan resurs</option>
              {resourceOptions.data?.resources.map((resource) => <option key={resource.id} value={resource.id} disabled={!resource.available}>
                {resource.code} · {resource.name} · {resource.locationName}{resource.available ? '' : ' - Zauzet ili van radnog vremena'}</option>)}
            </Select></label>
            {!resourceOptions.isLoading && !resourceOptions.error && !resourceOptions.data?.resources.some((resource) => resource.available)
              && <p>Nema slobodnog kompatibilnog resursa za ovaj termin. Rezervaciju možete otkazati.</p>}
            {!isCalendar && assignButton}
            {assign.error && <Alert tone="danger" role="alert">{errorMessage(assign.error, 'Resurs nije moguće dodeliti.')}</Alert>}
          </>}
        </section>}
        {value.canEdit&&!isCustomer&&!value.readOnly&&<>
          {editId===value.id?<div ref={editSection}><ReservationEditForm key={`${value.id}:${value.version}`} value={value} locale={appearance ? 'sr-Latn-RS' : 'sr-RS'} onBusyChange={setEditBusy} onClose={()=>setEditId(null)} onChanged={async()=>{
            await Promise.all([client.invalidateQueries({queryKey:['reservations']}),detail.refetch(),Promise.resolve(onChanged?.())])
          }}/></div>:!isModal && !isCalendar && editButton}
        </>}
        {isCalendar ? <CalendarReservationHistory value={value} /> : value.history.length > 0 && <details className="ui-secondary-section"><summary>Istorija rezervacije</summary><ol className="reservation-history">
          {value.history.map((item) => <li key={`${item.fromStatus}-${item.toStatus}-${item.occurredAt}`}>
            {labels[item.fromStatus]} → {labels[item.toStatus]} · {formatBusinessDateTime(item.occurredAt)}
            {item.reason && <span> · Razlog: {item.reason}</span>}</li>)}
        </ol></details>}
        {isCalendar && !calendarFooter && <CalendarReservationUpdated updatedAt={value.updatedAt} />}
        {!isCalendar && realizeButton}
        {!isCalendar && statusButtons && <div className="ui-actions card-actions">{statusButtons}</div>}
      </div>}
    </>
  return <>
    {isModal ? <Modal size="wide" open={Boolean(reservationId)} title={isCustomer ? value?.serviceName ?? 'Detalji rezervacije' : 'Pregled rezervacije'} titleIcon={isCustomer ? <CalendarClock /> : <ReservationIcon/>} className={isCustomer ? 'gm-my-reservation-detail' : 'gm-calendar-detail'}
      onClose={onClose} returnFocusRef={returnFocusRef} closeDisabled={busy} footer={value && <div className={`dialog-actions ${isCustomer ? 'gm-my-detail-actions' : 'gm-calendar-detail-actions'}`}>
        {value.canEdit && !isCustomer && !value.readOnly && <Button type="button" variant="secondary" disabled={busy || detail.isFetching || editId===value.id} onClick={()=>setEditId(value.id)}>{isCustomer ? 'Izmeni termin' : 'Izmeni'}</Button>}
        {!value.readOnly && value.allowedActions.includes('CANCELLED') && <Button type="button" variant="danger" disabled={busy || detail.isFetching} onClick={()=>setAction('CANCELLED')}>Otkaži</Button>}
        <Button type="button" variant="secondary" disabled={busy} onClick={onClose}>Zatvori</Button>
      </div>}>{content}</Modal> : <Drawer size="wide" open={Boolean(reservationId)} title={title} onClose={onClose} returnFocusRef={returnFocusRef}
      className={isCalendar ? 'gm-calendar-detail' : appearance === 'operations' ? 'reservation-detail-drawer' : ''}
      closeDisabled={busy} footer={calendarFooter}>{content}</Drawer>}
    {realizeOpen && reservationId && <StartSessionDialog reservation={{ id: reservationId }}
      onClose={() => setRealizeOpen(false)} onStarted={() => { void detail.refetch(); void onChanged?.() }} />}
    <ActionDialog open={Boolean(action)} disabled={!action || !value?.allowedActions.includes(action)} title={`${action ? actionLabels[action] : ''} rezervaciju`}
      description="Promena će odmah biti sačuvana i evidentirana."
      confirmLabel={action ? actionLabels[action] ?? 'Potvrdi' : 'Potvrdi'}
      reasonLabel={action === 'REJECTED' || action === 'CANCELLED' ? 'Razlog' : undefined}
      reasonRequired={action === 'REJECTED' || action === 'CANCELLED'}
      danger={action === 'REJECTED' || action === 'CANCELLED'} loading={transition.isPending}
      onClose={() => setAction(null)} onConfirm={async (note) => {
        if (action && value?.allowedActions.includes(action)) await transition.mutateAsync({ next: action, note })
      }} />

  </>
}
