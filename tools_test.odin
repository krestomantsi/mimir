package mimir

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import curl "vendor:curl"

@(private = "file")
to_json :: proc(v: any) -> string {
	b, _ := json.marshal(v, allocator = context.temp_allocator)
	return string(b)
}

@(test)
test_glob_match :: proc(t: ^testing.T) {
	testing.expect(t, glob_match("*.odin", "main.odin"))
	testing.expect(t, !glob_match("*.odin", "src/main.odin"))
	testing.expect(t, glob_match("**/*.odin", "src/main.odin"))
	testing.expect(t, glob_match("**/*.odin", "main.odin"))
	testing.expect(t, glob_match("src/**/test_?.odin", "src/a/b/test_1.odin"))
	testing.expect(t, !glob_match("src/**/test_?.odin", "src/a/b/test_12.odin"))
}

@(test)
test_builtin_tools_list_find_grep_edit :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_tools_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	sub_dir, _ := filepath.join({tmp_dir, "sub"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)
	git_dir, _ := filepath.join({tmp_dir, ".git"}, context.temp_allocator)
	_ = os.make_directory_all(git_dir)

	f1, _ := filepath.join({tmp_dir, "hello.odin"}, context.temp_allocator)
	f2, _ := filepath.join({sub_dir, "notes.txt"}, context.temp_allocator)
	f3, _ := filepath.join({git_dir, "ignored.odin"}, context.temp_allocator)
	fbin, _ := filepath.join({tmp_dir, "bin.dat"}, context.temp_allocator)

	_ = os.write_entire_file(f1, transmute([]byte)string("package demo\n\nhello_world :: proc() {}\n"))
	_ = os.write_entire_file(f2, transmute([]byte)string("First Line\nHELLO again\nthird line\n"))
	_ = os.write_entire_file(f3, transmute([]byte)string("hello_world in .git should be ignored\n"))
	_ = os.write_entire_file(fbin, []byte{0x00, 'h', 'e', 'l', 'l', 'o', 0x00})

	tools := default_tools()

	// list_dir (non-recursive)
	List_Args :: struct {
		path:      string `json:"path"`,
		recursive: bool   `json:"recursive,omitempty"`,
	}
	out, is_err := dispatch_tool(
		tools,
		Tool_Call{name = "list_dir", arguments = to_json(List_Args{path = tmp_dir})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "hello.odin"))
	testing.expect(t, strings.contains(out, "sub/"))

	// list_dir (recursive, skips .git)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "list_dir", arguments = to_json(List_Args{path = tmp_dir, recursive = true})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "sub/notes.txt"))
	testing.expect(t, !strings.contains(out, "ignored.odin"))

	// find_files with glob
	Find_Args :: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern"`,
	}
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "find_files", arguments = to_json(Find_Args{path = tmp_dir, pattern = "*.odin"})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "hello.odin")

	// grep literal/regex case-insensitive (skips binary and .git), grouped by file
	Grep_Args :: struct {
		path:        string `json:"path"`,
		pattern:     string `json:"pattern"`,
		glob:        string `json:"glob,omitempty"`,
		regex:       ^bool  `json:"regex,omitempty"`,
		literal:     bool   `json:"literal,omitempty"`,
		ignore_case: bool   `json:"ignore_case,omitempty"`,
	}
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = tmp_dir, pattern = "hello", ignore_case = true})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "## hello.odin"), out)
	testing.expect(t, strings.contains(out, "3:hello_world :: proc() {}"), out)
	testing.expect(t, strings.contains(out, "## sub/notes.txt"), out)
	testing.expect(t, strings.contains(out, "2:HELLO again"), out)
	testing.expect(t, !strings.contains(out, "bin.dat"))
	testing.expect(t, !strings.contains(out, "ignored.odin"))

	// grep regex (on by default) + glob filter
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{
			name      = "grep",
			arguments = to_json(Grep_Args{path = tmp_dir, pattern = "hello_[a-z]+", glob = "*.odin"}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "## hello.odin"), out)
	testing.expect(t, strings.contains(out, "3:hello_world"), out)
	testing.expect(t, !strings.contains(out, "notes.txt"))
	// edit + read verification
	Edit_Args :: struct {
		path:     string `json:"path"`,
		old_text: string `json:"old_text"`,
		new_text: string `json:"new_text"`,
	}
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{
			name      = "edit",
			arguments = to_json(Edit_Args{path = f1, old_text = "hello_world", new_text = "hi_world"}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)

	Read_Args :: struct {
		path:   string `json:"path"`,
		offset: int    `json:"offset"`,
		limit:  int    `json:"limit"`,
	}
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "read", arguments = to_json(Read_Args{path = f1, offset = 3, limit = 1})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "3: hi_world :: proc() {}"), out)
	testing.expect(t, strings.contains(out, "[showing lines 3-3 of 3]"), out)
}

@(test)
test_sierra_auth_and_models_parsing :: proc(t: ^testing.T) {
	// Provider detection & base URL
	sierra_auth := Copilot_Auth{
		provider       = "sierra",
		sierra_api_key = "abs_test_key_12345",
	}
	testing.expect_value(t, auth_provider(sierra_auth), Provider.Sierra)
	testing.expect(t, auth_has_credentials(sierra_auth))
	testing.expect_value(t, copilot_base_url(sierra_auth, context.temp_allocator), SIERRA_DEFAULT_BASE_URL)

	hdrs := sierra_headers(sierra_auth.sierra_api_key, {"Accept: application/json"}, context.temp_allocator)
	testing.expect_value(t, len(hdrs), 2)
	testing.expect_value(t, hdrs[0], "Api-Key: abs_test_key_12345")

	// Parsing GET /v1/chat/completions/models response per SIERRA OpenAPI v1.6.0 spec
	sample_json := `{"models":[{"model":"gpt-6.1-sol","provider":"openai","description":"Flagship model","default_max_tokens":128000,"default_temperature":1,"min_temperature":1,"max_temperature":1,"supports_structured_outputs":true,"supports_tools":true,"reasoning_efforts":["low","medium","high"],"default_reasoning_effort":"medium"},{"model":"claude-sonnet-5-5","provider":"anthropic","default_max_tokens":128000,"supports_tools":true,"reasoning_efforts":["none","low","medium","high"],"default_reasoning_effort":"medium"},{"model":"grok-4.6","provider":"grok","default_max_tokens":128000,"reasoning_efforts":["low","high"],"default_reasoning_effort":"low"},{"model":"legacy-chat-only","provider":"openai","default_max_tokens":4096,"supports_tools":false}]}`
	models, err := sierra_parse_models_json(sample_json, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(models), 4)
	testing.expect_value(t, models[0].id, "gpt-6.1-sol")
	testing.expect_value(t, models[0].vendor, "openai")
	testing.expect_value(t, models[0].capabilities.limits.max_output_tokens, i64(128000))
	testing.expect_value(t, models[0].capabilities.limits.max_context_window_tokens, i64(272000))
	testing.expect(t, models[0].capabilities.supports.tool_calls)
	testing.expect_value(t, len(models[0].reasoning_efforts), 3)
	testing.expect(t, models[0].model_picker_enabled)
	testing.expect_value(t, models[1].id, "claude-sonnet-5-5")
	testing.expect_value(t, models[1].vendor, "anthropic")
	testing.expect_value(t, models[1].capabilities.limits.max_context_window_tokens, i64(272000))
	testing.expect(t, models[1].capabilities.supports.tool_calls)
	testing.expect_value(t, models[2].id, "grok-4.6")
	testing.expect_value(t, models[2].vendor, "grok")
	testing.expect_value(t, models[2].capabilities.limits.max_context_window_tokens, i64(200000))
	testing.expect(t, models[2].capabilities.supports.tool_calls) // omitted supports_tools defaults to true
	testing.expect_value(t, models[3].id, "legacy-chat-only")
	testing.expect(t, !models[3].capabilities.supports.tool_calls) // explicit supports_tools:false honored

	// Request serialization across SIERRA models (tools + reasoning_effort + stream_options)
	sierra_app: App
	sierra_app.auth = sierra_auth
	sierra_app.models = models
	sierra_app.tools = default_tools()
	sierra_app.thinking_level = "high"
	sierra_app.turns = make([dynamic]Turn, 0, 3, context.temp_allocator)
	append(&sierra_app.turns, Turn{role = .User, text = "check main.odin"})
	append(&sierra_app.turns, Turn{
		role       = .Assistant,
		tool_calls = []Tool_Call{{id = "call_1", name = "read", arguments = `{"path":"main.odin"}`}},
	})
	append(&sierra_app.turns, Turn{role = .Tool_Result, call_id = "call_1", text = "package mimir"})

	// Anthropic SIERRA model now sends tools, tool_calls, role:"tool", and supported reasoning_effort
	sierra_app.model = "claude-sonnet-5-5"
	testing.expect(t, copilot_model_supports_tools(&sierra_app))
	cpath, cbody := build_request_json(&sierra_app, .Chat)
	testing.expect_value(t, cpath, "/v1/chat/completions")
	testing.expect(t, strings.contains(cbody, `"tools":[`), cbody)
	testing.expect(t, strings.contains(cbody, `"tool_calls":[`), cbody)
	testing.expect(t, strings.contains(cbody, `"role":"tool"`), cbody)
	testing.expect(t, strings.contains(cbody, `"include_usage":true`), cbody)
	testing.expect(t, strings.contains(cbody, `"reasoning_effort":"high"`), cbody)

	// Grok SIERRA model sends tools; unsupported reasoning_effort ("medium") is omitted cleanly
	sierra_app.model = "grok-4.6"
	sierra_app.thinking_level = "medium"
	testing.expect(t, copilot_model_supports_tools(&sierra_app))
	_, grbody := build_request_json(&sierra_app, .Chat)
	testing.expect(t, strings.contains(grbody, `"tools":[`), grbody)
	testing.expect(t, !strings.contains(grbody, `"reasoning_effort"`), grbody)

	// Thinking off sends "none" only when model lists "none" (claude-sonnet-5-5), omitted when rejected (gpt-6.1-sol)
	sierra_app.thinking_level = ""
	sierra_app.model = "claude-sonnet-5-5"
	_, cbody_off := build_request_json(&sierra_app, .Chat)
	testing.expect(t, strings.contains(cbody_off, `"reasoning_effort":"none"`), cbody_off)

	sierra_app.model = "gpt-6.1-sol"
	testing.expect(t, copilot_model_supports_tools(&sierra_app))
	_, gbody := build_request_json(&sierra_app, .Chat)
	testing.expect(t, strings.contains(gbody, `"tools":[`), gbody)
	testing.expect(t, !strings.contains(gbody, `"reasoning_effort"`), gbody)

	// Model explicitly reporting supports_tools:false still strips tools/tool_calls/role:"tool" cleanly
	sierra_app.model = "legacy-chat-only"
	testing.expect(t, !copilot_model_supports_tools(&sierra_app))
	_, lbody := build_request_json(&sierra_app, .Chat)
	testing.expect(t, !strings.contains(lbody, `"tools":[`), lbody)
	testing.expect(t, !strings.contains(lbody, `"tool_calls":[`), lbody)
	testing.expect(t, !strings.contains(lbody, `"role":"tool"`), lbody)
	testing.expect(t, strings.contains(lbody, `[Called tools: read]`), lbody)
	testing.expect(t, strings.contains(lbody, `[Tool result]`), lbody)
	testing.expect(t, strings.contains(lbody, `(none)`), lbody)

	// Parse login args for sierra
	la, lerr := parse_login_args({"sierra", "--url", "https://custom.example.com"})
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, la.provider, Provider.Sierra)
	testing.expect_value(t, la.base_url, "https://custom.example.com")

	la2, lerr2 := parse_login_args({"sierra", "--key", "abs_secret"})
	testing.expect_value(t, lerr2, "")
	testing.expect_value(t, la2.provider, Provider.Sierra)
	testing.expect_value(t, la2.api_key, "abs_secret")

	// Tab completion for /login
	dummy_app: App
	rep0, matches0, is_cmd0 := collect_completions(&dummy_app, "/log", context.temp_allocator)
	testing.expect_value(t, rep0, 0)
	testing.expect(t, is_cmd0)
	testing.expect_value(t, len(matches0), 1)
	testing.expect_value(t, matches0[0], "/login")

	rep1, matches1, is_cmd1 := collect_completions(&dummy_app, "/login ", context.temp_allocator)
	testing.expect_value(t, rep1, 7)
	testing.expect(t, !is_cmd1)
	testing.expect_value(t, len(matches1), 4)
	testing.expect_value(t, matches1[0], "copilot")
	testing.expect_value(t, matches1[1], "gemini")
	testing.expect_value(t, matches1[2], "sierra")
	testing.expect_value(t, matches1[3], "ollama")

	rep2, matches2, _ := collect_completions(&dummy_app, "/login s", context.temp_allocator)
	testing.expect_value(t, rep2, 7)
	testing.expect_value(t, len(matches2), 1)
	testing.expect_value(t, matches2[0], "sierra")

	rep3, matches3, _ := collect_completions(&dummy_app, "/login c", context.temp_allocator)
	testing.expect_value(t, rep3, 7)
	testing.expect_value(t, len(matches3), 1)
	testing.expect_value(t, matches3[0], "copilot")

	rep4, matches4, _ := collect_completions(&dummy_app, "/login o", context.temp_allocator)
	testing.expect_value(t, rep4, 7)
	testing.expect_value(t, len(matches4), 1)
	testing.expect_value(t, matches4[0], "ollama")
}

