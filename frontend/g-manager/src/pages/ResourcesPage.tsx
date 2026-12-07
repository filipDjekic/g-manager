import { useResettableState } from '../components/useResettableState'
import { useQueries, useQuery } from '@tanstack/react-query'
import { useEffect, useMemo, useState } from 'react'
import { useNavigate, useSearchParams } from 'react-router-dom'
import { apiErrorMessage } from '../api/client'
import { resourceApi } from '../api/resourceApi'
import { hasCapability } from '../auth/capabilities'
import { useAuthStore } from '../auth/authStore'
import { ActionMenu, Button, EmptyState, ErrorState, Input, Select, Skeleton, PageHeader, PageLayout, Card } from '../components/ui'
import type { MenuAction } from '../components/ui/ActionMenu'
import { useToast } from '../components/ui/toastContext'
import { businessInstantToLocal, businessLocalToInstant } from '../reservations/dateTime'
import { ResourceEditor, type ResourceEditorKind } from '../resources/ResourceEditor'
import { ResourceEmployees } from '../resources/ResourceEmployees'
import { LocationEmployees } from '../resources/LocationEmployees'
import { ResourceDetails, type ResourceDetailAction } from '../resources/ResourceDetails'
import { ResourceFloorMap } from '../resources/ResourceFloorMap'
import { ResourceIcon } from '../resources/ResourceIcon'
import { completeGeometry, type MapResource } from '../resources/floorPlanGeometry'
import type { LocationView, AreaView, ResourceView } from '../types/resource.types'
import '../resources/resources.css'

