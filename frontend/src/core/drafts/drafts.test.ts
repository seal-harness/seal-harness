import type { KeyValuePort } from '../ports'
import { createDrafts, isCommand } from './drafts'

function memory(): KeyValuePort & { full: boolean } {
  const m = new Map<string, string>()
  const port = {
    full: false,
    get: (k: string) => m.get(k) ?? null,
    set: (k: string, v: string) => { if (port.full) throw new Error('quota'); m.set(k, v) },
    remove: (k: string) => void m.delete(k),
  }
  return port
}

it("keeps one draft per session; A's never shows in B", () => {
  const d = createDrafts(memory())
  d.set('a', 'hello')
  expect(d.draft('a').get().text).toBe('hello')
  expect(d.draft('b').get().text).toBe('')
})

it('a new start on the same tab storage restores the draft', () => {
  const tab = memory()
  createDrafts(tab).set('a', 'half-written')
  expect(createDrafts(tab).draft('a').get()).toEqual({ text: 'half-written', saved: true })
})

it('says when the browser refused to keep the draft, and keeps the text on screen', () => {
  const tab = memory()
  const d = createDrafts(tab)
  tab.full = true
  d.set('a', 'too much')
  expect(d.draft('a').get()).toEqual({ text: 'too much', saved: false })
})

it('marks slash commands, not paths or plain text', () => {
  expect(['/stop', '  /model use x'].map(isCommand)).toEqual([true, true])
  expect(['/', '/ tmp', 'stop', 'use /stop'].map(isCommand)).toEqual([false, false, false, false])
})