@(test)
test_ollama_auth_and_models_parsing :: proc(t: ^testing.T) {
	ollama_auth := Copilot_Auth{provider = "ollama"}
	testing.expect_value(t, auth_provider(ollama_auth), Provider.Ollama)
	testing.expect(t, auth_has_credentials(ollama_auth))
	testing.expect(t, auth_has_saved_data(ollama_auth))
	testing.expect_value(t, copilot_base_url(ollama_auth, context.temp_allocator), OLLAMA_DEFAULT_BASE_URL)

	custom_auth := Copilot_Auth{provider = "ollama", ollama_base_url = "192.168.1.10:11434/"}
	testing.expect(t, auth_has_saved_data(custom_auth))
	testing.expect_value(t, copilot_base_url(custom_auth, context.temp_allocator), "http://192.168.1.10:11434")

	url_only_ollama := Copilot_Auth{ollama_base_url = "http://192.0.2.1:11434"}
	testing.expect_value(t, auth_provider(url_only_ollama), Provider.Ollama)
	testing.expect(t, auth_has_saved_data(url_only_ollama))
	testing.expect(t, !auth_has_saved_data(Copilot_Auth{}))

	tags_json := `{"models":[{"name":"inkling-2-mini:latest","details":{"family":"inkling2_loop","context_length":1048576},"capabilities":["completion","tools","thinking"]}]}`
	models, err := ollama_parse_models_json(tags_json, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(models), 1)
	testing.expect_value(t, models[0].id, "inkling-2-mini:latest")
	testing.expect_value(t, models[0].vendor, "inkling2_loop")
	testing.expect_value(t, models[0].capabilities.limits.max_context_window_tokens, i64(1048576))
	testing.expect(t, models[0].capabilities.supports.tool_calls)

	show_json := `{"parameters":"draft_num_predict 0\nnum_batch 512\nnum_ctx 500000\n"}`
	testing.expect_value(t, ollama_parse_show_num_ctx(show_json), i64(500000))

	la, lerr := parse_login_args({"ollama", "--url", "http://127.0.0.1:11434"})
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, la.provider, Provider.Ollama)
	testing.expect_value(t, la.base_url, "http://127.0.0.1:11434")
}

@(test)
test_gemini_auth_and_models_parsing :: proc(t: ^testing.T) {
	p, pok := parse_provider("gemini")
	testing.expect(t, pok)
	testing.expect_value(t, p, Provider.Gemini)
	p2, pok2 := parse_provider("google")
	testing.expect(t, pok2)
	testing.expect_value(t, p2, Provider.Gemini)

	gemini_auth := Copilot_Auth{
		provider       = "gemini",
		gemini_api_key = "AIzaSyTestKey123",
	}
	testing.expect_value(t, auth_provider(gemini_auth), Provider.Gemini)
	testing.expect(t, auth_has_credentials(gemini_auth))
	testing.expect_value(t, copilot_base_url(gemini_auth, context.temp_allocator), GEMINI_DEFAULT_BASE_URL)

	hdrs := gemini_headers(gemini_auth.gemini_api_key, {"Accept: application/json"}, context.temp_allocator)
	testing.expect_value(t, len(hdrs), 2)
	testing.expect_value(t, hdrs[0], "Authorization: Bearer AIzaSyTestKey123")

	sample_json := `{"object":"list","data":[{"id":"models/gemini-2.5-flash","object":"model","owned_by":"google"},{"id":"models/gemini-2.5-pro","object":"model","owned_by":"google"}]}`
	models, err := gemini_parse_models_json(sample_json, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(models), 2)
	testing.expect_value(t, models[0].id, "gemini-2.5-flash")
	testing.expect_value(t, models[0].vendor, "google")
	testing.expect_value(t, models[0].capabilities.limits.max_context_window_tokens, i64(1_048_576))
	testing.expect(t, models[0].capabilities.supports.tool_calls)
	testing.expect_value(t, models[1].id, "gemini-2.5-pro")

	la, lerr := parse_login_args({"gemini", "--key", "AIzaSecret", "--url", "https://proxy.example.com/openai"})
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, la.provider, Provider.Gemini)
	testing.expect_value(t, la.api_key, "AIzaSecret")
	testing.expect_value(t, la.base_url, "https://proxy.example.com/openai")

	la2, lerr2 := parse_login_args({"gemini", "AIzaPositional"})
	testing.expect_value(t, lerr2, "")
	testing.expect_value(t, la2.provider, Provider.Gemini)
	testing.expect_value(t, la2.api_key, "AIzaPositional")
}

@(test)
test_paste_sanitization_and_multiline_layout :: proc(t: ^testing.T) {
	raw_email := "From: alice@example.com\r\nSubject: Hello\r\n\r\nHi team,\r\n\tPlease review.\x00\x07\rThanks!"
	clean := string(sanitize_pasted_bytes(transmute([]byte)string(raw_email), context.temp_allocator))
	testing.expect_value(t, clean, "From: alice@example.com\nSubject: Hello\n\nHi team,\n  Please review.\nThanks!")

	// Single-line layout
	er, _, cr, cc, _ := measure_multiline_layout(transmute([]byte)string("hello"), 5, 2, 80)
	testing.expect_value(t, er, 0)
	testing.expect_value(t, cr, 0)
	testing.expect_value(t, cc, 7)

	// Multi-line layout with explicit newlines
	ml := transmute([]byte)string("line1\nline2\nline3")
	er2, _, cr2, cc2, _ := measure_multiline_layout(ml, len(ml), 2, 80)
	testing.expect_value(t, er2, 2)
	testing.expect_value(t, cr2, 2)
	testing.expect_value(t, cc2, 5)
}

@(test)
test_retry_and_backoff_helpers :: proc(t: ^testing.T) {
	// Retryable HTTP status codes (408, 429, and any 5xx including Cloudflare 520-525 & 529)
	testing.expect(t, is_retryable_http_status(408))
	testing.expect(t, is_retryable_http_status(429))
	testing.expect(t, is_retryable_http_status(500))
	testing.expect(t, is_retryable_http_status(502))
	testing.expect(t, is_retryable_http_status(503))
	testing.expect(t, is_retryable_http_status(504))
	testing.expect(t, is_retryable_http_status(520))
	testing.expect(t, is_retryable_http_status(521))
	testing.expect(t, is_retryable_http_status(524))
	testing.expect(t, is_retryable_http_status(525))
	testing.expect(t, is_retryable_http_status(529))
	testing.expect(t, !is_retryable_http_status(400))
	testing.expect(t, !is_retryable_http_status(401))
	testing.expect(t, !is_retryable_http_status(404))

	// Non-retryable quota/billing limit detection
	testing.expect(t, is_non_retryable_limit_error(`{"error":{"code":"insufficient_quota"}}`))
	testing.expect(t, is_non_retryable_limit_error(`Monthly usage limit reached`))
	testing.expect(t, !is_non_retryable_limit_error(`{"error":{"message":"rate limit exceeded, try again"}}`))

	// Exponential backoff (1s, 2s, 4s...) & 60s Retry-After cap
	testing.expect_value(t, retry_backoff_ms(0, 0), 1000)
	testing.expect_value(t, retry_backoff_ms(1, 0), 2000)
	testing.expect_value(t, retry_backoff_ms(2, 0), 4000)
	testing.expect_value(t, retry_backoff_ms(0, 2.5), 2500)
	testing.expect_value(t, retry_backoff_ms(0, 0.05), 250)
	testing.expect_value(t, retry_backoff_ms(0, 120), 60_000)

	// Jittered backoff stays within 75-100% of exponential base and honors exact Retry-After
	for _ in 0 ..< 20 {
		j := retry_backoff_jittered_ms(2, 0) // base 4000ms -> [3000, 4000]
		testing.expect(t, j >= 3000 && j <= 4000, fmt.tprintf("jitter out of range: %d", j))
	}
	testing.expect_value(t, retry_backoff_jittered_ms(0, 3.2), 3200)

	// libcurl error retryability classification
	testing.expect(t, is_retryable_curl_code(.E_RECV_ERROR))
	testing.expect(t, is_retryable_curl_code(.E_HTTP2_STREAM))
	testing.expect(t, is_retryable_curl_code(.E_COULDNT_CONNECT))
	testing.expect(t, is_retryable_curl_code(.E_OPERATION_TIMEDOUT))
	testing.expect(t, !is_retryable_curl_code(.E_PEER_FAILED_VERIFICATION))
	testing.expect(t, !is_retryable_curl_code(.E_URL_MALFORMAT))
	testing.expect(t, !is_retryable_curl_code(.E_ABORTED_BY_CALLBACK))
}

@(test)
test_response_header_parsing :: proc(t: ^testing.T) {
	// Longest-wins across retry-after-ms, Retry-After, and x-ratelimit-reset-*
	resp: HTTP_Response
	now_unix := f64(1776688400) // 2026-04-20 12:33:20 UTC
	parse_response_header(&resp, "retry-after-ms: 1500\r\n", now_unix)
	testing.expect(t, resp.has_retry_after)
	testing.expect(t, resp.retry_after_secs > 1.49 && resp.retry_after_secs < 1.51)

	parse_response_header(&resp, "Retry-After: 5\r\n", now_unix)
	testing.expect(t, resp.retry_after_secs > 4.99 && resp.retry_after_secs < 5.01)

	// RFC 9110 HTTP-date 96 seconds after now_unix (2026-04-20 12:34:56 GMT = 1776688496)
	parse_response_header(&resp, "Retry-After: Mon, 20 Apr 2026 12:34:56 GMT\r\n", now_unix)
	testing.expect(t, resp.retry_after_secs > 95.5 && resp.retry_after_secs < 96.5)

	// x-should-retry & zero rate-limit detection
	parse_response_header(&resp, "x-should-retry: false\r\n", now_unix)
	testing.expect(t, resp.should_retry_set)
	testing.expect(t, !resp.should_retry)

	parse_response_header(&resp, "x-ratelimit-limit-requests: 0\r\n", now_unix)
	testing.expect(t, resp.zero_rate_limit)

	// x-ratelimit-reset-ms epoch & delta
	resp2: HTTP_Response
	parse_response_header(&resp2, "x-ratelimit-reset-ms: 4200\r\n", now_unix)
	testing.expect(t, resp2.has_retry_after)
	testing.expect(t, resp2.retry_after_secs > 4.19 && resp2.retry_after_secs < 4.21)
}

@(test)
test_sse_in_band_errors_and_terminal_detection :: proc(t: ^testing.T) {
	app: App
	app.stream_think = strings.builder_make(context.temp_allocator)
	app.stream_text = strings.builder_make(context.temp_allocator)

	// 1. Anthropic Messages: ping does not count as progress; event: error sets retryable 529; message_stop sets saw_terminal
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Messages,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `event: ping`)
		sse_handle_line(&s, `data: {"type":"ping"}`)
		testing.expect(t, !s.got_first_progress, "ping must not advance semantic progress")
		testing.expect(t, !s.saw_terminal)

		sse_handle_line(&s, `event: error`)
		sse_handle_line(&s, `data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}`)
		testing.expect_value(t, s.abort_reason, Stream_Abort_Reason.In_Band_Error)
		testing.expect_value(t, s.in_band_status, i64(529))
		testing.expect(t, is_retryable_in_band_error(s.in_band_status, s.in_band_error))
	}

	// 2. Anthropic Messages: message_stop marks terminal completion
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Messages,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"hi"}}`)
		testing.expect(t, s.got_first_progress)
		testing.expect(t, !s.saw_terminal)
		sse_handle_line(&s, `data: {"type":"message_stop"}`)
		testing.expect(t, s.saw_terminal)
	}

	// 3. Responses API: response.failed -> In_Band_Error; response.completed -> saw_terminal
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Responses,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"type":"response.failed","response":{"error":{"code":"server_error","message":"Upstream failure"}}}`)
		testing.expect_value(t, s.abort_reason, Stream_Abort_Reason.In_Band_Error)
		testing.expect_value(t, s.in_band_status, i64(500))
		testing.expect(t, is_retryable_in_band_error(s.in_band_status, s.in_band_error))
	}

	// 4. Chat Completions: empty choices keepalive does not mark progress; plain-text 429 triggers In_Band_Error; [DONE] & finish_reason mark terminal
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Chat,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"choices":[]}`)
		testing.expect(t, !s.got_first_progress, "empty choices chunk must not advance progress")
		sse_handle_line(&s, `data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}`)
		testing.expect(t, s.got_first_progress)
		testing.expect(t, s.saw_terminal)
		sse_handle_line(&s, `data: [DONE]`)
		testing.expect(t, s.saw_done_sentinel)
	}
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Chat,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: 429 Too Many Requests`)
		testing.expect_value(t, s.abort_reason, Stream_Abort_Reason.In_Band_Error)
		testing.expect_value(t, s.in_band_status, i64(429))
		testing.expect(t, is_retryable_in_band_error(s.in_band_status, s.in_band_error))
	}
}

