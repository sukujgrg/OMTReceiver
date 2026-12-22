import { InstanceBase, InstanceStatus, combineRgb } from '@companion-module/base'

export const UpgradeScripts = []

export default class OMTReceiverInstance extends InstanceBase {
	constructor(internal) {
		super(internal)
		this.config = { host: '', port: 6490 }
		this.abortController = null
		this.reconnectTimer = null
		this.reconnectAttempt = 0
		this.destroyed = false
		this.status = {
			state: 'offAir',
			source: null,
			reason: null,
			sources: [],
			settings: { muted: false, quality: 'Default', fieldOrder: 'topFirst' },
		}
		this.lastSourcesSignature = ''
	}

	async init(config) {
		this.destroyed = false
		this.config = this.normalizeConfig(config)
		this.initVariableDefinitions()
		this.updateDefinitions()
		this.updateVariables()
		this.connectSSE()
	}

	async configUpdated(config) {
		this.config = this.normalizeConfig(config)
		this.reconnectAttempt = 0
		this.connectSSE()
	}

	async destroy() {
		this.destroyed = true
		this.stopSSE()
	}

	getConfigFields() {
		return [
			{
				type: 'textinput',
				id: 'host',
				label: 'Apple TV IP Address or Hostname',
				width: 8,
				default: '',
			},
			{
				type: 'number',
				id: 'port',
				label: 'Control Port',
				width: 4,
				min: 1,
				max: 65535,
				default: 6490,
			},
		]
	}

	normalizeConfig(config) {
		const host = String(config?.host ?? '').trim()
		const parsedPort = Number(config?.port)
		const port = Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535 ? parsedPort : 6490
		return { host, port }
	}

	baseUrl() {
		const host = this.config.host.includes(':') && !this.config.host.startsWith('[')
			? `[${this.config.host}]`
			: this.config.host
		return `http://${host}:${this.config.port}`
	}

	stopSSE() {
		if (this.reconnectTimer) {
			clearTimeout(this.reconnectTimer)
			this.reconnectTimer = null
		}
		if (this.abortController) {
			this.abortController.abort()
			this.abortController = null
		}
	}

	connectSSE() {
		this.stopSSE()
		if (this.destroyed) return
		if (!this.config.host) {
			this.updateStatus(InstanceStatus.BadConfig, 'Set the Apple TV IP address or hostname')
			return
		}
		this.updateStatus(InstanceStatus.Connecting)
		const controller = new AbortController()
		this.abortController = controller
		this.runSSELoop(controller).catch((err) => {
			if (this.destroyed || controller.signal.aborted) return
			this.log('warn', `SSE stream error: ${err?.message ?? String(err)}`)
			this.scheduleReconnect()
		})
	}

	async runSSELoop(controller) {
		const response = await fetch(`${this.baseUrl()}/api/v1/events`, {
			headers: { Accept: 'text/event-stream' },
			signal: controller.signal,
		})
		if (!response.ok || !response.body) {
			throw new Error(`HTTP ${response.status} ${response.statusText}`)
		}
		this.reconnectAttempt = 0
		this.updateStatus(InstanceStatus.Ok)

		const reader = response.body.getReader()
		const decoder = new TextDecoder()
		let buffer = ''

		while (!this.destroyed && !controller.signal.aborted) {
			const { value, done } = await reader.read()
			if (done) break
			buffer += decoder.decode(value, { stream: true })
			buffer = buffer.replace(/\r\n/g, '\n')
			let boundary = buffer.indexOf('\n\n')
			while (boundary !== -1) {
				const rawEvent = buffer.slice(0, boundary)
				buffer = buffer.slice(boundary + 2)
				this.processSSEBlock(rawEvent)
				boundary = buffer.indexOf('\n\n')
			}
		}

		if (!this.destroyed && !controller.signal.aborted) {
			this.scheduleReconnect()
		}
	}

	scheduleReconnect() {
		if (this.destroyed) return
		this.updateStatus(InstanceStatus.Disconnected, 'Reconnecting to Apple TV…')
		this.reconnectAttempt = Math.min(this.reconnectAttempt + 1, 5)
		const delayMs = Math.min(1000 * 2 ** (this.reconnectAttempt - 1), 10000)
		this.reconnectTimer = setTimeout(() => {
			this.reconnectTimer = null
			this.connectSSE()
		}, delayMs)
	}

