/**
 * Which language a file's text is written in, for its colours. Decided
 * from the name first, then from a `#!` first line; anything else is
 * plain text. Never throws.
 */

export const LANGUAGES = [
  'typescript', 'tsx', 'javascript', 'jsx', 'json', 'jsonc', 'markdown', 'yaml', 'toml',
  'haskell', 'nix', 'shellscript', 'python', 'rust', 'go', 'c', 'java', 'html', 'css', 'sql',
  'dockerfile', 'make', 'cmake', 'diff', 'xml', 'ini', 'lua', 'kotlin', 'swift', 'csharp',
] as const

export type Language = (typeof LANGUAGES)[number]

const NAMES = new Map<string, Language>(Object.entries({
  Makefile: 'make', makefile: 'make', GNUmakefile: 'make',
  Dockerfile: 'dockerfile', dockerfile: 'dockerfile', Containerfile: 'dockerfile',
  'CMakeLists.txt': 'cmake',
  '.bashrc': 'shellscript', '.bash_profile': 'shellscript', '.profile': 'shellscript', '.zshrc': 'shellscript', '.envrc': 'shellscript',
  '.editorconfig': 'ini', '.gitconfig': 'ini', '.npmrc': 'ini',
  'tsconfig.json': 'jsonc', 'jsconfig.json': 'jsonc',
  'flake.lock': 'json',
} satisfies Record<string, Language>))

const EXTENSIONS = new Map<string, Language>(Object.entries({
  ts: 'typescript', mts: 'typescript', cts: 'typescript', tsx: 'tsx',
  js: 'javascript', mjs: 'javascript', cjs: 'javascript', jsx: 'jsx',
  json: 'json', webmanifest: 'json', jsonc: 'jsonc',
  md: 'markdown', markdown: 'markdown', yml: 'yaml', yaml: 'yaml', toml: 'toml',
  hs: 'haskell', nix: 'nix', sh: 'shellscript', bash: 'shellscript', zsh: 'shellscript', ksh: 'shellscript',
  py: 'python', pyi: 'python', rs: 'rust', go: 'go', c: 'c', h: 'c', java: 'java',
  html: 'html', htm: 'html', css: 'css', sql: 'sql', dockerfile: 'dockerfile',
  mk: 'make', mak: 'make', cmake: 'cmake', diff: 'diff', patch: 'diff',
  xml: 'xml', xsd: 'xml', xsl: 'xml', xslt: 'xml', svg: 'xml', plist: 'xml',
  ini: 'ini', cfg: 'ini', lua: 'lua', kt: 'kotlin', kts: 'kotlin', swift: 'swift', cs: 'csharp',
} satisfies Record<string, Language>))

const INTERPRETERS = new Map<string, Language>(Object.entries({
  sh: 'shellscript', bash: 'shellscript', zsh: 'shellscript', ksh: 'shellscript', dash: 'shellscript', ash: 'shellscript',
  python: 'python', node: 'javascript', runghc: 'haskell', runhaskell: 'haskell', lua: 'lua', make: 'make',
} satisfies Record<string, Language>))

const basename = (path: string) => path.slice(path.lastIndexOf('/') + 1)

/** The interpreter a `#!` first line names: through `env` (and its `-S` and `NAME=value`), without version digits. */
function interpreter(text: string): string {
  if (!text.startsWith('#!')) return ''
  const end = text.indexOf('\n')
  const words = text.slice(2, end < 0 ? undefined : end).trim().split(/\s+/)
  let program = basename(words[0] ?? '')
  if (program === 'env') program = basename(words.slice(1).find((w) => !w.startsWith('-') && !w.includes('=')) ?? '')
  return program.replace(/[\d.]+$/, '')
}

export function detectLanguage(path: string, text: string): Language | null {
  if (text.includes('\u0000') || text.trimStart().startsWith('-----BEGIN')) return null
  const name = basename(path)
  const named = NAMES.get(name)
  if (named) return named
  if (name.startsWith('Dockerfile.')) return 'dockerfile'
  const dot = name.lastIndexOf('.')
  const ext = dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
  if (ext) return EXTENSIONS.get(ext) ?? null
  return INTERPRETERS.get(interpreter(text)) ?? null
}