@(test)
test_stream_watchdog_and_progress_events :: proc(t: ^testing.T) {
	app: App
	app.stream_think = strings.builder_make(context.temp_allocator)
	app.stream_text = strings.builder_make(context.temp_allocator)

	// 1. Responses API: reasoning/lifecycle events mark semantic progress
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Responses,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"type":"response.output_item.added"}`)
		testing.expect(t, s.got_first_progress, "response.output_item.added should mark progress")

		s.got_first_progress = false
		sse_handle_line(&s, `data: {"type":"response.reasoning_text.delta","delta":"step 1"}`)
		testing.expect(t, s.got_first_progress, "response.reasoning_text.delta should mark progress")
		testing.expect(t, strings.contains(strings.to_string(app.stream_think), "step 1"))
	}

	// 2. Anthropic Messages: thinking block completion tracks thinking_sig_complete
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Messages,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"type":"content_block_start","content_block":{"type":"thinking"}}`)
		testing.expect(t, s.got_first_progress, "thinking content_block_start should mark progress")
		testing.expect(t, s.thinking_block_open)
		testing.expect(t, !s.thinking_sig_complete)

		sse_handle_line(&s, `data: {"type":"content_block_delta","delta":{"type":"signature_delta","signature":"abc123"}}`)
		testing.expect(t, !s.thinking_sig_complete, "signature must not be marked complete before content_block_stop")

		sse_handle_line(&s, `data: {"type":"content_block_stop"}`)
		testing.expect(t, !s.thinking_block_open)
		testing.expect(t, s.thinking_sig_complete, "content_block_stop should finalize thinking signature")
	}

	// 3. Watchdog: first-event timeout, dead-socket idle timeout, keepalive extension, and zombie cutoff
	{
		base := time.Tick{_nsec = 1_000_000_000_000}
		s := Stream_Ctx{
			start_tick             = base,
			last_progress_tick     = base,
			last_byte_tick         = base,
			first_event_timeout_ms = 180_000,
			idle_timeout_ms        = 90_000,
		}
		// Before first progress: ok at 179s, aborts at 180s
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 179 * i64(time.Second)}), Stream_Abort_Reason.None)
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 180 * i64(time.Second)}), Stream_Abort_Reason.First_Event_Timeout)

		// After first progress: dead socket (no bytes) aborts at 90s
		s.got_first_progress = true
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 89 * i64(time.Second)}), Stream_Abort_Reason.None)
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 90 * i64(time.Second)}), Stream_Abort_Reason.Idle_Stall)

		// With active keepalive bytes arriving at 110s, semantic timeout extends to max(2*90s, 180s) = 180s
		s.last_byte_tick = time.Tick{_nsec = base._nsec + 110 * i64(time.Second)}
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 120 * i64(time.Second)}), Stream_Abort_Reason.None)

		// Zombie ping-only stream still aborts at the 180s semantic ceiling
		s.last_byte_tick = time.Tick{_nsec = base._nsec + 175 * i64(time.Second)}
		testing.expect_value(t, stream_check_watchdog(&s, time.Tick{_nsec = base._nsec + 180 * i64(time.Second)}), Stream_Abort_Reason.Idle_Stall)

		// Pre-output reasoning / server-buffered tool-call phase (saw_thinking && !has_output):
		// even with zero keepalive bytes (like Gemini on Copilot /chat/completions buffering a huge
		// write tool call), semantic timeout extends to max(2*idle_timeout_ms, first_event_timeout_ms)
		s2 := Stream_Ctx{
			start_tick             = base,
			last_progress_tick     = base,
			last_byte_tick         = base,
			first_event_timeout_ms = 300_000,
			idle_timeout_ms        = 300_000,
			got_first_progress     = true,
			saw_thinking           = true,
			has_output             = false,
		}
		testing.expect_value(t, stream_check_watchdog(&s2, time.Tick{_nsec = base._nsec + 350 * i64(time.Second)}), Stream_Abort_Reason.None)
		testing.expect_value(t, stream_check_watchdog(&s2, time.Tick{_nsec = base._nsec + 599 * i64(time.Second)}), Stream_Abort_Reason.None)
		testing.expect_value(t, stream_check_watchdog(&s2, time.Tick{_nsec = base._nsec + 600 * i64(time.Second)}), Stream_Abort_Reason.Idle_Stall)

		// Once visible output or tool call chunks start arriving, normal idle_timeout_ms applies again
		s2.has_output = true
		testing.expect_value(t, stream_check_watchdog(&s2, time.Tick{_nsec = base._nsec + 300 * i64(time.Second)}), Stream_Abort_Reason.Idle_Stall)
	}

	// 4. Chat SSE: reasoning_text marks saw_thinking without has_output; tool_calls marks has_output
	{
		s := Stream_Ctx{
			app           = &app,
			api           = .Chat,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		sse_handle_line(&s, `data: {"choices":[{"delta":{"role":"assistant","reasoning_text":"deriving Green identity"}}]}`)
		testing.expect(t, s.got_first_progress)
		testing.expect(t, s.saw_thinking)
		testing.expect(t, !s.has_output)

		sse_handle_line(&s, `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"write","arguments":"{\"path\":\"a.typ\"}"}}]}}]}`)
		testing.expect(t, s.has_output)
	}
}

@(test)
test_write_append_and_timeout_flags :: proc(t: ^testing.T) {
	// 1. write(append=true) creates and appends chunks atomically
	dir, derr := os.make_directory_temp("", "mimir_write_append_test_*", context.temp_allocator)
	testing.expect(t, derr == nil, "failed to create temp dir")
	defer _ = os.remove_all(dir)
	tools := default_tools()

	Write_Args :: struct {
		path:    string `json:"path"`,
		content: string `json:"content"`,
		append:  bool   `json:"append,omitempty"`,
	}

	fpath, _ := filepath.join({dir, "doc.typ"}, context.temp_allocator)
	out1, err1 := dispatch_tool(
		tools,
		Tool_Call{name = "write", arguments = to_json(Write_Args{path = fpath, content = "= Part 1\n"})},
		context.temp_allocator,
	)
	testing.expect(t, !err1, out1)

	out2, err2 := dispatch_tool(
		tools,
		Tool_Call{name = "write", arguments = to_json(Write_Args{path = fpath, content = "= Part 2\n", append = true})},
		context.temp_allocator,
	)
	testing.expect(t, !err2, out2)
	testing.expect(t, strings.contains(out2, "appended"))

	raw, rerr := os.read_entire_file(fpath, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, string(raw), "= Part 1\n= Part 2\n")

	// 2. --timeout and --idle-timeout flags + zero idle timeout persistence
	app: App
	app.timeout_secs = DEFAULT_TIMEOUT_SECS
	app.idle_timeout_secs = DEFAULT_STREAM_IDLE_TIMEOUT_SECS
	_, ok := parse_agent_flags(&app, {"--timeout", "240", "--idle-timeout", "0"})
	testing.expect(t, ok)
	testing.expect_value(t, app.timeout_secs, c.long(240))
	testing.expect_value(t, app.idle_timeout_secs, c.long(0))

	// Persisting stream_idle_timeout_secs=0 must NOT be omitted by json.marshal
	sf_path, _ := filepath.join({dir, "settings.json"}, context.temp_allocator)
	s_data, merr := json.marshal(Settings{timeout_secs = 240, stream_idle_timeout_secs = 0}, {pretty = true}, context.temp_allocator)
	testing.expect(t, merr == nil)
	testing.expect(t, strings.contains(string(s_data), `"stream_idle_timeout_secs"`))
	testing.expect(t, os.write_entire_file(sf_path, s_data) == nil)

	app2: App
	app2.timeout_secs = DEFAULT_TIMEOUT_SECS
	app2.idle_timeout_secs = DEFAULT_STREAM_IDLE_TIMEOUT_SECS
	testing.expect(t, settings_apply_file(&app2, sf_path))
	testing.expect_value(t, app2.timeout_secs, c.long(240))
	testing.expect_value(t, app2.idle_timeout_secs, c.long(0))
}

@(test)
test_bash_timeout_and_normal_exit :: proc(t: ^testing.T) {
	tools := default_tools()

	Bash_Args :: struct {
		command: string `json:"command"`,
		timeout: int    `json:"timeout,omitempty"`,
	}

	// Normal command succeeds and returns stdout
	out, is_err := dispatch_tool(
		tools,
		Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "echo hello-mimir", timeout = 10})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "hello-mimir"))

	// Slow command hits timeout and is terminated cleanly
	sleep_cmd := "sleep 5"
	when ODIN_OS == .Windows {
		sleep_cmd = "Start-Sleep -Seconds 5"
	}
	tout, terr := dispatch_tool(
		tools,
		Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = sleep_cmd, timeout = 1})},
		context.temp_allocator,
	)
	testing.expect(t, terr, "expected bash timeout to return error")
	testing.expect(t, strings.contains(tout, "timed out after 1s"), tout)
}

@(test)
test_project_instructions_discovery :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_instr_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	git_dir, _ := filepath.join({tmp_dir, ".git"}, context.temp_allocator)
	sub_dir, _ := filepath.join({tmp_dir, "pkg", "sub"}, context.temp_allocator)
	_ = os.make_directory_all(git_dir)
	_ = os.make_directory_all(sub_dir)

	root_override, _ := filepath.join({tmp_dir, "AGENTS.override.md"}, context.temp_allocator)
	root_agents, _ := filepath.join({tmp_dir, "AGENTS.md"}, context.temp_allocator)
	root_claude, _ := filepath.join({tmp_dir, "CLAUDE.md"}, context.temp_allocator)
	sub_claude, _ := filepath.join({sub_dir, "CLAUDE.md"}, context.temp_allocator)

	_ = os.write_entire_file(root_override, transmute([]byte)string("\xef\xbb\xbfRoot OVERRIDE rules"))
	_ = os.write_entire_file(root_agents, transmute([]byte)string("Root AGENTS should be overridden"))
	_ = os.write_entire_file(root_claude, transmute([]byte)string("Root CLAUDE should be skipped"))
	_ = os.write_entire_file(sub_claude, transmute([]byte)string("Subdir CLAUDE rules"))

	found := discover_project_instructions(sub_dir, context.temp_allocator, include_global = false)
	testing.expect_value(t, len(found), 2)
	testing.expect(t, strings.has_suffix(found[0].path, "/AGENTS.override.md"), found[0].path)
	testing.expect_value(t, found[0].content, "Root OVERRIDE rules")
	testing.expect(t, strings.has_suffix(found[1].path, "/pkg/sub/CLAUDE.md"), found[1].path)
	testing.expect_value(t, found[1].content, "Subdir CLAUDE rules")

	// Default system prompt embeds <project_instructions>
	app: App
	app.cwd = sub_dir
	app.tools = default_tools()
	prompt := effective_system_prompt(&app, context.temp_allocator)
	testing.expect(t, strings.contains(prompt, "<project_instructions>"))
	testing.expect(t, strings.contains(prompt, "Root OVERRIDE rules"))
	testing.expect(t, strings.contains(prompt, "Subdir CLAUDE rules"))
}

