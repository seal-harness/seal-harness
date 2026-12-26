import type { Ports } from '../ports'
import { arr, bool, DecodeError, nullable, obj, str, type Decoder } from '../decode'
import type { Ask, AskOption } from '../wire/stream'
import { request, type Result } from './client'

const option: Decoder<AskOption> = (v, at) => {
  const o = obj({ label: str, description: nullable(str) })(v, at)
  return o.description === null ? { label: o.label } : { label: o.label, description: o.description }
}

const question: Decoder<Ask> = (v, at) => {
  const q = obj({ id: str, question: str, kind: nullable(str), options: nullable(arr(option)) })(v, at)
  if (q.id === '') throw new DecodeError(`${at ?? 'question'}: empty id`)
  return { id: q.id, question: q.question, kind: q.kind, options: q.options ?? [] }
}

const path = (sessionId: string) => `/api/sessions/${encodeURIComponent(sessionId)}/questions`

/** The session's open questions, oldest first. */
export const getQuestions = (ports: Ports, sessionId: string): Promise<Result<Ask[]>> =>
  request(ports, { method: 'GET', path: path(sessionId) }, arr(question))

/**
 * Answers an open question with text (a choice's label or a typed answer).
 * `accepted: false` means the question was no longer open: already
 * answered, cancelled, or unknown to the server.
 */
export const answerQuestion = (
  ports: Ports,
  sessionId: string,
  askId: string,
  answer: string,
): Promise<Result<{ accepted: boolean }>> =>
  request(
    ports,
    { method: 'POST', path: `${path(sessionId)}/${encodeURIComponent(askId)}/answer`, body: { answer } },
    obj({ accepted: bool }),
  )

/** How far an approval reaches: this call, the rest of the session, every session, or not at all. */
export type ApprovalScope = 'once' | 'for_session' | 'always' | 'rejected'

/**
 * Decides an open approval. `accepted: false` means it was no longer open:
 * already decided, cancelled, or unknown to the server.
 */
export const decideApproval = (
  ports: Ports,
  sessionId: string,
  askId: string,
  scope: ApprovalScope,
): Promise<Result<{ accepted: boolean }>> =>
  request(
    ports,
    { method: 'POST', path: `${path(sessionId)}/${encodeURIComponent(askId)}/answer`, body: { scope } },
    obj({ accepted: bool }),
  )

/**
 * Cancels an open question: the agent hears that it was cancelled.
 * `cancelled: false` means it was no longer open.
 */
export const cancelQuestion = (ports: Ports, sessionId: string, askId: string): Promise<Result<{ cancelled: boolean }>> =>
  request(
    ports,
    { method: 'POST', path: `${path(sessionId)}/${encodeURIComponent(askId)}/cancel` },
    obj({ cancelled: bool }),
  )
