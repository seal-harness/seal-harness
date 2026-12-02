import { execFileSync, spawn } from 'node:child_process'
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { createServer, type Server } from 'node:net'
import type { AddressInfo } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

/** The text of the repository's agents.md, which a test looks for in the model's prompt. */
export const REPO_AGENT_TEXT = 'You are the e2e repository agent. Answer briefly.'
export const REPO_SKILL = 'e2e-repo-skill'

/**
 * A small git repository with its own agent (.agents/agents.md) and a skill,
 * or with no .agents at all, served read-only over git:// on a free port. Seal refuses file:// addresses,
 * and a clone over git:// needs no credentials. Each connection is answered
 * by its own `git daemon --inetd`, so the address works as soon as it is given.
 */
export async function serveGitRepo(opts: { agents?: boolean } = {}): Promise<{ url: string; close(): Promise<void> }> {
  const base = await mkdtemp(join(tmpdir(), 'seal-e2e-git-'))
  const repo = join(base, 'e2e-repo')
  const files: Record<string, string> = opts.agents === false ? { 'README.md': '# e2e repo\n' } : {
    'README.md': '# e2e repo\n',
    '.agents/agents.md': `${REPO_AGENT_TEXT}\n`,
    [`.agents/skills/${REPO_SKILL}/SKILL.md`]: `---\nname: ${REPO_SKILL}\ndescription: A skill that comes with the e2e repository.\n---\n\nSay hello.\n`,
  }
  for (const [path, text] of Object.entries(files)) {
    await mkdir(dirname(join(repo, path)), { recursive: true })
    await writeFile(join(repo, path), text)
  }
  const git = (...args: string[]) => execFileSync('git', args, { cwd: repo, stdio: 'ignore' })
  git('init', '-q', '-b', 'main')
  git('add', '-A')
  git('-c', 'user.name=e2e', '-c', 'user.email=e2e@example.invalid', 'commit', '-q', '-m', 'init')

  const server: Server = createServer((socket) => {
    const daemon = spawn('git', ['daemon', '--inetd', '--export-all', `--base-path=${base}`, base], { stdio: ['pipe', 'pipe', 'ignore'] })
    socket.pipe(daemon.stdin)
    daemon.stdout.pipe(socket)
    socket.on('error', () => daemon.kill())
    daemon.on('exit', () => socket.end())
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const { port } = server.address() as AddressInfo
  return {
    url: `git://127.0.0.1:${port}/e2e-repo`,
    close: async () => {
      await new Promise<void>((resolve) => server.close(() => resolve()))
      await rm(base, { recursive: true, force: true })
    },
  }
}
