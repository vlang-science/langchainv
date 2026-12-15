// Stateful durable agent execution with checkpoint persistence, integrity checksums,
// and idempotent step resume.
module agents

import context
import crypto.sha256
import db.sqlite
import encoding.hex
import json2
import sync
import langchainv.schema
import langchainv.tools

const default_max_checkpoints = 1024
const default_max_checkpoint_bytes = 2 * 1024 * 1024

// RunStatus identifies the lifecycle state of a checkpointed agent run.
pub enum RunStatus {
	pending
	running
	paused
	completed
	failed
}

// str returns the lowercase status string.
pub fn (status RunStatus) str() string {
	return match status {
		.pending { 'pending' }
		.running { 'running' }
		.paused { 'paused' }
		.completed { 'completed' }
		.failed { 'failed' }
	}
}

fn parse_run_status(raw string) !RunStatus {
	return match raw {
		'pending' { RunStatus.pending }
		'running' { RunStatus.running }
		'paused' { RunStatus.paused }
		'completed' { RunStatus.completed }
		'failed' { RunStatus.failed }
		else { return error('unknown agent run status `${raw}`') }
	}
}

// AgentState captures the serializable checkpoint state of a durable agent run.
pub struct AgentState {
pub mut:
	run_id              string
	thread_id           string
	status              RunStatus
	iteration           int
	inputs              map[string]string
	steps               []schema.AgentStep
	completed_step_keys []string
	outputs             map[string]json2.Any
	last_error          string
	checksum            string
}

// CheckpointStore persists and restores AgentState snapshots by run_id.
pub interface CheckpointStore {
mut:
	save(mut ctx context.Context, state AgentState) !
	load(mut ctx context.Context, run_id string) !AgentState
	delete(mut ctx context.Context, run_id string) !
	list_run_ids(mut ctx context.Context) ![]string
}

// InMemoryCheckpointStore stores bounded agent checkpoints in process memory.
pub struct InMemoryCheckpointStore {
	state &InMemoryCheckpointStoreState
}

@[heap]
struct InMemoryCheckpointStoreState {
	max_runs int
mut:
	mutex   sync.Mutex
	entries map[string]string
}

// new_in_memory_checkpoint_store creates a bounded in-memory checkpoint store.
pub fn new_in_memory_checkpoint_store(max_runs int) !InMemoryCheckpointStore {
	limit := if max_runs == 0 { default_max_checkpoints } else { max_runs }
	if limit <= 0 {
		return error('max_runs must be positive')
	}
	return InMemoryCheckpointStore{
		state: &InMemoryCheckpointStoreState{
			max_runs: limit
		}
	}
}

// save persists an AgentState snapshot with an updated SHA-256 integrity checksum.
pub fn (mut store InMemoryCheckpointStore) save(mut ctx context.Context, state AgentState) ! {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	if state.run_id.trim_space() == '' {
		return error('run_id cannot be empty')
	}
	encoded := encode_agent_state(state)
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if state.run_id !in s.entries && s.entries.len >= s.max_runs {
		return error('checkpoint store reached maximum capacity (${s.max_runs})')
	}
	s.entries[state.run_id] = encoded
}

// load retrieves and checksum-verifies an AgentState snapshot by run_id.
pub fn (mut store InMemoryCheckpointStore) load(mut ctx context.Context, run_id string) !AgentState {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	raw := s.entries[run_id] or {
		s.mutex.unlock()
		return error('checkpoint `${run_id}` not found')
	}
	s.mutex.unlock()
	return decode_agent_state(raw)
}

// delete removes a checkpoint by run_id.
pub fn (mut store InMemoryCheckpointStore) delete(mut ctx context.Context, run_id string) ! {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	s.entries.delete(run_id)
	s.mutex.unlock()
}

// list_run_ids returns all stored run IDs in sorted order.
pub fn (mut store InMemoryCheckpointStore) list_run_ids(mut ctx context.Context) ![]string {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	mut ids := s.entries.keys()
	s.mutex.unlock()
	ids.sort()
	return ids
}

// SQLiteCheckpointStore persists durable AgentState snapshots in SQLite.
pub struct SQLiteCheckpointStore {
	state &SQLiteCheckpointStoreState
}

@[heap]
struct SQLiteCheckpointStoreState {
	max_bytes int
mut:
	mutex  sync.Mutex
	db     sqlite.DB
	closed bool
}

