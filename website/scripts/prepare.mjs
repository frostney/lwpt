import { execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { createSearchAPI } from 'fumadocs-core/search/server'
import sharp from 'sharp'
import { commands, readPage, rendered, renderPage } from './content.mjs'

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
  const links = [...pages.values()].filter(page => page.file.startsWith('docs/adr/'))
    .map(page => '- [' + page.file.slice(9, 13) + ' · ' + page.title.replace(/[[\]]/g, '') +
      '](' + page.file.slice(9) + ')')
  const index = 'docs/adr/README.md'
  pages.set(index, readPage(index, '# Architecture decisions\n\n' + links.reverse().join('\n')))
}
const output = [...pages.values()].map(page => renderPage(page, files, pages))
const indexes = output.filter(p => p.title !== 'Moved').map(({ title, content, url }) =>
  ({ title, content, url }))
const { staticGET } = createSearchAPI('simple', { indexes })
mkdirSync('generated', { recursive: true })
mkdirSync("public/assets", { recursive: true })
writeFileSync('generated/pages.json', JSON.stringify(output.map(({ content, ...page }) => page)))
writeFileSync('generated/commands.json', JSON.stringify(commands(read('README.md'))))
writeFileSync('public/assets/search.json', await (await staticGET()).text())
const mark = sharp('public/mark.png')
await mark.clone().resize(64).png().toFile('public/assets/icon.png')
const card = Buffer.from(`<svg width="1200" height="630" xmlns="http://www.w3.org/2000/svg">
<rect width="1200" height="630" fill="#f5f4ec"/>
<g fill="#073945" font-family="sans-serif">
  <text x="84" y="294" font-size="156" font-weight="bold" letter-spacing="-10">LWPT</text>
  <text x="94" y="390" font-size="47">Lightweight Pascal toolkit</text>
  <text x="96" y="532" font-size="27" font-family="monospace">FreePascal / Delphi</text>
</g></svg>`)
await sharp(card).composite([{ input: await mark.resize(412).toBuffer(), top: 100, left: 721 }])
  .png().toFile('public/assets/social.png')
console.log(`Rendered ${output.length} pages, indexed ${indexes.length}.`)
