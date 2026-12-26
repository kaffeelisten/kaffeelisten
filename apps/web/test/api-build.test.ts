// The API is deployed as CommonJS, and Vercel's runtime refuses to require() a package that is
// ES modules only. From 28 November to December 2026 that broke every PDF on every deployment:
// puppeteer-core 25 became such a package, and TypeScript had turned `await import(...)` into
// require(). Vitest runs the source as ES modules, so no other test here can see it. This one
// compiles the API with its own tsconfig, as Vercel does, and reads what comes out.
import { existsSync, readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import path from 'node:path'
import ts from 'typescript'
import { describe, expect, it } from 'vitest'

const API = path.resolve(__dirname, '../api')

function compile(): Map<string, string> {
  const file = path.join(API, 'tsconfig.json')
  const config = ts.parseJsonConfigFileContent(ts.readConfigFile(file, ts.sys.readFile).config, ts.sys, API)
  const out = new Map<string, string>()
  ts.createProgram(config.fileNames, { ...config.options, noEmit: false, declaration: false, sourceMap: false })
    .emit(undefined, (name, text) => { out.set(path.relative(API, name).replace(/\\/g, '/'), text) })
  return out
}

function isEsModule(file: string): boolean {
  if (file.endsWith('.mjs')) return true
  if (!file.endsWith('.js')) return false
  for (let dir = path.dirname(file); dir !== path.dirname(dir); dir = path.dirname(dir)) {
    const pkg = path.join(dir, 'package.json')
    if (existsSync(pkg)) return JSON.parse(readFileSync(pkg, 'utf8')).type === 'module'
  }
  return false
}

describe('the compiled API', () => {
  it('never require()s a package that is ES modules only', () => {
    const compiled = compile()
    expect(compiled.has('_lib/pdf.js')).toBe(true)
    const resolve = createRequire(path.join(API, '_lib/pdf.ts')).resolve
    const refused: string[] = []
    let checked = 0
    for (const [file, text] of compiled) {
      for (const [, name] of text.matchAll(/\brequire\(["']([^."'][^"']*)["']\)/g)) {
        if (name.startsWith('node:')) continue
        checked++
        if (isEsModule(resolve(name))) refused.push(`${file}: ${name}`)
      }
    }
    expect(checked).toBeGreaterThan(5)
    expect(refused).toEqual([])
    expect(compiled.get('_lib/pdf.js')).toMatch(/await import\(["']puppeteer-core["']\)/)
  }, 60_000)
})
