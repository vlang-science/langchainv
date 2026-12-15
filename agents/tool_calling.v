module agents

import context
import json2
import langchainv.jsonschema
import langchainv.llms
import langchainv.schema
import langchainv.security
import langchainv.tools

// ToolCallingAgent turns model tool-call responses into executor actions.
pub struct ToolCallingAgent {
pub:
	model                  llms.Model
	agent_tools            []tools.Tool
	keys                   []string
	result_key             string
	instructions           string
	extra_messages         []schema.Message
	call_options           llms.CallOptions
	strict_tool_validation bool
	tool_policy            ?security.ToolCallPolicy
}

// ToolCallingAgentOptions configures prompts, inputs, output, and model options.
pub struct ToolCallingAgentOptions {
pub:
	input_keys             []string
	output_key             string = 'output'
	system_prompt          string
	extra_messages         []schema.Message
	call_options           llms.CallOptions
	strict_tool_validation bool
	tool_policy            ?security.ToolCallPolicy
}

// new_tool_calling_agent validates and constructs a provider-neutral tool agent.
pub fn new_tool_calling_agent(model llms.Model, agent_tools []tools.Tool, options ToolCallingAgentOptions) !ToolCallingAgent {
	if agent_tools.len == 0 {
		return error('tool-calling agent requires at least one tool')
	}
	if options.input_keys.len == 0 || options.output_key.trim_space() == '' {
		return error('tool-calling agent requires input keys and an output key')
	}
	mut seen_inputs := map[string]bool{}
	for key in options.input_keys {
		if key.trim_space() == '' || key in seen_inputs {
			return error('tool-calling agent input keys must be non-empty and unique')
		}
		seen_inputs[key] = true
	}
	mut seen_tools := map[string]bool{}
	for tool in agent_tools {
		name := tool.spec().name.trim_space()
		if name == '' || name.to_lower() in seen_tools {
			return error('tool-calling agent tool names must be non-empty and unique')
		}
		seen_tools[name.to_lower()] = true
	}
	return ToolCallingAgent{
		model:                  model
		agent_tools:            agent_tools.clone()
		keys:                   options.input_keys.clone()
		result_key:             options.output_key.trim_space()
		instructions:           options.system_prompt
		extra_messages:         options.extra_messages.clone()
		call_options:           options.call_options
		strict_tool_validation: options.strict_tool_validation
		tool_policy:            options.tool_policy
	}
}

