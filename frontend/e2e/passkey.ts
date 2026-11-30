import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import type { Page } from '@playwright/test'

/** The run's gateway home, created by global-setup. */
function sealHome(): string {
  const home = process.env.SEAL_E2E_HOME
  if (!home) throw new Error('SEAL_E2E_HOME is not set; run through playwright test')
  return home
}

/** Where the signed-in browser state is kept for the specs after setup. */
export const authState = (): string => join(sealHome(), 'auth.json')

/** The enrollment token the gateway wrote at start-up. */
export async function enrollmentToken(): Promise<string> {
  return (await readFile(join(sealHome(), 'state', 'enrollment-token'), 'utf8')).trim()
}

/**
 * Give the page a virtual passkey device (Chromium only), which answers
 * every create and get request without a person present.
 */
export async function addVirtualPasskey(page: Page): Promise<void> {
  const cdp = await page.context().newCDPSession(page)
  await cdp.send('WebAuthn.enable')
  await cdp.send('WebAuthn.addVirtualAuthenticator', {
    options: {
      protocol: 'ctap2',
      transport: 'internal',
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  })
}
