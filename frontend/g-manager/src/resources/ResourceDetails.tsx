import { useQuery } from '@tanstack/react-query'
import { catalogApi } from '../api/catalogApi'
import { useAuthStore } from '../auth/authStore'
import { hasCapability } from '../auth/capabilities'
import { Badge, Button, Drawer } from '../components/ui'
import { formatBusinessIntervalEnd, formatBusinessTime } from '../reservations/dateTime'
import { ResourceIcon } from './ResourceIcon'
import { resourceStatusLabels, resourceStatusTones, resourceTypeLabels, type MapResource } from './floorPlanGeometry'
import type { ResourceMenuAction } from './ResourceMenu'

const intervalDate = new Intl.DateTimeFormat('sr-Latn-RS', { timeZone: 'Europe/Belgrade', dateStyle: 'long' })

export function ResourceDetails({ resource, locationName, actions, onClose, metadataError }: {
  resource: MapResource; locationName?: string; actions: ResourceMenuAction[]; onClose: () => void; metadataError: boolean
}) {
  const actor=useAuthStore(state=>state.user)
  const services=useQuery({queryKey:['resources','service-options'],queryFn:()=>catalogApi.list({page:0,size:100,type:'SERVICE',active:true,sort:'name',direction:'ASC'}),enabled:hasCapability(actor,'CATALOG_READ')})
  const service=services.data?.content.find(value=>value.id===resource.serviceId)
  const availableActions = actions.filter(action => action.label !== 'Detalji')
  return <Drawer open size="wide" title={resource.name} className="resource-details-drawer" onClose={onClose}
    footer={availableActions.length > 0 && <div className="ui-actions resource-details-actions">
      {availableActions.map((action, index) => <Button key={action.label} variant={index === 0 ? 'primary' : 'secondary'}
        disabled={action.disabled} onClick={action.onClick}>{action.label}</Button>)}
    </div>}>
    <div className="resource-details-content">
      <div className="resource-details-identity">
        <span className="resource-details-icon"><ResourceIcon type={resource.type} /></span>
        <div><strong>{resourceTypeLabels[resource.type]}</strong><small>{resource.code} · {resource.areaName}</small></div>
        <Badge tone={resourceStatusTones[resource.status]}>{resourceStatusLabels[resource.status]} za termin</Badge>
      </div>
      <section className="resource-details-interval">
        <h3>Dostupnost za izabrani termin</h3>
        <time dateTime={resource.start}>{intervalDate.format(new Date(resource.start))}</time>
        <strong>{formatBusinessTime(resource.start)} – {formatBusinessIntervalEnd(resource.start, resource.end, 'sr-Latn-RS')}</strong>
        <p className="resource-interval-note">Konačna dostupnost se ponovo proverava pri potvrdi termina.</p>
      </section>
      <section className="resource-details-section">
        <h3>Osnovne informacije</h3>
        <dl className="resource-details-grid">
          {locationName && <div><dt>Lokacija</dt><dd>{locationName}</dd></div>}
          <div><dt>Zona</dt><dd>{resource.areaName}</dd></div>
          <div><dt>Identifikaciona oznaka</dt><dd>{resource.code}</dd></div>
          <div><dt>Tip</dt><dd>{resourceTypeLabels[resource.type]}</dd></div>
          {service && <div><dt>Povezana usluga</dt><dd>{service.name}</dd></div>}
          {resource.details && <>
            <div><dt>Zakazivanje</dt><dd>{resource.details.bookable ? 'Dozvoljeno' : 'Nije dozvoljeno'}</dd></div>
            <div><dt>Kapacitet</dt><dd>{resource.details.capacity}</dd></div>
            <div><dt>Aktivnost resursa</dt><dd>{resource.details.active ? 'Aktivan' : 'Neaktivan'}</dd></div>
          </>}
        </dl>
        {metadataError && <p className="resource-interval-note" role="status">Dodatna podešavanja resursa trenutno nisu dostupna.</p>}
      </section>
      {resource.details?.description?.trim() && <section className="resource-details-section">
        <h3>Opis i specifikacija</h3><p className="resource-details-description">{resource.details.description}</p>
      </section>}
    </div>
  </Drawer>
}
