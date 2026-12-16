import { load } from 'cheerio'
import { existsSync, readFileSync, statSync } from 'node:fs'
import { base, origin, site } from './content.mjs'

const docs = JSON.parse(readFileSync('generated/pages.json'))
const routes = ['/', '/404.html', ...docs.map(page => page.url)]
const pages = new Map()
const links = []
const errors = []
for (const route of routes) {
  const file = 'out' + decodeURIComponent(route) + (route.endsWith('/') ? 'index.html' : '')
  const $ = load(readFileSync(file))
  const ids = new Set($('[id]').map((_, el) => $(el).attr('id')).get())
  pages.set(base + route, ids)
  if (!$('h1').length) errors.push(`${route} has no page heading`)
  const doc = docs.find(p => p.url === route)
  if (doc) {
    if ($('meta[name=description]').attr('content') !== doc.description ||
        $('meta[property="og:description"]').attr('content') !== doc.description)
      errors.push(`${route} lacks a page-specific description`)
    if (doc.title === 'Moved' && !$('meta[name=robots]').attr('content')?.includes('noindex'))
      errors.push(`${route} is an indexable pointer`)
  }
  if (route === '/') {
    const srcset = $('.hero-mark img').attr('srcset') ?? ''
    for (const width of site.markWidths) {
      const url = `${base}/assets/mark-${width}.webp`
      if (!srcset.includes(`${url} ${width}w`)) errors.push(`Missing size ${width} on landing page`)
      links.push([route, url])
    }
  }
  $('a[href],link[href],img[src],script[src]').each((_, el) => {
    const href = $(el).attr('href') ?? $(el).attr('src')
    links.push([route, href])
  })
}

for (const [route, href] of links) {
  const { pathname, hash, origin: host } = new URL(href, origin + base + route)
  if (host !== origin) continue
  if (!pathname.startsWith(base + '/')) {
    errors.push(`${route} leaves ${base} via ${href}`)
  } else if (pages.has(pathname)) {
    if (hash && !pages.get(pathname).has(decodeURIComponent(hash.slice(1))))
      errors.push(`${route} links to a missing heading via ${href}`)
  } else {
    const target = 'out' + decodeURIComponent(pathname.slice(base.length))
    if (!existsSync(target) || !statSync(target).isFile())
      errors.push(`${route} links to a missing resource via ${href}`)
  }
}
const search = readFileSync('out/assets/search.json', 'utf8')
if (JSON.parse(search).type !== 'simple') errors.push('Unexpected search index format')
for (const page of docs) {
  if (page.title !== 'Moved' && !search.includes(JSON.stringify(page.url)))
    errors.push(`Missing search result for ${page.file}`)
}
if (errors.length) throw new Error([...new Set(errors)].join('\n'))
console.log(`Verified ${pages.size} routes and ${links.length} references.`)
