// Package agents provides initialization helpers for supported agent presets.
module agents

import langchainv.llms
import langchainv.tools

// AgentType selects a built-in agent preset. Text-based presets are created by
// initialize_agent; tool-calling presets are created by initialize_tool_agent.
pub enum AgentType {
	react
	conversational_react
	openai_functions
	tool_calling
}

// str returns the preset name used in diagnostics.
pub fn (agent_type AgentType) str() string {
	return match agent_type {
		.react { 'react' }
		.conversational_react { 'conversational_react' }
		.openai_functions { 'openai_functions' }
		.tool_calling { 'tool_calling' }
	}
}

// initialize_agent creates a text-based preset and wraps it in a bounded executor.
// Agent-specific prompt and model settings belong in ReactOptions; execution
// limits, memory, callbacks, and request defaults belong in ExecutorOptions.
// Use initialize_tool_agent for .openai_functions and .tool_calling.
pub fn initialize_agent(model llms.CompletionModel, agent_tools []tools.Tool, agent_type AgentType, agent_options ReactOptions, executor_options ExecutorOptions) !Executor {
	agent := match agent_type {
		.react { new_react_agent(model, agent_tools, agent_options)! }
		.conversational_react {
			new_conversational_react_agent(model, agent_tools, agent_options)!
		}
		else {
			return error('agent type `${agent_type}` requires a tool-calling model; use initialize_tool_agent')
		}
	}
	return new_executor(agent, executor_options)
}

// initialize_tool_agent creates a tool-calling preset and wraps it in a bounded
// executor. Agent-specific prompt and model settings belong in
// ToolCallingAgentOptions; execution limits, memory, callbacks, and request
// defaults belong in ExecutorOptions. Use initialize_agent for .react and
// .conversational_react.
pub fn initialize_tool_agent(model llms.Model, agent_tools []tools.Tool, agent_type AgentType, agent_options ToolCallingAgentOptions, executor_options ExecutorOptions) !Executor {
	agent := match agent_type {
		.openai_functions {
			Agent(new_openai_functions_agent(model, agent_tools, OpenAIFunctionsAgentOptions{
				input_keys:             agent_options.input_keys.clone()
				output_key:             agent_options.output_key
				system_prompt:          agent_options.system_prompt
				extra_messages:         agent_options.extra_messages.clone()
				call_options:           agent_options.call_options
				strict_tool_validation: agent_options.strict_tool_validation
				tool_policy:            agent_options.tool_policy
			})!)
		}
		.tool_calling {
			Agent(new_tool_calling_agent(model, agent_tools, agent_options)!)
		}
		else {
			return error('agent type `${agent_type}` is not a tool-calling preset; use initialize_agent')
		}
	}
	return new_executor(agent, executor_options)
}
