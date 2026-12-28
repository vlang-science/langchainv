// Package telemetry provides OpenTelemetry-compatible OTLP/JSON span/trace
// exporting with automatic secret redaction and a callbacks.Handler bridge.
module telemetry

import crypto.rand
import encoding.hex
import json2
import sync
import time
import context
import langchainv.callbacks
import langchainv.llms
import langchainv.schema
import langchainv.security

const default_max_spans = 4096

// SpanKind classifies an OpenTelemetry span role.
pub enum SpanKind {
	internal
	server
	client
}

fn (k SpanKind) otlp_int() int {
	return match k {
		.internal { 1 }
		.server { 2 }
		.client { 3 }
	}
}

// SpanStatusCode classifies span completion status per OTLP.
pub enum SpanStatusCode {
	unset
	ok
	error
}

fn (s SpanStatusCode) otlp_int() int {
	return match s {
		.unset { 0 }
		.ok { 1 }
		.error { 2 }
	}
}

// SpanEvent represents a timestamped event attached to a span.
pub struct SpanEvent {
pub:
	name                string
	timestamp_unix_nano i64
	attributes          map[string]string
}

// Span records one traced execution unit with redacted attributes.
pub struct Span {
pub mut:
	trace_id             string
	span_id              string
	parent_span_id       string
	name                 string
	kind                 SpanKind
	start_time_unix_nano i64
	end_time_unix_nano   i64
	attributes           map[string]string
	events               []SpanEvent
	status_code          SpanStatusCode
	status_message       string
}

// SpanContext identifies an active span and its trace.
pub struct SpanContext {
pub:
	trace_id string
	span_id  string
}

// TracerConfig configures service metadata, retention bounds, and secret redaction.
@[params]
pub struct TracerConfig {
pub:
	service_name    string = 'langchainv'
	service_version string = '0.3.0'
	max_spans       int    = default_max_spans
	redact_secrets  bool   = true
}

// StartSpanOptions configures optional trace/parent linkage and initial attributes.
@[params]
pub struct StartSpanOptions {
pub:
	trace_id       string
	parent_span_id string
	kind           SpanKind = .internal
	attributes     map[string]string
}

@[heap]
struct TracerState {
	config TracerConfig
mut:
	mutex sync.Mutex
	spans []Span
	index map[string]int
}

// Tracer records bounded OpenTelemetry spans and exports OTLP/JSON payloads.
pub struct Tracer {
	state &TracerState
}

// new_tracer creates a bounded thread-safe tracer with secret redaction enabled by default.
pub fn new_tracer(config TracerConfig) !Tracer {
	if config.max_spans <= 0 {
		return error('max_spans must be positive')
	}
	return Tracer{
		state: &TracerState{
			config: TracerConfig{
				service_name:    if config.service_name.trim_space() == '' {
					'langchainv'
				} else {
					config.service_name
				}
				service_version: if config.service_version.trim_space() == '' {
					'0.3.0'
				} else {
					config.service_version
				}
				max_spans:       config.max_spans
				redact_secrets:  config.redact_secrets
			}
		}
	}
}

// start_span opens a new span and returns its SpanContext.
pub fn (tracer Tracer) start_span(name string, options StartSpanOptions) !SpanContext {
	if name.trim_space() == '' {
		return error('span name cannot be empty')
	}
	trace_id := if options.trace_id != '' { options.trace_id } else { random_hex(16) }
	span_id := random_hex(8)
	now := time.now().unix_nano()
	mut sanitized := map[string]string{}
	for k, v in options.attributes {
		sanitized[k] = sanitize_attr(k, v, tracer.state.config.redact_secrets)
	}
	mut s := tracer.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	if s.spans.len >= s.config.max_spans {
		return error('tracer exceeded max_spans limit (${s.config.max_spans})')
	}
	idx := s.spans.len
	s.spans << Span{
		trace_id:             trace_id
		span_id:              span_id
		parent_span_id:       options.parent_span_id
		name:                 name
		kind:                 options.kind
		start_time_unix_nano: now
		attributes:           sanitized
	}
	s.index[span_id] = idx
	return SpanContext{
		trace_id: trace_id
		span_id:  span_id
	}
}

