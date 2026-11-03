import { fireEvent, screen, waitFor } from '@testing-library/react'
import { render } from '../test/test-utils'
import RemoteControl, { canToggle } from './RemoteControl' // eslint-disable-line no-unused-vars

const response = (body, status = 200) => ({ ok: status >= 200 && status < 300, status, json: async () => body })
const STATUS = { services: [
  { id: 'llama-server', name: 'llama-server', status: 'healthy' },
  { id: 'open-webui', name: 'Open WebUI', status: 'down' },
  { id: 'comfyui', name: 'ComfyUI', status: 'not_deployed' },
] }
const CATALOG = { agent_available: true, extensions: [
  { id: 'n8n', name: 'n8n', source: 'user', status: 'enabled' },
  { id: 'searxng', name: 'SearXNG', source: 'core', library_manageable: true, library_selected: true, status: 'disabled' },
  { id: 'dashboard', name: 'Dashboard', source: 'core', status: 'enabled' },
  { id: 'comfyui', name: 'ComfyUI', source: 'user', status: 'not_installed' },
] }

describe('RemoteControl', () => {
  afterEach(() => vi.restoreAllMocks())

  test('only offers start/stop for extensions the Extensions page can toggle', () => {
    expect(CATALOG.extensions.filter(canToggle).map(ext => ext.id)).toEqual(['n8n', 'searxng'])
  })

  test('lists service status, an Open Portal button and start/stop buttons', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => response(CATALOG))
    render(<RemoteControl status={STATUS} loading={false} />)
    expect(screen.getByRole('link', { name: /open portal/i })).toHaveAttribute('href', '/')
    expect(screen.getByText('1 of 2 services online')).toBeInTheDocument()
    expect(screen.getByText('Open WebUI')).toBeInTheDocument()
    expect(screen.queryByText('ComfyUI')).not.toBeInTheDocument()
    expect(await screen.findByRole('button', { name: 'Stop n8n' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Start SearXNG' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Dashboard/ })).not.toBeInTheDocument()
  })

  test('start and stop call the existing enable/disable API', async () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => {
      if (url === '/api/extensions/catalog') return response(CATALOG)
      return response({ message: 'ok' })
    })
    render(<RemoteControl status={STATUS} loading={false} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Start SearXNG' }))
    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith('/api/extensions/searxng/enable', expect.objectContaining({ method: 'POST' })))
    expect(await screen.findByRole('status')).toHaveTextContent('SearXNG is starting')
    fireEvent.click(screen.getByRole('button', { name: 'Stop n8n' }))
    await waitFor(() => expect(fetchMock).toHaveBeenCalledWith('/api/extensions/n8n/disable', expect.objectContaining({ method: 'POST' })))
  })

  test('sends setup-heavy starts to the Extensions page', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (url) => url === '/api/extensions/catalog'
      ? response(CATALOG)
      : response({ detail: { missing_dependencies: ['qdrant'] } }, 400))
    render(<RemoteControl status={STATUS} loading={false} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Start SearXNG' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('Extensions page')
  })
})
