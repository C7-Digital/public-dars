// `cue cmd` scripts for the registry. Run from the repo root:
//
//     cue vet -c schema.cue dars.cue    dars.cue's own shape
//     cue cmd check                                map vs territory
//     cue cmd generate                             rewrite README.md's table
//
// tool/http fetches the Releases API, tool/file splices README.md, tool/exec
// shells out for unzip/shasum. No other runtime is involved.
//
// `[ if cond {a}, b ][0]` is CUE's switch idiom — see README, "Working on this
// repo". The trailing element is the default; omitting it turns a missed case
// into "index out of range".
package dars

import (
	"list"
	"strings"
	"strconv"
	"encoding/json"
	"tool/cli"
	"tool/http"
	"tool/file"
	"tool/exec"
	"tool/os"
	"regexp"
)

_repo: "C7-Digital/public-dars"
_api:  "https://api.github.com/repos/\(_repo)/releases?per_page=100"

// The Releases API request headers. Unauthenticated the API allows 60 requests
// per hour per IP — shared across every GitHub Actions runner on that IP — so a
// scheduled run reliably gets a JSON error object instead of the releases list,
// which then clashes with `#Parsed.raw`'s list type at json:1:1. With
// GITHUB_TOKEN the limit is 5,000/hour. The token is optional: a local run
// without one still works, just rate-limited at 60/hour.
#apiHeader: {
	token: string | null
	_t:    [ if token != null {token}, ""][0]
	out: {
		"User-Agent": "public-dars-registry"
		if _t != "" {Authorization: "Bearer \(_t)"}
	}
}

_begin: "<!-- BEGIN GENERATED — edit dars.cue, not this block -->"
_end:   "<!-- END GENERATED -->"

// ── Turning the API's release list into per-stream versions ─────────────────

// The tag IS the index: nothing else records which stream a release belongs to.
#Parsed: {
	raw: [...]
	out: [ for r in raw if !r.draft && strings.Contains(r.tag_name, "/v") {
		let parts = strings.SplitN(r.tag_name, "/v", 2)
		{stream: parts[0], version: parts[1], tag: r.tag_name}
	}]
}

// `0.10.0` must sort above `0.9.0`, so compare numerically. Three components,
// each assumed < 1000; `check` reports any tag that does not parse.
//
// `ok` matches the digits, not just the dot count. Counting components let
// `0.0.1-beta` through as parseable, and `strconv.Atoi` then aborted the whole
// command during sorting instead of `check` listing the tag.
#VNum: {
	v:   string
	ok:  v =~ "^[0-9]+\\.[0-9]+\\.[0-9]+$"
	_p:  strings.Split(v, ".")
	out: [ if ok {strconv.Atoi(_p[0])*1000000 + strconv.Atoi(_p[1])*1000 + strconv.Atoi(_p[2])}, 0][0]
}