// set_attribute sets a redacted key-value attribute on an existing span.
pub fn (tracer Tracer) set_attribute(span_id string, key string, value string) ! {
	mut s := tracer.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	idx := s.index[span_id] or { return error('unknown span_id `${span_id}`') }
	s.spans[idx].attributes[key] = sanitize_attr(key, value, s.config.redact_secrets)
}

// add_event appends a redacted event to an existing span.
pub fn (tracer Tracer) add_event(span_id string, name string, attributes map[string]string) ! {
	mut s := tracer.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	idx := s.index[span_id] or { return error('unknown span_id `${span_id}`') }
	mut sanitized := map[string]string{}
	for k, v in attributes {
		sanitized[k] = sanitize_attr(k, v, s.config.redact_secrets)
	}
	s.spans[idx].events << SpanEvent{
		name:                name
		timestamp_unix_nano: time.now().unix_nano()
		attributes:          sanitized
	}
}

// end_span marks a span finished with the given OTLP status code and redacted message.
pub fn (tracer Tracer) end_span(span_id string, status SpanStatusCode, message string) ! {
	mut s := tracer.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	idx := s.index[span_id] or { return error('unknown span_id `${span_id}`') }
	s.spans[idx].end_time_unix_nano = time.now().unix_nano()
	s.spans[idx].status_code = status
	s.spans[idx].status_message = if s.config.redact_secrets {
		security.redact_secrets(message).text
	} else {
		message
	}
}

// spans returns a snapshot copy of all recorded spans.
pub fn (tracer Tracer) spans() []Span {
	mut s := tracer.state
	s.mutex.lock()
	defer {
		s.mutex.unlock()
	}
	return s.spans.clone()
}

// export_otlp_json encodes all recorded spans into OTLP/JSON (`resourceSpans`).
pub fn (tracer Tracer) export_otlp_json() string {
	mut s := tracer.state
	s.mutex.lock()
	spans := s.spans.clone()
	svc_name := s.config.service_name
	svc_version := s.config.service_version
	s.mutex.unlock()

	mut encoded_spans := []json2.Any{cap: spans.len}
	for sp in spans {
		mut events_json := []json2.Any{cap: sp.events.len}
		for ev in sp.events {
			events_json << json2.Any({
				'name':         json2.Any(ev.name)
				'timeUnixNano': json2.Any('${ev.timestamp_unix_nano}')
				'attributes':   encode_otlp_attrs(ev.attributes)
			})
		}
		mut span_obj := {
			'traceId':           json2.Any(sp.trace_id)
			'spanId':            json2.Any(sp.span_id)
			'name':              json2.Any(sp.name)
			'kind':              json2.Any(sp.kind.otlp_int())
			'startTimeUnixNano': json2.Any('${sp.start_time_unix_nano}')
			'endTimeUnixNano':   json2.Any('${sp.end_time_unix_nano}')
			'attributes':        encode_otlp_attrs(sp.attributes)
			'events':            json2.Any(events_json)
			'status':            json2.Any({
				'code':    json2.Any(sp.status_code.otlp_int())
				'message': json2.Any(sp.status_message)
			})
		}
		if sp.parent_span_id != '' {
			span_obj['parentSpanId'] = json2.Any(sp.parent_span_id)
		}
		encoded_spans << json2.Any(span_obj)
	}
	root := {
		'resourceSpans': json2.Any([
			json2.Any({
				'resource':   json2.Any({
					'attributes': encode_otlp_attrs({
						'service.name':    svc_name
						'service.version': svc_version
					})
				})
				'scopeSpans': json2.Any([
					json2.Any({
						'scope': json2.Any({
							'name':    json2.Any('langchainv.telemetry')
							'version': json2.Any(svc_version)
						})
						'spans': json2.Any(encoded_spans)
					}),
				])
			}),
		])
	}
	return json2.encode(json2.Any(root), json2.EncoderOptions{})
}

