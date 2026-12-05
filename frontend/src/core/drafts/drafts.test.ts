import type { KeyValuePort } from '../ports'
import { afterSend, createDrafts, isCommand } from './drafts'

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
  expect(createDrafts(tab).draft('a').get()).toEqual({ text: 'half-written', saved: true, unsure: false })
})

it('says when the browser refused to keep the draft, and keeps the text on screen', () => {
  const tab = memory()
  const d = createDrafts(tab)
  tab.full = true
  d.set('a', 'too much')
  expect(d.draft('a').get()).toEqual({ text: 'too much', saved: false, unsure: false })
})

it('marks slash commands, not paths or plain text', () => {
  expect(['/stop', '  /model use x'].map(isCommand)).toEqual([true, true])
  expect(['/', '/ tmp', 'stop', 'use /stop'].map(isCommand)).toEqual([false, false, false, false])
})

it('a Send that never got an answer is still marked after a reload, until dismissed', () => {
  const tab = memory()
  const d = createDrafts(tab)
  d.set('a', 'did it arrive?')
  d.sending('a')
  expect(d.draft('a').get().unsure).toBe(true)
  const again = createDrafts(tab)
  expect(again.draft('a').get()).toEqual({ text: 'did it arrive?', saved: true, unsure: true })
  expect(again.draft('b').get().unsure).toBe(false)
  again.dismiss('a')
  expect(again.draft('a').get()).toEqual({ text: 'did it arrive?', saved: true, unsure: false })
  expect(createDrafts(tab).draft('a').get().unsure).toBe(false)
})

it('a refused Send clears the mark and keeps the text', () => {
  const tab = memory()
  const d = createDrafts(tab)
  d.set('a', 'refused text')
  d.sending('a')
  d.notSent('a')
  expect(createDrafts(tab).draft('a').get()).toEqual({ text: 'refused text', saved: true, unsure: false })
})

it('a confirmed Send removes only the text it sent, keeping what was typed meanwhile', () => {
  const tab = memory()
  const d = createDrafts(tab)
  d.set('a', 'First part.')
  d.sending('a')
  d.set('a', 'First part. Second part.')
  d.sent('a', 'First part.')
  expect(d.draft('a').get()).toEqual({ text: 'Second part.', saved: true, unsure: false })
  expect(createDrafts(tab).draft('a').get()).toEqual({ text: 'Second part.', saved: true, unsure: false })
})

it('after a Send, text that no longer starts with what was sent is left as it is', () => {
  expect(afterSend('hello', 'hello')).toBe('')
  expect(afterSend('hello\n\nmore', 'hello')).toBe('more')
  expect(afterSend('hellO there', 'hello')).toBe('hellO there')
  expect(afterSend('', 'hello')).toBe('')
})

it('a message a start took at once goes back only when the start kept it here, and never over a newer draft', () => {
  const tab = memory()
  const d = createDrafts(tab)
  d.set('new-session', 'Start this')
  // Cleared the moment Start is pressed.
  d.set('new-session', '')
  // The gateway refused: the text comes back, and is stored for a reload.
  d.restore('new-session', 'Start this')
  expect(d.draft('new-session').get().text).toBe('Start this')
  expect(createDrafts(tab).draft('new-session').get().text).toBe('Start this')

  d.set('new-session', '')
  d.set('new-session', 'The next one')
  d.restore('new-session', 'Start this')
  expect(d.draft('new-session').get().text).toBe('The next one')

  // Nothing typed, nothing to put back: the box stays empty.
  d.set('new-session', '')
  d.restore('new-session', '')
  expect(d.draft('new-session').get().text).toBe('')
})
