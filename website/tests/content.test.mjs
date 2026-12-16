import assert from 'node:assert/strict'
import test from 'node:test'
import { base, program, commands, decisionIndex, headingLookup, rendered, readPage, renderPage, resolveLink, repo } from '../scripts/content.mjs'

const file = 'docs/user/guide.md'
const files = new Set([file, 'docs/README.md', 'docs/adr/0001-example.md',
  'docs/spikes/experiment.md', 'VISION.md', 'source/main.pas'])
const pages = new Map([...files].filter(rendered)
  .map(f => [f, readPage(f, '# Heading\n\n## A title\n\n## A title\n')]))
const link = href => resolveLink(file, href, files, pages)

test('relative navigation, directory READMEs and GitHub heading IDs', () => {
  assert.equal(link('..'), base + '/docs/')
  assert.equal(link('../#a-title'), base + '/docs/#a-title')
  assert.equal(link('../?from=index#a-title-1'), link('../README.md?from=index#a-title-1'))
  assert.throws(() => link('../#removed-heading'), /missing heading/)
  assert.equal(link('#a-title-1'), base + '/docs/user/guide/#a-title-1')
  assert.equal(link('../adr/0001-example.md#a-title'), base + '/docs/adr/0001-example/#a-title')
  assert.equal(link('https://example.org/'), 'https://example.org/')
})

test('unrendered files and directories point to the repository', () => {
  assert.equal(link('../../VISION.md'), repo + '/blob/main/VISION.md')
  assert.equal(link('../../source/'), repo + '/tree/main/source')
  assert.equal(link('/source/main.pas#L1'), repo + '/blob/main/source/main.pas#L1')
  assert.equal(link('../spikes/experiment.md'), repo + '/blob/main/docs/spikes/experiment.md')
})

test('bad files and fragments fail the build with the source path', () => {
  for (const target of ['missing.md', '#no-such-heading', '../../source/absent.pas', '../../../file']) {
    assert.throws(() => link(target), error => error.message.includes(file) && error.message.includes(target))
  }
})

test('read the live command overview without duplicating flag examples', () => {
  const text = '```text\n@cli build  compile   [--clean]\n@cli build --list  inspect\n@cli test  run\n```'
  assert.deepEqual(commands(text.replaceAll('@cli', program)), [['build', 'compile'], ['test', 'run']])
})

test('GitHub Markdown renders as inert HTML and keeps code examples literal', () => {
  const input = '# Guide\n\n[Source](../../source/main.pas)\n\n<details><summary>Help</summary>More</details>\n\n```pascal\nWriteLn(1 < 2);\n```\n\n<script>bad()</script>'
  const { html } = renderPage(readPage(file, input), files, pages)
  assert.ok(html.includes(repo + '/blob/main/source/main.pas'))
  assert.match(html, /<details>/)
  assert.match(html, /<pre tabindex="0">/)
  assert.match(html, /1 &lt; 2|1 &#x3C; 2/)
  assert.doesNotMatch(html, /<script/)
})

test('repository Markdown anchors are checked once per referenced file', () => {
  let count = 0
  const lookup = headingLookup(name => {
    assert.equal(name, 'VISION.md')
    count++
    return '# Design goals\n\n## One tool\n'
  })
  const target = '../../VISION.md'
  assert.equal(resolveLink(file, target + '#one-tool', files, pages, false, lookup),
    repo + '/blob/main/VISION.md#one-tool')
  assert.throws(() => resolveLink(file, target + '#old-heading', files, pages, false, lookup),
    /missing heading/)
  assert.equal(count, 1)
})

test('index labels preserve literal punctuation, placeholders and decision numbers', () => {
  const path = 'docs/adr/0001-example.md'
  const decision = readPage(path, '# `[generated]` and `[build]` in `packages/<name>/`')
  const decisions = new Map([[path, decision]])
  const index = renderPage(decisionIndex(decisions), files, decisions)
  assert.equal(decision.label, 'ADR-0001 · [generated] and [build] in packages/<name>/')
  assert.ok(index.content.includes(decision.label))
  assert.equal(readPage(path, '# ADR-0001: Example').label, 'ADR-0001: Example')
  assert.ok(index.description.includes('decisions behind the toolkit'))
  assert.ok(index.html.includes(base + '/docs/adr/0001-example/'))
})

test('directory fragments check the complete anchor against the tracked README', () => {
  const tracked = new Set([...files, 'README.md', 'tests/README.md'])
  const headings = headingLookup(name => name === 'README.md' ? '# Manifest' : '# Fixtures')
  const resolve = href => resolveLink(file, href, tracked, pages, false, headings)
  assert.equal(resolve('../../#manifest'), repo + '#manifest')
  assert.equal(resolve('../../tests/#fixtures'), repo + '/tree/main/tests#fixtures')
  for (const target of ['../../#absent', '../../tests/#absent', '../../source/#absent',
    '../../README.md#manifest#absent']) {
    assert.throws(() => resolve(target), /missing heading/)
  }
})
