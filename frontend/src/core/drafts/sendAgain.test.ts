import { createTray } from '../attachments/tray'
import { createFakePorts } from '../connection/fakePorts'
import type { MessageRow, TranscriptRow } from '../transcript/messages'
import { createDrafts } from './drafts'
import { failedMessage, putBack } from './sendAgain'

const row = (key: string, from: MessageRow['from'], text: string, more: Partial<MessageRow> = {}): MessageRow => ({
  kind: 'message', key, entry: key, from, sender: null, at: '', model: null, tokens: null, text, streaming: false, ...more,
})
const failure = (key: string) => row(key, 'seal', '⚠ Turn failed — the reply broke off', { failed: true })
const shot = { key: 'a1', kind: 'image', name: 'shot.png', mediaType: 'image/png', size: 3, view: '/api/sessions/s1/attachments/a1', download: '' } as const
const notes = { ...shot, key: 'a2', kind: 'file', name: 'notes.txt', mediaType: 'text/plain', view: '/api/sessions/s1/attachments/a2' } as const

describe('the message of a failed turn', () => {
  it("is the person's newest message before the failure, with its files", () => {
    const rows: TranscriptRow[] = [
      row('0-user', 'you', 'First'), row('1', 'agent', 'Done'),
      row('2-user', 'you', 'Rename the module', { attachments: [shot] }), row('3', 'agent', 'Half a rep'), failure('f1'),
    ]
    expect(failedMessage(rows, 'f1')).toEqual({ text: 'Rename the module', attachments: [shot] })
  })

  it("is unknown when the person's message isn't loaded, or an earlier failure comes first", () => {
    expect(failedMessage([row('3', 'agent', 'Half'), failure('f1')], 'f1')).toBeNull()
    expect(failedMessage([row('0-user', 'you', 'Go'), failure('f1'), failure('f2')], 'f2')).toBeNull()
    expect(failedMessage([row('0-user', 'you', 'Go')], 'gone')).toBeNull()
  })
})

describe('putting the message back', () => {
  function box() {
    const f = createFakePorts()
    const drafts = createDrafts(f.ports.tabStore)
    const tray = createTray({ upload: () => new Promise(() => {}), newId: () => 'u' }, 's1')
    tray.add([{ name: 'old.txt', size: 1, type: 'text/plain', bytes: new Blob(['x']) }])
    return { f, drafts, tray }
  }

  it('puts the text in this session\'s box and the files Seal still has in its tray, and sends nothing', async () => {
    const { f, drafts, tray } = box()
    drafts.set('s1', 'an old draft')
    f.ports.httpFile = (req) => {
      f.requests.push(req)
      return Promise.resolve(req.path.endsWith('a1')
        ? { status: 200, headers: {}, bytes: new Blob(['png']) }
        : { status: 404, headers: {}, bytes: new Blob(['{"error":"not found"}']) })
    }
    const missing = await putBack(f.ports, { sessionId: 's1', drafts, tray }, { text: 'Rename the module', attachments: [shot, notes] })
    expect(drafts.draft('s1').get().text).toBe('Rename the module')
    expect(drafts.draft('s2').get().text).toBe('')
    expect(tray.get().chips.map((c) => [c.name, c.kind, c.size])).toEqual([['shot.png', 'image', 3]])
    expect(missing).toEqual(['notes.txt'])
    expect(f.requests.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/sessions/s1/attachments/a1', 'GET /api/sessions/s1/attachments/a2'])
  })
})
