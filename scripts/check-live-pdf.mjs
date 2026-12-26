#!/usr/bin/env node
// Asks the live demo for one real PDF, with an Arabic, a Chinese, a Japanese and a Korean name.
//
// From 28 November to 26 December 2026 every PDF failed on every deployment and nothing said so:
// the tests run the source, not the function as Vercel builds it. This asks the deployed function.
//
//   node scripts/check-live-pdf.mjs                 the demo
//   node scripts/check-live-pdf.mjs https://…       another address of the demo
//
// It needs no secret: the demo publishes its visitor PIN in /api/config. The preview route it
// calls saves nothing, and every name below is invented. In CI, DEPLOY_SHA makes it wait for
// Vercel to finish that commit first.

import { inflateSync } from 'node:zlib'
import { pathToFileURL } from 'node:url'

const DEMO = 'https://demo.kaffeelisten.de'
const RETRY_AFTER_MS = 60_000
const DEPLOY_LIMIT_MS = 10 * 60_000
const LOGS = 'the runtime log of kaffeelisten-demo in Vercel'

export const SCRIPTS = [
  { script: 'Arabic', name: 'محمد الأحمد', font: 'NotoSansArabic' },
  { script: 'Chinese', name: '张伟', font: 'NotoSansSC' },
  { script: 'Japanese', name: 'さくら 田中', font: 'NotoSansJP' },
  { script: 'Korean', name: '김민준', font: 'NotoSansKR' },
]

/** What broke and what to do, in one line. */
class Broken extends Error {}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

/** The names of the fonts embedded in a PDF, also those inside compressed object streams. */
export function fontNames(pdf) {
  const text = pdf.toString('latin1')
  const parts = [text]
  for (const m of text.matchAll(/(?<!end)stream\r?\n/g)) {
    try {
      const start = m.index + m[0].length
      parts.push(inflateSync(pdf.subarray(start, text.indexOf('endstream', start))).toString('latin1'))
    } catch { /* not a compressed stream */ }
  }
  return new Set(parts.flatMap(p => [...p.matchAll(/\/FontName\s*\/(?:[A-Z]{6}\+)?([^\s/<>[\]()]+)/g)].map(m => m[1])))
}

async function call(fetchFn, url, init) {
  try {
    return await fetchFn(url, { ...init, signal: AbortSignal.timeout(90_000) })
  } catch (err) {
    throw new Broken(`${url} does not answer (${err.cause?.code ?? err.name}). Open it in a browser; if it is down, look at the latest deployment of kaffeelisten-demo in Vercel.`)
  }
}

/** One attempt. Returns the size of the PDF, or throws a Broken with the line to report. */
export async function checkPdf(base, fetchFn = fetch) {
  const post = (path, body, cookie) => call(fetchFn, base + path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(cookie ? { Cookie: cookie } : {}) },
    body: JSON.stringify(body),
  })

  const config = await call(fetchFn, `${base}/api/config`)
  const { demo, demoPin } = config.ok ? await config.json().catch(() => ({})) : {}
  if (!config.ok) throw new Broken(`The demo's API answers ${config.status}, so no page of it works. Look at ${LOGS}.`)
  // Never knock on a campus instance: only a demo publishes a PIN.
  if (demo !== true || !demoPin) throw new Broken(`${base} is not a demo that publishes its visitor PIN. Check DEMO_MODE and DEMO_ADMIN_PIN of kaffeelisten-demo in Vercel.`)

  const login = await post('/api/admin/auth?action=verify', { pin: demoPin })
  const cookie = login.headers.get('set-cookie')?.split(';')[0]
  if (!login.ok || !cookie) throw new Broken(`Nobody can open the demo's admin area: its own PIN is refused (${login.status}). Look at ${LOGS}.`)

  const res = await post('/api/admin/preview-report', {
    type: 'member', variant: 'invoice', output: 'pdf',
    issuer: { issuer_legal_name: SCRIPTS.map(s => s.name).join(', '), issuer_address: 'Musterweg 1, 12345 Musterstadt' },
  }, cookie)
  const pdf = Buffer.from(await res.arrayBuffer())
  if (!res.ok || pdf.subarray(0, 5).toString('latin1') !== '%PDF-') {
    throw new Broken(`The demo makes no PDF (it answers ${res.status}). Look at ${LOGS}; if the last merge caused it, revert that merge.`)
  }

  const fonts = [...fontNames(pdf)]
  const missing = SCRIPTS.filter(s => !fonts.some(f => f.startsWith(s.font))).map(s => s.script)
  if (missing.length) throw new Broken(`PDFs work, but ${missing.join(', ')} names print blank. Check that apps/web/api/_lib/pdfFontFiles.ts is current (node scripts/gen-pdf-fonts.mjs --check).`)
  return pdf.length
}

/** Waits until Vercel has reported on the commit. */
async function waitForDeploy(sha) {
  const url = `https://api.github.com/repos/${process.env.GITHUB_REPOSITORY}/commits/${sha}/status`
  const headers = { Accept: 'application/vnd.github+json', Authorization: `Bearer ${process.env.GITHUB_TOKEN}` }
  for (const end = Date.now() + DEPLOY_LIMIT_MS; Date.now() < end; await sleep(15_000)) {
    const res = await fetch(url, { headers }).catch(() => null)
    const vercel = res?.ok ? (await res.json()).statuses.find(s => s.context === 'Vercel') : undefined
    if (vercel?.state === 'success') return
    if (vercel && vercel.state !== 'pending') throw new Broken(`Vercel could not deploy ${sha.slice(0, 7)}, so the demo still runs the version before it. Read the build log of kaffeelisten-demo in Vercel.`)
  }
  throw new Broken(`Vercel has not reported on ${sha.slice(0, 7)} after 10 minutes. Look at the deployments of kaffeelisten-demo in Vercel.`)
}

async function main() {
  const base = (process.argv[2] ?? DEMO).replace(/\/+$/, '')
  if (process.env.DEPLOY_SHA) await waitForDeploy(process.env.DEPLOY_SHA)
  let size
  try {
    size = await checkPdf(base)
  } catch (err) {
    if (!(err instanceof Broken)) throw err
    console.log(`First try: ${err.message}\nTrying once more in a minute.`)
    await sleep(RETRY_AFTER_MS)
    size = await checkPdf(base)
  }
  console.log(`${base} makes PDFs, with Arabic, Chinese, Japanese and Korean names (${Math.round(size / 1024)} KB).`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(err => {
    const line = err instanceof Broken ? err.message : `The check itself broke: ${err.message}. Fix scripts/check-live-pdf.mjs.`
    // In GitHub this line is shown at the top of the failed run.
    console.error(process.env.GITHUB_ACTIONS ? `::error title=Live PDF check::${line}` : line)
    process.exitCode = 1
  })
}
