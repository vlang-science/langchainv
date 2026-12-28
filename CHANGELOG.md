# Changelog

All notable changes to LangChainV are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
uses conventional commit prefixes in its history.

## [Unreleased]

## [0.3.0] - 2026-12-28

### Added

- `v-master` adoption: pinned V `0.5.3` master (`d339825c96`) and adopted `x.secret`,
  MCP `2026-07-28` protocol support, `x.lsh`, and `x.httpreplay`.
- `agents`: typed `ParseError` output from the ReAct and tool-calling parsers,
  formatter-based `ParserErrorHandler` recovery in `Executor` and
  `StatefulExecutor`, and `initialize_tool_agent` for the OpenAI functions and
  tool-calling presets.
- `llms/anthropic`: server-side tool definitions for web search, web fetch,
  code execution, and computer use through typed
  `provider_options['server_tools']` options, with bounded parsing of server
  tool use/result content blocks, text citations, and streamed server events.
- `llms/openai`: OpenAI Responses API support selected with `Options.api`,
  including typed input items, function tools, JSON text formats, streaming
  events, usage mapping, and reasoning-item replay with item ids and encrypted
  content; Chat Completions remains the default.
- `outputparser`: `Defined[T]` decodes optional nested structs and bounded
  recursive container combinations, with `DefinedLimits` and
  `new_defined_with_limits` for depth, schema-node, and input-size limits.
- `textsplitter`: Markdown splitting now keeps thematic breaks, block quotes,
  bullet/ordered lists, HTML blocks, and (with `code_blocks`) indented code
  blocks as structural boundaries, and accepts a `second_splitter` for blocks
  longer than `chunk_size`.
- `prompts`: `Template` now renders a bounded subset of template pipelines,
  filters (`upper`, `lower`, `trim`, `capitalize`, `length`, `join`, `default`,
  `replace`), Jinja `if`/`elif`/`else` and `for` statements, Go `if`/`range`/
  `end` blocks, and Jinja comments; unsupported syntax is rejected with an
  error and templates are bounded to 32 nested blocks and 1 MiB of output.

### Changed

- Migrated repository tooling scripts to V (`.vsh`) and removed legacy Jekyll site files in
  favor of `docs/` markdown files and the published documentation site.
- `textsplitter`: a `---` line after list or quote content is treated as a
  thematic break instead of a setext heading underline.

## [0.2.0] - 2026-12-11

### Changed

- Migrated module ownership and namespace from `ulises_jeremias.langchainv`
  (`v0.1.0`) to `vlang-science/langchainv` (`v.mod` `name: 'langchainv'`,
  `import langchainv.*`, `docs/_config.yml` targeting
  `https://vlang-science.github.io/langchainv/`), preserving MIT license and
  `@ulises-jeremias` attribution.
- Converted `.github/workflows/pages.yml` into a non-deploying documentation and
  link validation workflow so portal publishing remains owned by
  `vlang-science/vlang-science.github.io`.
- Added DangerJS linked-issue enforcement (`dangerfile.js`, `.github/danger/*`,
  `.github/workflows/danger.yml`), `v-lint.yml`, `bin/test`, and
  `scripts/audit_public_docs.py` (`missing_public_docs=0`).

### Added

- `llms/llamav`: capability-gated local GGUF / `llama.v` CLI and HTTP inference
  adapter without adding `vtl` to `v.mod` core dependencies.
- `llms/streaming.v`: SSE/NDJSON `StreamChunkParser` and bounded
  `BackpressureStream` implementing `llms.StreamFunc`.
- `structured`: `StructuredParser` with markdown-fence extraction, trailing
  comma repair, `jsonschema` validation, and bounded retry/repair loop.
- `agents/tool_calling.v` & `agents/stateful.v`: strict JSON Schema tool-call
  argument validation, `ToolCallPolicy` sanitization, and checkpointed
  `StatefulExecutor` with SQLite/in-memory persistence, SHA-256 integrity
  verification, and idempotent step resume.
- `retrievers/hybrid.v`: hybrid BM25 + dense cosine Reciprocal Rank Fusion
  (`RRF`) retriever with metadata filter predicates and deterministic chunk
  provenance.
- `mcp`: `LangChainMCPServer` and `MCPToolAdapter` bridging `tools.Tool` /
  `schema.Document` to `vlib/mcp` (`2025-11-25` & `2026-07-28`).
- `a2a`: typed `AgentCard`, HMAC-SHA256 signed `TaskEnvelope`, and offline
  `TaskRouter`.
- `telemetry/otel.v`: OTLP/JSON span exporter with secret redaction and
  `OTelCallbackHandler`.
- `evals`: deterministic exact-match, JSON Schema, trajectory, and
  latency/token-budget graders.
- `security/prompt_guard.v`: nonce-tagged untrusted-content isolation, indirect
  prompt-injection detector, tool-call path/arg sanitizer, and secret redactor.
- Offline end-to-end `examples/ai_engineering_slice/main.v` and `-prod`
  benchmark `benchmarks/ai_slice_bench.v`.

## [0.1.0] - 2026-12-10

### Changed

