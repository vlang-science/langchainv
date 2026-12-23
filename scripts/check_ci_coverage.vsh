#!/usr/bin/env -S v run

// Keep CI package test coverage aligned with V test files and forbid local wrappers.
import os
import regex

fn collect_test_dirs(root string, dir string, mut tested map[string]bool) {
	entries := os.ls(dir) or { return }
	for entry in entries {
		if entry == '.git' {
			continue
		}
		full := os.join_path(dir, entry)
		if os.is_dir(full) {
			collect_test_dirs(root, full, mut tested)
		} else if entry.ends_with('_test.v') {
			rel := dir.replace(root + os.path_separator, '').replace('\\', '/')
			tested[rel] = true
		}
	}
}

fn collect_workflow_files(dir string) []string {
	mut files := []string{}
	entries := os.ls(dir) or { return files }
	for entry in entries {
		full := os.join_path(dir, entry)
		if os.is_dir(full) {
			files << collect_workflow_files(full)
		} else if entry.ends_with('.yml') || entry.ends_with('.yaml') {
			files << full
		}
	}
	files.sort()
	return files
}

fn main() {
	root := os.real_path(os.dir(@DIR))
	workflows := os.join_path(root, '.github', 'workflows')
	forbidden := 'systemd' + '-run'
	mut pkg_re := regex.regex_opt(r"^\s+packages:\s+'([^']*)'\s*$") or { panic(err) }

	mut errors := []string{}
	mut covered := map[string]bool{}

	for workflow in collect_workflow_files(workflows) {
		contents := os.read_file(workflow) or { continue }
		rel_wf := workflow.replace(root + os.path_separator, '').replace('\\', '/')
		if contents.contains(forbidden) {
			errors << '${rel_wf}: CI must run commands directly; ${forbidden} is reserved for local workstation limits'
		}
		for line in contents.split_into_lines() {
			if pkg_re.matches_string(line) {
				pkg_list := pkg_re.get_group_by_id(line, 0)
				for raw_pkg in pkg_list.split_any(' \t') {
					if raw_pkg.len == 0 {
						continue
					}
					pkg := raw_pkg.trim_string_left('./').trim_right('/')
					covered[pkg] = true
				}
			}
		}
	}

	mut tested := map[string]bool{}
	collect_test_dirs(root, root, mut tested)

	mut missing_from_ci := []string{}
	for pkg, _ in tested {
		if pkg !in covered {
			missing_from_ci << pkg
		}
	}
	missing_from_ci.sort()
	for pkg in missing_from_ci {
		errors << '${pkg}: has V tests but is missing from the CI package matrix'
	}

	mut stale_in_ci := []string{}
	for pkg, _ in covered {
		if pkg !in tested {
			stale_in_ci << pkg
		}
	}
	stale_in_ci.sort()
	for pkg in stale_in_ci {
		errors << '${pkg}: appears in the CI package matrix but has no direct V test files'
	}

	if errors.len > 0 {
		println('CI package coverage check failed:')
		for error_msg in errors {
			println('- ${error_msg}')
		}
		exit(1)
	}

	println('CI matrix covers all ${tested.len} V test packages; no workstation wrappers found.')
}
