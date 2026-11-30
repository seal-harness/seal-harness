import { readFileSync } from 'node:fs'

// Our colour definition: token, light, dark. The design's stylesheet must
// match it exactly in both themes.
const TOKENS: [string, string, string][] = [
  ['--bg', '#F5F8FC', '#0B1220'],
  ['--surface', '#FFFFFF', '#111A2B'],
  ['--sunken', '#EDF2F8', '#080D18'],
  ['--raised', '#E2EAF4', '#1A2640'],
  ['--line', '#D5DEEA', '#263450'],
  ['--control', '#7C8AA5', '#62759A'],
  ['--focus', '#1B6CB0', '#8CC8F5'],
  ['--text', '#0F1A2E', '#E6EDF7'],
  ['--muted', '#46546E', '#A0AEC6'],
  ['--faint', '#56647E', '#8695B0'],
  ['--acc', '#1B6CB0', '#8CC8F5'],
  ['--acc-text', '#175C99', '#A6D6F9'],
  ['--acc-soft', 'rgba(27,108,176,0.10)', 'rgba(140,200,245,0.14)'],
  ['--on-acc', '#FFFFFF', '#0B1220'],
  ['--ok', '#0A6F4C', '#3DD6A0'],
  ['--ok-soft', 'rgba(11,125,86,0.10)', 'rgba(61,214,160,0.12)'],
  ['--warn', '#8A5200', '#F5B94A'],
  ['--warn-soft', 'rgba(217,119,6,0.12)', 'rgba(245,185,74,0.12)'],
  ['--bad', '#C02B2B', '#FF8080'],
  ['--bad-soft', 'rgba(192,43,43,0.08)', 'rgba(255,128,128,0.12)'],
]

// Tests run from the frontend folder; CSS imports are empty under Vitest.
const css = readFileSync('src/styles/seal.css', 'utf8')

function theme(name: string): Map<string, string> {
  const body = css.match(new RegExp(`\\.${name}\\{([^}]*)\\}`))?.[1] ?? ''
  return new Map([...body.matchAll(/(--[a-z-]+):([^;]+);/g)].map((m) => [m[1]!, m[2]!.replace(/\s/g, '')]))
}

describe('colour tokens', () => {
  const light = theme('seal-light')
  const dark = theme('seal-dark')

  it.each(TOKENS)('%s is %s in light and %s in dark', (token, l, d) => {
    expect(light.get(token)).toBe(l)
    expect(dark.get(token)).toBe(d)
  })

  it('defines the same tokens in both themes', () => {
    expect([...dark.keys()].sort()).toEqual([...light.keys()].sort())
  })
})
