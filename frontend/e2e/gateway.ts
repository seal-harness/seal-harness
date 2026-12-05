import { spawn } from 'node:child_process'
import { createWriteStream } from 'node:fs'
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises'
import { connect } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { startFakeGithub } from './fake-github'
import { startFakeOllama } from './fake-ollama'
import { startFakeOpenAI } from './fake-openai'

/**
 * One real `seal serve` gateway for one Playwright worker: its own port,
 * its own temporary SEAL_HOME, its own scripted Ollama stand-in and its own
 * OpenAI-compatible mock. The binary is SEAL_BIN (global-setup builds it
 * once when it isn't given).
 */
export type Gateway = {
  url: string
  port: number
  home: string
  /** The OpenAI mock's address, ending in /v1. */
  openaiUrl: string
  /** The folder of stand-ins first on the gateway's PATH (see `standInBin`). */
  standIns: string
  stop: () => Promise<void>
}

const START_TIMEOUT_MS = Number(process.env.SEAL_E2E_HEALTH_TIMEOUT ?? 60_000)

/** The gateway prints its address once it has its listener settings; it binds right after. */
const URL_LINE = /URL:\s+https?:\/\//

export async function startGateway(opts: { port: number; staticDir: string; log: string }): Promise<Gateway> {
  const bin = process.env.SEAL_BIN
  if (!bin) throw new Error('SEAL_BIN is not set; run through `playwright test`, whose global setup finds or builds it')
  const { port, staticDir } = opts
  // The real path, not the one through a symlink. On macOS `os.tmpdir()` is
  // `/var/folders/...`, and on some systems `/tmp` itself is a symlink
  // (`/tmp -> private/tmp`). The Files view's folder tree walks down from `/`
  // through REAL folders and deliberately never follows a symlink, so a home
  // reached through one can never appear in the tree — which is exactly what
  // the folder-tree journeys assert. Resolving here keeps the gateway home on a
  // path the tree can actually reach, on every OS.
  const home = await realpath(await mkdtemp(join(tmpdir(), 'seal-e2e-')))
  const ollama = await startFakeOllama()
  const openai = await startFakeOpenAI()
  // github.com, as far as this gateway can tell: its HTTPS goes through a
  // local proxy to a stand-in, signed by a throwaway authority it alone trusts.
  const github = await startFakeGithub()
  await mkdir(join(home, 'config'), { recursive: true })
  const bin2 = await standInBin()

  // The bind address is a security setting: it lives in security.toml, not
  // config.toml, so no run depends on the gateway migrating the old place.
  await writeFile(join(home, 'security.toml'), [
    '[gateway]',
    `port = ${port}`,
    'host = "127.0.0.1"',
    `static_dir = "${staticDir}"`,
    `allowed_origins = ["http://localhost:${port}"]`,
    '',
  ].join('\n'), { mode: 0o600 })
  // Point the Ollama provider at the stand-in instead of a real local Ollama.
  await writeFile(join(home, 'config', 'config.toml'), `[providers.ollama]\nbase_url = "${ollama.url}"\n`)

  await mkdir(dirname(opts.log), { recursive: true })
  const log = createWriteStream(opts.log)
  const child = spawn(bin, ['serve'], {
    cwd: home, // its log stays out of the repository
    env: {
      ...process.env,
      SEAL_HOME: home,
      PATH: `${bin2}:${process.env.PATH ?? ''}`,
      https_proxy: github.proxyUrl,
      HTTPS_PROXY: github.proxyUrl,
      SSL_CERT_FILE: github.caFile,
      SYSTEM_CERTIFICATE_PATH: github.caFile,
    },
    stdio: ['ignore', 'pipe', 'pipe'],
    detached: true, // its own process group, so stop() reaches anything it starts
  })
  const exited = new Promise<void>((done) => child.once('exit', () => done()))
  // A worker that ends without its teardown must not leave the gateway holding the port.
  const orphaned = () => { try { process.kill(-child.pid!, 'SIGKILL') } catch {} }
  process.once('exit', orphaned)

  // Read both pipes for the whole run, into the worker's log file: the
  // gateway writes a line on every transcript read, and a full, unread pipe
  // blocks that write and with it the request. Its log, "URL:" line
  // included, goes to stderr today; stdout is watched as well.
  let seen = ''
  let found = false
  const ready = new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`seal serve printed no "URL:" line within ${START_TIMEOUT_MS} ms; see ${opts.log}`)), START_TIMEOUT_MS)
    const read = (d: Buffer) => {
      log.write(d)
      if (found) return
      seen += d.toString()
      if (URL_LINE.test(seen)) { found = true; seen = ''; clearTimeout(timer); resolve() }
    }
    child.stdout.on('data', read)
    child.stderr.on('data', read)
    child.once('error', (e) => { clearTimeout(timer); reject(new Error(`failed to start ${bin}: ${e.message}`)) })
    child.once('exit', (code, signal) => { clearTimeout(timer); reject(new Error(`seal serve stopped before it was ready (${signal ?? code}); see ${opts.log}`)) })
  })

  const stop = async (): Promise<void> => {
    process.off('exit', orphaned)
    if (child.exitCode === null && child.signalCode === null) {
      try { process.kill(-child.pid!, 'SIGTERM') } catch {}
      const killed = setTimeout(() => { try { process.kill(-child.pid!, 'SIGKILL') } catch {} }, 3_000)
      await exited
      clearTimeout(killed)
    }
    log.end()
    await rm(home, { recursive: true, force: true })
    await rm(bin2, { recursive: true, force: true })
    ollama.server.close()
    await openai.close()
    await github.close()
  }

  try {
    await ready
    await listening(port)
  } catch (e) {
    await stop()
    throw e
  }
  return { url: `http://localhost:${port}`, port, home, openaiUrl: openai.url, standIns: bin2, stop }
}

/**
 * A folder of stand-ins put first on the gateway's PATH. Seal clones a
 * repository set up in Settings with an access token through GitHub's `gh`,
 * which asks GitHub's API first. The stand-in does that clone with git
 * alone, and a test can point an address at a repository served on this
 * machine by writing "<address prefix> <replacement>" to `clone-from` in
 * this folder. Nothing else of `gh` is offered.
 */
async function standInBin(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), 'seal-e2e-bin-'))
  await writeFile(join(dir, 'gh'), [
    '#!/bin/sh',
    'if [ "$1" = repo ] && [ "$2" = clone ]; then',
    '  url=$3; dest=$4; shift 4',
    '  [ "$1" = -- ] && shift',
    '  map="$(dirname "$0")/clone-from"',
    '  if [ -f "$map" ]; then',
    '    read -r from to < "$map"',
    '    case "$url" in "$from"*) url="$to${url#"$from"}" ;; esac',
    '  fi',
    '  exec git clone "$@" -- "$url" "$dest"',
    'fi',
    'echo "gh: only repo clone is available in these tests" >&2',
    'exit 1',
    '',
  ].join('\n'), { mode: 0o755 })
  return dir
}

/** Waits out the moment between the "URL:" line and the bind: the first connection that is accepted. */
async function listening(port: number): Promise<void> {
  const deadline = Date.now() + 5_000
  for (;;) {
    const ok = await new Promise<boolean>((done) => {
      const s = connect({ port, host: '127.0.0.1' })
      s.once('connect', () => { s.destroy(); done(true) })
      s.once('error', () => done(false))
    })
    if (ok) return
    if (Date.now() > deadline) throw new Error(`seal serve printed its address but accepts no connection on port ${port}`)
    await new Promise((r) => setTimeout(r, 20))
  }
}
