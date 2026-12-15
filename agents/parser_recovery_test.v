module agents

import context
import json2
import langchainv.llms
import langchainv.schema
import langchainv.tools

struct ParserFixtureAgent {
	state &ParserFixtureAgentState
}

struct ParserFixtureAgentState {
mut:
	calls          int
	parse_failures int
	generic_error  bool
	steps_seen     []schema.AgentStep
}

fn (agent ParserFixtureAgent) plan(mut _ctx context.Context, steps []schema.AgentStep, _inputs map[string]string, _options llms.CallOptions) !PlanResult {
	mut state := agent.state
	state.calls++
	state.steps_seen = steps.clone()
	if state.calls <= state.parse_failures {
		return ParseError{
			message: 'malformed model output ${state.calls}'
		}
	}
	if state.generic_error {
		return error('transport failed')
	}
	return PlanResult{
		finish: schema.AgentFinish{
			return_values: {
				'output': json2.Any('done')
			}
		}
	}
}

fn (_agent ParserFixtureAgent) input_keys() []string {
	return ['question']
}

fn (_agent ParserFixtureAgent) output_keys() []string {
	return ['output']
}

fn (_agent ParserFixtureAgent) get_tools() []tools.Tool {
	return []
}

struct ParserEchoTool {}

fn (_tool ParserEchoTool) spec() tools.ToolSpec {
	return tools.ToolSpec{
		name:        'echo'
		description: 'Returns the provided text'
		parameters:  json2.Any(map[string]json2.Any{})
	}
}

fn (_tool ParserEchoTool) call(mut _ctx context.Context, input string) !string {
	return 'echo:${input}'
}

struct ParserChatModel {}

fn (_model ParserChatModel) generate_content(mut _ctx context.Context, _messages []schema.Message, _options llms.CallOptions) !llms.Response {
	return llms.Response{
		choices: [llms.Choice{
			content: 'initialized answer'
		}]
	}
}

struct ParserToolCallModel {}

fn (_model ParserToolCallModel) generate_content(mut _ctx context.Context, _messages []schema.Message, _options llms.CallOptions) !llms.Response {
	return llms.Response{
		choices: [llms.Choice{
			tool_calls: [schema.ToolCall{
				id:            'bad-args'
				call_type:     'function'
				function_call: schema.FunctionCall{
					name:      'echo'
					arguments: 'not json'
				}
			}]
		}]
	}
}

struct ParserCompletionModel {}

fn (_model ParserCompletionModel) complete(mut _ctx context.Context, _prompt string, _options llms.CallOptions) !string {
	return 'Final Answer: unused'
}

fn test_executor_recovers_typed_parse_error_with_custom_formatter() {
	mut state := &ParserFixtureAgentState{
		parse_failures: 1
	}
	executor := new_executor(ParserFixtureAgent{
		state: state
	}, ExecutorOptions{
		max_iterations:       2
		parser_error_handler: new_parser_error_handler(fn (message string) string {
			return 'Repair this output: ${message}'
		})
	}) or { panic(err) }
	mut ctx := context.background()
	result := executor.call(mut ctx, {
		'question': json2.Any('hello')
	}) or { panic(err) }
	assert (result['output'] or { panic('missing output') }) == json2.Any('done')
	assert state.calls == 2
	assert state.steps_seen.len == 1
	assert state.steps_seen[0].action.tool == '_invalid_output'
	assert state.steps_seen[0].observation == 'Repair this output: malformed model output 1'
}

fn test_executor_parser_handler_uses_error_message_without_formatter() {
	mut state := &ParserFixtureAgentState{
		parse_failures: 1
	}
	executor := new_executor(ParserFixtureAgent{
		state: state
	}, ExecutorOptions{
		max_iterations:       2
		parser_error_handler: ParserErrorHandler{}
	}) or { panic(err) }
	mut ctx := context.background()
	executor.call(mut ctx, {
		'question': json2.Any('hello')
	}) or { panic(err) }
	assert state.steps_seen.len == 1
	assert state.steps_seen[0].observation == 'malformed model output 1'
}

fn test_executor_parser_handler_does_not_recover_generic_errors() {
	mut state := &ParserFixtureAgentState{
		generic_error: true
	}
	executor := new_executor(ParserFixtureAgent{
		state: state
	}, ExecutorOptions{
		max_iterations:       3
		parser_error_handler: ParserErrorHandler{}
	}) or { panic(err) }
	mut ctx := context.background()
	executor.call(mut ctx, {
		'question': json2.Any('hello')
	}) or {
		assert err.msg().contains('agent planning failed: transport failed')
		assert state.calls == 1
		return
	}
	assert false, 'expected generic plan errors to fail even with a parser handler'
}

