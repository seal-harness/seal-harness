import { createFakePorts } from '../connection/fakePorts'
import { openSiteTab } from './siteTab'

const flush = async () => { for (let i = 0; i < 3; i++) await new Promise<void>((r) => setTimeout(r, 0)) }

function minting(f: ReturnType<typeof createFakePorts>, url = 'https://h:57289/s/tok/index.html') {
  const asked: unknown[] = []
  f.answerHttp((req) => {
    asked.push({ method: req.method, path: req.path, body: req.body })
    return { status: 200, body: { url, token: 'tok', origin: 'https://h:57289' } }
  })
  return asked
}

it('mints the shown page: the folder is the root, the file is a name inside it', async () => {
  const f = createFakePorts()
  const asked = minting(f)
  const t = openSiteTab(f.ports)
  t.ask('/srv/www/about/index.html')
  await flush()
  expect(asked).toEqual([{ method: 'POST', path: '/api/files/site-preview', body: { root: '/srv/www/about', file: 'index.html' } }])
  expect(t.get()).toEqual({ phase: 'ready', path: '/srv/www/about/index.html', url: 'https://h:57289/s/tok/index.html' })
})

it('a file that is not a page asks for nothing and stays idle', async () => {
  const f = createFakePorts()
  const asked = minting(f)
  const t = openSiteTab(f.ports)
  for (const p of ['/srv/www/style.css', '/srv/www/notes.txt', '/srv/www/.html']) {
    t.ask(p)
    await flush()
    expect(t.get()).toEqual({ phase: 'idle' })
  }
  expect(asked).toEqual([])
})

it('.htm counts as a page, in any case', async () => {
  const f = createFakePorts()
  minting(f)
  const t = openSiteTab(f.ports)
  for (const p of ['/srv/a.htm', '/srv/b.HTML', '/srv/c.Htm']) {
    t.ask(p)
    await flush()
    expect(t.get().phase).toBe('ready')
  }
})

it('a root file is minted with the root folder, not an empty one', async () => {
  const f = createFakePorts()
  const asked = minting(f)
  const t = openSiteTab(f.ports)
  t.ask('/index.html')
  await flush()
  expect(asked).toEqual([{ method: 'POST', path: '/api/files/site-preview', body: { root: '/', file: 'index.html' } }])
})

it('no origin to mint (503, or the explorer off) is off, never a URL that does not answer', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({ status: 503, body: { error: 'the preview origin is not running' } }))
  const t = openSiteTab(f.ports)
  t.ask('/srv/www/index.html')
  await flush()
  expect(t.get()).toEqual({ phase: 'off', path: '/srv/www/index.html' })
})

it('asking for the file already asked about mints nothing again', async () => {
  const f = createFakePorts()
  const asked = minting(f)
  const t = openSiteTab(f.ports)
  t.ask('/srv/www/index.html')
  await flush()
  t.ask('/srv/www/index.html')
  await flush()
  expect(asked).toHaveLength(1)
})

it('a slower earlier answer cannot win: the newer ask is the shown one', async () => {
  const f = createFakePorts()
  const held: (() => void)[] = []
  f.ports.http = () => new Promise((answer) => {
    held.push(() => answer({ status: 200, body: { url: `https://h/s/${held.length}`, token: 't', origin: 'https://h' } }))
  })
  const t = openSiteTab(f.ports)
  t.ask('/srv/www/a.html')
  t.ask('/srv/www/b.html')
  // the second answers first, then the first
  held[1]!()
  await flush()
  expect(t.get()).toEqual({ phase: 'ready', path: '/srv/www/b.html', url: 'https://h/s/2' })
  held[0]!()
  await flush()
  expect(t.get()).toEqual({ phase: 'ready', path: '/srv/www/b.html', url: 'https://h/s/2' })
})

it('null is idle, and so is a page no longer shown', async () => {
  const f = createFakePorts()
  minting(f)
  const t = openSiteTab(f.ports)
  t.ask('/srv/www/index.html')
  await flush()
  t.ask(null)
  expect(t.get()).toEqual({ phase: 'idle' })
})
