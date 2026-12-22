import assert from 'node:assert/strict'
import { describe, it } from 'node:test'
import { combineRgb } from '@companion-module/base'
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
		checkFeedbacks(ids) {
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

	it('covers all six program bus states with non-overlapping feedbacks, backwards-compatible options, and unified colors', () => {
		const { context, captured } = makeFakeContext()
		const instance = new OMTReceiverInstance(context)
		const sources = [
			{ id: 'bonjour:cam1._omt._tcp.local.', name: 'Cam 1' },
			{ id: 'bonjour:cam2._omt._tcp.local.', name: 'Cam 2' },
		]
		const setState = (state, source = null) => {
			instance.applyStatus({
				state,
				source,
				reason: null,
				sources,
				settings: { muted: false, quality: 'Default', fieldOrder: 'topFirst' },
			})
		}

		setState('offAir', null)

		// applyStatus checks all 7 feedbacks
		assert.deepEqual(captured.checkedFeedbacks.at(-1), [
			'program_source',
			'program_connecting',
			'program_holding',
			'program_suspended',
			'program_black',
			'program_off_air',
			'audio_muted',
		])

		// Optional-source dropdowns include (Any source) without affecting cut_source
		const expectedOptionalChoices = [
			{ id: '', label: '(Any source)' },
			{ id: 'Cam 1', label: 'Cam 1' },
			{ id: 'Cam 2', label: 'Cam 2' },
		]
		assert.deepEqual(captured.feedbacks.program_connecting.options[0].choices, expectedOptionalChoices)
		assert.deepEqual(captured.feedbacks.program_suspended.options[0].choices, expectedOptionalChoices)
		assert.deepEqual(captured.actions.cut_source.options[0].choices, [
			{ id: 'Cam 1', label: 'Cam 1' },
			{ id: 'Cam 2', label: 'Cam 2' },
		])

		const fbSource = captured.feedbacks.program_source.callback
		const fbConnecting = captured.feedbacks.program_connecting.callback
		const fbHolding = captured.feedbacks.program_holding.callback
		const fbSuspended = captured.feedbacks.program_suspended.callback
		const fbOffAir = captured.feedbacks.program_off_air.callback

		// State matrix across all 6 states
		const allStates = [
			['offAir', null],
			['black', null],
			['connecting', sources[0]],
			['onAir', sources[0]],
			['holding', sources[0]],
			['suspended', sources[0]],
		]

		for (const [state, source] of allStates) {
			setState(state, source)

			// program_off_air
			assert.equal(fbOffAir({ options: {} }), state === 'offAir', `program_off_air on ${state}`)

			// program_connecting
			assert.equal(fbConnecting({ options: {} }), state === 'connecting', `program_connecting any on ${state}`)
			assert.equal(
				fbConnecting({ options: { source: 'Cam 1' } }),
				state === 'connecting',
				`program_connecting Cam 1 on ${state}`
			)
			assert.equal(
				fbConnecting({ options: { source: 'Cam 2' } }),
				false,
				`program_connecting Cam 2 must stay off on ${state}`
			)

			// program_suspended
			assert.equal(fbSuspended({ options: {} }), state === 'suspended', `program_suspended any on ${state}`)
			assert.equal(
				fbSuspended({ options: { source: 'Cam 1' } }),
				state === 'suspended',
				`program_suspended Cam 1 on ${state}`
			)
			assert.equal(
				fbSuspended({ options: { source: 'Cam 2' } }),
				false,
				`program_suspended Cam 2 must stay off on ${state}`
			)

			// program_source: legacy saved preset { source, includeHolding: true } with no includeConnecting key
			assert.equal(
				fbSource({ options: { source: 'Cam 1', includeHolding: true } }),
				['connecting', 'onAir', 'holding'].includes(state),
				`legacy program_source on ${state}`
			)

			// program_source: missing includeHolding key preserves existing truthy behavior (excludes holding)
			assert.equal(
				fbSource({ options: { source: 'Cam 1' } }),
				['connecting', 'onAir'].includes(state),
				`program_source missing includeHolding on ${state}`
			)

			// program_source: single unchecked box cases
			assert.equal(
				fbSource({ options: { source: 'Cam 1', includeConnecting: false, includeHolding: true } }),
				['onAir', 'holding'].includes(state),
				`program_source includeConnecting=false on ${state}`
			)
			assert.equal(
				fbSource({ options: { source: 'Cam 1', includeConnecting: true, includeHolding: false } }),
				['connecting', 'onAir'].includes(state),
				`program_source includeHolding=false on ${state}`
			)

			// program_source: new preset options (onAir-only)
			assert.equal(
				fbSource({ options: { source: 'Cam 1', includeConnecting: false, includeHolding: false } }),
				state === 'onAir',
				`preset program_source onAir-only on ${state}`
			)

			// Non-active source stays off in all states
			assert.equal(
				fbHolding({ options: { source: 'Cam 2' } }),
				false,
				`program_holding Cam 2 must stay off on ${state}`
			)
		}

		// Preset structure and explicit style colors
		const cam1Preset = captured.presets['cut_bonjour_cam1__omt__tcp_local_']
		assert.equal(cam1Preset.style.bgcolor, combineRgb(30, 30, 30))
		assert.deepEqual(
			cam1Preset.feedbacks.map((fb) => ({ id: fb.feedbackId, options: fb.options, bgcolor: fb.style.bgcolor })),
			[
				{ id: 'program_connecting', options: { source: 'Cam 1' }, bgcolor: combineRgb(29, 78, 216) },
				{
					id: 'program_source',
					options: { source: 'Cam 1', includeConnecting: false, includeHolding: false },
					bgcolor: combineRgb(220, 38, 38),
				},
				{ id: 'program_holding', options: { source: 'Cam 1' }, bgcolor: combineRgb(217, 119, 6) },
				{ id: 'program_suspended', options: { source: 'Cam 1' }, bgcolor: combineRgb(109, 40, 217) },
			]
		)

		assert.equal(captured.presets.cut_black.style.bgcolor, combineRgb(30, 30, 30))
		assert.equal(captured.presets.cut_black.feedbacks[0].feedbackId, 'program_black')
		assert.equal(captured.presets.cut_black.feedbacks[0].style.bgcolor, combineRgb(220, 38, 38))

		assert.equal(captured.presets.disconnect_bus.style.bgcolor, combineRgb(30, 30, 30))
		assert.equal(captured.presets.disconnect_bus.feedbacks[0].feedbackId, 'program_off_air')
		assert.equal(captured.presets.disconnect_bus.feedbacks[0].style.bgcolor, combineRgb(71, 85, 105))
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
