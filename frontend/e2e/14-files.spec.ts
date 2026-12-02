import { createHash, randomBytes } from 'node:crypto'
import { mkdir, mkdtemp, readFile, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** A 1×1 PNG. */
const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==', 'base64')

/** A folder of its own under the gateway's home, so tests in the same worker never meet. */
async function fixture(home: string): Promise<string> {
  const dir = await mkdtemp(join(home, 'browse-'))
  await mkdir(join(dir, 'sub'))
  await writeFile(join(dir, 'sub', 'inner.txt'), 'inside\n')
  await writeFile(join(dir, 'notes.txt'), 'first line\n<b>not bold</b>\n')
  await writeFile(join(dir, '.hidden'), 'secret-ish\n')
  await writeFile(join(dir, 'README.md'), '# Project title\n\nSome *words* here.\n')
  await writeFile(join(dir, 'data.json'), '{"name":"seal","list":[1,2]}')
  await writeFile(join(dir, 'pixel.png'), PNG)
  return dir
}

const filesUrl = (path: string) => `/files?ui=new&path=${encodeURIComponent(path)}`
/** The address the page shows for a path: always in the query. */
const addressOf = (path: string) => new RegExp(`/files\\?(?:ui=new&)?path=${encodeURIComponent(path).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`)

async function openFolder(page: Page, dir: string) {
  await page.goto(filesUrl(dir))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible({ timeout: 15_000 })
  return list
}

test('browse: folders first, hidden files on request, into a folder and back by the breadcrumb', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = await openFolder(page, dir)
  const rows = list.getByRole('link').filter({ hasText: /sub|notes|README|data|pixel|hidden/ })
  await expect(rows.first()).toContainText('sub')
  await expect(list.getByText('.hidden')).toHaveCount(0)
  await list.getByLabel('Show hidden').check()
  await expect(list.getByRole('link', { name: /\.hidden/ })).toBeVisible()

  await list.getByRole('link', { name: /^sub/ }).click()
  await expect(page).toHaveURL(addressOf(`${dir}/sub`))
  await expect(list.getByRole('link', { name: /inner\.txt/ })).toBeVisible()
  const base = dir.split('/').pop()!
  await list.getByRole('navigation', { name: 'Folder path' }).getByRole('link', { name: base }).click()
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible()

  // Back in the browser's history goes back into the folder.
  await page.goBack()
  await expect(list.getByRole('link', { name: /inner\.txt/ })).toBeVisible()
})

test('text is shown as written, and the address names the file so a reload shows it again', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = await openFolder(page, dir)
  await list.getByRole('link', { name: /notes\.txt/ }).click()
  const file = page.getByRole('region', { name: 'File notes.txt' })
  await expect(file.getByLabel('Text of notes.txt')).toHaveText('first line\n<b>not bold</b>\n')
  await expect(page).toHaveURL(addressOf(`${dir}/notes.txt`))
  await page.reload()
  await expect(page.getByRole('region', { name: 'File notes.txt' }).getByLabel('Text of notes.txt')).toContainText('<b>not bold</b>')
})

test('Markdown is shown as written, Rendered draws it with links as text; JSON is laid out', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  await writeFile(join(dir, 'README.md'), '# Project title\n\nSome *words* here, [docs](https://example.com/docs) and [a file](/api/x/../files/download?path=/etc/hosts).\n')
  const list = await openFolder(page, dir)
  await list.getByRole('link', { name: /README\.md/ }).click()
  const file = page.getByRole('region', { name: 'File README.md' })
  await expect(file.getByLabel('Text of README.md')).toContainText('# Project title')
  await expect(file.getByRole('heading', { name: 'Project title' })).toHaveCount(0)
  await file.getByRole('button', { name: 'Rendered' }).click()
  await expect(file.getByRole('heading', { name: 'Project title' })).toBeVisible()
  await expect(file.getByRole('link')).toHaveCount(0)
  await expect(file).toContainText('docs (https://example.com/docs)')
  // A link to the gateway's own routes isn't a link at all: it stays as written.
  await expect(file).toContainText('[a file](/api/x/../files/download?path=/etc/hosts)')

  await list.getByRole('link', { name: /data\.json/ }).click()
  await expect(page.getByLabel('Text of data.json')).toHaveText('{\n  "name": "seal",\n  "list": [\n    1,\n    2\n  ]\n}')
})