#ByStream: {
	parsed: [...]
	out: {
		for sid, _ in streams {
			(sid): list.Sort(
				[ for p in parsed if p.stream == sid {p.version}],
				{x: string, y: string, less: (#VNum & {v: x}).out > (#VNum & {v: y}).out})
		}
	}
}

// ── Rendering ───────────────────────────────────────────────────────────────

#Row: {
	sid: string, s: #Stream, versions: [...string]
	_latest: [ if len(versions) > 0 {versions[0]}, ""][0]
	_deps: [ for d in s.depends_on {"`\(d)`"}]
	// The version cell IS the download link, so the first question a reader has
	// ("where do I get it?") is answered without scrolling. It is a versioned,
	// immutable URL — regenerating points it at the newest release, but no
	// published URL ever changes what it serves. That is the distinction from
	// the withdrawn `<stream>-latest` pointers.
	_url: "https://github.com/\(_repo)/releases/download/\(sid)/v\(_latest)/\(s.package)-\(_latest).dar"

	out: "| " + strings.Join([
		"`\(sid)`",
		apps[s.app].name,
		[ if _latest != "" {"[`\(_latest)`](\(_url))"}, "_unreleased_"][0],
		[ if _latest != "" {"`\(sid)/v\(_latest)`"}, "—"][0],
		"`\(s.package)`",
		[ if len(_deps) > 0 {strings.Join(_deps, ", ")}, "—"][0],
		"`\(strings.Split(s.produced_by, "/")[1])`",
	], " | ") + " |"
}

#Table: {
	kind: string, heading: string, byStream: {...}
	_ids: list.Sort([ for sid, s in streams if s.kind == kind {sid}], list.Ascending)
	out: strings.Join(list.Concat([
		["#### \(heading)", "",
			"| Stream | Supports | Latest | Tag to pin | Daml package | Depends on | Produced by |",
			"| ------ | -------- | ------ | ---------- | ------------ | ---------- | ----------- |"],
		[ for sid in _ids {(#Row & {"sid": sid, s: streams[sid], versions: byStream[sid]}).out}],
		[""],
	]), "\n")
}

#Prose: out: strings.Join(list.Concat([
	["#### What each stream is", ""],
	list.Concat([ for sid in list.Sort([ for k, _ in streams {k}], list.Ascending) {
		let s = streams[sid]
		list.Concat([
			["**`\(sid)`** — \(s.summary)", ""],
			[ if s.notes != "" {strings.TrimSpace(s.notes)}],
			[ if s.notes != "" {""}],
		])
	}]),
]), "\n")

// Splitting README.md on the markers, once, so `generate` and `check` cannot
// disagree about whether it is well-formed. `ok` is false unless each marker
// appears exactly once; the parts are total so a malformed file reports a
// sentence instead of "index out of range".
#Marked: {
	text: string
	_b:   strings.Split(text, _begin)
	_e:   strings.Split(text, _end)
	ok:   len(_b) == 2 && len(_e) == 2
	head: _b[0]
	tail: [ if ok {strings.SplitN(text, _end, 2)[1]}, ""][0]
	// What currently sits between the markers.
	inner: [ if ok {strings.SplitN(strings.SplitN(text, _begin, 2)[1], _end, 2)[0]}, ""][0]
}

