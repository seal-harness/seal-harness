import type { Ports } from '../ports'
import { num, obj, str, type Decoder } from '../decode'
import { request, requestUpload, type Result } from './client'

/** A file Seal stored for a session, ready to go with a message. */
export type Attachment = {
  attachmentId: string
  name: string
  size: number
  kind: 'image' | 'file'
  mediaType: string
  /** Where it is in the session's working copy. */
  path: string
}

const kind: Decoder<'image' | 'file'> = (v) => (v === 'image' ? 'image' : 'file')

export const attachment: Decoder<Attachment> = obj({ attachmentId: str, name: str, size: num, kind, mediaType: str, path: str })

/** A file as the browser holds it. */
export type LocalFile = { name: string; size: number; type: string; bytes: Blob }

/**
 * Upload one file to a session. `uploadId` names this upload: sending it
 * again gives the first answer, so a retry never stores the file twice.
 */
export const uploadAttachment = (
  ports: Ports,
  sessionId: string,
  file: LocalFile,
  uploadId: string,
  onProgress?: (sent: number, total: number) => void,
): Promise<Result<Attachment>> =>
  requestUpload(
    ports,
    {
      path: `/api/sessions/${encodeURIComponent(sessionId)}/attachments?name=${encodeURIComponent(file.name)}&uploadId=${encodeURIComponent(uploadId)}`,
      bytes: file.bytes,
      contentType: file.type || 'application/octet-stream',
      ...(onProgress ? { onProgress } : {}),
    },
    attachment,
  )

/** Where an attachment is shown from; `download` asks for it as a saved file. */
export function attachmentUrl(sessionId: string, attachmentId: string, download = false): string {
  const base = `/api/sessions/${encodeURIComponent(sessionId)}/attachments/${encodeURIComponent(attachmentId)}`
  return download ? `${base}?download=1` : base
}

/** The attachment limits Seal enforces, in whole MB (MiB) and files. */
export type LimitKey = 'maxUnsentMbPerSession' | 'maxFileMb' | 'maxFilesPerMessage'

export const LIMIT_KEYS: readonly LimitKey[] = ['maxFileMb', 'maxFilesPerMessage', 'maxUnsentMbPerSession']

export type AttachmentLimits = Record<LimitKey, number>

/** The limits in effect, the built-in defaults, and the range each may be set to. */
export type AttachmentSettings = {
  limits: AttachmentLimits
  defaults: AttachmentLimits
  bounds: Record<LimitKey, { min: number; max: number }>
}

const limits = obj<AttachmentLimits>({ maxUnsentMbPerSession: num, maxFileMb: num, maxFilesPerMessage: num })
const range = obj({ min: num, max: num })

const settings: Decoder<AttachmentSettings> = (v, at) => ({
  limits: limits(v, at),
  defaults: obj({ defaults: limits })(v, at).defaults,
  bounds: obj({ bounds: obj({ maxUnsentMbPerSession: range, maxFileMb: range, maxFilesPerMessage: range }) })(v, at).bounds,
})

export const getAttachmentSettings = (ports: Ports): Promise<Result<AttachmentSettings>> =>
  request(ports, { method: 'GET', path: '/api/settings/attachments' }, settings)

/** Change some limits: a number sets one, null puts it back to its default, a key left out stays. */
export const putAttachmentSettings = (ports: Ports, body: Partial<Record<LimitKey, number | null>>): Promise<Result<AttachmentSettings>> =>
  request(ports, { method: 'PUT', path: '/api/settings/attachments', body }, settings)
