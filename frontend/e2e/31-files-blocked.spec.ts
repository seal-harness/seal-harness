import { mkdir, mkdtemp, symlink, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { Page } from '@playwright/test'
import { test, expect } from './fixtures'

/** A folder of its own under the gateway's home, with a key folder and a link into it. */
async function fixture(home: string): Promise<string> {
  const dir = await mkdtemp(join(home, 'blocked-'))
  await mkdir(join(dir, '.ssh'))
  await writeFile(join(dir, '.ssh', 'id_test'), 'k\n')
  await symlink(join(dir, '.ssh'), join(dir, 'keysdir'))
  await writeFile(join(dir, 'notes.txt'), 'first line\n')
  return dir
}

const filesUrl = (path: string) => `/files?ui=new&path=${encodeURIComponent(path)}`
const BLOCKED = "Seal doesn't show this location."

async function openFolder(page: Page, dir: string) {
  await page.goto(filesUrl(dir))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('link', { name: /notes\.txt/ })).toBeVisible({ timeout: 15_000 })
  return list
}

/** The gateway answers as usual; only the size it reports is made large, so the size question is asked. */
async function largeManifests(page: Page) {
  await page.route('**/api/files/download/manifest*', async (route) => {
    const res = await route.fetch()
    const body = await res.json() as Record<string, unknown>
    await route.fulfill({ response: res, json: { ...body, size: 3_200_000_000, chunkCount: 763 } })
  })
}

test('a blocked folder, a link into it and a file in it are refused with the worded message, and nothing of them is shown', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  const list = page.getByRole('region', { name: 'Folder' })
  for (const path of [join(dir, 'keysdir'), join(dir, '.ssh')]) {
    await page.goto(filesUrl(path))
    await expect(list.getByRole('alert')).toContainText(BLOCKED, { timeout: 15_000 })
    await expect(page.getByText('id_test')).toHaveCount(0)
  }
  const answers: number[] = []
  page.on('response', (r) => { if (r.url().includes('/api/files/content')) answers.push(r.status()) })
  await page.goto(filesUrl(join(dir, '.ssh', 'id_test')))
  await expect(page.getByText(BLOCKED).first()).toBeVisible({ timeout: 15_000 })
  await expect(page.getByLabel('Text of id_test')).toHaveCount(0)
  for (const s of answers) expect(s).toBe(403)
  // The page tidies `..` away itself; asked straight, the gateway refuses it too.
  for (const route of ['/api/files', '/api/files/content', '/api/files/download']) {
    for (const path of [`${dir}/notes.txt/../.ssh/id_test`, `${dir}/keysdir/id_test`]) {
      const r = await page.request.get(`${route}?path=${encodeURIComponent(route === '/api/files' ? path.replace(/\/id_test$/, '') : path)}`)
      expect(r.status()).toBe(403)
      expect(await r.json()).toMatchObject({ error: 'blocked_path' })
    }
  }
})

test("the session's files panel words a refusal and a gateway failure, never the gateway's own text", async ({ page }) => {
  const created = await (await page.request.post('/api/sessions/new', { data: {} })).json() as { session_id: string }
  const id = created.session_id
  const { path: root } = await (await page.request.get(`/api/sessions/${id}/workdir`)).json() as { path: string }
  await mkdir(join(root, 'keys'), { recursive: true })
  await writeFile(join(root, 'README.md'), '# Read me\n')
  // Stand-ins for what a remote machine can answer: a refused folder, and an
  // SSH failure whose text names a key file.
  await page.route('**/api/files?path=*', async (route) => {
    if (new URL(route.request().url()).searchParams.get('path') === join(root, 'keys')) {
      await route.fulfill({ status: 403, json: { error: 'blocked_path' } })
    } else await route.continue()
  })
  await page.route('**/api/files/content?*', (route) =>
    route.fulfill({ status: 500, json: { error: 'exec error: Host key verification failed (/home/u/.ssh/known_hosts)' } }))
  await page.goto(`/sessions/${id}?ui=new`)
  await page.getByRole('button', { name: 'Files', exact: true }).click()
  const panel = page.getByRole('complementary', { name: "Files in this session's working copy" })
  await panel.getByRole('button', { name: /README\.md/ }).click()
  await expect(panel.getByRole('alert')).toHaveText("Could not show this file: Seal couldn't read this (server error 500).")
  await panel.getByRole('button', { name: /keys/ }).click()
  await expect(panel.getByRole('alert')).toHaveText(`Could not list this folder: ${BLOCKED}`)
  await expect(panel).not.toContainText('known_hosts')
})

test('after Escape on the size question the focus is back on the Download that asked, in the file header and in a row', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  await largeManifests(page)
  const list = await openFolder(page, dir)
  const ask = page.getByRole('dialog', { name: 'notes.txt is 3.0 GB. Download it all?' })

  const row = list.getByRole('button', { name: 'Download notes.txt' })
  await row.focus()
  await page.keyboard.press('Enter')
  await expect(ask).toBeVisible()
  await expect(ask.getByRole('button', { name: 'Cancel' })).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(ask).toHaveCount(0)
  await expect(row).toBeFocused()

  await list.getByRole('link', { name: /notes\.txt/ }).click()
  const header = page.getByRole('region', { name: 'File notes.txt' }).getByRole('button', { name: 'Download' })
  await header.focus()
  await page.keyboard.press('Enter')
  await expect(ask).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(ask).toHaveCount(0)
  await expect(header).toBeFocused()
})

test('the size question says why it asks and that a partial file is unusable for archives, installers or media, in one unit', async ({ page, gateway }) => {
  const dir = await fixture(gateway.home)
  await largeManifests(page)
  const list = await openFolder(page, dir)
  await list.getByRole('button', { name: 'Download notes.txt' }).click()
  const ask = page.getByRole('dialog', { name: 'notes.txt is 3.0 GB. Download it all?' })
  await expect(ask).toContainText('Files over 256.0 MB ask first.')
  await expect(ask).toContainText('Only the first 256.0 MB is saved, as notes.txt.256.0 MB-of-3.0 GB.partial. A partial file is unusable for archives, installers or media.')
  await expect(ask).not.toContainText('MiB')
  await ask.getByRole('button', { name: 'Cancel' }).click()
})
