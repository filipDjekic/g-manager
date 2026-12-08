import { useServerNow } from '../gaming/useServerNow'
import { useQueries, useQuery, useQueryClient } from '@tanstack/react-query'
import { useMemo, useRef, useState, type MouseEvent } from 'react'
import { reservationApi } from '../api/reservationApi'
import { resourceApi } from '../api/resourceApi'
import { userApi } from '../api/userApi'
import { hasCapability } from '../auth/capabilities'
import { useAuthStore } from '../auth/authStore'
import { Button, ErrorState, Skeleton, PageHeader, PageLayout, Select, Input, StatCard, Alert } from '../components/ui'
import { reservationLabels } from '../components/ui/statusPresentation'
import { useListUrlState } from '../lists/useListUrlState'
import { CustomerPicker } from '../reservations/CustomerPicker'
import { ReservationDetailsDrawer } from '../reservations/ReservationDetailsDrawer'
import { ReservationIcon } from '../reservations/ReservationIcon'
import { ReservationScopeSwitch } from '../reservations/ReservationScopeSwitch'
import { StaffReservationForm } from '../reservations/StaffReservationForm'
import { businessLocalToInstant, todayInBusinessZone } from '../reservations/dateTime'
import type { ReservationScope, ReservationStatus } from '../types/reservation.types'
import { CalendarMonth } from '../calendar/CalendarMonth'
import { CalendarMonthReservations } from '../calendar/CalendarMonthReservations'
import { CalendarWeek } from '../calendar/CalendarWeek'
import { CalendarTimeline } from '../calendar/CalendarTimeline'
import { addDays, addMonths, calendarViews, dateLabel, eventsByDay, monthLabel, rangeFor, validDate, type CalendarView } from '../calendar/calendarModel'
import '../calendar/calendar.css'

const allowed = ['scope','customerId','locationId','areaId','view','date','employeeId','status','resourceId','reservationId'] as const
const statuses = Object.keys(reservationLabels) as ReservationStatus[]

