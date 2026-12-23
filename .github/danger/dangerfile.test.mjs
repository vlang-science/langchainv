import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
	LANGCHAINV_DANGER_CONFIG,
	buildAutoCloseComment,
	detectNewTopLevelDirs,
	evaluatePr,
	hasLinkedIssue,
	isExemptBot,
	shouldAutoCloseMissingIssue,
	stripHtmlComments,
} from './danger-core.mjs';
import { runAutoClose } from './auto-close-unlinked-pr.mjs';

function runEval(prOverrides = {}, gitOverrides = {}) {
	const fails = [];
	const warnings = [];
	const messages = [];

	evaluatePr(
		{
			pr: {
				title: 'llms: add streaming backpressure parser',
				body: 'Closes #12\n\nValidated locally under systemd-run with VJOBS=1.',
				additions: 20,
				deletions: 5,
				...prOverrides,
			},
			git: {
				created_files: [],
				modified_files: ['llms/streaming.v', 'llms/streaming_test.v'],
				deleted_files: [],
				...gitOverrides,
			},
			config: LANGCHAINV_DANGER_CONFIG,
		},
		{
			fail: (text) => fails.push(text),
			warn: (text) => warnings.push(text),
			message: (text) => messages.push(text),
		}
	);

	return { fails, warnings, messages };
}

test('strips HTML comments before evaluating body content', () => {
	const stripped = stripHtmlComments('<!-- Closes #123 -->\nCloses #');
	assert.equal(stripped.trim(), 'Closes #');
	assert.equal(hasLinkedIssue('docs: update readme', stripped), false);
});

test('passes issue gate for keyword + reference forms', () => {
	for (const body of [
		'Closes #123\n\nImplemented helper and ran local tests.',
		'refs #456\n\nImplemented helper and ran local tests.',
		'Part of #12\n\nImplemented helper and ran local tests.',
		'Resolves vlang-science/langchainv#77 after discussion, tests pass locally.',
	]) {
		const res = runEval({ title: 'agents: add stateful checkpointing', body });
		assert.equal(res.fails.length, 0, `unexpected fail for ${body}`);
	}
});

test('fails for bare issue numbers, title-only PR numbers and commented keywords', () => {
	for (const [title, body] of [
		['agents: helper', 'See #123 for context. Implemented helper and ran tests.'],
		['agents: helper (#789)', 'Implemented helper and ran local tests cleanly.'],
		['Closes #789', 'Implemented helper and ran local tests cleanly.'],
		['agents: helper', '<!-- Closes #999 -->\nImplemented helper and ran tests.'],
	]) {
		const res = runEval({ title, body });
		assert.equal(res.fails.length, 1, `expected fail for ${title} / ${body}`);
		assert.match(res.fails[0], /Closes #123/);
	}
});

test('warns on new top-level directories or new submodule v.mod files', () => {
	const resNewDir = runEval(
		{},
		{
			created_files: ['experimental_foo/bar.v'],
			modified_files: ['experimental_foo/bar_test.v'],
		}
	);
	assert.equal(resNewDir.warnings.length, 1);
	assert.match(resNewDir.warnings[0], /`experimental_foo`/);

	const resSubmodule = runEval(
		{},
		{
			created_files: ['llms/new_sub/v.mod', 'llms/new_sub/mod_test.v'],
			modified_files: [],
		}
	);
	assert.equal(resSubmodule.warnings.length, 1);
	assert.match(resSubmodule.warnings[0], /llms\/new_sub\/v\.mod/);
});

test('does not warn on known top-level directories', () => {
	const detected = detectNewTopLevelDirs(
		['structured/structured.v', 'mcp/bridge.v', 'evals/evals.v', '.github/workflows/ci.yml'],
		LANGCHAINV_DANGER_CONFIG.knownTopLevelDirs
	);
	assert.deepEqual(detected.newTopLevelDirs, []);
	assert.deepEqual(detected.newSubmodules, []);

	const res = runEval(
		{},
		{
			created_files: ['structured/structured.v', 'structured/structured_test.v'],
			modified_files: [],
		}
	);
	assert.equal(res.warnings.length, 0);
});

test('warns when non-test .v files change without *_test.v', () => {
	const resMissingTest = runEval(
		{},
		{
			created_files: [],
			modified_files: ['security/prompt_guard.v'],
		}
	);
	assert.ok(resMissingTest.warnings.some((w) => w.includes('*_test.v')));
	assert.ok(resMissingTest.messages.some((m) => m.includes('scripts/audit_public_docs.vsh --summary')));
});

test('dangerfile.js stays fork-safe without child_process or PR head file reads', () => {
	const here = path.dirname(fileURLToPath(import.meta.url));
	const dangerfilePath = path.resolve(here, '../../dangerfile.js');
	const src = fs.readFileSync(dangerfilePath, 'utf8');
	assert.doesNotMatch(src, /child_process/);
	assert.doesNotMatch(src, /execSync|spawnSync|execFile/);
	assert.doesNotMatch(src, /readFileSync/);
});

test('exempts bots and auto-closes unlinked human opened PRs', async () => {
	const depPr = {
		title: 'chore(deps): bump actions/checkout',
		body: 'Bumps actions/checkout.',
		user: { login: 'dependabot[bot]', type: 'Bot' },
	};
	assert.equal(isExemptBot(depPr), true);
	assert.equal(shouldAutoCloseMissingIssue({ eventAction: 'opened', pr: depPr }), false);

	const calls = [];
	const mockFetch = async (url, init) => {
		calls.push({ url, method: init.method, body: JSON.parse(init.body) });
		return { ok: true, status: 200 };
	};
	const result = await runAutoClose({
		eventPayload: {
			action: 'opened',
			repository: { full_name: 'vlang-science/langchainv' },
			pull_request: {
				number: 42,
				state: 'open',
				title: 'feat: unlinked change',
				body: 'No issue linked.',
				user: { login: 'contributor', type: 'User' },
			},
		},
		token: 'test-token',
		fetchImpl: mockFetch,
	});
	assert.deepEqual(result, { closed: true, prNumber: 42 });
	assert.equal(calls.length, 2);
	assert.match(buildAutoCloseComment('vlang-science/langchainv'), /AGENTS\.md/);
});
