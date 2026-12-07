import { gamingTimeApi } from '../api/gamingTimeApi'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { gamingSessionApi, connectGamingSessionStream } from '../api/gamingSessionApi'
import { customerApi } from '../api/customerApi'
import type { GamingOperationsBoard, GamingSessionEvent, GamingStationAction, GamingStationBoardStatus } from '../types/gamingSession.types'
import { GamingSessionsPage } from './GamingSessionsPage'
import { MemoryRouter } from 'react-router-dom'
import { useAuthStore } from '../auth/authStore'
import { authUser } from '../test/fixtures'

vi.mock('../api/gamingSessionApi',()=>({gamingSessionApi:{board:vi.fn(),health:vi.fn(),start:vi.fn(),extend:vi.fn(),terminate:vi.fn()},connectGamingSessionStream:vi.fn()}))
vi.mock('../api/gamingTimeApi',()=>({gamingTimeApi:{price:vi.fn().mockResolvedValue({pricePerMinute:'2.50',version:1}),history:vi.fn().mockResolvedValue({content:[],totalElements:0,totalPages:0}),grant:vi.fn(),account:vi.fn().mockResolvedValue({balanceSeconds:7200,assignments:[],serverTime:'2026-08-15T12:00:00Z'})}}))
vi.mock('../api/customerApi',()=>({customerApi:{list:vi.fn()}}))
const statuses:GamingStationBoardStatus[]=['AVAILABLE','ACTIVE','MAINTENANCE','OFFLINE','EXPIRED','LOCK_PENDING','RETIRED']
const labels=['Slobodan','Aktivna sesija','Održavanje','Bez veze','Sesija istekla','Čeka zaključavanje','Van upotrebe']
function response():GamingOperationsBoard{return{serverTime:'2026-08-15T12:00:00Z',stations:statuses.map((status,index)=>({
  resourceId:`station-${index}`,resourceCode:`PC-${index}`,resourceName:`Stanica ${index}`,locationId:'location-1',status,
  clientEnabled:false,staleHeartbeat:false,enforcementStatus:status==='LOCK_PENDING'?'LOCK_PENDING':'LOCKED',remainingSeconds:status==='ACTIVE'?3600:0,sessionId:status==='ACTIVE'?'session-1':undefined,
  customerId:status==='ACTIVE'?'customer-1':undefined,customerDisplayName:status==='ACTIVE'?'Milica Manager':undefined,
  startedAt:status==='ACTIVE'?'2026-08-15T11:00:00Z':undefined,endsAt:status==='ACTIVE'?'2026-08-15T13:00:00Z':undefined,
  sessionVersion:status==='ACTIVE'?4:undefined,allowedActions:(status==='ACTIVE'?['EXTEND','TERMINATE']:status==='AVAILABLE'?['START']:[]) as GamingStationAction[],
}))}}
function setup(url = '/gaming-sessions'){const client=new QueryClient({defaultOptions:{queries:{retry:false}}});return render(<QueryClientProvider client={client}><MemoryRouter initialEntries={[url]}><GamingSessionsPage/></MemoryRouter></QueryClientProvider>)}

describe('Gaming operations board',()=>{
  beforeEach(()=>{useAuthStore.setState({user:authUser('OWNER'),accessToken:'test-token',isInitializing:false});vi.clearAllMocks();vi.mocked(gamingSessionApi.board).mockResolvedValue(response());vi.mocked(customerApi.list).mockResolvedValue({content:[],page:0,size:8,totalElements:0,totalPages:0});vi.mocked(connectGamingSessionStream).mockReturnValue(()=>{})
    vi.mocked(gamingSessionApi.health).mockResolvedValue({ checkedAt: '2026-08-15T12:00:00Z', backend: 'UP', database: 'UP', financialLedger: 'UP' })
  })
  it('renders every operational station state and authoritative countdown even with the legacy sessions parameter',async()=>{setup('/gaming-sessions?sessions=true');await screen.findByText('Stanica 6');for(const label of labels)expect(screen.getAllByText(label).some(element=>element.tagName!=='OPTION')).toBe(true);expect(screen.getAllByLabelText(/Preostalo vreme 1h 0m/)[0]).toBeVisible()})
  it('extends the same active session and immediately refreshes its projection',async()=>{vi.mocked(gamingTimeApi.grant).mockResolvedValue({} as never);setup();const user=userEvent.setup();await user.click((await screen.findAllByRole('button',{name:'Pregled stanice Stanica 1'}))[0]);await user.click(await within(await screen.findByRole('dialog', {name:'Detalji računara'})).findByRole('button',{name:'+60 min'}));
    await waitFor(()=>expect(screen.getByRole('button',{name:'Potvrdi uplatu'})).toBeEnabled()); await user.click(screen.getByRole('button',{name:'Potvrdi uplatu'}));
    await waitFor(()=>expect(gamingTimeApi.grant).toHaveBeenCalledWith('customer-1',expect.objectContaining({minutes:60,priceVersion:1}),expect.any(String)));await waitFor(()=>expect(gamingSessionApi.board).toHaveBeenCalledTimes(2))})
  it('retries an ambiguous extension with the original version and idempotency key after the board changes',async()=>{
    const changed=response();changed.stations[1].sessionVersion=5
    vi.mocked(gamingSessionApi.board).mockResolvedValueOnce(response()).mockResolvedValue(changed)
    vi.mocked(gamingTimeApi.grant).mockRejectedValueOnce(Object.assign(new Error('Network Error'), { isAxiosError: true, code: 'ERR_NETWORK' })).mockResolvedValue({} as never)
    setup();const user=userEvent.setup();await user.click((await screen.findAllByRole('button',{name:'Pregled stanice Stanica 1'}))[0]);await user.click(await within(await screen.findByRole('dialog', {name:'Detalji računara'})).findByRole('button',{name:'+60 min'}))
    await waitFor(()=>expect(screen.getByRole('button',{name:'Potvrdi uplatu'})).toBeEnabled()); const confirm=await screen.findByRole('button',{name:'Potvrdi uplatu'});await waitFor(()=>expect(confirm).toBeEnabled());await user.click(confirm)
    const retry=await screen.findByRole('button',{name:'Proveri prethodni zahtev'})
    await waitFor(()=>expect(retry).toBeEnabled());expect(screen.getByRole('button',{name:'Potvrdi uplatu'})).toBeDisabled()
    const original=vi.mocked(gamingTimeApi.grant).mock.calls[0]
    await user.click(retry);await waitFor(()=>expect(gamingTimeApi.grant).toHaveBeenCalledTimes(2))
    expect(vi.mocked(gamingTimeApi.grant).mock.calls[1]).toEqual(original)
    await waitFor(()=>expect(screen.queryByRole('button',{name:'Proveri prethodni zahtev'})).not.toBeInTheDocument())
  })
  it('invalidates the board when a session SSE event arrives',async()=>{let emit:((event:GamingSessionEvent)=>void)|undefined;vi.mocked(connectGamingSessionStream).mockImplementation(callback=>{emit=callback;return()=>{}});setup();await screen.findByText('Stanica 0');emit?.({eventId:'e1',type:'GAMING_SESSION_STARTED',sessionId:'session-1',occurredAt:'2026-08-15T12:00:00Z'});
    await waitFor(()=>expect(gamingSessionApi.board).toHaveBeenCalledTimes(2))})
})