@(test)
test_protocol_request_and_sse_fixtures :: proc(t: ^testing.T) {
	app: App
	app.model = "claude-sonnet-4"
	app.thinking_level = "xhigh"
	app.system_prompt = "You are concise."
	app.tools = default_tools()
	app.stream_think = strings.builder_make(context.temp_allocator)
	app.stream_text = strings.builder_make(context.temp_allocator)
	app.turns = make([dynamic]Turn, 0, 4, context.temp_allocator)
	append(&app.turns, Turn{role = .User, text = "Inspect main.odin"})
	append(&app.turns, Turn{
		role         = .Assistant,
		thinking     = "checking file",
		thinking_sig = "sig_abc",
		tool_calls   = []Tool_Call{{id = "call_1", name = "read", arguments = `{"path":"main.odin"}`}},
	})
	append(&app.turns, Turn{role = .Tool_Result, call_id = "call_1", tool_name = "read", text = "package mimir"})

	// 1. Anthropic /v1/messages request JSON: valid JSON, cache_control on system/tools/last turn, pi-aligned xhigh budget
	msg_path, msg_body := build_request_json(&app, .Messages)
	testing.expect_value(t, msg_path, "/v1/messages")
	parsed_msg, perr := json.parse_string(msg_body, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "messages request JSON should parse cleanly")
	_ = parsed_msg
	testing.expect(t, strings.contains(msg_body, `"max_tokens":32768`))
	testing.expect(t, strings.contains(msg_body, `"budget_tokens":16384`))
	testing.expect(t, strings.count(msg_body, `"cache_control":{"type":"ephemeral"}`) == 3)

	// 2. OpenAI /responses request JSON parses cleanly
	resp_path, resp_body := build_request_json(&app, .Responses)
	testing.expect_value(t, resp_path, "/responses")
	_, rperr := json.parse_string(resp_body, allocator = context.temp_allocator)
	testing.expect(t, rperr == .None, "responses request JSON should parse cleanly")

	// 3. Chat /chat/completions request JSON parses cleanly and preserves reasoning_opaque
	chat_path, chat_body := build_request_json(&app, .Chat)
	testing.expect_value(t, chat_path, "/chat/completions")
	_, cperr := json.parse_string(chat_body, allocator = context.temp_allocator)
	testing.expect(t, cperr == .None, "chat request JSON should parse cleanly")
	testing.expect(t, strings.contains(chat_body, `"reasoning_opaque":"sig_abc"`), chat_body)
	testing.expect(t, strings.contains(chat_body, `"reasoning_text":"checking file"`), chat_body)
	// 4. SSE fixture: Anthropic /v1/messages (thinking + signature + text + tool_use + cache usage)
	{
		strings.builder_reset(&app.stream_think)
		strings.builder_reset(&app.stream_text)
		s := Stream_Ctx{
			app           = &app,
			api           = .Messages,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		lines := []string{
			`data: {"type":"message_start","message":{"usage":{"input_tokens":100,"cache_read_input_tokens":400,"cache_creation_input_tokens":50,"output_tokens":1}}}`,
			`data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"step 1"}}`,
			`data: {"type":"content_block_delta","delta":{"type":"signature_delta","signature":"sig_xyz"}}`,
			`data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Done."}}`,
			`data: {"type":"content_block_start","content_block":{"type":"tool_use","id":"tu_1","name":"read"}}`,
			`data: {"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}`,
			`data: {"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"\"a.odin\"}"}}`,
			`data: {"type":"message_delta","usage":{"output_tokens":42}}`,
		}
		for ln in lines {
			sse_handle_line(&s, ln)
		}
		testing.expect_value(t, strings.to_string(app.stream_think), "step 1")
		testing.expect_value(t, strings.to_string(s.sig_buf), "sig_xyz")
		testing.expect_value(t, strings.to_string(app.stream_text), "Done.")
		testing.expect_value(t, len(s.calls), 1)
		testing.expect_value(t, s.calls[0].id, "tu_1")
		testing.expect_value(t, s.calls[0].name, "read")
		testing.expect_value(t, strings.to_string(s.calls[0].args), `{"path":"a.odin"}`)
		testing.expect_value(t, s.usage.input_tokens, i64(550))
		testing.expect_value(t, s.usage.cached_tokens, i64(400))
		testing.expect_value(t, s.usage.cache_write_tokens, i64(50))
		testing.expect_value(t, s.usage.output_tokens, i64(42))
	}

	// 5. SSE fixture: OpenAI /responses (reasoning + text + function_call + usage)
	{
		strings.builder_reset(&app.stream_think)
		strings.builder_reset(&app.stream_text)
		s := Stream_Ctx{
			app           = &app,
			api           = .Responses,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		lines := []string{
			`data: {"type":"response.reasoning_summary_text.delta","delta":"thinking..."}`,
			`data: {"type":"response.output_text.delta","delta":"Hello!"}`,
			`data: {"type":"response.output_item.done","item":{"type":"function_call","call_id":"fc_1","name":"grep","arguments":"{\"pattern\":\"foo\"}"}}`,
			`data: {"type":"response.completed","response":{"usage":{"input_tokens":300,"output_tokens":25,"total_tokens":325,"input_tokens_details":{"cached_tokens":120}}}}`,
		}
		for ln in lines {
			sse_handle_line(&s, ln)
		}
		testing.expect_value(t, strings.to_string(app.stream_think), "thinking...")
		testing.expect_value(t, strings.to_string(app.stream_text), "Hello!")
		testing.expect_value(t, len(s.calls), 1)
		testing.expect_value(t, s.calls[0].id, "fc_1")
		testing.expect_value(t, s.calls[0].name, "grep")
		testing.expect_value(t, strings.to_string(s.calls[0].args), `{"pattern":"foo"}`)
		testing.expect_value(t, s.usage.input_tokens, i64(300))
		testing.expect_value(t, s.usage.cached_tokens, i64(120))
		testing.expect_value(t, s.usage.output_tokens, i64(25))
	}

	// 6. SSE fixture: /chat/completions (chunked tool_calls + usage)
	{
		strings.builder_reset(&app.stream_think)
		strings.builder_reset(&app.stream_text)
		s := Stream_Ctx{
			app           = &app,
			api           = .Chat,
			silent        = true,
			calls         = make([dynamic]Pending_Call_Buf, 0, 2, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}
		lines := []string{
			`data: {"choices":[{"delta":{"reasoning_content":"plan","reasoning_opaque":"opaque_sig_1","content":"Ok"}}]}`,
			`data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_1","function":{"name":"list_dir","arguments":"{\"path\":"}}]}}]}`,
			`data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\".\"}"}}]}}]}`,
			`data: {"choices":[],"usage":{"prompt_tokens":200,"completion_tokens":15,"total_tokens":215,"prompt_tokens_details":{"cached_tokens":80}}}`,
			`data: [DONE]`,
		}
		for ln in lines {
			sse_handle_line(&s, ln)
		}
		testing.expect_value(t, strings.to_string(app.stream_think), "plan")
		testing.expect_value(t, strings.to_string(s.sig_buf), "opaque_sig_1")
		testing.expect_value(t, strings.to_string(app.stream_text), "Ok")
		testing.expect_value(t, s.calls[0].id, "tc_1")
		testing.expect_value(t, s.calls[0].name, "list_dir")
		testing.expect_value(t, strings.to_string(s.calls[0].args), `{"path":"."}`)
		testing.expect_value(t, s.usage.input_tokens, i64(200))
		testing.expect_value(t, s.usage.cached_tokens, i64(80))
		testing.expect_value(t, s.usage.output_tokens, i64(15))
	}
}

@(test)
test_anthropic_invalid_tool_input_and_consecutive_users :: proc(t: ^testing.T) {
	app: App
	app.model = "claude-sonnet-4"
	app.thinking_level = ""
	app.system_prompt = "Be brief."
	app.tools = default_tools()
	app.turns = make([dynamic]Turn, 0, 4, context.temp_allocator)
	append(&app.turns, Turn{role = .User, text = "first"})
	append(&app.turns, Turn{role = .User, text = "second"})
	append(&app.turns, Turn{
		role       = .Assistant,
		tool_calls = []Tool_Call{{id = "call_bad", name = "read", arguments = `{"path": truncated`}},
	})
	append(&app.turns, Turn{role = .Tool_Result, call_id = "call_bad", tool_name = "read", text = "err", is_error = true})

	_, body := build_request_json(&app, .Messages)
	parsed, perr := json.parse_string(body, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "malformed tool input should fall back to {} and produce valid JSON")
	testing.expect(t, strings.contains(body, `"input":{}`), body)
	// Consecutive user turns should be merged into a single user message.
	root_obj := parsed.(json.Object)
	msgs := root_obj["messages"].(json.Array)
	testing.expect_value(t, len(msgs), 3) // merged user, assistant, tool_result
}

@(test)
test_cancel_emits_synthetic_tool_results_and_parallel_reads :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_par_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	f1, _ := filepath.join({tmp_dir, "a.txt"}, context.temp_allocator)
	f2, _ := filepath.join({tmp_dir, "b.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f1, transmute([]byte)string("alpha\n"))
	_ = os.write_entire_file(f2, transmute([]byte)string("beta\n"))

	app: App
	app.tools = default_tools()
	app.turns = make([dynamic]Turn, 0, 8, context.temp_allocator)

	Read_Args :: struct {
		path: string `json:"path"`,
	}
	calls := []Tool_Call{
		{id = "c1", name = "read", arguments = to_json(Read_Args{path = f1})},
		{id = "c2", name = "read", arguments = to_json(Read_Args{path = f2})},
	}
	cancelled := execute_turn_tool_calls(&app, calls, context.temp_allocator)
	testing.expect(t, !cancelled)
	testing.expect_value(t, len(app.turns), 2)
	testing.expect_value(t, app.turns[0].call_id, "c1")
	testing.expect(t, strings.contains(app.turns[0].text, "1: alpha"), app.turns[0].text)
	testing.expect_value(t, app.turns[1].call_id, "c2")
	testing.expect(t, strings.contains(app.turns[1].text, "1: beta"), app.turns[1].text)

	// Cancellation before execution must still emit synthetic Tool_Result entries for all calls.
	clear(&app.turns)
	app.cancel = true
	cancelled = execute_turn_tool_calls(&app, calls, context.temp_allocator)
	testing.expect(t, cancelled)
	testing.expect_value(t, len(app.turns), 2)
	testing.expect(t, app.turns[0].is_error && strings.contains(app.turns[0].text, "cancelled"))
	testing.expect(t, app.turns[1].is_error && strings.contains(app.turns[1].text, "cancelled"))
}

@(test)
test_gitignore_and_edit_diagnostics_and_history_persistence :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_gi_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	dist_dir, _ := filepath.join({tmp_dir, "dist"}, context.temp_allocator)
	_ = os.make_directory_all(dist_dir)
	gi_path, _ := filepath.join({tmp_dir, ".gitignore"}, context.temp_allocator)
	kept_path, _ := filepath.join({tmp_dir, "keep.odin"}, context.temp_allocator)
	ign_log, _ := filepath.join({tmp_dir, "debug.log"}, context.temp_allocator)
	ign_dist, _ := filepath.join({dist_dir, "bundle.js"}, context.temp_allocator)

	_ = os.write_entire_file(gi_path, transmute([]byte)string("*.log\ndist/\n"))
	_ = os.write_entire_file(kept_path, transmute([]byte)string("package demo\n\tfmt.println(\"hi\")\n"))
	_ = os.write_entire_file(ign_log, transmute([]byte)string("needle in log\n"))
	_ = os.write_entire_file(ign_dist, transmute([]byte)string("needle in dist\n"))

	tools := default_tools()
	Find_Args :: struct {
		path: string `json:"path"`,
	}
	fout, ferr := dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Args{path = tmp_dir})}, context.temp_allocator)
	testing.expect(t, !ferr, fout)
	testing.expect(t, strings.contains(fout, "keep.odin"), fout)
	testing.expect(t, !strings.contains(fout, "debug.log"), fout)
	testing.expect(t, !strings.contains(fout, "bundle.js"), fout)

	Grep_Args :: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern"`,
	}
	gout, gerr := dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = tmp_dir, pattern = "needle"})}, context.temp_allocator)
	testing.expect(t, !gerr, gout)
	testing.expect_value(t, gout, "(no matches)")

	// Edit diagnostics hint on whitespace mismatch + unified diff on success
	Edit_Args :: struct {
		path:     string `json:"path"`,
		old_text: string `json:"old_text"`,
		new_text: string `json:"new_text"`,
	}
	eout, eerr := dispatch_tool(
		tools,
		Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = kept_path, old_text = "    fmt.println(\"hi\")", new_text = "x"})},
		context.temp_allocator,
	)
	testing.expect(t, eerr)
	testing.expect(t, strings.contains(eout, "closest match at line 2"), eout)

	eout, eerr = dispatch_tool(
		tools,
		Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = kept_path, old_text = "\tfmt.println(\"hi\")", new_text = "\tfmt.println(\"bye\")"})},
		context.temp_allocator,
	)
	testing.expect(t, !eerr, eout)
	testing.expect(t, strings.contains(eout, "@@ -2,1 +2,1 @@"), eout)
	testing.expect(t, strings.contains(eout, "-\tfmt.println(\"hi\")"), eout)
	testing.expect(t, strings.contains(eout, "+\tfmt.println(\"bye\")"), eout)

	// Persistent history round-trip + atomic write
	hpath, _ := filepath.join({tmp_dir, "history"}, context.temp_allocator)
	ed1 := Line_Editor{history = make([dynamic]string, 0, 8, context.allocator)}
	defer line_editor_destroy(&ed1)
	line_editor_push_history(&ed1, "first command")
	line_editor_push_history(&ed1, "line1\nline2")
	line_editor_save_history_to(&ed1, hpath)

	ed2 := Line_Editor{history = make([dynamic]string, 0, 8, context.allocator)}
	defer line_editor_destroy(&ed2)
	line_editor_load_history_from(&ed2, hpath)
	testing.expect_value(t, len(ed2.history), 2)
	testing.expect_value(t, ed2.history[0], "first command")
	testing.expect_value(t, ed2.history[1], "line1\nline2")

	// Markdown line formatting
	in_code := false
	code_lang := ""
	defer if len(code_lang) > 0 { delete(code_lang, context.allocator) }
	h1_md := ui_format_markdown_line("# Title", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(h1_md, ANSI_BOLD) && strings.contains(h1_md, ANSI_MAGENTA))
	h_md := ui_format_markdown_line("## Heading", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(h_md, ANSI_BOLD) && strings.contains(h_md, ANSI_CYAN) && strings.contains(h_md, "## Heading"))
	inline_md := ui_format_markdown_line("Use `code`, **bold**, *em*, ~~old~~, and [link](https://odin-lang.org)", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(inline_md, ANSI_CYAN) && strings.contains(inline_md, ANSI_BG_CODE))
	testing.expect(t, strings.contains(inline_md, ANSI_BOLD) && strings.contains(inline_md, ANSI_ITALIC))
	testing.expect(t, strings.contains(inline_md, ANSI_STRIKE) && strings.contains(inline_md, ANSI_UNDERLINE))
	list_md := ui_format_markdown_line("- [x] done item", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(list_md, ANSI_GREEN) && strings.contains(list_md, "☑"))
	quote_md := ui_format_markdown_line("> quoted text", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(quote_md, ANSI_BLUE) && strings.contains(quote_md, "│"))
	_ = ui_format_markdown_line("```odin", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, in_code)
	testing.expect_value(t, code_lang, "odin")
	code_md := ui_format_markdown_line("proc main() { x := 42 // note", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(code_md, ANSI_FG_GRAY))
	testing.expect(t, strings.contains(code_md, ANSI_PURPLE)) // keyword: proc
	testing.expect(t, strings.contains(code_md, ANSI_SKY))    // call: main(
	testing.expect(t, strings.contains(code_md, ANSI_ORANGE)) // number: 42
	testing.expect(t, strings.contains(code_md, ANSI_DIM))    // comment: // note
	_ = ui_format_markdown_line("```", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, !in_code)
	testing.expect_value(t, code_lang, "")

	// Diff block highlighting
	_ = ui_format_markdown_line("```diff", &in_code, context.temp_allocator, &code_lang)
	diff_add := ui_format_markdown_line("+added line", &in_code, context.temp_allocator, &code_lang)
	diff_del := ui_format_markdown_line("-removed line", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(diff_add, ANSI_GREEN))
	testing.expect(t, strings.contains(diff_del, ANSI_RED))
	_ = ui_format_markdown_line("```", &in_code, context.temp_allocator, &code_lang)
}

@(test)
test_markdown_table_formatting :: proc(t: ^testing.T) {
	rows := []string{
		"| Name | Status | Count |",
		"|:-----|:------:|------:|",
		"| **alpha** | `ok` | 42 |",
		"| beta\\|2 | ✅ done | 7 |",
	}
	tbl := ui_format_markdown_table(rows, max_width = 80, allocator = context.temp_allocator)
	lines := strings.split_lines(tbl, context.temp_allocator)
	testing.expect(t, len(lines) == 6, fmt.tprintf("expected 6 lines, got %d", len(lines)))
	testing.expect(t, strings.contains(lines[0], "╭") && strings.contains(lines[0], "╮"))
	testing.expect(t, strings.contains(lines[2], "├") && strings.contains(lines[2], "┼") && strings.contains(lines[2], "┤"))
	testing.expect(t, strings.contains(lines[5], "╰") && strings.contains(lines[5], "╯"))
	testing.expect(t, strings.contains(lines[4], "beta|2"))

	// Every row in the rendered table must have identical visible display width.
	expected_w := visible_display_width(lines[0])
	for line, li in lines {
		testing.expect_value(t, visible_display_width(line), expected_w)
		_ = li
	}

	// Narrow terminal width triggers clean multi-line cell wrapping without breaking borders.
	wide_rows := []string{
		"| Feature | Description |",
		"|---------|-------------|",
		"| Wrapping | Long descriptions should wrap cleanly inside their own column |",
	}
	wrapped_tbl := ui_format_markdown_table(wide_rows, max_width = 40, allocator = context.temp_allocator)
	wlines := strings.split_lines(wrapped_tbl, context.temp_allocator)
	testing.expect(t, len(wlines) > 5, "expected wrapped table to span multiple body lines")
	w_expected := visible_display_width(wlines[0])
	testing.expect(t, w_expected <= 40, fmt.tprintf("expected table width <= 40, got %d", w_expected))
	for wl in wlines {
		testing.expect_value(t, visible_display_width(wl), w_expected)
	}
}

