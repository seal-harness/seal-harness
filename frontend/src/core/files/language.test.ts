import { detectLanguage, LANGUAGES } from './language'

describe('detectLanguage', () => {
  it.each([
    ['/w/src/App.ts', 'typescript'],
    ['/w/a.d.ts', 'typescript'],
    ['/w/a.mts', 'typescript'],
    ['/w/View.tsx', 'tsx'],
    ['/w/a.cjs', 'javascript'],
    ['/w/A.JSX', 'jsx'],
    ['/w/data.json', 'json'],
    ['/w/settings.jsonc', 'jsonc'],
    ['/w/README.md', 'markdown'],
    ['/w/ci.yml', 'yaml'],
    ['/w/Cargo.toml', 'toml'],
    ['/w/src/Seal/Main.hs', 'haskell'],
    ['/w/flake.nix', 'nix'],
    ['/w/run.sh', 'shellscript'],
    ['/w/tool.py', 'python'],
    ['/w/lib.rs', 'rust'],
    ['/w/main.go', 'go'],
    ['/w/x.h', 'c'],
    ['/w/X.java', 'java'],
    ['/w/index.html', 'html'],
    ['/w/app.css', 'css'],
    ['/w/q.sql', 'sql'],
    ['/w/rules.mk', 'make'],
    ['/w/fix.patch', 'diff'],
    ['/w/pom.xml', 'xml'],
    ['/w/setup.cfg', 'ini'],
    ['/w/init.lua', 'lua'],
    ['/w/build.gradle.kts', 'kotlin'],
    ['/w/App.swift', 'swift'],
    ['/w/Program.cs', 'csharp'],
    ['/w/x.cmake', 'cmake'],
  ])('%s by its extension is %s', (path, lang) => {
    expect(detectLanguage(path, '')).toBe(lang)
  })

  it.each([
    ['/w/Makefile', 'make'],
    ['/w/GNUmakefile', 'make'],
    ['/w/Dockerfile', 'dockerfile'],
    ['/w/Containerfile', 'dockerfile'],
    ['/w/Dockerfile.dev', 'dockerfile'],
    ['/w/api.dockerfile', 'dockerfile'],
    ['/w/CMakeLists.txt', 'cmake'],
    ['/w/.bashrc', 'shellscript'],
    ['/w/.envrc', 'shellscript'],
    ['/w/.editorconfig', 'ini'],
    ['/w/tsconfig.json', 'jsonc'],
    ['/w/flake.lock', 'json'],
  ])('%s by its exact name is %s', (path, lang) => {
    expect(detectLanguage(path, '')).toBe(lang)
  })

  it.each([
    ['#!/bin/sh\necho hi\n', 'shellscript'],
    ['#!/usr/bin/env bash\n', 'shellscript'],
    ['#!/usr/bin/env python3\n', 'python'],
    ['#!/usr/bin/python3.12 -u\n', 'python'],
    ['#!/usr/bin/env -S python3 -u\n', 'python'],
    ['#!/usr/bin/env -S LC_ALL=C node --no-warnings\n', 'javascript'],
    ['#! /usr/bin/env runghc\n', 'haskell'],
    ['#!/usr/bin/make -f\n', 'make'],
    ['#!/usr/local/bin/zsh\r\n', 'shellscript'],
  ])('a file with no extension starting %j is read by its interpreter', (text, lang) => {
    expect(detectLanguage('/w/bin/tool', text)).toBe(lang)
  })

  it('takes the name over the first line', () => {
    expect(detectLanguage('/w/a.py', '#!/bin/sh\n')).toBe('python')
  })

  it.each([
    ['/w/notes.txt', 'just words\n'],
    ['/w/.gitignore', 'dist/\n*.log\n'],
    ['/w/LICENSE', 'MIT License\n'],
    ['/w/a.unknownext', 'x'],
    ['/w/bin/tool', '#!/usr/bin/env\n'],
    ['/w/bin/tool', '#!/opt/weird-interpreter\n'],
    ['/w/bin/tool', '#!\n'],
    ['/w/a.cpp', 'int main() {}\n'],
    ['/w/constructor', ''],
    ['/w/a.constructor', ''],
    ['/w/bin/tool', '#!/usr/bin/toString\n'],
  ])('%s stays plain text', (path, text) => {
    expect(detectLanguage(path, text)).toBeNull()
  })

  it('never colours what looks like key material, whatever the name', () => {
    expect(detectLanguage('/w/key.ts', '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n')).toBeNull()
    expect(detectLanguage('/w/cert.yml', '\n  -----BEGIN CERTIFICATE-----\n')).toBeNull()
  })

  it('never colours text holding a NUL byte', () => {
    expect(detectLanguage('/w/a.ts', 'const a = 1\u0000\n')).toBeNull()
  })

  it('names only languages it knows', () => {
    const names = ['a.ts', 'Makefile', 'x.hs', 'y.cs', 'z.kts', 'q', '.zshrc']
    for (const n of names) {
      const lang = detectLanguage(`/w/${n}`, '#!/bin/bash\n')
      expect(lang === null || LANGUAGES.includes(lang)).toBe(true)
    }
  })
})
