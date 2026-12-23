#!/usr/bin/env -S v run

// Ensure every documented provider adapter appears in the site catalog.
import os

const url_prefix = 'https://github.com/vlang-science/langchainv/blob/main/'
const adapter_groups = ['llms', 'embeddings', 'vectorstores']

fn extract_linked_readmes(catalog string) map[string]bool {
	mut linked := map[string]bool{}
	mut pos := 0
	for {
		idx := catalog.index_after_(url_prefix, pos)
		if idx < 0 {
			break
		}
		start := idx + url_prefix.len
		mut end := start
		for end < catalog.len {
			ch := catalog[end]
			if ch == `)` || ch == ` ` || ch == `\t` || ch == `\r` || ch == `\n` {
				break
			}
			end++
		}
		rel := catalog[start..end]
		parts := rel.split('/')
		if parts.len == 3 && parts[0] in adapter_groups && parts[1].len > 0 && parts[2] == 'README.md' {
			linked[rel] = true
		}
		pos = end
	}
	return linked
}

fn main() {
	root := os.real_path(os.dir(@DIR))
	catalog_path := os.join_path(root, 'docs', 'providers.md')
	catalog := os.read_file(catalog_path) or {
		eprintln('Error reading ${catalog_path}: ${err}')
		exit(1)
	}

	linked := extract_linked_readmes(catalog)
	mut expected := map[string]bool{}
	for group in adapter_groups {
		group_dir := os.join_path(root, group)
		entries := os.ls(group_dir) or { continue }
		for entry in entries {
			readme := os.join_path(group_dir, entry, 'README.md')
			if os.is_file(readme) {
				expected['${group}/${entry}/README.md'] = true
			}
		}
	}

	mut missing := []string{}
	for p, _ in expected {
		if p !in linked {
			missing << p
		}
	}
	missing.sort()

	mut stale := []string{}
	for p, _ in linked {
		if p !in expected {
			stale << p
		}
	}
	stale.sort()

	if missing.len > 0 || stale.len > 0 {
		println('Provider catalog check failed:')
		for p in missing {
			println('- missing catalog entry for ${p}')
		}
		for p in stale {
			println('- catalog entry has no matching adapter guide: ${p}')
		}
		exit(1)
	}

	println('Catalog covers all ${expected.len} model, embedding, and vector store guides.')
}