fn encode_otlp_attrs(attrs map[string]string) json2.Any {
	mut keys := attrs.keys()
	keys.sort()
	mut arr := []json2.Any{cap: keys.len}
	for k in keys {
		arr << json2.Any({
			'key':   json2.Any(k)
			'value': json2.Any({
				'stringValue': json2.Any(attrs[k])
			})
		})
	}
	return json2.Any(arr)
}

fn sanitize_attr(key string, value string, redact bool) string {
	if !redact {
		return value
	}
	lower_key := key.to_lower()
	if lower_key == 'token' {
		return '[REDACTED]'
	}
	for secret_key in ['api_key', 'apikey', 'authorization', 'access_token', 'refresh_token', 'id_token',
		'auth_token', 'api_token', 'secret', 'password', 'credential', 'private_key'] {
		if lower_key.contains(secret_key) {
			return '[REDACTED]'
		}
	}
	return security.redact_secrets(value).text
}

fn random_hex(n_bytes int) string {
	bytes := rand.bytes(n_bytes) or { return '0'.repeat(n_bytes * 2) }
	return hex.encode(bytes)
}

// OTelCallbackHandler bridges callbacks.Handler lifecycle events into OTel spans.
pub struct OTelCallbackHandler {
	tracer Tracer
mut:
	active_llm_span   string
	active_chain_span string
	active_tool_span  string
}

// new_otel_callback_handler returns a callbacks.Handler backed by the given Tracer.
pub fn new_otel_callback_handler(tracer Tracer) OTelCallbackHandler {
	return OTelCallbackHandler{
		tracer: tracer
	}
}

// text records a text callback event.
pub fn (mut h OTelCallbackHandler) text(mut _ctx context.Context, text string) {
	if h.active_chain_span != '' {
		h.tracer.add_event(h.active_chain_span, 'callbacks.text', {
			'text': text
		}) or {}
	}
}

// llm_start starts an LLM completion span.
pub fn (mut h OTelCallbackHandler) llm_start(mut _ctx context.Context, prompts []string) {
	sc := h.tracer.start_span('llm.complete',
		kind:       .client
		attributes: {
			'llm.prompt_count': '${prompts.len}'
		}
	) or { return }
	h.active_llm_span = sc.span_id
}

// llm_complete_end closes the active LLM completion span.
pub fn (mut h OTelCallbackHandler) llm_complete_end(mut _ctx context.Context, response string) {
	if h.active_llm_span != '' {
		h.tracer.set_attribute(h.active_llm_span, 'llm.response_bytes', '${response.len}') or {}
		h.tracer.end_span(h.active_llm_span, .ok, '') or {}
		h.active_llm_span = ''
	}
}

// llm_generate_content_start starts a chat-model generation span.
pub fn (mut h OTelCallbackHandler) llm_generate_content_start(mut _ctx context.Context, messages []schema.Message) {
	sc := h.tracer.start_span('llm.generate_content',
		kind:       .client
		attributes: {
			'llm.message_count': '${messages.len}'
		}
	) or { return }
	h.active_llm_span = sc.span_id
}

// llm_generate_content_end records usage metrics and closes the active chat-model span.
pub fn (mut h OTelCallbackHandler) llm_generate_content_end(mut _ctx context.Context, response llms.Response) {
	if h.active_llm_span != '' {
		h.tracer.set_attribute(h.active_llm_span, 'llm.usage.total_tokens', '${response.usage.total_tokens}') or {}
		h.tracer.end_span(h.active_llm_span, .ok, '') or {}
		h.active_llm_span = ''
	}
}

