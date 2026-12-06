export type ReservationStatus =
  | 'PENDING' | 'CONFIRMED' | 'REJECTED' | 'CANCELLED' | 'COMPLETED' | 'REALIZED' | 'NO_SHOW'

export type ReservationDetailAction = ReservationStatus | 'EDIT' | 'ASSIGN_RESOURCE' | 'REALIZE'

export interface MyReservationSummary {
  upcomingReservations: number; todayReservations: number; completedReservations: number
  today: string; timezone: string; serverTime: string
  nextSevenDaysReservations: number
}

export interface ReservationSummary {
  todayReservations: number
  upcomingReservations: number
  uniqueCustomers: number
  cancelledTodayAppointments: number
  today: string
  upcomingThrough: string
  customersFrom: string
  customersTo: string
  timezone: string
  serverTime?: string
}

export interface Reservation {
  id: string
  serviceName?: string
  customerName?: string
  employeeName?: string | null
  allowedActions?: ReservationStatus[]
  customerId: string | null
  employeeId: string | null
  serviceId: string
  locationId?: string | null
  resourceId?: string | null
  recurrenceSeriesId?: string | null
  resourceCode?: string | null
  resourceName?: string | null
  locationName?: string | null
  resourceRequired?: boolean
  canManage?: boolean
  readOnly?: boolean
  canEdit?: boolean
  arrivalDeadline?: string | null
  waitingForLogin?: boolean
  startTime: string
  endTime: string
  status: ReservationStatus
  note: string | null
  createdAt: string
  updatedAt: string
  version: number
}

export interface ReservationHistoryItem {
  fromStatus: ReservationStatus
  toStatus: ReservationStatus
  reason: string | null
  occurredAt: string
}

export interface ReservationDetail {
  id: string
  customerName: string
  customerContact: string | null
  employeeName: string | null
  serviceName: string
  durationMinutes: number | null
  startTime: string
  endTime: string
  status: ReservationStatus
  note: string | null
  createdAt: string
  updatedAt: string
  version: number
  allowedActions: ReservationStatus[]
  history: ReservationHistoryItem[]
  serviceId?: string
  locationId?: string | null
  locationName?: string | null
  resourceId?: string | null
  resourceCode?: string | null
  resourceName?: string | null
  resourceRequired?: boolean
  canManage?: boolean
  readOnly?: boolean
  canEdit?: boolean
  arrivalDeadline?: string | null
  waitingForLogin?: boolean
  canAssignResource?: boolean
  serverTime?: string
}

export type ReservationScope = 'ALL' | 'MANAGEABLE'

export interface UpdateReservationInput { version: number; startTime?: string; resourceId?: string; note?: string; durationMinutes?: number }

export interface CreateReservationInput {
  areaId?: string
  durationMinutes?: number
  customerId?: string
  employeeId?: string
  serviceId: string
  resourceId?: string
  locationId?: string
  startTime: string
  note?: string
}

export interface ReservationBookingPlan {
  timezone: string; serverTime: string; date: string; startTime: string | null; endTime: string | null
  available: boolean; reason: string | null; resourceId: string | null; employeeId: string | null | null
  intervals: Array<{ startTime: string; endTime: string; status: 'AVAILABLE' | 'OCCUPIED' | 'CLOSED' | 'UNAVAILABLE' }>
  alternatives: Array<{ startTime: string; endTime: string; resourceId: string | null; employeeId: string | null }>
}

export type RecurrenceFrequency = 'WEEKLY' | 'MONTHLY'
export type RecurrenceConflictPolicy = 'ALL_OR_NOTHING' | 'SKIP_CONFLICTS'
export interface RecurrenceInput extends CreateReservationInput {
  frequency: RecurrenceFrequency
  interval: number
  occurrences: number
  conflictPolicy: RecurrenceConflictPolicy
}
export type ReservationCreationRequest =
  | { kind: 'SINGLE'; input: CreateReservationInput }
  | { kind: 'RECURRING'; input: RecurrenceInput }

export interface RecurrenceOccurrence {
  startTime: string; endTime: string; available: boolean; reason: string | null
  resourceId?: string | null; resourceCode?: string | null; resourceName?: string | null
  locationId?: string | null; locationName?: string | null
}
export interface RecurrencePreview { timezone: string; occurrences: RecurrenceOccurrence[]; availableCount?: number; conflictCount?: number; reservationsToCreate?: number }
export interface RecurrenceCreateResult { seriesId: string; created: Reservation[]; skipped: RecurrenceOccurrence[] }

export interface CalendarReservation {
  id: string
  employeeId: string | null
  employeeName: string | null
  customerName: string
  serviceName: string
  startTime: string
  endTime: string
  status: ReservationStatus
  version: number
  allowedActions: ReservationStatus[]
  resourceId?:string;resourceName?:string;resourceCode?:string;locationName?:string;canManage?:boolean;readOnly?:boolean
}

export interface CalendarResource {
  id: string; code: string; name: string; type: import('./resource.types').ResourceType
  locationId: string; locationName: string; areaId: string; areaName: string
  canManage: boolean; currentRestriction: string | null
}
export interface CalendarContext {
  timezone: string; serverTime: string; rangeStart: string; rangeEnd: string; occupiedStations: number
  locations: Array<{id: string; name: string; windows: Array<{startTime: string; endTime: string}>}>
  areas: Array<{id: string; locationId: string; locationName: string; name: string; active: boolean; displayOrder: number}>
  resources: CalendarResource[]
  occupancy: Array<{resourceId: string; startTime: string; endTime: string; kind: 'RESERVATION' | 'SESSION'}>
  employeeBlocks: Array<{startTime: string; endTime: string; kind: 'RESERVATION' | 'TIME_OFF'}>
}
