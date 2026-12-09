/**
 * What a reader is told about the session that sent a message, and what to
 * call it.
 *
 * A message another session sent (SESSION_SEND) is attributed by its sending
 * session's id, because that is what the gateway records and what any action
 * takes. But an id is the least useful thing to lead a heading with — nobody
 * recognises `20261208-145743-609-86ff` — so the row carries the things that
 * actually identify a sender, best first, and the id rides alongside as
 * something to copy rather than something to read.
 */

import type { SessionInfo } from '../wire/session'

/** Who sent a message from another session, as a row carries it. */
export type MessageOrigin = {
  /** The sending session's id. Acted on and copied, never used as the heading. */
  id: string
  /** The name a person or an agent gave the session; null when it has none. */
  title: string | null
  /** The agent that sent it, when that name was chosen rather than derived; null otherwise. */
  agent: string | null
}

/**
 * The agent's name when it was chosen, else null.
 *
 * A repo-defined agent with no `name` in its def takes its agent id as its
 * name, and workdir discovery prefixes that with the repo directory
 * (`vtag--architect-agent` → `vtag/Architect Agent`). The project-level
 * `agents.md` def always gets the synthetic `Project (agents.md)`. Neither
 * says anything a reader can use — they restate a file path — so they count as
 * no name at all and the session is shown instead.
 *
 * Inferred from the name's shape rather than recorded, because the session's
 * JSON does not say whether the binding was a person's choice. That is
 * acceptable here: the failure is cosmetic and mild, and the worst case is
 * showing the session where an agent name would also have been fine.
 */
export function isChosenAgentName(name: string): boolean {
  return !(name.includes('/') || name === 'Project (agents.md)')
}

/**
 * The origin of a message from `id`, resolved against the session lists.
 *
 * Called where the lists are live (a row's render), never where a row is
 * built: the lists arrive on their own schedule and a name can change at any
 * time, so a label resolved once at load would be stale the moment either
 * happened. `info` is `undefined` when the sender is not in the lists (an
 * archived or since-deleted peer) — the row then carries the id alone.
 */
export function originOf(info: SessionInfo | undefined, id: string): MessageOrigin {
  if (!info) return { id, title: null, agent: null }
  // The same fall-through the rail names a session by (`sessionTitle`), minus
  // its last two steps: the agent name is carried separately below (and only
  // when it was chosen), and 'New session' would be a placeholder standing
  // where a name should be.
  //
  // `firstMessageSnippet` is included deliberately. It is what the rail shows
  // for a session nobody has named, so leaving it out made the transcript call
  // the same session something different — and, worse, fall back to the raw id.
  const title = info.description || info.autoSummary || info.firstMessageSnippet || null
  const chosen = info.agent !== null && isChosenAgentName(info.agent) ? info.agent : null
  return { id: info.id, title, agent: chosen }
}


/**
 * What to call the sender of a message: its name, else its agent's chosen
 * name, else the session id. 'Another session' only when the row carries no
 * origin at all.
 */
export function senderLabel(o: MessageOrigin | undefined): string {
  if (!o) return 'Another session'
  return o.title ?? o.agent ?? `Session ${o.id}`
}

/**
 * How a user-role message's sender is named in the transcript renderer, from
 * the entry's channel and user id.
 *
 * A message another session sent is not the operator's, so it is never called
 * *You* and its channel is not shown — `agent:<id>` is an internal key, not
 * something a person reads. It is named by what identifies the sender: the
 * session's name and the agent that sent it, whichever are known.
 *
 * Every other channel keeps its existing form: a person's own message is
 * *You*, and a chat-channel message is channel and sender.
 *
 * `agent` and `title` are the sender's resolved name and the session name,
 * when the caller has them; without them the session id is used.
 */
export function labelFor(body: {
  channel: string | null
  userId: string | null
  agent?: string | null
  title?: string | null
}): string {
  if (body.channel === 'agent') {
    const named = body.title ?? null
    const who = body.agent ?? null
    if (named !== null && who !== null) return `${named} · ${who}`
    if (named !== null) return named
    if (who !== null) return who
    return body.userId !== null ? `Session ${body.userId}` : 'Another session'
  }
  if (body.channel === null || body.channel === 'web') return 'You'
  const kind = body.channel[0]!.toUpperCase() + body.channel.slice(1)
  return body.userId !== null ? `${kind} · ${body.userId}` : kind
}

/**
 * The whole tooltip for a sender: what it is called, and which session it is.
 * The id belongs here rather than in the heading — it is the handle you act
 * on, not a name anyone reads.
 */
export function senderTitle(o: MessageOrigin | undefined): string {
  if (!o) return 'Another session'
  const label = senderLabel(o)
  return label === `Session ${o.id}` ? label : `${label} (session ${o.id})`
}