// llm_error closes the active LLM span with an error status.
pub fn (mut h OTelCallbackHandler) llm_error(mut _ctx context.Context, err IError) {
	if h.active_llm_span != '' {
		h.tracer.end_span(h.active_llm_span, .error, err.msg()) or {}
		h.active_llm_span = ''
	}
}

// chain_start starts a chain execution span.
pub fn (mut h OTelCallbackHandler) chain_start(mut _ctx context.Context, inputs map[string]json2.Any) {
	sc := h.tracer.start_span('chain.call',
		attributes: {
			'chain.input_count': '${inputs.len}'
		}
	) or { return }
	h.active_chain_span = sc.span_id
}

// chain_end closes the active chain execution span.
pub fn (mut h OTelCallbackHandler) chain_end(mut _ctx context.Context, outputs map[string]json2.Any) {
	if h.active_chain_span != '' {
		h.tracer.set_attribute(h.active_chain_span, 'chain.output_count', '${outputs.len}') or {}
		h.tracer.end_span(h.active_chain_span, .ok, '') or {}
		h.active_chain_span = ''
	}
}

// chain_error closes the active chain span with error status.
pub fn (mut h OTelCallbackHandler) chain_error(mut _ctx context.Context, err IError) {
	if h.active_chain_span != '' {
		h.tracer.end_span(h.active_chain_span, .error, err.msg()) or {}
		h.active_chain_span = ''
	}
}

// tool_start starts a tool invocation span.
pub fn (mut h OTelCallbackHandler) tool_start(mut _ctx context.Context, input string) {
	sc := h.tracer.start_span('tool.call',
		attributes: {
			'tool.input': input
		}
	) or { return }
	h.active_tool_span = sc.span_id
}

// tool_end closes the active tool invocation span.
pub fn (mut h OTelCallbackHandler) tool_end(mut _ctx context.Context, output string) {
	if h.active_tool_span != '' {
		h.tracer.set_attribute(h.active_tool_span, 'tool.output_bytes', '${output.len}') or {}
		h.tracer.end_span(h.active_tool_span, .ok, '') or {}
		h.active_tool_span = ''
	}
}

// tool_error closes the active tool span with error status.
pub fn (mut h OTelCallbackHandler) tool_error(mut _ctx context.Context, err IError) {
	if h.active_tool_span != '' {
		h.tracer.end_span(h.active_tool_span, .error, err.msg()) or {}
		h.active_tool_span = ''
	}
}

// agent_action records an agent action event.
pub fn (mut h OTelCallbackHandler) agent_action(mut _ctx context.Context, action schema.AgentAction) {
	if h.active_chain_span != '' {
		h.tracer.add_event(h.active_chain_span, 'agent.action', {
			'tool':       action.tool
			'tool_input': action.tool_input
		}) or {}
	}
}

// agent_finish records an agent finish event.
pub fn (mut h OTelCallbackHandler) agent_finish(mut _ctx context.Context, finish schema.AgentFinish) {
	if h.active_chain_span != '' {
		h.tracer.add_event(h.active_chain_span, 'agent.finish', {
			'outputs': '${finish.return_values.len}'
		}) or {}
	}
}

// retriever_start records a retriever query event.
pub fn (mut h OTelCallbackHandler) retriever_start(mut _ctx context.Context, query string) {
	if h.active_chain_span != '' {
		h.tracer.add_event(h.active_chain_span, 'retriever.start', {
			'query': query
		}) or {}
	}
}

// retriever_end records a retriever completion event.
pub fn (mut h OTelCallbackHandler) retriever_end(mut _ctx context.Context, _query string, documents []schema.Document) {
	if h.active_chain_span != '' {
		h.tracer.add_event(h.active_chain_span, 'retriever.end', {
			'document_count': '${documents.len}'
		}) or {}
	}
}

// streaming_chunk satisfies callbacks.Handler without allocating per token chunk.
pub fn (mut h OTelCallbackHandler) streaming_chunk(mut _ctx context.Context, _chunk []u8) {
	_ = callbacks.Handlers{}
}
