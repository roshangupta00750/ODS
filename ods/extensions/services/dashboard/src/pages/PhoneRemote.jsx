import { useCallback, useEffect, useState } from 'react'
import { AlertCircle, Loader2, LogOut, QrCode, RefreshCw, Smartphone, Wifi, WifiOff } from 'lucide-react'
import './invites.css'
import './phone-remote.css'

// Owner page for the phone remote. Network access itself is turned on and off
// on the ODS machine (`ods remote on|off`): the dashboard has no safe way to
// rebind its own listener. Pair links come from /api/remote/pair; their
// one-time token lives only in the QR code's URL fragment and this page's
// memory, never in storage or logs. nginx adds the API key to /api/ calls.

const ERROR_FALLBACK = 'ODS could not answer. Check that it is running, then try again.'

async function requestJson(url, init) {
  const response = await fetch(url, { cache: 'no-store', ...init })
  const body = await response.json().catch(() => ({}))
  if (!response.ok) throw new Error(typeof body.detail === 'string' ? body.detail : ERROR_FALLBACK)
  return body
}

function formatCountdown(seconds) {
  const safe = Math.max(0, Math.ceil(seconds))
  return `${Math.floor(safe / 60)}:${String(safe % 60).padStart(2, '0')}`
}

function svgDataUrl(svg) {
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`
}

export default function PhoneRemote() {
  const [status, setStatus] = useState(null)
  const [error, setError] = useState('')
  const [loading, setLoading] = useState(true)
  const [pair, setPair] = useState(null)
  const [pairing, setPairing] = useState(false)
  const [now, setNow] = useState(Date.now)
  const [confirmSignOut, setConfirmSignOut] = useState(false)
  const [signingOut, setSigningOut] = useState(false)
  const [notice, setNotice] = useState('')

  const refresh = useCallback(async () => {
    setLoading(true)
    try {
      setStatus(await requestJson('/api/remote/status'))
      setError('')
    } catch (err) {
      setError(err.message || ERROR_FALLBACK)
    } finally {
      setLoading(false)
    }
  }, [])

  useEffect(() => { refresh() }, [refresh])

  const remaining = pair ? (pair.expiresAt - now) / 1000 : 0
  useEffect(() => {
    if (!pair) return undefined
    const timer = setInterval(() => setNow(Date.now()), 1000)
    return () => clearInterval(timer)
  }, [pair])
  useEffect(() => {
    if (pair && remaining <= 0) {
      setPair(null)
      setNotice('That QR code expired. Pair again for a new one.')
    }
  }, [pair, remaining])

  const startPair = async () => {
    setPairing(true)
    setNotice('')
    setError('')
    try {
      const body = await requestJson('/api/remote/pair', { method: 'POST' })
      const started = Date.now()
      setNow(started)
      setPair({ url: body.url, qrSvg: body.qrSvg, expiresAt: started + (body.expiresIn || 600) * 1000 })
    } catch (err) {
      setPair(null)
      setError(err.message || ERROR_FALLBACK)
    } finally {
      setPairing(false)
    }
  }

  const signOutAll = async () => {
    setSigningOut(true)
    setNotice('')
    setError('')
    try {
      await requestJson('/api/auth/dashboard-session/revoke-all', { method: 'POST' })
      setPair(null)
      setNotice('Every phone and other signed-in browser was signed out. This browser stays signed in.')
    } catch (err) {
      setError(err.message || ERROR_FALLBACK)
    } finally {
      setSigningOut(false)
      setConfirmSignOut(false)
    }
  }

  const enabled = status?.enabled === true
  const minutes = Math.round((status?.linkTtlSeconds || 600) / 60)

  return (
    <div className="owner-access phone-remote">
      <div className="owner-access-heading">
        <div>
          <h1>Phone remote</h1>
          <p>Use ODS from a phone on the same Wi-Fi: check status, open Portal and start or stop services.</p>
        </div>
        <button onClick={refresh} disabled={loading} aria-label="Refresh phone remote status"
          className="p-2 text-theme-text-muted hover:text-theme-text hover:bg-theme-surface-hover rounded-lg transition-colors disabled:opacity-50">
          <RefreshCw size={20} className={loading ? 'animate-spin' : ''} />
        </button>
      </div>

      {error && (
        <div role="alert" className="my-4 text-red-400 text-xs flex items-start gap-2">
          <AlertCircle size={18} className="flex-shrink-0 mt-0.5" />
          <span>{error}</span>
        </div>
      )}

      {status && (
        <dl className="owner-access-summary" aria-label="Phone remote status">
          <div>
            <dt>Network access</dt>
            <dd className="phone-remote-state">{enabled ? <Wifi size={18} aria-hidden="true" /> : <WifiOff size={18} aria-hidden="true" />}{enabled ? 'On' : 'Off'}</dd>
          </div>
          <div className="min-w-0">
            <dt>Phone address</dt>
            <dd className="phone-remote-address">{enabled ? (status.url || 'Not detected yet') : '—'}</dd>
          </div>
        </dl>
      )}

      {status && !enabled && (
        <section className="owner-access-section" aria-labelledby="phone-remote-off">
          <div className="owner-access-section-heading">
            <WifiOff aria-hidden="true" />
            <div>
              <h2 id="phone-remote-off">Network access is off</h2>
              <p className="text-theme-text-muted">Only this computer can open the dashboard. To pair a phone, run this on the ODS machine:</p>
              <pre className="phone-remote-command"><code>{status.enableCommand || 'ods remote on'}</code></pre>
              <p className="text-theme-text-muted">It also shows a QR code to scan. Then reload this page.</p>
            </div>
          </div>
        </section>
      )}

      {enabled && (
        <section className="owner-access-section" aria-labelledby="phone-remote-pair">
          <div className="owner-access-section-heading">
            <Smartphone aria-hidden="true" />
            <div>
              <h2 id="phone-remote-pair">Pair a phone</h2>
              <p className="text-theme-text-muted">
                Scan the code with the phone's camera. It signs that phone in, works once and expires in {minutes} minutes.
                Do not share or screenshot it.
              </p>
            </div>
            <button className="owner-access-action" onClick={startPair} disabled={pairing}>
              {pairing ? <Loader2 size={14} className="animate-spin" /> : <QrCode size={14} />}
              {pair ? 'New QR code' : 'Pair a phone'}
            </button>
          </div>
          {pair && (
            <div className="phone-remote-qr">
              {pair.qrSvg
                ? <img src={svgDataUrl(pair.qrSvg)} alt="QR code that signs a phone in to ODS" width="224" height="224" />
                : <p className="text-theme-text-muted">QR codes are unavailable on this server. Open the link below on the phone.</p>}
              <p className="phone-remote-countdown" aria-live="polite">Expires in <strong>{formatCountdown(remaining)}</strong></p>
              <details className="phone-remote-link">
                <summary>Show the link instead</summary>
                <code>{pair.url}</code>
              </details>
            </div>
          )}
          {!status?.url && !pair && (
            <p className="owner-access-notice">
              <AlertCircle size={15} className="flex-shrink-0 mt-0.5" />
              <span>ODS does not know this machine's network address yet. Run <code>ods remote pair</code> on the ODS machine once.</span>
            </p>
          )}
        </section>
      )}

      {status && (
        <section className="owner-access-section" aria-labelledby="phone-remote-signout">
          <div className="owner-access-section-heading">
            <LogOut aria-hidden="true" />
            <div>
              <h2 id="phone-remote-signout">Sign out all phones</h2>
              <p className="text-theme-text-muted">Ends every dashboard sign-in on other devices and cancels unused QR codes. Your password stays the same.</p>
            </div>
            {!confirmSignOut ? (
              <button className="owner-access-action" onClick={() => setConfirmSignOut(true)}>Sign out all phones</button>
            ) : (
              <div className="phone-remote-confirm" role="group" aria-label="Confirm sign out all phones">
                <button className="owner-access-action" onClick={signOutAll} disabled={signingOut}>
                  {signingOut && <Loader2 size={14} className="animate-spin" />}Sign out all
                </button>
                <button className="owner-access-action" onClick={() => setConfirmSignOut(false)} disabled={signingOut}>Cancel</button>
              </div>
            )}
          </div>
        </section>
      )}

      {notice && <p role="status" className="owner-access-notice">{notice}</p>}

      <p className="owner-access-help">
        Network access is plain HTTP on your local network: use it only on Wi-Fi you trust.
        For access from outside your home, use Tailscale. Turn it off with <code>ods remote off</code>.
      </p>
    </div>
  )
}
