import type { Ports } from '../ports'
import { arr, bool, nullable, num, obj, str } from '../decode'
import { request, requestFile, type Result } from './client'

export type FileEntry = { name: string; isDir: boolean; isSymlink: boolean; size: number | null; mtime: string | null }
export type FileListing = { path: string; entries: FileEntry[]; truncated: boolean; warning: string | null }
/** What a chunked download needs: the file as it is now, and how it is cut into chunks. */
export type FileManifest = { path: string; size: number; mtimeEpoch: number | null; chunkSize: number; chunkCount: number }
export type FileText = { path: string; content: string; truncated: boolean; linesRead: number; isBinary: boolean }

const fileEntry = obj<FileEntry>({ name: str, isDir: bool, isSymlink: bool, size: nullable(num), mtime: nullable(str) })
const fileListing = obj<FileListing>({ path: str, entries: arr(fileEntry), truncated: bool, warning: nullable(str) })
const fileManifest = obj<FileManifest>({ path: str, size: num, mtimeEpoch: nullable(num), chunkSize: num, chunkCount: num })
const fileText = obj<FileText>({ path: str, content: str, truncated: bool, linesRead: num, isBinary: bool })

/** The absolute path of the session's working directory. */
export const getWorkdir = (ports: Ports, sessionId: string): Promise<Result<string>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/workdir` }, (v) => obj({ path: str })(v).path)

/**
 * The Files page's reads wait as long as the gateway takes, as they always
 * did: on a remote machine a large folder can take a while, and the page
 * stays usable meanwhile (Refresh asks again).
 */
const NO_DEADLINE = null

/** One folder's entries; without a path, the home folder's (its path is in the answer). */
export const listFolder = (ports: Ports, path?: string): Promise<Result<FileListing>> =>
  request(ports, { method: 'GET', path: path === undefined ? '/api/files' : `/api/files?path=${encodeURIComponent(path)}` }, fileListing, NO_DEADLINE)

/** A file's text, cut off by the gateway at its preview limit. */
export const readFileText = (ports: Ports, path: string): Promise<Result<FileText>> =>
  request(ports, { method: 'GET', path: `/api/files/content?path=${encodeURIComponent(path)}` }, fileText, NO_DEADLINE)

/** Today's download route, for the one place that saves a file's bytes. */
export const downloadPath = (path: string): string => `/api/files/download?path=${encodeURIComponent(path)}`

/** A file's bytes; `truncated` when the gateway sent only the first part of a file over its limit. */
export async function downloadFile(ports: Ports, path: string): Promise<Result<{ bytes: Blob; truncated: boolean }>> {
  const r = await requestFile(ports, { method: 'GET', path: downloadPath(path) })
  return r.ok ? { ok: true, value: { bytes: r.value.bytes, truncated: r.value.headers['x-truncated'] === 'true' } } : r
}

/** The address that draws an image file, for an `<img>`; the gateway allows it only for image names. */
export const inlineImagePath = (path: string): string => `${downloadPath(path)}&inline=1`

/** A minted preview-origin site: the URL one page of it is served at. */
export type SitePreviewUrl = { url: string; token: string; origin: string }

/**
 * Mints a preview origin for one folder and answers the URL of the page in
 * it: `file` is a name inside `root`, never a path of its own — the folder is
 * pinned server-side, so the URL carries only the token.
 */
export const mintSitePreview = (ports: Ports, root: string, file: string): Promise<Result<SitePreviewUrl>> =>
  request(ports, { method: 'POST', path: '/api/files/site-preview', body: { root, file } },
    obj({ url: str, token: str, origin: str }), NO_DEADLINE)

/** A file's size, time changed and chunk layout, for a chunked download. */
export const getManifest = (ports: Ports, path: string): Promise<Result<FileManifest>> =>
  request(ports, { method: 'GET', path: `/api/files/download/manifest?path=${encodeURIComponent(path)}` }, fileManifest, NO_DEADLINE)

/**
 * One chunk of a file, with the SHA-256 the gateway computed for it (hex,
 * null when it sent none). `size` and `mtime` are the manifest's: the
 * gateway refuses with 409 when the file has changed since.
 */
export async function getChunk(ports: Ports, path: string, index: number, size: number, mtime: number | null): Promise<Result<{ bytes: Blob; sha256: string | null }>> {
  const q = `path=${encodeURIComponent(path)}&index=${index}&size=${size}&mtime=${mtime === null ? 'null' : mtime}`
  const r = await requestFile(ports, { method: 'GET', path: `/api/files/download/chunk?${q}` })
  return r.ok ? { ok: true, value: { bytes: r.value.bytes, sha256: r.value.headers['x-chunk-sha256']?.toLowerCase() ?? null } } : r
}
