import { readFileSync } from 'node:fs'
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

const core = readFileSync(new URL('../../source/LWPT.Core.pas', import.meta.url), 'utf8')

function constant(name) {
  const value = core.match(new RegExp(`^\\s*${name}\\s*=\\s*'([A-Za-z0-9_-]+)';`, 'm'))?.[1]
  if (!value) throw new Error(`Missing ${name} in the toolkit declarations`)
  return value
}

const owner = 'frostney'
export const program = constant('PROGRAM_NAME')
export const project = constant('PROJECT_NAME')
export const base = '/' + program
export const repo = `https://github.com/${owner}/${program}`
export const origin = `https://${owner}.github.io`
export const site = { base, origin, program, project, repo, markWidths: [192, 320, 512, 768, 1024] }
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

// Only parse repository Markdown that a guide references by heading.
// Source-code fragments such as #L72 are GitHub line numbers.
export function headingLookup(read) {
  const cache = new Map()
  return file => {
    if (!cache.has(file)) {
      const anchors = new Set()
      const tree = markdown.runSync(markdown.parse(read(file)))
      visit(tree, 'element', el => {
        if (el.properties.id) anchors.add(el.properties.id)
      })
      cache.set(file, anchors)
    }
    return cache.get(file)
  }
}

export function resolveLink(from, href, files, pages, image = false, headings) {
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
  if (!directory && !files.has(file) && !pages.has(file))
    throw new Error(`${from} links to missing file ${href}`)
  const hash = suffix.indexOf('#')
  const fragment = hash < 0 ? '' : suffix.slice(hash + 1)
  const markdownFile = directory ? (file ? file + '/' : '') + 'README.md' : file
  if (fragment && markdownFile.endsWith('.md')) {
    const anchors = pages.get(markdownFile)?.anchors ??
      (files.has(markdownFile) ? headings?.(markdownFile) : undefined)
    if (!anchors?.has(decodeURIComponent(fragment)))
      throw new Error(`${from} links to missing heading ${href}`)
  }
  if (pages.has(file)) return base + route(file) + suffix
  if (image) return `https://raw.githubusercontent.com/${owner}/${program}/main/${encoded(file)}${suffix}`
  if (!file) return repo + suffix
  return `${repo}/${directory ? 'tree' : 'blob'}/main/${encoded(file)}${suffix}`
}

export function readPage(file, text) {
  const tree = markdown.runSync(markdown.parse(text))
  const anchors = new Set()
  const toc = []
  let title, section = '', first, summary
  visit(tree, 'element', el => {
    if (el.properties.id) anchors.add(el.properties.id)
    if (el.tagName === 'h1') title ??= toString(el)
    if (el.tagName === 'h2') section = toString(el).trim().toLowerCase()
    if (['p', 'li'].includes(el.tagName) && section !== 'status') {
      const text = toString(el).replace(/\s+/g, ' ').trim()
      if (text.length > 34) {
        first ??= text
        if (section === 'executive summary') summary ??= text
      }
    }
    if (['h2', 'h3'].includes(el.tagName)) {
      toc.push({ title: toString(el), url: '#' + el.properties.id, depth: Number(el.tagName[1]) })
    }
  })
  if (!title) throw new Error(`${file} needs a title`)
  const number = /^docs\/adr\/(\d{4})/.exec(file)?.[1]
  const label = number && !title.startsWith('ADR-' + number)
    ? 'ADR-' + number + ' · ' + title : title
  const overview = summary ?? first ?? title
  const description = overview.length > 170
    ? overview.slice(0, 167).replace(/\s+\S*$/, '') + '…' : overview
  return { file, tree, title, label, description, anchors, toc, url: route(file) }
}

export function decisionIndex(pages) {
  // Escape punctuation so the already-parsed labels stay literal.
  const links = [...pages.values()].filter(page => page.file.startsWith('docs/adr/'))
    .map(page => {
      const label = page.label.replace(/[&<>[\]\\`*_~]/g, c => '&#' + c.charCodeAt(0) + ';')
      return `- [${label}](${encoded(page.file.slice(9))})`
    })
  const introduction = '# Architecture decisions\n\n' +
    'Browse the decisions behind the toolkit, the alternatives considered and why each choice was made. ' +
    'Decisions appear in reverse numerical order.\n\n'
  return readPage('docs/adr/README.md', introduction + links.reverse().join('\n'))
}

export function renderPage(page, files, pages, headings) {
  const { file, tree, title, label, description, toc, url } = page
  visit(tree, 'element', el => {
    if (el.tagName === 'pre' || el.tagName === 'table') el.properties.tabIndex = 0
    const key = el.tagName === 'a' ? 'href' : el.tagName === 'img' ? 'src' : null
    if (key && el.properties[key] !== undefined) {
      el.properties[key] = resolveLink(file, el.properties[key], files, pages, key === 'src', headings)
    }
  })
  return { file, url, title, label, description, toc, content: toString(tree), html: markdown.stringify(tree) }
}

export function commands(readme) {
  const block = readme.split('```text')[1]?.split('```')[0]
  if (!block) throw new Error('README is missing the command overview')
  const rows = []
  for (const line of block.trim().split('\n')) {
    if (!line.startsWith(program + ' ')) throw new Error(`Unexpected command prefix ${line}`)
    const match = /^(\S+)\s+(.+?)\s*$/.exec(line.slice(program.length + 1))
    if (!match) throw new Error(`Unexpected command overview line ${line}`)
    if (!rows.some(([name]) => name === match[1]))
      rows.push([match[1], match[2].split(/\s{2,}/)[0]])
  }
  return rows
}
