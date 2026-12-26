module openai

import context
import encoding.base64
import json2
import langchainv.httputil
import langchainv.llms
import langchainv.schema
import x.secret

const max_reasoning_bytes = 1024 * 1024
const max_stream_output_items = 128

struct ResponsesOutputContent {
	content_type string @[json: 'type']
	text         string
	refusal      string
}

struct ResponsesSummary {
	summary_type string @[json: 'type']
	text         string
}

struct ResponsesOutputItem {
	item_type         string @[json: 'type']
	id                string
	role              string
	status            string
	call_id           string
	name              string
	arguments         string
	content           []ResponsesOutputContent
	summary           []ResponsesSummary
	encrypted_content ?string
}

struct ResponsesInputTokensDetails {
	cached_tokens int
}

struct ResponsesOutputTokensDetails {
	reasoning_tokens int
}

struct ResponsesUsage {
	input_tokens          int
	output_tokens         int
	total_tokens          int
	input_tokens_details  ResponsesInputTokensDetails
	output_tokens_details ResponsesOutputTokensDetails
}

struct ResponsesError {
	code    string
	message string
}

struct ResponsesIncompleteDetails {
	reason string
}

struct ResponsesResponse {
	id                 string
	status             string
	output             []ResponsesOutputItem
	usage              ResponsesUsage
	api_error          ?ResponsesError @[json: 'error']
	incomplete_details ?ResponsesIncompleteDetails
}

struct ResponsesStreamEvent {
	event_type   string @[json: 'type']
	delta        string
	item_id      string
	output_index int
	arguments    string
	code         string
	message      string
	item         ResponsesOutputItem
	response     ResponsesResponse
}

struct ResponsesStreamToolAccumulator {
mut:
	id        string
	call_id   string
	name      string
	arguments string
}

struct ResponsesStreamState {
mut:
	content           string
	reasoning         string
	response_id       string
	status            string
	usage             llms.Usage
	reasoning_tokens  int
	tool_accumulators []ResponsesStreamToolAccumulator
	reasoning_items   []ResponsesOutputItem
	final_response    ?ResponsesResponse
	saw_terminal      bool
	error             string
}

// generate_responses_content implements the OpenAI Responses API, including
// streamed output and reasoning-item replay.
fn (client Client) generate_responses_content(mut ctx context.Context, messages []schema.Message, options llms.CallOptions) !llms.Response {
	options.validate()!
	llms.validate_messages(messages)!
	validate_responses_options(options)!
	validate_provider_options(options.provider_options)!
	model := if options.model.trim_space() == '' {
		client.model
	} else {
		options.model.trim_space()
	}
	request := make_responses_request(model, messages, options, client.response_format)!
	if _ := options.streaming_func {
		return client.generate_responses_stream(mut ctx, request, options)
	}
	if _ := options.streaming_reasoning_func {
		return client.generate_responses_stream(mut ctx, request, options)
	}
	body := json2.encode(request, json2.EncoderOptions{})
	if body.len > max_request_bytes {
		return error('OpenAI Responses request exceeds 8 MiB')
	}
	response := client.http_client.do(mut ctx, httputil.Request{
		method:  .post
		url:     '${client.base_url}/responses'
		headers: {
			'Authorization': 'Bearer ${secret.reveal(client.api_key)}'
			'Content-Type':  'application/json'
			'Accept':        'application/json'
		}
		body:    body
	}) or {
		return error('OpenAI Responses request failed: ${err.msg()}')
	}
	if response.status_code < 200 || response.status_code >= 300 {
		return error('OpenAI Responses request returned HTTP ${response.status_code}')
	}
	if response.body.len > max_response_bytes {
		return error('OpenAI Responses response exceeds 16 MiB')
	}
	decoded := json2.decode[ResponsesResponse](response.body, json2.DecoderOptions{}) or {
		return error('could not decode OpenAI Responses response: ${err.msg()}')
	}
	return parse_responses_response(decoded)!
}

