import assert from 'node:assert/strict'
import { describe, it } from 'node:test'
import OMTReceiverInstance from '../src/main.js'

function makeFakeContext() {
	const captured = {
		actions: null,
		feedbacks: null,
		presetStructure: null,
		presets: null,
		variables: null,
		variableValues: {},
		status: null,
		checkedFeedbacks: [],
	}
	const context = {
		id: 'test-omtreceiver',
		label: 'Test OMT Receiver',
		_isInstanceContext: true,
		setActionDefinitions(actions) {
			captured.actions = actions
		},
		setFeedbackDefinitions(feedbacks) {
			captured.feedbacks = feedbacks
		},
		setPresetDefinitions(structure, presets) {
			captured.presetStructure = structure
			captured.presets = presets
		},
		setVariableDefinitions(variables) {
			captured.variables = variables
		},
		setVariableValues(values) {
			Object.assign(captured.variableValues, values)
		},
		checkFeedbacks(...ids) {
			captured.checkedFeedbacks.push(ids)
		},
		updateStatus(status, message) {
			captured.status = { status, message }
		},
	}
	return { context, captured }
}

function abortablePendingPromise(signal) {
	return new Promise((_resolve, reject) => {
		if (signal?.aborted) {
			reject(new DOMException('Aborted', 'AbortError'))
			return
		}
		signal?.addEventListener(
			'abort',
			() => reject(new DOMException('Aborted', 'AbortError')),
			{ once: true }
		)
	})
}

