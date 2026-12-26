// Fails if package.json names a dependency by a range instead of an exact
// version, so the lock file and the Nix hash only change on purpose.
import { readFileSync } from 'node:fs'

const file = process.argv[2] ?? new URL('../package.json', import.meta.url)
const pkg = JSON.parse(readFileSync(file, 'utf8'))
const exact = /^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$/

const bad = Object.entries({ ...pkg.dependencies, ...pkg.devDependencies })
  .filter(([, version]) => !exact.test(version))
for (const [name, version] of bad) console.error(`not an exact version: ${name} ${version}`)
process.exit(bad.length ? 1 : 0)