test('code is coloured by its language, its text unchanged; text of an unknown kind stays plain', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const sources = {
    'app.ts': 'const answer: number = 42 // the answer\n',
    'Main.hs': 'module Main where\n\nmain :: IO ()\nmain = putStrLn "hi"\n',
  }
  for (const [name, text] of Object.entries(sources)) await writeFile(join(dir, name), text)
  const list = await openFolder(page, dir)
  for (const [name, source] of Object.entries(sources)) {
    await list.getByRole('link', { name: new RegExp(name.replace('.', '\\.')) }).click()
    const text = page.getByRole('region', { name: `File ${name}` }).getByLabel(`Text of ${name}`)
    const keyword = text.locator('span[style*="--hl-token-keyword"]').first()
    await expect(keyword).toHaveText(/^(const|module)$/, { timeout: 15_000 })
    await expect(keyword).not.toHaveCSS('color', await text.evaluate((e) => getComputedStyle(e).color))
    await expect(text).toHaveText(source)
  }
  await list.getByRole('link', { name: /notes\.txt/ }).click()
  const plain = page.getByLabel('Text of notes.txt')
  await expect(plain).toHaveAttribute('data-language', 'text')
  await expect(plain.locator('span')).toHaveCount(0)
  await expect(plain).toHaveText('first line\n<b>not bold</b>\n')
})

test('an image is drawn, and opens large with no link to the file; its Download is checked', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = await openFolder(page, dir)
  await list.getByRole('link', { name: /pixel\.png/ }).click()
  const img = page.getByRole('region', { name: 'File pixel.png' }).getByRole('img', { name: 'pixel.png' })
  await expect(img).toBeVisible()
  await expect.poll(() => img.evaluate((el: HTMLImageElement) => el.complete && el.naturalWidth)).toBe(1)
  await page.getByRole('button', { name: 'Open pixel.png large' }).click()
  const viewer = page.getByRole('dialog', { name: 'pixel.png' })
  await expect(viewer).toBeVisible()
  // No link to the file at all: Download is the page's checked one.
  await expect(viewer.getByRole('link')).toHaveCount(0)
  const chunks: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/files/download/chunk')) chunks.push(r.url()) })
  const saved = page.waitForEvent('download')
  await viewer.getByRole('button', { name: 'Download pixel.png' }).click()
  expect(createHash('sha256').update(await readFile((await (await saved).path())!)).digest('hex')).toBe(createHash('sha256').update(PNG).digest('hex'))
  expect(chunks).toHaveLength(1)
  await viewer.getByRole('button', { name: 'Close' }).click()
  await expect(viewer).toHaveCount(0)
})

test('download fetches the file in checked chunks and saves it whole', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  // Over one 4 MiB chunk, so it takes two.
  const big = randomBytes(5 * 1024 * 1024)
  await writeFile(join(dir, 'big.bin'), big)
  const chunks: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/files/download/chunk')) chunks.push(r.url()) })
  const list = await openFolder(page, dir)
  await list.getByRole('link', { name: /big\.bin/ }).click()
  const file = page.getByRole('region', { name: 'File big.bin' })
  await expect(file.getByText("This file isn't text. Download it to open it.")).toBeVisible()
  const saved = page.waitForEvent('download')
  await file.getByRole('button', { name: 'Download' }).click()
  const d = await saved
  expect(d.suggestedFilename()).toBe('big.bin')
  const got = await readFile((await d.path())!)
  expect(createHash('sha256').update(got).digest('hex')).toBe(createHash('sha256').update(big).digest('hex'))
  expect(chunks).toHaveLength(2)
  await expect(page.getByRole('group', { name: 'Download', exact: true }).getByRole('status')).toHaveText('Downloaded big.bin.')
})

