import { createHash, randomBytes } from 'node:crypto'
import { mkdir, mkdtemp, readFile, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** A folder of its own under the gateway's home, so tests in the same worker never meet. */
async function fixture(home: string): Promise<string> {
  const dir = await mkdtemp(join(home, 'links-'))
  await mkdir(join(dir, 'sub'))
  await writeFile(join(dir, 'sub', 'inner.txt'), 'inside\n')
  await writeFile(join(dir, 'notes.txt'), 'first line\n')
  return dir
}

const filesUrl = (path: string) => `/files?path=${encodeURIComponent(path)}`
const hrefOf = (path: string) => `/files?path=${encodeURIComponent(path)}`

async function openFolder(page: Page, dir: string) {
  await page.goto(filesUrl(dir))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible({ timeout: 15_000 })
  return list
}

/** Holds every chunk request until `release` is called; one the page gave up on meanwhile is let go. */
async function holdChunks(page: Page) {
  let release = () => {}
  const held = new Promise<void>((r) => { release = r })
  await page.route('**/api/files/download/chunk*', async (route) => { await held; await route.continue().catch(() => undefined) })
  return () => release()
}

test('folder and tree rows are links: a plain click stays in the page, Ctrl-click opens the place in a new tab', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = await openFolder(page, dir)
  const sub = list.getByRole('link', { name: /^sub/ })
  await expect(sub).toHaveAttribute('href', hrefOf(`${dir}/sub`))
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toHaveAttribute('href', hrefOf(`${dir}/notes.txt`))
  const tree = page.getByRole('navigation', { name: 'Folder tree' })
  const mine = tree.getByRole('link', { name: dir.split('/').pop()!, exact: true })
  await expect(mine).toHaveAttribute('href', hrefOf(dir), { timeout: 30_000 })

  const loads: string[] = []
  page.on('load', () => loads.push(page.url()))
  const opened = page.context().waitForEvent('page')
  await sub.click({ modifiers: ['ControlOrMeta'] })
  const tab = await opened
  await tab.waitForLoadState()
  expect(new URL(tab.url()).searchParams.get('path')).toBe(`${dir}/sub`)
  await expect(tab.getByRole('region', { name: 'Folder' }).getByRole('link', { name: /inner\.txt/ })).toBeVisible({ timeout: 15_000 })
  await tab.close()
  // The first page didn't move.
  expect(new URL(page.url()).searchParams.get('path')).toBe(dir)

  await sub.click()
  await expect(list.getByRole('link', { name: /inner\.txt/ })).toBeVisible()
  expect(new URL(page.url()).searchParams.get('path')).toBe(`${dir}/sub`)
  expect(loads).toEqual([])
})

test('a file row has its own Download: the file is saved without being opened', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = await openFolder(page, dir)
  const saved = page.waitForEvent('download')
  await list.getByRole('button', { name: 'Download notes.txt' }).click()
  const d = await saved
  expect(d.suggestedFilename()).toBe('notes.txt')
  expect(await readFile((await d.path())!, 'utf8')).toBe('first line\n')
  expect(new URL(page.url()).searchParams.get('path')).toBe(dir)
  await expect(page.getByRole('region', { name: 'File notes.txt' })).toHaveCount(0)
  await expect(page.getByRole('group', { name: 'Download', exact: true })).toContainText('Downloaded notes.txt.')
  await expect(list.getByRole('button', { name: 'Download notes.txt' })).toBeEnabled()
})

