module bridge

import context
import json2
import langchainv.schema
import langchainv.tools
import mcp
import net.http

struct UpperTool {}

fn (_ UpperTool) spec() tools.ToolSpec {
	return tools.ToolSpec{
		name:        'upper'
		description: 'Uppercases input text'
		parameters:  json2.Any({
			'type':       json2.Any('object')
			'required':   json2.Any([json2.Any('text')])
			'properties': json2.Any({
				'text': json2.Any({
					'type': json2.Any('string')
				})
			})
		})
	}
}

fn (_ UpperTool) call(mut _ctx context.Context, input string) !string {
	obj := (json2.decode[json2.Any](input, json2.DecoderOptions{}) or {
		return error('expected JSON object')
	}).as_map()
	text := (obj['text'] or { return error('missing text field') }).str()
	return text.to_upper()
}

fn test_mcp_bridge_in_process_client_server_round_trip() {
	mut server := new_server_bridge(name: 'lc-test', version: '0.2.0')
	server.register_tool(UpperTool{}) or { panic(err) }
	server.register_document_resource('doc://readme', 'readme', schema.new_document('LangChainV MCP bridge')) or {
		panic(err)
	}

	mut session := server.connect_in_process('lc-client', '0.2.0')
	defer {
		session.close()
	}

	server_name := session.initialize() or { panic(err) }
	assert server_name == 'lc-test'

	tools_json := session.list_tools_json() or { panic(err) }
	assert tools_json.contains('upper')

	adapter := new_mcp_tool_adapter(session, 'upper', 'Uppercases text', UpperTool{}.spec().parameters) or {
		panic(err)
	}
	mut ctx := context.background()
	out := adapter.call(mut ctx, '{"text":"vlang science"}') or { panic(err) }
	assert out == 'VLANG SCIENCE'

	res_json := session.read_resource_json('doc://readme') or { panic(err) }
	assert res_json.contains('LangChainV MCP bridge')
}

fn test_mcp_bridge_rejects_empty_tool_name_and_bad_json() {
	mut server := new_server_bridge()
	mut session := server.connect_in_process('lc-client', '0.2.0')
	new_mcp_tool_adapter(session, '', 'bad', json2.Any(map[string]json2.Any{})) or {
		assert err.msg().contains('empty')
		return
	}
	assert false, 'expected empty tool name to fail'
}

fn test_mcp_bridge_2026_stateless_discover_tools_and_server_card() {
	mut server := new_server_bridge(name: 'lc-stateless', version: '0.2.0')
	server.register_tool(UpperTool{}) or { panic(err) }
	server.set_server_card(mcp.ServerCard{
		schema:      mcp.server_card_schema_url
		name:        'io.github.vlang-science/langchainv'
		version:     '0.2.0'
		description: 'LangChainV MCP tool server bridge.'
		remotes:     [
			mcp.ServerCardRemote{
				type_:                       'streamable-http'
				url:                         '{endpoint}/mcp'
				supported_protocol_versions: [
					mcp.protocol_version_2025_11_25,
					mcp.protocol_version_2026_07_28,
				]
			},
		]
	}) or { panic(err) }
	assert server.server_card_json().contains('io.github.vlang-science/langchainv')

	card_resp := server.handle_http_request(http.Request{
		method: .get
		url:    '/mcp/server-card'
		header: http.new_header_from_map({
			http.CommonHeader.accept: 'application/json'
		})
	})
	assert card_resp.status_code == 200
	assert card_resp.body.contains('io.github.vlang-science/langchainv')

	mut session26 := server.connect_in_process_2026('lc-client-2026', '0.2.0')
	defer {
		session26.close()
	}
	disc := session26.server_discover() or { panic(err) }
	assert disc.contains('2026-07-28')

	discovered := session26.discover_tools() or { panic(err) }
	assert discovered.len == 1
	assert discovered[0].spec().name == 'upper'

	mut ctx := context.background()
	result := discovered[0].call(mut ctx, '{"text":"stateless mcp"}') or { panic(err) }
	assert result == 'STATELESS MCP'
}