test('a file over the size limit asks first, and Cancel fetches nothing', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const chunks: string[] = []
  page.on('request', (r) => { if (r.url().includes('/api/files/download/chunk')) chunks.push(r.url()) })
  // The gateway is asked as usual; only the size it reports is made large.
  await page.route('**/api/files/download/manifest*', async (route) => {
    const res = await route.fetch()
    const body = await res.json() as Record<string, unknown>
    await route.fulfill({ response: res, json: { ...body, size: 3_200_000_000, chunkCount: 763 } })
  })
  const list = await openFolder(page, dir)
  await list.getByRole('link', { name: /notes\.txt/ }).click()
  await page.getByRole('region', { name: 'File notes.txt' }).getByRole('button', { name: 'Download' }).click()
  const ask = page.getByRole('dialog', { name: 'notes.txt is 3.0 GB. Download it all?' })
  await expect(ask).toBeVisible()
  await ask.getByRole('button', { name: 'Cancel' }).click()
  await expect(ask).toHaveCount(0)
  expect(chunks).toEqual([])
})

test('a folder that is not there says so and offers the home folder', async ({ page, gateway }) => {
  await page.goto(filesUrl(join(gateway.home, 'no-such-folder')))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('alert')).toContainText("This folder isn't there any more.")
  await list.getByRole('link', { name: 'Go to your home folder' }).click()
  await expect(page).toHaveURL(/\/files\?ui=new$|\/files$/)
  await expect(list.getByRole('navigation', { name: 'Folder path' })).toBeVisible()
})

test('a folder like .ssh is refused by address, worded, also after a reload; its path stays out of the request path', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const ssh = join(dir, '.ssh')
  await mkdir(ssh)
  await writeFile(join(ssh, 'config'), 'Host x\n')
  const paths: string[] = []
  page.on('request', (r) => { if (r.isNavigationRequest()) paths.push(new URL(r.url()).pathname) })
  await page.goto(filesUrl(ssh))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('alert')).toContainText("Seal doesn't show this location.", { timeout: 15_000 })
  await expect(list.getByRole('link', { name: /config/ })).toHaveCount(0)
  await page.reload()
  await expect(list.getByRole('alert')).toContainText("Seal doesn't show this location.", { timeout: 15_000 })
  await expect(page).toHaveURL(addressOf(ssh))
  expect(paths.length).toBeGreaterThan(1)
  for (const p of paths) expect(p).toBe('/files')
})

