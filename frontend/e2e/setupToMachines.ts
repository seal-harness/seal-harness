import { expect, type Page } from '@playwright/test'

/**
 * From the repository step's "Not now" on to the completion page: the wizard's
 * last optional step is the machine step, so one more "Not now" is needed.
 *
 * Use after a click that landed on the repository step's Not now (or any way of
 * leaving the repository step), whenever a spec only wants to get to the
 * completion page.
 */
export async function skipMachineStep(page: Page): Promise<void> {
  await expect(page.getByRole('heading', { level: 1, name: 'Add a machine' })).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Not now' }).click()
}