- Upgraded toolchain target and CI/Pages workflows to V `0.5.3` (`60dc762`),
  adopted `vlib`'s `sync.with_task_group` for structured concurrent document
  batch mapping in `chains`, and replaced per-pop slice allocations in
  `textsplitter`'s `merge_splits` with an O(1) sliding-window cursor and cached
  split lengths.

### Added

- OpenSearch filter operators: term, terms, range, and exists clauses plus
  bounded `$and`/`$or`/`$not` groups in k-NN search filters.

- Mistral `safe_prompt` option, applied to streamed and non-streamed
  requests through the shared payload translation.

- Multimodal chat prompt templates in `prompts`: text and image URL part
  templates rendered into typed message parts.

- Caller-supplied Qdrant point IDs through the `id` metadata entry,
  validated as unique UUIDs before any request.

- Local schema references in `jsonschema`: `$ref` into `$defs` and
  schema-valued `additionalProperties`, resolved and enforced during
  instance validation.

- Bedrock reasoning replay: `reasoningContent` blocks are parsed with
  signatures and redacted data and sent back on later turns, bounded and
  signature-checked like the Anthropic path.

- OpenAI provider options: `user`, `parallel_tool_calls`, `service_tier`,
  `logprobs`, and `top_logprobs` through `provider_options`, validated
  before any request.

- Anthropic reasoning replay: thinking signatures and redacted thinking
  data are parsed from responses (including streamed signature deltas) and
  sent back on later turns, with size bounds and signature validation.

- Google SQL connection helpers in `util/alloydbutil` and
  `util/cloudsqlutil`: validated instance connection names and
  percent-encoded PostgreSQL DSNs for use with the existing SQL adapters.

- MongoDB vector store in `vectorstores/mongodb`, over an injected
  collection interface with bounded cosine scanning.

- MongoDB chat message history in `memory/mongodb`, over an injected
  collection interface with bounded sessions and trimming.

- Built-in `SimpleTokenizer` and `new_simple_token_splitter` in
  `textsplitter`: a lossless dictionary tokenizer for offline token
  splitting that does not claim provider-exact counts.

- Qdrant filter conditions: range, membership, existence, negation, and
  bounded `$and`/`$or`/`$not` groups in search filters, validated before
  any request.

- Weaviate filter operators: comparison, `ContainsAny` membership,
  `IsNull` existence, and bounded `$and`/`$or` groups in search filters.

- Milvus L2 score filtering: `min_score` now works with the L2 metric as a
  maximum-distance threshold instead of being rejected.

- Pinecone filter operators: comparison, membership, and existence
  operators plus bounded `$and`/`$or` groups in search filters, validated
  before any request.

- Remote image URLs for Gemini: `schema.ImageURLPart` now maps to a
  `fileData` part for bounded HTTPS or `gs://` references without embedded
  credentials, in both the Google AI and Vertex clients.

- Ollama model management: `list_models`, `show_model`, `pull_model`, and
  `delete_model` with validated model names and bounded responses.

- Embedding request options: Voyage output dimensions and truncation
  control, and Jina task, dimensions, and late chunking, all sent only when
  configured and validated at construction.

- More `Defined` field types in `outputparser`: optional scalar slices and
  maps, nested scalar slices, slices of scalar maps, and maps of scalar
  slices, in generated schemas and typed decoding.

- Lifecycle callbacks on the Bedrock client, and on the six OpenAI-compatible
  wrappers (Mistral, ERNIE, Maritaca, Hugging Face, Cloudflare, llamafile),
  which forward a handler from their own Options to the shared OpenAI client.
  Every built-in provider adapter now exposes generate-content callbacks.
- Lifecycle callbacks on the Google AI and Ollama clients, following the
  same pattern. Vertex keeps its own handler and does not double-dispatch.
- Lifecycle callbacks on the Anthropic and Cohere clients, following the
  OpenAI pattern: start, end, and error events around `generate_content`.
- Lifecycle callbacks on the OpenAI client: a `callbacks.Handler` set
  through `Options` or the client field receives generate-content start,
  end, and error events.

- JSON Schema composition in `jsonschema`: `all_of`, `any_of`, `one_of`, and
  `not` on `Definition`, plus string `format` names, all encoded and
  enforced during instance validation.

- Alternate string template formats in `prompts`: `prompts.Template` renders
  Go-template and Jinja variable syntax alongside the existing f-string
  format, with strict rejection of filters and statements.

- Agent executor parsing-error recovery: with `handle_parsing_errors`, a
  failed plan becomes a bounded `_invalid_output` step and the agent retries
  within the iteration limit instead of failing the run.
- SQL database chain in `chains`: generates one read-only query, runs it,
  and answers from the result, with optional intermediate steps.
- Gemini `countTokens` support in the Google AI and Vertex clients through
  the shared `llms.TokenCounter` interface.
- OpenAI JSON Schema response formats, Gemini JSON-Schema structured
  output, and Ollama JSON-Schema output format.

### Changed

- README rebuilt with workflow badges, an offline quick start, and
  capability, provider, and documentation tables.

## [0.1.0]

First tracked state of the module: framework packages for chains, agents,
prompts, output parsing, memory, document loaders, text splitting, tools,
and vector stores, with 15 chat providers, 7 embedding providers, and its vector store
adapters, all tested offline with fake transports.
