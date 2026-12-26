import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http'
import type { AddressInfo } from 'node:net'

/**
 * A stand-in for an OpenAI-compatible server (Seal's "OpenAI-compatible"
 * provider type), answering from a script so tests can see what a person is
 * shown when a provider misbehaves. It speaks the routes Seal uses, under
 * `/v1`: GET /v1/models and POST /v1/chat/completions, with the key in
 * `Authorization: Bearer <key>`.
 *
 * Run it alone with: node frontend/e2e/fake-openai.ts [port]
 *
 * ── By API key (applies to every route) ──────────────────────────────────
 * bad-key       401 with an OpenAI-style error body (`invalid_api_key`).
 *               The key was refused; the body carries text the app must not echo in a turn.
 * rate-limited  429 with `retry-after: 7` and an OpenAI-style `rate_limit_exceeded` body.
 *               The key is fine but over its limit.
 * slow-key      Answers normally, but only after `slowMs` (default 2000 ms,
 *               or SEAL_E2E_OPENAI_SLOW_MS), so a test can see progress first.
 * silent-key    Never answers: the request is held open until the server closes.
 *               Seal has to give up on its own timeout.
 * server-error  500 with a raw, non-JSON body (an upstream stack trace).
 *               The server is up but broken.
 * damaged       200 with a body that is not JSON at all.
 *               The server answered, but nothing usable came back.
 * rejects-stream-options
 *               A chat completion that names `stream_options` gets a 400 whose
 *               JSON body names the field, and echoes the key (as some servers
 *               do), so a test can check the key is hidden wherever the
 *               provider's message is shown. Other requests answer normally.
 * any other     Normal behaviour (`good-key` by convention).
 *
 * ── By marker at the start of the last user message (chat completions) ──
 * (none)        A normal reply that echoes the message ("**Received:** …").
 *               A JSON completion, or SSE chunks if the request asks to stream.
 * stream:       A long reply. With `"stream": true` it comes as SSE chunks,
 *               a word every 60 ms, ending with `data: [DONE]`; otherwise in one piece.
 * ask:          A tool call to ASK_HUMAN (`ask: question | choice | choice`);
 *               once the tool result comes back the reply quotes the answer.
 *               With `"stream": true` the call comes as SSE chunks: its id and
 *               name first, then its arguments in pieces.
 * tool:         A tool call to SHELL_EXEC (`tool: <command>`), streamed like `ask:`;
 *               once the result comes back the reply quotes it ("**Tool result:** …").
 * fail:         Starts a 200 reply, then cuts the connection halfway through.
 *               A reply that fails midway. With `"stream": true` the first half
 *               comes as SSE chunks (so the person sees it) before the cut.
 * error:        500 with the same raw body as `server-error`, for one turn
 *               on a provider whose key is otherwise fine.
 *
 * A leading `[channel:user] ` tag in front of the marker is ignored.
 *
 * ── Like OpenAI, every chat completion is checked first ──────────────────
 * An assistant message with `tool_calls` must be followed directly by one
 * `tool` message per call, and a `tool` message must answer such a call;
 * otherwise the answer is OpenAI's 400 (`invalid_request_error`).
 */

export const OPENAI_MODELS = ['mock-gpt', 'mock-gpt-mini'] as const
export const GOOD_KEY = 'good-key'
/** The key whose server refuses the `stream_options` field (see the table above). */
export const STREAM_OPTIONS_KEY = 'rejects-stream-options'

/** Text that only the mock's error bodies carry, so a test can check it is never shown. */
export const RAW_ERROR_MARKER = 'upstream-trace-7f3a'

const RAW_500 = `Traceback (most recent call last):\n  File "/srv/app.py", line 42, in handle\nRuntimeError: ${RAW_ERROR_MARKER} model worker crashed`

export function replyTo(text: string): string {
  return `**Received:** ${text}\n\nThe OpenAI-compatible stand-in answered this turn.`
}

export function replyToAnswer(answer: string): string {
  return `**Answer received:** ${answer}`
}

export function replyToTool(result: string): string {
  return `**Tool result:** ${result}`
}

type ToolCall = { id?: string; function?: { name?: string } }
type ChatMessage = { role: string; content?: unknown; tool_calls?: ToolCall[]; tool_call_id?: string }
type ChatRequest = { model?: string; stream?: boolean; stream_options?: { include_usage?: boolean }; messages?: ChatMessage[] }

/** What the mock saw, for tests that want to check the request itself. */
export type SeenRequest = {
  method: string; path: string; key: string | null; stream: boolean | null; model: string | null
  /** The start of each image's data URL in the request (`data:image/png;base64,iVBO…`), oldest message first. */
  images: string[]
}

