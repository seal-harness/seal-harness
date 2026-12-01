/// <reference lib="webworker" />
import { codeToTokensBase, createShikiPrimitive, type LanguageRegistration } from '@shikijs/primitive'
import { createJavaScriptRegexEngine } from '@shikijs/engine-javascript'
import { HIGHLIGHT_THEME } from '../../core/files/highlight'
import type { Language } from '../../core/files/language'

// Colours a file's text away from the page. Grammars load on first use,
// one file each; the JavaScript regex engine needs no WebAssembly.
type Grammar = () => Promise<{ default: LanguageRegistration[] }>
const GRAMMARS: Record<Language, Grammar> = {
  typescript: () => import('@shikijs/langs/typescript'),
  tsx: () => import('@shikijs/langs/tsx'),
  javascript: () => import('@shikijs/langs/javascript'),
  jsx: () => import('@shikijs/langs/jsx'),
  json: () => import('@shikijs/langs/json'),
  jsonc: () => import('@shikijs/langs/jsonc'),
  markdown: () => import('@shikijs/langs/markdown'),
  yaml: () => import('@shikijs/langs/yaml'),
  toml: () => import('@shikijs/langs/toml'),
  haskell: () => import('@shikijs/langs/haskell'),
  nix: () => import('@shikijs/langs/nix'),
  shellscript: () => import('@shikijs/langs/shellscript'),
  python: () => import('@shikijs/langs/python'),
  rust: () => import('@shikijs/langs/rust'),
  go: () => import('@shikijs/langs/go'),
  c: () => import('@shikijs/langs/c'),
  java: () => import('@shikijs/langs/java'),
  html: () => import('@shikijs/langs/html'),
  css: () => import('@shikijs/langs/css'),
  sql: () => import('@shikijs/langs/sql'),
  dockerfile: () => import('@shikijs/langs/dockerfile'),
  make: () => import('@shikijs/langs/make'),
  cmake: () => import('@shikijs/langs/cmake'),
  diff: () => import('@shikijs/langs/diff'),
  xml: () => import('@shikijs/langs/xml'),
  ini: () => import('@shikijs/langs/ini'),
  lua: () => import('@shikijs/langs/lua'),
  kotlin: () => import('@shikijs/langs/kotlin'),
  swift: () => import('@shikijs/langs/swift'),
  csharp: () => import('@shikijs/langs/csharp'),
}

const shiki = createShikiPrimitive({ themes: [HIGHLIGHT_THEME], langs: [], engine: createJavaScriptRegexEngine() })

async function tokens(lang: Language, text: string) {
  if (!shiki.getLoadedLanguages().includes(lang)) shiki.loadLanguageSync((await GRAMMARS[lang]()).default)
  // A very long line (minified code) stays plain, as does one that takes too long.
  const lines = codeToTokensBase(shiki, text, { lang, theme: HIGHLIGHT_THEME.name, tokenizeMaxLineLength: 5000, tokenizeTimeLimit: 500 })
  return lines.map((line) => line.map(({ content, color, fontStyle }) => ({ content, color, fontStyle })))
}

const scope = self as unknown as DedicatedWorkerGlobalScope
scope.onmessage = (e: MessageEvent<{ id: number; lang: Language; text: string }>) => {
  const { id, lang, text } = e.data
  const known = Object.prototype.hasOwnProperty.call(GRAMMARS, lang)
  void (known ? tokens(lang, text) : Promise.reject(new Error('unknown language')))
    .then((lines) => scope.postMessage({ id, lines }), () => scope.postMessage({ id, lines: null }))
}
