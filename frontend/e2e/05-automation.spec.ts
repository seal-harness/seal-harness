import { test, expect, type Page } from '@playwright/test'
import { authState } from './passkey'

test.use({ storageState: async ({}, use) => use(authState()) })

const automation = (page: Page) => page.getByRole('main', { name: 'Automation' })

test('the automation menu opens schedules and channels by their address', async ({ page }) => {
  await page.goto('/automation?ui=new')
  const menu = page.getByRole('navigation', { name: 'Automation' })
  await expect(menu.locator('[aria-current=page]')).toHaveText('Schedules')
  await menu.getByRole('link', { name: 'Channels' }).click()
  await expect(page).toHaveURL(/\/automation\/channels/)
  await expect(menu.locator('[aria-current=page]')).toHaveText('Channels')
  await page.goto('/cron?ui=new')
  await expect(page).toHaveURL(/\/automation\/schedules/)
  await expect(automation(page)).toBeVisible()
})
