import { expect, type Locator, type Page } from '@playwright/test'

/**
 * Switches the session page's transcript to Everything.
 *
 * Readable is the default, and it keeps only what people wrote and how each
 * turn ended — no step rows, no preambles, no thinking on replies that have
 * prose. A spec that asserts any of those must ask for Everything first.
 *
 * In Everything a steps row and a preamble are already **open**, so a spec must
 * also drop "assert collapsed, then click to expand": the click would close it.
 */
export async function showEverything(page: Page): Promise<void> {
  const group = page.getByRole('group', { name: 'How much of the session to show' })
  await group.getByRole('button', { name: 'Everything' }).click()
  await expect(group.getByRole('button', { name: 'Everything' })).toHaveAttribute('aria-pressed', 'true')
}

/** The transcript of the session page. */
export const transcriptIn = (page: Page): Locator => page.locator('section.transcript')