// new_sqlite_checkpoint_store opens or creates a SQLite checkpoint table.
pub fn new_sqlite_checkpoint_store(database_path string, max_bytes int) !SQLiteCheckpointStore {
	if database_path.trim_space() == '' || database_path.len > 4096 {
		return error('SQLite checkpoint database path must be between 1 and 4096 bytes')
	}
	limit := if max_bytes == 0 { default_max_checkpoint_bytes } else { max_bytes }
	if limit <= 0 {
		return error('max_bytes must be positive')
	}
	mut db := sqlite.connect(database_path) or {
		return error('could not open SQLite checkpoint database: ${err.msg()}')
	}
	db.exec('CREATE TABLE IF NOT EXISTS agent_checkpoints (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, payload TEXT NOT NULL)') or {
		db.close() or {}
		return error('could not initialize agent_checkpoints table')
	}
	return SQLiteCheckpointStore{
		state: &SQLiteCheckpointStoreState{
			db:        db
			max_bytes: limit
		}
	}
}

// save upserts an AgentState snapshot into SQLite.
pub fn (mut store SQLiteCheckpointStore) save(mut ctx context.Context, state AgentState) ! {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	if state.run_id.trim_space() == '' || state.run_id.contains('\0') {
		return error('invalid run_id for SQLite checkpoint')
	}
	encoded := encode_agent_state(state)
	if encoded.len > store.state.max_bytes {
		return error('checkpoint payload exceeds ${store.state.max_bytes} bytes')
	}
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.closed {
		return error('SQLite checkpoint store is closed')
	}
	s.db.exec_param_many('INSERT INTO agent_checkpoints (run_id, thread_id, payload) VALUES (?, ?, ?) ON CONFLICT(run_id) DO UPDATE SET thread_id = excluded.thread_id, payload = excluded.payload', [
		state.run_id,
		state.thread_id,
		encoded,
	]) or { return error('could not store SQLite checkpoint: ${err.msg()}') }
}

// load fetches and checksum-verifies an AgentState snapshot from SQLite.
pub fn (mut store SQLiteCheckpointStore) load(mut ctx context.Context, run_id string) !AgentState {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.closed {
		return error('SQLite checkpoint store is closed')
	}
	rows := s.db.exec_param('SELECT payload FROM agent_checkpoints WHERE run_id = ? LIMIT 1',
		run_id) or { return error('could not query SQLite checkpoint: ${err.msg()}') }
	if rows.len == 0 || rows[0].vals.len != 1 {
		return error('checkpoint `${run_id}` not found')
	}
	return decode_agent_state(rows[0].vals[0])
}

// delete removes a checkpoint row from SQLite.
pub fn (mut store SQLiteCheckpointStore) delete(mut ctx context.Context, run_id string) ! {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.closed {
		return error('SQLite checkpoint store is closed')
	}
	s.db.exec_param('DELETE FROM agent_checkpoints WHERE run_id = ?', run_id) or {
		return error('could not delete SQLite checkpoint')
	}
}

// list_run_ids lists all run_ids in the SQLite checkpoint table.
pub fn (mut store SQLiteCheckpointStore) list_run_ids(mut ctx context.Context) ![]string {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.closed {
		return error('SQLite checkpoint store is closed')
	}
	rows := s.db.exec('SELECT run_id FROM agent_checkpoints ORDER BY run_id ASC') or {
		return error('could not list SQLite checkpoints')
	}
	mut ids := []string{cap: rows.len}
	for row in rows {
		if row.vals.len > 0 {
			ids << row.vals[0]
		}
	}
	return ids
}

// close closes the underlying SQLite connection.
pub fn (mut store SQLiteCheckpointStore) close() ! {
	mut s := store.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if !s.closed {
		s.db.close() or { return error('could not close SQLite checkpoint database') }
		s.closed = true
	}
}

// StatefulOptions configures durable agent execution and optional step interruption.
@[params]
pub struct StatefulOptions {
pub:
	executor          ExecutorOptions
	pause_after_steps int
}

// StatefulExecutor executes an Agent with durable checkpoints and idempotent step resume.
pub struct StatefulExecutor {
	executor          Executor
	pause_after_steps int
mut:
	store CheckpointStore
}

// new_stateful_executor validates and constructs a durable checkpointing executor.
pub fn new_stateful_executor(agent Agent, store CheckpointStore, options StatefulOptions) !StatefulExecutor {
	if options.pause_after_steps < 0 {
		return error('pause_after_steps cannot be negative')
	}
	exec := new_executor(agent, options.executor)!
	return StatefulExecutor{
		executor:          exec
		pause_after_steps: options.pause_after_steps
		store:             store
	}
}

// run starts a new checkpointed run for the given run_id and thread_id.
pub fn (mut se StatefulExecutor) run(mut ctx context.Context, run_id string, thread_id string, values map[string]json2.Any) !AgentState {
	if run_id.trim_space() == '' {
		return error('run_id cannot be empty')
	}
	mut inputs := map[string]string{}
	for key, value in values {
		match value {
			string { inputs[key] = value }
			else { return error('agent input `${key}` must be a string') }
		}
	}
	for key in se.executor.agent.input_keys() {
		if key !in inputs {
			return error('missing required agent input `${key}`')
		}
	}
	mut state := AgentState{
		run_id:    run_id
		thread_id: if thread_id.trim_space() == '' { run_id } else { thread_id }
		status:    .running
		inputs:    inputs
	}
	se.store.save(mut ctx, state)!
	return se.continue_run(mut ctx, mut state)
}

