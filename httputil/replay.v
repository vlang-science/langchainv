// Package httputil provides a deterministic offline HTTP cassette replay client
// backed by V's standard library `x.httpreplay`.
module httputil

import context
import net.http
import sync
import x.httpreplay

// ReplayConfig configures a cassette-backed ReplayClient.
@[params]
pub struct ReplayConfig {
pub:
	dir               string
	mode              httpreplay.Mode = .strict
	allowed_endpoints []string
	max_entry_bytes   int
}

@[heap]
struct ReplayState {
mut:
	mutex  sync.Mutex
	replay httpreplay.Replay
	live   ?HTTPClient
}

// ReplayClient implements `HTTPClient` over deterministic SHA-256 on-disk HTTP
// cassettes from `x.httpreplay`. In `.strict` mode it fails closed without network I/O.
pub struct ReplayClient {
	state &ReplayState
}

// new_replay_client opens a cassette directory and wraps an optional live client
// used only in `.record` or `.fallthrough` modes.
pub fn new_replay_client(config ReplayConfig, live ?HTTPClient) !ReplayClient {
	mut replay := if config.mode == .strict {
		httpreplay.load(config.dir)!
	} else {
		httpreplay.new(config.dir, config.mode)!
	}
	if config.allowed_endpoints.len > 0 {
		replay.set_allowed_endpoints(config.allowed_endpoints)
	}
	if config.max_entry_bytes > 0 {
		replay.max_entry_bytes = config.max_entry_bytes
	}
	return ReplayClient{
		state: &ReplayState{
			replay: replay
			live:   live
		}
	}
}

// do serves recorded HTTP cassettes or delegates to the configured live client
// according to the replay mode (`.strict`, `.record`, or `.fallthrough`).
pub fn (client ReplayClient) do(mut ctx context.Context, request Request) !Response {
	ctx_err := ctx.err()
	if ctx_err !is none {
		return ctx_err
	}
	method_str := request.method.str()
	mut s := client.state
	s.mutex.lock()
	recorded := s.replay.lookup(method_str, request.url, request.body) or {
		mode := s.replay.mode
		live_opt := s.live
		s.mutex.unlock()
		if !httpreplay.is_miss(err) || mode == .strict {
			return err
		}
		live_client := live_opt or {
			return error('httputil.ReplayClient: cassette miss in ${mode} mode with no live client')
		}
		live_resp := live_client.do(mut ctx, request)!
		if mode == .record {
			mut hdrs := map[string]string{}
			for k in live_resp.headers.keys() {
				if v := live_resp.headers.get_custom(k) {
					hdrs[k] = v
				}
			}
			s.mutex.lock()
			s.replay.store(method_str, request.url, request.body, httpreplay.Response{
				status:  live_resp.status_code
				headers: hdrs
				body:    live_resp.body
			}) or {
				s.mutex.unlock()
				return err
			}
			s.mutex.unlock()
		}
		return live_resp
	}
	s.mutex.unlock()
	mut resp_headers := http.Header{}
	for k, v in recorded.headers {
		resp_headers.set_custom(k, v) or {}
	}
	return Response{
		status_code: recorded.status
		headers:     resp_headers
		body:        recorded.body
	}
}