type EditorState={kind:ResourceEditorKind;initial?:LocationView|AreaView|ResourceView;areaId?:string}
const managementIconPaths = {
  location: 'M15 10c0 4-6 9-6 9s-6-5-6-9a6 6 0 0 1 12 0ZM11 10a2 2 0 1 1-4 0 2 2 0 0 1 4 0ZM19 3v6m-3-3h6',
  area: 'M14 5H3v15h16V10m0-8v6m-3-3h6',
  edit: 'm15 5 4 4M4 20l4-1L21 6l-4-4L4 15z',
}
function SpaceMenuIcon({ kind }: { kind: keyof typeof managementIconPaths }) {
  return <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={managementIconPaths[kind]}/></svg>
}
export function ResourcesPage() {
  const navigate=useNavigate(),actor=useAuthStore(state=>state.user),manage=hasCapability(actor,'RESOURCE_MANAGE')&&actor?.role!=='CUSTOMER'
  const toast = useToast()
  const [params,setParams]=useSearchParams(),[editing,setEditing]=useResettableState(()=>false,JSON.stringify([params.get('locationId'), params.get('areaId')])),[savedNotice,setSavedNotice]=useState('')
  const chosenLocation=params.get('locationId')??'',chosenArea=params.get('areaId')??''
  const [start,setStart]=useState(()=>businessInstantToLocal(new Date(Date.now()+3600000).toISOString()))
  const [editor,setEditor]=useResettableState<EditorState|null>(()=>null,JSON.stringify([params.get('locationId'), params.get('areaId')])),[showEmployees,setShowEmployees]=useResettableState(()=>false,JSON.stringify([params.get('locationId'), params.get('areaId')]))
  const [resourceEmployees,setResourceEmployees]=useResettableState<{id:string;name:string}|null>(()=>null,JSON.stringify([params.get('locationId'), params.get('areaId')]))
  const locations=useQuery({queryKey:['resources','locations'],queryFn:resourceApi.locations,enabled:!editing})
  const visibleLocations=useMemo(()=>locations.data?.filter(value=>manage||value.active)??[],[locations.data,manage])
  const locationId=visibleLocations.some(value=>value.id===chosenLocation)?chosenLocation:visibleLocations[0]?.id??''
  const location=visibleLocations.find(value=>value.id===locationId)
  const areas=useQuery({queryKey:['resources','areas',locationId],queryFn:()=>resourceApi.areas(locationId),enabled:!!locationId&&!editing})
  const visibleAreas=useMemo(()=>areas.data?.filter(value=>value.locationId===locationId&&(manage||value.active))??[],[areas.data,manage,locationId])
  const areaId=chosenArea==='all'?'':visibleAreas.some(value=>value.id===chosenArea)?chosenArea:visibleAreas[0]?.id??''
  const area=visibleAreas.find(value=>value.id===areaId)
  const interval=useMemo(()=>{try{const from=businessLocalToInstant(start);return{from,to:new Date(Date.parse(from)+3600000).toISOString()}}catch{return null}},[start])
  const availability=useQueries({queries:visibleAreas.map(value=>({queryKey:['resources','availability',value.id,start],queryFn:()=>resourceApi.availability(value.id,interval!.from,interval!.to),enabled:!!interval&&!editing}))})
  const metadata=useQueries({queries:visibleAreas.map(value=>({queryKey:['resources','list',value.id],queryFn:()=>resourceApi.resources(value.id),enabled:hasCapability(actor,'RESOURCE_READ')&&!editing}))})
  const floorPlan=useQuery({queryKey:['resources','floor-plan',locationId],queryFn:()=>resourceApi.floorPlan(locationId),enabled:!!locationId&&!editing})
  const allMetadata=metadata.flatMap(query=>query.data??[])
  const resources: MapResource[] = availability.flatMap((query, index) => {
    if (!query.data?.length) return []
    const byId = new Map<string, ResourceView>()
    for (const item of metadata[index]?.data ?? []) {
      if (!byId.has(item.id)) byId.set(item.id, item)
    }
    return query.data.map(value => {
      const details = byId.get(value.id)
      return { ...value, ...details, areaName: visibleAreas[index].name, details }
    })
  })
  const geometry=useMemo(()=>floorPlan.data?completeGeometry({...floorPlan.data.geometry,rooms:floorPlan.data.geometry.rooms.filter(room=>!room.areaId||visibleAreas.some(value=>value.id===room.areaId))},visibleAreas,allMetadata):null,[floorPlan.data,visibleAreas,allMetadata])
  const selected=resources.find(value=>value.id===params.get('resourceId'))
  const availabilityError=availability.find(query=>query.error)?.error,metadataError=metadata.some(query=>query.error)
  const mapLoading=floorPlan.isLoading||availability.some(query=>query.isLoading)
  const mapReady=!!floorPlan.data&&!!geometry&&!!interval&&availability.every(query=>!!query.data)
  const canEdit = manage && mapReady && !locations.isFetching && !areas.isFetching && !floorPlan.isFetching
    && !areas.error && !floorPlan.error && !availabilityError && visibleAreas.length > 0 && !metadataError
    && availability.every(query => !query.isFetching) && metadata.every(query => !!query.data && !query.isFetching)

  useEffect(()=>{
    const openEditor = manage && params.get('create') === 'true' && areaId && !editor && !editing
    const obsoleteParams = ['view', 'resourcePage', 'resourceSize'].filter(key => params.has(key))
    if (openEditor) setEditor({ kind:'RESOURCE', areaId })
    if (openEditor || obsoleteParams.length) setParams(current => {
      const next = new URLSearchParams(current)
      obsoleteParams.forEach(key => next.delete(key))
      if (openEditor) next.delete('create')
      return next
    }, { replace: true })
  },[manage,params,areaId,editor,editing,setEditor,setParams])
  function setLocation(id:string) {
    setParams(current=>{const next=new URLSearchParams(current);next.set('locationId',id);next.delete('areaId');next.delete('resourceId');return next})
    setShowEmployees(false);setResourceEmployees(null);setSavedNotice('')
  }
  function setArea(id:string) {
    setParams(current=>{const next=new URLSearchParams(current);next.set('areaId',id||'all');next.delete('resourceId');return next});setSavedNotice('')
  }
  function details(id:string|null) {
    setParams(current=>{const next=new URLSearchParams(current);if(id)next.set('resourceId',id);else next.delete('resourceId');return next},{replace:true})
  }
  function editLayout() {
    if (!canEdit) return
    if (params.has('resourceId')) details(null)
    setEditing(true)
    setSavedNotice('')
  }
  function actions(value:MapResource):ResourceDetailAction[] {
    const result:ResourceDetailAction[]=[]
    if(actor?.role==='CUSTOMER') {
      if(hasCapability(actor,'RESERVATION_READ_OWN')&&['AVAILABLE','OCCUPIED'].includes(value.status)) {
        const book=hasCapability(actor,'RESERVATION_CREATE')&&value.details?.bookable===true&&value.details.active
        if(book)result.push({label:'Zakaži termin',onClick:()=>navigate(`/my-reservations?serviceId=${value.serviceId}&resourceId=${value.id}`)})
        else result.push({label:'Moje rezervacije',onClick:()=>navigate('/my-reservations')})
      }
      return result
    }
    if(value.type==='GAMING_PC'&&hasCapability(actor,'GAMING_SESSION_READ'))result.push({label:'Otvori operativu',onClick:()=>navigate(`/gaming-sessions?stationId=${value.id}`)})
    else if(hasCapability(actor,'RESERVATION_READ_ALL'))result.push({label:'Otvori kalendar',onClick:()=>navigate(`/calendar?resourceId=${value.id}`)})
    if(manage) {
      if(value.type==='GAMING_PC')result.push({label:'PC konfiguracija i povezivanje',onClick:()=>navigate('/stations?stationId='+value.id)})
      result.push({label:'Podesi resurs',disabled:!value.details,onClick:()=>{if(value.details){details(null);setEditor({kind:'RESOURCE',initial:value.details,areaId:value.areaId})}}})
      result.push({label:'Zaposleni na resursu',onClick:()=>{details(null);setResourceEmployees({id:value.id,name:value.name})}})
    }
    return result
  }
  const managementActions:MenuAction[]=[
    {group:'Lokacija',label:'Nova lokacija',icon:<SpaceMenuIcon kind="location"/>,onClick:()=>setEditor({kind:'LOCATION'})},
    {group:'Lokacija',label:'Uredi lokaciju',icon:<SpaceMenuIcon kind="edit"/>,disabled:!location,onClick:()=>setEditor({kind:'LOCATION',initial:location})},
    {group:'Zone',label:'Nova zona',icon:<SpaceMenuIcon kind="area"/>,disabled:!locationId,onClick:()=>setEditor({kind:'AREA'})},
    {group:'Zone',label:'Uredi zonu',icon:<SpaceMenuIcon kind="edit"/>,disabled:!area,onClick:()=>setEditor({kind:'AREA',initial:area})},
    {group:'Resursi',label:'Novi resurs',icon:<ResourceIcon type="GAMING_PC"/>,disabled:!area,onClick:()=>setEditor({kind:'RESOURCE',areaId})},
  ]
  return <PageLayout className="resource-workspace">
    <PageHeader title={manage?'Prostor i resursi':actor?.role==='CUSTOMER'?'Izaberi mesto':'Mapa dostupnosti'} description={manage?'Uredite prostor, resurse i pristup zaposlenih.':'Proverite dostupnost za izabrani interval; konačnu dostupnost potvrđuje rezervacija.'} icon={<ResourceIcon/>} />
    {locations.isLoading?<Skeleton lines={4} label="Učitavanje lokacija"/>:locations.error?<ErrorState message={apiErrorMessage(locations.error,'Lokacije nisu dostupne.')} action={<Button variant="secondary" onClick={()=>void locations.refetch()}>Pokušaj ponovo</Button>}/>:!visibleLocations.length?<EmptyState title="Nema dostupnih lokacija" description={manage?'Dodajte lokaciju, zatim zone i resurse.':'Za dostupnost prostora obratite se osoblju.'} action={manage&&<Button onClick={()=>setEditor({kind:'LOCATION'})}>Dodaj prvu lokaciju</Button>}/>:<>
      <Card className="resource-context-panel" aria-label="Izbor prostora i intervala">
        <div className="resource-context-fields"><label>Lokal<Select aria-label={"Lokal"} value={locationId} onChange={event=>setLocation(event.target.value)}>{visibleLocations.map(value=><option key={value.id} value={value.id}>{value.name}{!value.active?' · neaktivan':''}</option>)}</Select></label>
          <label>Zona<Select aria-label={"Zona"} value={areaId||'all'} disabled={areas.isLoading||!visibleAreas.length} onChange={event=>setArea(event.target.value)}><option value="all">Sve zone</option>{visibleAreas.map(value=><option key={value.id} value={value.id}>{value.name}{!value.active?' · neaktivna':''}</option>)}</Select></label>
          <label>Početak intervala<Input aria-label={"Početak intervala"} type="datetime-local" required value={start} disabled={editing} onChange={event=>{setStart(event.target.value);details(null)}}/></label>
        </div>
        {manage&&<div className="resource-context-actions"><Button variant="secondary" disabled={editing} onClick={()=>setShowEmployees(true)}>Zaposleni na lokaciji</Button><ActionMenu label="Upravljanje prostorom" disabled={editing} actions={managementActions} compact={false} menuClassName="resource-management-menu">Upravljaj prostorom <span aria-hidden="true">⌄</span></ActionMenu></div>}
        <p className="resource-interval-note">Dostupnost za izabrani početak i narednih 60 minuta · Europe/Belgrade.{manage&&!area&&' Za novi resurs ili izmenu zone izaberite pojedinačnu zonu.'}</p>
      </Card>
      {savedNotice&&<p className="resource-save-notice" role="status">{savedNotice}</p>}
      {areas.isLoading?<Skeleton lines={3} label="Učitavanje zona"/>:areas.error?<ErrorState message={apiErrorMessage(areas.error,'Zone nisu dostupne.')} action={<Button variant="secondary" onClick={()=>void areas.refetch()}>Pokušaj ponovo</Button>}/>:!visibleAreas.length?<EmptyState title="Lokacija nema dostupne zone" description="Dodajte zonu ili izaberite drugu lokaciju." action={manage&&<Button onClick={()=>setEditor({kind:'AREA'})}>Dodaj zonu</Button>}/>:!interval?<ErrorState title="Izaberite početak intervala" message="Unesite validan datum i vreme za proveru dostupnosti."/>:mapLoading?<Skeleton lines={6} label="Učitavanje mape i dostupnosti"/>:floorPlan.error||availabilityError?<ErrorState message={apiErrorMessage(floorPlan.error??availabilityError,'Mapu i dostupnost nije moguće učitati.')} action={<Button variant="secondary" onClick={()=>{void floorPlan.refetch();availability.forEach(query=>void query.refetch())}}>Pokušaj ponovo</Button>}/>:mapReady&&<>
        {metadataError&&<ErrorState title="Dodatna podešavanja nisu dostupna" message="Dostupnost je prikazana. Uređivanje mape i podešavanje resursa zahtevaju učitana podešavanja." action={<Button variant="secondary" onClick={()=>metadata.forEach(query=>void query.refetch())}>Ponovo učitaj podešavanja</Button>}/>}

        {floorPlan.data&&geometry&&<ResourceFloorMap key={`${locationId}:${areaId}:${editing?'edit':'view'}`} plan={floorPlan.data} geometry={geometry} areas={visibleAreas} resources={resources} areaId={areaId} editing={editing&&manage} onFinish={()=>setEditing(false)} onDetails={id=>{if(!editing)details(id)}} onEdit={canEdit&&!editing?editLayout:undefined} onSaved={()=>toast('Raspored prostora i pozicije resursa su sačuvani.', 'success')}/>}
        {!resources.length&&!editing&&<EmptyState title="Prostor nema resurse" description="Mapa i dalje može da se uređuje. Za novi resurs izaberite zonu." action={manage&&area&&<Button onClick={()=>setEditor({kind:'RESOURCE',areaId})}>Dodaj prvi resurs</Button>}/>}
      </>}
    </>}
    {selected&&!editing&&<ResourceDetails resource={selected} locationName={location?.name} actions={actions(selected)} metadataError={metadataError} onClose={()=>details(null)}/>}
    {editor&&manage&&<ResourceEditor key={`${editor.kind}:${editor.initial?.id??'new'}`} {...editor} locationId={locationId} areaId={editor.areaId??areaId} onClose={()=>setEditor(null)} onSaved={id=>{if(editor.kind==='LOCATION')setLocation(id);else if(editor.kind==='AREA')setArea(id);else if(editor.kind==='RESOURCE'){details(id);setSavedNotice('Resurs je sačuvan. Za Gaming PC nastavite u PC konfiguraciji i proverite dodele zaposlenih.')}}}/>}
    {resourceEmployees&&manage&&<ResourceEmployees resourceId={resourceEmployees.id} resourceName={resourceEmployees.name} onClose={()=>setResourceEmployees(null)}/>}
    {showEmployees&&location&&manage&&<LocationEmployees locationId={location.id} locationName={location.name} onClose={()=>setShowEmployees(false)}/>}
  </PageLayout>
}
