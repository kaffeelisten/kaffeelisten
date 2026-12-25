// Names the serverless Chromium has no glyphs for (issue #98). That they really print is
// checked by scripts/pdf-production-check/run.sh; this file keeps the parts that would fail
// silently: characters without a font, and fonts Vercel would not deploy.
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { nodeFileTrace } from '@vercel/nft'
import ts from 'typescript'
import { describe, expect, it, vi } from 'vitest'
import { withNameFonts } from '../api/_lib/pdfFonts'

const ROOT = path.resolve(__dirname, '../../..')
const doc = (name: string) => `<html><head></head><body><p style="margin:0;font-family:Arial,Helvetica,sans-serif;">Hallo ${name},</p></body></html>`
const carried = (html: string) => new Set([...html.matchAll(/unicode-range:([^}]+)}/g)]
  .flatMap(([, list]) => list.split(',').map(u => String.fromCodePoint(parseInt(u.slice(2), 16)))))

describe('fonts for names', () => {
  it('leaves a document without such names exactly as it was', () => {
    for (const name of ['Anna-Lena Müller', 'Łukasz Wójcik', 'Νίκος Παπαδόπουλος', 'Шевченко', 'דוד כהן', '👩‍🔬 Dr. Emoji 🇩🇪']) {
      expect(withNameFonts(doc(name))).toBe(doc(name))
    }
  })

  it.each([['Arabic', 'محمد الأحمد'], ['Chinese', '张伟'], ['traditional Chinese', '張偉 龍'],
    ['Japanese', 'さくら 田中'], ['Japanese katakana', 'アレックス・ミュラー'], ['Korean', '김민준'], ['Arabic digits', 'علي ١٢٣'],
  ])('carries a glyph for every character of a name in %s', (_script, name) => {
    const html = withNameFonts(doc(name))
    const has = carried(html)
    expect([...name].filter(c => c !== ' ' && !has.has(c))).toEqual([])
    expect(html).toContain('font-family:Arial,Helvetica,KaffeelistenNames,sans-serif')
    expect(html).toContain(`Hallo ${name},`)
  })

  it('covers every name in the stress seed that needs it', () => {
    const seed = readFileSync(path.join(ROOT, 'supabase/snippets/stress-seed.sql'), 'utf8')
    const letters = new Set(seed.match(/[\p{Script=Arabic}\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/gu))
    expect(letters.size).toBeGreaterThan(10)
    const has = carried(withNameFonts(doc([...letters].join(''))))
    expect([...letters].filter(c => !has.has(c))).toEqual([])
  })

  it('never takes a character away from the fonts that already have it', () => {
    const has = carried(withNameFonts(doc('张伟 Müller Шевченко 123 €')))
    expect([...has].sort()).toEqual(['伟', '张'].sort())
  })

  it('stays small and fetches nothing', () => {
    const html = withNameFonts(doc('محمد 张伟 さくら 田中 김민준'))
    expect(html.length).toBeLessThan(1_500_000)
    expect(html).not.toMatch(/url\((?!data:)/)
  })

  it('prints a kana typed as letter plus sound mark', () => {
    const html = withNameFonts(doc('か\u3099く'))
    expect(html).toContain('Hallo \u304Cく,')
    expect(carried(html)).toContain('\u304C')
  })

  it('stops at a limit no real list reaches', () => {
    const flood = Array.from({ length: 9000 }, (_, i) => String.fromCodePoint(0x4e00 + i)).join('')
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => undefined)
    const html = withNameFonts(doc(flood))
    expect(html.match(/@font-face/g)!.length).toBeLessThanOrEqual(200)
    expect(carried(html).size).toBeLessThanOrEqual(4000)
    expect(warn).toHaveBeenCalledOnce()
    expect(warn.mock.calls[0][0]).not.toMatch(/\p{Script=Han}/u)
    warn.mockRestore()
  })

  it('has a table that matches the installed packages', () => {
    expect(() => execFileSync(process.execPath, [path.join(ROOT, 'scripts/gen-pdf-fonts.mjs'), '--check'], { stdio: 'pipe' })).not.toThrow()
  })

  // @vercel/node decides what to deploy with this package (its own copy, perhaps another version).
  // Without the files the function would throw on the first such name, in production only.
  it('is traced with its fonts from a function that makes PDFs', async () => {
    const { fileList } = await nodeFileTrace([path.join(ROOT, 'apps/web/api/send-report.ts')], {
      base: ROOT,
      // Only our own code and the fonts: following Chromium and the rest takes a minute on a busy machine.
      ignore: file => /[\\/]?node_modules[\\/]/.test(file) && !file.includes('@fontsource-variable'),
      readFile: async file => {
        try {
          const source = readFileSync(file)
          return file.endsWith('.ts') && !file.endsWith('.d.ts')
            ? ts.transpileModule(source.toString(), { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020, esModuleInterop: true } }).outputText
            : source
        } catch { return null }
      },
    })
    const deployed = new Set([...fileList].map(f => path.basename(f)))
    const table = readFileSync(path.join(ROOT, 'apps/web/api/_lib/pdfFontFiles.ts'), 'utf8')
    const files = [...table.matchAll(/files\/([\w.-]+\.woff2)/g)].map(m => m[1])
    expect(files.length).toBeGreaterThan(300)
    expect(files.filter(f => !deployed.has(f))).toEqual([])
  }, 60_000)
})
