import type { Attachment, AttachmentLimits, LocalFile } from '../api/attachments'
import type { ApiError, Result } from '../api/client'
import { createStore, type Store } from '../store'

/**
 * The gateway's built-in limits, used until the limits in effect are known.
 * Limits are checked here first so a person hears why at once; the gateway
 * still decides.
 */
export const DEFAULT_LIMITS: AttachmentLimits = { maxFileMb: 20, maxFilesPerMessage: 10, maxUnsentMbPerSession: 200 }
export const MAX_FILE_BYTES = DEFAULT_LIMITS.maxFileMb * 1024 * 1024
const bytesOf = (mb: number) => mb * 1024 * 1024
/** Larger images, or other kinds of file, go to the model as files, not as images. */
export const MAX_IMAGE_BYTES = 5 * 1000 * 1000
const IMAGE_TYPES = ['image/png', 'image/jpeg', 'image/webp', 'image/gif']
/** Uploads running at once; the rest wait their turn. */
const PARALLEL = 3

/**
 * Where one file stands:
 * - `queued`: waits for a session to exist, or for a free upload slot.
 * - `uploading`: its bytes are going out.
 * - `done`: Seal stored it; it can go with the message.
 * - `failed`: Seal said no, or failed; `why` is a fixed sentence.
 * - `unsure`: no clear answer. A retry sends the same upload id, so it is never stored twice.
 */
export type ChipState =
  | { s: 'queued' }
  | { s: 'uploading'; sent: number; total: number }
  | { s: 'done'; attachment: Attachment }
  | { s: 'failed'; why: string }
  | { s: 'unsure'; why: string }

export type Chip = {
  key: string
  name: string
  size: number
  kind: 'image' | 'file'
  /** Said beside the chip, e.g. that a large image goes as a file. */
  note: string | null
  uploadId: string
  state: ChipState
}

/** `refused`: sentences about files that were not added, and why. */
export type TrayState = { chips: Chip[]; refused: string[] }

/** Why the message can't be sent with its files yet. */
export type TrayBlock = 'uploading' | 'failed' | 'unsure' | 'command'

export const TRAY_BLOCK_TEXT: Record<TrayBlock, string> = {
  uploading: 'Wait for the files to finish uploading.',
  failed: "A file couldn't be uploaded. Retry it or remove it.",
  unsure: "An upload wasn't confirmed. Retry it or remove it.",
  command: "Files can't go with a command. Remove the files, or the slash at the start.",
}

/** The fixed sentence for each reason the gateway gives for refusing a file. Never the gateway's own text. */
const uploadReason = (l: AttachmentLimits): Record<string, string> => ({
  'invalid-request': 'Seal could not take this file.',
  'too-large': `This file is larger than ${l.maxFileMb} MB.`,
  'too-many': `A message can carry at most ${l.maxFilesPerMessage} files.`,
  'session-upload-limit': `This session already holds the most unsent files allowed (${l.maxUnsentMbPerSession} MB). Send or remove some first.`,
  'upload-in-progress': 'Seal is still storing an earlier try of this file. Retry in a moment.',
  'unknown-attachment': 'Seal no longer has this file. Remove it and add it again.',
  'already-sent': 'This file was already sent. Remove it and add it again.',
  'store-failed': "Seal couldn't save this file in the session's working copy.",
})

const NOT_CONFIRMED = "Couldn't confirm the upload. Retry is safe: the file is not stored twice."

/** What an upload's error means for its chip; `limits` are the ones in effect, named in the sentence. */
export function uploadOutcome(error: ApiError, limits: AttachmentLimits = DEFAULT_LIMITS): ChipState {
  const reasons = uploadReason(limits)
  if (error.kind === 'unknown') return { s: 'unsure', why: NOT_CONFIRMED }
  if (error.reason === 'upload-in-progress') return { s: 'unsure', why: reasons['upload-in-progress']! }
  if (error.kind === 'signed-out') return { s: 'failed', why: 'Sign in again, then retry.' }
  const fixed = error.reason === undefined ? undefined : reasons[error.reason]
  if (fixed) return { s: 'failed', why: fixed }
  return { s: 'failed', why: error.kind === 'refused' ? 'Seal refused this file.' : "Seal couldn't store this file." }
}

