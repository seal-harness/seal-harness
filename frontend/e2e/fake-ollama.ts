import { createServer, type Server } from 'node:http'
import type { AddressInfo } from 'node:net'

/**
 * A stand-in for Ollama that answers from a script, so tests and the dev
 * gateway can run real turns without a model. It speaks the two routes Seal
 * uses: GET /api/tags and POST /api/chat (streamed as NDJSON).
 *
 * Run it alone with: node frontend/e2e/fake-ollama.ts [port]
 */

export const FAKE_MODEL = 'fake:latest'

/** The reply to a user message. Echoes it so a test can find its own turn. */
export function replyTo(text: string): string {
  return [
    `**Received:** ${text}`,
    '',
    'Here is what I would do next:',
    '',
    '- read the relevant files',
    '- write a failing test first',
    '',
    'Run `make check` when you are done.',
  ].join('\n')
}

type ChatMessage = { role: string; content?: string }
type ToolCall = { function: { name: string; arguments: Record<string, unknown> } }

function lastUserText(messages: ChatMessage[]): string {
  return [...messages].reverse().find((m) => m.role === 'user')?.content ?? ''
}

/**
 * A user message `ask: <question> | <choice> | <choice>` makes the model ask
 * the human through Seal's ASK_HUMAN tool, with the choices as buttons (none
 * for an open question). An optional `[channel:user] ` tag in front is ignored.
 */
export function askFor(text: string): ToolCall | null {
  const m = /^(?:\[[^\]]*\]\s*)?ask:\s*(.*)$/s.exec(text)
  if (!m) return null
  const [question = '', ...choices] = m[1]!.split('|').map((p) => p.trim())
  const options = choices.filter(Boolean).map((label) => ({ label, description: `Answer "${label}"` }))
  return { function: { name: 'ASK_HUMAN', arguments: options.length ? { question, options } : { question } } }
}

/** A user message `fail: ...` makes the model answer with an HTTP error. */
export function failFor(text: string): boolean {
  return /^(?:\[[^\]]*\]\s*)?fail:/.test(text)
}

/** The reply once the human has answered: it quotes the answer. */
export function replyToAnswer(answer: string): string {
  return `**Answer received:** ${answer}`
}

export function startFakeOllama(port = 0, delayMs = 15): Promise<{ url: string; server: Server }> {
  const server = createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/api/tags') {
      res.setHeader('content-type', 'application/json')
      res.end(JSON.stringify({ models: [{ name: FAKE_MODEL, model: FAKE_MODEL, size: 1 }] }))
      return
    }
    if (req.method === 'POST' && req.url === '/api/chat') {
      let body = ''
      req.on('data', (c: Buffer) => (body += c.toString()))
      req.on('end', async () => {
        const parsed = JSON.parse(body) as { stream?: boolean; messages: ChatMessage[] }
        // `fail:` makes the model answer with an HTTP error, so a test gets a real failed turn.
        if (failFor(lastUserText(parsed.messages))) {
          res.statusCode = 400
          res.setHeader('content-type', 'application/json')
          res.end(JSON.stringify({ error: 'the stand-in model was told to fail' }))
          return
        }
        const last = parsed.messages[parsed.messages.length - 1]
        const ask = last?.role === 'tool' ? null : askFor(lastUserText(parsed.messages))
        const reply = last?.role === 'tool' ? replyToAnswer(last.content ?? '') : replyTo(lastUserText(parsed.messages))
        res.setHeader('content-type', 'application/x-ndjson')
        const chunk = (content: string, done: boolean, toolCalls?: ToolCall[]) =>
          JSON.stringify({
            model: FAKE_MODEL,
            message: { role: 'assistant', content, ...(toolCalls ? { tool_calls: toolCalls } : {}) },
            done,
            ...(done ? { done_reason: 'stop', prompt_eval_count: 10, eval_count: 20 } : {}),
          }) + '\n'
        if (ask) {
          if (parsed.stream === false) {
            res.end(chunk('', true, [ask]))
            return
          }
          res.write(chunk('', false, [ask]))
          res.end(chunk('', true))
          return
        }
        if (parsed.stream === false) {
          res.end(chunk(reply, true))
          return
        }
        // `slow:` makes a long reply, so a test has time to stop the turn.
        const slow = /^(?:\[[^\]]*\]\s*)?slow:/.test(lastUserText(parsed.messages))
        const text = slow ? `${reply}\n\n${'More detail follows. '.repeat(200)}` : reply
        for (const piece of text.split(/(?<= )/)) {
          if (res.destroyed) return
          res.write(chunk(piece, false))
          await new Promise((r) => setTimeout(r, slow ? 40 : delayMs))
        }
        res.end(chunk('', true))
      })
      return
    }
    res.statusCode = 404
    res.end()
  })
  return new Promise((resolve) => {
    server.listen(port, '127.0.0.1', () => {
      const { port: actual } = server.address() as AddressInfo
      resolve({ url: `http://127.0.0.1:${actual}`, server })
    })
  })
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { url } = await startFakeOllama(Number(process.argv[2] ?? 11500))
  console.log(`fake Ollama at ${url}`)
}
