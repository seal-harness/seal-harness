import type { Ports } from '../ports'
import { arr, DecodeError, nullable, num, obj, str } from '../decode'
import type { SendReply } from '../sessions/commands'
import { lists, type Lists, type ParkingStatus } from '../wire/session'
import { request, type Result } from './client'

export const getLists = (ports: Ports): Promise<Result<Lists>> =>
  request(ports, { method: 'GET', path: '/api/lists' }, lists)

/**
 * Send a message to a session. `mode: 'queue'` asks the gateway to treat
 * the text only as a message: it never answers an open question.
 * `attachments` are ids of files already uploaded to this session.
 */
export const sendMessage = (ports: Ports, sessionId: string, message: string, attachments: string[] = []): Promise<Result<SendReply>> =>
  request(
    ports,
    {
      method: 'POST',
      path: `/api/sessions/${encodeURIComponent(sessionId)}/send`,
      body: attachments.length ? { message, mode: 'queue', attachments } : { message, mode: 'queue' },
    },
    (v, at) => {
      const r = obj({ kind: str, response: nullable(str), session_id: nullable(str) })(v, at)
      return { kind: r.kind, response: r.response, sessionId: r.session_id }
    },
  )

/** Give the session a title, or clear it with null so Seal names it again. */
export const setDescription = (ports: Ports, sessionId: string, description: string | null): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: `/api/sessions/${encodeURIComponent(sessionId)}/description`, body: { description } }, (v) => v)

/** How many tokens a model's context window holds. */
export const getContextWindow = (ports: Ports, provider: string, model: string): Promise<Result<number>> =>
  request(
    ports,
    { method: 'GET', path: `/api/providers/${encodeURIComponent(provider)}/models/${encodeURIComponent(model)}/context` },
    (v, at) => obj({ contextWindow: num })(v, at).contextWindow,
  )

/** Create an empty session. Fields left out use Seal's defaults. */
export const createSession = (
  ports: Ports,
  choice: { agent?: string; provider?: string; model?: string; machine?: string },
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

/**
 * Set the status a person chose for a session (active, backlog, done,
 * canceled). A local metadata write against this gateway — no new destination,
 * and nothing about the session's transcript or its tab.
 */
export const setSessionStatus = (ports: Ports, sessionId: string, status: ParkingStatus): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: `/api/sessions/${encodeURIComponent(sessionId)}/status`, body: { status } }, (v) => v)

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
