import { spawn, spawnSync, type ChildProcess } from 'node:child_process'
import { createWriteStream, existsSync } from 'node:fs'
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { expect } from '@playwright/test'

/**
 * A `seal serve` gateway of a spec's own, on its own port and temporary
 * home, that the spec can stop, kill and start again (the shared gateway
 * from global-setup must stay up for the other specs).
 *
 * The binary is SEAL_BIN when set (CI passes the one it built), otherwise
 * the one `cabal list-bin` names; it is built beforehand with
 * `cabal build exe:seal`. Started directly, not through `cabal run`, so a
 * restart takes a moment, not a build check.
 */

const WORKSPACE = process.env.SEAL_E2E_WORKSPACE ?? join(process.cwd(), '..')
const STATIC_DIR = join(WORKSPACE, 'frontend', 'dist')

let resolvedBin: string | null = null

/** The seal binary to run. */
export function sealBin(): string {
  if (process.env.SEAL_BIN) return process.env.SEAL_BIN
  if (resolvedBin) return resolvedBin
  const direct = spawnSync('cabal', ['list-bin', 'exe:seal'], { cwd: WORKSPACE, encoding: 'utf8' })
  const out = direct.status === 0
    ? direct
    : spawnSync('nix', ['develop', '--command', 'cabal', 'list-bin', 'exe:seal'], { cwd: WORKSPACE, encoding: 'utf8' })
  const path = out.stdout?.trim().split('\n').pop() ?? ''
  if (out.status !== 0 || !existsSync(path)) {
    throw new Error(`no seal binary: set SEAL_BIN or run \`cabal build exe:seal\` first (${out.stderr ?? ''})`)
  }
  resolvedBin = path
  return path
}

/**
 * A port nothing listens on, from the system: a fixed one would clash with
 * another run's gateways, and the spec keeps it across its restarts.
 */
export function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const server = createServer()
    server.once('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const address = server.address()
      const port = typeof address === 'object' && address !== null ? address.port : 0
      server.close(() => (port ? resolve(port) : reject(new Error('no free port'))))
    })
  })
}

export type OwnGateway = {
  url: string
  port: number
  home: string
  /** Starts the gateway and waits until it answers. */
  start(): Promise<void>
  /** Stops it the way a person would (SIGTERM) and waits until it is gone. */
  stop(): Promise<void>
  /** Kills it at once (SIGKILL), as a crash or power loss would, and waits until it is gone. */
  kill(): Promise<void>
  running(): boolean
  /** Stops it and removes its home. */
  dispose(): Promise<void>
}

/**
 * A gateway on `port` with a fresh home. `access: 'passkey'` protects it with
 * passkeys (the default for a new home); `'none'` turns protection off, so a
 * restart keeps every browser signed in. `ollama` is the Ollama stand-in's address.
 */
export async function ownGateway(port: number, opts: { access: 'passkey' | 'none'; ollama: string }): Promise<OwnGateway> {
  const home = await mkdtemp(join(tmpdir(), 'seal-e2e-own-'))
  const url = `http://localhost:${port}`
  await mkdir(join(home, 'config'), { recursive: true })
  await writeFile(join(home, 'security.toml'), [
    '[gateway]',
    `port = ${port}`,
    'host = "127.0.0.1"',
    `static_dir = "${STATIC_DIR}"`,
    `allowed_origins = ["${url}"]`,
    '',
    ...(opts.access === 'none' ? ['[access_control]', 'mode = "none"', ''] : []),
  ].join('\n'), { mode: 0o600 })
  await writeFile(join(home, 'config', 'config.toml'), `[providers.ollama]\nbase_url = "${opts.ollama}"\n`)
  const bin = sealBin()
  const log = createWriteStream(join(home, 'gateway.log'), { flags: 'a' })

  let child: ChildProcess | null = null
  let exited = true

  const healthy = async () => {
    await expect.poll(async () => {
      if (exited) return 'exited'
      try { return (await fetch(`${url}/api/health`)).ok ? 'up' : 'down' } catch { return 'down' }
    }, { message: `the gateway on ${url} should start (log: ${join(home, 'gateway.log')})`, timeout: 60_000, intervals: [100, 250, 500] }).toBe('up')
  }

  const gone = async (signal: NodeJS.Signals) => {
    if (!child || exited) return
    try { process.kill(-child.pid!, signal) } catch { /* already gone */ }
    await expect.poll(() => exited, { message: `the gateway on ${url} should end on ${signal}`, timeout: 20_000 }).toBe(true)
    // Nothing may answer on the port any more.
    await expect.poll(async () => { try { await fetch(`${url}/api/health`); return 'answers' } catch { return 'closed' } }).toBe('closed')
  }

  const gw: OwnGateway = {
    url, port, home,
    async start() {
      if (!exited) return
      exited = false
      log.write(`\n--- start ${new Date().toISOString()} ---\n`)
      const c = spawn(bin, ['serve'], { cwd: home, env: { ...process.env, SEAL_HOME: home }, stdio: 'pipe', detached: true })
      child = c
      // Both pipes are read: an unread pipe that fills blocks the gateway.
      c.stdout?.on('data', (d: Buffer) => log.write(d))
      c.stderr?.on('data', (d: Buffer) => log.write(d))
      c.on('exit', () => { exited = true })
      c.on('error', (e) => { log.write(`spawn failed: ${e.message}\n`); exited = true })
      await healthy()
    },
    stop: () => gone('SIGTERM'),
    kill: () => gone('SIGKILL'),
    running: () => !exited,
    async dispose() {
      await gone('SIGKILL').catch(() => {})
      log.end()
      await rm(home, { recursive: true, force: true })
    },
  }
  return gw
}
