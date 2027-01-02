class_name GSBotDemoRecorder
extends RefCounted

## Records what players do on the server as episodes in a schema the host declares, for bots to learn from.
##
## Server only; subjects map to an in-memory counter, never a name or id.

const CHANNEL := "gs.bot.demo"

## The queue's size above which the oldest episode is dropped.
const QUEUE_MAX_BYTES := 4 * 1024 * 1024

## Episodes per store call.
const CHUNK := 8

const NATIVE := &"GSSimDemoTake"

## The host's tick rate, which sets the stride and the top rate.
var tick_rate: float = 64.0

## Recording happens only where the authoritative motor runs.
var is_server: bool = false

var map_id: String = ""
var map_version: String = ""

## [code]func(subject) -> bool[/code]; false refuses the episode. Set it to refuse bots.
var include_fn: Callable = Callable()

## The most [method process] spends writing in one call.
var write_budget_usec: int = 2000

var config: GSBotDemoConfig
var store: GSBotDemoStore

var recorded: int = 0
var dropped: int = 0
var refused: int = 0
var capped: int = 0
var written: int = 0
var write_errors: int = 0
var bad_samples: int = 0

var _schemas: Dictionary = {}
var _masks: Dictionary = {}
var _active_type := Active
var _episode_type := GSBotDemoEpisode
var _widths: Dictionary = {}  # perf-lint: allow untyped_array gs-sim's demo_take reads it as an untyped Dictionary
var _sizes: Dictionary = {}  # perf-lint: allow untyped_array gs-sim's demo_take reads it as an untyped Dictionary
var _ids: Dictionary = {}  # perf-lint: allow untyped_array gs-sim's demo_take reads it as an untyped Dictionary
var _player_game: WeakRef
var _include_stock := Callable()
var _active: Dictionary = {}
var _counts: Dictionary = {}
var _kept: Dictionary = {}
var _queue: Array = []
var _queue_bytes: int = 0
var _batch: Array = []
var _busy: bool = false
var _since_flush: float = 0.0
var _was_on: bool = true
var _ordinal: int = 0


## One subject's open episode.
class Active:
	extends RefCounted
	var schema: GSBotDemoSchema
	var key: String = ""
	var start: Dictionary = {}
	var rate: float = 0.0
	var stride: int = 1
	var frames: PackedFloat32Array = PackedFloat32Array()
	## The episode's sums, modes and frames, held in GameSpice Sim ([code]GSSimDemoTake[/code]).
	var take: RefCounted = null


func _init(p_config: GSBotDemoConfig = null, p_store: GSBotDemoStore = null) -> void:
	config = p_config if p_config != null else GSBotDemoConfig.new()
	store = p_store


## Declares a kind of episode; the recorder will refuse to begin one that is not.
func register(schema: GSBotDemoSchema) -> GSResult:
	var valid := schema.validate()
	if not valid.ok:
		return valid.wrap("Cannot record that schema.")
	_schemas[schema.kind] = schema
	var mask := PackedByteArray()
	for row: Array in schema.action:
		for _i in int(row[GSBotDemoSchema.COL_SIZE]):
			mask.append(1 if bool(row[GSBotDemoSchema.COL_DISCRETE]) else 0)
	_masks[schema.kind] = mask
	_widths[schema.kind] = schema.observation_size()
	_sizes[schema.kind] = schema.frame_size()
	_ids[schema.kind] = schema.schema_id()
	return GSResult.success(schema)


## A new map (or content version): forgets the tallies. Follow with [method load_counts].
# hot-script: rules runs on a map change. Per-tick work here: WRITE IT IN RUST.
func set_map(p_map_id: String, p_map_version: String) -> void:
	cancel_all()
	map_id = p_map_id
	map_version = p_map_version
	_counts.clear()
	_kept.clear()


## Reads each kind's verified counts from the store, once per map load.
func load_counts() -> GSResult:
	if store == null:
		return GSResult.fail(GSError.CODE_STATE, "No store to read counts from.")
	for kind: String in _schemas:
		var res: GSResult = await store.counts(map_id, map_version, kind)
		if not res.ok:
			return res.wrap("Cannot read the %s counts." % kind)
		_counts[kind] = (res.value as Dictionary).duplicate()
	return GSResult.success(null)


## A consumer verified [param n] more episodes of a key, which lowers its rate.
func note_verified(kind: String, key: String, n: int = 1) -> void:
	var per: Dictionary = _counts.get(kind, {})
	per[key] = int(per.get(key, 0)) + n
	_counts[kind] = per


## True when this would record now.
# hot-script: hook a game may override it: native tick computes it itself unless overridden. Per-tick work here: WRITE IT IN RUST.
func is_on() -> bool:
	return is_server and config.record and store != null


## Hz for the next episode of a key: the base rate up to the top rate while it has few verified.
func rate_for(kind: String, key: String) -> float:
	var verified := float(int((_counts.get(kind, {}) as Dictionary).get(key, 0)))
	var top := config.effective_rate_max(tick_rate)
	return config.rate + (top - config.rate) * maxf(0.0, 1.0 - verified / float(maxi(1, config.target)))


## Every this-many ticks a sample is kept at [param hz].
func stride_for(hz: float) -> int:
	return maxi(1, roundi(tick_rate / maxf(hz, 0.001)))


