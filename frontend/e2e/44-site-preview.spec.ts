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
  // #section sits well below the fold, so an anchor that does nothing is
  // distinguishable from one that scrolls: the check is the scroll position.
  const spacer = '<p style="height: 2000px">filler</p>'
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
    '<a id="to-scripted" href="scripted.html">Scripted</a>',
    spacer,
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

test('a relative link shows about/index.html, and about/ (with the slash) does too', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  // about has no trailing slash: a 301 to about/ then about/index.html
  await frame.locator('#to-about').click()
  await expect(frame.locator('h1')).toHaveText('About', { timeout: 15_000 })
  // and the slash form directly: a 200 serving about/index.html
  await page.locator('iframe.site-frame').evaluate((el, url) => { (el as HTMLIFrameElement).src = url }, `/api/files/site/${encodeURIComponent(dir)}/about/`)
  await expect(frame.locator('h1')).toHaveText('About', { timeout: 15_000 })
})

test('an in-page anchor stays on the page and scrolls to the section', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // the #section heading is 2000px down: before the click the frame is at the top
  const scrollY = () => frame.locator('body').evaluate(() => window.scrollY)
  expect(await scrollY()).toBe(0)
  await frame.locator('#to-anchor').click()
  // an anchor that does nothing leaves scrollY at 0 — so this fails on a no-op
  await expect.poll(scrollY, { timeout: 15_000 }).toBeGreaterThan(500)
  await expect(frame.locator('#section')).toHaveText('A section')
  await expect(frame.locator('h1')).toHaveText('My Portfolio')
})

test('Done closes the preview and restores the file pane', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  // open on a FILE, so "restores the pane" means that file comes back
  await page.goto(filesUrl(join(dir, 'index.html')))
  await expect(page.getByRole('region', { name: 'File index.html' })).toBeVisible({ timeout: 15_000 })
  await page.getByRole('button', { name: 'Preview site' }).click()
  const frame = frameOf(page)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // the preview took the pane: the file view is gone
  await expect(page.getByRole('region', { name: 'File index.html' })).toHaveCount(0)
  await page.getByRole('button', { name: 'Done' }).click()
  await expect(page.locator('iframe.site-frame')).toHaveCount(0)
  // the file view is back — asserted by its own region, not the list's presence
  await expect(page.getByRole('region', { name: 'File index.html' })).toBeVisible({ timeout: 15_000 })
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

test('no script runs in the pane: the scripted page\'s script does not set its title', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // follow the link FROM the pane: the sandbox attribute on the iframe is what
  // must stop the script here (a top-level navigation would only prove the
  // response CSP's sandbox directive, which is the other half).
  await frame.locator('#to-scripted').click()
  await expect(frame.locator('h1')).toHaveText('Scripted', { timeout: 15_000 })
  // the script would set document.title = "AFTER" if it ran
  expect(await frame.locator('body').evaluate(() => document.title)).toBe('before')
})

test('the iframe sandbox still binds after the pane navigates to a gateway page with no CSP', async ({ page, gateway }) => {
  // The site's own pages carry the response CSP, so the attribute's job is
  // the document that has none: a gateway page reachable by a link. The
  // Swagger UI at /api/openapi is inline-script HTML with no CSP at all.
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  // navigate the pane to that page (as a link in a previewed page would)
  await page.locator('iframe.site-frame').evaluate((el, url) => { (el as HTMLIFrameElement).src = url }, '/api/openapi')
  // FIRST prove the pane is actually at the no-CSP page: Swagger UI's own
  // markup (#swagger-ui) has to be there before the script check means anything.
  const child = page.frameLocator('iframe.site-frame')
  await expect(child.locator('#swagger-ui')).toBeAttached({ timeout: 15_000 })
  // Now inject a script as an element (Playwright's evaluate bypasses CSP) and
  // read the flag: it is true only if the browsing context is not script-sandboxed.
  const ran = await child.locator('body').evaluate(() => {
    const w = window as unknown as { __sandboxBroke?: boolean; document: Document }
    const s = w.document.createElement('script')
    s.textContent = 'window.__sandboxBroke = true'
    w.document.body.appendChild(s)
    return w.__sandboxBroke === true
  })
  expect(ran).toBe(false)
})

test('a link to another gateway URL navigates the pane (the stated limitation)', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await frame.locator('#to-gateway').click()
  // the pane now shows the gateway's own /api/lists JSON
  await expect(frame.locator('body')).toContainText('{', { timeout: 15_000 })
})

test('the preview re-reads the site: an edited page shows its new content on the next open', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  const frame = await openPreview(page, dir)
  await expect(frame.locator('h1')).toHaveText('My Portfolio', { timeout: 15_000 })
  await page.getByRole('button', { name: 'Done' }).click()
  await writeFile(join(dir, 'index.html'), '<!DOCTYPE html><html><body><h1>Edited</h1></body></html>')
  await page.getByRole('button', { name: 'Preview site' }).click()
  const f2 = frameOf(page)
  await expect(f2.locator('h1')).toHaveText('Edited', { timeout: 15_000 })
})

test('Refresh in the folder column re-reads the folder from disk', async ({ page, gateway }) => {
  const dir = await site(gateway.home)
  await page.goto(filesUrl(dir))
  const list = page.getByRole('region', { name: 'Folder' })
  await expect(list.getByRole('link', { name: /index\.html/ })).toBeVisible({ timeout: 15_000 })
  // a new file appears on disk and no other event will tell the page
  await writeFile(join(dir, 'fresh.html'), '<h1>fresh</h1>')
  await expect(list.getByRole('link', { name: /fresh\.html/ })).toHaveCount(0)
  await page.getByRole('button', { name: 'Refresh' }).click()
  await expect(list.getByRole('link', { name: /fresh\.html/ })).toBeVisible({ timeout: 15_000 })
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
