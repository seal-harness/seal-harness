// Introduction-page assertions.
//
// The introduction is the first page a reader meets, so the facts it states are
// the ones they will carry into every other page. These assertions pin the
// claims that are easy to lose in an edit: the seven data structures and their
// exact names, and the handful of facts about them that the UI or the code
// decides (a write-only secret value, two channel kinds, compaction near the
// context limit).
//
// Presence assertions only — they do not judge the prose.

import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { buildSite } from '../build.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const contentDir = join(here, '..', 'content')
const intro = readFileSync(join(contentDir, 'docs', 'introduction.md'), 'utf8')

/** Collapse whitespace so a phrase that wraps across lines still matches. */
function flat(s) {
  return s.replace(/\s+/g, ' ')
}

function contains(page, phrase, why) {
  assert.ok(flat(page).includes(flat(phrase)),
    `expected the page to contain "${phrase}"${why ? ` (${why})` : ''}`)
}

// ── The seven data structures, by the names the operator uses ────────────

test('names all seven data structures', () => {
  for (const name of ['Secrets', 'Providers', 'Channels', 'Machines',
    'Repositories', 'Sessions', 'Active Tabs']) {
    contains(intro, `**${name}**`, `${name} is one of the seven`)
  }
})

test('names the REST API and the web frontend as the two ways in', () => {
  contains(intro, 'comprehensive REST API')
  contains(intro, 'web frontend')
})

// ── Facts the implementation decides ─────────────────────────────────────

test('states the vault is encrypted and secret values are write-only', () => {
  contains(intro, 'encrypted')
  contains(intro, 'write-only')
})

test('states a provider key is stored in the vault under a derived name', () => {
  contains(intro, 'the vault')
  contains(intro, 'derived from the provider')
})

test('names exactly the two channel kinds that exist', () => {
  contains(intro, '**Signal**')
  contains(intro, '**Telegram**')
  for (const unsupported of ['Discord', 'Slack', 'WhatsApp']) {
    assert.ok(!intro.includes(unsupported),
      `${unsupported} is not a supported channel kind and must not be listed`)
  }
})

test('states registering a repo does not clone it', () => {
  contains(intro, 'Registering it records the URL and the')
  contains(intro, 'clones it into its own working directory')
})

test('names the session context-window bound and compaction', () => {
  contains(intro, 'context window')
  contains(intro, 'compacts')
})

test('names the tab groups in the order the sidebar shows them', () => {
  contains(intro, 'Active tabs')
  contains(intro, 'On\nhold')
  const order = ['Active tabs', 'On hold', 'Recent', 'Archived']
    .map((g) => flat(intro).indexOf(flat(g)))
  assert.deepEqual([...order].sort((a, b) => a - b), order,
    `the groups must be described in sidebar order: ${order.join(', ')}`)
})

test('states the gateway default is localhost:8080', () => {
  contains(intro, 'localhost:8080')
})

// ── Build-level: it renders, is in the nav, and links both ways ─────────

test('the introduction renders and is in the sidebar', () => {
  const { files, sections } = buildSite(contentDir)
  assert.ok(files.has('docs/introduction.html'), 'introduction must render')
  const files_ = sections.flatMap((s) => s.pages.map((p) => p.file))
  assert.ok(files_.includes('docs/introduction.md'),
    'introduction must be in _nav.json')
})

test('the introduction links to getting started and the workdir page', () => {
  contains(intro, 'getting-started.md')
  contains(intro, 'sessions-and-workdirs.md')
})

test('the docs home links to the introduction', () => {
  const home = readFileSync(join(contentDir, 'docs', 'index.md'), 'utf8')
  contains(home, 'introduction.md')
})

test('the introduction contains no placeholder text', () => {
  for (const marker of ['TODO', 'TBD', 'lorem', 'FIXME', 'XXX']) {
    assert.ok(!intro.includes(marker), `introduction.md must not contain "${marker}"`)
  }
})