	processSSEBlock(block) {
		let eventName = 'message'
		const dataLines = []
		for (const line of block.split('\n')) {
			if (!line || line.startsWith(':')) continue
			if (line.startsWith('event:')) {
				eventName = line.slice(6).trim()
			} else if (line.startsWith('data:')) {
				dataLines.push(line.slice(5).trimStart())
			}
		}
		if (eventName === 'status' && dataLines.length > 0) {
			try {
				const parsed = JSON.parse(dataLines.join('\n'))
				this.applyStatus(parsed)
			} catch (err) {
				this.log('warn', `Failed to parse status event: ${err?.message ?? String(err)}`)
			}
		}
	}

	applyStatus(nextStatus) {
		this.status = {
			state: nextStatus?.state ?? 'offAir',
			source: nextStatus?.source ?? null,
			reason: nextStatus?.reason ?? null,
			sources: Array.isArray(nextStatus?.sources) ? nextStatus.sources : [],
			settings: nextStatus?.settings ?? this.status.settings,
		}
		const signature = JSON.stringify(this.status.sources)
		if (signature !== this.lastSourcesSignature) {
			this.lastSourcesSignature = signature
			this.updateDefinitions()
		}
		this.updateVariables()
		this.checkFeedbacks('program_source', 'program_holding', 'program_black')
	}

	sourceChoices() {
		const choices = this.status.sources.map((src) => ({
			id: src.name,
			label: src.name,
		}))
		if (choices.length === 0) {
			choices.push({ id: '', label: '(No discovered sources — enter name or host:port)' })
		}
		return choices
	}

