import { act, fireEvent, screen, waitFor } from '@testing-library/react'
import { render } from '../test/test-utils'
import PhoneRemote from './PhoneRemote' // eslint-disable-line no-unused-vars

const response = (body, status = 200) => ({ ok: status >= 200 && status < 300, status, json: async () => body })
const ON = { enabled: true, bindAddress: '0.0.0.0', port: 3011, host: '192.168.1.20', url: 'http://192.168.1.20:3011/', enableCommand: 'ods remote on', linkTtlSeconds: 600 }
const OFF = { enabled: false, bindAddress: '127.0.0.1', port: 3011, host: null, url: null, enableCommand: 'ods remote on', linkTtlSeconds: 600 }
const PAIR = { url: 'http://192.168.1.20:3011/remote#ods-login=TOKEN', expiresIn: 600, qrSvg: '<svg xmlns="http://www.w3.org/2000/svg"></svg>' }

describe('PhoneRemote', () => {
  afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers() })

  test('shows the exact command while network access is off', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => response(OFF))
    render(<PhoneRemote />)
    expect(await screen.findByText('Network access is off')).toBeInTheDocument()
    expect(screen.getByText('ods remote on', { selector: 'code' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /pair a phone/i })).not.toBeInTheDocument()
  })

  test('pairs a phone with a QR code and a countdown that expires', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (url, init = {}) => {
      if (url === '/api/remote/status') return response(ON)
      if (url === '/api/remote/pair' && init.method === 'POST') return response(PAIR)
      throw new Error(`unexpected ${url}`)
    })
    render(<PhoneRemote />)
    expect(await screen.findByText('http://192.168.1.20:3011/')).toBeInTheDocument()
    vi.useFakeTimers({ shouldAdvanceTime: true })
    fireEvent.click(screen.getByRole('button', { name: /pair a phone/i }))
    const qr = await screen.findByAltText(/QR code that signs a phone in/)
    expect(qr.getAttribute('src')).toMatch(/^data:image\/svg\+xml/)
    expect(screen.getByText('10:00')).toBeInTheDocument()
    expect(fetchMock).toHaveBeenCalledWith('/api/remote/pair', expect.objectContaining({ method: 'POST' }))
    await act(async () => { vi.advanceTimersByTime(601_000) })
    await waitFor(() => expect(screen.queryByAltText(/QR code/)).not.toBeInTheDocument())
    expect(screen.getByText(/expired/i)).toBeInTheDocument()
  })

  test('shows the server reason when pairing is refused', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => url === '/api/remote/pair'
      ? response({ detail: 'ODS does not know this machine\'s network address yet.' }, 409)
      : response({ ...ON, url: null, host: null }))
    render(<PhoneRemote />)
    fireEvent.click(await screen.findByRole('button', { name: /pair a phone/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent('network address')
  })

  test('signs out all phones after confirmation and drops the shown QR code', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => {
      if (url === '/api/remote/status') return response(ON)
      if (url === '/api/remote/pair') return response(PAIR)
      if (url === '/api/auth/dashboard-session/revoke-all') return response({ revoked: true, session: false })
      throw new Error(`unexpected ${url}`)
    })
    render(<PhoneRemote />)
    fireEvent.click(await screen.findByRole('button', { name: /pair a phone/i }))
    await screen.findByAltText(/QR code/)
    fireEvent.click(screen.getByRole('button', { name: 'Sign out all phones' }))
    expect(fetchMock).not.toHaveBeenCalledWith('/api/auth/dashboard-session/revoke-all', expect.anything())
    fireEvent.click(screen.getByRole('button', { name: 'Sign out all' }))
    expect(await screen.findByRole('status')).toHaveTextContent('signed out')
    expect(fetchMock).toHaveBeenCalledWith('/api/auth/dashboard-session/revoke-all', expect.objectContaining({ method: 'POST' }))
    expect(screen.queryByAltText(/QR code/)).not.toBeInTheDocument()
  })
})
