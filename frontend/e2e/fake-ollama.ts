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

type ChatMessage = { role: string; content?: string; tool_calls?: ToolCall[] }
type ToolCall = { function: { name: string; arguments: Record<string, unknown> } }

function lastUserText(messages: ChatMessage[]): string {
  return [...messages].reverse().find((m) => m.role === 'user')?.content ?? ''
}

/** Marks a question whose answer gets a long reply (the asking message may be cut from the history by then). */
const LONG_ANSWER = '(long answer)'

/**
 * A user message `ask: <question> | <choice> | <choice>` makes the model ask
 * the human through Seal's ASK_HUMAN tool, with the choices as buttons (none
 * for an open question). An optional `[channel:user] ` tag in front is ignored.
 * `slow ask: ...` asks the same with `(long answer)` after the question, and
 * the reply after the answer is a long one.
 */
export function askFor(text: string): ToolCall | null {
  const m = /^(?:\[[^\]]*\]\s*)?(slow )?ask:\s*(.*)$/s.exec(text)
  if (!m) return null
  const [asked = '', ...choices] = m[2]!.split('|').map((p) => p.trim())
  const question = m[1] ? `${asked} ${LONG_ANSWER}` : asked
  const options = choices.filter(Boolean).map((label) => ({ label, description: `Answer "${label}"` }))
  return { function: { name: 'ASK_HUMAN', arguments: options.length ? { question, options } : { question } } }
}

/** Whether the model's last call asked a question marked for a long reply. */
function afterSlowAsk(messages: ChatMessage[]): boolean {
  const asked = [...messages].reverse().find((m) => m.role === 'assistant')
  return asked?.tool_calls?.some((c) => c.function.name === 'ASK_HUMAN' && String(c.function.arguments.question ?? '').endsWith(LONG_ANSWER)) ?? false
}

/**
 * A user message `tool: <text>` makes the model use two tools before it
 * replies: it lists the running harnesses (read-only, changes nothing), and
 * calls a tool that does not exist, which fails. So a turn has two steps,
 * one of them failed.
 */
export function toolsFor(text: string): ToolCall[] | null {
  if (!/^(?:\[[^\]]*\]\s*)?tool:/.test(text)) return null
  return [
    { function: { name: 'HARNESS_LIST', arguments: {} } },
    { function: { name: 'NO_SUCH_TOOL', arguments: { path: 'nothing' } } },
  ]
}

/** A user message `show: <text>` makes the model show the text to the human through SHOW_HUMAN. */
export function showFor(text: string): ToolCall | null {
  const m = /^(?:\[[^\]]*\]\s*)?show:\s*(.*)$/s.exec(text)
  return m ? { function: { name: 'SHOW_HUMAN', arguments: { message: m[1]! } } } : null
}

/** A user message `think: <text>` makes the model think before it replies; this is the thought. */
export function thoughtFor(text: string): string | null {
  const m = /^(?:\[[^\]]*\]\s*)?think:\s*(.*)$/s.exec(text)
  return m ? `Thinking about ${m[1]!}` : null
}

/** The reply once the tools of a `tool:` message have answered. */
export const TOOLS_REPLY = '**Tools used.** Nothing needs changing.'

/** Whether the model's last tool calls were those of a `tool:` message (the message itself may be cut from the history). */
function afterTools(messages: ChatMessage[]): boolean {
  const asked = [...messages].reverse().find((m) => m.role === 'assistant')
  return asked?.tool_calls?.some((c) => c.function.name === 'HARNESS_LIST') ?? false
}

/** A user message `fail: ...` makes the model answer with an HTTP error. */
export function failFor(text: string): boolean {
  return /^(?:\[[^\]]*\]\s*)?fail:/.test(text)
}

/**
 * A user message `prompt-has: <text> | <text>` makes the model say, for each
 * text, whether its system prompt contains it, so a test can see what the
 * agent was told without reading the whole prompt.
 */
export function promptHasReply(text: string, messages: ChatMessage[]): string | null {
  const m = /^(?:\[[^\]]*\]\s*)?prompt-has:\s*(.*)$/s.exec(text)
  if (!m) return null
  const system = messages.filter((x) => x.role === 'system').map((x) => x.content ?? '').join('\n')
  const needles = m[1]!.split('|').map((n) => n.trim()).filter(Boolean)
  return `**Prompt has:** ${needles.map((n) => `${n}=${system.includes(n) ? 'yes' : 'no'}`).join('; ')}`
}

/** The reply once the human has answered: it quotes the answer. */
export function replyToAnswer(answer: string): string {
  return `**Answer received:** ${answer}`
}

export function startFakeOllama(
  port = 0,
  delayMs = 15,
  // Token counts the stand-in reports as used. The defaults are deliberately
  // tiny (30 tokens) so that existing specs never trip the context-warning
  // threshold; a spec that needs to trip it passes bigger numbers.
  usage: { prompt: number; eval: number } = { prompt: 10, eval: 20 },
): Promise<{ url: string; server: Server }> {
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
        const userText = lastUserText(parsed.messages)
        const tools = last?.role === 'tool' ? null : toolsFor(userText)
        const ask = last?.role === 'tool' ? null : (askFor(userText) ?? showFor(userText))
        const thought = last?.role === 'tool' ? null : thoughtFor(userText)
        const reply = last?.role !== 'tool' ? (promptHasReply(userText, parsed.messages) ?? replyTo(userText))
          : afterTools(parsed.messages) ? TOOLS_REPLY
          : replyToAnswer(last.content ?? '')
        res.setHeader('content-type', 'application/x-ndjson')
        const chunk = (content: string, done: boolean, toolCalls?: ToolCall[], thinking?: string) =>
          JSON.stringify({
            model: FAKE_MODEL,
            message: { role: 'assistant', content, ...(thinking ? { thinking } : {}), ...(toolCalls ? { tool_calls: toolCalls } : {}) },
            done,
            ...(done ? { done_reason: 'stop', prompt_eval_count: usage.prompt, eval_count: usage.eval } : {}),
          }) + '\n'
        const calls = tools ?? (ask ? [ask] : null)
        if (calls) {
          if (parsed.stream === false) {
            res.end(chunk('', true, calls))
            return
          }
          res.write(chunk('', false, calls))
          res.end(chunk('', true))
          return
        }
        if (parsed.stream === false) {
          res.end(chunk(reply, true))
          return
        }
        if (thought) res.write(chunk('', false, undefined, thought))
        // `slow:` makes a long reply, so a test has time to stop the turn;
        // so does the answer to a `slow ask:`.
        const slow = /^(?:\[[^\]]*\]\s*)?slow:/.test(lastUserText(parsed.messages)) || (last?.role === 'tool' && afterSlowAsk(parsed.messages))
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
