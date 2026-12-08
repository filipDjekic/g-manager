import { apiClient } from './client'
import type { PageResponse } from '../types/api.types'
import type { CreateOrderInput, CustomerOrderDetail, ManagedOrder, Order, OrderStatistics, OrderStatus } from '../types/order.types'
import type { BulkItem, BulkOperationResponse } from '../types/bulk.types'

export interface OrderFilters {
  page: number
  size: number
  status?: OrderStatus
  handledBy?: string
  from?: string
  to?: string
  search?: string
  sort?: 'createdAt' | 'updatedAt' | 'status' | 'totalPrice'
  direction?: 'ASC' | 'DESC'
}

export const orderApi = {
  create: (input: CreateOrderInput, idempotencyKey: string) =>
    apiClient.post<Order>('/orders', input, {
      headers: { 'Idempotency-Key': idempotencyKey },
    }).then(({ data }) => data),
  mine: (params: OrderFilters) =>
    apiClient.get<PageResponse<Order>>('/orders/me', { params }).then(({ data }) => data),
  mineDetail: (id: string) => apiClient.get<CustomerOrderDetail>(`/orders/me/${encodeURIComponent(id)}`).then(({ data }) => data),
  list: (params: OrderFilters) =>
    apiClient.get<PageResponse<ManagedOrder>>('/orders', { params }).then(({ data }) => data),
  detail: (id: string) => apiClient.get<ManagedOrder>(`/orders/${id}`).then(({ data }) => data),
  unclaimedCount: (signal?: AbortSignal) =>
    apiClient.get<{ unclaimedCount: number }>('/orders/unclaimed-count', { signal }).then(({ data }) => data.unclaimedCount),
  statistics: (params: Pick<OrderFilters, 'from' | 'to' | 'handledBy'>) =>
    apiClient.get<OrderStatistics>('/orders/statistics', { params }).then(({ data }) => data),
  changeStatus: (order: Pick<Order, 'id' | 'version'>, status: OrderStatus) =>
    apiClient.patch<Order>(`/orders/${order.id}/status`, {
      status,
      version: order.version,
    }).then(({ data }) => data),
  bulkStatus: (status: OrderStatus, items: BulkItem[]) =>
    apiClient.patch<BulkOperationResponse>('/orders/bulk/status', { status, items }).then(({ data }) => data),
}
