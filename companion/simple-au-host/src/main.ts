import {
	combineRgb,
	InstanceBase,
	InstanceStatus,
	runEntrypoint,
	type SomeCompanionConfigField,
} from '@companion-module/base'
import http from 'node:http'
import https from 'node:https'

interface ModuleConfig {
	host: string
	port: number
	token?: string
}

interface SimpleAUHostKeyState {
	scaleMode: string
	noteLetter: string
	accidental: string
	title: string
	rootTitle: string
}

interface SimpleAUHostTuneState {
	isEnabled: boolean
	configuredInsertCount: number
	canApplyStagedKey: boolean
	stagedKey: SimpleAUHostKeyState
	appliedKey: SimpleAUHostKeyState
	selectedSongTitle: string | null
	selectedSongIndex: number | null
	songCount: number
	previousSongKey: SimpleAUHostKeyState | null
	nextSongKey: SimpleAUHostKeyState | null
	canSelectPreviousSong: boolean
	canSelectNextSong: boolean
}

interface SimpleAUHostTrackState {
	id: string
	index: number
	name: string
	layout: string
	isEnabled: boolean
	isMuted: boolean
	inputTrimDB: number
	inputPeakDB: number
	outputPeakDB: number
	inputChannelPeaksDB: number[]
	outputChannelPeaksDB: number[]
	hasSignal: boolean
	isClipped: boolean
	inputClipped: boolean
	outputClipped: boolean
}

interface SimpleAUHostState {
	apiVersion: number
	appMode: string
	timestamp: string
	sessionName: string
	statusMessage: string
	isRunning: boolean
	recording?: { active: boolean; duration: string; error?: string }
	tune: SimpleAUHostTuneState
	tracks?: SimpleAUHostTrackState[]
}

interface SimpleAUHostCommandResponse {
	ok: boolean
	message: string
	state: SimpleAUHostState
}

interface ModuleHttpResponse<T> {
	statusCode: number
	body: T
}

const ROOT_CHOICES = [
	{ id: 'c', label: 'C' },
	{ id: 'c#', label: 'C#' },
	{ id: 'db', label: 'Db' },
	{ id: 'd', label: 'D' },
	{ id: 'd#', label: 'D#' },
	{ id: 'eb', label: 'Eb' },
	{ id: 'e', label: 'E' },
	{ id: 'f', label: 'F' },
	{ id: 'f#', label: 'F#' },
	{ id: 'gb', label: 'Gb' },
	{ id: 'g', label: 'G' },
	{ id: 'g#', label: 'G#' },
	{ id: 'ab', label: 'Ab' },
	{ id: 'a', label: 'A' },
	{ id: 'a#', label: 'A#' },
	{ id: 'bb', label: 'Bb' },
	{ id: 'b', label: 'B' },
]

const NOTE_LETTER_CHOICES = [
	{ id: 'c', label: 'C' },
	{ id: 'd', label: 'D' },
	{ id: 'e', label: 'E' },
	{ id: 'f', label: 'F' },
	{ id: 'g', label: 'G' },
	{ id: 'a', label: 'A' },
	{ id: 'b', label: 'B' },
]

const ACCIDENTAL_CHOICES = [
	{ id: 'flat', label: 'Flat' },
	{ id: 'natural', label: 'Natural' },
	{ id: 'sharp', label: 'Sharp' },
]

const SCALE_CHOICES = [
	{ id: 'chromatic', label: 'Chromatic' },
	{ id: 'major', label: 'Major' },
	{ id: 'minor', label: 'Minor' },
]

function capitalizeLabel(value: string | null | undefined): string {
	if (!value) {
		return ''
	}

	return value.charAt(0).toUpperCase() + value.slice(1)
}

function formatNoteLetter(value: string | null | undefined): string {
	return value ? value.toUpperCase() : ''
}

function optionString(value: unknown): string {
	return typeof value === 'string' ? value : ''
}

function optionNumber(value: unknown, fallback: number): number {
	if (typeof value === 'number' && Number.isFinite(value)) {
		return value
	}
	if (typeof value === 'string' && value.trim() !== '') {
		const parsed = Number(value)
		if (Number.isFinite(parsed)) {
			return parsed
		}
	}
	return fallback
}

function formatMeterDB(value: number | null | undefined): string {
	if (typeof value !== 'number' || !Number.isFinite(value) || value <= -119.5) {
		return '-inf dB'
	}
	return `${value.toFixed(1)} dB`
}

