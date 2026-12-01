import type { Ports } from '../ports'
import { arr, bool, DecodeError, obj, str } from '../decode'
import { lists, sessionInfo, type Lists, type SessionInfo } from '../wire/session'
import { request, type Result } from './client'

export const getLists = (ports: Ports): Promise<Result<Lists>> =>
  request(ports, { method: 'GET', path: '/api/lists' }, lists)

/**
 * Send a message to a session. `mode: 'queue'` asks the gateway to treat
 * the text only as a message: it never answers an open question.
 * `attachments` are ids of files already uploaded to this session.
 */
export const sendMessage = (ports: Ports, sessionId: string, message: string, attachments: string[] = []): Promise<Result<{ kind: string }>> =>
  request(
    ports,
    {
      method: 'POST',
      path: `/api/sessions/${encodeURIComponent(sessionId)}/send`,
      body: attachments.length ? { message, mode: 'queue', attachments } : { message, mode: 'queue' },
    },
    obj({ kind: str }),
  )

/** Create an empty session. Fields left out use Seal's defaults. */
export const createSession = (
  ports: Ports,
  choice: { agent?: string; provider?: string; model?: string },
): Promise<Result<{ session_id: string }>> =>
  request(ports, { method: 'POST', path: '/api/sessions/new', body: choice }, obj({ session_id: str }))

/** A new session that starts with a copy of the first `at` conversation lines of session `from`. */
export const createFork = (ports: Ports, from: string, at: number): Promise<Result<{ session_id: string }>> =>
  request(ports, { method: 'POST', path: '/api/sessions/new', body: { branch_from: from, branch_conv_len: at } }, obj({ session_id: str }))

/** A provider as the new-session page needs it: whether it can be used, and its models. */
export type ProviderModels = { name: string; configured: boolean; models: string[] }

export const listProviderModels = (ports: Ports): Promise<Result<ProviderModels[]>> =>
  request(
    ports,
    { method: 'GET', path: '/api/providers' },
    arr(obj({ name: str, configured: (v: unknown) => v === true, models: (v, at) => (v == null ? [] : arr(str)(v, at)) })),
  )

/** Archive a session, or bring it back. */
export const setArchived = (ports: Ports, sessionId: string, archived: boolean): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: `/api/sessions/${encodeURIComponent(sessionId)}/archived`, body: { archived } }, (v) => v)

/** Most results asked for at once; the gateway allows up to 50. */
export const SEARCH_LIMIT = 20

/** Sessions whose messages contain `query`, each with a short excerpt of plain text. */
export const searchSessions = (
  ports: Ports,
  query: string,
): Promise<Result<{ session: SessionInfo; archived: boolean; excerpt: string }[]>> =>
  request(
    ports,
    { method: 'GET', path: `/api/sessions/search?q=${encodeURIComponent(query)}&limit=${SEARCH_LIMIT}` },
    arr(obj({ session: sessionInfo, archived: bool, excerpt: str })),
  )

/** Whether the session has a turn running, from its state route. */
export const getTurnRunning = (ports: Ports, sessionId: string): Promise<Result<boolean>> =>
  request(
    ports,
    { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/state` },
    (v) => {
      if (typeof v !== 'object' || v === null || !('turn' in v)) throw new DecodeError('state: expected an object with turn')
      return (v as { turn: unknown }).turn !== null
    },
  )
