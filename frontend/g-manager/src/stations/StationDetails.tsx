import { usePagedQuery } from '../query/usePagedQuery'
import { Pagination } from '../components/ui/Pagination'
import { StationSetupSteps } from './StationSetupSteps'
import { StationAdministrativeAccess } from './StationAdministrativeAccess'
import { StationClientUpdates } from './StationClientUpdates'
import { useResettableState } from '../components/useResettableState'
import { useQuery } from '@tanstack/react-query'
import { useId, type RefObject } from 'react'
import { hasCapability } from '../auth/capabilities'
import { gamingSessionApi } from '../api/gamingSessionApi'
import { stationApi } from '../api/stationApi'
import { Badge, Button, Drawer, EmptyState, ErrorState, Skeleton } from '../components/ui'
import { Tabs } from '../components/ui/Tabs'
import { enforcementLabels } from '../gaming/presentation'
import { permitsStationAction, stationSeconds, stationTimer } from '../gaming/operationsPresentation'
import { formatBusinessDateTime } from '../reservations/dateTime'
import type { AuthUser } from '../types/auth.types'
import type { ApplicationDefinition, ApplicationProfile } from '../types/station.types'
import { StationOperationLinks } from './StationViews'
import { type StationViewHandlers } from './StationViews.model'
import { StationIcon, StationIllustration } from './stationPresentation'
import { applicationTypeLabels, connectionStatus, operationalLabels, stationError, stationStatus, stationWarnings, type StationTab, type StationView } from './stationPresentation.model'

const stationTabs: Array<[StationTab, string]> = [['OVERVIEW', 'Pregled'], ['CONFIGURATION', 'Konfiguracija'],
  ['APPLICATIONS', 'Aplikacije'], ['PREPARATION', 'Priprema računara'], ['HISTORY', 'Istorija']]
const actionLabels: Record<string, string> = { SESSION_STARTED: 'Pokretanje sesije', SESSION_EXTENDED: 'Produženje sesije', SESSION_TERMINATED: 'Završavanje sesije', FORCE_LOCK: 'Prinudno zaključavanje', OPERATOR_RECOVERY: 'Fizička potvrda zaključavanja', LOCK_ACK: 'Potvrda zaključavanja', ADMIN_ACCESS_GRANTED: 'Odobren administratorski pristup', ADMIN_ACCESS_STARTED: 'Pokrenuta administratorska sesija', ADMIN_ACCESS_LOCK: 'Zaključavanje administratorske sesije' }
const historyStatusLabels: Record<string, string> = { PENDING: 'Čeka potvrdu', ACKNOWLEDGED: 'Potvrđena', ...enforcementLabels }
const clientErrorLabels: Record<string, string> = { BACKEND_UNAVAILABLE: 'Server nije dostupan.', BACKEND_TIMEOUT: 'Server nije odgovorio na vreme.',
  RECOVERY_FAILED: 'Lokalni oporavak nije uspeo.', POLICY_FAILED: 'Windows politika nije primenjena.', SIGNATURE_REJECTED: 'Potpis konfiguracije ili sesije je odbijen.',
  SESSION_RECONCILIATION_REQUIRED: 'Osoblje treba da usaglasi prekinutu gaming sesiju.', MAINTENANCE_STATE_INVALID: 'Stanje održavanja nije ispravno.', MAINTENANCE_STATE_UNAVAILABLE: 'Stanje održavanja nije dostupno.' }