function formatTrimDB(value: number | null | undefined): string {
	if (typeof value !== 'number' || !Number.isFinite(value)) {
		return '0.0 dB'
	}
	const sign = value > 0 ? '+' : ''
	return `${sign}${value.toFixed(1)} dB`
}

function trackByIndex(state: SimpleAUHostState | null, trackIndex: number): SimpleAUHostTrackState | undefined {
	if (!state?.tracks || !Number.isInteger(trackIndex) || trackIndex < 1) {
		return undefined
	}
	return state.tracks.find((track) => track.index === trackIndex) ?? state.tracks[trackIndex - 1]
}

function keyMatches(
	key: SimpleAUHostKeyState | null | undefined,
	root: string,
	scaleMode: string
): boolean {
	if (!key) {
		return false
	}

	return `${key.noteLetter}${key.accidental === 'natural' ? '' : key.accidental === 'sharp' ? '#' : 'b'}` === root
		&& key.scaleMode === scaleMode
}

class UnauthorizedError extends Error {
	constructor() {
		super('Access token missing or wrong. Copy it from Setup > Companion in SimpleAUHost.')
	}
}

class SimpleAUHostModule extends InstanceBase<ModuleConfig> {
	private static readonly requestTimeoutMs = 3000
	private static readonly pollIntervalMs = 250
	private static readonly maximumResponseBytes = 256 * 1024

	config: ModuleConfig = {
		host: '127.0.0.1',
		port: 52719,
	}
	state: SimpleAUHostState | null = null
	pollTimer: NodeJS.Timeout | null = null
	private activePollRequests = new Set<http.ClientRequest>()
	private activeActionRequests = new Set<http.ClientRequest>()
	private configGeneration = 0
	private requestSequence = 0
	private lastCommittedActionSequence = 0
	private isPolling = false
	private isDestroyed = false
	private lastPublishedVariablesKey: string | null = null
	private publishedTrackVariableCount = 0

	async init(config: ModuleConfig): Promise<void> {
		this.isDestroyed = false
		this.config = config
		this.updateActions()
		this.updateFeedbacks()
		this.updateVariableDefinitions()
		this.updateVariableValues(true)
		this.startPolling()
	}

	async destroy(): Promise<void> {
		this.isDestroyed = true
		this.stopPolling(true)
	}

	async configUpdated(config: ModuleConfig): Promise<void> {
		this.config = config
		this.lastPublishedVariablesKey = null
		this.startPolling()
	}

	getConfigFields(): SomeCompanionConfigField[] {
		return [
			{
				type: 'textinput',
				id: 'host',
				label: 'SimpleAUHost Host',
				width: 8,
				default: '127.0.0.1',
			},
			{
				type: 'number',
				id: 'port',
				label: 'SimpleAUHost Port',
				width: 4,
				min: 1,
				max: 65535,
				default: 52719,
			},
			{
				type: 'textinput',
				id: 'token',
				label: 'Access Token (only when SimpleAUHost runs on another computer)',
				tooltip: 'Copy it from Setup > Companion in SimpleAUHost.',
				width: 12,
				default: '',
			},
		]
	}

