import { useCallback, useEffect, useRef, useState } from 'react'
import { Link } from 'react-router-dom'
import { Loader2, MessageSquare, RefreshCw } from 'lucide-react'
import { useDashboardSession } from '../components/DashboardSignInGate'
import './phone-remote.css'

// Compact phone view (/remote), where a phone paired with `ods remote pair`
// lands. App renders it fullscreen and passes the dashboard's own
// useSystemStatus() poll, so there is no second status poll. Start
// and stop use the Extensions page's enable/disable API, offered only for the
// extensions that page can toggle. Anything needing more input (missing
// dependencies or settings) is left to the full Extensions page.

const CATALOG_TIMEOUT_MS = 12000
const TOGGLE_TIMEOUT_MS = 13 * 60 * 1000

function tone(status) {
  if (status === 'healthy' || status === 'enabled' || status === 'cli_installed') return 'is-good'
  if (['unhealthy', 'down', 'error'].includes(status)) return 'is-bad'
  if (['degraded', 'starting', 'restarting', 'installing', 'setting_up'].includes(status)) return 'is-busy'
  return ''
}

const label = status => (status || 'unknown').replaceAll('_', ' ')

// Mirrors ExtensionCard's isToggleable in pages/Extensions.jsx.
export function canToggle(ext) {
  const status = ext.status || 'not_installed'
  const managedBuiltin = ext.source === 'core' && ext.library_manageable === true
  return (ext.source === 'user' || (managedBuiltin && ext.library_selected === true))
    && ['enabled', 'cli_installed', 'disabled', 'error', 'stopped', 'unhealthy'].includes(status)
}

async function detail(response, fallback) {
  const body = await response.json().catch(() => ({}))
  const value = body.detail
  if (value?.missing_dependencies || value?.missing_settings || value?.fields) {
    return 'This needs more setup. Finish it on the Extensions page.'
  }
  if (typeof value === 'string') return value
  return value?.message || fallback
}

export default function RemoteControl({ status, loading }) {
  const { session, signOut } = useDashboardSession()
  const [catalog, setCatalog] = useState(null)
  const [catalogError, setCatalogError] = useState('')
  const [busy, setBusy] = useState(null)
  const [message, setMessage] = useState(null)
  const mounted = useRef(true)
  useEffect(() => () => { mounted.current = false }, [])

  const loadCatalog = useCallback(async () => {
    try {
      const response = await fetch('/api/extensions/catalog', { cache: 'no-store', signal: AbortSignal.timeout(CATALOG_TIMEOUT_MS) })
      if (!response.ok) throw new Error(`HTTP ${response.status}`)
      const body = await response.json()
      if (mounted.current) { setCatalog(body); setCatalogError('') }
    } catch {
      if (mounted.current) setCatalogError('Could not load extensions.')
    }
  }, [])

  useEffect(() => { loadCatalog() }, [loadCatalog])

  const toggle = async (ext) => {
    // Same choice as the Extensions page toggle: only a disabled one starts.
    const action = ext.status === 'disabled' ? 'enable' : 'disable'
    setBusy(ext.id)
    setMessage(null)
    try {
      const response = await fetch(`/api/extensions/${encodeURIComponent(ext.id)}/${action}`, {
        method: 'POST', signal: AbortSignal.timeout(TOGGLE_TIMEOUT_MS),
      })
      if (!response.ok) throw new Error(await detail(response, `Could not ${action === 'enable' ? 'start' : 'stop'} ${ext.name || ext.id}.`))
      const body = await response.json().catch(() => ({}))
      if (action === 'enable' && Array.isArray(body.failed_services) && body.failed_services.includes(ext.id)) {
        throw new Error(`${ext.name || ext.id} did not start. Check it on the Extensions page.`)
      }
      if (mounted.current) setMessage({ text: `${ext.name || ext.id} ${action === 'enable' ? 'is starting' : 'stopped'}.` })
    } catch (err) {
      if (mounted.current) setMessage({ error: true, text: err?.name === 'TimeoutError' ? 'ODS took too long to answer.' : err.message })
    } finally {
      if (mounted.current) setBusy(null)
      loadCatalog()
    }
  }

  const services = (status?.services || []).filter(service => service.status !== 'not_deployed')
  const online = services.filter(service => service.status === 'healthy').length
  const toggleable = (catalog?.extensions || []).filter(canToggle)
  const agentOffline = catalog?.agent_available === false

  return (
    <main className="remote-view" aria-label="ODS remote">
      <header className="remote-view-header">
        <div>
          <h1>ODS remote</h1>
          <p>{loading ? 'Checking services…' : services.length ? `${online} of ${services.length} services online` : 'No service status yet'}</p>
        </div>
        <button className="remote-view-button" onClick={loadCatalog} aria-label="Refresh">
          <RefreshCw size={16} className="mx-auto" />
        </button>
      </header>

      <Link to="/" className="remote-view-portal"><MessageSquare size={20} aria-hidden="true" />Open Portal</Link>

      {message && <p role={message.error ? 'alert' : 'status'} className={`remote-view-message ${message.error ? 'is-error' : ''}`}>{message.text}</p>}

      <section className="remote-view-section" aria-labelledby="remote-services">
        <h2 id="remote-services">Services</h2>
        <div className="remote-view-list">
          {services.map((service, index) => (
            <div className="remote-view-row" key={service.id || service.name || index}>
              <span className={`remote-view-dot ${tone(service.status)}`} aria-hidden="true" />
              <span><strong>{service.name || service.id}</strong><small>{label(service.status)}</small></span>
            </div>
          ))}
          {!services.length && <p className="remote-view-empty">{loading ? 'Loading…' : 'No service status available.'}</p>}
        </div>
      </section>

      <section className="remote-view-section" aria-labelledby="remote-extensions">
        <h2 id="remote-extensions">Start and stop</h2>
        {agentOffline && <p className="remote-view-message is-error">The ODS host agent is offline, so services cannot be started or stopped right now.</p>}
        <div className="remote-view-list">
          {toggleable.map(ext => {
            const running = ext.status !== 'disabled'
            return (
              <div className="remote-view-row" key={ext.id}>
                <span className={`remote-view-dot ${tone(ext.status)}`} aria-hidden="true" />
                <span><strong>{ext.name || ext.id}</strong><small>{running && ext.status !== 'enabled' ? label(ext.status) : running ? 'running' : 'stopped'}</small></span>
                <button className="remote-view-button" disabled={!!busy || agentOffline} onClick={() => toggle(ext)}
                  aria-label={`${running ? 'Stop' : 'Start'} ${ext.name || ext.id}`}>
                  {busy === ext.id ? <Loader2 size={16} className="mx-auto animate-spin" /> : running ? 'Stop' : 'Start'}
                </button>
              </div>
            )
          })}
          {!toggleable.length && <p className="remote-view-empty">{catalogError || (catalog ? 'No extensions to start or stop.' : 'Loading…')}</p>}
        </div>
      </section>

      <footer className="remote-view-footer">
        <Link to="/dashboard">Full dashboard</Link>
        {session && <button type="button" onClick={signOut}>Sign out this phone</button>}
      </footer>
    </main>
  )
}