// The generated block, computed once so `generate` and `check` cannot disagree
// about what it should say.
#Block: {
	byStream: {...}
	out: strings.Join([
		_begin, "",
		(#Table & {kind: "app-model", heading: "Application models", "byStream": byStream}).out,
		(#Table & {kind: "library", heading: "Shared libraries", "byStream": byStream}).out,
		#Prose.out,
		"_Generated by `cue cmd generate`. Versions come from the Releases API; everything else from `dars.cue`._",
		"", _end,
	], "\n")
}

// ── The commands ────────────────────────────────────────────────────────────

command: generate: {
	tok:    os.Getenv & {GITHUB_TOKEN: string | null}
	fetch:  http.Get & {url: _api, request: header: (#apiHeader & {token: tok.GITHUB_TOKEN}).out, response: body: string}
	readme: file.Read & {filename: "README.md", contents: string}

	// A non-200 body is an error object, not the releases list. Guard the
	// unmarshal so it never feeds a struct into `#Parsed.raw` (a list), which
	// would abort the command before the errors below could report it.
	_ok200: fetch.response.statusCode == 200
	_raw:   [ if _ok200 {json.Unmarshal(fetch.response.body)}, []][0]

	_block: (#Block & {byStream: (#ByStream & {parsed: (#Parsed & {raw: _raw}).out}).out}).out

	// A marker that does not match leaves `head` holding the WHOLE file, so the
	// block would be appended rather than replacing anything and the README
	// silently doubles. Not hypothetical — it happened when the README still
	// said `dars.toml`.
	_md: #Marked & {text: readme.contents}

	// Never rewrite README from a failed fetch (a non-200 list is empty, marking
	// every version "_unreleased_") or from a malformed README. Report the HTTP
	// status AND body, like `check`: the body carries GitHub's
	// `message`/`documentation_url`. Printing it through `cli.Print` rather than
	// a shell `echo` is deliberate — the rate-limit body contains a `'`, which
	// would break a single-quoted `echo`; `gate` only exits.
	_errors: list.Concat([
		[ if !_ok200 {"::error::GitHub Releases API returned HTTP \(fetch.response.statusCode); not rewriting README.md; body: \(fetch.response.body)"}],
		[ if !_md.ok {"::error::README.md needs exactly one BEGIN/END marker pair to splice into"}],
	])

	report: cli.Print & {text: strings.Join(_errors, "\n")}

	gate: exec.Run & {
		$after: report
		cmd: ["sh", "-c", "exit \([ if len(_errors) > 0 {"1"}, "0"][0])"]
	}

	write: file.Create & {$after: gate, filename: "README.md", contents: _md.head + _block + _md.tail}
	done:  cli.Print & {$after: write, text: "wrote README.md (\(len(streams)) streams)"}
}

command: check: {
	tok:    os.Getenv & {GITHUB_TOKEN: string | null}
	fetch:  http.Get & {url: _api, request: header: (#apiHeader & {token: tok.GITHUB_TOKEN}).out, response: body: string}
	readme: file.Read & {filename: "README.md", contents: string}

	// A non-200 means the body is an error object, not the releases list. Guard
	// the unmarshal so it never feeds a struct into `#Parsed.raw` (a list), and
	// report the HTTP status and body instead of CUE's "mismatched types" at
	// json:1:1 — the cryptic failure a rate-limited run produced before.
	_ok200: fetch.response.statusCode == 200
	_raw:   [ if _ok200 {json.Unmarshal(fetch.response.body)}, []][0]

	_parsed: (#Parsed & {raw: _raw}).out
	_block:  (#Block & {byStream: (#ByStream & {parsed: _parsed}).out}).out

	// The failure this registry exists to prevent — and the one that put c7-lei
	// in an undocumented namespace.
	_undeclared: list.Sort([ for p in _parsed if streams[p.stream] == _|_ {p.tag}], list.Ascending)

	// A tag whose version is not three numeric components would sort as 0.
	_unparsable: [ for p in _parsed if !(#VNum & {v: p.version}).ok {p.tag}]

	// The committed block must match what `generate` would write. A malformed
	// README is reported as malformed rather than as "stale", which would send
	// someone to re-run generate — the one thing that cannot fix it.
	_md:     #Marked & {text: readme.contents}
	_wanted: (#Marked & {text: _block}).inner
	_stale:  _md.ok && _md.inner != _wanted

	// When the fetch itself failed, report only that: every map check below
	// would fire spuriously against an empty release list.
	_mapErrors: list.Concat([
		[ for t in _undeclared {"::error::`\(t)` is published but its stream is not declared in dars.cue"}],
		[ for t in _unparsable {"::error::`\(t)` has a version that is not <major>.<minor>.<patch>"}],
		[ if !_md.ok {"::error::README.md needs exactly one BEGIN/END marker pair"}],
		[ if _stale {"::error::README.md's generated block is stale — run `cue cmd generate`"}],
	])
	_errors: [ if _ok200 {_mapErrors}, [
		"::error::GitHub Releases API returned HTTP \(fetch.response.statusCode); body: \(fetch.response.body)",
	]][0]

	_notices: [ if _ok200 for sid, _ in streams
		if len([ for p in _parsed if p.stream == sid {p}]) == 0 {
			"::notice::`\(sid)` is declared but has never been released"
		}]

	report: cli.Print & {text: strings.Join(list.Concat([
		_notices, _errors,
		[ if len(_errors) == 0 {"OK — map matches territory."}],
	]), "\n")}

	// After the report, so a CI failure names the stream instead of just failing.
	gate: exec.Run & {
		$after: report
		cmd: ["sh", "-c", "exit \([ if len(_errors) > 0 {"1"}, "0"][0])"]
	}
}

// `STREAM=c7lock DAR=path/to.dar cue cmd verify`
//
// A DAR states its own identity in META-INF/MANIFEST.MF, so nothing has to
// trust the filename. The package id matters because SCU resolves upgrades on
// (package name, version) while the ledger addresses packages by id, a content
// hash — two DARs can share a name and version and still be different bytes.
command: verify: {
	env: os.Getenv & {STREAM: string, DAR: string}

	manifest: exec.Run & {
		$after:  env
		cmd:     ["unzip", "-p", env.DAR, "META-INF/MANIFEST.MF"]
		stdout:  string
	}
	digest: exec.Run & {
		$after: env
		cmd:    ["shasum", "-a", "256", env.DAR]
		stdout: string
	}

	// JAR manifests wrap at 72 columns, continuing with a leading space.
	_lines: strings.Split(strings.Replace(manifest.stdout, "\n ", "", -1), "\n")
	_get: {k: string, out: [ for l in _lines if strings.HasPrefix(l, k+": ") {strings.TrimSpace(strings.TrimPrefix(l, k+": "))}, ""][0]}

	_nameVer: (_get & {k: "Name"}).out
	_sdk:     (_get & {k: "Sdk-Version"}).out
	_mainDalf: (_get & {k: "Main-Dalf"}).out

	// Package names contain dashes: the version is the last dash-delimited field
	// starting with a digit, not simply "after the first dash".
	// Guarded: a DAR whose manifest is missing or shaped differently must produce
	// a controlled failure, not "index out of range" from FindSubmatch.
	_nvOK: _nameVer =~ "^.*-[0-9][^-]*$"
	_nv: [ if _nvOK {regexp.FindSubmatch("^(.*)-([0-9][^-]*)$", _nameVer)}, ["", "", ""]][0]
	_pkg: _nv[1]
	_ver: _nv[2]

	_idOK: _mainDalf =~ "-[0-9a-f]{64}\\.dalf$"
	_idm: [ if _idOK {regexp.FindSubmatch("-([0-9a-f]{64})\\.dalf$", _mainDalf)}, ["", ""]][0]
	_id:  _idm[1]

	_sha: strings.Split(strings.TrimSpace(digest.stdout), " ")[0]

	_want: streams[env.STREAM].package
	_ok:   _nvOK && _idOK && _pkg == _want

    report: cli.Print & {text: strings.Join([
		"stream:          \(env.STREAM)",
		"package:         \(_pkg)",
		"version:         \(_ver)",
		"sdk_version:     \(_sdk)",
		"main_package_id: \(_id)",
		"sha256:          \(_sha)",
	], "\n")}

	gate: exec.Run & {
		$after: report
		cmd: ["sh", "-c", [ if _ok {"exit 0"},
			if !_nvOK {"echo '::error::\(env.DAR): META-INF/MANIFEST.MF has no readable `Name: <package>-<version>`' >&2; exit 1"},
			if !_idOK {"echo '::error::\(env.DAR): META-INF/MANIFEST.MF has no readable `Main-Dalf` package id' >&2; exit 1"},
			"echo '::error::\(env.DAR): package is `\(_pkg)`, expected `\(_want)`' >&2; exit 1"][0]]
	}
}

// `cue cmd selftest` — proves the validation actually fires.
//
// Covers only what review cannot see: whether schema.cue's referential rules
// actually RUN. `_appExists` and `appExists` read identically as intent while
// one silently does nothing, so one fixture per rule asserts vet REJECTS it.
// `good.cue` is the positive control — without it, a setup where everything
// errored would satisfy a suite that only looks for errors. See README.
command: selftest: {
	_bad: ["bad-app", "bad-dep"]

	control: exec.Run & {
		cmd: ["sh", "-c", "cue vet -c schema.cue testdata/good.cue"]
	}

	for name in _bad {
		(name): exec.Run & {
			$after: control
			// `!` inverts: the fixture MUST fail to vet.
			cmd: ["sh", "-c", """
				if cue vet -c schema.cue testdata/\(name).cue >/dev/null 2>&1; then
				  echo '::error::testdata/\(name).cue vetted clean — that check is not firing' >&2
				  exit 1
				fi
				"""]
		}
	}

	done: cli.Print & {
		$after: control
		text:   "selftest: 1 control + \(len(_bad)) referential rules proven to fire"
	}
}
