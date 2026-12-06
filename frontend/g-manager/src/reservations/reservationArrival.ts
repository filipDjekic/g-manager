import type { Reservation, ReservationDetail } from '../types/reservation.types'

type Arrival = Pick<Reservation | ReservationDetail, 'status' | 'startTime' | 'endTime' | 'arrivalDeadline' | 'waitingForLogin'>

export function reservationArrival(value: Arrival, now: number) {
  if (!value.arrivalDeadline || value.status !== 'CONFIRMED') return undefined
  const start = Date.parse(value.startTime)
  if (value.waitingForLogin) return 'waiting'
  if (now < start) return 'upcoming'
  if (now >= Date.parse(value.endTime) || now > Date.parse(value.arrivalDeadline)) return 'overdue'
  return now >= start + 60_000 ? 'late' : 'ready'
}