fn (client Client) generate_responses_stream(mut ctx context.Context, request map[string]json2.Any, options llms.CallOptions) !llms.Response {
	if client.http_client !is httputil.StreamingHTTPClient {
		return error('configured HTTP transport does not support streaming responses')
	}
	stream_client := client.http_client as httputil.StreamingHTTPClient
	mut stream_request := request.clone()
	stream_request['stream'] = json2.Any(true)
	headers := {
		'Authorization': 'Bearer ${secret.reveal(client.api_key)}'
		'Content-Type':  'application/json'
		'Accept':        'text/event-stream'
	}
	body := json2.encode(stream_request, json2.EncoderOptions{})
	if body.len > max_request_bytes {
		return error('OpenAI Responses request exceeds 8 MiB')
	}
	mut decoder := httputil.new_sse_decoder(max_response_bytes)!
	mut state := &ResponsesStreamState{}
	mut process_event := fn [options, mut state] (mut callback_ctx context.Context, event []u8) {
		if state.saw_terminal {
			return
		}
		if event.bytestr() == '[DONE]' {
			state.saw_terminal = true
			return
		}
		decoded := json2.decode[ResponsesStreamEvent](event.bytestr(), json2.DecoderOptions{}) or {
			state.error = 'could not decode OpenAI Responses streaming event'
			return
		}
		match decoded.event_type {
			'response.created', 'response.in_progress' {
				if decoded.response.id != '' {
					state.response_id = decoded.response.id
				}
			}
			'response.output_item.added', 'response.output_item.done' {
				apply_responses_stream_item(mut state, decoded.item, decoded.output_index) or {
					state.error = err.msg()
					return
				}
			}
			'response.output_text.delta', 'response.refusal.delta' {
				if decoded.delta != '' {
					state.content += decoded.delta
					if callback := options.streaming_func {
						callback(mut callback_ctx, decoded.delta.bytes()) or {
							state.error = 'OpenAI Responses streaming callback failed: ${err.msg()}'
							return
						}
					}
					if callback := options.streaming_reasoning_func {
						callback(mut callback_ctx, []u8{}, decoded.delta.bytes()) or {
							state.error = 'OpenAI Responses reasoning callback failed: ${err.msg()}'
							return
						}
					}
				}
			}
			'response.reasoning_summary_text.delta' {
				if decoded.delta != '' {
					state.reasoning += decoded.delta
					if callback := options.streaming_reasoning_func {
						callback(mut callback_ctx, decoded.delta.bytes(), []u8{}) or {
							state.error = 'OpenAI Responses reasoning callback failed: ${err.msg()}'
							return
						}
					}
				}
			}
			'response.function_call_arguments.delta' {
				apply_responses_arguments_delta(mut state, decoded.output_index, decoded.delta) or {
					state.error = err.msg()
					return
				}
			}
			'response.function_call_arguments.done' {
				if decoded.arguments != '' {
					apply_responses_arguments_delta(mut state, decoded.output_index, '') or {
						state.error = err.msg()
						return
					}
					mut accumulator := state.tool_accumulators[decoded.output_index]
					accumulator.arguments = decoded.arguments
					state.tool_accumulators[decoded.output_index] = accumulator
				}
			}
			'response.completed', 'response.incomplete' {
				state.final_response = decoded.response
				state.status = decoded.response.status
				state.usage = llms.Usage{
					prompt_tokens:     decoded.response.usage.input_tokens
					completion_tokens: decoded.response.usage.output_tokens
					total_tokens:      decoded.response.usage.total_tokens
				}
				state.reasoning_tokens = decoded.response.usage.output_tokens_details.reasoning_tokens
				if decoded.response.id != '' {
					state.response_id = decoded.response.id
				}
				state.saw_terminal = true
			}
			'response.failed' {
				state.error = 'OpenAI Responses API stream failed'
				state.saw_terminal = true
			}
			'error' {
				state.error = if decoded.code != '' {
					'OpenAI Responses API stream error (${decoded.code})'
				} else {
					'OpenAI Responses API stream error'
				}
				state.saw_terminal = true
			}
			else {}
		}
	}
	response := stream_client.do_stream(mut ctx, httputil.Request{
		method:  .post
		url:     '${client.base_url}/responses'
		headers: headers
		body:    body
	}, fn [mut decoder, mut process_event, mut state] (mut callback_ctx context.Context, bytes []u8) ! {
		events := decoder.push(bytes) or {
			return error(err.msg())
		}
		for event in events {
			process_event(mut callback_ctx, event)
			if state.error != '' {
				return error(state.error)
			}
			if state.saw_terminal {
				break
			}
		}
	}) or {
		return error('OpenAI Responses stream failed: ${err.msg()}')
	}
	if response.status_code < 200 || response.status_code >= 300 {
		return error('OpenAI Responses request returned HTTP ${response.status_code}')
	}
	if state.error != '' {
		return error(state.error)
	}
	if !state.saw_terminal {
		for event in decoder.finish()! {
			process_event(mut ctx, event)
			if state.error != '' {
				return error(state.error)
			}
		}
	}
	if final := state.final_response {
		if final.output.len > 0 {
			return parse_responses_response(final)!
		}
	}
	return responses_stream_response(state)!
}

