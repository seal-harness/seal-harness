import type { Ports } from '../ports'
import { arr, bool, nullable, num, obj, str } from '../decode'
import { request, requestFile, type Result } from './client'

export type FileEntry = { name: string; isDir: boolean; isSymlink: boolean; size: number | null; mtime: string | null }
export type FileListing = { path: string; entries: FileEntry[]; truncated: boolean; warning: string | null }
export type FileText = { path: string; content: string; truncated: boolean; linesRead: number; isBinary: boolean }

const fileEntry = obj<FileEntry>({ name: str, isDir: bool, isSymlink: bool, size: nullable(num), mtime: nullable(str) })
const fileListing = obj<FileListing>({ path: str, entries: arr(fileEntry), truncated: bool, warning: nullable(str) })
const fileText = obj<FileText>({ path: str, content: str, truncated: bool, linesRead: num, isBinary: bool })

/** The absolute path of the session's working directory. */
export const getWorkdir = (ports: Ports, sessionId: string): Promise<Result<string>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/workdir` }, (v) => obj({ path: str })(v).path)

/** One folder's entries. */
export const listFolder = (ports: Ports, path: string): Promise<Result<FileListing>> =>
  request(ports, { method: 'GET', path: `/api/files?path=${encodeURIComponent(path)}` }, fileListing)

/** A file's text, cut off by the gateway at its preview limit. */
export const readFileText = (ports: Ports, path: string): Promise<Result<FileText>> =>
  request(ports, { method: 'GET', path: `/api/files/content?path=${encodeURIComponent(path)}` }, fileText)

/** Today's download route, for the one place that saves a file's bytes. */
export const downloadPath = (path: string): string => `/api/files/download?path=${encodeURIComponent(path)}`

/** A file's bytes; `truncated` when the gateway sent only the first part of a file over its limit. */
export async function downloadFile(ports: Ports, path: string): Promise<Result<{ bytes: Blob; truncated: boolean }>> {
  const r = await requestFile(ports, { method: 'GET', path: downloadPath(path) })
  return r.ok ? { ok: true, value: { bytes: r.value.bytes, truncated: r.value.headers['x-truncated'] === 'true' } } : r
}
