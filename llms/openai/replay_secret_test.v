module openai

import context
import langchainv.httputil
import langchainv.llms
import net.http
import os
import x.secret

struct CassetteRecorderStub {
	body string
}

fn (s CassetteRecorderStub) do(mut _ctx context.Context, _req httputil.Request) !httputil.Response {
	mut h := http.Header{}
	h.set_custom('Content-Type', 'application/json') or {}
	return httputil.Response{
		status_code: 200
		headers:     h
		body:        s.body
	}
}

fn test_openai_client_redacts_api_key_secret() {
	raw_key := 'sk-test-secret-do-not-leak-987654'
	client := new_client(raw_key, httputil.HTTPClient(CassetteRecorderStub{})) or { panic(err) }
	rendered := '${client}'
	assert !rendered.contains(raw_key)
	assert rendered.contains(secret.redacted_marker)
}

fn test_openai_client_offline_httpreplay_cassette() {
	dir := os.join_path(os.temp_dir(), 'langchainv_openai_replay_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	stub_body := '{"choices":[{"index":0,"message":{"role":"assistant","content":"replayed answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":4,"completion_tokens":2,"total_tokens":6}}'
	recorder := httputil.new_replay_client(httputil.ReplayConfig{
		dir:               dir
		mode:              .record
		allowed_endpoints: ['https://api.openai.com/v1']
	}, httputil.HTTPClient(CassetteRecorderStub{
		body: stub_body
	})) or { panic(err) }

	rec_client := new_client('sk-record-key', httputil.HTTPClient(recorder)) or { panic(err) }
	mut ctx := context.background()
	first := rec_client.complete(mut ctx, 'hello cassette', llms.CallOptions{}) or { panic(err) }
	assert first == 'replayed answer'

	strict := httputil.new_replay_client(httputil.ReplayConfig{
		dir:               dir
		mode:              .strict
		allowed_endpoints: ['https://api.openai.com/v1']
	}, none) or { panic(err) }

	offline_client := new_client('sk-offline-key', httputil.HTTPClient(strict)) or { panic(err) }
	second := offline_client.complete(mut ctx, 'hello cassette', llms.CallOptions{}) or {
		panic(err)
	}
	assert second == 'replayed answer'
}
