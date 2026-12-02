import { execFileSync } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { createServer as createHttpServer, type IncomingMessage, type ServerResponse } from 'node:http'
import { createServer as createHttpsServer } from 'node:https'
import { connect, type AddressInfo, type Socket } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

/** The token that the stand-in rejects, as GitHub does a revoked one. */
export const REJECTED_TOKEN = 'ghp_e2e-rejected'
/** An owner whose repositories the stand-in doesn't show to any token. */
export const MISSING_OWNER = 'e2e-missing'
/** The branches every repository the stand-in shows has, in git's order; HEAD points at `main`. */
export const BRANCHES = ['dev', 'feature/login', 'main'] as const

/** One pkt-line: its length in four hex digits (counting themselves), then the line. */
const pkt = (line: string) => (Buffer.byteLength(line) + 4).toString(16).padStart(4, '0') + line

/** A git upload-pack advertisement as GitHub sends it, with pull request and tag refs after the branches. */
function advertisement(): string {
  const id = 'a'.repeat(40)
  const refs = [...BRANCHES.map((b) => `refs/heads/${b}`), 'refs/pull/1/head', 'refs/tags/v1']
  return pkt('# service=git-upload-pack\n') + '0000'
    + pkt(`${id} HEAD\0multi_ack side-band-64k symref=HEAD:refs/heads/main agent=git/github-e2e\n`)
    + refs.map((r) => pkt(`${id} ${r}\n`)).join('')
    + '0000'
}

/**
 * A stand-in for github.com's Git endpoint, so no test reaches GitHub. The
 * gateway is started with it as its HTTPS proxy and its own certificate
 * authority as the only trusted one: the access check then really sends
 * `https://github.com/<owner>/<name>.git/info/refs` and gets its answer
 * from here. Only github.com is let through; any other host is refused.
 *
 * It answers like GitHub's smart-HTTP endpoint: 401 for the rejected token,
 * 404 for the missing owner, otherwise a git upload-pack advertisement
 * listing {@link BRANCHES}.
 */
export async function startFakeGithub(): Promise<{ proxyUrl: string; caFile: string; close(): Promise<void> }> {
  const dir = await mkdtemp(join(tmpdir(), 'seal-e2e-github-'))
  const ssl = (...args: string[]) => execFileSync('openssl', args, { cwd: dir, stdio: 'ignore' })
  const ec = ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes']
  ssl('req', '-x509', ...ec, '-keyout', 'ca.key', '-out', 'ca.pem', '-days', '2', '-subj', '/CN=seal-e2e-ca',
    '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign,cRLSign')
  ssl('req', ...ec, '-keyout', 'leaf.key', '-out', 'leaf.csr', '-subj', '/CN=github.com')
  await writeFile(join(dir, 'leaf.ext'), 'subjectAltName=DNS:github.com\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n')
  ssl('x509', '-req', '-in', 'leaf.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial', '-out', 'leaf.pem', '-days', '2', '-extfile', 'leaf.ext')

  const answer = (req: IncomingMessage, res: ServerResponse) => {
    const url = new URL(req.url ?? '/', 'https://github.com')
    const m = /^\/([^/]+)\/([^/]+)\.git\/info\/refs$/.exec(url.pathname)
    const auth = req.headers.authorization ?? ''
    const token = auth.startsWith('Basic ') ? Buffer.from(auth.slice(6), 'base64').toString().split(':').slice(1).join(':') : ''
    if (!m || url.searchParams.get('service') !== 'git-upload-pack') { res.writeHead(404).end(); return }
    if (!token || token === REJECTED_TOKEN) { res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="GitHub"' }).end(`Invalid credentials for ${token}`); return }
    if (m[1] === MISSING_OWNER) { res.writeHead(404).end('Repository not found.'); return }
    res.writeHead(200, { 'Content-Type': 'application/x-git-upload-pack-advertisement' })
    res.end(advertisement())
  }
  const github = createHttpsServer({ key: await readFile(join(dir, 'leaf.key')), cert: await readFile(join(dir, 'leaf.pem')) }, answer)
  await new Promise<void>((resolve) => github.listen(0, '127.0.0.1', resolve))
  const githubPort = (github.address() as AddressInfo).port

  const proxy = createHttpServer((_req, res) => res.writeHead(502).end())
  const open = new Set<Socket>()
  proxy.on('connect', (req: IncomingMessage, client: Socket) => {
    open.add(client)
    client.on('close', () => open.delete(client))
    client.on('error', () => client.destroy())
    if (req.url !== 'github.com:443') { client.end('HTTP/1.1 502 Bad Gateway\r\n\r\n'); return }
    const upstream = connect(githubPort, '127.0.0.1', () => {
      client.write('HTTP/1.1 200 Connection Established\r\n\r\n')
      upstream.pipe(client)
      client.pipe(upstream)
    })
    upstream.on('error', () => client.destroy())
    client.on('close', () => upstream.destroy())
  })
  await new Promise<void>((resolve) => proxy.listen(0, '127.0.0.1', resolve))
  const proxyPort = (proxy.address() as AddressInfo).port

  return {
    proxyUrl: `http://127.0.0.1:${proxyPort}`,
    caFile: join(dir, 'ca.pem'),
    close: async () => {
      for (const s of open) s.destroy()
      github.closeAllConnections()
      await Promise.all([
        new Promise<void>((resolve) => proxy.close(() => resolve())),
        new Promise<void>((resolve) => github.close(() => resolve())),
      ])
      await rm(dir, { recursive: true, force: true })
    },
  }
}
