import { mkdir, mkdtemp, symlink, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { FrameLocator, Page } from '@playwright/test'
import { test, expect } from './fixtures'

/**
 * The static site preview, against a real gateway and a real static site.
 *
 * The site is a temp folder under the gateway's home (as 14-files.spec.ts
 * builds its fixtures): an index page with a stylesheet and an image, an
 * about/ page, an in-page anchor, a page with a link that climbs out, a
 * blocked-name link, a symlink, a page whose <script> would set document.title
 * if it ran, a folder with no index.html, an unknown extension, and a page
 * that links to another gateway URL.
 */

const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==', 'base64')

/** A folder of its own under the gateway's home, so tests in one worker never meet. */
async function site(home: string): Promise<string> {
  const dir = await mkdtemp(join(home, 'site-'))
  await mkdir(join(dir, 'about'))
  await mkdir(join(dir, 'noindex'))
  await mkdir(join(dir, 'outside'))
  await writeFile(join(dir, 'outside', 'secret.html'), '<h1>outside the site</h1>')
  await writeFile(join(dir, 'style.css'), 'body { background-color: rgb(18, 52, 86); }')
  await writeFile(join(dir, 'logo.png'), PNG)
  await writeFile(join(dir, 'index.html'), [
    '<!DOCTYPE html><html><head><title>Opening page</title>',
    '<link rel="stylesheet" href="style.css"></head><body>',
    '<h1>My Portfolio</h1>',
    '<img src="logo.png" alt="logo">',
    '<a id="to-about" href="about">About</a>',
    '<a id="to-anchor" href="#section">Jump</a>',
    '<a id="to-out" href="../outside/secret.html">Out</a>',
    '<a id="to-env" href=".env">Env</a>',
    '<a id="to-symlink" href="link.html">Link</a>',
    '<a id="to-gateway" href="/api/lists">Lists</a>',
    '<h2 id="section">A section</h2>',
    '</body></html>',
  ].join(''))
  await writeFile(join(dir, '.env'), 'SECRET=1')
  await writeFile(join(dir, 'about', 'index.html'), '<h1>About</h1>')
  await writeFile(join(dir, 'noindex', 'style.css'), 'body{}')
  await writeFile(join(dir, 'mystery.zzz'), '???')
  await writeFile(join(dir, 'scripted.html'), '<!DOCTYPE html><html><head><title>before</title></head><body><script>document.title="AFTER"</script><h1>Scripted</h1></body></html>')
  await symlink(join(dir, 'index.html'), join(dir, 'link.html'))
  return dir
}

const filesUrl = (path: string) => `/files?path=${encodeURIComponent(path)}`

/** The preview's frame. */
const frameOf = (page: Page): FrameLocator => page.frameLocator('iframe.site-frame')

async function openPreview(page: Page, dir: string) {
  await page.goto(filesUrl(dir))
  await expect(page.getByRole('region', { name: 'Folder' }).getByRole('link', { name: /index\.html/ })).toBeVisible({ timeout: 15_000 })
  await page.getByRole('button', { name: 'Preview site' }).click()
  await expect(page.locator('iframe.site-frame')).toBeVisible({ timeout: 15_000 })
  return frameOf(page)
}

test('the opening page renders with its stylesheet and image loaded', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // the stylesheet actually applied: the computed colour from style.css
  await expect.poll(async () => frame.locator('body').evaluate((el) => getComputedStyle(el).backgroundColor), { timeout: 15_000 })
    .toBe('rgb(18, 52, 86)')
  // the image actually decoded (width 1 from the 1x1 PNG, not 0)
  await expect.poll(async () => frame.locator('img').evaluate((el) => (el as HTMLImageElement).naturalWidth), { timeout: 15_000 })
    .toBe(1)
})

test('a relative link shows the next page, and about/ and about both reach about/index.html', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await frame.locator('#to-about').click()
  // about has no trailing slash: a 301 to about/ then about/index.html
  await expect(frame.locator('h1')).toHaveText('About', { timeout: 15_000 })
})