test('a download goes on showing its progress and Cancel after leaving the file, and its result too', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const big = randomBytes(5 * 1024 * 1024)
  await writeFile(join(dir, 'big.bin'), big)
  const list = await openFolder(page, dir)
  const bar = page.getByRole('group', { name: 'Download', exact: true })

  // Leave the file while its download runs: Cancel is still there, and works.
  let release = await holdChunks(page)
  await list.getByRole('link', { name: /big\.bin/ }).click()
  await page.getByRole('region', { name: 'File big.bin' }).getByRole('button', { name: 'Download' }).click()
  await expect(bar.getByRole('button', { name: 'Cancel' })).toBeVisible()
  await list.getByRole('link', { name: /^sub/ }).click()
  await expect(list.getByRole('link', { name: /inner\.txt/ })).toBeVisible()
  await expect(page.getByRole('region', { name: 'File big.bin' })).toHaveCount(0)
  await expect(bar).toContainText('big.bin')
  await bar.getByRole('button', { name: 'Cancel' }).click()
  await expect(bar).toContainText('Download of big.bin cancelled.')
  release()
  await page.unroute('**/api/files/download/chunk*')

  // Started from the row, finished while another folder is shown: it says so there.
  await bar.getByRole('button', { name: 'Close' }).click()
  await expect(bar).toHaveCount(0)
  await page.goBack()
  await expect(list.getByRole('link', { name: /big\.bin/ })).toBeVisible()
  release = await holdChunks(page)
  const saved = page.waitForEvent('download')
  await list.getByRole('button', { name: 'Download big.bin' }).click()
  await expect(bar.getByRole('button', { name: 'Cancel' })).toBeVisible()
  await expect(list.getByRole('button', { name: 'Download notes.txt' })).toBeDisabled()
  await list.getByRole('link', { name: /^sub/ }).click()
  await expect(list.getByRole('link', { name: /inner\.txt/ })).toBeVisible()
  release()
  const d = await saved
  expect(createHash('sha256').update(await readFile((await d.path())!)).digest('hex')).toBe(createHash('sha256').update(big).digest('hex'))
  await expect(bar).toContainText('Downloaded big.bin.')
})

test("the session's files panel opens its folder on the Files page in a new tab, and warns about sensitive folders on top", async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json() as { session_id: string }
  const id = created.session_id
  const { path: root } = await (await page.request.get(`/api/sessions/${id}/workdir`)).json() as { path: string }
  await mkdir(join(root, '.ssh'), { recursive: true })
  await writeFile(join(root, '.ssh', 'config'), 'Host x\n')
  await writeFile(join(root, 'README.md'), '# Read me\n')
  await page.goto(`/sessions/${id}`)
  await page.getByRole('button', { name: 'Files', exact: true }).click()
  const panel = page.getByRole('complementary', { name: "Files in this session's working copy" })
  const open = panel.getByRole('link', { name: 'Open in Files' })
  await expect(open).toHaveAttribute('href', hrefOf(root))
  await expect(open).toHaveAttribute('target', '_blank')

  await panel.getByRole('button', { name: /\.ssh/ }).click()
  await expect(open).toHaveAttribute('href', hrefOf(join(root, '.ssh')))
  const warning = panel.locator('.files-warning')
  await expect(warning).toHaveText('This directory contains sensitive files')
  const table = panel.getByRole('table')
  expect(await warning.evaluate((w, t) => Boolean(w.compareDocumentPosition(t!) & Node.DOCUMENT_POSITION_FOLLOWING), await table.elementHandle())).toBe(true)

  const opened = page.context().waitForEvent('page')
  await open.click()
  const tab = await opened
  await tab.waitForLoadState()
  await expect(tab.getByRole('region', { name: 'Folder' }).getByRole('link', { name: /config/ })).toBeVisible({ timeout: 15_000 })
  await expect(page).toHaveURL(new RegExp(`/sessions/${id}`))
})

test('a reply that links a file by its host path opens the file on the Files page', async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json() as { session_id: string }
  const id = created.session_id
  const { path: root } = await (await page.request.get(`/api/sessions/${id}/workdir`)).json() as { path: string }
  await mkdir(root, { recursive: true })
  await writeFile(join(root, 'notes.txt'), 'a note from the transcript\n')
  const bare = join(root, 'notes.txt')
  expect((await page.request.post(`/api/sessions/${id}/send`, { data: { message: `look at [the notes](${bare})` } })).ok()).toBe(true)

  await page.goto(`/sessions/${id}`)
  const link = page.getByRole('region', { name: 'Messages' }).getByRole('link', { name: 'the notes' }).first()
  await expect(link).toBeVisible({ timeout: 15_000 })
  // The reply wrote the path itself; the app turns it into the Files page's address.
  expect(new URL((await link.getAttribute('href'))!, page.url()).searchParams.get('path')).toBe(bare)

  const opened = page.context().waitForEvent('page')
  await link.click()
  const tab = await opened
  await tab.waitForLoadState()
  await expect(tab.getByRole('region', { name: 'File notes.txt' })).toBeVisible({ timeout: 15_000 })
  await expect(tab.getByLabel('Text of notes.txt')).toContainText('a note from the transcript')
})
