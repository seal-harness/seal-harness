// Fails unless the browsers in PLAYWRIGHT_BROWSERS_PATH are the builds the
// installed Playwright package expects.
import { existsSync, readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'

const dir = process.env.PLAYWRIGHT_BROWSERS_PATH
if (!dir) {
  console.error('PLAYWRIGHT_BROWSERS_PATH is not set; enter the Nix shell')
  process.exit(1)
}

const require = createRequire(import.meta.url)
const manifest = join(dirname(require.resolve('playwright-core/package.json')), 'browsers.json')
const { browsers } = JSON.parse(readFileSync(manifest, 'utf8'))

let ok = true
for (const name of ['chromium', 'chromium-headless-shell', 'webkit']) {
  const entry = browsers.find((b) => b.name === name)
  const folder = `${name.replaceAll('-', '_')}-${entry?.revision}`
  if (!entry || !existsSync(join(dir, folder))) {
    console.error(`missing ${folder} in ${dir}`)
    ok = false
  }
}
process.exit(ok ? 0 : 1)