@(test)
test_subagent_modes_parallel_safety_and_guards :: proc(t: ^testing.T) {
	// Mode parsing
	m1, ok1 := parse_subagent_mode("")
	testing.expect(t, ok1 && m1 == .Explore)
	m2, ok2 := parse_subagent_mode("explore")
	testing.expect(t, ok2 && m2 == .Explore)
	m3, ok3 := parse_subagent_mode("worker")
	testing.expect(t, ok3 && m3 == .Worker)
	_, ok4 := parse_subagent_mode("invalid_mode")
	testing.expect(t, !ok4)

	// Parallel safety classification: explore & worktree-worker subagents are parallel-safe; shared-cwd worker subagents are sequential
	testing.expect(t, subagent_call_is_parallel_safe(Tool_Call{name = "subagent", arguments = `{"prompt":"check ui.odin"}`}))
	testing.expect(t, subagent_call_is_parallel_safe(Tool_Call{name = "subagent", arguments = `{"prompt":"check ui.odin","mode":"explore"}`}))
	testing.expect(t, !subagent_call_is_parallel_safe(Tool_Call{name = "subagent", arguments = `{"prompt":"edit ui.odin","mode":"worker"}`}))
	testing.expect(t, subagent_call_is_parallel_safe(Tool_Call{name = "subagent", arguments = `{"prompt":"edit ui.odin","mode":"worker","worktree":true}`}))
	testing.expect(t, !subagent_call_is_parallel_safe(Tool_Call{name = "subagents", arguments = `{"tasks":[]}`}))

	// Sub-agent tool sets must never include recursive subagent/subagents tools
	for tool in subagent_explore_tools() {
		testing.expect(t, tool.name != "subagent" && tool.name != "subagents" && tool.name != "write" && tool.name != "edit" && tool.name != "bash")
	}
	for tool in subagent_worker_tools() {
		testing.expect(t, tool.name != "subagent" && tool.name != "subagents")
	}

	// Guards: missing parent, recursion depth limit, empty prompt, invalid mode, empty batch
	tools := default_tools()
	out, is_err := dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"hi"}`}, context.temp_allocator, nil)
	testing.expect(t, is_err && strings.contains(out, "parent session"), out)

	app: App
	app.subagent_depth = SUBAGENT_MAX_DEPTH
	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"hi"}`}, context.temp_allocator, &app)
	testing.expect(t, is_err && strings.contains(out, "recursion limit"), out)

	app.subagent_depth = 0
	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"   "}`}, context.temp_allocator, &app)
	testing.expect(t, is_err && strings.contains(out, "non-empty prompt"), out)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"hi","mode":"bogus"}`}, context.temp_allocator, &app)
	testing.expect(t, is_err && strings.contains(out, "invalid subagent mode"), out)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagents", arguments = `{"tasks":[]}`}, context.temp_allocator, &app)
	testing.expect(t, is_err && strings.contains(out, "non-empty tasks"), out)

	// Usage propagation from child to parent preserves parent.stats.context_tokens
	parent: App
	parent.stats.context_tokens = 1234
	child: App
	child.parent_app = &parent
	app_record_turn_usage(&child, Turn_Usage{input_tokens = 200, output_tokens = 50, cached_tokens = 100})
	testing.expect_value(t, parent.total_tokens, i64(250))
	testing.expect_value(t, parent.stats.total_input_tokens, i64(200))
	testing.expect_value(t, parent.stats.total_output_tokens, i64(50))
	testing.expect_value(t, parent.stats.total_cached_tokens, i64(100))
	testing.expect_value(t, parent.stats.context_tokens, i64(1234))
}

@(test)
test_tier2_tools_steering_subagent_cli_and_sessions :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_t2_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()

	// 1. read(hashline=true) + edit(hashline) + stale-anchor rejection + replace_all
	fpath, _ := filepath.join({tmp_dir, "sample.txt"}, context.temp_allocator)
	_ = os.write_entire_file(fpath, transmute([]byte)string("foo one\nbar two\nfoo three\nbar four\n"))

	Read_HL_Args :: struct {
		path:     string `json:"path"`,
		hashline: bool   `json:"hashline"`,
	}
	rout, rerr := dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_HL_Args{path = fpath, hashline = true})}, context.temp_allocator)
	testing.expect(t, !rerr, rout)
	h2 := line_content_hash("bar two", context.temp_allocator)
	h3 := line_content_hash("foo three", context.temp_allocator)
	expected_l2 := strings.concatenate({"2:", h2, "|bar two"}, context.temp_allocator)
	testing.expect(t, strings.contains(rout, expected_l2), rout)

	// Stale hash must be rejected
	Edit_HL_Args :: struct {
		path:        string `json:"path"`,
		old_text:    string `json:"old_text,omitempty"`,
		new_text:    string `json:"new_text"`,
		replace_all: bool   `json:"replace_all,omitempty"`,
		start_line:  int    `json:"start_line,omitempty"`,
		start_hash:  string `json:"start_hash,omitempty"`,
		end_line:    int    `json:"end_line,omitempty"`,
		end_hash:    string `json:"end_hash,omitempty"`,
	}
	bad_out, bad_err := dispatch_tool(
		tools,
		Tool_Call{name = "edit", arguments = to_json(Edit_HL_Args{path = fpath, start_line = 2, start_hash = "000", new_text = "x"})},
		context.temp_allocator,
	)
	testing.expect(t, bad_err && strings.contains(bad_out, "stale anchor"), bad_out)

	// Valid hashline multi-line range replacement
	hl_out, hl_err := dispatch_tool(
		tools,
		Tool_Call{
			name      = "edit",
			arguments = to_json(Edit_HL_Args{path = fpath, start_line = 2, start_hash = h2, end_line = 3, end_hash = h3, new_text = "baz middle"}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !hl_err, hl_out)
	testing.expect(t, strings.contains(hl_out, "hashline"), hl_out)

	// replace_all across multiple matches
	_ = os.write_entire_file(fpath, transmute([]byte)string("alpha x\nalpha y\nalpha z\n"))
	ra_out, ra_err := dispatch_tool(
		tools,
		Tool_Call{name = "edit", arguments = to_json(Edit_HL_Args{path = fpath, old_text = "alpha", new_text = "omega", replace_all = true})},
		context.temp_allocator,
	)
	testing.expect(t, !ra_err, ra_out)
	testing.expect(t, strings.contains(ra_out, "3 replacements"), ra_out)
	data_after, _ := os.read_entire_file(fpath, context.temp_allocator)
	testing.expect_value(t, string(data_after), "omega x\nomega y\nomega z\n")

	// 2. grep context lines & files_only
	gfile, _ := filepath.join({tmp_dir, "ctx.txt"}, context.temp_allocator)
	_ = os.write_entire_file(gfile, transmute([]byte)string("l1\nl2\nNEEDLE\nl4\nl5\n"))
	Grep_Ctx_Args :: struct {
		path:       string `json:"path"`,
		pattern:    string `json:"pattern"`,
		context_n:  int    `json:"context,omitempty"`,
		files_only: bool   `json:"files_only,omitempty"`,
	}
	gout, gerr := dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Ctx_Args{path = tmp_dir, pattern = "NEEDLE", context_n = 1})},
		context.temp_allocator,
	)
	testing.expect(t, !gerr, gout)
	testing.expect(t, strings.contains(gout, "## ctx.txt"), gout)
	testing.expect(t, strings.contains(gout, "2-l2"), gout)
	testing.expect(t, strings.contains(gout, "3:NEEDLE"), gout)
	testing.expect(t, strings.contains(gout, "4-l4"), gout)
	fout, ferr := dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Ctx_Args{path = tmp_dir, pattern = "NEEDLE", files_only = true})},
		context.temp_allocator,
	)
	testing.expect(t, !ferr, fout)
	testing.expect_value(t, fout, "ctx.txt")

	// 3. bash cwd support
	sub_dir, _ := filepath.join({tmp_dir, "sub"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)
	Bash_Args :: struct {
		command: string `json:"command"`,
		cwd:     string `json:"cwd"`,
	}
	bout, berr := dispatch_tool(
		tools,
		Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "pwd", cwd = sub_dir})},
		context.temp_allocator,
	)
	testing.expect(t, !berr, bout)
	testing.expect(t, strings.contains(bout, "sub"), bout)

	// 4. Mid-turn steering drain (drains normal queued msgs, leaves slash commands for REPL)
	s_app: App
	s_app.turns = make([dynamic]Turn, 0, 8, context.temp_allocator)
	s_app.queued_messages = make([dynamic]string, 0, 4, context.allocator)
	defer {
		app_clear_queued_messages(&s_app)
		delete(s_app.queued_messages)
	}
	_ = app_enqueue_message(&s_app, "focus on tests first")
	_ = app_enqueue_message(&s_app, "skip formatting")
	_ = app_enqueue_message(&s_app, "/settings")
	steered := drain_steering_messages(&s_app, context.temp_allocator)
	testing.expect(t, steered)
	testing.expect_value(t, len(s_app.turns), 1)
	testing.expect(t, strings.contains(s_app.turns[0].text, "focus on tests first"))
	testing.expect(t, strings.contains(s_app.turns[0].text, "skip formatting"))
	testing.expect_value(t, app_queued_count(&s_app), 1) // "/settings" preserved

	// 5. /subagent and /parallel slash command argument parsing
	spec, serr := parse_subagent_slash_args("--worker --worktree --model gpt-4.1 --max-turns 8 fix bug", context.temp_allocator)
	testing.expect_value(t, serr, "")
	testing.expect_value(t, spec.mode, "worker")
	testing.expect(t, spec.worktree)
	testing.expect_value(t, spec.model, "gpt-4.1")
	testing.expect_value(t, spec.max_turns, 8)
	testing.expect_value(t, spec.prompt, "fix bug")

	batch, perr := parse_parallel_slash_args("--model gemini-4-hydrogen inspect auth ;; inspect ui ;; inspect tools", context.temp_allocator)
	testing.expect_value(t, perr, "")
	testing.expect_value(t, len(batch.tasks), 3)
	testing.expect_value(t, batch.tasks[0].model, "gemini-4-hydrogen")
	testing.expect_value(t, batch.tasks[1].prompt, "inspect ui")

	// 6. Session rewind + Markdown/HTML export
	r_app: App
	r_app.session_id = "test_sess"
	r_app.model = "test-model"
	r_app.cwd = tmp_dir
	r_app.turns = make([dynamic]Turn, 0, 8, context.temp_allocator)
	append(&r_app.turns, Turn{role = .User, text = "first question"})
	append(&r_app.turns, Turn{role = .Assistant, text = "first answer"})
	append(&r_app.turns, Turn{role = .User, text = "second question"})
	append(&r_app.turns, Turn{role = .Assistant, text = "second answer"})
	rem, rw_err := session_rewind_to_user_turn(&r_app, 1)
	testing.expect_value(t, rw_err, "")
	testing.expect_value(t, rem, 2)
	testing.expect_value(t, len(r_app.turns), 2)

	md_path, _ := filepath.join({tmp_dir, "out.md"}, context.temp_allocator)
	html_path, _ := filepath.join({tmp_dir, "out.html"}, context.temp_allocator)
	_, e1 := session_export_file(&r_app, md_path)
	_, e2 := session_export_file(&r_app, html_path)
	testing.expect_value(t, e1, "")
	testing.expect_value(t, e2, "")
	md_bytes, _ := os.read_entire_file(md_path, context.temp_allocator)
	html_bytes, _ := os.read_entire_file(html_path, context.temp_allocator)
	testing.expect(t, strings.contains(string(md_bytes), "first question"))
	testing.expect(t, strings.contains(string(html_bytes), "<!DOCTYPE html>"))

	// 7. Project-local .mimir/settings.json override (isolated via settings_apply_file to avoid touching user global settings)
	proj_cfg_dir, _ := filepath.join({tmp_dir, ".mimir"}, context.temp_allocator)
	_ = os.make_directory_all(proj_cfg_dir)
	proj_cfg_file, _ := filepath.join({proj_cfg_dir, "settings.json"}, context.temp_allocator)
	_ = os.write_entire_file(proj_cfg_file, transmute([]byte)string(`{"model":"proj-custom-model","max_turns":12}`))
	p_app: App
	p_app.cwd = tmp_dir
	p_app.model = "global-model"
	p_app.max_turns = 0
	proj_path, proj_ok := project_settings_file_path(p_app.cwd, context.temp_allocator)
	testing.expect(t, proj_ok && os.exists(proj_path))
	applied := settings_apply_file(&p_app, proj_path, is_override = true)
	testing.expect(t, applied)
	testing.expect_value(t, p_app.model, "proj-custom-model")
	testing.expect_value(t, p_app.max_turns, 12)
	delete(p_app.model)
}

@(test)
test_compact_read_and_grep_features :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_compact_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	sub_dir, _ := filepath.join({tmp_dir, "sub"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)

	// Create a 350-line file to verify default read cap (300 lines) + inline comma/tail/raw selectors.
	big_path, _ := filepath.join({tmp_dir, "big.txt"}, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	for i := 1; i <= 350; i += 1 {
		fmt.sbprintf(&sb, "line %d content\n", i)
	}
	_ = os.write_entire_file(big_path, transmute([]byte)strings.to_string(sb))

	// Create two files with 15 matching lines each to test per-file cap and ';'-separated paths.
	m1, _ := filepath.join({tmp_dir, "m1.txt"}, context.temp_allocator)
	m2, _ := filepath.join({sub_dir, "m2.txt"}, context.temp_allocator)
	mb1 := strings.builder_make(context.temp_allocator)
	mb2 := strings.builder_make(context.temp_allocator)
	for i := 1; i <= 15; i += 1 {
		fmt.sbprintf(&mb1, "alpha_hit_%d\n", i)
		fmt.sbprintf(&mb2, "beta_hit_%d\n", i)
	}
	_ = os.write_entire_file(m1, transmute([]byte)strings.to_string(mb1))
	_ = os.write_entire_file(m2, transmute([]byte)strings.to_string(mb2))

	tools := default_tools()
	Path_Args :: struct {
		path: string `json:"path"`,
	}

	// 1. Unbounded read defaults to DEFAULT_READ_LINES (300)
	out, is_err := dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = big_path})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "300: line 300 content"), out)
	testing.expect(t, !strings.contains(out, "301: line 301 content"), out)
	testing.expect(t, strings.contains(out, "[showing lines 1-300 of 350; use :301- to continue]"), out)

	// 2. Single non-raw range adds 1 line before and 3 after (:50-52 => 49-55)
	single_path := fmt.tprintf("%s:50-52", big_path)
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = single_path})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "49: line 49 content"), out)
	testing.expect(t, strings.contains(out, "55: line 55 content"), out)
	testing.expect(t, !strings.contains(out, "56: line 56 content"), out)

	// 3. :raw range stays exact with no line prefixes
	raw_path := fmt.tprintf("%s:50-51:raw", big_path)
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = raw_path})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "line 50 content\nline 51 content\n")

	// 4. Inline comma ranges: "big.txt:2-3,349-350"
	range_path := fmt.tprintf("%s:2-3,349-350", big_path)
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = range_path})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2: line 2 content"), out)
	testing.expect(t, strings.contains(out, "...\n349: line 349 content"), out)
	testing.expect(t, strings.contains(out, "350: line 350 content"), out)

	// 5. Inline tail selector: "big.txt:-2"
	tail_path := fmt.tprintf("%s:-2", big_path)
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = tail_path})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "349: line 349 content"), out)
	testing.expect(t, strings.contains(out, "350: line 350 content"), out)
	testing.expect(t, !strings.contains(out, "348: line 348 content"), out)

	// 6. Directory read returns 2-level tree
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Path_Args{path = tmp_dir})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "sub/\n  m2.txt"), out)
	testing.expect(t, strings.contains(out, "big.txt"), out)

	// 7. Grep default regex alternation + ';'-separated paths + per-file cap (10/file) + trailer notice
	Grep_Multi_Args :: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern"`,
	}
	multi_path := fmt.tprintf("%s;%s", m1, m2)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Multi_Args{path = multi_path, pattern = "alpha_hit|beta_hit"})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "10:alpha_hit_10"), out)
	testing.expect(t, !strings.contains(out, "11:alpha_hit_11"), out)
	testing.expect(t, strings.contains(out, "10:beta_hit_10"), out)
	testing.expect(t, !strings.contains(out, "11:beta_hit_11"), out)
	testing.expect(t, strings.contains(out, "More than 10 matches in"), out)

	// 8. Single-file grep allows >10 matches (up to 50)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Multi_Args{path = m1, pattern = "alpha_hit"})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "15:alpha_hit_15"), out)

	// 9. Grep file:N-M range selector
	ranged_grep_path := fmt.tprintf("%s:12-14", m1)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = to_json(Grep_Multi_Args{path = ranged_grep_path, pattern = "alpha_hit"})},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "12:alpha_hit_12"), out)
	testing.expect(t, strings.contains(out, "14:alpha_hit_14"), out)
	testing.expect(t, !strings.contains(out, "11:alpha_hit_11"), out)
	testing.expect(t, !strings.contains(out, "15:alpha_hit_15"), out)
}