const sendReason = (l: AttachmentLimits): Record<string, string> => ({
  'invalid-request': 'Seal refused the message with its files.',
  'too-many': `A message can carry at most ${l.maxFilesPerMessage} files.`,
  'unknown-attachment': 'Seal no longer has one of the files. Remove it and add it again.',
  'already-sent': 'One of the files was already sent. Remove it and add it again.',
})

/** The sentence for a refused Send: fixed for an attachment reason, else the gateway's message as before. */
export function sendRefusalText(error: ApiError, limits: AttachmentLimits = DEFAULT_LIMITS): string {
  const fixed = error.reason === undefined ? undefined : sendReason(limits)[error.reason]
  return fixed ?? error.message
}

/** What kind a file will most likely be, before Seal looks at its bytes. */
export function guessKind(file: Pick<LocalFile, 'type' | 'size'>): 'image' | 'file' {
  return IMAGE_TYPES.includes(file.type) && file.size <= MAX_IMAGE_BYTES ? 'image' : 'file'
}

const list = (names: string[]) =>
  names.length === 1 ? names[0]! : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]!}`

export type TrayDeps = {
  upload(sessionId: string, file: LocalFile, uploadId: string, onProgress: (sent: number, total: number) => void): Promise<Result<Attachment>>
  newId(): string
  /** The limits in effect, or null while they aren't known (the built-in ones are used then). */
  limits?: () => AttachmentLimits | null
  /** Resolves once the limits are known (or couldn't be loaded); files added before then wait for it. */
  limitsReady?: () => Promise<void>
}

export type Tray = Store<TrayState> & {
  /** Add files; those over a limit are not added, and `refused` says why. */
  add(files: LocalFile[]): void
  remove(key: string): void
  /** Upload a failed or unconfirmed file again, under the same upload id. */
  retry(key: string): void
  /** Forget the sentences about files that were not added. */
  dismiss(): void
  /**
   * Upload to this session from now on: starts every file that waits, and
   * tries unconfirmed ones again. Resolves once none is running, true when
   * every file is stored.
   */
  uploadTo(sessionId: string): Promise<boolean>
  /** The stored files' ids, in the order they were added. */
  ids(): string[]
  /** Why Send must wait; null when the files are all stored (or there are none). */
  block(text: string, isCommand: (text: string) => boolean): TrayBlock | null
  /** These files went out with a message: their chips go. */
  sent(ids: string[]): void
  /** Start over with no files, waiting for a session again. */
  reset(): void
}

/**
 * The files attached to one message before it is sent. Each file has its
 * own upload id from the start, so however often it is retried, Seal
 * stores it once. With no session yet (the new-session page), files wait
 * until `uploadTo` names one.
 */
export function createTray(deps: TrayDeps, sessionId: string | null = null): Tray {
  const store = createStore<TrayState>({ chips: [], refused: [] })
  const files = new Map<string, LocalFile>()
  let target = sessionId
  let running = 0
  let keys = 0
  let idle: (() => void)[] = []
  const limits = () => deps.limits?.() ?? DEFAULT_LIMITS

  const setChip = (key: string, state: ChipState) =>
    store.update((t) => (t.chips.some((c) => c.key === key) ? { ...t, chips: t.chips.map((c) => (c.key === key ? { ...c, state } : c)) } : t))
  const busy = () => store.get().chips.some((c) => c.state.s === 'uploading' || (c.state.s === 'queued' && target !== null))

  const settleIdle = () => {
    if (busy()) return
    const waiting = idle
    idle = []
    waiting.forEach((fn) => fn())
  }

  const run = async (chip: Chip, to: string) => {
    const file = files.get(chip.key)
    if (!file) return
    running++
    setChip(chip.key, { s: 'uploading', sent: 0, total: chip.size })
    const r = await deps.upload(to, file, chip.uploadId, (sent, total) => {
      const now = store.get().chips.find((c) => c.key === chip.key)
      if (now?.state.s === 'uploading') setChip(chip.key, { s: 'uploading', sent, total })
    })
    running--
    setChip(chip.key, r.ok ? { s: 'done', attachment: r.value } : uploadOutcome(r.error, limits()))
    pump()
  }

  function pump() {
    if (target !== null) {
      for (const c of store.get().chips) {
        if (running >= PARALLEL) break
        if (c.state.s === 'queued') void run(c, target)
      }
    }
    settleIdle()
  }

  function addNow(incoming: LocalFile[]) {
    const tooLarge: string[] = []
    const noRoom: string[] = []
    const added: Chip[] = []
    let count = store.get().chips.length
    const l = limits()
    for (const f of incoming) {
      if (f.size > bytesOf(l.maxFileMb)) { tooLarge.push(f.name); continue }
      if (count >= l.maxFilesPerMessage) { noRoom.push(f.name); continue }
      count++
      const key = `f${++keys}`
      files.set(key, f)
      const kind = guessKind(f)
      const bigImage = kind === 'file' && IMAGE_TYPES.includes(f.type)
      added.push({
        key, name: f.name, size: f.size, kind, uploadId: deps.newId(), state: { s: 'queued' },
        note: bigImage ? 'Over 5 MB, so it goes as a file, not as an image.' : null,
      })
    }
    const refused = [
      ...(tooLarge.length ? [`${list(tooLarge)} ${tooLarge.length === 1 ? 'is' : 'are'} larger than ${l.maxFileMb} MB, so ${tooLarge.length === 1 ? 'it was' : 'they were'} not added.`] : []),
      ...(noRoom.length ? [`A message can carry at most ${l.maxFilesPerMessage} files, so ${list(noRoom)} ${noRoom.length === 1 ? 'was' : 'were'} not added.`] : []),
    ]
    store.update((t) => ({ chips: [...t.chips, ...added], refused }))
    pump()
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    add(incoming) {
      if (deps.limitsReady && deps.limits?.() === null) {
        void deps.limitsReady().then(() => addNow(incoming))
        return
      }
      addNow(incoming)
    },
    remove(key) {
      files.delete(key)
      store.update((t) => ({ ...t, chips: t.chips.filter((c) => c.key !== key) }))
      settleIdle()
    },
    retry(key) {
      const c = store.get().chips.find((x) => x.key === key)
      if (!c || (c.state.s !== 'failed' && c.state.s !== 'unsure')) return
      setChip(key, { s: 'queued' })
      pump()
    },
    dismiss() {
      store.update((t) => (t.refused.length ? { ...t, refused: [] } : t))
    },
    uploadTo(to) {
      target = to
      for (const c of store.get().chips) if (c.state.s === 'unsure') setChip(c.key, { s: 'queued' })
      const done = new Promise<boolean>((resolve) => idle.push(() => resolve(store.get().chips.every((c) => c.state.s === 'done'))))
      pump()
      return done
    },
    ids: () => store.get().chips.flatMap((c) => (c.state.s === 'done' ? [c.state.attachment.attachmentId] : [])),
    block(text, isCommand) {
      const chips = store.get().chips
      if (chips.length === 0) return null
      if (chips.some((c) => c.state.s === 'uploading' || c.state.s === 'queued')) return 'uploading'
      if (chips.some((c) => c.state.s === 'failed')) return 'failed'
      if (chips.some((c) => c.state.s === 'unsure')) return 'unsure'
      return isCommand(text) ? 'command' : null
    },
    sent(ids) {
      const gone = new Set(ids)
      for (const c of store.get().chips) if (c.state.s === 'done' && gone.has(c.state.attachment.attachmentId)) files.delete(c.key)
      store.update((t) => ({ ...t, chips: t.chips.filter((c) => !(c.state.s === 'done' && gone.has(c.state.attachment.attachmentId))) }))
    },
    reset() {
      // The target goes with the files: the next session's id replaces it, and a
      // chip left over from the last start must never be uploaded to it.
      files.clear()
      target = sessionId
      idle = []
      store.set({ chips: [], refused: [] })
    },
  }
}