	private updateActions(): void {
		this.setActionDefinitions({
			start_recording: {
				name: 'Start Recording',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/recording/start')
				},
			},
			stop_recording: {
				name: 'Stop Recording',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/recording/stop')
				},
			},
			set_enabled: {
				name: 'Set Tune On/Off',
				options: [
					{
						type: 'dropdown',
						id: 'enabled',
						label: 'State',
						default: 'on',
						choices: [
							{ id: 'on', label: 'On' },
							{ id: 'off', label: 'Off' },
						],
					},
				],
				callback: async (event) => {
					await this.postAction('/api/v1/actions/tune/enabled', {
						enabled: event.options.enabled === 'on',
					})
				},
			},
			toggle_enabled: {
				name: 'Toggle Tune On/Off',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/tune/toggle-enabled')
				},
			},
			set_staged_key: {
				name: 'Set Staged Key',
				options: [
					{
						type: 'dropdown',
						id: 'root',
						label: 'Root',
						default: 'c',
						choices: ROOT_CHOICES,
					},
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: async (event) => {
					await this.postAction('/api/v1/actions/tune/staged-key', {
						root: event.options.root,
						scaleMode: event.options.scaleMode,
					})
				},
			},
			set_note_letter: {
				name: 'Set Note Letter',
				options: [
					{
						type: 'dropdown',
						id: 'noteLetter',
						label: 'Note Letter',
						default: 'c',
						choices: NOTE_LETTER_CHOICES,
					},
				],
				callback: async (event) => {
					await this.postAction('/api/v1/actions/tune/note-letter', {
						noteLetter: event.options.noteLetter,
					})
				},
			},
			set_accidental: {
				name: 'Set Accidental',
				options: [
					{
						type: 'dropdown',
						id: 'accidental',
						label: 'Accidental',
						default: 'natural',
						choices: ACCIDENTAL_CHOICES,
					},
				],
				callback: async (event) => {
					await this.postAction('/api/v1/actions/tune/accidental', {
						accidental: event.options.accidental,
					})
				},
			},
			set_scale_mode: {
				name: 'Set Scale Mode',
				options: [
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: async (event) => {
					await this.postAction('/api/v1/actions/tune/scale-mode', {
						scaleMode: event.options.scaleMode,
					})
				},
			},
			apply_staged_key: {
				name: 'Apply Staged Key',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/tune/apply')
				},
			},
			key_panic: {
				name: 'Key Panic',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/tune/panic')
				},
			},
			next_song: {
				name: 'Next Song',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/tune/step-song', { direction: 1 })
				},
			},
			previous_song: {
				name: 'Previous Song',
				options: [],
				callback: async () => {
					await this.postAction('/api/v1/actions/tune/step-song', { direction: -1 })
				},
			},
			track_set_mute: {
				name: 'Set Track Mute',
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
					{
						type: 'dropdown',
						id: 'state',
						label: 'Mute State',
						default: 'toggle',
						choices: [
							{ id: 'toggle', label: 'Toggle' },
							{ id: 'mute', label: 'Mute' },
							{ id: 'unmute', label: 'Unmute' },
						],
					},
				],
				callback: async (event) => {
					const trackIndex = Math.round(optionNumber(event.options.trackIndex, 1))
					const stateOption = optionString(event.options.state)
					if (stateOption === 'mute') {
						await this.postAction('/api/v1/actions/track/mute', { trackIndex, muted: true })
					} else if (stateOption === 'unmute') {
						await this.postAction('/api/v1/actions/track/mute', { trackIndex, muted: false })
					} else {
						await this.postAction('/api/v1/actions/track/mute', { trackIndex, toggle: true })
					}
				},
			},
			track_toggle_mute: {
				name: 'Toggle Track Mute',
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
				],
				callback: async (event) => {
					const trackIndex = Math.round(optionNumber(event.options.trackIndex, 1))
					await this.postAction('/api/v1/actions/track/mute', { trackIndex, toggle: true })
				},
			},
			track_nudge_trim: {
				name: 'Nudge Track Input Trim',
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
					{
						type: 'number',
						id: 'deltaDB',
						label: 'Trim Delta (dB)',
						step: 0.5,
						default: 1,
						min: -12,
						max: 12,
					},
				],
				callback: async (event) => {
					const trackIndex = Math.round(optionNumber(event.options.trackIndex, 1))
					const deltaDB = optionNumber(event.options.deltaDB, 1)
					await this.postAction('/api/v1/actions/track/trim', { trackIndex, deltaDB })
				},
			},
			track_clear_clip: {
				name: 'Clear Track Clip Indicator',
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (0 = All)',
						default: 0,
						min: 0,
						max: 64,
					},
				],
				callback: async (event) => {
					const trackIndex = Math.round(optionNumber(event.options.trackIndex, 0))
					await this.postAction('/api/v1/actions/track/clear-clip', trackIndex > 0 ? { trackIndex } : {})
				},
			},
		})
	}

	private updateFeedbacks(): void {
		this.setFeedbackDefinitions({
			recording_active: {
				name: 'Recording Active',
				type: 'boolean',
				defaultStyle: { bgcolor: combineRgb(196, 24, 48), color: combineRgb(255, 255, 255) },
				options: [],
				callback: () => this.state?.recording?.active ?? false,
			},
			recording_error: {
				name: 'Recording Error',
				type: 'boolean',
				defaultStyle: { bgcolor: combineRgb(255, 170, 0), color: combineRgb(0, 0, 0) },
				options: [],
				callback: () => Boolean(this.state?.recording?.error),
			},
			tune_enabled: {
				name: 'Tune Enabled',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(32, 128, 64),
					color: combineRgb(255, 255, 255),
				},
				options: [],
				callback: () => {
					return this.state?.tune.isEnabled ?? false
				},
			},
			engine_running: {
				name: 'Engine Running',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(0, 120, 212),
					color: combineRgb(255, 255, 255),
				},
				options: [],
				callback: () => {
					return this.state?.isRunning ?? false
				},
			},
			can_apply_staged_key: {
				name: 'Staged Key Differs From Applied Key',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(160, 96, 16),
					color: combineRgb(255, 255, 255),
				},
				options: [],
				callback: () => {
					return this.state?.tune.canApplyStagedKey ?? false
				},
			},
			staged_note_letter_is: {
				name: 'Staged Note Letter Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(0, 120, 212),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'noteLetter',
						label: 'Note Letter',
						default: 'c',
						choices: NOTE_LETTER_CHOICES,
					},
				],
				callback: (feedback) => {
					return this.state?.tune.stagedKey.noteLetter === optionString(feedback.options.noteLetter)
				},
			},
			staged_accidental_is: {
				name: 'Staged Accidental Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(160, 96, 16),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'accidental',
						label: 'Accidental',
						default: 'natural',
						choices: ACCIDENTAL_CHOICES,
					},
				],
				callback: (feedback) => {
					return this.state?.tune.stagedKey.accidental === optionString(feedback.options.accidental)
				},
			},
			staged_scale_mode_is: {
				name: 'Staged Scale Mode Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(32, 128, 64),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: (feedback) => {
					return this.state?.tune.stagedKey.scaleMode === optionString(feedback.options.scaleMode)
				},
			},
			active_key_is: {
				name: 'Active Key Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(96, 48, 160),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'root',
						label: 'Root',
						default: 'c',
						choices: ROOT_CHOICES,
					},
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: (feedback) => {
					return keyMatches(
						this.state?.tune.appliedKey,
						optionString(feedback.options.root),
						optionString(feedback.options.scaleMode)
					)
				},
			},
			previous_song_key_is: {
				name: 'Previous Song Key Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(140, 80, 0),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'root',
						label: 'Root',
						default: 'c',
						choices: ROOT_CHOICES,
					},
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: (feedback) => {
					return keyMatches(
						this.state?.tune.previousSongKey,
						optionString(feedback.options.root),
						optionString(feedback.options.scaleMode)
					)
				},
			},
			next_song_key_is: {
				name: 'Next Song Key Is',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(140, 0, 80),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'dropdown',
						id: 'root',
						label: 'Root',
						default: 'c',
						choices: ROOT_CHOICES,
					},
					{
						type: 'dropdown',
						id: 'scaleMode',
						label: 'Scale',
						default: 'major',
						choices: SCALE_CHOICES,
					},
				],
				callback: (feedback) => {
					return keyMatches(
						this.state?.tune.nextSongKey,
						optionString(feedback.options.root),
						optionString(feedback.options.scaleMode)
					)
				},
			},
			track_signal_present: {
				name: 'Track Signal Present',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(32, 128, 64),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
				],
				callback: (feedback) => {
					const trackIndex = Math.round(optionNumber(feedback.options.trackIndex, 1))
					return trackByIndex(this.state, trackIndex)?.hasSignal ?? false
				},
			},
			track_clip: {
				name: 'Track Clipping',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(200, 32, 32),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
				],
				callback: (feedback) => {
					const trackIndex = Math.round(optionNumber(feedback.options.trackIndex, 1))
					return trackByIndex(this.state, trackIndex)?.isClipped ?? false
				},
			},
			track_muted: {
				name: 'Track Muted',
				type: 'boolean',
				defaultStyle: {
					bgcolor: combineRgb(180, 40, 40),
					color: combineRgb(255, 255, 255),
				},
				options: [
					{
						type: 'number',
						id: 'trackIndex',
						label: 'Track Number (1-based)',
						default: 1,
						min: 1,
						max: 64,
					},
				],
				callback: (feedback) => {
					const trackIndex = Math.round(optionNumber(feedback.options.trackIndex, 1))
					return trackByIndex(this.state, trackIndex)?.isMuted ?? false
				},
			},
		})
	}

	private updateVariableDefinitions(): void {
		const trackCount = this.state?.tracks?.length ?? 0
		this.publishedTrackVariableCount = trackCount

		const definitions = [
			{ variableId: 'recording_active', name: 'Recording active flag' },
			{ variableId: 'recording_duration', name: 'Recording duration (HH:MM:SS)' },
			{ variableId: 'recording_error', name: 'Recording error message' },
			{ variableId: 'session_name', name: 'Current session name' },
			{ variableId: 'status_message', name: 'Current status message' },
			{ variableId: 'engine_running', name: 'Engine running flag' },
			{ variableId: 'tune_enabled', name: 'Tune enabled flag' },
			{ variableId: 'active_key_title', name: 'Currently active key title' },
			{ variableId: 'staged_key_title', name: 'Staged key title' },
			{ variableId: 'applied_key_title', name: 'Applied key title' },
			{ variableId: 'staged_note_letter', name: 'Staged note letter' },
			{ variableId: 'staged_scale_mode', name: 'Staged scale mode' },
			{ variableId: 'staged_accidental', name: 'Staged accidental' },
			{ variableId: 'selected_song_title', name: 'Selected song title' },
			{ variableId: 'previous_song_key_title', name: 'Previous song key title' },
			{ variableId: 'next_song_key_title', name: 'Next song key title' },
			{ variableId: 'song_position', name: 'Selected song position (1-based)' },
			{ variableId: 'song_count', name: 'Song count' },
			{ variableId: 'track_count', name: 'Track count' },
		]

		for (let i = 1; i <= trackCount; i++) {
			definitions.push(
				{ variableId: `track_${i}_name`, name: `Track ${i} name` },
				{ variableId: `track_${i}_input_db`, name: `Track ${i} input level (dBFS)` },
				{ variableId: `track_${i}_output_db`, name: `Track ${i} output level (dBFS)` },
				{ variableId: `track_${i}_trim_db`, name: `Track ${i} input trim (dB)` },
				{ variableId: `track_${i}_muted`, name: `Track ${i} muted flag` },
				{ variableId: `track_${i}_clipped`, name: `Track ${i} clip latched flag` },
				{ variableId: `track_${i}_signal`, name: `Track ${i} signal present flag` }
			)
		}

		this.setVariableDefinitions(definitions)
	}

	private updateVariableValues(force = false): void {
		const tracks = this.state?.tracks ?? []
		if (this.state && tracks.length !== this.publishedTrackVariableCount) {
			this.updateVariableDefinitions()
			force = true
		}

		const songPosition =
			this.state?.tune.selectedSongIndex !== null && this.state?.tune.selectedSongIndex !== undefined
				? String(this.state.tune.selectedSongIndex + 1)
				: ''

		const values: Record<string, string> = {
			session_name: this.state?.sessionName ?? '',
			status_message: this.state?.statusMessage ?? '',
			recording_active: this.state?.recording?.active ? 'true' : 'false',
			recording_duration: this.state?.recording?.duration ?? '00:00:00',
			recording_error: this.state?.recording?.error ?? '',
			engine_running: this.state?.isRunning ? 'true' : 'false',
			tune_enabled: this.state?.tune.isEnabled ? 'true' : 'false',
			active_key_title: this.state?.tune.appliedKey.title ?? '',
			staged_key_title: this.state?.tune.stagedKey.title ?? '',
			applied_key_title: this.state?.tune.appliedKey.title ?? '',
			staged_note_letter: formatNoteLetter(this.state?.tune.stagedKey.noteLetter),
			staged_scale_mode: capitalizeLabel(this.state?.tune.stagedKey.scaleMode),
			staged_accidental: capitalizeLabel(this.state?.tune.stagedKey.accidental),
			selected_song_title: this.state?.tune.selectedSongTitle ?? '',
			previous_song_key_title: this.state?.tune.previousSongKey?.title ?? '',
			next_song_key_title: this.state?.tune.nextSongKey?.title ?? '',
			song_position: songPosition,
			song_count: this.state ? String(this.state.tune.songCount) : '0',
			track_count: String(tracks.length),
		}

		// Keep button bindings through a failed poll, but clear stale meter and mute values.
		for (let n = 1; n <= this.publishedTrackVariableCount; n++) {
			const track = tracks[n - 1]
			if (!track) {
				for (const suffix of ['name', 'input_db', 'output_db', 'trim_db', 'muted', 'clipped', 'signal']) {
					values[`track_${n}_${suffix}`] = ''
				}
				continue
			}
			values[`track_${n}_name`] = track.name
			values[`track_${n}_input_db`] = formatMeterDB(track.inputPeakDB)
			values[`track_${n}_output_db`] = formatMeterDB(track.outputPeakDB)
			values[`track_${n}_trim_db`] = formatTrimDB(track.inputTrimDB)
			values[`track_${n}_muted`] = track.isMuted ? 'true' : 'false'
			values[`track_${n}_clipped`] = track.isClipped ? 'true' : 'false'
			values[`track_${n}_signal`] = track.hasSignal ? 'true' : 'false'
		}

		const nextKey = JSON.stringify(values)
		if (!force && nextKey === this.lastPublishedVariablesKey) {
			return
		}
		this.lastPublishedVariablesKey = nextKey
		this.setVariableValues(values)
		this.checkFeedbacks()
	}

	private startPolling(): void {
		this.stopPolling()
		const generation = this.configGeneration
		void this.runPollLoop(generation)
	}

	private stopPolling(cancelActions = false): void {
		this.configGeneration += 1
		if (this.pollTimer) {
			clearTimeout(this.pollTimer)
			this.pollTimer = null
		}
		for (const request of Array.from(this.activePollRequests)) {
			request.destroy(new Error('Request cancelled.'))
		}
		this.activePollRequests.clear()
		if (cancelActions) {
			for (const request of Array.from(this.activeActionRequests)) {
				request.destroy(new Error('Request cancelled.'))
			}
			this.activeActionRequests.clear()
		}
	}

	private async runPollLoop(generation: number): Promise<void> {
		if (this.isDestroyed || generation !== this.configGeneration) {
			return
		}
		await this.pollState(generation)
		if (this.isDestroyed || generation !== this.configGeneration) {
			return
		}
		this.pollTimer = setTimeout(() => {
			this.pollTimer = null
			void this.runPollLoop(generation)
		}, SimpleAUHostModule.pollIntervalMs)
	}

	private async pollState(generation = this.configGeneration): Promise<void> {
		if (this.isPolling || this.isDestroyed || generation !== this.configGeneration) {
			return
		}

		if (!this.config.host || !this.config.port) {
			this.state = null
			this.updateStatus(InstanceStatus.BadConfig, 'Configure the SimpleAUHost address first.')
			this.updateVariableValues()
			return
		}

		this.isPolling = true
		const sequence = ++this.requestSequence
		try {
			const response = await this.requestJson<SimpleAUHostState>('/api/v1/state')
			if (this.isDestroyed || generation !== this.configGeneration) {
				return
			}
			if (sequence < this.lastCommittedActionSequence) {
				return
			}
			this.state = response.body
			this.updateStatus(InstanceStatus.Ok)
			this.updateVariableValues()
		} catch (error) {
			if (this.isDestroyed || generation !== this.configGeneration) {
				return
			}
			if (sequence < this.lastCommittedActionSequence) {
				return
			}
			this.state = null
			this.updateStatus(
				error instanceof UnauthorizedError ? InstanceStatus.AuthenticationFailure : InstanceStatus.Disconnected,
				this.describeError(error)
			)
			this.updateVariableValues()
		} finally {
			this.isPolling = false
		}
	}

	private async postAction(path: string, payload?: Record<string, unknown>): Promise<void> {
		const generation = this.configGeneration
		const sequence = ++this.requestSequence
		try {
			const response = await this.requestJson<SimpleAUHostCommandResponse>(path, {
				method: 'POST',
				body: payload ?? {},
			})
			if (this.isDestroyed || generation !== this.configGeneration) {
				return
			}

			if (!response.body.ok) {
				throw new Error(response.body.message || `HTTP ${response.statusCode}`)
			}

			if (sequence < this.lastCommittedActionSequence) {
				return
			}
			this.lastCommittedActionSequence = sequence
			this.state = response.body.state
			this.updateStatus(InstanceStatus.Ok)
			this.updateVariableValues()
		} catch (error) {
			if (this.isDestroyed || generation !== this.configGeneration) {
				return
			}
			if (sequence < this.lastCommittedActionSequence) {
				return
			}
			const message = this.describeError(error)
			this.log('error', `SimpleAUHost action failed: ${message}`)
			this.updateStatus(
				error instanceof UnauthorizedError ? InstanceStatus.AuthenticationFailure : InstanceStatus.UnknownError,
				message
			)
			await this.pollState(generation)
		}
	}

	private async requestJson<T>(
		path: string,
		options?: {
			method?: 'GET' | 'POST'
			body?: Record<string, unknown>
		}
	): Promise<ModuleHttpResponse<T>> {
		const url = new URL(this.url(path))
		const transport = url.protocol === 'https:' ? https : http
		const requestBody = options?.body ? JSON.stringify(options.body) : undefined
		const method = options?.method ?? 'GET'
		const token = this.config.token?.trim()
		const headers: Record<string, string> = {}
		if (token) {
			headers.Authorization = `Bearer ${token}`
		}
		if (requestBody) {
			headers['Content-Type'] = 'application/json'
			headers['Content-Length'] = Buffer.byteLength(requestBody).toString()
		}

		return await new Promise((resolve, reject) => {
			let settled = false
			let deadlineTimer: NodeJS.Timeout | null = null

			const requestSet = method === 'POST' ? this.activeActionRequests : this.activePollRequests

			const cleanup = () => {
				if (deadlineTimer) {
					clearTimeout(deadlineTimer)
					deadlineTimer = null
				}
				requestSet.delete(request)
			}

			const succeed = (value: ModuleHttpResponse<T>) => {
				if (settled) return
				settled = true
				cleanup()
				resolve(value)
			}

			const fail = (error: Error) => {
				if (settled) return
				settled = true
				cleanup()
				reject(error)
			}

			const request = transport.request(
				url,
				{
					method,
					headers,
				},
				(response) => {
					const chunks: Buffer[] = []
					let totalBytes = 0
					let responseEnded = false

					response.on('data', (chunk: Buffer | string) => {
						const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk)
						totalBytes += buffer.length
						if (totalBytes > SimpleAUHostModule.maximumResponseBytes) {
							const overflowError = new Error('SimpleAUHost response exceeded maximum size limit.')
							request.destroy(overflowError)
							fail(overflowError)
							return
						}
						chunks.push(buffer)
					})

					response.on('error', (error) => {
						fail(error instanceof Error ? error : new Error(String(error)))
					})

					response.on('aborted', () => {
						fail(new Error('SimpleAUHost response was aborted before completion.'))
					})

					response.on('close', () => {
						if (!responseEnded) {
							fail(new Error('SimpleAUHost closed the connection before the response completed.'))
						}
					})

					response.on('end', () => {
						responseEnded = true
						const rawBody = Buffer.concat(chunks).toString('utf8')
						const statusCode = response.statusCode ?? 0

						if (statusCode === 401) {
							fail(new UnauthorizedError())
							return
						}

						if (statusCode < 200 || statusCode >= 300) {
							fail(new Error(`HTTP ${statusCode}${rawBody ? `: ${rawBody}` : ''}`))
							return
						}

						if (!rawBody) {
							fail(new Error('SimpleAUHost returned an empty response body.'))
							return
						}

						try {
							succeed({
								statusCode,
								body: JSON.parse(rawBody) as T,
							})
						} catch {
							fail(new Error('SimpleAUHost returned invalid JSON.'))
						}
					})
				}
			)

			requestSet.add(request)

			deadlineTimer = setTimeout(() => {
				const timeoutError = new Error(`Request timed out after ${SimpleAUHostModule.requestTimeoutMs}ms.`)
				request.destroy(timeoutError)
				fail(timeoutError)
			}, SimpleAUHostModule.requestTimeoutMs)

			request.setTimeout(SimpleAUHostModule.requestTimeoutMs, () => {
				const timeoutError = new Error(`Request timed out after ${SimpleAUHostModule.requestTimeoutMs}ms.`)
				request.destroy(timeoutError)
				fail(timeoutError)
			})

			request.on('error', (error) => {
				fail(error instanceof Error ? error : new Error(String(error)))
			})

			if (requestBody) {
				request.write(requestBody)
			}

			request.end()
		})
	}

	private url(path: string): string {
		return `http://${this.config.host}:${this.config.port}${path}`
	}

	private describeError(error: unknown): string {
		if (error && typeof error === 'object' && 'code' in error) {
			const code = String((error as { code: unknown }).code)
			if (code === 'ECONNREFUSED') {
				return 'Connection refused. Verify SimpleAUHost is open in Multi Track mode and listening on the configured port.'
			}
			if (code === 'ETIMEDOUT') {
				return 'Connection timed out.'
			}
		}

		if (error instanceof Error && error.message) {
			return error.message
		}
		return 'Unknown error'
	}
}

runEntrypoint(SimpleAUHostModule, [])
