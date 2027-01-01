import type { BuildInfo } from '../api/version'
import type { Artifact, CaptureFacts } from './facts'
import { bugReport } from './report'

const build: BuildInfo = { version: '0.9.2', commit: 'a1b2c3d4e5f6', system: 'linux-x86_64' }
const facts: CaptureFacts = {
  page: '/sessions/20261207-140233-123',
  at: Date.UTC(2026, 11, 7, 14, 2, 33),
  browser: 'Mozilla/5.0 (X11; Linux x86_64)',
  window: { width: 1440, height: 900, dpr: 2, screenWidth: 1728, screenHeight: 1117 },
}
const png: Artifact = { kind: 'image', bytes: new Blob(['x'], { type: 'image/png' }), type: 'image/png', width: 1240, height: 480 }

it('puts the rows in order and copies exactly them, then the note and the artifact line', () => {
  const r = bugReport(facts, png, build, '')
  expect(r.rows).toEqual([
    ['Seal version', '0.9.2 (a1b2c3d), linux-x86_64'],
    ['Page', '/sessions/20261207-140233-123'],
    ['Captured', '2026-12-07 14:02:33 UTC'],
    ['Browser', 'Mozilla/5.0 (X11; Linux x86_64)'],
    ['Window', '1440 × 900 at 2× (screen 1728 × 1117)'],
    ['Capture', '1240 × 480 pixels'],
  ])
  expect(r.text).toBe(`${r.rows.map(([k, v]) => `${k}: ${v}`).join('\n')}\n${r.attached}`)
  expect(r.dialogNote).toBe('Save downloads this as a file; attach it to the issue.')
  expect(r.text).not.toContain(r.dialogNote!)
  expect(r.leftOut).toBe('Left out: the host, cookies, the transcript, the console log.')
})

it('puts what the person typed between the rows and the artifact line, and only when non-blank', () => {
  const r = bugReport(facts, png, build, '  the panel jitters while a reply streams ')
  expect(r.text).toBe(`${r.rows.map(([k, v]) => `${k}: ${v}`).join('\n')}\nthe panel jitters while a reply streams\n${r.attached}`)
  expect(bugReport(facts, png, build, '   \n ').text).toBe(bugReport(facts, png, build, '').text)
  expect(bugReport(facts, png, build, 'x').text).toContain('\nx\n')
})

it('names the artifact in the copied line, for a maintainer, never the dialog sentence', () => {
  expect(bugReport(facts, png, build, '').attached).toBe('A screenshot is attached; the file is in Downloads.')
  const video: Artifact = { kind: 'video', bytes: new Blob(['x'], { type: 'video/webm' }), type: 'video/webm', ms: 6000 }
  expect(bugReport(facts, video, build, '').attached).toBe('A recording is attached; the file is in Downloads.')
})

it('leaves the Seal version row out when the build is unknown', () => {
  const r = bugReport(facts, png, null, '')
  expect(r.rows.map(([k]) => k)).not.toContain('Seal version')
  expect(r.rows[0]).toEqual(['Page', '/sessions/20261207-140233-123'])
})

it('omits the Capture row and the artifact line when nothing was captured', () => {
  const r = bugReport(facts, null, build, '')
  expect(r.rows.map(([k]) => k)).toEqual(['Seal version', 'Page', 'Captured', 'Browser', 'Window'])
  expect(r.attached).toBeNull()
  expect(r.text).toBe(r.rows.map(([k, v]) => `${k}: ${v}`).join('\n'))
  expect(r.dialogNote).toBeNull()
})

it('records the page as a pathname only, never a host, a query or a fragment', () => {
  for (const page of [
    'https://seal.example:8080/sessions/abc?token=1#enroll=SECRET',
    'http://192.168.1.20:8080/files?path=/Users/zoe/secret#x',
    '/sessions/abc?tab=1#hash',
    '/sessions/abc#frag',
  ]) {
    const row = bugReport({ ...facts, page }, png, build, '').rows.find(([k]) => k === 'Page')![1]
    expect(row).not.toContain('seal.example')
    expect(row).not.toContain('192.168')
    expect(row).not.toContain('token=')
    expect(row).not.toContain('path=')
    expect(row).not.toContain('#')
    expect(row).not.toContain('SECRET')
    expect(row.startsWith('/')).toBe(true)
  }
  expect(bugReport({ ...facts, page: 'https://x.test/sessions/abc?a=1#b' }, png, build, '').rows.find(([k]) => k === 'Page')![1]).toBe('/sessions/abc')
})