@(test)
test_format_duration :: proc(t: ^testing.T) {
	testing.expect_value(t, format_duration_short(0), "0ms")
	testing.expect_value(t, format_duration_short(-5 * time.Millisecond), "0ms")
	testing.expect_value(t, format_duration_short(420 * time.Millisecond), "420ms")
	testing.expect_value(t, format_duration_short(2450 * time.Millisecond), "2.5s")
	testing.expect_value(t, format_duration_short(65 * time.Second), "1m 05s")
	testing.expect_value(t, format_duration_short(3665 * time.Second), "1h 01m 05s")

	testing.expect_value(t, format_elapsed_live(0), "0.0s")
	testing.expect_value(t, format_elapsed_live(420 * time.Millisecond), "0.4s")
	testing.expect_value(t, format_elapsed_live(12300 * time.Millisecond), "12.3s")
	testing.expect_value(t, format_elapsed_live(65 * time.Second), "1m 05s")
}

@(test)
test_themes :: proc(t: ^testing.T) {
	expected_names := [?]string{
		"default",
		"deepwhite",
		"nvluna",
		"rose-pine",
		"rose-pine-main",
		"rose-pine-moon",
		"rose-pine-dawn",
		"catppuccin",
		"catppuccin-mocha",
		"catppuccin-macchiato",
		"catppuccin-frappe",
		"catppuccin-latte",
		"kanagawa",
		"kanagawa-wave",
		"kanagawa-dragon",
		"kanagawa-lotus",
		"vesper",
		"everforest",
		"github_dark",
		"github_dark_default",
		"github_dark_dimmed",
		"github_dark_high_contrast",
		"github_dark_colorblind",
		"github_dark_tritanopia",
		"github_light",
		"github_light_default",
		"github_light_high_contrast",
		"github_light_colorblind",
		"github_light_tritanopia",
		"tokyonight",
		"tokyonight-night",
		"tokyonight-storm",
		"tokyonight-moon",
		"tokyonight-day",
	}
	testing.expect_value(t, len(THEMES), len(expected_names))
	for name in expected_names {
		tp, ok := theme_find(name)
		testing.expect(t, ok, name)
		testing.expect_value(t, tp.name, name)
		if name != "default" {
			testing.expect(t, len(tp.cyan) == 7 && tp.cyan[0] == '#', name)
			testing.expect(t, len(tp.bg_dark) == 7 && tp.bg_dark[0] == '#', name)
			testing.expect(t, len(tp.fg_gray) == 7 && tp.fg_gray[0] == '#', name)
		}
	}

	// Case-insensitive lookup and unknown theme rejection
	tp_ci, ok_ci := theme_find("TOKYONIGHT-NIGHT")
	testing.expect(t, ok_ci && tp_ci.name == "tokyonight-night")
	_, ok_bad := theme_find("nonexistent-theme")
	testing.expect(t, !ok_bad)

	// Command & slash command parsing
	cmd, cok := parse_command("theme")
	testing.expect(t, cok && cmd == .Theme)
	cmd2, cok2 := parse_command("themes")
	testing.expect(t, cok2 && cmd2 == .Theme)
	testing.expect_value(t, parse_slash_command("/theme"), Slash_Command.Theme)
	testing.expect_value(t, parse_slash_command("/themes"), Slash_Command.Theme)
}

@(test)
test_grep_edge_cases :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_grep_edge_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(tmp_dir)

	sub_dir, _ := filepath.join({tmp_dir, "excluded_dir"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)
	keep_dir, _ := filepath.join({tmp_dir, "kept_dir"}, context.temp_allocator)
	_ = os.make_directory_all(keep_dir)

	f_main, _ := filepath.join({tmp_dir, "sample.txt"}, context.temp_allocator)
	_ = os.write_entire_file(
		f_main,
		transmute([]byte)string(
			"line1\n" +
			"line2 [lit]\n" +
			"line3\n" +
			"line4\n" +
			"line5\n" +
			"line6\n" +
			"line7 [lit]\n" +
			"line8\n" +
			"line9\n",
		),
	)
	f_excl, _ := filepath.join({sub_dir, "hidden.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f_excl, transmute([]byte)string("needle_in_excluded\n"))
	f_kept, _ := filepath.join({keep_dir, "visible.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f_kept, transmute([]byte)string("needle_in_kept\n"))

	tools := default_tools()

	// 1. Explicit regex=false (literal) and regex=true (valid + invalid error)
	out, is_err := dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"[lit]","regex":false}}`, f_main)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2:line2 [lit]"), out)
	testing.expect(t, strings.contains(out, "7:line7 [lit]"), out)

	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"line[27]","regex":true}}`, f_main)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2:line2 [lit]"), out)
	testing.expect(t, strings.contains(out, "7:line7 [lit]"), out)

	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"[unclosed","regex":true}}`, f_main)},
		context.temp_allocator,
	)
	testing.expect(t, is_err, out)
	testing.expect(t, strings.contains(out, "invalid regex"), out)

	// 2. Relative root "." returns relative display paths (not full absolute paths)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = `{"path":".","glob":"tools.odin","pattern":"tool_grep :: proc"}`},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.has_prefix(out, "## tools.odin\n"), out)

	// 3. context + limit counts matching lines (not context lines) and keeps full trailing context
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"[lit]","literal":true,"context":2,"limit":1}}`, f_main)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "1-line1"), out)
	testing.expect(t, strings.contains(out, "2:line2 [lit]"), out)
	testing.expect(t, strings.contains(out, "3-line3"), out)
	testing.expect(t, strings.contains(out, "4-line4"), out)
	testing.expect(t, !strings.contains(out, "5-line5"), out)
	testing.expect(t, !strings.contains(out, "7:line7"), out)
	testing.expect(t, strings.contains(out, "truncated at 1 matches"), out)

	// 4. Multiple line ranges on the same file (semicolon-separated and comma-separated)
	semi_path := fmt.tprintf("%s:1-3;%s:6-8", f_main, f_main)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"[lit]","literal":true}}`, semi_path)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2:line2 [lit]"), out)
	testing.expect(t, strings.contains(out, "7:line7 [lit]"), out)

	comma_path := fmt.tprintf("%s:1-3,6-8", f_main)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"[lit]","literal":true}}`, comma_path)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2:line2 [lit]"), out)
	testing.expect(t, strings.contains(out, "7:line7 [lit]"), out)

	// 5. skip >= total_files returns a clear message instead of empty string
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"needle","skip":99}}`, tmp_dir)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "skip=99 exceeds total"), out)

	// 6. Directory !glob exclusions prune matching directories
	excl_path := fmt.tprintf("%s;!excluded_dir", tmp_dir)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"needle"}}`, excl_path)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "kept_dir/visible.txt"), out)
	testing.expect(t, !strings.contains(out, "excluded_dir"), out)

	excl_slash_path := fmt.tprintf("%s;!excluded_dir/", tmp_dir)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"needle"}}`, excl_slash_path)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "kept_dir/visible.txt"), out)
	testing.expect(t, !strings.contains(out, "excluded_dir"), out)

	// 7. UTF-8 safe preview truncation
	f_utf8, _ := filepath.join({tmp_dir, "utf8.txt"}, context.temp_allocator)
	long_line := fmt.tprintf("%s\u00e9\u00e9\u00e9\n", strings.repeat("a", MAX_GREP_LINE_LENGTH - 1, context.temp_allocator))
	_ = os.write_entire_file(f_utf8, transmute([]byte)long_line)
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "grep", arguments = fmt.tprintf(`{{"path":%q,"pattern":"aaa"}}`, f_utf8)},
		context.temp_allocator,
	)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "..."), out)
	testing.expect(t, utf8.valid_string(out), out)
}

@(test)
test_ui_visual_helpers :: proc(t: ^testing.T) {
	// Tool summary formatting
	testing.expect_value(t, ui_format_tool_summary("read", `{"path":"ui.odin","offset":10,"limit":50}`), "ui.odin:10+50")
	testing.expect_value(t, ui_format_tool_summary("read", `{"path":"ui.odin"}`), "ui.odin")
	testing.expect_value(t, ui_format_tool_summary("edit", `{"path":"main.odin","old_text":"a","new_text":"b"}`), "main.odin")
	testing.expect_value(t, ui_format_tool_summary("grep", `{"pattern":"ui_banner","path":"ui.odin","glob":"*.odin"}`), `"ui_banner"  in ui.odin  (*.odin)`)
	testing.expect_value(t, ui_format_tool_summary("bash", `{"command":"odin test ."}`), "odin test .")
	testing.expect_value(t, ui_format_tool_summary("subagent", `{"mode":"worker","label":"refactor","worktree":true,"prompt":"do x"}`), "[worker +worktree] refactor")
	testing.expect_value(t, ui_format_tool_summary("subagents", `{"tasks":[{"prompt":"a"},{"prompt":"b"}]}`), "2 parallel task(s)")
	testing.expect_value(t, ui_format_tool_summary("custom", `not valid json`), "not valid json")

	// Context bar thresholds and fill levels
	bar0, col0 := ui_format_context_bar(0.0, 8)
	testing.expect_value(t, bar0, "▱▱▱▱▱▱▱▱")
	testing.expect_value(t, col0, ANSI_GREEN)

	bar_low, col_low := ui_format_context_bar(2.0, 8)
	testing.expect_value(t, bar_low, "▰▱▱▱▱▱▱▱")
	testing.expect_value(t, col_low, ANSI_GREEN)

	bar_mid, col_mid := ui_format_context_bar(62.5, 8)
	testing.expect_value(t, bar_mid, "▰▰▰▰▰▱▱▱")
	testing.expect_value(t, col_mid, ANSI_YELLOW)

	bar_hi, col_hi := ui_format_context_bar(95.0, 8)
	testing.expect_value(t, bar_hi, "▰▰▰▰▰▰▰▰")
	testing.expect_value(t, col_hi, ANSI_RED)

	// Braille spinner wraps cleanly
	testing.expect_value(t, ui_spinner_frame(0), UI_SPINNER_FRAMES[0])
	testing.expect_value(t, ui_spinner_frame(250 * time.Millisecond), UI_SPINNER_FRAMES[2])
	testing.expect_value(t, ui_spinner_frame(1000 * time.Millisecond), UI_SPINNER_FRAMES[0])

	// Multiline prompt layout with continuation gutter (cont_len = 2)
	ml := transmute([]byte)string("line1\nline2")
	er, _, cr, cc, _ := measure_multiline_layout(ml, len(ml), 2, 80, 2)
	testing.expect_value(t, er, 1)
	testing.expect_value(t, cr, 1)
	testing.expect_value(t, cc, 7)

	// Markdown framed code block, table separator, and OSC 8 hyperlinks
	in_code := false
	code_lang := ""
	defer if len(code_lang) > 0 { delete(code_lang, context.allocator) }
	open_fence := ui_format_markdown_line("```odin", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(open_fence, "╭─") && strings.contains(open_fence, "odin"))
	code_line := ui_format_markdown_line("x := 1", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(code_line, "│ "))
	close_fence := ui_format_markdown_line("```", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(close_fence, "╰"))

	sep_line := ui_format_markdown_line("| --- | :---: |", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(sep_line, "├") && strings.contains(sep_line, "┼") && strings.contains(sep_line, "┤"))

	link_line := ui_format_markdown_line("See [Odin](https://odin-lang.org)", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(link_line, "\x1b]8;;https://odin-lang.org\x1b\\"))

	// Theme muted color derivation & reset (pure helper avoids mutating global ANSI_* state across parallel test threads)
	muted_buf: [32]u8
	tp_dark, ok_dark := theme_find("catppuccin")
	muted_dark := theme_format_muted_into(muted_buf[:], tp_dark)
	testing.expect(t, ok_dark && strings.has_prefix(muted_dark, "\x1b[38;2;"))
	tp_light, ok_light := theme_find("catppuccin-latte")
	muted_light := theme_format_muted_into(muted_buf[:], tp_light)
	testing.expect(t, ok_light && strings.has_prefix(muted_light, "\x1b[38;2;"))
	tp_def, ok_def := theme_find("default")
	muted_def := theme_format_muted_into(muted_buf[:], tp_def)
	testing.expect(t, ok_def && muted_def == ANSI_DEFAULT_MUTED)
}