/** The image parts of a chat request, each cut to its first 40 characters. */
function imagesOf(messages: ChatMessage[] | undefined): string[] {
  const out: string[] = []
  for (const m of messages ?? []) {
    if (!Array.isArray(m.content)) continue
    for (const p of m.content as { type?: unknown; image_url?: { url?: unknown } }[]) {
      if (p?.type === 'image_url' && typeof p.image_url?.url === 'string') out.push(p.image_url.url.slice(0, 40))
    }
  }
  return out
}

const textOf = (content: unknown): string => {
  if (typeof content === 'string') return content
  if (Array.isArray(content)) {
    return content.map((p) => (typeof p === 'string' ? p : typeof p?.text === 'string' ? p.text : '')).join('')
  }
  return ''
}

const stripTag = (text: string): string => text.replace(/^\[[^\]]*\]\s*/, '')

function lastUserText(messages: ChatMessage[]): string {
  const m = [...messages].reverse().find((x) => x.role === 'user')
  return stripTag(textOf(m?.content))
}

function marker(text: string): string | null {
  const m = /^(stream|ask|tool|fail|error):/.exec(text)
  return m ? m[1]! : null
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

function json(res: ServerResponse, status: number, body: unknown, headers: Record<string, string> = {}): void {
  res.writeHead(status, { 'content-type': 'application/json', ...headers })
  res.end(JSON.stringify(body))
}

const openAiError = (message: string, type: string, code: string) => ({ error: { message, type, param: null, code } })

/**
 * Answers for the key scenarios; true when the request was handled here.
 * `slow-key` waits and then lets the normal route answer.
 */
async function byKey(key: string | null, res: ServerResponse, slowMs: number): Promise<boolean> {
  switch (key) {
    case 'bad-key':
      json(res, 401, openAiError(`Incorrect API key provided: bad-key. ${RAW_ERROR_MARKER}`, 'invalid_request_error', 'invalid_api_key'))
      return true
    case 'rate-limited':
      json(res, 429, openAiError(`Rate limit reached for requests. ${RAW_ERROR_MARKER}`, 'requests', 'rate_limit_exceeded'), { 'retry-after': '7' })
      return true
    case 'silent-key':
      return true // never answered; closeAllConnections ends it
    case 'server-error':
      res.writeHead(500, { 'content-type': 'text/plain' })
      res.end(RAW_500)
      return true
    case 'damaged':
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(`<html><body>${RAW_ERROR_MARKER} gateway page</body></html>`)
      return true
    case 'slow-key':
      await sleep(slowMs)
      return res.destroyed
    default:
      return false
  }
}

function completion(model: string, message: Record<string, unknown>, finish: string) {
  return {
    id: `chatcmpl-${Date.now().toString(36)}`,
    object: 'chat.completion',
    created: Math.floor(Date.now() / 1000),
    model,
    system_fingerprint: 'fp_mock',
    choices: [{ index: 0, message: { role: 'assistant', refusal: null, ...message }, finish_reason: finish, logprobs: null }],
    usage: { prompt_tokens: 12, completion_tokens: 24, total_tokens: 36 },
  }
}

let calls = 0
const callId = () => `call_${Date.now().toString(36)}${(calls++).toString(36)}`

function askCall(text: string) {
  const [question = '', ...choices] = text.replace(/^ask:\s*/, '').split('|').map((p) => p.trim())
  const options = choices.filter(Boolean).map((label) => ({ label, description: `Answer "${label}"` }))
  return {
    id: callId(),
    type: 'function',
    function: { name: 'ASK_HUMAN', arguments: JSON.stringify(options.length ? { question, options } : { question }) },
  }
}

function shellCall(text: string) {
  return { id: callId(), type: 'function', function: { name: 'SHELL_EXEC', arguments: JSON.stringify({ command: text.replace(/^tool:\s*/, '') }) } }
}

/**
 * OpenAI's checks on tool messages: the problem with the conversation, or
 * null. Each assistant message with `tool_calls` must be followed directly by
 * a `tool` message for each call, and each `tool` message must answer one.
 */
function toolPairingProblem(messages: ChatMessage[]): { message: string; param: string } | null {
  let open = new Set<string>()
  for (const [i, m] of messages.entries()) {
    if (m.role === 'tool') {
      if (!m.tool_call_id || !open.delete(m.tool_call_id)) {
        return { message: "Invalid parameter: messages with role 'tool' must be a response to a preceeding message with 'tool_calls'.", param: `messages.[${i}].role` }
      }
      continue
    }
    if (open.size > 0) {
      return {
        message: `An assistant message with 'tool_calls' must be followed by tool messages responding to each 'tool_call_id'. The following tool_call_ids did not have response messages: ${[...open].join(', ')}`,
        param: `messages.[${i}].role`,
      }
    }
    open = new Set((m.role === 'assistant' ? m.tool_calls ?? [] : []).map((c) => c.id ?? ''))
  }
  if (open.size > 0) {
    return {
      message: `An assistant message with 'tool_calls' must be followed by tool messages responding to each 'tool_call_id'. The following tool_call_ids did not have response messages: ${[...open].join(', ')}`,
      param: `messages.[${messages.length}].role`,
    }
  }
  return null
}

/** The name of the call a `tool` message answers. */
function calledName(messages: ChatMessage[], toolCallId: string | undefined): string | undefined {
  for (const m of messages) {
    const call = m.tool_calls?.find((c) => c.id === toolCallId)
    if (call) return call.function?.name
  }
  return undefined
}

/**
 * SSE chunks of `text`, a word every `delayMs`, and a last chunk with the usage when the
 * request asks for it (`stream_options.include_usage`). With `cutAfter`, the connection
 * drops after that many words.
 */
async function streamReply(res: ServerResponse, req: ChatRequest, model: string, text: string, delayMs: number, cutAfter?: number): Promise<void> {
  res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' })
  const id = `chatcmpl-${Date.now().toString(36)}`
  const chunk = (delta: Record<string, unknown>, finish: string | null) =>
    `data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`
  res.write(chunk({ role: 'assistant', content: '' }, null))
  const pieces = text.split(/(?<= )/)
  for (const [i, piece] of pieces.entries()) {
    if (res.destroyed) return
    if (cutAfter !== undefined && i >= cutAfter) {
      res.destroy()
      return
    }
    res.write(chunk({ content: piece }, null))
    await sleep(delayMs)
  }
  res.write(chunk({}, 'stop'))
  if (req.stream_options?.include_usage === true) {
    res.write(`data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model, choices: [], usage: { prompt_tokens: 12, completion_tokens: pieces.length, total_tokens: 12 + pieces.length } })}\n\n`)
  }
  res.end('data: [DONE]\n\n')
}

/**
 * A tool call as SSE chunks, as OpenAI streams one: the id and name first,
 * then the arguments a few characters at a time, then the finish reason.
 */
async function streamToolCall(res: ServerResponse, req: ChatRequest, model: string, call: ReturnType<typeof askCall>): Promise<void> {
  res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' })
  const id = `chatcmpl-${Date.now().toString(36)}`
  const chunk = (delta: Record<string, unknown>, finish: string | null) =>
    `data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`
  res.write(chunk({ role: 'assistant', content: null, tool_calls: [{ index: 0, id: call.id, type: 'function', function: { name: call.function.name, arguments: '' } }] }, null))
  const args = call.function.arguments
  for (let i = 0; i < args.length; i += 8) {
    if (res.destroyed) return
    res.write(chunk({ tool_calls: [{ index: 0, function: { arguments: args.slice(i, i + 8) } }] }, null))
    await sleep(5)
  }
  res.write(chunk({}, 'tool_calls'))
  if (req.stream_options?.include_usage === true) {
    res.write(`data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created: Math.floor(Date.now() / 1000), model, choices: [], usage: { prompt_tokens: 12, completion_tokens: 8, total_tokens: 20 } })}\n\n`)
  }
  res.end('data: [DONE]\n\n')
}

async function toolCallReply(res: ServerResponse, req: ChatRequest, model: string, call: ReturnType<typeof askCall>): Promise<void> {
  if (req.stream === true) await streamToolCall(res, req, model, call)
  else json(res, 200, completion(model, { content: null, tool_calls: [call] }, 'tool_calls'))
}

async function chat(req: ChatRequest, res: ServerResponse): Promise<void> {
  const model = req.model ?? OPENAI_MODELS[0]
  const messages = req.messages ?? []
  const problem = toolPairingProblem(messages)
  if (problem) {
    json(res, 400, { error: { message: problem.message, type: 'invalid_request_error', param: problem.param, code: null } })
    return
  }
  const last = messages[messages.length - 1]
  if (last?.role === 'tool') {
    const result = textOf(last.content)
    json(res, 200, completion(model, { content: calledName(messages, last.tool_call_id) === 'ASK_HUMAN' ? replyToAnswer(result) : replyToTool(result) }, 'stop'))
    return
  }
  const text = lastUserText(messages)
  switch (marker(text)) {
    case 'ask':
      await toolCallReply(res, req, model, askCall(text))
      return
    case 'tool':
      await toolCallReply(res, req, model, shellCall(text))
      return
    case 'error':
      res.writeHead(500, { 'content-type': 'text/plain' })
      res.end(RAW_500)
      return
    case 'fail': {
      if (req.stream === true) {
        const words = replyTo(text).split(/(?<= )/).length
        await streamReply(res, req, model, replyTo(text), 30, Math.ceil(words / 2))
        return
      }
      const body = JSON.stringify(completion(model, { content: replyTo(text) }, 'stop'))
      res.writeHead(200, { 'content-type': 'application/json', 'content-length': String(body.length) })
      res.write(body.slice(0, Math.floor(body.length / 2)))
      await sleep(50)
      res.destroy()
      return
    }
    case 'stream': {
      const long = `${replyTo(text)}\n\n${'More of the streamed answer follows. '.repeat(40)}`
      if (req.stream === true) await streamReply(res, req, model, long, 60)
      else json(res, 200, completion(model, { content: long }, 'stop'))
      return
    }
    default:
      if (req.stream === true) await streamReply(res, req, model, replyTo(text), 15)
      else json(res, 200, completion(model, { content: replyTo(text) }, 'stop'))
  }
}

function readBody(req: IncomingMessage): Promise<string> {
  return new Promise((resolve) => {
    let body = ''
    req.on('data', (c: Buffer) => (body += c.toString()))
    req.on('end', () => resolve(body))
  })
}

export type FakeOpenAI = {
  /** The address to give Seal, including `/v1`. */
  url: string
  server: Server
  seen: SeenRequest[]
  close: () => Promise<void>
}

export function startFakeOpenAI(port = 0, slowMs = Number(process.env.SEAL_E2E_OPENAI_SLOW_MS ?? 2000)): Promise<FakeOpenAI> {
  const seen: SeenRequest[] = []
  const server = createServer(async (req, res) => {
    const path = (req.url ?? '/').split('?')[0]!
    const auth = req.headers.authorization ?? ''
    const key = auth.startsWith('Bearer ') ? auth.slice('Bearer '.length) : null
    const raw = req.method === 'POST' ? await readBody(req) : ''
    let body: ChatRequest = {}
    try { body = raw ? (JSON.parse(raw) as ChatRequest) : {} } catch { body = {} }
    // The record a test reads back. Keys here are scenario names, never real secrets.
    if (path.startsWith('/v1/')) {
      seen.push({ method: req.method ?? '', path, key, stream: typeof body.stream === 'boolean' ? body.stream : null, model: body.model ?? null, images: imagesOf(body.messages) })
      if (seen.length > 200) seen.shift()
    }
    if (req.method === 'GET' && path === '/_mock/requests') {
      json(res, 200, seen)
      return
    }
    const known = (req.method === 'GET' && path === '/v1/models') || (req.method === 'POST' && path === '/v1/chat/completions')
    if (!known) {
      json(res, 404, openAiError(`Unknown request URL: ${req.method} ${path}`, 'invalid_request_error', 'unknown_url'))
      return
    }
    if (await byKey(key, res, slowMs)) return
    if (key === STREAM_OPTIONS_KEY && path === '/v1/chat/completions' && body.stream_options !== undefined) {
      json(res, 400, { error: { message: `unknown field stream_options (request made with key ${key})`, type: 'invalid_request_error', param: 'stream_options', code: 'unknown_field' } })
      return
    }
    if (path === '/v1/models') {
      json(res, 200, { object: 'list', data: OPENAI_MODELS.map((id) => ({ id, object: 'model', created: 1_700_000_000, owned_by: 'seal-e2e' })) })
      return
    }
    await chat(body, res)
  })
  return new Promise((resolve) => {
    server.listen(port, '127.0.0.1', () => {
      const { port: actual } = server.address() as AddressInfo
      const close = () => new Promise<void>((done) => {
        server.closeAllConnections()
        server.close(() => done())
      })
      resolve({ url: `http://127.0.0.1:${actual}/v1`, server, seen, close })
    })
  })
}

/** A local address nothing listens on: a port that was free a moment ago. */
export async function closedAddress(): Promise<string> {
  const probe = createServer()
  const port = await new Promise<number>((resolve) => probe.listen(0, '127.0.0.1', () => resolve((probe.address() as AddressInfo).port)))
  await new Promise<void>((r) => probe.close(() => r()))
  return `http://127.0.0.1:${port}/v1`
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { url } = await startFakeOpenAI(Number(process.argv[2] ?? 11600))
  console.log(`fake OpenAI-compatible server at ${url}`)
}