// plan asks the model for a tool call or treats assistant text as the final answer.
pub fn (agent ToolCallingAgent) plan(mut ctx context.Context, steps []schema.AgentStep, inputs map[string]string, request_options llms.CallOptions) !PlanResult {
	mut messages := []schema.Message{}
	mut instruction := agent.instructions
	if instruction == '' {
		instruction = 'You are a tool-using assistant. Use the provided functions when useful; otherwise return the final answer as text.'
	}
	instruction += '\nAvailable tools:'
	for tool in agent.agent_tools {
		spec := tool.spec()
		instruction += '\n- ${spec.name}: ${spec.description}'
	}
	messages << schema.text_message(.system, instruction)
	for message in agent.extra_messages {
		messages << message
	}
	mut input_keys := inputs.keys()
	input_keys.sort()
	mut prompt_lines := []string{}
	for key in input_keys {
		prompt_lines << '${key}: ${inputs[key]}'
	}
	messages << schema.text_message(.human, prompt_lines.join('\n'))
	mut index := 0
	for index < steps.len {
		group := steps[index].action.tool_call_group
		mut group_end := index + 1
		if group != '' {
			for group_end < steps.len && steps[group_end].action.tool_call_group == group {
				group_end++
			}
		}
		mut assistant_message := schema.Message{
			role: .ai
		}
		for step_index in index .. group_end {
			step := steps[step_index]
			call_id := replayed_tool_call_id(step.action, step_index)
			assistant_message.parts << schema.ContentPart(schema.ToolCall{
				id:            call_id
				call_type:     'function'
				function_call: schema.FunctionCall{
					name:      step.action.tool
					arguments: step.action.tool_input
				}
			})
		}
		messages << assistant_message
		for step_index in index .. group_end {
			step := steps[step_index]
			messages << schema.Message{
				role:  .tool
				parts: [schema.ContentPart(schema.ToolResult{
					call_id: replayed_tool_call_id(step.action, step_index)
					name:    step.action.tool
					content: step.observation
				})]
			}
		}
		index = group_end
	}
	mut definitions := []schema.ToolDefinition{cap: agent.agent_tools.len}
	for tool in agent.agent_tools {
		spec := tool.spec()
		definitions << schema.ToolDefinition{
			name:        spec.name
			description: spec.description
			parameters:  spec.parameters
		}
	}
	options := merge_call_options(agent.call_options, request_options, definitions)
	response := agent.model.generate_content(mut ctx, messages, options) or {
		return error('tool-calling model request failed: ${err.msg()}')
	}
	if response.choices.len == 0 {
		return ParseError{
			message: 'tool-calling model returned no choices'
		}
	}
	choice := response.choices[0]
	mut specs_by_name := map[string]tools.ToolSpec{}
	for tool in agent.agent_tools {
		spec := tool.spec()
		specs_by_name[spec.name.to_lower()] = spec
	}
	if choice.tool_calls.len > 0 {
		mut actions := []schema.AgentAction{cap: choice.tool_calls.len}
		group := 'agent-round-${steps.len}'
		for call in choice.tool_calls {
			if call.function_call.name.trim_space() == '' {
				return ParseError{
					message: 'model returned a tool call without a function name'
				}
			}
			normalized_args := normalize_function_input(call.function_call.arguments)
			if agent.strict_tool_validation {
				if spec := specs_by_name[call.function_call.name.trim_space().to_lower()] {
					validate_tool_call_arguments(spec, call.function_call.arguments)!
				}
			}
			if policy := agent.tool_policy {
				security.sanitize_tool_call(call.function_call.name, normalized_args, policy)!
			}
			actions << schema.AgentAction{
				tool:            call.function_call.name
				tool_input:      normalized_args
				log:             choice.content
				tool_id:         call.id
				tool_call_group: group
			}
		}
		return PlanResult{
			actions: actions
		}
	}
	if function_call := choice.function_call {
		if function_call.name.trim_space() == '' {
			return ParseError{
				message: 'model returned a function call without a function name'
			}
		}
		normalized_args := normalize_function_input(function_call.arguments)
		if agent.strict_tool_validation {
			if spec := specs_by_name[function_call.name.trim_space().to_lower()] {
				validate_tool_call_arguments(spec, function_call.arguments)!
			}
		}
		if policy := agent.tool_policy {
			security.sanitize_tool_call(function_call.name, normalized_args, policy)!
		}
		return PlanResult{
			actions: [schema.AgentAction{
				tool:            function_call.name
				tool_input:      normalized_args
				log:             choice.content
				tool_call_group: 'agent-round-${steps.len}'
			}]
		}
	}
	mut return_values := map[string]json2.Any{}
	return_values[agent.result_key] = json2.Any(choice.content)
	return PlanResult{
		finish: schema.AgentFinish{
			return_values: return_values
		}
	}
}

// validate_tool_call_arguments enforces JSON decoding and JSON-Schema constraints
// declared in ToolSpec.parameters when strict_tool_validation is enabled.
pub fn validate_tool_call_arguments(spec tools.ToolSpec, raw_args string) ! {
	decoded_args := json2.decode[json2.Any](raw_args, json2.DecoderOptions{}) or {
		return ParseError{
			message: 'tool `${spec.name}` arguments must be valid JSON: ${err.msg()}'
		}
	}
	params_map := spec.parameters.as_map()
	if params_map.len == 0 {
		return
	}
	def := definition_from_json_any(spec.parameters)!
	def.validate_instance(decoded_args) or {
		return ParseError{
			message: 'tool `${spec.name}` argument schema validation failed: ${err.msg()}'
		}
	}
}

