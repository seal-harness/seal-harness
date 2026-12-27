// Fails unless the browsers the installed Playwright package expects are in
// the directory Playwright itself would look in.
import { existsSync, readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'

const require = createRequire(import.meta.url)
const packageDir = dirname(require.resolve('playwright-core/package.json'))

// The resolution Playwright's own registry does: 0 means the package's own
// .local-browsers, any other value is the directory, and unset is the
// platform's cache.
const env = process.env.PLAYWRIGHT_BROWSERS_PATH
const dir = env === '0' ? join(packageDir, '.local-browsers') : env || registryDirectory()

function registryDirectory() {
  if (process.platform === 'linux') {
    return join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'ms-playwright')
  }
  if (process.platform === 'darwin') {
    return join(homedir(), 'Library', 'Caches', 'ms-playwright')
  }
  console.error(`unsupported platform ${process.platform}; set PLAYWRIGHT_BROWSERS_PATH`)
  process.exit(1)
}

const manifest = join(packageDir, 'browsers.json')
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
if (ok) process.exit(0)

// A set variable wins over the cache, so npx install would land where this
// check does not look; only linux and darwin get this far.
if (env) {
  console.error(`PLAYWRIGHT_BROWSERS_PATH=${dir} is set, and the browsers are not in ${dir}.`)
  console.error("unset PLAYWRIGHT_BROWSERS_PATH to use Playwright's default cache, or install there:")
  console.error(`  PLAYWRIGHT_BROWSERS_PATH=${dir} npx playwright install chromium webkit`)
} else if (process.platform === 'linux') {
  console.error('run in frontend/ (WebKit needs system libraries; --with-deps uses sudo apt-get):')
  console.error('  npx playwright install --with-deps chromium webkit')
} else {
  console.error('run in frontend/:')
  console.error('  npx playwright install chromium webkit')
}
process.exit(1)
