import { writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { test, expect } from './fixtures'
import { showEverything } from './transcriptView'

/** The result's size in MB: 1 for every run; SEAL_E2E_LARGE_MB=50 for the full-size check. */
const MB = Number(process.env.SEAL_E2E_LARGE_MB ?? 1)

/** 64 bytes, numbered, so the first and the last line can be found. */
const line = (n: number) => `line ${String(n).padStart(8, '0')} ${'x'.repeat(50)}\n`

test('a large tool result opens as a preview and loads the rest in parts', async ({ page, gateway }) => {
  test.setTimeout(30_000 + MB * 4_000)
  const id = (await (await page.request.post('/api/sessions/new', { data: {} })).json()).session_id as string
  const lines = Math.floor((MB * 1_000_000) / 64)
  const big = Array.from({ length: lines }, (_, i) => line(i)).join('')
  // A finished turn whose one tool result is large, as Seal records it.
  const conversation = [
    { role: 'User', content: [{ tag: 'CbText', contents: 'read the log' }] },
    { role: 'Assistant', content: [{ tag: 'CbToolUse', id: 'call_0', name: 'FILE_READ', input: { path: 'big.log' } }] },
    { role: 'User', content: [{ tag: 'CbToolResult', forId: 'call_0', parts: [big], isError: false }] },
    { role: 'Assistant', content: [{ tag: 'CbText', contents: 'Read it.' }] },
  ]
  await writeFile(join(gateway.home, 'state', 'sessions', id, 'conversation.jsonl'), conversation.map((m) => `${JSON.stringify(m)}\n`).join(''))

  const loads: string[] = []
  const parts: string[] = []
  page.on('request', (r) => {
    const url = new URL(r.url())
    if (url.pathname.endsWith('/transcript/tool-result')) parts.push(url.search)
    else if (url.pathname === `/api/sessions/${id}/transcript`) loads.push(url.search)
  })
  // The app has met the server once, so it knows to ask for previews from the first load on.
  await page.goto('/?ui=new')
  await expect(page.getByRole('navigation', { name: 'Main' })).toBeVisible()
  await page.goto(`/sessions/${id}?ui=new`)

  const messages = page.getByRole('region', { name: 'Messages' })
  await showEverything(page)
  const steps = messages.getByRole('article', { name: '1 step' })
  await expect(steps).toBeVisible()
  expect(loads.length).toBeGreaterThan(0)
  expect(loads.every((q) => q.includes('preview_bytes=16384'))).toBe(true)

  // Everything opens the list; nothing to click.
  const step = steps.getByRole('listitem').filter({ hasText: 'FILE_READ' })
  await expect(step).toContainText(line(0).trim())
  expect(parts).toEqual([])

  await step.getByRole('button', { name: 'Show result' }).click()
  const text = step.getByLabel('Result of FILE_READ')
  await expect(text).toContainText(line(0).trim())
  await expect(step.getByRole('status')).toHaveText(/^All \d+(\.\d)? MB shown\.$/, { timeout: 10_000 + MB * 2_000 })
  await expect(text).toContainText(line(lines - 1).trim())
  // In parts of at most 256 KiB, from where the 16 KiB preview ended.
  const asked = parts.map((q) => new URLSearchParams(q))
  expect(asked.length).toBe(Math.ceil((big.length - 16_384) / 262_144))
  expect(asked[0]!.get('offset')).toBe('16384')
  expect(asked.every((q) => Number(q.get('limit')) <= 262_144)).toBe(true)
  expect(await text.evaluate((el) => el.textContent?.length)).toBe(big.length)

  await step.getByRole('button', { name: 'Hide result' }).click()
  await expect(text).toHaveCount(0)
})
