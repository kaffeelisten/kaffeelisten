// Names in scripts the serverless Chromium has no glyphs for. The pack in pdf.ts ships fonts
// for Latin, Greek, Cyrillic and Hebrew only; an Arabic, Chinese, Japanese or Korean name
// printed as nothing at all, not even empty boxes (issue #98). Local Chrome borrows the
// operating system's fonts and hides the fault, so check a change here with
// scripts/pdf-production-check/run.sh.
//
// The fonts are Noto Sans (OFL-1.1) from npm, deployed with the function: nothing is fetched
// while a document renders. Each package is cut into small slices, and a document carries only
// the slices its own characters need, as data: URLs. A document without such characters is
// returned untouched. A document with its own Content-Security-Policy needs `font-src data:`,
// or Chromium drops the font and prints nothing, again without an error.

import { readFileSync } from 'node:fs'
import * as packs from './pdfFontFiles'

type Pack = keyof typeof packs

const FAMILY = 'KaffeelistenNames'
const ARABIC = /\p{Script_Extensions=Arabic}/u
const HANGUL = /\p{Script=Hangul}/u
const KANA = /[\p{Script=Hiragana}\p{Script=Katakana}\u3099-\u309C]/u
// Han, plus the CJK punctuation and full-width forms that come with such names.
const EAST_ASIAN = /[\p{Script=Han}\u3000-\u303F\u30FB\u30FC\uFF00-\uFFEF]/u
// Names are typed on a public tablet. Measured in local Chrome: 4,000 characters picked to touch
// 286 slices made a 25 MB document that took up to 40 s, close to the function's 60 s. The 300
// most usual characters of Chinese, Japanese and Korean names together need 99 slices. Past a
// limit a character prints blank, as all of them did before.
const MAX_CHARACTERS = 4000
const MAX_SLICES = 200
// Letters only: a Latin document must not load anything for a stray symbol.
const NEEDS_FONTS = /[\p{Script=Arabic}\p{Script=Hangul}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Han}]/u

const encoded = new Map<string, string>()

function dataUrl(file: string): string {
  let url = encoded.get(file)
  if (!url) {
    url = `data:font/woff2;base64,${readFileSync(file).toString('base64')}`
    encoded.set(file, url)
  }
  return url
}

function covers(ranges: number[], code: number): boolean {
  for (let i = 0; i < ranges.length; i += 2) if (code >= ranges[i] && code <= ranges[i + 1]) return true
  return false
}

function packsFor(char: string, japanese: boolean): Pack[] {
  if (HANGUL.test(char)) return ['kr']
  if (KANA.test(char)) return ['jp']
  // Han characters are shared between languages. Any kana in the document means Japanese forms,
  // otherwise Chinese ones, so the same name can look slightly different in two documents.
  // Either way the other packages fill what is missing.
  if (EAST_ASIAN.test(char)) return japanese ? ['jp', 'sc', 'kr'] : ['sc', 'jp', 'kr']
  if (ARABIC.test(char)) return ['arabic']
  return []
}

/** The document, able to print names in Arabic, Chinese, Japanese and Korean. */
export function withNameFonts(source: string): string {
  if (!NEEDS_FONTS.test(source)) return source
  // A kana typed as letter plus sound mark (some keyboards) becomes the one character it means;
  // the fonts have no glyph for the pair.
  const html = source.replace(/[\u3040-\u30FF][\u3099\u309A]/g, pair => pair.normalize('NFC'))
  const japanese = KANA.test(html)
  const wanted = new Map<packs.FontSlice, number[]>()
  let characters = 0
  let skipped = 0
  for (const char of new Set(html)) {
    const code = char.codePointAt(0)!
    if (code < 0x0600) continue
    for (const pack of packsFor(char, japanese)) {
      const slice = packs[pack].find(s => covers(s.ranges, code))
      if (!slice) continue
      const chars = wanted.get(slice)
      if (characters >= MAX_CHARACTERS || (!chars && wanted.size >= MAX_SLICES)) { skipped++; break }
      if (chars) chars.push(code)
      else wanted.set(slice, [code])
      characters++
      break
    }
  }
  // The count only: the characters come from people's names.
  if (skipped) console.warn(`[pdf] name fonts: limit reached, ${skipped} characters print blank`)
  if (!wanted.size) return source
  // unicode-range names exactly the characters that need help, so every other character keeps
  // the font it had. The overrides are Open Sans's own metrics (the pack's font): without them
  // an Arabic name makes its line taller and pushes the rest of the document down.
  const faces = [...wanted].map(([slice, chars]) =>
    `@font-face{font-family:${FAMILY};font-weight:100 900;ascent-override:107%;descent-override:29%;line-gap-override:0%;src:url(${dataUrl(slice.file())}) format('woff2');` +
    `unicode-range:${chars.map(c => `U+${c.toString(16)}`).join(',')}}`).join('')
  // The documents set their fonts inline; the new family goes in just before the generic one.
  const styled = html.replace(/(font-family:[^;"}<]{0,200},\s*)sans-serif/g, `$1${FAMILY},sans-serif`)
  const style = `<style>${faces}</style>`
  return styled.includes('</head>') ? styled.replace('</head>', () => `${style}</head>`) : style + styled
}
