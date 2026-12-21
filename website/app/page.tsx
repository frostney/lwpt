import Link from 'next/link'
import { HomeLayout } from 'fumadocs-ui/layouts/home'
import commands from '../generated/commands.json'
import site from './branding'

const { repo, program, project, base } = site
const guide = '/docs/user/consumer-guide/'
const principles = [
  ['Build from a clone', 'Commit dependencies with the project. Give FPC the response file and an entry point to compile without running an installer.'],
  ['Verify the inputs', 'The lockfile records versions and hashes. A frozen install checks that the committed sources and archives still match.'],
  ['Share one workflow', 'Developers and coding agents can inspect the same targets, run the same tests and read the same project manifest.'],
  ['Carry one binary', 'Use the same executable for package management, builds, tests and analysis. Choose the compiler in your project.'],
]

export default function Home() {
  return <HomeLayout nav={{ title: <><img src={base + '/assets/icon.png'} width={30} height={30} alt="" /> {project}</> }}
    links={[{ text: 'Documentation', url: '/docs/' }, { text: 'Install', url: '#install' },
      { text: 'Commands', url: '#commands' }]} githubUrl={repo}>
    <div className="landing">
      <section className="intro">
        <div className="intro-copy">
          <p className="label">Lightweight Pascal toolkit</p>
          <h1>{project}</h1>
          <p className="lead">A small, dependency-light toolkit for FreePascal / Delphi projects.</p>
          <div className="actions">
            <Link href={guide}>Get started <span aria-hidden>→</span></Link>
            <a href={repo}>GitHub <span aria-hidden>↗</span></a>
          </div>
        </div>
        <div className="hero-mark">
          <img fetchPriority="high" width={510} height={510} alt="" src={base + '/assets/mark-512.webp'}
            srcSet={site.markWidths.map(w => `${base}/assets/mark-${w}.webp ${w}w`).join(', ')}
            sizes="(max-width: 740px) 39vw, (max-width: 1280px) 40vw, 510px" />
        </div>
      </section>
      <section className="start" id="install">
        <div>
          <h2>Build your first program</h2>
          <p>Install FreePascal and download the <a href={repo + '/releases'}>release for your platform</a>.
            On macOS you can install both with <code>brew install fpc frostney/tap/{program}</code>.</p>
          <p>Building {project} from source? Run <code>./bootstrap.sh</code> or <code>bootstrap.bat</code> in the
            repository. See the <Link href="/docs/contributor/quick-start/">contributor guide</Link>.</p>
        </div>
        <div className="sample">
          <p className="label">New project</p>
          <pre><code>{`mkdir hello\ncd hello\n${program} init --yes\n${program} build`}</code></pre>
          <Link href={guide + '#scaffold-a-cli-with-a-native-test'}>Add a command and a native test <span aria-hidden>→</span></Link>
        </div>
      </section>
      <section className="principles" aria-label="Design principles">
        {principles.map(([title, text]) => <div key={title}><h2>{title}</h2><p>{text}</p></div>)}
      </section>
      <section id="commands">
        <div>
          <h2>Commands</h2>
          <p>Run <code>{program} &lt;command&gt; --help</code> for usage and options.</p>
          <p>These guides follow <code>main</code> and may include unreleased changes.
            See the <Link href="/docs/contributor/compatibility/">1.x compatibility contract</Link> for upgrade steps and supported interfaces.</p>
        </div>
        <dl>{commands.map(([name, text]) => <div key={name}>
          <dt><code>{program} {name}</code></dt><dd>{text}</dd>
        </div>)}</dl>
      </section>
      <footer><Link href="/docs/">Documentation</Link><Link href="/docs/adr/">Architecture decisions</Link>
        <a href={repo + '/issues'}>Issues</a><a href={repo + '/releases'}>Releases</a></footer>
    </div>
  </HomeLayout>
}