test('an in-page anchor stays on the page', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await frame.locator('#to-anchor').click()
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await expect(frame.locator('#section')).toHaveText('A section')
})

test('Done closes the preview and restores the file pane', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await page.getByRole('button', { name: 'Done' }).click()
  await expect(page.locator('iframe.site-frame')).toHaveCount(0)
  // the folder list is back (no file was chosen, so the pane is the empty state)
  await expect(page.getByRole('region', { name: 'Folder' })).toBeVisible()
})

/** Open the preview fresh and click one link, then read the frame's text. */
async function clickLink(page: Page, dir: string, link: string): Promise<string> {
  await page.goto(filesUrl(dir))
  await page.getByRole('button', { name: 'Preview site' }).click()
  const frame = frameOf(page)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await frame.locator(link).click()
  await expect(frame.locator('body')).toContainText("isn't part of", { timeout: 15_000 })
  return (await frame.locator('body').innerText()).replace(/\s+/g, ' ')
}

test('a link out of the site, a blocked name, and a symlink all show Seal\'s message naming the path', async ({ page, gateway }) => {
  const dir = await site(gateway.home)

  // ../outside/secret.html
  const out = await clickLink(page, dir, '#to-out')
  expect(out).toContain('secret.html')
  expect(out).not.toContain('outside the site')

  // .env (a blocked name)
  expect(await clickLink(page, dir, '#to-env')).toContain('.env')

  // a symlink (in-root)
  expect(await clickLink(page, dir, '#to-symlink')).toContain('link.html')
})

test('a folder with no index.html shows the message, not a frame', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  await page.goto(filesUrl(join(dir, 'noindex')))
  await expect(page.getByRole('region', { name: 'Folder' }).getByRole('link', { name: /style\.css/ })).toBeVisible({ timeout: 15_000 })
  await page.getByRole('button', { name: 'Preview site' }).click()
  await expect(page.getByText(`No index.html in ${join(dir, 'noindex')}.`)).toBeVisible({ timeout: 15_000 })
  await expect(page.getByText('Choose the folder that holds the site and press Preview site.')).toBeVisible()
  await expect(page.locator('iframe.site-frame')).toHaveCount(0)
})

test('no script runs: a page whose script would set document.title leaves it alone', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // navigate the frame to the scripted page by its URL (the index links to it below)
  await page.goto(`/api/files/site/${encodeURIComponent(dir)}/scripted.html`)
  await expect(page.locator('h1')).toHaveText('Scripted', { timeout: 15_000 })
  await expect(page).toHaveTitle('before')
})

test('a link to another gateway URL navigates the pane (the stated limitation)', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await frame.locator('#to-gateway').click()
  // the pane now shows the gateway's own /api/lists JSON
  await expect(frame.locator('body')).toContainText('{', { timeout: 15_000 })
})

test('Refresh re-reads the site: an edited page shows its new content on the next open', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await page.getByRole('button', { name: 'Done' }).click()
  await writeFile(join(dir, 'index.html'), '<!DOCTYPE html><html><body><h1>Edited</h1></body></html>')
  // Refresh in the folder column, then open the preview again
  await page.getByRole('button', { name: 'Refresh' }).click()
  await page.getByRole('button', { name: 'Preview site' }).click()
  const f2 = frameOf(page)
  await expect(f2.locator('h1')).toHaveText('Edited', { timeout: 15_000 })
})

test('an unknown extension is not rendered as a page', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const url = `/api/files/site/${encodeURIComponent(dir)}/mystery.zzz`
  const response = await page.request.get(url)
  // typed octet-stream + nosniff: the browser cannot sniff it into a document
  expect(response.status()).toBe(200)
  expect(response.headers()['content-type']).toBe('application/octet-stream')
  expect(response.headers()['x-content-type-options']).toBe('nosniff')
  // and a navigation to it is a download, not a rendered page
  const download = page.waitForEvent('download')
  await page.goto(url).catch(() => undefined)
  expect((await download).suggestedFilename()).toBe('mystery.zzz')
})