// resume loads an existing checkpointed run and continues idempotently from its last saved step.
pub fn (mut se StatefulExecutor) resume(mut ctx context.Context, run_id string) !AgentState {
	mut state := se.store.load(mut ctx, run_id)!
	if state.status == .completed {
		return state
	}
	state.status = .running
	state.last_error = ''
	se.store.save(mut ctx, state)!
	return se.continue_run(mut ctx, mut state)
}

fn (mut se StatefulExecutor) continue_run(mut ctx context.Context, mut state AgentState) !AgentState {
	mut tools_by_name := map[string]tools.Tool{}
	for tool in se.executor.agent.get_tools() {
		name := tool.spec().name.trim_space()
		if name == '' {
			return se.fail_run(mut ctx, mut state, 'agent tool names must not be empty')
		}
		key := name.to_lower()
		if key in tools_by_name {
			return se.fail_run(mut ctx, mut state, 'duplicate agent tool name `${name}`')
		}
		tools_by_name[key] = tool
	}
	mut steps_this_turn := 0
	for state.iteration < se.executor.max_iterations {
		ctx_err := ctx.err()
		if ctx_err !is none {
			return se.fail_run(mut ctx, mut state, ctx_err.msg())
		}
		result := se.executor.agent.plan(mut ctx, state.steps, state.inputs, se.executor.call_options) or {
			if observation := se.executor.parsing_error_recovery(err) {
				state.steps << parsing_error_step(err.msg(), observation)
				state.iteration++
				se.store.save(mut ctx, state)!
				continue
			}
			return se.fail_run(mut ctx, mut state, 'agent planning failed: ${err.msg()}')
		}
		if finish := result.finish {
			if result.actions.len > 0 {
				return se.fail_run(mut ctx, mut state, 'agent plan cannot return actions and a finish together')
			}
			outputs := se.executor.finish(mut ctx, finish, state.steps) or {
				return se.fail_run(mut ctx, mut state, err.msg())
			}
			state.outputs = outputs
			state.status = .completed
			se.store.save(mut ctx, state)!
			return state
		}
		if result.actions.len == 0 {
			return se.fail_run(mut ctx, mut state, 'agent plan returned neither actions nor a finish')
		}
		for action_idx, action in result.actions {
			step_key := compute_step_idempotency_key(state.iteration, action_idx, action)
			if step_key in state.completed_step_keys {
				continue
			}
			if mut active_handler := se.executor.callbacks_handler {
				active_handler.agent_action(mut ctx, action)
			}
			key := action.tool.trim_space().to_lower()
			if key !in tools_by_name {
				state.steps << schema.AgentStep{
					action:      action
					observation: '${action.tool} is not a valid tool, try another one'
				}
				state.completed_step_keys << step_key
				se.store.save(mut ctx, state)!
				continue
			}
			tool := tools_by_name[key]
			if mut active_handler := se.executor.callbacks_handler {
				active_handler.tool_start(mut ctx, action.tool_input)
			}
			tool_input := strip_observation_suffix(action.tool_input)
			observation := tool.call(mut ctx, tool_input) or {
				if mut active_handler := se.executor.callbacks_handler {
					active_handler.tool_error(mut ctx, err)
				}
				return se.fail_run(mut ctx, mut state, 'agent tool `${action.tool}` failed: ${err.msg()}')
			}
			if mut active_handler := se.executor.callbacks_handler {
				active_handler.tool_end(mut ctx, observation)
			}
			state.steps << schema.AgentStep{
				action:      action
				observation: observation
			}
			state.completed_step_keys << step_key
			steps_this_turn++
			se.store.save(mut ctx, state)!
			if se.pause_after_steps > 0 && steps_this_turn >= se.pause_after_steps {
				state.iteration++
				state.status = .paused
				se.store.save(mut ctx, state)!
				return state
			}
		}
		state.iteration++
		se.store.save(mut ctx, state)!
	}
	return se.fail_run(mut ctx, mut state, 'agent did not finish within ${se.executor.max_iterations} iterations')
}

fn (mut se StatefulExecutor) fail_run(mut ctx context.Context, mut state AgentState, message string) IError {
	state.status = .failed
	state.last_error = message
	se.store.save(mut ctx, state) or {}
	return error(message)
}

fn compute_step_idempotency_key(iteration int, action_idx int, action schema.AgentAction) string {
	digest := hex.encode(sha256.sum('${action.tool}:${action.tool_input}'.bytes()))
	return '${iteration}:${action_idx}:${digest[..16]}'
}

