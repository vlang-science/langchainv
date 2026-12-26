// Package bridge connects LangChainV tools/documents with V's standard-library
// Model Context Protocol (`vlib/mcp`) client and server implementations.
module bridge

import context
import json2
import mcp
import net.http
import langchainv.schema
import langchainv.tools

// ServerBridgeConfig configures a LangChainV-backed MCP server.
@[params]
pub struct ServerBridgeConfig {
pub:
	name         string = 'langchainv-mcp-server'
	version      string = '0.2.0'
	instructions string
	http_path    string = '/mcp'
}

// LangChainMCPServer wraps vlib's mcp.Server and exposes LangChainV tools and
// documents over standard MCP stdio or Streamable HTTP transports.
@[heap]
pub struct LangChainMCPServer {
pub mut:
	server mcp.Server
}

// new_server_bridge creates a bounded MCP server bridge backed by vlib/mcp.
pub fn new_server_bridge(config ServerBridgeConfig) LangChainMCPServer {
	return LangChainMCPServer{
		server: mcp.new_server(
			name:         if config.name.trim_space() == '' {
				'langchainv-mcp-server'
			} else {
				config.name
			}
			version:      if config.version.trim_space() == '' {
				'0.2.0'
			} else {
				config.version
			}
			instructions: config.instructions
			http_path:    if config.http_path.trim_space() == '' {
				'/mcp'
			} else {
				config.http_path
			}
		)
	}
}

// register_tool adapts a LangChainV tools.Tool and registers it on the MCP server.
pub fn (mut bridge LangChainMCPServer) register_tool(tool tools.Tool) ! {
	spec := tool.spec()
	if spec.name.trim_space() == '' {
		return error('cannot register MCP tool with an empty name')
	}
	input_schema := if spec.parameters.as_map().len > 0 {
		json2.encode(spec.parameters, json2.EncoderOptions{})
	} else {
		'{"type":"object","properties":{}}'
	}
	bridge.server.add_tool(mcp.Tool{
		name:         spec.name
		description:  spec.description
		input_schema: input_schema
	}, fn [tool] (mcp_ctx mcp.Context, arguments string) !mcp.ToolResult {
		if mcp_ctx.is_cancelled() {
			return error('MCP request cancelled')
		}
		mut ctx := context.background()
		result := tool.call(mut ctx, arguments)!
		return mcp.tool_text_result(result)
	})!
}

// register_tools registers multiple LangChainV tools on the MCP server.
pub fn (mut bridge LangChainMCPServer) register_tools(tool_list []tools.Tool) ! {
	for tool in tool_list {
		bridge.register_tool(tool)!
	}
}

// register_document_resource exposes a LangChainV Document as a read-only MCP resource.
pub fn (mut bridge LangChainMCPServer) register_document_resource(uri string, name string, doc schema.Document) ! {
	if uri.trim_space() == '' || name.trim_space() == '' {
		return error('MCP resource uri and name are required')
	}
	content := doc.page_content
	bridge.server.add_resource(mcp.Resource{
		uri:         uri
		name:        name
		description: 'LangChainV document resource'
		mime_type:   'text/plain'
	}, fn [uri, content] (_mcp_ctx mcp.Context, _req_uri string) !mcp.ReadResourceResult {
		return mcp.ReadResourceResult{
			contents: [
				mcp.ResourceContents{
					uri:       uri
					mime_type: 'text/plain'
					text:      content
				},
			]
		}
	})!
}

// handle_http_request dispatches one HTTP MCP request in-process.
pub fn (mut bridge LangChainMCPServer) handle_http_request(req http.Request) http.Response {
	return bridge.server.handle_http_request(req)
}

// set_server_card validates and publishes a static MCP Server Card on `/mcp/server-card`.
pub fn (mut bridge LangChainMCPServer) set_server_card(card mcp.ServerCard) ! {
	bridge.server.set_server_card(card)!
}

// server_card_json returns the JSON representation of the configured Server Card.
pub fn (bridge &LangChainMCPServer) server_card_json() string {
	return bridge.server.server_card_json()
}

// ClientSession wraps an initialized vlib/mcp Client.
@[heap]
pub struct ClientSession {
pub mut:
	client  mcp.Client
	next_id int = 1000
}

// connect_in_process creates a ClientSession wired directly to a LangChainMCPServer.
pub fn (mut bridge LangChainMCPServer) connect_in_process(client_name string, client_version string) &ClientSession {
	mut transport := &InProcessHTTPTransport{
		bridge: &bridge
	}
	client := mcp.new_client(transport, mcp.ClientConfig{
		client_info: mcp.Implementation{
			name:    client_name
			version: client_version
		}
	})
	return &ClientSession{
		client: client
	}
}