export function CalendarPage() {
  const actor = useAuthStore(state => state.user), client = useQueryClient()
  const defaults = useMemo(() => ({scope: actor?.role === 'EMPLOYEE' ? 'MANAGEABLE' : 'ALL',customerId: '',locationId: '',areaId: '',
    view: 'day',date: todayInBusinessZone(),employeeId: '',status: '',resourceId: '',reservationId: ''}),[actor?.role])
  const url = useListUrlState(defaults,allowed)
  const setUrl = url.set
  const scope: ReservationScope = url.state.scope === 'MANAGEABLE' ? 'MANAGEABLE' : 'ALL'
  const view: CalendarView = Object.hasOwn(calendarViews,url.state.view) ? url.state.view as CalendarView : 'day'
  const anchor = validDate(url.state.date) ? url.state.date : defaults.date
  const [monthPageSize, setMonthPageSize] = useState(5)
  const [collapsedResources, setCollapsedResources] = useState<Set<string>>(() => new Set())
  const toggleResource = (id: string) => setCollapsedResources(current => {
    const next = new Set(current)
    if (next.has(id)) next.delete(id)
    else next.add(id)
    return next
  })
  const [createOpen,setCreateOpen] = useState(false)
  const [moreFilters,setMoreFilters] = useState(!!url.state.customerId), [message,setMessage] = useState('')
  const [createStart, setCreateStart] = useState<string>()
  const returnFocus = useRef<HTMLElement | null>(null)
  const canCreate = actor?.role !== 'CUSTOMER' && hasCapability(actor,'RESERVATION_CREATE')
  const canEmployees = hasCapability(actor,'EMPLOYEE_LIST'), canCustomers = hasCapability(actor,'CUSTOMER_READ')
  const range = useMemo(() => rangeFor(view,anchor),[view,anchor])
  const employees = useQuery({queryKey: ['users','calendar-employees',actor?.id],queryFn: userApi.employees,enabled: canEmployees})
  const locations = useQuery({queryKey: ['resources','locations'],queryFn: resourceApi.locations,enabled: hasCapability(actor,'RESOURCE_READ')})
  const areas = useQuery({queryKey: ['resources','areas',url.state.locationId],queryFn: () => resourceApi.areas(url.state.locationId),
    enabled: !!url.state.locationId && hasCapability(actor,'RESOURCE_READ')})
  const inventory = useQuery({queryKey: ['resources','reservation-filters',actor?.id],queryFn: resourceApi.reservationResources,refetchInterval: 15000})
  const management = useQuery({queryKey: ['resource-management-scope'],queryFn: resourceApi.managementScope,enabled: actor?.role === 'EMPLOYEE',refetchInterval: 15000})
  const resourceOptions = inventory.data?.filter(item => (!url.state.locationId || item.locationId === url.state.locationId)
    && (!url.state.areaId || item.areaId === url.state.areaId)
    && (actor?.role !== 'EMPLOYEE' || scope !== 'MANAGEABLE' || management.data?.allResources || management.data?.resourceIds.includes(item.id))) ?? []
  const filters = {scope,employeeId: url.state.employeeId || undefined,customerId: url.state.customerId || undefined,
    locationId: url.state.locationId || undefined,areaId: url.state.areaId || undefined,resourceId: url.state.resourceId || undefined}
  const status = statuses.find(item => item === url.state.status)
  const calendarTo = view === 'day' ? addDays(range.to,1) : range.to
  const result = useQuery({queryKey: ['reservations','calendar',actor?.id,{...filters,status,from: range.from,to: calendarTo}],
    queryFn: () => reservationApi.calendar({...filters,status,from: range.from,to: calendarTo}),refetchInterval: 15000})
  const contextParams = {date: anchor,scope,locationId: filters.locationId,areaId: filters.areaId,resourceId: filters.resourceId,employeeId: filters.employeeId}
  const context = useQuery({queryKey: ['reservations','calendar-context',actor?.id,contextParams],
    queryFn: () => reservationApi.calendarContext(contextParams),refetchInterval: 15000})
  const weekContexts = useQueries({ queries: range.days.map(date => {
    const params = { ...contextParams, date }
    return { queryKey: ['reservations', 'calendar-context', actor?.id, params],
      queryFn: () => reservationApi.calendarContext(params), enabled: view === 'week', refetchInterval: 15000 }
  }) })
  const summary = useQuery({queryKey: ['reservations','summary',actor?.id,filters],queryFn: () => reservationApi.summary(filters),refetchInterval: 15000})
  const events = useMemo(() => {
    const start = view === 'day' && context.data ? Date.parse(context.data.rangeStart) : Date.parse(businessLocalToInstant(`${range.from}T00:00`))
    const end = view === 'day' && context.data ? Date.parse(context.data.rangeEnd) : Date.parse(businessLocalToInstant(`${addDays(range.to,1)}T00:00`))
    return result.error ? [] : (result.data??[]).filter(item => Date.parse(item.startTime) < end && Date.parse(item.endTime) > start)
  },[result.data,result.error,context.data,range.from,range.to,view])
  const byDay = useMemo(() => eventsByDay(events,range.days),[events,range.days])
  const resourceDetails = useMemo(() => Object.fromEntries([
    ...(inventory.data ?? []).map(({ id, type, areaName }) => [id, { type, areaName }] as const),
    ...(context.data?.resources ?? []).map(({ id, type, areaName }) => [id, { type, areaName }] as const),
  ]),[context.data?.resources,inventory.data])
  const now = useServerNow(context.data?.serverTime)
  const refresh = () => client.invalidateQueries({queryKey: ['reservations']})
  const openReservation = (id: string,event: MouseEvent<HTMLButtonElement>) => {returnFocus.current=event.currentTarget;setUrl({reservationId:id})}
  const openCreate = (event: MouseEvent<HTMLButtonElement>) => {returnFocus.current=event.currentTarget;setCreateStart(undefined);setCreateOpen(true)}
  const changeScope = (next: ReservationScope) => setUrl({scope:next,
    ...(next==='MANAGEABLE' && url.state.resourceId && !management.data?.allResources && !management.data?.resourceIds.includes(url.state.resourceId) ? {resourceId:''} : {})})
  const move = (direction: number) => setUrl({date: view === 'month' ? addMonths(anchor,direction) : addDays(anchor,direction*(view==='day'?1:7))})
  const selectDate = (date: string) => {if(validDate(date))setUrl({date})}
  const kpis = [
    {label:'Rezervacije danas',value:summary.error?undefined:summary.data?.todayReservations,kind:'calendar' as const,accent:'blue',hint:'Europe/Belgrade'},
    {label:'Predstojeće',value:summary.error?undefined:summary.data?.upcomingReservations,kind:'clock' as const,accent:'purple',hint:'Na čekanju i potvrđene · narednih 7 dana'},
    {label:'Zauzete stanice',value:context.error?undefined:context.data?.occupiedStations,kind:'users' as const,accent:'blue',hint:'Aktivne gaming sesije · izabrani resursi'},
    {label:'Otkazane za danas',value:summary.error?undefined:summary.data?.cancelledTodayAppointments,kind:'cancel' as const,accent:'pink',hint:'Otkazane rezervacije za današnje termine'},
  ]
  return <PageLayout className="gm-calendar-page">
    <PageHeader title="Kalendar" description={<>Pregled rezervacija, dostupnosti resursa i zaposlenih.</>} icon={<ReservationIcon/>} actions={<>{canCreate && <Button type="button" className="gm-calendar-create" onClick={openCreate}>+ Nova rezervacija</Button>}</>} />
    {message && <Alert tone="success" role="status">{message}</Alert>}
    <details className="ui-advanced-filters"><summary>Statistika rasporeda</summary>
    <section className="ui-stat-grid gm-calendar-kpis" aria-label="Statistika kalendara">
      {kpis.map(kpi => <StatCard label={<>{kpi.label}</>} value={<>{kpi.value ?? '-'}</>} icon={<ReservationIcon kind={kpi.kind}/>} description={<>{kpi.hint}</>} tone={kpi.accent} key={kpi.label} />)}
    </section>
    {summary.error && <ErrorState message="Statistiku rezervacija nije moguće učitati." action={<Button variant="secondary" onClick={() => summary.refetch()}>Pokušaj ponovo</Button>}/>}
    </details>
    <div className="gm-calendar-layout"><section className="gm-calendar-main" aria-label="Raspored rezervacija">
      <details className="ui-advanced-filters"><summary>Filteri rasporeda{[url.state.locationId,url.state.areaId,url.state.employeeId,url.state.resourceId,url.state.status,url.state.customerId].filter(Boolean).length>0&&' · Postoje aktivni filteri'}</summary><div className="ui-filter-bar gm-calendar-filters">
        <label>Lokal<Select aria-label={"Lokal"} value={url.state.locationId} disabled={locations.isLoading || !!locations.error} onChange={event => setUrl({locationId:event.target.value,areaId:'',resourceId:''})}>
          <option value="">Svi lokali</option>{locations.data?.map(item=><option key={item.id} value={item.id}>{item.name}{!item.active?' · Neaktivan':''}</option>)}</Select></label>
        <label>Zona<Select aria-label={"Zona"} value={url.state.areaId} disabled={!url.state.locationId || areas.isFetching || !!areas.error} onChange={event=>setUrl({areaId:event.target.value,resourceId:''})}>
          <option value="">Sve zone</option>{areas.data?.map(item=><option key={item.id} value={item.id}>{item.name}{!item.active?' · Neaktivna':''}</option>)}</Select></label>
        {canEmployees && <label>Zaposleni<Select aria-label={"Zaposleni"} value={url.state.employeeId} disabled={employees.isLoading || !!employees.error} onChange={event=>setUrl({employeeId:event.target.value})}>
          <option value="">Svi zaposleni</option>{employees.data?.map(item=><option key={item.id} value={item.id}>{item.name}</option>)}</Select></label>}
        <label>Gaming stanica / resurs<Select aria-label={"Gaming stanica / resurs"} value={url.state.resourceId} disabled={inventory.isLoading || !!inventory.error || actor?.role==='EMPLOYEE' && scope==='MANAGEABLE' && (management.isLoading || !!management.error)}
          onChange={event=>setUrl({resourceId:event.target.value})}><option value="">Svi resursi</option>
          {url.state.resourceId && !resourceOptions.some(item=>item.id===url.state.resourceId) && <option value={url.state.resourceId} disabled>Izabrani resurs nije u ovom opsegu</option>}
          {resourceOptions.map(item=><option key={item.id} value={item.id}>{item.code} · {item.name}</option>)}</Select></label>
        <label>Status<Select aria-label={"Status"} value={status??''} onChange={event=>setUrl({status:event.target.value})}><option value="">Svi statusi</option>{statuses.map(item=><option key={item} value={item}>{reservationLabels[item]}</option>)}</Select></label>

      </div>
      {(locations.error || areas.error || inventory.error || employees.error || management.error) && <ErrorState message="Neke opcije filtera nije moguće učitati." action={<Button variant="secondary" onClick={() => {
        void locations.refetch();void inventory.refetch();if(url.state.locationId)void areas.refetch();if(canEmployees)void employees.refetch();if(actor?.role==='EMPLOYEE')void management.refetch()
      }}>Pokušaj ponovo</Button>}/>}
      <div className="gm-calendar-filter-extras">
        {canCustomers && <Button type="button" variant="secondary" aria-expanded={moreFilters} onClick={()=>setMoreFilters(value=>!value)}><ReservationIcon kind="filter"/>Više filtera{url.state.customerId?' · Klijent':''}</Button>}
        {moreFilters && canCustomers && <CustomerPicker value={url.state.customerId} onChange={customerId=>setUrl({customerId})}/>}
      </div>
      </details>{actor?.role==='EMPLOYEE'&&<ReservationScopeSwitch scope={scope} onChange={changeScope}/>}<div className="gm-calendar-period"><div className="gm-calendar-period-title"><h2>{view==='month'?monthLabel(anchor):view==='day'?dateLabel(anchor,true):`${dateLabel(range.from)} - ${dateLabel(range.to)}`}</h2>
        <span>{calendarViews[view]} · Europe/Belgrade{result.isFetching && !result.isLoading?' · Osvežavanje…':''}</span></div>
        <div className="gm-calendar-navigation"><label>Datum<Input type="date" value={anchor} onChange={event=>selectDate(event.target.value)}/></label><Button type="button" variant="secondary" aria-label="Prethodni period" onClick={()=>move(-1)}>‹</Button>
          <Button type="button" variant="secondary" onClick={()=>selectDate(todayInBusinessZone())}>Danas</Button><Button type="button" variant="secondary" aria-label="Sledeći period" onClick={()=>move(1)}>›</Button></div>
      </div>
      <div className="gm-calendar-views" role="group" aria-label="Režim prikaza rasporeda">
        {(Object.keys(calendarViews) as CalendarView[]).map(item=><Button type="button" key={item} variant="secondary" aria-pressed={item===view} onClick={()=>setUrl({view:item})}>{calendarViews[item]}</Button>)}
      </div>
      {result.isLoading ? <Skeleton lines={7} label="Učitavanje kalendara"/> : result.error ? <ErrorState message="Kalendar nije moguće učitati." action={<Button variant="secondary" onClick={()=>result.refetch()}>Pokušaj ponovo</Button>}/>
        : view==='day' ? context.isLoading ? <Skeleton lines={7} label="Učitavanje resursa i radnog vremena"/> : context.error ? <ErrorState message="Stvarnu zauzetost i stanje resursa nije moguće učitati." action={<Button variant="secondary" onClick={()=>context.refetch()}>Pokušaj ponovo</Button>}/>
          : context.data && <CalendarTimeline context={context.data} events={events} now={now} onOpen={openReservation}
            collapsedResources={collapsedResources} onToggleResource={toggleResource}/>
        : view==='week' ? <>
          {weekContexts.some(query => query.isError) && <ErrorState message="Radno vreme i odsustva za deo nedelje nisu dostupni. Kreiranje u tim danima je privremeno onemogućeno."
            action={<Button variant="secondary" onClick={() => weekContexts.forEach(query => { if (query.isError) void query.refetch() })}>Pokušaj ponovo</Button>} />}
          <CalendarWeek days={range.days} events={events} now={now}
            contexts={new Map(weekContexts.flatMap((query, index) => query.data && !query.isError ? [[range.days[index], query.data] as const] : []))}
            onOpen={openReservation} onDay={date => setUrl({ date, view: 'day' })}
            onCreate={canCreate ? (instant, event) => { returnFocus.current=event.currentTarget; setCreateStart(instant); setCreateOpen(true) } : undefined} />
        </>
        : <>
          <CalendarMonth month={anchor} selected={anchor} byDay={byDay} onSelect={selectDate} />
          <CalendarMonthReservations key={anchor} date={anchor} reservations={byDay[anchor] ?? []}
            pageSize={monthPageSize} onPageSizeChange={setMonthPageSize} onOpen={openReservation} />
        </>}
    </section></div>
    {createOpen&&canCreate&&<StaffReservationForm initial={{ startTime: createStart, employeeId: url.state.employeeId, resourceId: url.state.resourceId, locationId: url.state.locationId, areaId: url.state.areaId }} onClose={()=>setCreateOpen(false)} onCreated={(id,summaryText)=>{setCreateOpen(false);setMessage(summaryText??'Rezervacija je kreirana.');setUrl({reservationId:id});void refresh()}}/>}
    <ReservationDetailsDrawer reservationId={url.state.reservationId||null} onClose={()=>setUrl({reservationId:''})} onChanged={refresh}
      resourceDetails={resourceDetails} returnFocusRef={returnFocus}/>
  </PageLayout>
}
