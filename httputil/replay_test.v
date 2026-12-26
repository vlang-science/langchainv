module httputil

import context
import net.http
import os
import x.httpreplay

struct StubLiveClient {
	response Response
}

fn (s StubLiveClient) do(mut _ctx context.Context, _req Request) !Response {
	return s.response
}

fn test_replay_client_record_then_strict_offline_replay_with_header_redaction() {
	dir := os.join_path(os.temp_dir(), 'langchainv_httpreplay_test_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}

	mut live_headers := http.Header{}
	live_headers.set_custom('Content-Type', 'application/json') or { panic(err) }
	live_headers.set_custom('Authorization', 'Bearer sk-should-be-redacted') or { panic(err) }
	live := StubLiveClient{
		response: Response{
			status_code: 200
			headers:     live_headers
			body:        '{"choices":[{"message":{"role":"assistant","content":"deterministic replay ok"}}]}'
		}
	}

	recorder := new_replay_client(ReplayConfig{
		dir:               dir
		mode:              .record
		allowed_endpoints: ['https://api.openai.com/v1']
	}, HTTPClient(live)) or { panic(err) }

	req := Request{
		method:  .post
		url:     'https://api.openai.com/v1/chat/completions'
		headers: {
			'Authorization': 'Bearer sk-request-secret'
			'Content-Type':  'application/json'
		}
		body:    '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"ping"}]}'
	}

	mut ctx := context.background()
	recorded_resp := recorder.do(mut ctx, req) or { panic(err) }
	assert recorded_resp.status_code == 200
	assert recorded_resp.body.contains('deterministic replay ok')

	// Now open strictly offline with NO live client.
	strict := new_replay_client(ReplayConfig{
		dir:               dir
		mode:              .strict
		allowed_endpoints: ['https://api.openai.com/v1']
	}, none) or { panic(err) }

	replayed := strict.do(mut ctx, req) or { panic(err) }
	assert replayed.status_code == 200
	assert replayed.body == recorded_resp.body
	auth_hdr := replayed.headers.get_custom('Authorization') or {
		replayed.headers.get_custom('authorization') or { '' }
	}
	assert auth_hdr == httpreplay.redacted_marker
	assert !auth_hdr.contains('sk-should-be-redacted')

	// Disallowed endpoint fails closed even in strict mode.
	strict.do(mut ctx, Request{
		method: .get
		url:    'https://evil.example.com/v1/models'
	}) or {
		assert err.msg().contains('allowlist')
		return
	}
	assert false, 'expected disallowed endpoint to fail'
}

fn test_replay_client_strict_mode_fails_closed_on_miss() {
	dir := os.join_path(os.temp_dir(), 'langchainv_httpreplay_miss_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	strict := new_replay_client(ReplayConfig{
		dir:  dir
		mode: .strict
	}, none) or { panic(err) }

	mut ctx := context.background()
	strict.do(mut ctx, Request{
		method: .post
		url:    'https://api.openai.com/v1/chat/completions'
		body:   '{"model":"gpt-4o-mini"}'
	}) or {
		assert httpreplay.is_miss(err)
		return
	}
	assert false, 'expected strict cassette miss to return error'
}
