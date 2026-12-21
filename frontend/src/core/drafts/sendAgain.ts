import type { LocalFile } from '../api/attachments'
import { requestFile } from '../api/client'
import type { Tray } from '../attachments/tray'
import type { Ports } from '../ports'
import type { RowAttachment, TranscriptRow } from '../transcript/messages'
import type { Drafts } from './drafts'

/** What the person sent in a turn that failed. */
export type FailedMessage = { text: string; attachments: readonly RowAttachment[] }

/**
 * The message of the turn that failed at `failureKey`: the person's newest
 * message before it. Null when that message isn't loaded, when another
 * failure comes first, or when the turn was opened by a message another
 * session sent (SESSION_SEND) — that is not the reader's to send again.
 */
export function failedMessage(rows: readonly TranscriptRow[], failureKey: string): FailedMessage | null {
  const at = rows.findIndex((r) => r.key === failureKey)
  for (let i = at - 1; i >= 0; i--) {
    const r = rows[i]!
    if (r.kind !== 'message') continue
    if (r.failed) return null
    // Another session's message ends the search without a result: the person
    // did not write it, so there is nothing of theirs to put back.
    if (r.from === 'session') return null
    if (r.from === 'you') return { text: r.text, attachments: r.attachments ?? [] }
  }
  return null
}

/** One session's message box. */
export type Box = { sessionId: string; drafts: Drafts; tray: Pick<Tray, 'get' | 'add' | 'remove'> }

/** Whether the box holds something that putting a message back would replace. */
export function boxHasDraft(box: Box): boolean {
  return box.drafts.draft(box.sessionId).get().text.trim() !== '' || box.tray.get().chips.length > 0
}

/**
 * Puts a failed message back in its session's box, replacing what was
 * there: the text, and the files fetched again from Seal so they upload
 * anew. Nothing is sent. Resolves with the names of the files Seal no
 * longer has.
 */
export async function putBack(ports: Ports, box: Box, message: FailedMessage): Promise<string[]> {
  box.drafts.set(box.sessionId, message.text)
  for (const c of box.tray.get().chips) box.tray.remove(c.key)
  const got = await Promise.all(message.attachments.map((a) => requestFile(ports, { method: 'GET', path: a.view })))
  const files: LocalFile[] = []
  const missing: string[] = []
  got.forEach((r, i) => {
    const a = message.attachments[i]!
    if (r.ok) files.push({ name: a.name, size: r.value.bytes.size, type: a.mediaType, bytes: r.value.bytes })
    else missing.push(a.name)
  })
  if (files.length > 0) box.tray.add(files)
  return missing
}
