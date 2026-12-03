/**
 * Approves one scene's screenshot from the last visual run:
 *
 *   npm run visual:approve -- <scene> --by "<your name>" --why "<reason>"
 *
 * It records the SHA-256 of test-results/visual-report/<scene>/actual.png in
 * approved.json with your name, today's date and the reason; from then on
 * the scene fails whenever its screenshot changes. Look at the scene's
 * expected, actual and difference images in the report first. It asks for a
 * confirmation in a terminal: an approval is a person's decision, so it
 * can't be given by a script or on someone else's behalf.
 */
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { createInterface } from 'node:readline/promises'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { APPROVED_FILE, problemsOf, readApprovals, sha256, type Approval } from './approval.ts'

const here = dirname(fileURLToPath(import.meta.url))
const REPORT_DIR = join(here, '..', '..', 'test-results', 'visual-report')
const USAGE = 'usage: npm run visual:approve -- <scene> --by "<your name>" --why "<reason>"'

function fail(message: string): never {
  console.error(message)
  process.exit(1)
}

const { values, positionals } = parseArgs({
  options: { by: { type: 'string' }, why: { type: 'string' } },
  allowPositionals: true,
})
const scene = positionals[0]
const by = values.by?.trim() ?? ''
const why = values.why?.trim() ?? ''
if (positionals.length !== 1 || !scene || !by || !why) fail(USAGE)

const dir = join(REPORT_DIR, scene)
const resultFile = join(dir, 'result.json')
const actualFile = join(dir, 'actual.png')
if (!existsSync(resultFile) || !existsSync(actualFile)) {
  fail(`No screenshot of ${scene} in ${REPORT_DIR}. Run \`npm run test:visual\` first; the scene names are the folders there.`)
}
const result = JSON.parse(readFileSync(resultFile, 'utf8')) as { browser: string; sha256?: string; differing: number }
const manifest = JSON.parse(readFileSync(join(here, 'reference', 'manifest.json'), 'utf8')) as { browser: string }
if (result.browser !== manifest.browser) {
  fail(`${scene} was drawn with ${result.browser}, not ${manifest.browser} like the references; it can't be approved.`)
}
const hash = sha256(readFileSync(actualFile))
if (result.sha256 !== hash) fail(`${actualFile} changed after the run that drew it; run \`npm run test:visual\` again.`)

if (!process.stdin.isTTY) fail('Approve in a terminal: an approval must be confirmed by the person named in --by.')
console.log(`${scene}: ${result.differing} pixels differ from the design's reference. Look at:`)
for (const f of ['expected.png', 'actual.png', 'difference.png']) console.log(`  ${join(dir, f)}`)
const rl = createInterface({ input: process.stdin, output: process.stdout })
const answer = await rl.question(`Approve this screenshot as ${by}, because "${why}"? Type yes: `)
rl.close()
if (answer.trim().toLowerCase() !== 'yes') fail('Not approved.')

const entry: Approval = { sha256: hash, by, date: new Date().toISOString().slice(0, 10), why }
const problems = problemsOf(entry)
if (problems.length) fail(`The entry ${problems.join(', ')}.`)
const approvals = { ...readApprovals(), [scene]: entry }
const sorted = Object.fromEntries(Object.keys(approvals).sort().map((k) => [k, approvals[k]]))
writeFileSync(APPROVED_FILE, JSON.stringify(sorted, null, 2) + '\n')
console.log(`Approved ${scene} (${hash.slice(0, 12)}) in ${APPROVED_FILE}. Commit it with the change it approves.`)