fn test_executor_parser_handler_exhausts_iterations() {
	mut state := &ParserFixtureAgentState{
		parse_failures: 10
	}
	executor := new_executor(ParserFixtureAgent{
		state: state
	}, ExecutorOptions{
		max_iterations:       2
		parser_error_handler: ParserErrorHandler{}
	}) or { panic(err) }
	mut ctx := context.background()
	executor.call(mut ctx, {
		'question': json2.Any('hello')
	}) or {
		assert err.msg().contains('did not finish within 2 iterations')
		assert state.calls == 2
		assert state.steps_seen.len == 1
		return
	}
	assert false, 'expected repeated parse errors to exhaust iterations'
}

fn test_parser_error_handler_bounds_observation() {
	mut state := &ParserFixtureAgentState{
		parse_failures: 1
	}
	executor := new_executor(ParserFixtureAgent{
		state: state
	}, ExecutorOptions{
		max_iterations:       2
		parser_error_handler: new_parser_error_handler(fn (_message string) string {
			return 'x'.repeat(max_parsing_error_bytes + 500)
		})
	}) or { panic(err) }
	mut ctx := context.background()
	executor.call(mut ctx, {
		'question': json2.Any('hello')
	}) or { panic(err) }
	assert state.steps_seen.len == 1
	assert state.steps_seen[0].observation.len == max_parsing_error_bytes
}

fn test_stateful_executor_recovers_typed_parse_error() {
	mut state := &ParserFixtureAgentState{
		parse_failures: 1
	}
	store := new_in_memory_checkpoint_store(2) or { panic(err) }
	mut executor := new_stateful_executor(ParserFixtureAgent{
		state: state
	}, store, StatefulOptions{
		executor: ExecutorOptions{
			max_iterations:       2
			parser_error_handler: new_parser_error_handler(fn (message string) string {
				return 'fix: ${message}'
			})
		}
	}) or { panic(err) }
	mut ctx := context.background()
	run_state := executor.run(mut ctx, 'run-1', 'thread-1', {
		'question': json2.Any('hello')
	}) or { panic(err) }
	assert run_state.status == .completed
	assert state.calls == 2
	assert run_state.steps.len == 1
	assert run_state.steps[0].observation == 'fix: malformed model output 1'
}

fn test_initialize_tool_agent_builds_openai_functions_preset() {
	mut executor := initialize_tool_agent(ParserChatModel{}, [ParserEchoTool{}], .openai_functions, ToolCallingAgentOptions{
		input_keys: ['input']
	}, ExecutorOptions{
		max_iterations: 2
	}) or { panic(err) }
	assert executor.agent.input_keys() == ['input']
	mut ctx := context.background()
	result := executor.call(mut ctx, {
		'input': json2.Any('hello')
	}) or { panic(err) }
	assert (result['output'] or { panic('missing output') }) == json2.Any('initialized answer')
}

fn test_initialize_agent_rejects_tool_agent_types() {
	initialize_agent(ParserCompletionModel{}, [ParserEchoTool{}], .openai_functions, ReactOptions{}, ExecutorOptions{}) or {
		assert err.msg().contains('initialize_tool_agent')
		return
	}
	assert false, 'expected initialize_agent to reject a tool-calling type'
}

fn test_initialize_tool_agent_rejects_text_agent_types() {
	initialize_tool_agent(ParserChatModel{}, [ParserEchoTool{}], .react, ToolCallingAgentOptions{
		input_keys: ['input']
	}, ExecutorOptions{}) or {
		assert err.msg().contains('initialize_agent')
		return
	}
	assert false, 'expected initialize_tool_agent to reject a text-agent type'
}

fn test_initialize_tool_agent_forwards_strict_validation() {
	executor := initialize_tool_agent(ParserToolCallModel{}, [ParserEchoTool{}], .openai_functions, ToolCallingAgentOptions{
		input_keys:             ['input']
		strict_tool_validation: true
	}, ExecutorOptions{}) or { panic(err) }
	mut ctx := context.background()
	executor.agent.plan(mut ctx, [], {
		'input': 'hello'
	}, llms.CallOptions{}) or {
		assert err is ParseError
		assert err.msg().contains('must be valid JSON')
		return
	}
	assert false, 'expected strict validation to reach the OpenAI functions preset'
}
