import { test, expect } from './fixtures'

test('the browser tab shows the Seal logo', async ({ page, request }) => {
  await page.goto('/?ui=new')
  const href = await page.locator('link[rel="icon"]').getAttribute('href')
  expect(href).toMatch(/logo-light.*\.svg$/)
  const icon = await request.get(href!)
  expect(icon.status()).toBe(200)
  expect(icon.headers()['content-type']).toContain('image/svg+xml')
})
