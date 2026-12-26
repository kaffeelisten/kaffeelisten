// The check that asks the live demo for a PDF must fail when it should. No network here: the
// demo is a stub that answers as told.
import { deflateSync } from 'node:zlib'
import { describe, expect, it } from 'vitest'
import { SCRIPTS, checkPdf, fontNames } from '../../../scripts/check-live-pdf.mjs'

const pdfWith = (fonts: string[]) => Buffer.concat([
  Buffer.from('%PDF-1.4\n1 0 obj\nstream\n'),
  deflateSync(Buffer.from(fonts.map(f => `<</FontName /AAAAAA+${f}-Thin>>`).join('\n'))),
  Buffer.from('\nendstream\nendobj\n'),
])
const ALL = SCRIPTS.map((s: { font: string }) => s.font)

function demo(answers: { config?: Response; login?: Response; pdf?: Response } = {}) {
  const asked: string[] = []
  const fetchFn = async (url: string) => {
    asked.push(new URL(url).pathname)
    if (url.endsWith('/api/config')) return answers.config ?? Response.json({ demo: true, demoPin: '000000' })
    if (url.includes('/api/admin/auth')) return answers.login ?? new Response('{}', { headers: { 'Set-Cookie': 'session=x; Path=/' } })
    return answers.pdf ?? new Response(pdfWith(ALL))
  }
  return { asked, run: () => checkPdf('https://demo.example', fetchFn) }
}

describe('the live PDF check', () => {
  it('passes on a PDF that carries all four name fonts', async () => {
    expect([...fontNames(pdfWith(ALL))]).toHaveLength(4)
    await expect(demo().run()).resolves.toBeGreaterThan(0)
  })

  it('fails when the server makes no PDF', async () => {
    await expect(demo({ pdf: new Response('A server error has occurred', { status: 500 }) }).run()).rejects.toThrow('makes no PDF (it answers 500)')
    await expect(demo({ pdf: new Response('<html>') }).run()).rejects.toThrow('makes no PDF')
  })

  it('names the script whose font is missing', async () => {
    const pdf = new Response(pdfWith(ALL.filter((f: string) => f !== 'NotoSansKR')))
    await expect(demo({ pdf }).run()).rejects.toThrow('PDFs work, but Korean names print blank')
  })

  it('fails when the login is refused', async () => {
    await expect(demo({ login: new Response('{}', { status: 401 }) }).run()).rejects.toThrow('PIN is refused (401)')
  })

  it('does not try to log in anywhere but on a demo', async () => {
    const campus = demo({ config: Response.json({ demo: false }) })
    await expect(campus.run()).rejects.toThrow('is not a demo')
    expect(campus.asked).toEqual(['/api/config'])
  })

  it('says every failure in one line', async () => {
    await expect(checkPdf('https://demo.example', async () => { throw new TypeError('fetch failed') })).rejects.toThrow(/^https:\/\/demo\.example\/api\/config does not answer \(TypeError\)\. [^\n]+$/)
  })
})
