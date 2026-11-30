import type { Ports } from '../ports'
import { num, obj, str, type Decoder } from '../decode'
import { requestUpload, type Result } from './client'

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