describe('OMTReceiverInstance', () => {
	it('scopes program_holding feedback optionally by source and configures presets per source', () => {
		const { context, captured } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)

		instance.applyStatus({
			state: 'holding',
			source: { id: 'bonjour:cam1._omt._tcp.local.', name: 'Cam 1' },
			reason: 'The source closed the connection.',
			sources: [
				{ id: 'bonjour:cam1._omt._tcp.local.', name: 'Cam 1' },
				{ id: 'bonjour:cam2._omt._tcp.local.', name: 'Cam 2' },
			],
			settings: { muted: false, quality: 'Default', fieldOrder: 'topFirst' },
		})

		const holdingDef = captured.feedbacks.program_holding
		assert.ok(holdingDef, 'program_holding feedback definition must exist')
		assert.equal(holdingDef.options[0].id, 'source')
		assert.deepEqual(holdingDef.options[0].choices, [
			{ id: '', label: '(Any source)' },
			{ id: 'Cam 1', label: 'Cam 1' },
			{ id: 'Cam 2', label: 'Cam 2' },
		])

		// cut_source choices must remain unaffected by (Any source).
		assert.deepEqual(captured.actions.cut_source.options[0].choices, [
			{ id: 'Cam 1', label: 'Cam 1' },
			{ id: 'Cam 2', label: 'Cam 2' },
		])

		// Empty / omitted source matches any holding source.
		assert.equal(holdingDef.callback({ options: {} }), true)
		assert.equal(holdingDef.callback({ options: { source: '' } }), true)

		// Scoped source matches only the holding source.
		assert.equal(holdingDef.callback({ options: { source: 'Cam 1' } }), true)
		assert.equal(holdingDef.callback({ options: { source: 'cam 1' } }), true)
		assert.equal(holdingDef.callback({ options: { source: 'Cam 2' } }), false)

		// Generated source presets pass their own source to program_holding.
		const cam1Preset = captured.presets['cut_bonjour_cam1__omt__tcp_local_']
		const cam2Preset = captured.presets['cut_bonjour_cam2__omt__tcp_local_']
		assert.ok(cam1Preset && cam2Preset, 'source presets must be generated')

		const cam1Holding = cam1Preset.feedbacks.find((fb) => fb.feedbackId === 'program_holding')
		const cam2Holding = cam2Preset.feedbacks.find((fb) => fb.feedbackId === 'program_holding')
		assert.deepEqual(cam1Holding.options, { source: 'Cam 1' })
		assert.deepEqual(cam2Holding.options, { source: 'Cam 2' })
	})

	it('exposes audio mute action, feedback, variable, and presets', async () => {
		const { context, captured } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)
		instance.config = { host: '127.0.0.1', port: 6490 }
		instance.updateDefinitions()

		// Feedback & variable track settings.muted
		instance.applyStatus({
			state: 'onAir',
			source: { id: 'bonjour:cam1._omt._tcp.local.', name: 'Cam 1' },
			reason: null,
			sources: [],
			settings: { muted: true, quality: 'Default', fieldOrder: 'topFirst' },
		})
		assert.equal(captured.feedbacks.audio_muted.callback({ options: {} }), true)
		assert.equal(captured.variableValues.audio_muted, true)

		instance.applyStatus({
			state: 'onAir',
			source: { id: 'bonjour:cam1._omt._tcp.local.', name: 'Cam 1' },
			reason: null,
			sources: [],
			settings: { muted: false, quality: 'Default', fieldOrder: 'topFirst' },
		})
		assert.equal(captured.feedbacks.audio_muted.callback({ options: {} }), false)
		assert.equal(captured.variableValues.audio_muted, false)

		// Single toggle preset exists under Audio section
		const audioSection = captured.presetStructure.find((s) => s.id === 'audio')
		assert.deepEqual(audioSection?.definitions, ['audio_mute_toggle'])
		assert.equal(captured.presets.audio_mute_toggle.steps[0].down[0].actionId, 'set_mute')
		assert.deepEqual(captured.presets.audio_mute_toggle.steps[0].down[0].options, { mode: 'toggle' })
		assert.equal(captured.presets.audio_mute_toggle.feedbacks[0].feedbackId, 'audio_muted')
		assert.equal(captured.presets.audio_mute, undefined)
		assert.equal(captured.presets.audio_unmute, undefined)

		// Action sends expected payloads to /api/v1/mute
		const sent = []
		instance.postCommand = async (path, body) => {
			sent.push({ path, body })
		}
		await captured.actions.set_mute.callback({ options: { mode: 'toggle' } })
		await captured.actions.set_mute.callback({ options: { mode: 'mute' } })
		await captured.actions.set_mute.callback({ options: { mode: 'unmute' } })
		assert.deepEqual(sent, [
			{ path: '/api/v1/mute', body: {} },
			{ path: '/api/v1/mute', body: { muted: true } },
			{ path: '/api/v1/mute', body: { muted: false } },
		])
	})

	it('triggers scheduleReconnect when fetch hangs past the SSE watchdog', async () => {
		const { context } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)
		instance.config = { host: '127.0.0.1', port: 6490 }
		instance.sseWatchdogMs = 50

		let reconnectCalls = 0
		const origSchedule = instance.scheduleReconnect.bind(instance)
		let resolveReconnect
		const reconnected = new Promise((r) => { resolveReconnect = r })
		instance.scheduleReconnect = () => {
			reconnectCalls += 1
			origSchedule()
			resolveReconnect()
		}

		const originalFetch = globalThis.fetch
		globalThis.fetch = (_url, options) => abortablePendingPromise(options?.signal)
		try {
			instance.connectSSE()
			await reconnected
			assert.equal(reconnectCalls, 1)
		} finally {
			globalThis.fetch = originalFetch
			await instance.destroy()
		}
	})

	it('triggers scheduleReconnect when SSE reader stalls past the watchdog', async () => {
		const { context } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)
		instance.config = { host: '127.0.0.1', port: 6490 }
		instance.sseWatchdogMs = 50

		let reconnectCalls = 0
		const origSchedule = instance.scheduleReconnect.bind(instance)
		let resolveReconnect
		const reconnected = new Promise((r) => { resolveReconnect = r })
		instance.scheduleReconnect = () => {
			reconnectCalls += 1
			origSchedule()
			resolveReconnect()
		}

		const originalFetch = globalThis.fetch
		globalThis.fetch = async (_url, options) => ({
			ok: true,
			status: 200,
			statusText: 'OK',
			body: {
				getReader() {
					return {
						read: () => abortablePendingPromise(options?.signal),
					}
				},
			},
		})
		try {
			instance.connectSSE()
			await reconnected
			assert.equal(reconnectCalls, 1)
		} finally {
			globalThis.fetch = originalFetch
			await instance.destroy()
		}
	})

	it('does not scheduleReconnect when stopSSE or destroy aborts intentionally', async () => {
		const { context } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)
		instance.config = { host: '127.0.0.1', port: 6490 }
		instance.sseWatchdogMs = 50

		let reconnectCalls = 0
		instance.scheduleReconnect = () => {
			reconnectCalls += 1
		}

		const originalFetch = globalThis.fetch
		globalThis.fetch = (_url, options) => abortablePendingPromise(options?.signal)
		try {
			instance.connectSSE()
			instance.stopSSE()
			await new Promise((r) => setTimeout(r, 80))
			assert.equal(reconnectCalls, 0)
		} finally {
			globalThis.fetch = originalFetch
			await instance.destroy()
		}
	})
})
