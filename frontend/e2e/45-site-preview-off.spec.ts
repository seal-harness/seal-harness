import { mkdtemp, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { test, expect } from './fixtures'

/**
 * The site preview with the file explorer switched off (A3: the explorer's
 * gate is the preview's gate). Its own worker, because `fileExplorerEnabled`
 * is a worker fixture: the gateway is started with
 * `file_explorer_enabled = false`, and the control must not be offered.
 */

test.use({ fileExplorerEnabled: false })

test('the Preview site control is not offered, and the route refuses', async ({ page, gateway }) => {
  const dir = await mkdtemp(join(gateway.home, 'site-'))
  await writeFile(join(dir, 'index.html'), '<h1>My Portfolio</h1>')
  await page.goto(`/files?path=${encodeURIComponent(dir)}`)
  // the listing fails (403: file explorer disabled), so the control is absent
  await expect(page.getByText(/Files are switched off on this Seal/)).toBeVisible({ timeout: 15_000 })
  await expect(page.getByRole('button', { name: 'Preview site' })).toHaveCount(0)
  // and the route itself refuses
  const response = await page.request.get(`/api/files/site/${encodeURIComponent(dir)}/index.html`)
  expect(response.status()).toBe(403)
})
