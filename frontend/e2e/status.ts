import { expect, type Page } from '@playwright/test'

/**
 * The top bar's status, read as words. Once the server's summary is known the
 * status is one icon, so its words are its label and tooltip; while live
 * updates are down, or before the summary is known, the connection state is
 * drawn in words instead. Reading it here means a spec asks what the status
 * says without caring which of the two is showing — and an assertion cannot
 * pass just because an icon has no text.
 */
export async function statusWord(page: Page): Promise<string> {
  const el = page.locator('.topbar .health')
  const named = /^Status: (.*)$/.exec((await el.getAttribute('aria-label')) ?? '')
  if (named) return named[1] ?? ''
  return ((await el.textContent()) ?? '').replace(/\s+/g, ' ').trim()
}

/** The status words once live updates arrive: the connection state, or the server's summary. */
export const STATUS_SETTLED = /^(Connected|All systems ready|Status unknown.*|Vault is locked|\d+ things? needs? attention)$/

/** Waits until the top bar's status reads `want`: a word of the connection state or of the summary. */
export async function expectStatus(page: Page, want: RegExp | string, timeout = 60_000): Promise<void> {
  const re = typeof want === 'string' ? new RegExp(`^${want.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`) : want
  await expect.poll(() => statusWord(page), { timeout }).toMatch(re)
}

/** Waits until the top bar says something other than that live updates are still connecting. */
export async function statusSettled(page: Page, timeout = 60_000): Promise<void> {
  await expect.poll(() => statusWord(page), { timeout }).not.toMatch(/^(Connecting|Reconnecting|Catching up)/)
}