fn apply_responses_stream_item(mut state ResponsesStreamState, item ResponsesOutputItem, output_index int) ! {
	if output_index < 0 || output_index >= max_stream_output_items {
		return error('OpenAI Responses streamed output index is outside the supported range')
	}
	match item.item_type {
		'function_call' {
			for state.tool_accumulators.len <= output_index {
				state.tool_accumulators << ResponsesStreamToolAccumulator{}
			}
			mut accumulator := state.tool_accumulators[output_index]
			if item.id != '' { accumulator.id = item.id }
			if item.call_id != '' { accumulator.call_id = item.call_id }
			if item.name != '' { accumulator.name = item.name }
			if item.arguments != '' { accumulator.arguments = item.arguments }
			state.tool_accumulators[output_index] = accumulator
		}
		'reasoning' {
			state.reasoning_items << item
		}
		else {}
	}
}

fn apply_responses_arguments_delta(mut state ResponsesStreamState, output_index int, delta string) ! {
	if output_index < 0 || output_index >= max_stream_output_items {
		return error('OpenAI Responses streamed output index is outside the supported range')
	}
	for state.tool_accumulators.len <= output_index {
		state.tool_accumulators << ResponsesStreamToolAccumulator{}
	}
	mut accumulator := state.tool_accumulators[output_index]
	accumulator.arguments += delta
	state.tool_accumulators[output_index] = accumulator
}

fn responses_stream_response(state ResponsesStreamState) !llms.Response {
	mut reasoning_parts := []string{}
	mut parts := []schema.ContentPart{}
	for item in state.reasoning_items {
		mut summary_parts := []string{}
		for summary in item.summary {
			if summary.summary_type != 'summary_text' {
				return error('OpenAI Responses returned unsupported reasoning summary `${summary.summary_type}`')
			}
			summary_parts << summary.text
		}
		text := summary_parts.join('')
		reasoning_parts << text
		if text != '' || item.id != '' {
			parts << schema.ContentPart(schema.ThinkingPart{
				text:      text
				signature: item.id
			})
		}
		if encrypted := item.encrypted_content {
			if encrypted != '' {
				parts << schema.ContentPart(schema.RedactedThinkingPart{
					data: encrypted
				})
			}
		}
	}
	if state.content != '' {
		parts << schema.ContentPart(schema.TextPart{
			text: state.content
		})
	}
	mut tool_calls := []schema.ToolCall{}
	for accumulator in state.tool_accumulators {
		if accumulator.name == '' && accumulator.arguments == '' {
			continue
		}
		if accumulator.name == '' {
			return error('OpenAI Responses returned a streamed tool call without a function name')
		}
		call := schema.ToolCall{
			id:            if accumulator.call_id != '' {
				accumulator.call_id
			} else {
				accumulator.id
			}
			call_type:     'function'
			function_call: schema.FunctionCall{
				name:      accumulator.name
				arguments: accumulator.arguments
			}
		}
		tool_calls << call
		parts << schema.ContentPart(call)
	}
	reasoning := if state.reasoning != '' { state.reasoning } else { reasoning_parts.join('') }
	stop_reason := if state.status == 'incomplete' {
		'length'
	} else if tool_calls.len > 0 {
		'tool_calls'
	} else {
		'stop'
	}
	return llms.Response{
		choices: [llms.Choice{
			content:         state.content
			reasoning:       reasoning
			stop_reason:     stop_reason
			tool_calls:      tool_calls
			parts:           parts
			generation_info: {
				'response_id':      json2.Any(state.response_id)
				'status':           json2.Any(state.status)
				'reasoning_tokens': json2.Any(state.reasoning_tokens)
			}
		}]
		usage:   state.usage
	}
}

fn parse_responses_response(decoded ResponsesResponse) !llms.Response {
	if api_error := decoded.api_error {
		if api_error.code != '' || api_error.message != '' {
			return error('OpenAI Responses API returned an error${if api_error.code != '' {
				' (${api_error.code})'
			} else {
				''
			}}')
		}
	}
	if decoded.status == 'failed' {
		return error('OpenAI Responses API response failed')
	}
	choice := parse_responses_choice(decoded)!
	return llms.Response{
		choices: [choice]
		usage:   llms.Usage{
			prompt_tokens:     decoded.usage.input_tokens
			completion_tokens: decoded.usage.output_tokens
			total_tokens:      decoded.usage.total_tokens
		}
	}
}

