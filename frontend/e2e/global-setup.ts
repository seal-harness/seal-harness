import { spawn } from 'node:child_process'
import { mkdir, mkdtemp, writeFile, rm } from 'node:fs/promises'
import { existsSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { startFakeOllama } from './fake-ollama'
import { startFakeOpenAI } from './fake-openai'

/**
 * Playwright globalSetup: boot a real `seal serve` Haskell gateway against
 * a temp SEAL_HOME, wait for `/api/health` to go 200, and expose the URL +
 * a teardown that stops it and removes the home.
 *
 * The frontend must already be built (`frontend/dist/` present); the
 * `test:e2e` npm script runs `npm run build` before `playwright test`, so
 * we don't rebuild here.
 */

const PORT = Number(process.env.SEAL_E2E_PORT ?? 18080)
const BASE_URL = process.env.SEAL_E2E_BASE_URL ?? `http://localhost:${PORT}`


// The workspace root (parent of `frontend/`). Resolve from the cwd at setup
// time — Playwright runs globalSetup with cwd = the config dir
// (`frontend/`), so `..` lands on the workspace root.
const WORKSPACE = process.env.SEAL_E2E_WORKSPACE ?? join(process.cwd(), '..')
const STATIC_DIR = join(WORKSPACE, 'frontend', 'dist')

const HEALTH_URL = `${BASE_URL}/api/health`
const HEALTH_TIMEOUT_MS = Number(process.env.SEAL_E2E_HEALTH_TIMEOUT ?? 60_000)

async function pollHealth(): Promise<void> {
  const deadline = Date.now() + HEALTH_TIMEOUT_MS
  let lastErr: unknown
  while (Date.now() < deadline) {
    try {
      const res = await fetch(HEALTH_URL)
      if (res.ok) return
      lastErr = new Error(`health ${res.status}`)
    } catch (e) {
      lastErr = e
    }
    await new Promise((r) => setTimeout(r, 500))
  }
  throw new Error(
    `seal serve did not become healthy within ${HEALTH_TIMEOUT_MS}ms at ${HEALTH_URL}: ${String(lastErr)}`,
  )
}

export default async function globalSetup(): Promise<() => Promise<void>> {
  // Sanity: the frontend must have been built.
  if (!existsSync(join(STATIC_DIR, 'index.html'))) {
    throw new Error(
      `frontend/dist/index.html not found at ${STATIC_DIR}. Run \`npm run build\` in frontend/ before \`playwright test\`.`,
    )
  }

  // A fresh, uniquely named SEAL_HOME per run, removed again by the teardown
  // returned below. The specs find it through SEAL_E2E_HOME.
  const SEAL_HOME = await mkdtemp(join(tmpdir(), 'seal-e2e-'))
  process.env.SEAL_E2E_HOME = SEAL_HOME

  // A scripted stand-in for Ollama, so turns run without a real model.
  const ollama = await startFakeOllama()
  // A scripted OpenAI-compatible server; the specs add it as a provider
  // themselves, through SEAL_E2E_OPENAI_URL (its address, ending in /v1).
  const openai = await startFakeOpenAI()
  process.env.SEAL_E2E_OPENAI_URL = openai.url
  await mkdir(join(SEAL_HOME, 'config'), { recursive: true })

  // The gateway's bind address is a security setting: it lives in
  // security.toml, not config.toml. Writing the old location would still work
  // (the first `serve` migrates it), but it would make every e2e run depend on
  // the migration and hide a regression in it.
  const securityToml = [
    '[gateway]',
    `port = ${PORT}`,
    'host = "127.0.0.1"',
    `static_dir = "${STATIC_DIR}"`,
    `allowed_origins = ["http://localhost:${PORT}"]`,
    '',
  ].join('\n')
  await writeFile(join(SEAL_HOME, 'security.toml'), securityToml, { mode: 0o600 })

  // Point the Ollama provider at the stand-in instead of a real local Ollama.
  await writeFile(
    join(SEAL_HOME, 'config', 'config.toml'),
    `[providers.ollama]\nbase_url = "${ollama.url}"\n`,
  )

  // A prebuilt binary when SEAL_BIN names one (CI passes the one it just
  // built), run in the temp home so its log stays out of the repo. Otherwise
  // `nix develop --command cabal run seal -- serve`; the `--` after `seal`
  // separates cabal's run-target args from the program's own args.
  const bin = process.env.SEAL_BIN
  const child = spawn(
    bin ?? 'nix',
    bin ? ['serve'] : ['develop', '--command', 'cabal', 'run', 'seal', '--', 'serve'],
    {
      cwd: bin ? SEAL_HOME : WORKSPACE,
      env: { ...process.env, SEAL_HOME },
      stdio: 'pipe',
      detached: true, // create a new process group so teardown can kill the tree
    },
  )

  // Surface stderr lines for debugging (visible in the Playwright output
  // when globalSetup throws).
  child.stderr?.on('data', (d: Buffer) => {
    process.stderr.write(`[seal serve] ${d.toString()}`)
  })
  // Read stdout too. The gateway prints a line to stdout on every transcript
  // read; once an unread pipe fills, its next write blocks, and every request
  // that prints (each transcript read) hangs with it.
  child.stdout?.on('data', (d: Buffer) => {
    process.stderr.write(`[seal serve] ${d.toString()}`)
  })
  child.on('error', (e) => {
    throw new Error(`failed to spawn seal serve: ${e.message}`)
  })


  // Expose the base URL to the tests via an env var (Playwright picks up
  // env vars set in globalSetup for the test workers).
  process.env.SEAL_E2E_BASE_URL = BASE_URL

  // Stop the gateway's process group (cabal run starts seal as a child),
  // then remove the home with everything the run wrote.
  const teardown = async (): Promise<void> => {
    try { process.kill(-child.pid!, 'SIGTERM') } catch {}
    await new Promise((r) => setTimeout(r, 800))
    try { process.kill(-child.pid!, 'SIGKILL') } catch {}
    await rm(SEAL_HOME, { recursive: true, force: true })
    ollama.server.close()
    await openai.close()
  }

  try {
    await pollHealth()
  } catch (e) {
    await teardown()
    throw e
  }
  return teardown
}
