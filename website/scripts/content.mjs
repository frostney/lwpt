import { posix as path } from 'node:path'
import { unified } from 'unified'
import parse from 'remark-parse'
import gfm from 'remark-gfm'
import toHtml from 'remark-rehype'
import raw from 'rehype-raw'
import sanitize from 'rehype-sanitize'
import slug from 'rehype-slug'
import stringify from 'rehype-stringify'
import { toString } from 'hast-util-to-string'
import { visit } from 'unist-util-visit'

export const base = '/lwpt'
export const repo = 'https://github.com/frostney/lwpt'
export const rendered = file => file.startsWith('docs/') &&
  !file.startsWith('docs/spikes/') && file.endsWith('.md')

const markdown = unified().use(parse).use(gfm).use(toHtml, { allowDangerousHtml: true })
  .use(raw).use(sanitize).use(slug).use(stringify)

function encoded(pathname) {
  return pathname.split('/').map(encodeURIComponent).join('/')
}

// Routes stored in the sidebar and search index are Next routes. Plain HTML
// links, unlike Next links, need the deployment prefix up front.
export function route(file) {
  return '/' + encoded(file.replace(/\/README\.md$/, '').replace(/\.md$/, '')) + '/'
}

export function resolveLink(from, href, files, pages, image = false) {
  if (/^(?:https?:|mailto:|tel:|\/\/)/i.test(href)) return href
  if (!href || href.includes('\\') || /^[a-z][\w+.-]*:/i.test(href))
    throw new Error(`${from} has an invalid link ${href}`)
  const [, pathname, suffix] = /^([^?#]*)(.*)$/.exec(href)
  const target = decodeURIComponent(pathname)
  let file = !target ? from : path.normalize(target.startsWith('/')
    ? target.slice(1) : path.join(path.dirname(from), target))
  file = file.replace(/\/$/, '')
  if (file === '.') file = ''
  const directory = !file || !files.has(file) && [...files].some(f => f.startsWith(file + '/'))
  if (directory && pages.has(file + '/README.md')) file += '/README.md'
  if (pages.has(file)) {
    const fragment = suffix.split('#')[1]
    if (fragment && !pages.get(file).anchors.has(decodeURIComponent(fragment)))
      throw new Error(`${from} links to missing heading ${href}`)
    return base + route(file) + suffix
  }
  if (!directory && !files.has(file)) throw new Error(`${from} links to missing file ${href}`)
  if (image) return `https://raw.githubusercontent.com/frostney/lwpt/main/${encoded(file)}${suffix}`
  if (!file) return repo + suffix
  return `${repo}/${directory ? 'tree' : 'blob'}/main/${encoded(file)}${suffix}`
}

export function readPage(file, text) {
  const tree = markdown.runSync(markdown.parse(text))
  const anchors = new Set()
  const toc = []
  let title
  visit(tree, 'element', el => {
    if (el.properties.id) anchors.add(el.properties.id)
    if (el.tagName === 'h1') title ??= toString(el)
    if (['h2', 'h3'].includes(el.tagName)) {
      toc.push({ title: toString(el), url: '#' + el.properties.id, depth: Number(el.tagName[1]) })
    }
  })
  if (!title) throw new Error(`${file} needs a title`)
  return { file, tree, title, anchors, toc, url: route(file) }
}

export function renderPage(page, files, pages) {
  const { file, tree, title, toc, url } = page
  visit(tree, 'element', el => {
    if (el.tagName === 'pre' || el.tagName === 'table') el.properties.tabIndex = 0
    const key = el.tagName === 'a' ? 'href' : el.tagName === 'img' ? 'src' : null
    if (key && el.properties[key] !== undefined) {
      el.properties[key] = resolveLink(file, el.properties[key], files, pages, key === 'src')
    }
  })
  return { file, url, title, toc, content: toString(tree), html: markdown.stringify(tree) }
}

export function commands(readme) {
  const block = readme.split('```text')[1]?.split('```')[0]
  if (!block) throw new Error('README is missing the command overview')
  const rows = []
  for (const line of block.trim().split('\n')) {
    const match = /^lwpt (\S+)\s+(.+?)\s*$/.exec(line)
    if (!match) throw new Error(`Unexpected command overview line ${line}`)
    if (!rows.some(([name]) => name === match[1]))
      rows.push([match[1], match[2].split(/\s{2,}/)[0]])
  }
  return rows
}
