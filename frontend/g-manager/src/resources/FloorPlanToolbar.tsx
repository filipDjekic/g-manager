import { Badge, Button, Input, Select } from '../components/ui'

export type FloorPlanTool = 'select' | 'room' | 'wall' | 'door' | 'resource'
const tools: { id: FloorPlanTool; label: string; icon: string }[] = [
  { id:'select',label:'Izaberi',icon:'M5 3l14 10-7 1-3 7z' },
  { id:'room',label:'Prostorija',icon:'M4 4h16v16H4z' },
  { id:'wall',label:'Zid',icon:'M4 12h16' },
  { id:'door',label:'Vrata / prolaz',icon:'M5 20V4h12v16M5 12h12m0 0 4-4m-4 4 4 4' },
  { id:'resource',label:'Postavi resurs',icon:'M3 4h18v13H3zM8 21h8m-4-4v4' },
]
function ToolIcon({ path }: { path: string }) { return <svg viewBox="0 0 24 24" aria-hidden="true"><path d={path}/></svg> }
export function FloorPlanToolbar({ tool, onTool, busy, dragging, snap, onSnap, onAdd, onSave, onCancel, placing, onPlacing, resources }: {
  tool: FloorPlanTool; onTool: (tool: FloorPlanTool) => void; busy: boolean; onAdd: () => void; onSave: () => void; onCancel: () => void
  placing: string; onPlacing: (value: string) => void; resources: { id: string; name: string; areaName?: string }[]
  dragging: boolean; snap: boolean; onSnap: (value: boolean) => void
}) {
  return <div className="resource-map-toolbar" role="toolbar" aria-label="Alati za uređivanje mape">
    <div className="resource-toolbar-group resource-toolbar-status"><Badge tone="info"><span className="resource-editing-badge"><i/>Uređivanje je aktivno</span></Badge></div>
    <div className="resource-toolbar-group resource-toolbar-settings"><label className="resource-snap-control inline-toggle"><Input type="checkbox" checked={snap} disabled={busy || dragging} onChange={event => onSnap(event.target.checked)} /> Poravnaj prema mreži</label></div>
    <div className="resource-toolbar-group resource-toolbar-tools"><span className="resource-toolbar-caption">Alati za raspored</span><div className="resource-tool-switcher">
      {tools.map(item => <Button key={item.id} variant="secondary" className="resource-tool-button" aria-pressed={tool===item.id} disabled={busy || dragging} onClick={() => onTool(item.id)}><ToolIcon path={item.icon}/>{item.label}</Button>)}
    </div>{['room','wall','door'].includes(tool) && <Button variant="secondary" disabled={busy || dragging} onClick={onAdd}>Dodaj u centar</Button>}
    {tool==='resource'&&<label className="resource-placement-select">Postojeći resurs<Select disabled={busy || resources.length===0} value={placing} onChange={event=>onPlacing(event.target.value)}><option value="">{resources.length===0?'Svi resursi su već postavljeni na mapi':'Izaberite resurs'}</option>
      {resources.map(resource=><option key={resource.id} value={resource.id}>{resource.name} · {resource.areaName}</option>)}</Select></label>}</div>
    <div className="resource-toolbar-group resource-toolbar-actions"><span className="resource-toolbar-caption">Akcije</span><div className="resource-toolbar-action-buttons"><Button className="resource-save-layout" loading={busy} disabled={dragging} onClick={onSave}><ToolIcon path="M5 3h12l4 4v14H3V3zm2 0v6h10V3m-9 18v-8h10v8"/>Sačuvaj raspored</Button><Button variant="secondary" className="resource-cancel-layout" disabled={busy || dragging} onClick={onCancel}><ToolIcon path="m6 6 12 12M18 6 6 18"/>Otkaži</Button></div></div>
  </div>
}
