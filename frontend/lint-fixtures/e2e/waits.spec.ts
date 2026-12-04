import { test } from '@playwright/test'

test('waits', async ({ page }) => {
  await page.waitForTimeout(200) // expect: no-fixed-wait
  await new Promise((r) => setTimeout(r, 500)) // expect: no-fixed-wait
  await page.getByRole('button').waitFor()
})