fn parse_responses_choice(decoded ResponsesResponse) !llms.Choice {
	mut text_parts := []string{}
	mut reasoning_parts := []string{}
	mut tool_calls := []schema.ToolCall{}
	mut parts := []schema.ContentPart{}
	for item in decoded.output {
		match item.item_type {
			'message' {
				for content in item.content {
					match content.content_type {
						'output_text' {
							if content.text != '' {
								text_parts << content.text
								parts << schema.ContentPart(schema.TextPart{
									text: content.text
								})
							}
						}
						'refusal' {
							if content.refusal != '' {
								text_parts << content.refusal
								parts << schema.ContentPart(schema.TextPart{
									text: content.refusal
								})
							}
						}
						else {
							return error('OpenAI Responses returned unsupported message content `${content.content_type}`')
						}
					}
				}
			}
			'reasoning' {
				mut summary_parts := []string{}
				for summary in item.summary {
					if summary.summary_type != 'summary_text' {
						return error('OpenAI Responses returned unsupported reasoning summary `${summary.summary_type}`')
					}
					summary_parts << summary.text
				}
				reasoning_text := summary_parts.join('')
				if reasoning_text != '' || item.id != '' {
					reasoning_parts << reasoning_text
					parts << schema.ContentPart(schema.ThinkingPart{
						text:      reasoning_text
						signature: item.id
					})
				}
				if encrypted := item.encrypted_content {
					if encrypted != '' {
						parts << schema.ContentPart(schema.RedactedThinkingPart{
							data: encrypted
						})
					}
				}
			}
			'function_call' {
				if item.name.trim_space() == '' {
					return error('OpenAI Responses returned a tool call without a function name')
				}
				call := schema.ToolCall{
					id:            if item.call_id != '' { item.call_id } else { item.id }
					call_type:     'function'
					function_call: schema.FunctionCall{
						name:      item.name
						arguments: item.arguments
					}
				}
				tool_calls << call
				parts << schema.ContentPart(call)
			}
			else {
				return error('OpenAI Responses returned unsupported output item `${item.item_type}`')
			}
		}
	}
	if text_parts.len == 0 && reasoning_parts.len == 0 && tool_calls.len == 0 {
		return error('OpenAI Responses returned no text, reasoning, or tool-call content')
	}
	return llms.Choice{
		content:         text_parts.join('')
		reasoning:       reasoning_parts.join('')
		stop_reason:     responses_stop_reason(decoded, tool_calls.len > 0)
		tool_calls:      tool_calls
		parts:           parts
		generation_info: {
			'response_id':      json2.Any(decoded.id)
			'status':           json2.Any(decoded.status)
			'reasoning_tokens': json2.Any(decoded.usage.output_tokens_details.reasoning_tokens)
		}
	}
}

fn responses_stop_reason(decoded ResponsesResponse, has_tool_calls bool) string {
	if decoded.status == 'incomplete' {
		if details := decoded.incomplete_details {
			return match details.reason {
				'max_output_tokens' { 'length' }
				else { details.reason }
			}
		}
		return 'length'
	}
	if has_tool_calls {
		return 'tool_calls'
	}
	return 'stop'
}

fn validate_responses_options(options llms.CallOptions) ! {
	if options.top_k != 0 || options.min_length != 0 || options.max_length != 0
		|| options.repetition_penalty != 0 {
		return error('OpenAI Responses API does not support one or more requested generation options')
	}
	if options.stop_words.len > 0 {
		return error('OpenAI Responses API does not support stop sequences')
	}
	if options.n > 1 || options.candidate_count > 1 {
		return error('OpenAI Responses API supports one candidate')
	}
	if options.presence_penalty != 0 || options.frequency_penalty != 0 {
		return error('OpenAI Responses API does not support presence or frequency penalties')
	}
	if options.seed != none {
		return error('OpenAI Responses API does not support a random seed')
	}
	if options.function_call_behavior != '' {
		return error('OpenAI Responses API does not support legacy function call behavior')
	}
	if options.response_mime_type != '' && options.response_mime_type != 'application/json' {
		return error('unsupported OpenAI response MIME type `${options.response_mime_type}`')
	}
}

