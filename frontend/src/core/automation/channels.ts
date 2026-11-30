import type { Result } from '../api/client'
import { listChannels, updateChannel, type Channel, type ChannelChange } from '../api/channels'
import { arr, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts } from '../settings/drafts'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'

const KINDS: Record<string, string> = { telegram: 'Telegram', signal: 'Signal' }

export const kindName = (kind: string): string => KINDS[kind] ?? kind

/** The name a channel is shown by, such as "Telegram: team bot". */
export const channelTitle = (c: Pick<Channel, 'kind' | 'label' | 'id'>): string => `${kindName(c.kind)}: ${c.label?.trim() || c.id}`

/** Who may write, in a few words. */
export function whoMayWrite(allowFrom: readonly string[] | null): string {
  if (allowFrom === null) return 'Anyone may write'
  if (allowFrom.length === 0) return 'Nobody may write yet'
  return allowFrom.length === 1 ? '1 person may write' : `${allowFrom.length} people may write`
}

/**
 * The parts of a channel the form edits. Never the token: a typed token
 * lives only in the form and is passed to `save` once.
 */
export type ChannelFields = { label: string; limit: string; account: string; who: 'only' | 'anyone'; people: string[] }

const channelFields: Decoder<ChannelFields> = (v, at = '') => {
  const o = (typeof v === 'object' && v !== null ? v : {}) as Record<string, unknown>
  const who = str(o.who, `${at}.who`)
  if (who !== 'only' && who !== 'anyone') throw new Error('who')
  return { label: str(o.label), limit: str(o.limit), account: str(o.account), who, people: arr(str)(o.people) }
}

export const fieldsOf = (c: Channel): ChannelFields => ({
  label: c.label ?? '',
  limit: c.textChunkLimit === null ? '' : String(c.textChunkLimit),
  account: c.account ?? '',
  who: c.allowFrom === null ? 'anyone' : 'only',
  people: c.allowFrom ?? [],
})

const samePeople = (a: readonly string[], b: readonly string[]) => a.length === b.length && a.every((p, i) => p === b[i])

const same = (a: ChannelFields, b: ChannelFields) =>
  a.label === b.label && a.limit === b.limit && a.account === b.account && a.who === b.who && samePeople(a.people, b.people)

/**
 * Whether "Anyone" can be chosen. Seal can't take the list away from a
 * channel that has one, so only a channel that already lets anyone write,
 * or a new one, offers it.
 */
export const anyoneAllowed = (saved: Channel | null): boolean => saved === null || saved.allowFrom === null

/** What is wrong with each field, shown beside it. */
export type ChannelProblems = Partial<Record<'limit' | 'who', string>>

export function channelProblems(f: ChannelFields, saved: Channel | null, kind: string): ChannelProblems {
  const out: ChannelProblems = {}
  const max = kind === 'telegram' ? 4096 : null
  if (f.limit.trim() === '') {
    if (saved?.textChunkLimit != null) out.limit = 'Add a limit. Seal can\'t go back to its default once a limit is set.'
  } else if (!/^\d+$/.test(f.limit.trim()) || Number(f.limit) < 1 || (max !== null && Number(f.limit) > max)) {
    out.limit = max === null ? 'Use a whole number of characters, 1 or more.' : `Use a whole number of characters from 1 to ${max}, Telegram's longest message.`
  }
  if (f.who === 'anyone' && !anyoneAllowed(saved)) out.who = "Seal can't switch an existing list off. Remove people from the list instead."
  return out
}

/** Only the parts that differ from the saved channel, plus a typed token. */
function changeFrom(saved: Channel, f: ChannelFields, token: string): ChannelChange {
  const before = fieldsOf(saved)
  const c: ChannelChange = {}
  if (f.label !== before.label) c.label = f.label.trim()
  if (f.limit.trim() !== before.limit && f.limit.trim() !== '') c.textChunkLimit = Number(f.limit.trim())
  if (saved.kind === 'signal' && f.account !== before.account) c.account = f.account.trim()
  if (f.who === 'only' && (before.who === 'anyone' || !samePeople(f.people, before.people))) c.allowFrom = [...f.people]
  if (token) c.token = token
  return c
}

/** The Channels page: the list, the chosen channel and unsaved edits. Opening it only reads. */
export function createChannelsPage(ports: Ports) {
  const list = createItemList(() => listChannels(ports), (c: Channel) => c.id)
  const selection = createSelection(ports.tabStore, 'channels')
  const drafts = createSettingsDrafts(ports.tabStore, 'channels', channelFields)
  const find = (id: string) => (list.get().data ?? []).find((c) => c.id === id)
  return {
    list,
    selection,
    drafts,
    /** Keep edited fields as a draft; edits that match the saved channel are no draft. */
    edit(c: Channel, f: ChannelFields) {
      drafts.set(c.id, same(f, fieldsOf(c)) ? null : f)
    },
    revert: (id: string) => drafts.set(id, null),
    /**
     * Send what changed, and the token when one was typed. The token is
     * sent once and kept nowhere. Nothing is sent while a field has a
     * problem. On success the list shows the channel as stored.
     */
    async save(id: string, token = ''): Promise<Result<Channel>> {
      const saved = find(id)
      if (!saved) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const sent = drafts.get().items[id] ?? fieldsOf(saved)
      const problem = Object.values(channelProblems(sent, saved, saved.kind))[0]
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      const change = changeFrom(saved, sent, saved.kind === 'telegram' ? token : '')
      if (Object.keys(change).length === 0) return { ok: false, error: { kind: 'refused', message: 'There is nothing to save.' } }
      const r = await updateChannel(ports, id, change)
      if (r.ok) {
        list.put(r.value)
        const now = drafts.get().items[id]
        if (now && same(now, sent)) drafts.set(id, null)
      } else if (r.error.kind === 'unknown') {
        void list.reload()
      }
      return r
    },
  }
}

export type ChannelsPage = ReturnType<typeof createChannelsPage>
