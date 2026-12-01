import type { Result } from '../api/client'
import { createChannel, deleteChannel, listChannels, updateChannel, type Channel, type ChannelChange } from '../api/channels'
import { arr, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { createSettingsDrafts } from '../settings/drafts'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'
import { checkSignalId } from './people'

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
export type ChannelProblems = Partial<Record<'label' | 'limit' | 'who' | 'account', string>>

/** What is wrong with a typed message length limit, or null. Empty is checked by the caller. */
function limitProblem(limit: string, kind: string): string | null {
  const max = kind === 'telegram' ? 4096 : null
  if (!/^\d+$/.test(limit.trim()) || Number(limit) < 1 || (max !== null && Number(limit) > max)) {
    return max === null ? 'Use a whole number of characters, 1 or more.' : `Use a whole number of characters from 1 to ${max}, Telegram's longest message.`
  }
  return null
}

export function channelProblems(f: ChannelFields, saved: Channel | null, kind: string): ChannelProblems {
  const out: ChannelProblems = {}
  if (f.label !== (saved?.label ?? '') && !f.label.trim()) out.label = 'Add a label.'
  if (f.limit.trim() === '') {
    if (saved?.textChunkLimit != null) out.limit = 'Add a limit. Seal can\'t go back to its default once a limit is set.'
  } else {
    const p = limitProblem(f.limit, kind)
    if (p) out.limit = p
  }
  if (kind === 'signal' && f.account !== (saved?.account ?? '')) {
    const n = checkSignalId(f.account)
    if (!n.ok) out.account = n.problem
  }
  if (f.who === 'anyone' && !anyoneAllowed(saved)) out.who = "Seal can't switch an existing list off. Remove people from the list instead."
  return out
}

/** The form for a new channel. Never the token, which stays in the form until Create. */
export type NewChannelFields = { kind: 'telegram' | 'signal'; label: string; limit: string; account: string; who: 'only' | 'anyone'; people: string[] }

const newChannelFields: Decoder<NewChannelFields> = (v, at) => {
  const kind = str((v as { kind?: unknown } | null)?.kind, 'kind')
  if (kind !== 'telegram' && kind !== 'signal') throw new Error('kind')
  return { ...channelFields({ limit: '', ...(v as object) }, at), kind }
}

export const EMPTY_NEW_CHANNEL: NewChannelFields = { kind: 'telegram', label: '', limit: '', account: '', who: 'only', people: [] }

/**
 * The id a new channel is stored under, made from its kind and label and
 * never one already in use: the gateway's ids are letters, digits and dashes.
 */
export function newChannelId(kind: string, label: string, taken: readonly string[]): string {
  const slug = label.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 40)
  const base = slug ? `${kind}-${slug}` : kind
  let id = base
  for (let n = 2; taken.includes(id); n++) id = `${base}-${n}`
  return id
}

export type NewChannelProblems = Partial<Record<'label' | 'token' | 'account' | 'limit', string>>

/** What is missing or wrong in the new-channel form. */
export function newChannelProblems(f: NewChannelFields, token: string): NewChannelProblems {
  const out: NewChannelProblems = {}
  if (!f.label.trim()) out.label = 'Add a label.'
  if (f.kind === 'telegram' && !token.trim()) out.token = 'Add the bot token.'
  if (f.limit.trim() !== '') {
    const p = limitProblem(f.limit, f.kind)
    if (p) out.limit = p
  }
  if (f.kind === 'signal') {
    const n = checkSignalId(f.account)
    if (!n.ok) out.account = n.problem
  }
  return out
}

/** Only the parts that differ from the saved channel, plus a typed token. */
function changeFrom(saved: Channel, f: ChannelFields, token: string): ChannelChange {
  const before = fieldsOf(saved)
  const c: ChannelChange = {}
  if (f.label !== before.label) c.label = f.label.trim()
  if (f.limit.trim() !== before.limit && f.limit.trim() !== '') c.textChunkLimit = Number(f.limit.trim())
  if (saved.kind === 'signal' && f.account !== before.account) {
    const n = checkSignalId(f.account)
    c.account = n.ok ? n.value : f.account.trim()
  }
  if (f.who === 'only' && (before.who === 'anyone' || !samePeople(f.people, before.people))) c.allowFrom = [...f.people]
  if (token) c.token = token
  return c
}

/** The Channels page: the list, the chosen channel and unsaved edits. Opening it only reads. */
export function createChannelsPage(ports: Ports) {
  const list = createItemList(() => listChannels(ports), (c: Channel) => c.id)
  const selection = createSelection(ports.tabStore, 'channels')
  const drafts = createSettingsDrafts(ports.tabStore, 'channels', channelFields)
  const newDrafts = createSettingsDrafts(ports.tabStore, 'channels-new', newChannelFields)
  const newForm = () => newDrafts.get().items.form ?? EMPTY_NEW_CHANNEL
  const find = (id: string) => (list.get().data ?? []).find((c) => c.id === id)
  return {
    list,
    selection,
    drafts,
    newDrafts,
    newForm,
    /** Keep the new-channel form in this tab; the token is never part of it. */
    editNew(f: NewChannelFields) {
      const typed = f.label || f.limit.trim() || f.account || f.people.length > 0 || f.kind !== EMPTY_NEW_CHANNEL.kind || f.who !== EMPTY_NEW_CHANNEL.who
      newDrafts.set('form', typed ? f : null)
    },
    cancelNew() {
      newDrafts.set('form', null)
      selection.choose({ kind: 'none' })
    },
    /**
     * Create the channel in the form with the typed token, then open it.
     * Nothing is sent while the form has a problem. With no answer the list
     * reloads; the channel counts as made if its id now appears.
     */
    async create(token = ''): Promise<Result<Channel>> {
      const f = newForm()
      const problem = Object.values(newChannelProblems(f, token))[0]
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      const id = newChannelId(f.kind, f.label, (list.get().data ?? []).map((c) => c.id))
      const phone = checkSignalId(f.account)
      const r = await createChannel(ports, {
        id,
        kind: f.kind,
        label: f.label.trim(),
        ...(f.kind === 'signal' && phone.ok ? { account: phone.value } : {}),
        ...(f.kind === 'telegram' ? { token: token.trim() } : {}),
        ...(f.limit.trim() !== '' ? { textChunkLimit: Number(f.limit.trim()) } : {}),
        ...(f.who === 'only' ? { allowFrom: [...f.people] } : {}),
      })
      let made: Channel | undefined = r.ok ? r.value : undefined
      if (r.ok) list.put(r.value)
      else if (r.error.kind === 'unknown') {
        await list.reload()
        made = find(id)
      }
      if (!made) return r
      newDrafts.set('form', null)
      selection.choose({ kind: 'item', id: made.id })
      return { ok: true, value: made }
    },
    /** Keep edited fields as a draft; edits that match the saved channel are no draft. */
    edit(c: Channel, f: ChannelFields) {
      drafts.set(c.id, same(f, fieldsOf(c)) ? null : f)
    },
    revert: (id: string) => drafts.set(id, null),
    /**
     * Delete one channel, then load the list again so it shows what Seal
     * really has. A refused or failed delete changes nothing here.
     */
    async remove(id: string): Promise<Result<null>> {
      const r = await deleteChannel(ports, id)
      if (!r.ok && r.error.kind !== 'unknown') return r
      await list.reload()
      if (find(id)) return r.ok ? { ok: false, error: { kind: 'failed', message: 'Seal still lists this channel.' } } : r
      drafts.set(id, null)
      selection.choose({ kind: 'none' })
      return { ok: true, value: null }
    },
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