@(test)
test_tool_bugfixes :: proc(t: ^testing.T) {
	// 1. Glob '**/' must respect segment boundaries.
	testing.expect(t, !glob_match("**/foo", "barfoo"))
	testing.expect(t, !glob_match("a/**/b", "a/xb"))
	testing.expect(t, glob_match("a/**/b", "a/b"))
	testing.expect(t, glob_match("a/**/b", "a/x/b"))
	testing.expect(t, glob_match("**/foo", "foo"))
	testing.expect(t, glob_match("**/foo", "x/y/foo"))

	tmp_dir, err := os.make_directory_temp("", "mimir_bugfix_test_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()

	// 2. Empty path rejected by read, write, edit.
	_, r_err := dispatch_tool(tools, Tool_Call{name = "read", arguments = `{}`}, context.temp_allocator)
	testing.expect(t, r_err, "read should reject empty path")
	_, w_err := dispatch_tool(tools, Tool_Call{name = "write", arguments = `{"content":"x"}`}, context.temp_allocator)
	testing.expect(t, w_err, "write should reject empty path")
	_, e_err := dispatch_tool(tools, Tool_Call{name = "edit", arguments = `{"old_text":"a","new_text":"b"}`}, context.temp_allocator)
	testing.expect(t, e_err, "edit should reject empty path")

	// 3. Hashline read + edit on a line longer than DEFAULT_READ_MAX_COLUMNS, plus UTF-8 truncation safety.
	long_file, _ := filepath.join({tmp_dir, "long.txt"}, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< 300 {
		strings.write_string(&b, "éé") // 4 bytes per iteration -> 1200 bytes > DEFAULT_READ_MAX_COLUMNS (768)
	}
	strings.write_string(&b, "\nsecond line\n")
	_ = os.write_entire_file(long_file, transmute([]byte)strings.to_string(b))

	Read_Hash_Args :: struct {
		path:     string `json:"path"`,
		hashline: bool   `json:"hashline"`,
	}
	read_out, read_is_err := dispatch_tool(
		tools,
		Tool_Call{name = "read", arguments = to_json(Read_Hash_Args{path = long_file, hashline = true})},
		context.temp_allocator,
	)
	testing.expect(t, !read_is_err, read_out)
	testing.expect(t, utf8.valid_string(read_out), "truncated read output must be valid UTF-8")
	// Parse "1:<hash>|..."
	bar_idx := strings.index_byte(read_out, '|')
	colon_idx := strings.index_byte(read_out, ':')
	testing.expect(t, colon_idx > 0 && bar_idx > colon_idx, read_out)
	line1_hash := read_out[colon_idx + 1:bar_idx]

	Edit_Hash_Args :: struct {
		path:       string `json:"path"`,
		start_line: int    `json:"start_line"`,
		start_hash: string `json:"start_hash"`,
		new_text:   string `json:"new_text"`,
	}
	edit_out, edit_is_err := dispatch_tool(
		tools,
		Tool_Call{
			name      = "edit",
			arguments = to_json(Edit_Hash_Args{
				path       = long_file,
				start_line = 1,
				start_hash = line1_hash,
				new_text   = "replaced long line",
			}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !edit_is_err, edit_out)

	// 4. list_dir(recursive=true) and find_files error on missing path and regular file.
	missing_path, _ := filepath.join({tmp_dir, "does_not_exist"}, context.temp_allocator)
	List_Rec_Args :: struct {
		path:      string `json:"path"`,
		recursive: bool   `json:"recursive"`,
	}
	_, l_miss_err := dispatch_tool(tools, Tool_Call{name = "list_dir", arguments = to_json(List_Rec_Args{path = missing_path, recursive = true})}, context.temp_allocator)
	testing.expect(t, l_miss_err, "list_dir recursive should error on missing path")
	_, l_file_err := dispatch_tool(tools, Tool_Call{name = "list_dir", arguments = to_json(List_Rec_Args{path = long_file, recursive = true})}, context.temp_allocator)
	testing.expect(t, l_file_err, "list_dir recursive should error on regular file")

	Find_Path_Args :: struct {
		path: string `json:"path"`,
	}
	_, f_file_err := dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Path_Args{path = long_file})}, context.temp_allocator)
	testing.expect(t, f_file_err, "find_files should error on regular file")

	// 5. Ancestor .gitignore handling when find_files is rooted in a subdirectory.
	repo_dir, _ := filepath.join({tmp_dir, "repo"}, context.temp_allocator)
	repo_git, _ := filepath.join({repo_dir, ".git"}, context.temp_allocator)
	sub_dir, _ := filepath.join({repo_dir, "sub"}, context.temp_allocator)
	sub_build, _ := filepath.join({sub_dir, "build"}, context.temp_allocator)
	_ = os.make_directory_all(repo_git)
	_ = os.make_directory_all(sub_build)
	gi_path, _ := filepath.join({repo_dir, ".gitignore"}, context.temp_allocator)
	_ = os.write_entire_file(gi_path, transmute([]byte)string("/build\nsub/secret.txt\n"))
	keep_f, _ := filepath.join({sub_build, "keep.txt"}, context.temp_allocator)
	secret_f, _ := filepath.join({sub_dir, "secret.txt"}, context.temp_allocator)
	_ = os.write_entire_file(keep_f, transmute([]byte)string("ok\n"))
	_ = os.write_entire_file(secret_f, transmute([]byte)string("secret\n"))

	find_out, find_err := dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Path_Args{path = sub_dir})}, context.temp_allocator)
	testing.expect(t, !find_err, find_out)
	testing.expect(t, strings.contains(find_out, "build/keep.txt"), find_out)
	testing.expect(t, !strings.contains(find_out, "secret.txt"), find_out)

	// 6. grep deduplication (explicit file + directory) and !glob exclusion on explicit file.
	Grep_Fix_Args :: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern"`,
	}
	grep_dedup_out, grep_dedup_err := dispatch_tool(
		tools,
		Tool_Call{
			name      = "grep",
			arguments = to_json(Grep_Fix_Args{
				path    = fmt.tprintf("%s;%s", long_file, tmp_dir),
				pattern = "second line",
			}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !grep_dedup_err, grep_dedup_out)
	testing.expect_value(t, strings.count(grep_dedup_out, "2:second line"), 1)

	grep_excl_out, grep_excl_err := dispatch_tool(
		tools,
		Tool_Call{
			name      = "grep",
			arguments = to_json(Grep_Fix_Args{
				path    = fmt.tprintf("%s;!*.txt", long_file),
				pattern = "second line",
			}),
		},
		context.temp_allocator,
	)
	testing.expect(t, !grep_excl_err, grep_excl_out)
	testing.expect(t, !strings.contains(grep_excl_out, "second line"), grep_excl_out)
}

@(test)
test_tool_read_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_read_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	Read_Args :: struct {
		path:     string `json:"path"`,
		offset:   int    `json:"offset,omitempty"`,
		limit:    int    `json:"limit,omitempty"`,
		hashline: bool   `json:"hashline,omitempty"`,
	}

	// 10-line file for inline selector tests
	f10, _ := filepath.join({tmp_dir, "ten.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f10, transmute([]byte)string("L1\nL2\nL3\nL4\nL5\nL6\nL7\nL8\nL9\nL10\n"))

	// Single non-raw range expands by 1 before and 3 after: 5-6 -> 4-9
	out, is_err := dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fmt.tprintf("%s:5-6", f10)})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "4: L4") && strings.contains(out, "9: L9"), out)
	testing.expect(t, !strings.contains(out, "3: L3") && !strings.contains(out, "10: L10"), out)

	// :raw suppresses line numbers and context expansion
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fmt.tprintf("%s:5-6:raw", f10)})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "L5\nL6\n")

	// Comma-separated ranges
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fmt.tprintf("%s:2-2,9-10", f10)})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2: L2") && strings.contains(out, "9: L9") && strings.contains(out, "10: L10"), out)
	testing.expect(t, !strings.contains(out, "5: L5"), out)

	// Tail selector :-3
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fmt.tprintf("%s:-3", f10)})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "8: L8") && strings.contains(out, "10: L10"), out)
	testing.expect(t, !strings.contains(out, "7: L7"), out)

	// start+count selector :5+2
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fmt.tprintf("%s:5+2:raw", f10)})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "L5\nL6\n")

	// Empty file
	fempty, _ := filepath.join({tmp_dir, "empty.txt"}, context.temp_allocator)
	_ = os.write_entire_file(fempty, []byte{})
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fempty})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "[empty file:"), out)

	// Binary file rejected
	fbin, _ := filepath.join({tmp_dir, "bin.dat"}, context.temp_allocator)
	_ = os.write_entire_file(fbin, []byte{0x00, 0x01, 0x02, 0x03})
	_, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fbin})}, context.temp_allocator)
	testing.expect(t, is_err, "binary file should error")

	// Bare read caps at DEFAULT_READ_LINES (300)
	fbig, _ := filepath.join({tmp_dir, "big.txt"}, context.temp_allocator)
	bb := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 320 {
		fmt.sbprintf(&bb, "line %d\n", i)
	}
	_ = os.write_entire_file(fbig, transmute([]byte)strings.to_string(bb))
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = fbig})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "300: line 300"), out)
	testing.expect(t, !strings.contains(out, "301: line 301"), out)
	testing.expect(t, strings.contains(out, "of 320"), out)

	// Directory read returns 2-level tree and caps children at 12
	sub_dir, _ := filepath.join({tmp_dir, "many"}, context.temp_allocator)
	_ = os.make_directory_all(sub_dir)
	for i in 1 ..= 15 {
		p, _ := filepath.join({sub_dir, fmt.tprintf("f%02d.txt", i)}, context.temp_allocator)
		_ = os.write_entire_file(p, transmute([]byte)string("x\n"))
	}
	out, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = to_json(Read_Args{path = tmp_dir})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "many/"), out)
	testing.expect(t, strings.contains(out, "f01.txt"), out)
	testing.expect(t, strings.contains(out, "... (3 more)"), out)

	// Invalid JSON
	_, is_err = dispatch_tool(tools, Tool_Call{name = "read", arguments = "{bad json"}, context.temp_allocator)
	testing.expect(t, is_err, "invalid JSON should error")
}