export function StationDetails({ station, user, now, initialTab, profiles, definitions, applicationLoading, applicationError, stale, returnFocusRef, handlers, onClose, onRefresh }: {
  station: StationView; user: AuthUser | null; now: number; initialTab: StationTab; profiles: ApplicationProfile[]; definitions: ApplicationDefinition[]
  applicationLoading: boolean; applicationError: unknown; stale: boolean; returnFocusRef: RefObject<HTMLElement | null>
  handlers: StationViewHandlers; onClose: () => void; onRefresh: () => void
}) {
  const [tab, setTab] = useResettableState<StationTab>(() => initialTab, `${station.resourceId}:${initialTab}`), id = useId()
  const tabs = stationTabs.filter(([value]) => value !== 'PREPARATION' || hasCapability(user, 'STATION_MAINTENANCE'))
  const management = useQuery({ queryKey: ['stations', station.resourceId, 'client-status'], queryFn: () => stationApi.clientStatus(station.resourceId),
    enabled: Boolean(station.stationProfileId) && hasCapability(user, 'STATION_READ'), refetchInterval: 15_000 })
  const client = management.isError ? undefined : management.data
  const updateLabels: Record<string, string> = { CURRENT: 'Ažuran', DOWNLOADING: 'Preuzimanje', FAILED: 'Neuspešno ažuriranje', ROLLED_BACK: 'Vraćena prethodna verzija', UNKNOWN: 'Nije poznato' }
  const canHistory = hasCapability(user, 'GAMING_SESSION_READ') && Boolean(station.live)
  const history = usePagedQuery(['gaming-operations', 'history', user?.id, station.resourceId], (page, size) => gamingSessionApi.history(station.resourceId, page, size), 20, canHistory && tab === 'HISTORY', 15000)
  const profile = profiles.find(value => value.id === station.applicationProfileId), live = station.live
  const status = stationStatus(station), connection = connectionStatus(station), warnings = stationWarnings(station)
  const date = (value?: string) => value ? formatBusinessDateTime(value, false, 'sr-Latn-RS') : 'Nije zabeleženo'
  const canIdentity = hasCapability(user, 'MACHINE_IDENTITY_MANAGE')
  const canEmployees = hasCapability(user, 'RESOURCE_MANAGE')
  const canOperate = hasCapability(user, 'GAMING_SESSION_READ') && Boolean(live)
  const footer = (canOperate || canIdentity || canEmployees) && <div className="gm-stations-details-actions">
    <StationOperationLinks station={station} user={user} disabled={stale} />
    {(canIdentity || canEmployees) && <div>
      {canIdentity && <Button type="button" variant="secondary" disabled={handlers.administrationDisabled} onClick={() => handlers.identity(station)}>Identitet klijenta</Button>}
      {canEmployees && <Button type="button" variant="secondary" disabled={handlers.administrationDisabled} onClick={() => handlers.employees(station)}>Zaposleni</Button>}
    </div>}
  </div>
  return <Drawer open size="wide" title={station.resourceName} className="gm-stations-detail-drawer" onClose={onClose} returnFocusRef={returnFocusRef} footer={footer}>
    <div className="gm-stations-details">
        <div className="gm-stations-details-hero">
          <span className="gm-stations-detail-icon"><StationIcon /></span>
          <div><strong>{station.resourceCode}</strong><p>{station.locationName || 'Lokal nije dostupan'} · {station.areaName || 'Zona nije dostupna'}</p></div>
          <Badge tone={status.tone}>{status.label}</Badge>
        </div>
        {stale && <div className="gm-stations-warning" role="status">Podaci mogu biti zastareli. Osvežite pre operativnih ili konfiguracionih promena.
          <Button type="button" variant="secondary" onClick={onRefresh}>Osveži podatke</Button></div>}
        <Tabs idPrefix={id} label="Detalji gaming stanice" value={tab} onChange={value => setTab(value as StationTab)}
          items={tabs.map(([value, label]) => ({ id: value, label }))} />
        <section id={`${id}-panel-${tab}`} role="tabpanel" aria-labelledby={`${id}-tab-${tab}`} tabIndex={0}>
          {tab === 'OVERVIEW' && <>
            <StationIllustration />
            {station.clientEnabled && hasCapability(user, 'STATION_ADMIN_ACCESS') && <StationAdministrativeAccess key={station.resourceId} stationId={station.resourceId} gaming={live && permitsStationAction(user, live, 'TERMINATE') ? live : undefined} owner={user?.role === 'OWNER'} disabled={stale} now={now} />}
            <h3 className="gm-stations-detail-section-title">Identitet i stanje</h3>
            <dl className="gm-stations-detail-fields">
              <div><dt>Naziv</dt><dd>{station.resourceName}</dd></div><div><dt>Kod</dt><dd>{station.resourceCode}</dd></div>
              <div><dt>Lokal</dt><dd>{station.locationName || 'Nije dostupan'}</dd></div><div><dt>Zona</dt><dd>{station.areaName || 'Nije dostupna'}</dd></div>
              <div><dt>Operativno stanje</dt><dd>{operationalLabels[station.operationalStatus]}</dd></div>
              <div><dt>Efektivno stanje</dt><dd>{status.label}</dd></div>
            </dl>
            <h3 className="gm-stations-detail-section-title">Gaming Client i zaključavanje</h3>
            <dl className="gm-stations-detail-fields">
              <div><dt>Gaming Client konekcija</dt><dd><Badge tone={connection.tone}>{connection.label}</Badge></dd></div>
              <div><dt>Poslednji heartbeat</dt><dd>{date(station.lastHeartbeatAt)}{live?.staleHeartbeat && <small>Heartbeat je zastareo</small>}</dd></div>
              <div><dt>Verzija klijenta</dt><dd>{station.clientVersion || 'Nije prijavljena'}</dd></div>
              {client?.windows && <>
                <div><dt>Windows</dt><dd>{client.windows.version} {client.windows.edition} · {client.windows.architecture} · build {client.windows.build}{client.windows.revision != null && '.' + client.windows.revision}</dd></div>
                <div><dt>Windows zaštita</dt><dd>{client.windows.provider ?? 'Bez izabranog providera'} · {client.windows.verification === 'VERIFIED' ? 'Potvrđena probom' : client.windows.verification === 'SIMULATED' ? 'Simulacija' : client.windows.verification === 'DESKTOP' ? 'Administratorska radna površina' : 'Nije potvrđena'}</dd></div>
                <div><dt>Oporavak</dt><dd>{client.windows.recovery === 'READY' ? 'Zadatak proveren' : client.windows.recovery === 'SIMULATED' ? 'Simulacija' : client.windows.recovery === 'REQUIRED' ? 'Potreban oporavak' : 'Nije potvrđen'}</dd></div>
                {client.windows.limitation && <div><dt>Ograničenje</dt><dd>{client.windows.limitation}</dd></div>}
              </>}
              <div><dt>Instalacija klijenta</dt><dd>{client?.installationStatus === 'INSTALLED' ? 'Produkcioni servis' : client?.installationStatus === 'DEVELOPMENT' ? 'Razvojni režim' : 'Nije prijavljena'}</dd></div>
              <div><dt>Ažuriranje klijenta</dt><dd>{client?.updateStatus ? updateLabels[client.updateStatus] ?? client.updateStatus : 'Nije prijavljeno'}</dd></div>
              <div><dt>Lokalno održavanje</dt><dd>{client?.maintenanceActive === true ? 'Aktivno · Windows administrator' : client?.maintenanceActive === false ? 'Nije aktivno' : 'Nije prijavljeno'}{client && !client.online && <small>Poslednje prijavljeno stanje · klijent je offline</small>}</dd></div>
              {client?.errorCode && <div className="gm-stations-full"><dt>Greška klijenta</dt><dd>{clientErrorLabels[client.errorCode] ?? 'Klijent je prijavio grešku.'}<small><code>{client.errorCode}</code></small></dd></div>}
              <div><dt>Potvrda zaključavanja</dt><dd>{live ? enforcementLabels[live.enforcementStatus] ?? live.enforcementStatus : 'Operativni podatak nije dostupan'}</dd></div>
              {live?.lastLockAckAt && <div><dt>Poslednja potvrda zaključavanja</dt><dd>{date(live.lastLockAckAt)}</dd></div>}
              {Boolean(live?.commandSequence) && <div className="gm-stations-full"><dt>Poslednja komanda</dt><dd>{actionLabels[live?.commandType ?? ''] ?? live?.commandType ?? 'Komanda'} #{live?.commandSequence} · {live?.commandAcknowledgedAt ? 'Potvrđena' : 'Čeka potvrdu'}<small>{date(live?.commandAvailableAt)}</small></dd></div>}
            </dl>
            {management.isError && <p className="gm-stations-warning" role="status">Status instalacije i održavanja trenutno nije dostupan.</p>}
            {hasCapability(user, 'STATION_MAINTENANCE') && <p className="gm-stations-form-note">Lokalno održavanje i oporavak zahtevaju Windows administratorski nalog na stanici. Operativni status „Održavanje” u konfiguraciji ne isključuje Windows zaštitu.</p>}
            {warnings.length > 0 && <div className="gm-stations-detail-warnings">{warnings.map(warning => <p className="gm-stations-warning" key={warning}>{warning}</p>)}</div>}
            {live?.sessionId ? <div className="gm-stations-detail-session"><h3>{live.status === 'EXPIRED' ? 'Sesija je istekla' : 'Aktivna sesija'}</h3>
              {hasCapability(user, 'CUSTOMER_READ') && <strong>{live.customerDisplayName ?? 'Klijent nije dostupan'}</strong>}
              <div><span>Preostalo vreme</span><strong className="gm-stations-timer">{stationTimer(stationSeconds(live, now))}</strong></div>
              <dl><div><dt>Početak</dt><dd>{date(live.startedAt)}</dd></div><div><dt>Planirani kraj</dt><dd>{date(live.endsAt)}</dd></div></dl>
            </div> : <p className="gm-stations-form-note">{station.activeSessionId ? 'Stanica ima aktivnu sesiju. Detalji nisu dostupni u vašem operativnom opsegu.' : 'Nema aktivne sesije.'}</p>}
          </>}
          {tab === 'CONFIGURATION' && <>
            {hasCapability(user, 'STATION_MAINTENANCE') && station.clientEnabled && <StationClientUpdates stationId={station.resourceId} installedVersion={station.clientVersion} />}
            <dl className="gm-stations-detail-fields"><div><dt>Operativno stanje</dt><dd>{operationalLabels[station.operationalStatus]}</dd></div>
              <div><dt>Profil aplikacija</dt><dd>{station.applicationProfileName || 'Nije dodeljen'}</dd></div>
              <div><dt>Client režim</dt><dd>{station.clientMode === 'DEVELOPMENT' ? 'DEVELOPMENT · simulirana Windows zaštita' : 'PRODUCTION'}</dd></div>
              <div><dt>Gaming Client integracija</dt><dd>{station.clientEnabled ? 'Uključena' : 'Isključena · ručni režim'}</dd></div>
              <div><dt>Interval heartbeat-a</dt><dd>{station.heartbeatIntervalSeconds} s</dd></div>
              <div><dt>Tolerancija prekida veze</dt><dd>{station.offlineGraceSeconds} s</dd></div>
              <div><dt>Konfiguraciona verzija</dt><dd>v{station.configurationVersion}</dd></div></dl>
            {hasCapability(user, 'STATION_MAINTENANCE') && <Button type="button" className="gm-stations-detail-configure" variant="secondary" disabled={handlers.configurationDisabled} onClick={() => handlers.configure(station)}>Podesi stanicu</Button>}
          </>}
          {tab === 'APPLICATIONS' && (applicationLoading ? <Skeleton lines={4} label="Učitavanje profila i aplikacija" /> : applicationError
            ? <ErrorState message={stationError(applicationError, 'Profil i aplikacije nisu dostupni.')} action={<Button variant="secondary" type="button" onClick={onRefresh}>Pokušaj ponovo</Button>} />
            : !profile ? <EmptyState title="Profil aplikacija nije dostupan" description="Dodelite aktivan profil u podešavanjima stanice." />
            : <div className="gm-stations-detail-applications"><header><h3>{profile.name}</h3><Badge tone={profile.active ? 'success' : 'neutral'}>{profile.active ? 'Aktivan' : 'Neaktivan'}</Badge><p>{profile.code} · Konfiguracija v{profile.configurationVersion}</p>{profile.description && <p>{profile.description}</p>}</header>
              <p className="gm-stations-form-note">Dozvoljene aplikacije ovog profila. Ovaj prikaz ne potvrđuje koji se procesi trenutno izvršavaju.</p>
              {[...profile.entries].sort((a, b) => a.launchOrder - b.launchOrder).map(entry => { const definition = definitions.find(value => value.id === entry.applicationDefinitionId)
                return <article key={entry.id}><h4>{entry.applicationName}</h4><Badge>{applicationTypeLabels[entry.applicationType]}</Badge>
                  <dl><div><dt>Obavezan proces</dt><dd>{entry.requiredProcess ? 'Da' : 'Ne'}</dd></div><div><dt>Automatsko pokretanje</dt><dd>{entry.autoStart ? 'Da' : 'Ne'}</dd></div>
                    <div><dt>Redosled pokretanja</dt><dd>{entry.launchOrder}</dd></div><div><dt>Grupa zavisnosti</dt><dd>{entry.dependencyGroup || 'Samostalno'}</dd></div>
                    {definition && <div className="gm-stations-full"><dt>Izvršna datoteka</dt><dd><code>{definition.executablePath}</code></dd></div>}
                    {entry.argumentsOverride && <div className="gm-stations-full"><dt>Argumenti profila</dt><dd><code>{entry.argumentsOverride}</code></dd></div>}</dl>
                </article>
              })}
            </div>)}
          {tab === 'PREPARATION' && <StationSetupSteps station={station} user={user} handlers={handlers}/>}
          {tab === 'HISTORY' && (!canHistory ? <EmptyState title="Istorija nije dostupna" description="Istorija je dostupna samo za stanice u vašem Gaming Operations opsegu." />
            : history.isLoading ? <Skeleton lines={5} label="Učitavanje istorije stanice" /> : history.isError ? <ErrorState message={stationError(history.error, 'Istoriju nije moguće učitati.')} action={<Button variant="secondary" type="button" onClick={() => history.refetch()}>Pokušaj ponovo</Button>} />
              : !history.data?.content.length ? <EmptyState title="Nema zabeleženih događaja" description="Komande i promene potvrde zaključavanja prikazivaće se ovde." />
                : <div className="gm-stations-history"><p className="gm-stations-form-note">Poslednji zabeleženi događaji · osveženo {date(new Date(history.dataUpdatedAt).toISOString())}</p>
                  {history.data.content.map((entry, index) => <article key={`${entry.category}-${entry.occurredAt}-${index}`}><div><strong>{actionLabels[entry.action] ?? entry.action}</strong>
                    <Badge tone={entry.status === 'PENDING' ? 'warning' : entry.status === 'OFFLINE' ? 'danger' : 'neutral'}>{historyStatusLabels[entry.status] ?? entry.status}</Badge></div>
                    <time dateTime={entry.occurredAt}>{date(entry.occurredAt)}</time><small>{entry.category === 'COMMAND' ? 'Komanda' : 'Potvrda zaključavanja'}{entry.commandSequence ? ` · #${entry.commandSequence}` : ''}</small>
                    {entry.details && <p>{entry.details}</p>}{entry.correlationId && <small>ID praćenja: <code>{entry.correlationId}</code></small>}</article>)}
                </div>)}
          {tab === 'HISTORY' && canHistory && history.data && <Pagination page={history.page} onPageChange={history.setPage} totalPages={history.data.totalPages} totalElements={history.data.totalElements} pageSize={20} loading={history.isFetching} />}
        </section>
    </div>
  </Drawer>
}