## Starts an episode for [param subject]; fails when recording is off, the kind is unknown or filtered, or the subject refused.
func begin(subject: Variant, kind: String, key: String = "", start: Dictionary = {}) -> GSResult:
	if not ClassDB.class_exists(&"GSSimDemoRecorder"):
		return GSResult.fail(GSError.CODE_UNSUPPORTED, "Recording needs GameSpice Sim's GSSimDemoRecorder.")
	match GSSimDemoRecorder.begin(self, subject, kind, key, start):
		1: return GSResult.fail(GSError.CODE_UNSUPPORTED, "Only the server records.")
		2: return GSResult.fail(GSError.CODE_FORBIDDEN, "Recording is off (bot_record 0).")
		3: return GSResult.fail(GSError.CODE_STATE, "No store to record into.")
		4: return GSResult.fail(GSError.CODE_INVALID, "Kind '%s' has no registered schema." % kind)
		5: return GSResult.fail(GSError.CODE_FORBIDDEN, "Kind '%s' is not in bot_record_kinds." % kind)
		6: return GSResult.fail(GSError.CODE_FORBIDDEN, "That subject is not recorded.")
		7: return GSResult.fail(GSError.CODE_QUOTA, "Key '%s' already has %d episodes." % [key, config.cap])
	return GSResult.success(null)


## Offers one tick; true when it was kept (every [method stride_for]th). The action kept is the one held over the gap.
func sample(subject: Variant, observation: PackedFloat32Array, action: PackedFloat32Array, tick: int = -1) -> bool:
	return GSSimDemoRecorder.sample(self, subject, observation, action, tick)


## Finishes the episode and queues it, unless the outcome is not one the kind keeps or its key is full.
func end(subject: Variant, outcome: String, key: String = "") -> GSResult:
	var active: Active = _active.get(subject)
	var final_key := active.key if active != null and key.is_empty() else key
	match GSSimDemoRecorder.end(self, subject, outcome, key):
		7: return GSResult.fail(GSError.CODE_QUOTA, "Key '%s' already has %d episodes." % [final_key, config.cap])
		8: return GSResult.fail(GSError.CODE_STATE, "That subject has no episode open.")
		9: return GSResult.fail(GSError.CODE_CANCELLED, "Outcome '%s' is not kept." % outcome)
	return GSResult.success(null)


## Drops the subject's open episode (a teleport, a disconnect, a round end).
func cancel(subject: Variant) -> void:
	_active.erase(subject)


# hot-script: rules runs on a map change. Per-tick work here: WRITE IT IN RUST.
func cancel_all() -> void:
	_active.clear()


func is_recording(subject: Variant) -> bool:
	return _active.has(subject)


func queued() -> int:
	return _queue.size() + _batch.size()


func queued_bytes() -> int:
	return _queue_bytes


## Call every frame with the frame time: starts a flush when due and writes within [member write_budget_usec].
func process(delta: float) -> void:
	GSSimDemoRecorder.process(self, delta)


## Writes everything queued now, whatever the budget; for shutdown.
func flush_all() -> GSResult:
	_batch.append_array(_queue)
	_queue = []
	_queue_bytes = 0
	if _busy:
		return GSResult.fail(GSError.CODE_STATE, "A write is already in flight.")
	await _write_some(0x7fffffff)
	return GSResult.success(written)


func describe() -> String:
	return "demo recorder %s, %d open, %d queued, %d written, %d dropped" % [
		"ON" if is_on() else "off", _active.size(), queued(), written, dropped]


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	out.append("recording: %s%s" % ["ON" if is_on() else "off", "" if is_server else " (not a server)"])
	out.append("map: %s @ %s" % [map_id, map_version])
	for kind: String in _schemas:
		out.append("kind %s: %s, %d keys counted" % [kind, (_schemas[kind] as GSBotDemoSchema).describe(), (_counts.get(kind, {}) as Dictionary).size()])
		for key: String in (_counts.get(kind, {}) as Dictionary):
			out.append("  %s: %d verified, %.1f Hz" % [key if key != "" else "(none)", int(_counts[kind][key]), rate_for(kind, key)])
	out.append("open %d, queued %d (%d bytes), written %d, recorded %d" % [_active.size(), queued(), _queue_bytes, written, recorded])
	out.append("dropped %d, refused %d, capped %d, write errors %d, bad samples %d" % [dropped, refused, capped, write_errors, bad_samples])
	return out


func _write_some(budget_usec: int) -> void:
	_busy = true
	var t0 := Time.get_ticks_usec()
	while not _batch.is_empty():
		var chunk: Array = _batch.slice(0, CHUNK)
		var res: GSResult = await store.append(chunk)
		if not res.ok:
			write_errors += 1
			GSLog.warn(CHANNEL, "Could not write %d episodes: %s" % [chunk.size(), res.error.message])
			_queue = _batch + _queue
			_batch = []
			_queue_bytes = 0
			for e: GSBotDemoEpisode in _queue:
				_queue_bytes += e.byte_size()
			break
		_batch = _batch.slice(chunk.size())
		written += chunk.size()
		if Time.get_ticks_usec() - t0 >= budget_usec:
			break
	_busy = false