@(test)
test_tool_write_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_write_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	Write_Args :: struct {
		path:    string `json:"path"`,
		content: string `json:"content"`,
	}

	// Creates nested parent directories automatically
	nested, _ := filepath.join({tmp_dir, "a", "b", "c.txt"}, context.temp_allocator)
	out, is_err := dispatch_tool(tools, Tool_Call{name = "write", arguments = to_json(Write_Args{path = nested, content = "hello\n"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	data, rerr := os.read_entire_file(nested, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, string(data), "hello\n")

	// Overwrites existing file atomically
	out, is_err = dispatch_tool(tools, Tool_Call{name = "write", arguments = to_json(Write_Args{path = nested, content = "updated"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	data, rerr = os.read_entire_file(nested, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, string(data), "updated")

	// Writes empty file cleanly
	out, is_err = dispatch_tool(tools, Tool_Call{name = "write", arguments = to_json(Write_Args{path = nested, content = ""})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	data, rerr = os.read_entire_file(nested, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect_value(t, len(data), 0)

	// Invalid JSON
	_, is_err = dispatch_tool(tools, Tool_Call{name = "write", arguments = "{bad"}, context.temp_allocator)
	testing.expect(t, is_err)
}

@(test)
test_tool_edit_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_edit_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	Edit_Args :: struct {
		path:        string `json:"path"`,
		old_text:    string `json:"old_text,omitempty"`,
		new_text:    string `json:"new_text"`,
		replace_all: bool   `json:"replace_all,omitempty"`,
		start_line:  int    `json:"start_line,omitempty"`,
		start_hash:  string `json:"start_hash,omitempty"`,
		end_line:    int    `json:"end_line,omitempty"`,
		end_hash:    string `json:"end_hash,omitempty"`,
	}

	f, _ := filepath.join({tmp_dir, "code.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f, transmute([]byte)string("foo = 1\nbar = 2\nfoo = 3\n"))

	// Ambiguous match fails without replace_all
	out, is_err := dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = f, old_text = "foo", new_text = "baz"})}, context.temp_allocator)
	testing.expect(t, is_err, "ambiguous edit should fail without replace_all")

	// replace_all=true replaces all occurrences
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = f, old_text = "foo", new_text = "baz", replace_all = true})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	data, _ := os.read_entire_file(f, context.temp_allocator)
	testing.expect_value(t, string(data), "baz = 1\nbar = 2\nbaz = 3\n")

	// Missing old_text returns error with closest-line hint
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = f, old_text = "bar = 2\nWRONG", new_text = "x"})}, context.temp_allocator)
	testing.expect(t, is_err)
	testing.expect(t, strings.contains(out, "closest match at line 2"), out)

	// Hashline multi-line range replacement preserving CRLF
	fcrlf, _ := filepath.join({tmp_dir, "crlf.txt"}, context.temp_allocator)
	_ = os.write_entire_file(fcrlf, transmute([]byte)string("one\r\ntwo\r\nthree\r\nfour\r\n"))
	h2 := line_content_hash("two", context.temp_allocator)
	h3 := line_content_hash("three", context.temp_allocator)

	// Stale start_hash rejected
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = fcrlf, start_line = 2, start_hash = "0000", new_text = "x"})}, context.temp_allocator)
	testing.expect(t, is_err && strings.contains(out, "stale anchor"), out)

	// Stale end_hash rejected
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = fcrlf, start_line = 2, start_hash = h2, end_line = 3, end_hash = "0000", new_text = "x"})}, context.temp_allocator)
	testing.expect(t, is_err && strings.contains(out, "stale anchor"), out)

	// Out-of-bounds range rejected
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = fcrlf, start_line = 99, start_hash = h2, new_text = "x"})}, context.temp_allocator)
	testing.expect(t, is_err && strings.contains(out, "out of bounds"), out)

	// Valid multi-line hashline replacement preserves CRLF
	out, is_err = dispatch_tool(tools, Tool_Call{name = "edit", arguments = to_json(Edit_Args{path = fcrlf, start_line = 2, start_hash = h2, end_line = 3, end_hash = h3, new_text = "TWO_THREE"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	data, _ = os.read_entire_file(fcrlf, context.temp_allocator)
	testing.expect_value(t, string(data), "one\r\nTWO_THREE\r\nfour\r\n")
}

@(test)
test_tool_list_dir_and_find_files_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_list_find_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	List_Args :: struct {
		path:      string `json:"path"`,
		recursive: bool   `json:"recursive,omitempty"`,
		max_depth: int    `json:"max_depth,omitempty"`,
		limit:     int    `json:"limit,omitempty"`,
	}
	Find_Args :: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern,omitempty"`,
		limit:   int    `json:"limit,omitempty"`,
	}

	// Empty directory
	empty_dir, _ := filepath.join({tmp_dir, "empty"}, context.temp_allocator)
	_ = os.make_directory_all(empty_dir)
	out, is_err := dispatch_tool(tools, Tool_Call{name = "list_dir", arguments = to_json(List_Args{path = empty_dir})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "(empty directory)")

	// Nested hierarchy for max_depth and limit
	d1, _ := filepath.join({tmp_dir, "d1"}, context.temp_allocator)
	d2, _ := filepath.join({d1, "d2"}, context.temp_allocator)
	_ = os.make_directory_all(d2)
	f_top, _ := filepath.join({tmp_dir, "a.txt"}, context.temp_allocator)
	f_mid, _ := filepath.join({d1, "b.txt"}, context.temp_allocator)
	f_deep, _ := filepath.join({d2, "c.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f_top, transmute([]byte)string("1"))
	_ = os.write_entire_file(f_mid, transmute([]byte)string("2"))
	_ = os.write_entire_file(f_deep, transmute([]byte)string("3"))

	// max_depth=2 shows d1/ and d1/b.txt and d1/d2/, but not d1/d2/c.txt
	out, is_err = dispatch_tool(tools, Tool_Call{name = "list_dir", arguments = to_json(List_Args{path = tmp_dir, recursive = true, max_depth = 2})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "d1/b.txt"), out)
	testing.expect(t, !strings.contains(out, "d1/d2/c.txt"), out)

	// limit truncation
	out, is_err = dispatch_tool(tools, Tool_Call{name = "list_dir", arguments = to_json(List_Args{path = tmp_dir, recursive = true, limit = 2})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "truncated at 2 entries"), out)

	// find_files default pattern finds all files
	out, is_err = dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Args{path = tmp_dir})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "a.txt") && strings.contains(out, "d1/b.txt") && strings.contains(out, "d1/d2/c.txt"), out)

	// find_files no matches
	out, is_err = dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Args{path = tmp_dir, pattern = "*.rs"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "(no matching files)")

	// find_files limit truncation
	out, is_err = dispatch_tool(tools, Tool_Call{name = "find_files", arguments = to_json(Find_Args{path = tmp_dir, limit = 1})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "truncated at 1 files"), out)
}

@(test)
test_tool_grep_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_grep_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	Grep_Args :: struct {
		path:       string `json:"path,omitempty"`,
		pattern:    string `json:"pattern"`,
		literal:    bool   `json:"literal,omitempty"`,
		regex:      ^bool  `json:"regex,omitempty"`,
		ctx:        int    `json:"context,omitempty"`,
		files_only: bool   `json:"files_only,omitempty"`,
		skip:       int    `json:"skip,omitempty"`,
	}

	f, _ := filepath.join({tmp_dir, "sample.txt"}, context.temp_allocator)
	_ = os.write_entire_file(f, transmute([]byte)string("ctx_before\nval = a[0]+(b)\nctx_after\nother\nval = a[0]+(b)\n"))

	// Literal mode matches regex metacharacters verbatim + context lines
	out, is_err := dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = f, pattern = "a[0]+(b)", literal = true, ctx = 1})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "1-ctx_before"), out)
	testing.expect(t, strings.contains(out, "2:val = a[0]+(b)"), out)
	testing.expect(t, strings.contains(out, "3-ctx_after"), out)

	// Range-scoped grep file:1-3 only matches line 2, not line 5
	out, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = fmt.tprintf("%s:1-3", f), pattern = "a[0]+(b)", literal = true})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "2:val = a[0]+(b)"), out)
	testing.expect(t, !strings.contains(out, "5:val = a[0]+(b)"), out)

	// Empty pattern rejected
	_, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = f, pattern = ""})}, context.temp_allocator)
	testing.expect(t, is_err, "empty pattern should error")

	// Explicit invalid regex rejected
	explicit_true := true
	_, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = f, pattern = "[unclosed", regex = &explicit_true})}, context.temp_allocator)
	testing.expect(t, is_err, "explicit invalid regex should error")

	// No matches returns (no matches)
	out, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = f, pattern = "ZZZ_NOT_FOUND"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, out, "(no matches)")

	// Pagination across >20 files + files_only
	page_dir, _ := filepath.join({tmp_dir, "pages"}, context.temp_allocator)
	_ = os.make_directory_all(page_dir)
	for i in 1 ..= 23 {
		pf, _ := filepath.join({page_dir, fmt.tprintf("p%02d.txt", i)}, context.temp_allocator)
		_ = os.write_entire_file(pf, transmute([]byte)string("needle\n"))
	}
	out, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = page_dir, pattern = "needle"})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "p01.txt") && strings.contains(out, "p20.txt"), out)
	testing.expect(t, !strings.contains(out, "p21.txt"), out)
	testing.expect(t, strings.contains(out, "skip=20"), out)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = page_dir, pattern = "needle", skip = 20})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "p21.txt") && strings.contains(out, "p23.txt"), out)
	testing.expect(t, !strings.contains(out, "p01.txt"), out)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "grep", arguments = to_json(Grep_Args{path = page_dir, pattern = "needle", files_only = true})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "p01.txt") && !strings.contains(out, "1:needle"), out)
}

@(test)
test_tool_bash_behaviors :: proc(t: ^testing.T) {
	tmp_dir, err := os.make_directory_temp("", "mimir_bash_beh_*", context.temp_allocator)
	testing.expect(t, err == nil, "failed to create temp dir")
	defer _ = os.remove_all(tmp_dir)

	tools := default_tools()
	Bash_Args :: struct {
		command: string `json:"command"`,
		cwd:     string `json:"cwd,omitempty"`,
		timeout: int    `json:"timeout,omitempty"`,
	}

	// Empty command rejected
	_, is_err := dispatch_tool(tools, Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "   "})}, context.temp_allocator)
	testing.expect(t, is_err, "empty bash command should error")

	// Non-zero exit code reports error + stderr
	out, is_err2 := dispatch_tool(tools, Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "echo err_msg >&2; exit 7"})}, context.temp_allocator)
	testing.expect(t, is_err2, "non-zero exit should set is_error")
	testing.expect(t, strings.contains(out, "err_msg") && strings.contains(out, "7"), out)

	// cwd parameter runs command inside target directory
	marker, _ := filepath.join({tmp_dir, "marker_file.txt"}, context.temp_allocator)
	_ = os.write_entire_file(marker, transmute([]byte)string("ok"))
	out, is_err = dispatch_tool(tools, Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "ls marker_file.txt", cwd = tmp_dir})}, context.temp_allocator)
	testing.expect(t, !is_err, out)
	testing.expect(t, strings.contains(out, "marker_file.txt"), out)

	// Pre-cancelled parent App cancels child bash promptly
	parent_app: App
	parent_app.cancel = true
	child_app: App
	child_app.parent_app = &parent_app
	out, is_err = dispatch_tool(tools, Tool_Call{name = "bash", arguments = to_json(Bash_Args{command = "sleep 5"})}, context.temp_allocator, app = &child_app)
	testing.expect(t, is_err, "cancelled bash should return error")
	testing.expect(t, strings.contains(out, "cancelled"), out)
}

@(test)
test_tool_subagent_and_dispatch_behaviors :: proc(t: ^testing.T) {
	tools := default_tools()

	// Unknown tool name
	out, is_err := dispatch_tool(tools, Tool_Call{name = "nonexistent_tool", arguments = "{}"}, context.temp_allocator)
	testing.expect(t, is_err)
	testing.expect(t, strings.contains(out, "unknown tool: nonexistent_tool"), out)

	// tool_subagent validation errors
	_, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = "{bad"}, context.temp_allocator)
	testing.expect(t, is_err, "invalid JSON should error")

	app: App
	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":""}`}, context.temp_allocator, app = &app)
	testing.expect(t, is_err, "empty prompt should error")

	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"check","mode":"invalid"}`}, context.temp_allocator, app = &app)
	testing.expect(t, is_err && strings.contains(out, "invalid subagent mode"), out)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagent", arguments = `{"prompt":"check","mode":"explore"}`}, context.temp_allocator, app = &app)
	testing.expect(t, is_err && strings.contains(out, "not authenticated"), out)

	// tool_subagents validation errors
	_, is_err = dispatch_tool(tools, Tool_Call{name = "subagents", arguments = "{bad"}, context.temp_allocator, app = &app)
	testing.expect(t, is_err)

	out, is_err = dispatch_tool(tools, Tool_Call{name = "subagents", arguments = `{"tasks":[]}`}, context.temp_allocator, app = &app)
	testing.expect(t, is_err, "empty tasks should error")
}

@(test)
test_session_repair_tool_turns :: proc(t: ^testing.T) {
	app: App
	mem.dynamic_arena_init(&app.session_arena)
	defer mem.dynamic_arena_destroy(&app.session_arena)
	alloc := app_session_allocator(&app)
	app.turns = make([dynamic]Turn, 0, 8, alloc)

	// 1. Orphan tool result at start, followed by user, assistant with 2 calls where only 1 has a result,
	// plus an extra unmatched tool result, then another user turn.
	append(&app.turns, Turn{role = .Tool_Result, call_id = "orphan_0", tool_name = "read", text = "stale"})
	append(&app.turns, Turn{role = .User, text = "check files"})
	calls := make([]Tool_Call, 2, alloc)
	calls[0] = Tool_Call{id = "call_1", name = "read", arguments = `{"path":"a.odin"}`}
	calls[1] = Tool_Call{id = "call_2", name = "grep", arguments = `{"pattern":"foo"}`}
	append(&app.turns, Turn{role = .Assistant, tool_calls = calls})
	append(&app.turns, Turn{role = .Tool_Result, call_id = "call_2", tool_name = "grep", text = "match"})
	append(&app.turns, Turn{role = .Tool_Result, call_id = "call_extra", tool_name = "bash", text = "dup"})
	append(&app.turns, Turn{role = .User, text = "continue"})

	repaired := session_repair_tool_turns(&app)
	testing.expect(t, repaired > 0, "expected repairs")
	testing.expect_value(t, len(app.turns), 5)
	testing.expect_value(t, app.turns[0].role, Role.User)
	testing.expect_value(t, app.turns[1].role, Role.Assistant)
	testing.expect_value(t, app.turns[2].role, Role.Tool_Result)
	testing.expect_value(t, app.turns[2].call_id, "call_1")
	testing.expect(t, app.turns[2].is_error, "missing call_1 result should be synthesized as error")
	testing.expect_value(t, app.turns[3].role, Role.Tool_Result)
	testing.expect_value(t, app.turns[3].call_id, "call_2")
	testing.expect_value(t, app.turns[3].text, "match")
	testing.expect_value(t, app.turns[4].role, Role.User)

	// Calling again should be a no-op.
	testing.expect_value(t, session_repair_tool_turns(&app), 0)
}

@(test)
test_sudo_mode_parsing_and_detection :: proc(t: ^testing.T) {
	m, ok := parse_sudo_mode("ask")
	testing.expect(t, ok && m == .Ask)
	m, ok = parse_sudo_mode("auto")
	testing.expect(t, ok && m == .Auto)
	m, ok = parse_sudo_mode("AUTO-APPROVE")
	testing.expect(t, ok && m == .Auto)
	m, ok = parse_sudo_mode("yes")
	testing.expect(t, ok && m == .Auto)
	m, ok = parse_sudo_mode("OFF")
	testing.expect(t, ok && m == .Off)
	m, ok = parse_sudo_mode("nopasswd")
	testing.expect(t, ok && m == .NoPasswd)
	m, ok = parse_sudo_mode("no-passwd")
	testing.expect(t, ok && m == .NoPasswd)
	_, ok = parse_sudo_mode("bogus")
	testing.expect(t, !ok)

	testing.expect_value(t, sudo_mode_name(.Ask), "ask")
	testing.expect_value(t, sudo_mode_name(.Auto), "auto")
	testing.expect_value(t, sudo_mode_name(.Off), "off")
	testing.expect_value(t, sudo_mode_name(.NoPasswd), "nopasswd")

	testing.expect(t, command_has_leading_sudo("sudo ls"))
	testing.expect(t, command_has_leading_sudo("  sudo\tapt update"))
	testing.expect(t, command_has_leading_sudo("sudo"))
	testing.expect(t, !command_has_leading_sudo("echo sudo"))
	testing.expect(t, !command_has_leading_sudo("sudoedit /etc/hosts"))
}

@(test)
test_bash_sudo_guardrails :: proc(t: ^testing.T) {
	tools := default_tools()
	Bash_Sudo_Args :: struct {
		command: string `json:"command"`,
		sudo:    bool   `json:"sudo,omitempty"`,
	}

	// Without an active App (defaults to sudo_mode=off), sudo=true must be rejected.
	out, is_err := dispatch_tool(
		tools,
		Tool_Call{name = "bash", arguments = to_json(Bash_Sudo_Args{command = "echo hi", sudo = true})},
		context.temp_allocator,
	)
	testing.expect(t, is_err, "expected sudo=true to fail when sudo_mode=off")
	testing.expect(t, strings.contains(out, "sudo is disabled"), out)

	// With an App having sudo_mode=Off, sudo=true must be rejected.
	app: App
	app.sudo_mode = .Off
	out, is_err = dispatch_tool(
		tools,
		Tool_Call{name = "bash", arguments = to_json(Bash_Sudo_Args{command = "echo hi", sudo = true})},
		context.temp_allocator,
		&app,
	)
	testing.expect(t, is_err, "expected sudo=true to fail when app.sudo_mode == .Off")
	testing.expect(t, strings.contains(out, "sudo is disabled"), out)

	// With sudo_mode=Ask and non-TTY App (and not already elevated), sudo=true must fail cleanly without hanging.
	if !platform_is_elevated() {
		app.sudo_mode = .Ask
		app.ui.is_tty = false
		out, is_err = dispatch_tool(
			tools,
			Tool_Call{name = "bash", arguments = to_json(Bash_Sudo_Args{command = "echo hi", sudo = true})},
			context.temp_allocator,
			&app,
		)
		testing.expect(t, is_err, "expected sudo=true to fail without interactive TTY / elevation")
		when ODIN_OS == .Windows {
			testing.expect(t, strings.contains(out, "Administrator"), out)
		} else {
			testing.expect(t, strings.contains(out, "interactive TTY"), out)
		}
	}

	// Slash command parsing for /sudo.
	testing.expect_value(t, parse_slash_command("/sudo"), Slash_Command.Sudo)
}