test('the folder tree: opened on a file it is open down to that file\'s folder, folders only; the list changes nothing in it; it opens and closes by hand', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  await mkdir(join(dir, 'sub', 'deeper'))
  await writeFile(join(dir, 'sub', 'deeper', 'deep.txt'), 'deep\n')
  await mkdir(join(dir, 'other', 'inside'), { recursive: true })
  await page.goto(filesUrl(`${dir}/sub/deeper/deep.txt`))
  await expect(page.getByRole('region', { name: 'File deep.txt' })).toBeVisible({ timeout: 15_000 })
  const list = page.getByRole('region', { name: 'Folder' })
  const tree = page.getByRole('navigation', { name: 'Folder tree' })
  // The rows are found by their path: the tree lists all of /tmp, and finding one of thousands of
  // rows by its accessible name takes the browser long enough to run out the time on a busy machine.
  const row = (path: string) => tree.locator(`a.files-tree-row[title="${path}"]`)
  const deeper = row(`${dir}/sub/deeper`)
  // Each folder down from / is listed after the one above it, through big folders like /tmp.
  for (const p of [gateway.home, dir, `${dir}/sub`]) await expect(row(p)).toHaveAttribute('aria-expanded', 'true', { timeout: 30_000 })
  await expect(deeper).toHaveAttribute('aria-current', 'true', { timeout: 30_000 })
  await expect(deeper).toHaveAccessibleName('deeper')
  await expect(deeper).toBeInViewport()
  // Folders only: deeper holds only a file, so it has nothing to open; no file of the fixture is in the tree.
  await expect(deeper).not.toHaveAttribute('aria-expanded')
  await expect(tree.locator(`a.files-tree-row[title^="${dir}/"]`)).toHaveCount(3)

  // Going elsewhere by the breadcrumb and the list opens and closes nothing in the tree.
  const opened = () => tree.locator('a.files-tree-row[aria-expanded="true"]').evaluateAll((els) => els.map((e) => e.getAttribute('title')))
  const before = await opened()
  await list.getByRole('navigation', { name: 'Folder path' }).getByRole('link', { name: dir.split('/').pop()! }).click()
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible()
  await expect(row(dir)).toHaveAttribute('aria-current', 'true')
  await list.getByRole('link', { name: /notes\.txt/ }).click()
  await expect(page.getByRole('region', { name: 'File notes.txt' })).toBeVisible()
  // Into a folder below one that is closed in the tree: it stays closed.
  await list.getByRole('link', { name: /^other/ }).click()
  await list.getByRole('link', { name: /^inside/ }).click()
  await expect(page).toHaveURL(addressOf(`${dir}/other/inside`))
  await expect(list.getByText('This folder is empty.')).toBeVisible()
  await expect(row(`${dir}/other`)).toHaveAttribute('aria-expanded', 'false')
  expect(await opened()).toEqual(before)

  // Closed by hand, sub stays closed while the list goes into it.
  const sub = row(`${dir}/sub`)
  await sub.click()
  await expect(page).toHaveURL(addressOf(`${dir}/sub`))
  await expect(sub).toHaveAttribute('aria-expanded', 'false')
  await expect(deeper).toHaveCount(0)
  await list.getByRole('link', { name: /^deeper/ }).click()
  await expect(page).toHaveURL(addressOf(`${dir}/sub/deeper`))
  await expect(list.getByRole('link', { name: /deep\.txt/ })).toBeVisible()
  await expect(sub).toHaveAttribute('aria-expanded', 'false')
  // Hidden names stay hidden in the tree too until Show hidden is on.
  await expect(row(`${dir}/.hidden`)).toHaveCount(0)

  // Opened again on an address, the tree opens down to it, even through a folder closed by hand;
  // the other folders are open or closed as they were left.
  await row(gateway.home).click()
  await expect(row(gateway.home)).toHaveAttribute('aria-expanded', 'false')
  await expect(row(dir)).toHaveCount(0)
  await page.goto(filesUrl(`${dir}/sub/deeper`))
  await expect(deeper).toHaveAttribute('aria-current', 'true', { timeout: 30_000 })
  await expect(sub).toHaveAttribute('aria-expanded', 'true')
  await page.goto(filesUrl(gateway.home))
  await expect(row(gateway.home)).toHaveAttribute('aria-expanded', 'true', { timeout: 30_000 })
  await expect(row(dir)).toHaveAttribute('aria-expanded', 'true', { timeout: 15_000 })
  await expect(sub).toHaveAttribute('aria-expanded', 'true', { timeout: 15_000 })
})

test('on a narrow window the folder tree opens from Folders and leads back to the list', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  await page.setViewportSize({ width: 600, height: 800 })
  const list = await openFolder(page, dir)
  const tree = page.getByRole('navigation', { name: 'Folder tree' })
  await expect(tree).toBeHidden()
  await list.getByRole('button', { name: 'Folders' }).click()
  await expect(tree).toBeVisible()
  await expect(list).toBeHidden()
  await tree.locator(`a.files-tree-row[title="${dir}"]`).click()
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible()
  await expect(tree).toBeHidden()
  await list.getByRole('link', { name: /notes\.txt/ }).click()
  await expect(page.getByRole('region', { name: 'File notes.txt' })).toBeVisible()
  await expect(list).toBeHidden()
})
