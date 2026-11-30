import type { Ports } from '../ports'
import { lists, type Lists } from '../wire/session'
import { request, type Result } from './client'

export const getLists = (ports: Ports): Promise<Result<Lists>> =>
  request(ports, { method: 'GET', path: '/api/lists' }, lists)
