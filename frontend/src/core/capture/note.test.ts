import { note } from './note'

const address = 'http://192.168.1.20:8080'

it('says the recorder cannot record here, with the action named in its own sentence', () => {
  expect(note('record', { s: 'unavailable', why: 'insecure' }, address)).toEqual({
    text: `Recording needs https:// or localhost. This page is at ${address}.`,
    tone: 'warn',
  })
  expect(note('record', { s: 'unavailable', why: 'unsupported' }, address)).toEqual({
    text: "This browser can't record video.",
    tone: 'warn',
  })
})

it('says a screenshot cannot be taken here, with its own words', () => {
  expect(note('screenshot', { s: 'unavailable', why: 'insecure' }, address)).toEqual({
    text: `Screenshot needs https:// or localhost. This page is at ${address}.`,
    tone: 'warn',
  })
  expect(note('screenshot', { s: 'unavailable', why: 'unsupported' }, address)).toEqual({
    text: "This browser can't take a screenshot.",
    tone: 'warn',
  })
})

it('gives the quiet plain sentence for a cancelled capture, per action', () => {
  expect(note('record', { s: 'failed', why: 'dismissed' }, address)).toEqual({ text: 'Nothing was recorded.', tone: 'plain' })
  expect(note('screenshot', { s: 'failed', why: 'failed' }, address)).toEqual({ text: 'Nothing was captured.', tone: 'plain' })
})

it('says nothing while a capture is running or idle', () => {
  for (const action of ['record', 'screenshot', null] as const) {
    for (const s of ['idle', 'pick', 'frozen', 'ready', 'recording'] as const) {
      expect(note(action, { s }, address)).toBeNull()
    }
  }
})

it('takes the last action: the band answers the press that just happened', () => {
  const insecure = { s: 'unavailable', why: 'insecure' } as const
  expect(note('record', insecure, address)?.text).toContain('Recording')
  expect(note('screenshot', insecure, address)?.text).toContain('Screenshot')
  expect(note(null, insecure, address)?.text).toContain('Recording')
})

it('never puts a fragment in the sentence', () => {
  // The address given is the origin; nothing here can add a fragment or a path.
  const n = note('screenshot', { s: 'unavailable', why: 'insecure' }, 'https://seal.test')
  expect(n?.text).not.toContain('#')
  expect(n?.text).toBe('Screenshot needs https:// or localhost. This page is at https://seal.test.')
})