// connect_in_process_2026 creates a stateless MCP 2026-07-28 ClientSession wired directly to a LangChainMCPServer.
pub fn (mut bridge LangChainMCPServer) connect_in_process_2026(client_name string, client_version string) &ClientSession {
	mut transport := &InProcessHTTPTransport{
		bridge:         &bridge
		stateless_2026: true
	}
	client := mcp.new_client(transport, mcp.ClientConfig{
		protocol_version: mcp.protocol_version_2026_07_28
		stateless_2026:   true
		client_info:      mcp.Implementation{
			name:    client_name
			version: client_version
		}
	})
	return &ClientSession{
		client: client
	}
}

// connect_http creates a ClientSession connected to a Streamable HTTP MCP endpoint.
pub fn connect_http(url string, client_name string, client_version string) !&ClientSession {
	client := mcp.connect_http(url, mcp.ClientConfig{
		client_info: mcp.Implementation{
			name:    client_name
			version: client_version
		}
	})!
	return &ClientSession{
		client: client
	}
}

// connect_2026_http creates a stateless MCP 2026-07-28 ClientSession over Streamable HTTP.
pub fn connect_2026_http(url string, client_name string, client_version string) !&ClientSession {
	client := mcp.connect_2026(url, mcp.ClientConfig{
		client_info: mcp.Implementation{
			name:    client_name
			version: client_version
		}
	})!
	return &ClientSession{
		client: client
	}
}

// connect_stdio creates a ClientSession connected to a stdio MCP subprocess.
pub fn connect_stdio(command string, args []string, client_name string, client_version string) !&ClientSession {
	client := mcp.connect_stdio(command, args, mcp.ClientConfig{
		client_info: mcp.Implementation{
			name:    client_name
			version: client_version
		}
	})!
	return &ClientSession{
		client: client
	}
}

// initialize performs the MCP handshake and returns the server name.
pub fn (mut session ClientSession) initialize() !string {
	res := session.client.initialize()!
	return res.server_info.name
}

// list_tools_json returns the raw JSON result from `tools/list`.
pub fn (mut session ClientSession) list_tools_json() !string {
	resp := session.client.request_message('tools/list', mcp.empty_object)!
	if resp.error.code != 0 {
		return error('MCP tools/list failed (${resp.error.code}): ${resp.error.message}')
	}
	return resp.result
}

// server_discover queries the MCP 2026-07-28 `server/discover` endpoint and returns raw JSON.
pub fn (mut session ClientSession) server_discover() !string {
	resp := session.client.request_message('server/discover', mcp.empty_object)!
	if resp.error.code != 0 {
		return error('MCP server/discover failed (${resp.error.code}): ${resp.error.message}')
	}
	return resp.result
}

// discover_tools lists tools from the MCP server and adapts each one into a LangChainV `tools.Tool`.
pub fn (mut session ClientSession) discover_tools() ![]tools.Tool {
	raw := session.list_tools_json()!
	root := (json2.decode[json2.Any](raw, json2.DecoderOptions{}) or {
		return error('invalid MCP tools/list JSON: ${err.msg()}')
	}).as_map()
	tool_list := (root['tools'] or { return []tools.Tool{} }).as_array()
	mut out := []tools.Tool{cap: tool_list.len}
	for entry in tool_list {
		obj := entry.as_map()
		name := (obj['name'] or { continue }).str()
		desc := (obj['description'] or { json2.Any('') }).str()
		schema_val := obj['inputSchema'] or {
			json2.Any({
				'type':       json2.Any('object')
				'properties': json2.Any(map[string]json2.Any{})
			})
		}
		adapter := new_mcp_tool_adapter(session, name, desc, schema_val)!
		out << tools.Tool(adapter)
	}
	return out
}

struct ReadResourceParams {
	uri string
}

// read_resource_json returns the raw JSON result from `resources/read`.
pub fn (mut session ClientSession) read_resource_json(uri string) !string {
	resp := session.client.request_message('resources/read', ReadResourceParams{
		uri: uri
	})!
	if resp.error.code != 0 {
		return error('MCP resources/read failed (${resp.error.code}): ${resp.error.message}')
	}
	return resp.result
}

// call_tool invokes `tools/call` and joins returned text blocks.
pub fn (mut session ClientSession) call_tool(name string, arguments json2.Any) !string {
	session.next_id++
	params_json := json2.encode(json2.Any({
		'name':      json2.Any(name)
		'arguments': arguments
	}), json2.EncoderOptions{})
	resp := session.client.send_request(mcp.Request{
		id:     '${session.next_id}'
		method: 'tools/call'
		params: params_json
	})!
	if resp.error.code != 0 {
		return error('MCP tool `${name}` failed (${resp.error.code}): ${resp.error.message}')
	}
	result_map := (json2.decode[json2.Any](resp.result, json2.DecoderOptions{}) or {
		return error('invalid MCP tools/call result JSON')
	}).as_map()
	if is_err := result_map['isError'] {
		if is_err.bool() {
			return error('MCP tool `${name}` returned error: ${resp.result}')
		}
	}
	content_arr := (result_map['content'] or { return '' }).as_array()
	mut texts := []string{}
	for item in content_arr {
		obj := item.as_map()
		if text_val := obj['text'] {
			texts << text_val.str()
		}
	}
	return texts.join('\n')
}