fn make_responses_request(model string, messages []schema.Message, options llms.CallOptions, response_format ?ResponseFormat) !map[string]json2.Any {
	mut instructions := []string{}
	mut input := []json2.Any{}
	for message in messages {
		if message.role == .system {
			for part in message.parts {
				match part {
					schema.TextPart {
						instructions << part.text
					}
					else {
						return error('OpenAI Responses system messages support text parts only')
					}
				}
			}
			continue
		}
		input << convert_responses_message(message)!
	}
	if input.len == 0 {
		return error('OpenAI Responses requires at least one non-system message')
	}
	mut tools := []json2.Any{}
	for definition in options.tools {
		if definition.name.trim_space() == '' {
			return error('OpenAI tool name must not be empty')
		}
		tools << json2.Any(responses_tool_definition(definition))
	}
	for definition in options.functions {
		if definition.name.trim_space() == '' {
			return error('OpenAI function name must not be empty')
		}
		tools << json2.Any(responses_tool_definition(definition))
	}
	mut tool_choice := json2.Any(json2.null)
	mut has_tool_choice := false
	if choice := options.tool_choice {
		if choice.name != '' {
			tool_choice = json2.Any({
				'type': json2.Any('function')
				'name': json2.Any(choice.name)
			})
			has_tool_choice = true
		} else if choice.mode in ['none', 'auto', 'required'] {
			tool_choice = json2.Any(choice.mode)
			has_tool_choice = true
		} else {
			return error('unsupported OpenAI tool choice mode `${choice.mode}`')
		}
	}
	mut text := map[string]json2.Any{}
	if options.json_mode || options.response_mime_type == 'application/json' {
		text['format'] = json2.Any({
			'type': json2.Any('json_object')
		})
	}
	if format := response_format {
		match format.kind {
			'json_object' {
				text['format'] = json2.Any({
					'type': json2.Any('json_object')
				})
			}
			'json_schema' {
				schema_definition := format.json_schema or {
					return error('OpenAI json_schema response format requires a schema definition')
				}
				mut wire_format := map[string]json2.Any{
					'type':   json2.Any('json_schema')
					'name':   json2.Any(schema_definition.name)
					'schema': json2.Any(schema_definition.schema)
				}
				if schema_definition.description != '' {
					wire_format['description'] = json2.Any(schema_definition.description)
				}
				if schema_definition.strict {
					wire_format['strict'] = json2.Any(true)
				}
				text['format'] = json2.Any(wire_format)
			}
			else {
				return error('OpenAI response format kind must be json_object or json_schema')
			}
		}
	}
	mut metadata := map[string]json2.Any{}
	for key, value in options.metadata {
		if key.starts_with('openai:') || key == 'thinking_config' {
			continue
		}
		if value !is string {
			return error('OpenAI Responses metadata values must be strings')
		}
		metadata[key] = value
	}
	mut result := map[string]json2.Any{
		'model': json2.Any(model)
		'input': json2.Any(input)
	}
	if instructions.len > 0 {
		result['instructions'] = json2.Any(instructions.join('\n'))
	}
	if metadata.len > 0 {
		result['metadata'] = json2.Any(metadata)
	}
	if tools.len > 0 {
		result['tools'] = json2.Any(tools)
	}
	if has_tool_choice {
		result['tool_choice'] = tool_choice
	}
	if text.len > 0 {
		result['text'] = json2.Any(text)
	}
	if options.max_tokens > 0 {
		result['max_output_tokens'] = json2.Any(options.max_tokens)
	}
	if !is_reasoning_model(model) {
		result['temperature'] = json2.Any(options.temperature)
		if options.top_p != 0 {
			result['top_p'] = json2.Any(options.top_p)
		}
	} else if options.temperature != 0 || options.top_p != 0 {
		return error('sampling controls are not supported for OpenAI reasoning models')
	}
	for key, value in options.provider_options {
		result[key] = value
	}
	return result
}

fn responses_tool_definition(definition schema.ToolDefinition) map[string]json2.Any {
	mut tool := map[string]json2.Any{
		'type':       json2.Any('function')
		'name':       json2.Any(definition.name)
		'parameters': definition.parameters
	}
	if definition.description != '' {
		tool['description'] = json2.Any(definition.description)
	}
	if definition.strict {
		tool['strict'] = json2.Any(true)
	}
	return tool
}

