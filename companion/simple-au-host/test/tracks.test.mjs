import assert from 'node:assert/strict'
import http from 'node:http'
import { mock, test } from 'node:test'

// Capture Companion registrations without opening an IPC connection or polling a live host.
let Module
mock.module('@companion-module/base', {
	namedExports: {
		InstanceBase: class {
			definitions = []
			setVariableDefinitions(items) { this.definitions.push(items.map(item => item.variableId)) }
			setVariableValues(values) { this.values = { ...this.values, ...values } }
			setActionDefinitions(actions) { this.actions = actions }
			setFeedbackDefinitions(feedbacks) { this.feedbacks = feedbacks }
			checkFeedbacks() {}
			updateStatus() {}
		},
		InstanceStatus: { Ok: 'ok', Disconnected: 'disconnected', UnknownError: 'unknown_error', AuthenticationFailure: 'authentication_failure' },
		combineRgb: () => 0,
		runEntrypoint: instance => { Module = instance },
	},
})
await import('../dist/main.js')

const track = {
	index: 1, name: 'Lead', inputPeakDB: -10.25, outputPeakDB: -120, inputTrimDB: 0.5,
	isMuted: true, isClipped: false, hasSignal: true,
}
const state = tracks => ({ tracks, tune: { stagedKey: {}, appliedKey: {} } })

test('track actions send fractional deltas, explicit mute and clear-all payloads', async () => {
	const host = new Module()
	host.updateActions()
	const sent = []
	host.postAction = async (path, body) => sent.push([path, body])
	const trim = host.actions.track_nudge_trim
	assert.equal(trim.options.find(option => option.id === 'deltaDB').step, 0.5)
	for (const deltaDB of ['-0.5', 0.5]) {
		await trim.callback({ options: { trackIndex: 2, deltaDB } })
	}
	await host.actions.track_set_mute.callback({ options: { trackIndex: 1, state: 'mute' } })
	await host.actions.track_set_mute.callback({ options: { trackIndex: 1, state: 'unmute' } })
	await host.actions.track_toggle_mute.callback({ options: { trackIndex: 1 } })
	await host.actions.track_clear_clip.callback({ options: { trackIndex: 0 } })
	assert.deepEqual(sent, [
		['/api/v1/actions/track/trim', { trackIndex: 2, deltaDB: -0.5 }],
		['/api/v1/actions/track/trim', { trackIndex: 2, deltaDB: 0.5 }],
		['/api/v1/actions/track/mute', { trackIndex: 1, muted: true }],
		['/api/v1/actions/track/mute', { trackIndex: 1, muted: false }],
		['/api/v1/actions/track/mute', { trackIndex: 1, toggle: true }],
		['/api/v1/actions/track/clear-clip', {}],
	])
})

test('failed polls clear stale values but preserve definitions until a real show change', async () => {
	const host = new Module()
	host.requestJson = async () => ({ body: state([track]) })
	await host.pollState()
	assert.equal(host.values.track_1_input_db, '-10.3 dB')
	assert.equal(host.values.track_1_output_db, '-inf dB')
	assert.equal(host.values.track_1_trim_db, '+0.5 dB')
	assert.equal(host.definitions.length, 1)
	const names = host.definitions[0].filter(name => name.startsWith('track_1_'))
	assert.equal(names.length, 7)
	host.requestJson = async () => { throw new Error('timeout') }
	await host.pollState()
	for (const name of names) assert.equal(host.values[name], '')
	host.requestJson = async () => ({ body: state([track]) })
	await host.pollState()
	assert.equal(host.values.track_1_muted, 'true')
	assert.equal(host.definitions.length, 1)
	host.requestJson = async () => ({ body: state([]) })
	await host.pollState()
	assert.equal(host.definitions.length, 2)
	assert.ok(!host.definitions[1].includes('track_1_name'))
})

test('track feedback uses one-based indexes and fails closed on missing tracks', () => {
	const host = new Module()
	host.updateFeedbacks()
	host.state = state([track, { ...track, index: 2, isMuted: false, isClipped: true }])
	const check = (name, trackIndex) => host.feedbacks[name].callback({ options: { trackIndex } })
	assert.equal(check('track_muted', 1), true)
	assert.equal(check('track_muted', 2), false)
	assert.equal(check('track_clip', 2), true)
	assert.equal(check('track_signal_present', 3), false)
	host.state = null
	assert.equal(check('track_muted', 1), false)
})

test('sends the access token and reports a rejected token as an authentication failure', async (t) => {
	const server = http.createServer((request, response) => {
		const ok = request.headers.authorization === 'Bearer secret'
		response.writeHead(ok ? 200 : 401, { 'Content-Type': 'application/json' })
		response.end(JSON.stringify(ok ? state([track]) : { ok: false, message: 'no' }))
	})
	await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
	t.after(() => server.close())
	const host = new Module()
	const statuses = []
	host.updateStatus = status => statuses.push(status)
	const config = { host: '127.0.0.1', port: server.address().port }
	for (const token of [' secret ', 'wrong', '', undefined]) {
		host.config = { ...config, token }
		await host.pollState()
	}
	assert.deepEqual(statuses, ['ok', ...Array(3).fill('authentication_failure')])

	statuses.length = 0
	host.log = () => {}
	await host.postAction('/api/v1/actions/tune/panic')
	assert.deepEqual(statuses, ['authentication_failure', 'authentication_failure'])
})