fn canonical_state_payload(state AgentState) string {
	mut inputs_arr := map[string]json2.Any{}
	mut input_keys := state.inputs.keys()
	input_keys.sort()
	for k in input_keys {
		inputs_arr[k] = json2.Any(state.inputs[k])
	}
	mut steps_arr := []json2.Any{cap: state.steps.len}
	for step in state.steps {
		steps_arr << json2.Any({
			'action':      json2.Any({
				'tool':            json2.Any(step.action.tool)
				'tool_input':      json2.Any(step.action.tool_input)
				'log':             json2.Any(step.action.log)
				'tool_id':         json2.Any(step.action.tool_id)
				'tool_call_group': json2.Any(step.action.tool_call_group)
			})
			'observation': json2.Any(step.observation)
		})
	}
	mut keys_arr := []json2.Any{cap: state.completed_step_keys.len}
	for k in state.completed_step_keys {
		keys_arr << json2.Any(k)
	}
	mut outputs_obj := map[string]json2.Any{}
	mut out_keys := state.outputs.keys()
	out_keys.sort()
	for k in out_keys {
		outputs_obj[k] = state.outputs[k] or { json2.Null{} }
	}
	payload := {
		'run_id':              json2.Any(state.run_id)
		'thread_id':           json2.Any(state.thread_id)
		'status':              json2.Any(state.status.str())
		'iteration':           json2.Any(state.iteration)
		'inputs':              json2.Any(inputs_arr)
		'steps':               json2.Any(steps_arr)
		'completed_step_keys': json2.Any(keys_arr)
		'outputs':             json2.Any(outputs_obj)
		'last_error':          json2.Any(state.last_error)
	}
	return json2.encode(json2.Any(payload), json2.EncoderOptions{})
}

// encode_agent_state serializes AgentState with a SHA-256 integrity checksum.
pub fn encode_agent_state(state AgentState) string {
	canonical := canonical_state_payload(state)
	checksum := hex.encode(sha256.sum(canonical.bytes()))
	envelope := {
		'payload':  json2.Any(canonical)
		'checksum': json2.Any(checksum)
	}
	return json2.encode(json2.Any(envelope), json2.EncoderOptions{})
}

// decode_agent_state deserializes AgentState and verifies its SHA-256 checksum.
pub fn decode_agent_state(raw string) !AgentState {
	root := (json2.decode[json2.Any](raw, json2.DecoderOptions{}) or {
		return error('invalid checkpoint JSON: ${err.msg()}')
	}).as_map()
	payload_raw := (root['payload'] or { return error('checkpoint missing payload') }).str()
	checksum := (root['checksum'] or { return error('checkpoint missing checksum') }).str()
	expected := hex.encode(sha256.sum(payload_raw.bytes()))
	if checksum != expected {
		return error('checkpoint integrity checksum mismatch')
	}
	obj := (json2.decode[json2.Any](payload_raw, json2.DecoderOptions{}) or {
		return error('invalid checkpoint payload JSON')
	}).as_map()
	mut inputs := map[string]string{}
	if in_val := obj['inputs'] {
		for k, v in in_val.as_map() {
			inputs[k] = v.str()
		}
	}
	mut steps := []schema.AgentStep{}
	if steps_val := obj['steps'] {
		for item in steps_val.as_array() {
			sm := item.as_map()
			am := (sm['action'] or { json2.Any(map[string]json2.Any{}) }).as_map()
			steps << schema.AgentStep{
				action:      schema.AgentAction{
					tool:            (am['tool'] or { json2.Any('') }).str()
					tool_input:      (am['tool_input'] or { json2.Any('') }).str()
					log:             (am['log'] or { json2.Any('') }).str()
					tool_id:         (am['tool_id'] or { json2.Any('') }).str()
					tool_call_group: (am['tool_call_group'] or { json2.Any('') }).str()
				}
				observation: (sm['observation'] or { json2.Any('') }).str()
			}
		}
	}
	mut completed := []string{}
	if ck_val := obj['completed_step_keys'] {
		for item in ck_val.as_array() {
			completed << item.str()
		}
	}
	mut outputs := map[string]json2.Any{}
	if out_val := obj['outputs'] {
		outputs = out_val.as_map()
	}
	return AgentState{
		run_id:              (obj['run_id'] or { json2.Any('') }).str()
		thread_id:           (obj['thread_id'] or { json2.Any('') }).str()
		status:              parse_run_status((obj['status'] or { json2.Any('pending') }).str())!
		iteration:           int((obj['iteration'] or { json2.Any(0) }).int())
		inputs:              inputs
		steps:               steps
		completed_step_keys: completed
		outputs:             outputs
		last_error:          (obj['last_error'] or { json2.Any('') }).str()
		checksum:            checksum
	}
}