fn definition_from_json_any(raw json2.Any) !jsonschema.Definition {
	obj := raw.as_map()
	mut type_val := ?jsonschema.DataType(none)
	if t := obj['type'] {
		if t is string {
			type_val = match t {
				'object' { jsonschema.DataType.object }
				'number' { jsonschema.DataType.number }
				'integer' { jsonschema.DataType.integer }
				'string' { jsonschema.DataType.string }
				'array' { jsonschema.DataType.array }
				'null' { jsonschema.DataType.null_value }
				'boolean' { jsonschema.DataType.boolean }
				else { return error('unsupported JSON Schema type `${t}`') }
			}
		}
	}
	mut required := []string{}
	if req_val := obj['required'] {
		for item in req_val.as_array() {
			required << item.str()
		}
	}
	mut props := map[string]jsonschema.Definition{}
	if props_val := obj['properties'] {
		for key, val in props_val.as_map() {
			props[key] = definition_from_json_any(val)!
		}
	}
	mut enum_vals := []string{}
	if enum_raw := obj['enum'] {
		for item in enum_raw.as_array() {
			enum_vals << item.str()
		}
	}
	mut additional := ?bool(none)
	if add_val := obj['additionalProperties'] {
		if add_val is bool {
			additional = add_val
		}
	}
	return jsonschema.Definition{
		type_:                 type_val
		description:           (obj['description'] or { json2.Any('') }).str()
		required:              required
		properties:            props
		enum_values:           enum_vals
		additional_properties: additional
	}
}

fn replayed_tool_call_id(action schema.AgentAction, step_index int) string {
	return if action.tool_id == '' {
		'agent-step-${step_index}'
	} else {
		action.tool_id
	}
}

fn normalize_function_input(input string) string {
	values := json2.decode[map[string]json2.Any](input, json2.DecoderOptions{}) or {
		return input
	}
	argument := values['__arg1'] or { return input }
	if argument is string {
		return argument
	}
	return input
}

fn merge_call_options(base llms.CallOptions, request llms.CallOptions, tool_definitions []schema.ToolDefinition) llms.CallOptions {
	mut result := base
	if request.model != '' {
		result.model = request.model
	}
	if request.max_tokens > 0 {
		result.max_tokens = request.max_tokens
	}
	if request.candidate_count > 0 {
		result.candidate_count = request.candidate_count
	}
	if request.n > 0 {
		result.n = request.n
	}
	if request.temperature != 0 {
		result.temperature = request.temperature
	}
	if request.top_p != 0 {
		result.top_p = request.top_p
	}
	if request.top_k != 0 {
		result.top_k = request.top_k
	}
	if request.min_length != 0 {
		result.min_length = request.min_length
	}
	if request.max_length != 0 {
		result.max_length = request.max_length
	}
	if request.repetition_penalty != 0 {
		result.repetition_penalty = request.repetition_penalty
	}
	if request.frequency_penalty != 0 {
		result.frequency_penalty = request.frequency_penalty
	}
	if request.presence_penalty != 0 {
		result.presence_penalty = request.presence_penalty
	}
	if request.seed != none {
		result.seed = request.seed
	}
	if request.stop_words.len > 0 {
		result.stop_words = request.stop_words.clone()
	}
	if request.json_mode {
		result.json_mode = true
	}
	if request.response_mime_type != '' {
		result.response_mime_type = request.response_mime_type
	}
	if request.tool_choice != none {
		result.tool_choice = request.tool_choice
	}
	result.tools = tool_definitions.clone()
	result.tools << base.tools
	result.tools << request.tools
	result.functions = base.functions.clone()
	result.functions << request.functions
	if request.function_call_behavior != '' {
		result.function_call_behavior = request.function_call_behavior
	}
	if request.streaming_func != none {
		result.streaming_func = request.streaming_func
	}
	if request.streaming_reasoning_func != none {
		result.streaming_reasoning_func = request.streaming_reasoning_func
	}
	if request.web_search_options != none {
		result.web_search_options = request.web_search_options
	}
	mut metadata := result.metadata.clone()
	for key, value in request.metadata {
		metadata[key] = value
	}
	result.metadata = metadata
	mut provider_options := result.provider_options.clone()
	for key, value in request.provider_options {
		provider_options[key] = value
	}
	result.provider_options = provider_options
	return result
}

// input_keys returns the configured prompt input fields.
pub fn (agent ToolCallingAgent) input_keys() []string {
	return agent.keys.clone()
}

// output_keys returns the configured final answer field.
pub fn (agent ToolCallingAgent) output_keys() []string {
	return [agent.result_key]
}

// get_tools returns the tools made available to the model and executor.
pub fn (agent ToolCallingAgent) get_tools() []tools.Tool {
	return agent.agent_tools.clone()
}
