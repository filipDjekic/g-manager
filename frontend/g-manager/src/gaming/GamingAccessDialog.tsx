import { useQuery, useQueryClient } from '@tanstack/react-query'
import { useId, useState, type ReactNode, type RefObject } from 'react'
import { gamingTimeApi, type GamingAccess } from '../api/gamingTimeApi'
import { isConflictResponse } from '../api/idempotency'
import { Alert, Button, Modal } from '../components/ui'
import { formatBusinessDateTime, formatBusinessTime } from '../reservations/dateTime'
import { remaining } from './presentation'
import { useFinancialCommand } from './useFinancialCommand'

const currency = new Intl.NumberFormat('sr-Latn-RS', { style: 'currency', currency: 'RSD' })
const explanations: Record<string, string> = {
  'Requested time exceeds opening hours or the next reservation': 'Trajanje prelazi radno vreme ili početak sledeće rezervacije.',
  'Requested time exceeds the maximum session duration': 'Trajanje prelazi maksimalno dozvoljeno trajanje sesije.',
  'Customer or station is already assigned or playing': 'Klijent ili računar već ima dodelu ili aktivnu sesiju.',
  'Cash recording is not permitted': 'Nemate dozvolu za evidentiranje gotovine.',
  'Gaming minute price has not been configured': 'Cena gaming minuta još nije podešena.',
  'Gaming Client is unavailable': 'Windows Client trenutno nije dostupan.',
  'Gaming station client is offline': 'Windows Client trenutno nije povezan.',
  'Gaming station has not acknowledged a safe local lock': 'Računar još nije potvrdio bezbedno zaključavanje.',
  'Privacy preparation is required before the next session': 'Računar mora da se pripremi za sledećeg klijenta.',
}

type Props = {
  access?: GamingAccess
  title: string
  onClose: () => void
  onCompleted?: () => void
  initialFocusRef?: RefObject<HTMLElement | null>
  fields?: (locked: boolean) => ReactNode
}

export function GamingAccessDialog({ access, title, onClose, onCompleted, initialFocusRef, fields }: Props) {
  const id = useId()
  const client = useQueryClient()
  const [cashToken, setCashToken] = useState('')
  const quote = useQuery({
    queryKey: ['gaming-access', access],
    queryFn: () => gamingTimeApi.quoteAccess(access!),
    enabled: !!access,
    refetchInterval: 15000,
    retry: false,
  })
  const command = useFinancialCommand(() => {
    void client.invalidateQueries({ queryKey: ['reservations'] })
    void client.invalidateQueries({ queryKey: ['gaming-access'] })
    onCompleted?.()
    onClose()
  }, cause => isConflictResponse(cause)
    ? 'Podaci su se promenili. Proverite osveženi obračun i ponovo potvrdite.'
    : 'Operacija nije uspela. Proverite podatke i pokušajte ponovo.')
  const value = quote.isError ? undefined : quote.data
  const needsCash = !!value?.purchaseMinutes
  const canSubmit = value?.ready && !quote.isFetching && (!needsCash || cashToken === value.token)
  const extension = access && 'sessionId' in access
  const label = extension
    ? needsCash ? 'Naplati i produži sesiju' : 'Produži sesiju'
    : needsCash ? 'Naplati i dodeli računar' : 'Dodeli računar'
  return <Modal open size="small" title={title} onClose={onClose} closeDisabled={command.locked} initialFocusRef={initialFocusRef}
    footer={<div className="dialog-actions">
      <Button type="button" variant="secondary" disabled={command.locked} onClick={onClose}>Zatvori</Button>
      <Button type="submit" form={id} loading={command.busy} disabled={command.locked || !canSubmit}>{label}</Button>
    </div>}>
    <form id={id} className="ui-form-grid" onSubmit={event => {
      event.preventDefault()
      if (!access || !value || !canSubmit || command.locked) return
      void command.run(async key => {
        try {
          await gamingTimeApi.confirmAccess(access, value.token, needsCash, key)
        } catch (cause) {
          if (isConflictResponse(cause)) {
            setCashToken('')
            void quote.refetch()
          }
          throw cause
        }
      })
    }}>
      {command.feedback}
      {fields?.(command.locked)}
      {access && quote.isPending && <p role="status">Provera raspoloživosti i cene…</p>}
      {quote.isError && <Alert tone="danger">
        Obračun nije dostupan. Proverite da li su klijent, računar i termin i dalje dostupni.
        <Button variant="secondary" type="button" disabled={command.locked} onClick={() => void quote.refetch()}>Osveži obračun</Button>
      </Alert>}
      {value && <>
        <dl className="reservation-detail">
          <div><dt>Klijent</dt><dd>{value.customerName}</dd></div>
          <div><dt>Računar</dt><dd>{value.resourceName}</dd></div>
          <div><dt>Lokal i zona</dt><dd>{[value.locationName, value.areaName].filter(Boolean).join(' · ')}</dd></div>
          {value.reservationStart && value.reservationEnd
            ? <div><dt>Rezervacija</dt><dd>{formatBusinessDateTime(value.reservationStart)} – {formatBusinessDateTime(value.reservationEnd)}</dd></div>
            : extension && <div><dt>Novi kraj termina</dt><dd>{formatBusinessTime(value.accessUntil)}</dd></div>}
          <div><dt>{value.reservationStart || extension ? 'Potrebno preostalo vreme' : 'Trajanje'}</dt><dd>{value.requiredMinutes} min</dd></div>
          <div><dt>Raspoloživo vreme</dt><dd>{remaining(value.balanceSeconds)}</dd></div>
          <div><dt>Nedostaje</dt><dd>{value.shortfallMinutes} min</dd></div>
          {value.purchaseMinutes !== value.shortfallMinutes && <div><dt>Za kupovinu</dt><dd>{value.purchaseMinutes} min</dd></div>}
          {value.pricePerMinute != null && <div><dt>Cena po satu</dt><dd>{currency.format(value.pricePerMinute * 60)}</dd></div>}
          <div><dt>Za naplatu</dt><dd><strong>{value.total == null ? '—' : currency.format(value.total)}</strong></dd></div>
        </dl>
        {value.ready ? <p role="status">{extension ? 'Produženje je dostupno.' : 'Računar je spreman za dodelu.'}</p>
          : <Alert tone="warning">{explanations[value.reason ?? ''] ?? 'Računar ili termin trenutno nije spreman.'}</Alert>}
        {value.ready && !extension && <p>Vreme počinje da se troši po prijavi na Windows Client. Ako dodela istekne, kupljeni minuti ostaju na nalogu.</p>}
        {value.ready && needsCash && <label className="ui-check">
          <input type="checkbox" checked={cashToken === value.token} disabled={command.locked || quote.isFetching}
            onChange={event => setCashToken(event.target.checked ? value.token : '')} /> Primio/la sam prikazani iznos u gotovini
        </label>}
      </>}
    </form>
  </Modal>
}
