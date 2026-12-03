import { createCommandOutputs, replyEffect } from './commands'

it('a command reply is shown as output, and a reply that names a session opens it', () => {
  expect(replyEffect('/help', { kind: 'slash', response: 'Commands:\n/new', sessionId: null }))
    .toEqual({ output: { command: '/help', text: 'Commands:\n/new' }, open: null })
  expect(replyEffect('/new', { kind: 'slash', response: 'started a new session', sessionId: 's2' }))
    .toEqual({ output: { command: '/new', text: 'started a new session' }, open: 's2' })
})

it('a command with nothing to say still shows that it ran', () => {
  expect(replyEffect('/stop', { kind: 'slash', response: '', sessionId: null }).output).toEqual({ command: '/stop', text: '(no output)' })
  expect(replyEffect('/stop', { kind: 'slash', response: null, sessionId: null }).output).toEqual({ command: '/stop', text: '(no output)' })
})

it('a plain message shows nothing here: it is in the transcript', () => {
  expect(replyEffect('hello', { kind: 'assistant', response: null, sessionId: null })).toEqual({ output: null, open: null })
})

it('keeps the newest outputs in order, each one dismissable', () => {
  const outs = createCommandOutputs(3)
  for (const c of ['/a', '/b', '/c', '/d']) outs.add({ command: c, text: c })
  expect(outs.get().map((o) => o.command)).toEqual(['/b', '/c', '/d'])
  outs.dismiss(outs.get()[1]!.key)
  expect(outs.get().map((o) => o.command)).toEqual(['/b', '/d'])
  expect(new Set(outs.get().map((o) => o.key)).size).toBe(2)
})
