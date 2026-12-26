import { execFileSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import { join } from 'node:path'

/**
 * Playwright globalSetup: make sure there is a built app and one gateway
 * binary for all workers. Each worker then starts its own gateway from it
 * (fixtures.ts). SEAL_BIN names a prebuilt binary (CI passes the one it just
 * built); otherwise `cabal build exe:seal` runs once here and its path comes
 * from `cabal list-bin`, so no worker compiles or goes through `cabal run`.
 *
 * The frontend must already be built (`frontend/dist/`); the `test:e2e` npm
 * script runs `npm run build` before `playwright test`.
 */
export default function globalSetup(): void {
  // Playwright runs globalSetup with cwd = the config dir (`frontend/`).
  const workspace = process.env.SEAL_E2E_WORKSPACE ?? join(process.cwd(), '..')
  const index = join(workspace, 'frontend', 'dist', 'index.html')
  if (!existsSync(index)) {
    throw new Error(`${index} not found. Run \`npm run build\` in frontend/ before \`playwright test\`.`)
  }
  if (process.env.SEAL_BIN) {
    if (!existsSync(process.env.SEAL_BIN)) throw new Error(`SEAL_BIN=${process.env.SEAL_BIN} does not exist`)
    return
  }
  // Inside the Nix shell cabal is on PATH; outside, go through it.
  const cabal = (args: string[], output: 'pipe' | 'inherit') => execFileSync(
    process.env.IN_NIX_SHELL ? 'cabal' : 'nix',
    process.env.IN_NIX_SHELL ? args : ['develop', '--command', 'cabal', ...args],
    { cwd: workspace, encoding: 'utf8', stdio: ['ignore', output, 'inherit'] },
  )
  cabal(['build', 'exe:seal'], 'inherit')
  const bin = (cabal(['list-bin', 'exe:seal'], 'pipe') ?? '').trim().split('\n').pop() ?? ''
  if (!existsSync(bin)) throw new Error(`cabal list-bin exe:seal named ${bin || 'nothing'}, which does not exist`)
  // Workers inherit the environment globalSetup leaves behind.
  process.env.SEAL_BIN = bin
}
