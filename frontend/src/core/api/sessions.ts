import type { Ports } from '../ports'
import { obj, str } from '../decode'
import { lists, type Lists } from '../wire/session'
import { request, type Result } from './client'

export const getLists = (ports: Ports): Promise<Result<Lists>> =>
  request(ports, { method: 'GET', path: '/api/lists' }, lists)

/**
 * Send a message to a session. `mode: 'queue'` asks the gateway to treat
 * the text only as a message: it never answers an open question.
 */
export const sendMessage = (ports: Ports, sessionId: string, message: string): Promise<Result<{ kind: string }>> =>
  request(
    ports,
    { method: 'POST', path: `/api/sessions/${encodeURIComponent(sessionId)}/send`, body: { message, mode: 'queue' } },
    obj({ kind: str }),
  )