	matchesProgramSource(query) {
		const current = this.status.source
		const target = String(query ?? '').trim()
		if (!current || !target) return false
		if (current.id === target || current.name === target) return true
		if (current.name.toLowerCase() === target.toLowerCase()) return true
		const normalizedManual = target.replace(/^omt:\/\//i, '').toLowerCase()
		if (current.id.toLowerCase() === `manual:${normalizedManual}`) return true
		if (current.name.toLowerCase() === normalizedManual) return true
		return false
	}

	initVariableDefinitions() {
		this.setVariableDefinitions({
			program_state: { name: 'Program Bus State' },
			program_source: { name: 'Program Bus Source' },
			hold_reason: { name: 'Hold / Suspend Reason' },
		})
	}

	updateVariables() {
		this.setVariableValues({
			program_state: this.status.state ?? 'offAir',
			program_source: this.status.source?.name ?? '',
			hold_reason: this.status.reason ?? '',
		})
	}

	updateDefinitions() {
		const choices = this.sourceChoices()
		const defaultChoice = choices[0]?.id ?? ''

		this.setActionDefinitions({
			cut_source: {
				name: 'Cut to OMT Source',
				options: [
					{
						type: 'dropdown',
						id: 'source',
						label: 'Source (Name, ID, or host:port)',
						default: defaultChoice,
						choices,
						allowCustom: true,
					},
				],
				callback: async (action) => {
					const source = String(action.options.source ?? '').trim()
					if (!source) return
					await this.postCommand('/api/v1/cut', { source })
				},
			},
			cut_black: {
				name: 'Cut to Black',
				options: [],
				callback: async () => {
					await this.postCommand('/api/v1/black', {})
				},
			},
			disconnect: {
				name: 'Disconnect Program Bus',
				options: [],
				callback: async () => {
					await this.postCommand('/api/v1/disconnect', {})
				},
			},
		})

		this.setFeedbackDefinitions({
			program_source: {
				type: 'boolean',
				name: 'Program Source Active',
				description: 'Highlights when the chosen OMT source is active on the program bus.',
				defaultStyle: {
					bgcolor: combineRgb(255, 0, 0),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'source',
						label: 'Source (Name, ID, or host:port)',
						default: defaultChoice,
						choices,
						allowCustom: true,
					},
					{
						type: 'checkbox',
						id: 'includeHolding',
						label: 'Include holding state (source loss)',
						default: true,
					},
				],
				callback: (feedback) => {
					const state = this.status.state
					const activeStates = feedback.options.includeHolding
						? ['connecting', 'onAir', 'holding']
						: ['connecting', 'onAir']
					if (!activeStates.includes(state)) return false
					return this.matchesProgramSource(feedback.options.source)
				},
			},
			program_holding: {
				type: 'boolean',
				name: 'Program Bus Holding (Source Loss)',
				description: 'Highlights when the program bus is holding on blank black while reconnecting.',
				defaultStyle: {
					bgcolor: combineRgb(217, 119, 6),
					color: combineRgb(255, 255, 255),
				},
				options: [],
				callback: () => this.status.state === 'holding',
			},
			program_black: {
				type: 'boolean',
				name: 'Program Bus Black',
				description: 'Highlights when the program bus is intentionally parked on clean black.',
				defaultStyle: {
					bgcolor: combineRgb(255, 0, 0),
					color: combineRgb(255, 255, 255),
				},
				options: [],
				callback: () => this.status.state === 'black',
			},
		})

		const presets = {}
		const sourcePresetIds = []
		for (const src of this.status.sources) {
			const safeKey = `cut_${src.id.replace(/[^a-zA-Z0-9_-]/g, '_')}`
			sourcePresetIds.push(safeKey)
			presets[safeKey] = {
				type: 'simple',
				name: `Cut: ${src.name}`,
				style: {
					text: src.name,
					size: 'auto',
					color: combineRgb(255, 255, 255),
					bgcolor: combineRgb(30, 30, 30),
				},
				steps: [
					{
						down: [
							{
								actionId: 'cut_source',
								options: { source: src.name },
							},
						],
						up: [],
					},
				],
				feedbacks: [
					{
						feedbackId: 'program_source',
						options: { source: src.name, includeHolding: true },
						style: {
							bgcolor: combineRgb(255, 0, 0),
							color: combineRgb(255, 255, 255),
						},
					},
					{
						feedbackId: 'program_holding',
						options: {},
						style: {
							bgcolor: combineRgb(217, 119, 6),
							color: combineRgb(255, 255, 255),
						},
					},
				],
			}
		}

		presets.cut_black = {
			type: 'simple',
			name: 'Cut to Black',
			style: {
				text: 'BLACK',
				size: 'auto',
				color: combineRgb(255, 255, 255),
				bgcolor: combineRgb(20, 20, 20),
			},
			steps: [
				{
					down: [{ actionId: 'cut_black', options: {} }],
					up: [],
				},
			],
			feedbacks: [
				{
					feedbackId: 'program_black',
					options: {},
					style: {
						bgcolor: combineRgb(255, 0, 0),
						color: combineRgb(255, 255, 255),
					},
				},
			],
		}

		presets.disconnect_bus = {
			type: 'simple',
			name: 'Disconnect (Off Air)',
			style: {
				text: 'OFF AIR',
				size: 'auto',
				color: combineRgb(255, 255, 255),
				bgcolor: combineRgb(60, 20, 20),
			},
			steps: [
				{
					down: [{ actionId: 'disconnect', options: {} }],
					up: [],
				},
			],
			feedbacks: [],
		}

		const structure = []
		if (sourcePresetIds.length > 0) {
			structure.push({
				id: 'sources',
				name: 'Sources',
				definitions: sourcePresetIds,
			})
		}
		structure.push({
			id: 'program_bus',
			name: 'Program Bus',
			definitions: ['cut_black', 'disconnect_bus'],
		})

		this.setPresetDefinitions(structure, presets)
	}

	async postCommand(path, body) {
		if (!this.config.host) return
		try {
			const response = await fetch(`${this.baseUrl()}${path}`, {
				method: 'POST',
				headers: { 'Content-Type': 'application/json' },
				body: JSON.stringify(body),
			})
			if (!response.ok) {
				const text = await response.text()
				this.log('warn', `${path} failed (${response.status}): ${text}`)
				return
			}
			const updated = await response.json()
			this.applyStatus(updated)
		} catch (err) {
			this.log('error', `${path} request failed: ${err?.message ?? String(err)}`)
		}
	}
}
