// Writes dist/.seal-manifest: a hash over the built files, in the same form
// as the Makefile and the Nix build make it. The gateway embeds it, and a
// new hash is what makes the gateway pick up a new build.
import { createHash } from 'node:crypto'
import { readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join, relative } from 'node:path'

const dist = process.argv[2] ?? new URL('../dist', import.meta.url).pathname

function files(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? files(join(dir, e.name)) : e.name === '.seal-manifest' ? [] : [join(dir, e.name)])
}

const sha = (data) => createHash('sha256').update(data).digest('hex')
// Same order as `LC_ALL=C sort` on "./path" names: plain byte order.
const names = files(dist).map((f) => `./${relative(dist, f)}`).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
const listing = names.map((n) => `${sha(readFileSync(join(dist, n)))}  ${n}\n`).join('')
writeFileSync(join(dist, '.seal-manifest'), `${sha(listing)}  -\n`)
