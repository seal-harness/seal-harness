/**
 * Serves the built app (dist/) to a page with no server at all: every
 * request to the app's address is answered through Playwright's request
 * interception, the gateway's HTTP routes from a scene's fixed example data,
 * and the live stream from a scripted socket. Nothing leaves the machine.
 */
import { readFile } from 'node:fs/promises'
import { dirname, extname, join, normalize } from 'node:path'
import { fileURLToPath } from 'node:url'
import type { Page, WebSocketRoute } from '@playwright/test'

/** The design's example address; https, so the page is a secure context as in use. */
export const ORIGIN = 'https://seal.example.dev'

const dist = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'dist')

const TYPES: Record<string, string> = {
  '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml',
  '.woff2': 'font/woff2', '.png': 'image/png', '.json': 'application/json',
}

/** One gateway answer: a JSON body, or a status with a body. */
export type Answer = unknown | { status: number; body: unknown }

/** Gateway routes, keyed `METHOD /path?query`; a function sees the request body. */
export type Api = Record<string, Answer | ((body: unknown) => Answer)>

export type Stream = {
  /** Frames sent when the socket opens. */
  open?: unknown[]
  /** Frames sent when the page focuses a session. */
  focus?: (sessionId: string) => unknown[]
}

export type Served = {
  /** Requests no fixture answered; a scene that has any is not drawing what it should. */
  unanswered: string[]
  /** Requests that tried to leave the app's address. */
  blocked: string[]
}

const isAnswer = (a: unknown): a is { status: number; body: unknown } =>
  typeof a === 'object' && a !== null && 'status' in a && typeof (a as { status: unknown }).status === 'number' && 'body' in a

export async function serve(page: Page, api: Api, stream: Stream): Promise<Served> {
  const served: Served = { unanswered: [], blocked: [] }
  await page.route('**/*', async (route) => {
    const req = route.request()
    const url = new URL(req.url())
    if (url.origin !== ORIGIN) {
      served.blocked.push(req.url())
      return route.abort()
    }
    if (url.pathname.startsWith('/api/')) {
      const key = `${req.method()} ${url.pathname}${url.search}`
      const found = api[key]
      if (found === undefined) {
        served.unanswered.push(key)
        return route.fulfill({ status: 404, contentType: 'application/json', body: JSON.stringify({ error: 'no fixture' }) })
      }
      const raw = typeof found === 'function' ? found(req.postDataJSON()) : found
      const { status, body } = isAnswer(raw) ? raw : { status: 200, body: raw }
      return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) })
    }
    // the app's own files; any other path is a page of the app
    const file = normalize(join(dist, url.pathname))
    const asset = file.startsWith(join(dist, 'assets')) ? file : join(dist, 'index.html')
    try {
      return await route.fulfill({ status: 200, contentType: TYPES[extname(asset)] ?? 'application/octet-stream', body: await readFile(asset) })
    } catch {
      return route.fulfill({ status: 404, body: '' })
    }
  })
  await page.routeWebSocket(`${ORIGIN.replace(/^http/, 'ws')}/`, (ws: WebSocketRoute) => {
    for (const f of stream.open ?? []) ws.send(JSON.stringify(f))
    ws.onMessage((text) => {
      let msg: { op?: string; sessionId?: string }
      try { msg = JSON.parse(String(text)) } catch { return }
      if (msg.op === 'focus' && msg.sessionId) {
        for (const f of stream.focus?.(msg.sessionId) ?? []) ws.send(JSON.stringify(f))
      }
    })
  })
  return served
}
