import Link from 'next/link'
import { HomeLayout } from 'fumadocs-ui/layouts/home'
import commands from '../generated/commands.json'

const repo = 'https://github.com/frostney/lwpt'
const guide = '/docs/user/consumer-guide/'
const principles = [
  ['Build from a clone', 'Commit dependencies with the project. Give FPC the response file and an entry point to compile without running an installer.'],
  ['Verify the inputs', 'The lockfile records versions and hashes. A frozen install checks that the committed sources and archives still match.'],
  ['Share one workflow', 'Developers and coding agents can inspect the same targets, run the same tests and read the same project manifest.'],
  ['Carry one binary', 'Use the same executable for package management, builds, tests and analysis. Choose the compiler in your project.'],
]

export default function Home() {
  return <HomeLayout nav={{ title: <><img src="/lwpt/assets/icon.png" width={30} height={30} alt="" /> LWPT</> }}
    links={[{ text: 'Documentation', url: '/docs/' }, { text: 'Install', url: '#install' },
      { text: 'Commands', url: '#commands' }]} githubUrl={repo}>
    <div className="landing">
      <section className="intro">
        <div className="intro-copy">
          <p className="label">Lightweight Pascal toolkit</p>
          <h1>LWPT</h1>
          <p className="lead">A small, dependency-light toolkit for FreePascal / Delphi projects.</p>
          <div className="actions">
            <Link href={guide}>Get started <span aria-hidden>→</span></Link>
            <a href={repo}>GitHub <span aria-hidden>↗</span></a>
          </div>
        </div>
        <div className="hero-mark">
          <img fetchPriority="high" width={510} height={510} alt="" src="/lwpt/mark.png" />
        </div>
      </section>
      <section className="start" id="install">
        <div>
          <h2>Build your first program</h2>
          <p>Install FreePascal and download the <a href={repo + '/releases'}>release for your platform</a>.
            On macOS you can install both with <code>brew install fpc frostney/tap/lwpt</code>.</p>
          <p>Building LWPT from source? Run <code>./bootstrap.sh</code> or <code>bootstrap.bat</code> in the
            repository. See the <Link href="/docs/contributor/quick-start/">contributor guide</Link>.</p>
        </div>
        <div className="sample">
          <p className="label">New project</p>
          <pre><code>{'mkdir hello\ncd hello\nlwpt init --yes\nlwpt build'}</code></pre>
          <Link href={guide + '#scaffold-a-cli-with-a-native-test'}>Add a command and a native test <span aria-hidden>→</span></Link>
        </div>
      </section>
      <section className="principles" aria-label="Design principles">
        {principles.map(([title, text]) => <div key={title}><h2>{title}</h2><p>{text}</p></div>)}
      </section>
      <section id="commands">
        <div>
          <h2>Commands</h2>
          <p>Run <code>lwpt &lt;command&gt; --help</code> for options and examples.</p>
          <p>LWPT is pre-1.0. The documentation follows <code>main</code> and can include changes newer than the latest release.</p>
        </div>
        <dl>{commands.map(([name, text]) => <div key={name}>
          <dt><code>lwpt {name}</code></dt><dd>{text}</dd>
        </div>)}</dl>
      </section>
      <footer><Link href="/docs/">Documentation</Link><Link href="/docs/adr/">Architecture decisions</Link>
        <a href={repo + '/issues'}>Issues</a><a href={repo + '/releases'}>Releases</a></footer>
    </div>
  </HomeLayout>
}