fn convert_responses_message(message schema.Message) ![]json2.Any {
	match message.role {
		.system {
			return error('OpenAI Responses system messages are encoded as instructions')
		}
		.human, .generic {
			mut content := []json2.Any{}
			for part in message.parts {
				match part {
					schema.TextPart {
						content << responses_text_content('input_text', part.text)
					}
					schema.ImageURLPart {
						mut image := map[string]json2.Any{
							'type':      json2.Any('input_image')
							'image_url': json2.Any(part.url)
						}
						if part.detail != '' {
							image['detail'] = json2.Any(part.detail)
						}
						content << json2.Any(image)
					}
					schema.BinaryPart {
						if part.mime_type !in ['image/jpeg', 'image/png', 'image/gif', 'image/webp'] {
							return error('OpenAI binary image MIME type is unsupported')
						}
						if part.data.len == 0 || part.data.len > max_inline_image_bytes {
							return error('OpenAI inline image must be between 1 byte and 5 MiB')
						}
						data_url := 'data:${part.mime_type};base64,${base64.encode(part.data)}'
						content << json2.Any({
							'type':      json2.Any('input_image')
							'image_url': json2.Any(data_url)
						})
					}
					else {
						return error('OpenAI Responses user messages support text and image parts')
					}
				}
			}
			if content.len == 0 {
				return error('OpenAI Responses message has no supported content')
			}
			return [json2.Any({
				'role':    json2.Any('user')
				'content': json2.Any(content)
			})]
		}
		.ai {
			mut content := []json2.Any{}
			mut call_items := []json2.Any{}
			mut items := []json2.Any{}
			mut pending_reasoning := -1
			for part in message.parts {
				match part {
					schema.TextPart {
						content << responses_text_content('output_text', part.text)
						pending_reasoning = -1
					}
					schema.ToolCall {
						if part.function_call.name.trim_space() == '' {
							return error('OpenAI tool call name must not be empty')
						}
						call_items << json2.Any({
							'type':      json2.Any('function_call')
							'call_id':   json2.Any(part.id)
							'name':      json2.Any(part.function_call.name)
							'arguments': json2.Any(part.function_call.arguments)
						})
						pending_reasoning = -1
					}
					schema.ThinkingPart {
						if part.text.len > max_reasoning_bytes || part.signature.len > max_reasoning_bytes {
							return error('OpenAI reasoning replay exceeds the 1 MiB size limit')
						}
						mut summary := []json2.Any{}
						if part.text != '' {
							summary << json2.Any({
								'type': json2.Any('summary_text')
								'text': json2.Any(part.text)
							})
						}
						mut item := map[string]json2.Any{
							'type':    json2.Any('reasoning')
							'summary': json2.Any(summary)
						}
						if part.signature != '' {
							item['id'] = json2.Any(part.signature)
						}
						items << json2.Any(item)
						pending_reasoning = items.len - 1
					}
					schema.RedactedThinkingPart {
						if part.data.trim_space() == '' || part.data.len > max_reasoning_bytes {
							return error('OpenAI redacted reasoning replay requires opaque data up to 1 MiB')
						}
						if pending_reasoning >= 0 {
							mut item := items[pending_reasoning].as_map()
							item['encrypted_content'] = json2.Any(part.data)
							items[pending_reasoning] = json2.Any(item)
							pending_reasoning = -1
						} else {
							items << json2.Any({
								'type':              json2.Any('reasoning')
								'encrypted_content': json2.Any(part.data)
							})
						}
					}
					else {
						return error('OpenAI Responses assistant messages support text, reasoning, and tool-call parts')
					}
				}
			}
			if content.len > 0 {
				items << json2.Any({
					'role':    json2.Any('assistant')
					'content': json2.Any(content)
				})
			}
			for item in call_items {
				items << item
			}
			return items
		}
		.tool {
			if message.parts.len != 1 {
				return error('OpenAI Responses tool messages require exactly one tool result')
			}
			part := message.parts[0]
			match part {
				schema.ToolResult {
					return [json2.Any({
						'type':    json2.Any('function_call_output')
						'call_id': json2.Any(part.call_id)
						'output':  json2.Any(part.content)
					})]
				}
				else {
					return error('OpenAI Responses tool messages require a tool result part')
				}
			}
		}
	}
}

fn responses_text_content(content_type string, text string) json2.Any {
	return json2.Any({
		'type': json2.Any(content_type)
		'text': json2.Any(text)
	})
}
