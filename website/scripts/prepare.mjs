import { execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { createSearchAPI } from 'fumadocs-core/search/server'
import sharp from 'sharp'
import { commands, decisionIndex, headingLookup, readPage, rendered, renderPage, site } from './content.mjs'

const files = new Set(execFileSync('git', ['ls-files', '-z'], {
  cwd: '..', encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
}).split('\0').filter(Boolean))
const read = file => readFileSync('../' + file, 'utf8')
const pages = new Map()
const urls = new Set()
for (const file of files) {
  if (!rendered(file)) continue
  const page = readPage(file, read(file))
  if (urls.has(page.url)) throw new Error('Duplicate route ' + page.url)
  urls.add(page.url)
  pages.set(file, page)
}
if (!pages.has('docs/adr/README.md')) {
  const index = decisionIndex(pages)
  pages.set(index.file, index)
}
const headings = headingLookup(read)
const output = [...pages.values()].map(page => renderPage(page, files, pages, headings))
const overview = commands(read('README.md'))
if (process.argv.includes('--check')) {
  console.log(`Validated links in ${output.length} pages.`)
  process.exit(0)
}
const indexes = output.filter(p => p.title !== 'Moved').map(({ label, content, url }) =>
  ({ title: label, content, url }))
const { staticGET, search } = createSearchAPI('simple', { indexes })
for (const page of output) {
  const number = /^docs\/adr\/(\d{4})/.exec(page.file)?.[1]
  if (!number || page.title === 'Moved') continue
  for (const query of [number, 'ADR-' + number]) {
    const results = await search(query)
    if (!results.some(item => item.url === page.url && item.content === page.label))
      throw new Error(`Cannot find ${page.file} by searching for ${query}`)
  }
}
mkdirSync('generated', { recursive: true })
mkdirSync('public/assets', { recursive: true })
writeFileSync('generated/site.json', JSON.stringify(site))
writeFileSync('generated/pages.json', JSON.stringify(output.map(({ content, ...page }) => page)))
writeFileSync('generated/commands.json', JSON.stringify(overview))
writeFileSync('public/assets/search.json', await (await staticGET()).text())
const mark = sharp('assets/mark.png')
for (const width of site.markWidths) {
  await mark.clone().resize(width).webp({ quality: 90 }).toFile(`public/assets/mark-${width}.webp`)
}
await mark.clone().resize(64).png().toFile('public/assets/icon.png')
const card = Buffer.from(`<svg width="1200" height="630" xmlns="http://www.w3.org/2000/svg">
<rect width="1200" height="630" fill="#f5f4ec"/>
<g fill="#073945" font-family="sans-serif">
  <text x="84" y="294" font-size="156" font-weight="bold" letter-spacing="-10">${site.project}</text>
  <text x="94" y="390" font-size="47">Lightweight Pascal toolkit</text>
  <text x="96" y="532" font-size="27" font-family="monospace">FreePascal / Delphi</text>
</g></svg>`)
await sharp(card).composite([{ input: await mark.resize(412).toBuffer(), top: 100, left: 721 }])
  .png().toFile('public/assets/social.png')
console.log(`Rendered ${output.length} pages, indexed ${indexes.length}.`)
