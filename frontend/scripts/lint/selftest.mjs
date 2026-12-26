// Proves every lint rule fires: lints lint-fixtures/ with the real config and
// compares the errors with the `// expect: <rule>` marks in those files.
// A missing error means a rule stopped working; an unexpected one means a
// rule fires where it should not. Run by `npm run lint`.
import { execFileSync } from 'node:child_process'
import { readdirSync, readFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../..', import.meta.url))
const fixtures = join(root, 'lint-fixtures')
const oxlint = join(root, 'node_modules', '.bin', 'oxlint')

function files(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? files(join(dir, e.name)) : /\.tsx?$/.test(e.name) ? [join(dir, e.name)] : [])
}

const key = (file, line, rule) => `${file}:${line} ${rule}`

const expected = []
for (const file of files(fixtures)) {
  const rel = relative(root, file)
  readFileSync(file, 'utf8').split('\n').forEach((text, i) => {
    const m = /expect:\s*([\w\-, ]+)/.exec(text)
    if (m) for (const rule of m[1].split(',').map((r) => r.trim()).filter(Boolean)) expected.push(key(rel, i + 1, rule))
  })
}

let out
try {
  out = execFileSync(oxlint, ['-c', 'oxlint.config.ts', '-f', 'json', 'lint-fixtures'], { cwd: root, encoding: 'utf8' })
} catch (e) {
  // oxlint exits 1 when it finds errors, which is the point here.
  out = e.stdout
}
const report = JSON.parse(out)
const actual = report.diagnostics.map((d) =>
  key(d.filename, d.labels[0]?.span.line ?? 0, /\(([^)]+)\)$/.exec(d.code)?.[1] ?? d.code))

const missing = expected.filter((k) => !actual.includes(k))
const extra = actual.filter((k) => !expected.includes(k))
for (const k of missing) console.error(`lint self-test: expected error not reported: ${k}`)
for (const k of extra) console.error(`lint self-test: unexpected error: ${k}`)
if (missing.length || extra.length) process.exit(1)
console.log(`lint self-test: ${expected.length} expected errors reported, none unexpected.`)
