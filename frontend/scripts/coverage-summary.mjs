// Prints one Markdown table row per folder (src/core, src/ui) from Vitest's
// coverage-summary.json, for the CI job summary. Usage:
//   node scripts/coverage-summary.mjs coverage/coverage-summary.json
import { readFileSync } from 'node:fs'

const keys = ['lines', 'branches', 'functions', 'statements']

export function byFolder(summary, folders) {
  return folders.map((folder) => {
    const sums = Object.fromEntries(keys.map((k) => [k, { covered: 0, total: 0 }]))
    for (const [file, figures] of Object.entries(summary)) {
      if (file === 'total' || !file.includes(`/${folder}/`)) continue
      for (const k of keys) {
        sums[k].covered += figures[k].covered
        sums[k].total += figures[k].total
      }
    }
    const pct = Object.fromEntries(keys.map((k) => [k, sums[k].total ? (100 * sums[k].covered) / sums[k].total : 100]))
    return { folder, ...pct }
  })
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const summary = JSON.parse(readFileSync(process.argv[2] ?? 'coverage/coverage-summary.json', 'utf8'))
  for (const row of byFolder(summary, ['src/core', 'src/ui'])) {
    console.log(`| ${row.folder} | ${keys.map((k) => `${row[k].toFixed(1)} %`).join(' | ')} |`)
  }
}