// close shuts down the underlying MCP client transport.
pub fn (mut session ClientSession) close() {
	session.client.close()
}

// MCPToolAdapter adapts a remote or in-process MCP tool into langchainv.tools.Tool.
pub struct MCPToolAdapter {
pub:
	tool_spec tools.ToolSpec
mut:
	session &ClientSession
}

// new_mcp_tool_adapter wraps an MCP ClientSession tool as a LangChainV Tool.
pub fn new_mcp_tool_adapter(session &ClientSession, name string, description string, input_schema json2.Any) !MCPToolAdapter {
	if name.trim_space() == '' {
		return error('MCP tool name cannot be empty')
	}
	return MCPToolAdapter{
		session:   session
		tool_spec: tools.ToolSpec{
			name:        name
			description: description
			parameters:  input_schema
		}
	}
}

// spec returns the LangChainV ToolSpec for this MCP-backed tool.
pub fn (adapter MCPToolAdapter) spec() tools.ToolSpec {
	return adapter.tool_spec
}

// call invokes `tools/call` on the underlying MCP client session.
pub fn (adapter MCPToolAdapter) call(mut ctx context.Context, input string) !string {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	args_raw := if input.trim_space() == '' { '{}' } else { input }
	args_val := json2.decode[json2.Any](args_raw, json2.DecoderOptions{}) or {
		return error('MCP tool input must be valid JSON: ${err.msg()}')
	}
	mut session := unsafe { adapter.session }
	return session.call_tool(adapter.tool_spec.name, args_val)
}

// InProcessHTTPTransport bridges an mcp.Client directly to a LangChainMCPServer
// via handle_http_request without opening network sockets.
pub struct InProcessHTTPTransport {
pub mut:
	bridge         &LangChainMCPServer
	http_path      string = '/mcp'
	stateless_2026 bool
	session_id     string
	responses      []string
	closed         bool
}

// send dispatches one JSON-RPC message to the in-process MCP HTTP handler.
pub fn (mut transport InProcessHTTPTransport) send(message string) ! {
	if transport.closed {
		return error('in-process MCP transport is closed')
	}
	mut header := http.new_header_from_map({
		http.CommonHeader.content_type: 'application/json'
		http.CommonHeader.accept:       'application/json, text/event-stream'
	})
	if transport.stateless_2026 {
		header.add_custom('MCP-Protocol-Version', mcp.protocol_version_2026_07_28) or {}
		req_msg := mcp.decode_request(message) or { mcp.Request{} }
		if req_msg.method != '' {
			header.add_custom('Mcp-Method', req_msg.method) or {}
			if req_msg.method in ['tools/call', 'prompts/get'] {
				p := json2.decode[json2.Any](req_msg.params) or {
					json2.Any(map[string]json2.Any{})
				}
				if name_val := p.as_map()['name'] {
					header.add_custom('Mcp-Name', name_val.str()) or {}
				}
			} else if req_msg.method == 'resources/read' {
				p := json2.decode[json2.Any](req_msg.params) or {
					json2.Any(map[string]json2.Any{})
				}
				if uri_val := p.as_map()['uri'] {
					header.add_custom('Mcp-Name', uri_val.str()) or {}
				}
			}
		}
	} else if transport.session_id != '' {
		header.add_custom('MCP-Session-Id', transport.session_id) or {}
	}
	req := http.Request{
		method: .post
		url:    transport.http_path
		header: header
		data:   message
	}
	resp := transport.bridge.handle_http_request(req)
	if !transport.stateless_2026 {
		if sid := resp.header.get_custom('MCP-Session-Id') {
			if sid != '' {
				transport.session_id = sid
			}
		}
	}
	body := resp.body.trim_space()
	if body != '' {
		transport.responses << body
	}
}

// receive pops the next queued JSON-RPC response from the in-process transport.
pub fn (mut transport InProcessHTTPTransport) receive() !string {
	if transport.responses.len == 0 {
		return error('no MCP responses queued')
	}
	msg := transport.responses[0]
	transport.responses = if transport.responses.len == 1 {
		[]string{}
	} else {
		transport.responses[1..].clone()
	}
	return msg
}

// close marks the in-process transport closed.
pub fn (mut transport InProcessHTTPTransport) close() {
	transport.closed = true
}
