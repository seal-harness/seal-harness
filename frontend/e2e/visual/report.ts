/**
 * After a visual run: one summary of every scene in
 * test-results/visual-report/, as report.md and as index.html with the
 * expected, actual and difference images side by side. After a full run it
 * also rewrites e2e/visual/differences.md, the list the owner approves from,
 * so the list always matches the last run.
 */
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { NOTES } from './notes.ts'
import { REPORT_DIR, type SceneResult } from './scene.ts'
import { sceneNames } from './scene-list.ts'

const here = dirname(fileURLToPath(import.meta.url))
export const DIFFERENCES_FILE = join(here, 'differences.md')

const esc = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
const box = (b: SceneResult['boxes'][number]) => `${b.pixels} px in ${b.width}×${b.height} at ${b.x},${b.y}`
const count = (n: number) => n.toLocaleString('en-GB')
const share = (r: SceneResult) => `${((100 * r.differing) / r.total).toFixed(1)}%`
const STATUS = { pass: 'passes', report: 'reported', fail: '**FAILS**' } as const

/** differences.md: the scenes, their state in the gate and what each difference is. */
export function differences(results: SceneResult[]): string {
  const byName = new Map(results.map((r) => [r.name, r]))
  const unapproved = results.filter((r) => r.verdict.status === 'report').length
  const lines = [
    '# Differences from the design',
    '',
    '<!-- Written by e2e/visual/report.ts after every full `npm run test:visual`.',
    '     Edit the explanations in e2e/visual/notes.ts, not here. -->',
    '',
    "Every difference the visual scenes find between the new app and the design's",
    'references, with its likely cause. **The owner approves or rejects them scene',
    'by scene;** a scene with no approval in `approved.json` only reports. Once',
    'approved, a scene fails as soon as its screenshot changes at all.',
    '',
    `Last full run: Linux, ${results[0]?.browser ?? 'unknown browser'}. ${results.length} scenes, ` +
      `${unapproved} not approved yet. Every pixel counts; nothing is masked and there is no tolerance.`,
    '',
    '## Scenes',
    '',
    '| Scene | Differing pixels | Share | Gate | Screenshot SHA-256 |',
    '|---|---:|---:|---|---|',
    ...results.map((r) => `| ${r.name} | ${count(r.differing)} of ${count(r.total)} | ${share(r)} | ${STATUS[r.verdict.status]}: ${r.verdict.reason} | \`${r.sha256.slice(0, 12)}\` |`),
    '',
    '## How to approve a scene',
    '',
    'In `frontend/`, inside the Nix shell:',
    '',
    '1. `npm run test:visual`, then open `test-results/visual-report/index.html`',
    "   and look at the scene's expected, actual and difference images, with its",
    '   explanations below.',
    '2. `npm run visual:approve -- <scene> --by "<your name>" --why "<reason>"`,',
    '   and type `yes`. It records the SHA-256 of the actual screenshot in',
    '   `e2e/visual/approved.json` with your name, the date and the reason.',
    '3. Commit `approved.json`. To reject a difference, leave the scene unapproved',
    '   and open an issue for the fix.',
    '',
  ]
  let item = 0
  for (const section of NOTES) {
    const scenes = section.scenes.filter((s) => byName.has(s))
    lines.push(`## ${section.title}`, '')
    if (section.intro) lines.push(section.intro, '')
    if (scenes.length) lines.push(`Scenes: ${scenes.join(', ')}.`, '')
    if (!section.items.length) continue
    for (const text of section.items) lines.push(section.numbered === false ? `- ${text}` : `${++item}. ${text}`)
    lines.push('')
  }
  return lines.join('\n')
}

export default function report(): void {
  if (!existsSync(REPORT_DIR)) return
  const results = readdirSync(REPORT_DIR, { withFileTypes: true })
    .filter((d) => d.isDirectory() && existsSync(join(REPORT_DIR, d.name, 'result.json')))
    .map((d) => JSON.parse(readFileSync(join(REPORT_DIR, d.name, 'result.json'), 'utf8')) as SceneResult)
    .sort((a, b) => a.name.localeCompare(b.name))
  if (results.length === 0) return
  const md = [
    '# Visual report',
    '',
    `Drawn with ${results[0]!.browser}. Every pixel counts; nothing is masked. See e2e/visual/differences.md for what each difference is.`,
    '',
    '| Scene | Differing pixels | Share | Gate | Largest boxes |',
    '|---|---:|---:|---|---|',
    ...results.map((r) => `| ${r.name} | ${r.differing} | ${((100 * r.differing) / r.total).toFixed(2)}% | ${r.verdict.status}: ${r.verdict.reason} | ${r.boxes.slice(0, 3).map(box).join('; ')} |`),
    '',
  ].join('\n')
  writeFileSync(join(REPORT_DIR, 'report.md'), md)
  const html = `<!doctype html><meta charset="utf-8"><title>Visual report</title>
<style>body{font:14px system-ui;margin:16px}img{width:32%;border:1px solid #ccc}h2{margin-top:32px}code{font-size:12px}</style>
<h1>Visual report</h1><p>${esc(results[0]!.browser)}. Expected, actual, difference.</p>
${results.map((r) => `<h2>${esc(r.name)}: ${r.differing} pixels differ</h2><p>${esc(r.title)}</p>
<p>Gate: ${esc(r.verdict.status)} (${esc(r.verdict.reason)}). Screenshot SHA-256 <code>${r.sha256}</code></p>
<ul>${r.boxes.slice(0, 8).map((b) => `<li>${esc(box(b))}</li>`).join('')}</ul>
<a href="${r.name}/expected.png"><img src="${r.name}/expected.png" alt="expected"></a>
<a href="${r.name}/actual.png"><img src="${r.name}/actual.png" alt="actual"></a>
<a href="${r.name}/difference.png"><img src="${r.name}/difference.png" alt="difference"></a>`).join('\n')}`
  writeFileSync(join(REPORT_DIR, 'index.html'), html)
  console.log(`visual report: ${join(REPORT_DIR, 'index.html')}`)
  for (const r of results) console.log(`  ${r.name.padEnd(28)} ${String(r.differing).padStart(8)} pixels differ  ${r.verdict.status}`)

  // Only a run of every scene may rewrite the list; a filtered run would drop the rest.
  const all = sceneNames()
  if (all.every((n) => results.some((r) => r.name === n))) {
    writeFileSync(DIFFERENCES_FILE, differences(results))
    console.log(`differences: ${DIFFERENCES_FILE}`)
  }
}
