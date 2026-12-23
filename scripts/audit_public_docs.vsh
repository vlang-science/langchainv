#!/usr/bin/env -S v run

// Audit public V declarations for immediate `//` documentation comments.
import os

const public_kinds = ['fn', 'struct', 'interface', 'enum', 'type', 'const']
const default_excludes = [
	'examples/**',
	'benchmarks/**',
	'**/*_test.v',
	'**/*.c.v',
]

struct MissingDoc {
	path        string
	line        int
	kind        string
	declaration string
}

fn git_files(root string) ![]string {
	res := os.exec(['git', '-C', root, 'ls-files', '*.v'])
	if res.exit_code != 0 {
		return error('git ls-files failed: ${res.output}')
	}
	mut files := []string{}
	for line in res.output.split_into_lines() {
		if line.len > 0 {
			files << line.replace('\\', '/')
		}
	}
	return files
}

fn wildcard_match(text string, pat string) bool {
	mut t := 0
	mut p := 0
	mut star_idx := -1
	mut match_idx := 0
	for t < text.len {
		if p < pat.len && (pat[p] == `?` || pat[p] == text[t]) {
			t++
			p++
		} else if p < pat.len && pat[p] == `*` {
			star_idx = p
			match_idx = t
			p++
		} else if star_idx != -1 {
			p = star_idx + 1
			match_idx++
			t = match_idx
		} else {
			return false
		}
	}
	for p < pat.len && pat[p] == `*` {
		p++
	}
	return p == pat.len
}

fn match_segments(path_parts []string, pat_parts []string) bool {
	if pat_parts.len == 0 {
		return path_parts.len == 0
	}
	if pat_parts[0] == '**' {
		if match_segments(path_parts, pat_parts[1..]) {
			return true
		}
		if path_parts.len > 0 && match_segments(path_parts[1..], pat_parts) {
			return true
		}
		return false
	}
	if path_parts.len == 0 {
		return false
	}
	if !wildcard_match(path_parts[0], pat_parts[0]) {
		return false
	}
	return match_segments(path_parts[1..], pat_parts[1..])
}

fn path_glob_match(path string, pattern string) bool {
	clean_path := path.replace('\\', '/')
	clean_pat := pattern.replace('\\', '/')
	if !clean_pat.contains('/') {
		return wildcard_match(os.file_name(clean_path), clean_pat)
	}
	return match_segments(clean_path.split('/'), clean_pat.split('/'))
}

fn is_excluded(path string, patterns []string) bool {
	for pat in patterns {
		if path_glob_match(path, pat) {
			return true
		}
	}
	return false
}

fn declaration_kind(line string) ?string {
	stripped := line.trim_left(' \t')
	if !stripped.starts_with('pub ') {
		return none
	}
	rest := stripped[4..].trim_left(' \t')
	for kind in public_kinds {
		if rest == kind || rest.starts_with(kind + ' ') {
			return kind
		}
	}
	return none
}

fn audit(root string, include []string, excludes []string) ![]MissingDoc {
	mut missing := []MissingDoc{}
	files := git_files(root)!
	for rel in files {
		if include.len > 0 {
			mut matched := false
			for pat in include {
				if path_glob_match(rel, pat) {
					matched = true
					break
				}
			}
			if !matched {
				continue
			}
		}
		if is_excluded(rel, excludes) {
			continue
		}
		content := os.read_file(os.join_path(root, rel)) or { continue }
		lines := content.split_into_lines()
		for idx, line in lines {
			kind := declaration_kind(line) or { continue }
			mut prev_idx := idx - 1
			for prev_idx >= 0 && lines[prev_idx].trim_left(' \t').starts_with('@[') {
				prev_idx--
			}
			prev := if prev_idx >= 0 { lines[prev_idx].trim_left(' \t') } else { '' }
			if prev.starts_with('//') {
				continue
			}
			missing << MissingDoc{
				path:        rel
				line:        idx + 1
				kind:        kind
				declaration: line.trim_space()
			}
		}
	}
	return missing
}

fn print_help() {
	println('Usage: audit_public_docs.vsh [--root PATH] [--include GLOB]... [--exclude GLOB]... [--summary]')
	println('')
	println('Audit public V declarations for immediate `//` documentation comments.')
	println('')
	println('Options:')
	println('  --root PATH       repository root (default: .)')
	println('  --include GLOB    glob of files to include; may be repeated')
	println('  --exclude GLOB    additional glob of files to exclude; may be repeated')
	println('  --summary         print only summary')
	println('  -h, --help        show this help message and exit')
}

fn main() {
	mut root_arg := '.'
	mut include := []string{}
	mut exclude := []string{}
	mut summary := false

	args := os.args[1..]
	mut i := 0
	for i < args.len {
		arg := args[i]
		if arg == '-h' || arg == '--help' {
			print_help()
			exit(0)
		} else if arg == '--summary' {
			summary = true
		} else if arg == '--root' {
			if i + 1 >= args.len {
				eprintln('Error: --root requires an argument')
				exit(2)
			}
			i++
			root_arg = args[i]
		} else if arg.starts_with('--root=') {
			root_arg = arg.all_after('--root=')
		} else if arg == '--include' {
			if i + 1 >= args.len {
				eprintln('Error: --include requires an argument')
				exit(2)
			}
			i++
			include << args[i]
		} else if arg.starts_with('--include=') {
			include << arg.all_after('--include=')
		} else if arg == '--exclude' {
			if i + 1 >= args.len {
				eprintln('Error: --exclude requires an argument')
				exit(2)
			}
			i++
			exclude << args[i]
		} else if arg.starts_with('--exclude=') {
			exclude << arg.all_after('--exclude=')
		} else {
			eprintln('Unknown option: ${arg}')
			exit(2)
		}
		i++
	}

	root := os.real_path(root_arg)
	mut excludes := default_excludes.clone()
	excludes << exclude
	missing := audit(root, include, excludes) or {
		eprintln('Error: ${err}')
		exit(1)
	}

	if summary {
		println('missing_public_docs=${missing.len}')
	} else {
		for item in missing {
			println('${item.path}:${item.line}: ${item.kind}: ${item.declaration}')
		}
		println('\nMissing public docs: ${missing.len}')
	}
	if missing.len > 0 {
		exit(1)
	}
}
