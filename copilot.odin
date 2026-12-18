package mimir

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:sync"
import "core:time"
import curl "vendor:curl"

API_Mode :: enum {
	Auto,
	Chat,
	Responses,
	Messages,
}

Role :: enum {
	User,
	Assistant,
	Tool_Result,
}

Tool_Call :: struct {
	id:          string,
	name:        string,
	arguments:   string,
	thought_sig: string, // Gemini extra_content.google.thought_signature
}

Turn :: struct {
	role:          Role,
	text:          string,
	thinking:      string,
	thinking_sig:  string,      // Anthropic signature or Responses encrypted_content
	tool_calls:    []Tool_Call, // Assistant requested calls
	call_id:       string,      // Tool_Result -> matching Tool_Call.id
	tool_name:     string,
	is_error:      bool,
}

Token_Price_Tier :: struct {
	input_price:       f64 `json:"input_price"`,
	output_price:      f64 `json:"output_price"`,
	cache_price:       f64 `json:"cache_price"`,
	cache_write_price: f64 `json:"cache_write_price"`,
	context_max:       i64 `json:"context_max"`,
}

Copilot_Model :: struct {
	id:                   string   `json:"id"`,
	vendor:               string   `json:"vendor"`,
	model_picker_enabled: bool     `json:"model_picker_enabled"`,
	supported_endpoints:  []string `json:"supported_endpoints"`,
	policy:               struct {
		state: string `json:"state"`,
	} `json:"policy"`,
	billing:              struct {
		token_prices: struct {
			batch_size:     i64              `json:"batch_size"`,
			default:        Token_Price_Tier `json:"default"`,
			long_context:   Token_Price_Tier `json:"long_context"`,
			preferred_tier: string           `json:"preferred_tier"`,
		} `json:"token_prices"`,
		promo: struct {
			discount_percent: f64 `json:"discount_percent"`,
		} `json:"promo"`,
	} `json:"billing"`,
	capabilities:         struct {
		type:     string `json:"type"`,
		limits:   struct {
			max_context_window_tokens: i64 `json:"max_context_window_tokens"`,
			max_prompt_tokens:         i64 `json:"max_prompt_tokens"`,
			max_output_tokens:         i64 `json:"max_output_tokens"`,
		} `json:"limits"`,
		supports: struct {
			tool_calls: bool `json:"tool_calls"`,
		} `json:"supports"`,
	} `json:"capabilities"`,
}

Session_Stats :: struct {
	total_input_tokens:     i64,
	total_output_tokens:    i64,
	total_cached_tokens:    i64,
	context_tokens:         i64, // Last turn's prompt/context token count
	total_cost_usd:         f64,
	last_response_duration: time.Duration, // Elapsed wall time of the most recent response
}

Turn_Usage :: struct {
	input_tokens:       i64,
	output_tokens:      i64,
	cached_tokens:      i64,
	cache_write_tokens: i64,
	total_tokens:       i64,
}

copilot_find_model :: proc(app: ^App, model_id := "") -> (m: Copilot_Model, found: bool) {
	id := model_id if len(model_id) > 0 else app.model
	for cand in app.models {
		if cand.id == id {
			return cand, true
		}
	}
	if auth_provider(app.auth) == .Ollama && !strings.contains_rune(id, ':') {
		with_latest := fmt.tprintf("%s:latest", id)
		for cand in app.models {
			if cand.id == with_latest {
				return cand, true
			}
		}
	}
	return {}, false
}

copilot_model_max_context :: proc(app: ^App) -> i64 {
	if m, ok := copilot_find_model(app); ok {
		if m.capabilities.limits.max_context_window_tokens > 0 {
			return m.capabilities.limits.max_context_window_tokens
		}
		if m.capabilities.limits.max_prompt_tokens > 0 {
			return m.capabilities.limits.max_prompt_tokens
		}
	}
	return 0
}

// Compute estimated USD cost for a single turn from Copilot model billing token_prices (prices are in cents per batch_size tokens).
copilot_turn_cost_usd :: proc(app: ^App, u: Turn_Usage) -> f64 {
	m, ok := copilot_find_model(app)
	if !ok {
		return 0
	}
	tp := m.billing.token_prices
	batch := f64(tp.batch_size) if tp.batch_size > 0 else 1_000_000.0
	tier := tp.default
	if tp.long_context.input_price > 0 && tier.context_max > 0 && u.input_tokens > tier.context_max {
		tier = tp.long_context
	}
	if tier.input_price == 0 && tier.output_price == 0 {
		return 0
	}

	uncached_in := max(u.input_tokens - u.cached_tokens - u.cache_write_tokens, 0)
	cents :=
		(f64(uncached_in) * tier.input_price +
		 f64(u.cached_tokens) * tier.cache_price +
		 f64(u.cache_write_tokens) * tier.cache_write_price +
		 f64(u.output_tokens) * tier.output_price) / batch

	if m.billing.promo.discount_percent > 0 && m.billing.promo.discount_percent <= 100 {
		cents *= (100.0 - m.billing.promo.discount_percent) / 100.0
	}
	return cents / 100.0
}

app_record_turn_usage :: proc(app: ^App, u: Turn_Usage) {
	if u.input_tokens == 0 && u.output_tokens == 0 && u.total_tokens == 0 {
		return
	}
	total := u.total_tokens
	if total == 0 {
		total = u.input_tokens + u.output_tokens
	}
	cost := copilot_turn_cost_usd(app, u)
	sync.mutex_lock(&app.stats_mu)
	app.total_tokens += total
	app.stats.total_input_tokens += u.input_tokens
	app.stats.total_output_tokens += u.output_tokens
	app.stats.total_cached_tokens += u.cached_tokens
	if u.input_tokens > 0 {
		app.stats.context_tokens = u.input_tokens + u.output_tokens
	} else if total > 0 {
		app.stats.context_tokens = total
	}
	app.stats.total_cost_usd += cost
	sync.mutex_unlock(&app.stats_mu)

	// Propagate cumulative token/cost totals to parent session without overwriting parent's context_tokens.
	if app.parent_app != nil {
		p := app.parent_app
		sync.mutex_lock(&p.stats_mu)
		p.total_tokens += total
		p.stats.total_input_tokens += u.input_tokens
		p.stats.total_output_tokens += u.output_tokens
		p.stats.total_cached_tokens += u.cached_tokens
		p.stats.total_cost_usd += cost
		sync.mutex_unlock(&p.stats_mu)
	}
}

Sierra_Model_Info :: struct {
	model:                       string `json:"model"`,
	provider:                    string `json:"provider"`,
	description:                 string `json:"description"`,
	default_max_tokens:          i64    `json:"default_max_tokens"`,
	default_temperature:         f64    `json:"default_temperature"`,
	min_temperature:             f64    `json:"min_temperature"`,
	max_temperature:             f64    `json:"max_temperature"`,
	supports_structured_outputs: bool   `json:"supports_structured_outputs"`,
}

copilot_model_supports_tools :: proc(app: ^App) -> bool {
	prov := auth_provider(app.auth)
	if prov != .Sierra && prov != .Ollama {
		return true
	}
	if m, ok := copilot_find_model(app); ok {
		return m.capabilities.supports.tool_calls
	}
	if prov == .Sierra {
		lower := strings.to_lower(app.model, context.temp_allocator)
		if strings.has_prefix(lower, "claude") || strings.has_prefix(lower, "grok") {
			return false
		}
	}
	return true
}

sierra_known_context_window :: proc(model_id: string) -> i64 {
	lower := strings.to_lower(model_id, context.temp_allocator)
	switch lower {
	case "gpt-6.1-sol", "gpt-6-luna", "claude-sonnet-5-5", "claude-opus-5-5":
		return 272_000
	case "grok-4.6":
		return 200_000
	}
	return 0
}

sierra_is_tools_unsupported_error :: proc(raw_err: string) -> bool {
	lower := strings.to_lower(raw_err, context.temp_allocator)
	if strings.contains(lower, "function tools with reasoning_effort are not supported") {
		return true
	}
	if strings.contains(lower, "do not support tool calling") {
		return true
	}
	if strings.contains(lower, "unsupported_feature") && strings.contains(lower, "tool") {
		return true
	}
	return false
}

@(private = "file")
sierra_mark_model_no_tools :: proc(app: ^App, model_id: string) {
	for &m in app.models {
		if m.id == model_id {
			m.capabilities.supports.tool_calls = false
			return
		}
	}
}

sierra_parse_models_json :: proc(raw_json: string, allocator := context.allocator) -> (models: []Copilot_Model, err_msg: string) {
	parsed: struct {
		models: []Sierra_Model_Info `json:"models"`,
	}
	if uerr := json.unmarshal_string(raw_json, &parsed, allocator = context.temp_allocator); uerr != nil {
		return nil, fmt.aprintf("failed to parse SIERRA models JSON: %v", uerr, allocator = allocator)
	}
	out := make([]Copilot_Model, len(parsed.models), allocator)
	for sm, i in parsed.models {
		eps := make([]string, 1, allocator)
		eps[0] = strings.clone("/v1/chat/completions", allocator)
		out[i] = Copilot_Model{
			id                   = strings.clone(sm.model, allocator),
			vendor               = strings.clone(sm.provider, allocator),
			model_picker_enabled = true,
			supported_endpoints  = eps,
		}
		out[i].capabilities.type = strings.clone("chat", allocator)
		out[i].capabilities.limits.max_output_tokens = sm.default_max_tokens
		if ctx := sierra_known_context_window(sm.model); ctx > 0 {
			out[i].capabilities.limits.max_context_window_tokens = ctx
		}
		// Per SIERRA /v1/chat/completions docs, only OpenAI models support function tool calling;
		// Anthropic and Grok models return 400 unsupported_feature if tools/tool_calls are sent.
		out[i].capabilities.supports.tool_calls = strings.equal_fold(sm.provider, "openai")
	}
	return out, ""
}

Ollama_Tag_Model :: struct {
	name:         string   `json:"name"`,
	model:        string   `json:"model"`,
	capabilities: []string `json:"capabilities"`,
	details:      struct {
		family:             string `json:"family"`,
		parameter_size:     string `json:"parameter_size"`,
		quantization_level: string `json:"quantization_level"`,
		context_length:     i64    `json:"context_length"`,
	} `json:"details"`,
}

ollama_parse_models_json :: proc(raw_json: string, allocator := context.allocator) -> (models: []Copilot_Model, err_msg: string) {
	parsed: struct {
		models: []Ollama_Tag_Model `json:"models"`,
	}
	if uerr := json.unmarshal_string(raw_json, &parsed, allocator = context.temp_allocator); uerr != nil {
		return nil, fmt.aprintf("failed to parse Ollama /api/tags JSON: %v", uerr, allocator = allocator)
	}
	out := make([]Copilot_Model, len(parsed.models), allocator)
	for om, i in parsed.models {
		eps := make([]string, 1, allocator)
		eps[0] = strings.clone("/v1/chat/completions", allocator)
		id := om.name if len(om.name) > 0 else om.model
		vendor := om.details.family if len(om.details.family) > 0 else "ollama"
		has_tools := len(om.capabilities) == 0 // assume true if older Ollama omits capabilities
		for cap in om.capabilities {
			if cap == "tools" {
				has_tools = true
				break
			}
		}
		out[i] = Copilot_Model{
			id                   = strings.clone(id, allocator),
			vendor               = strings.clone(vendor, allocator),
			model_picker_enabled = true,
			supported_endpoints  = eps,
		}
		out[i].capabilities.type = strings.clone("chat", allocator)
		out[i].capabilities.limits.max_context_window_tokens = om.details.context_length
		out[i].capabilities.supports.tool_calls = has_tools
	}
	return out, ""
}

// Extract explicit `num_ctx <N>` parameter override from Ollama's POST /api/show JSON response.
ollama_parse_show_num_ctx :: proc(raw_json: string) -> i64 {
	parsed: struct {
		parameters: string `json:"parameters"`,
	}
	if json.unmarshal_string(raw_json, &parsed, allocator = context.temp_allocator) != nil {
		return 0
	}
	for line in strings.split_lines_iterator(&parsed.parameters) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) >= 2 && fields[0] == "num_ctx" {
			val: i64 = 0
			ok := true
			for r in fields[1] {
				if r < '0' || r > '9' {
					ok = false
					break
				}
				val = val * 10 + i64(r - '0')
			}
			if ok && val > 0 {
				return val
			}
		}
	}
	return 0
}

gemini_parse_models_json :: proc(raw_json: string, allocator := context.allocator) -> (models: []Copilot_Model, err_msg: string) {
	parsed: struct {
		data: []struct {
			id:       string `json:"id"`,
			owned_by: string `json:"owned_by"`,
		} `json:"data"`,
	}
	if uerr := json.unmarshal_string(raw_json, &parsed, allocator = context.temp_allocator); uerr != nil {
		return nil, fmt.aprintf("failed to parse Gemini /models JSON: %v", uerr, allocator = allocator)
	}
	out := make([dynamic]Copilot_Model, 0, len(parsed.data), allocator)
	for gm in parsed.data {
		id := strings.trim_prefix(gm.id, "models/")
		if len(id) == 0 {
			continue
		}
		eps := make([]string, 1, allocator)
		eps[0] = strings.clone("/chat/completions", allocator)
		vendor := gm.owned_by if len(gm.owned_by) > 0 else "google"
		m := Copilot_Model{
			id                   = strings.clone(id, allocator),
			vendor               = strings.clone(vendor, allocator),
			model_picker_enabled = true,
			supported_endpoints  = eps,
		}
		m.capabilities.type = strings.clone("chat", allocator)
		m.capabilities.supports.tool_calls = true
		if strings.has_prefix(id, "gemini-") {
			m.capabilities.limits.max_context_window_tokens = 1_048_576
		}
		append(&out, m)
	}
	return out[:], ""
}

// Lightweight bounded retry wrapper for non-streaming HTTP requests (e.g. /models, token refresh).
http_request_with_retry :: proc(
	method: string,
	url: string,
	headers: []string,
	body: string = "",
	timeout_secs: c.long = 30,
	reuse_handle: ^curl.CURL = nil,
	max_retries: int = 2,
	allocator := context.allocator,
) -> (resp: HTTP_Response, err_msg: string) {
	for attempt := 0; attempt <= max_retries; attempt += 1 {
		resp, err_msg = http_request(
			method,
			url,
			headers,
			body = body,
			timeout_secs = timeout_secs,
			reuse_handle = reuse_handle,
			fresh_connect = attempt > 0,
			allocator = allocator,
		)
		if attempt >= max_retries {
			return resp, err_msg
		}
		if resp.should_retry_set && !resp.should_retry {
			return resp, err_msg
		}
		if resp.status == 429 && resp.zero_rate_limit {
			return resp, err_msg
		}
		if resp.has_retry_after && resp.retry_after_secs > f64(RETRY_MAX_DELAY_MS) / 1000.0 {
			return resp, err_msg
		}

		should_retry := false
		if len(err_msg) > 0 {
			should_retry = is_retryable_curl_code(resp.curl_code)
		} else if is_retryable_http_status(resp.status) && !is_non_retryable_limit_error(resp.body) {
			should_retry = true
		}
		if !should_retry {
			return resp, err_msg
		}

		if len(resp.body) > 0 {
			delete(resp.body, allocator)
			resp.body = ""
		}
		if len(err_msg) > 0 {
			delete(err_msg, allocator)
			err_msg = ""
		}
		wait_ms := retry_backoff_jittered_ms(attempt, resp.retry_after_secs, base_delay_ms = 500)
		time.sleep(time.Duration(wait_ms) * time.Millisecond)
	}
	return resp, err_msg
}

copilot_fetch_models :: proc(
	app: ^App,
	allocator := context.allocator,
) -> (models: []Copilot_Model, raw_json: string, err_msg: string) {
	if auth_provider(app.auth) == .Ollama {
		url := fmt.tprintf("%s/api/tags", app.base_url)
		headers := ollama_headers({"Accept: application/json"})
		resp, herr := http_request_with_retry("GET", url, headers, timeout_secs = 15, reuse_handle = app.curl, allocator = allocator)
		if len(herr) > 0 {
			return nil, "", herr
		}
		if resp.status < 200 || resp.status >= 300 {
			return nil, resp.body, fmt.aprintf("GET /api/tags failed (%d): %s", resp.status, resp.body, allocator = allocator)
		}
		parsed, perr := ollama_parse_models_json(resp.body, allocator)
		if len(perr) > 0 {
			return nil, resp.body, perr
		}
		// Enrich each local model with its configured Modelfile num_ctx (e.g. 500000) via /api/show.
		show_url := fmt.tprintf("%s/api/show", app.base_url)
		show_headers := ollama_headers({"Accept: application/json", "Content-Type: application/json"})
		for &m in parsed {
			var_b := strings.builder_make(context.temp_allocator)
			strings.write_string(&var_b, `{"model":`)
			write_json_string(&var_b, m.id)
			strings.write_byte(&var_b, '}')
			sresp, serr := http_request("POST", show_url, show_headers, body = strings.to_string(var_b), timeout_secs = 5, reuse_handle = app.curl, allocator = context.temp_allocator)
			if len(serr) == 0 && sresp.status >= 200 && sresp.status < 300 {
				if override_ctx := ollama_parse_show_num_ctx(sresp.body); override_ctx > 0 {
					m.capabilities.limits.max_context_window_tokens = override_ctx
				}
			}
		}
		return parsed, resp.body, ""
	}

	if auth_provider(app.auth) == .Sierra {
		url := fmt.tprintf("%s/v1/chat/completions/models", app.base_url)
		headers := sierra_headers(app.auth.sierra_api_key, {"Accept: application/json"})
		resp, herr := http_request_with_retry("GET", url, headers, timeout_secs = 30, reuse_handle = app.curl, allocator = allocator)
		if len(herr) > 0 {
			return nil, "", herr
		}
		if resp.status < 200 || resp.status >= 300 {
			return nil, resp.body, fmt.aprintf("GET /v1/chat/completions/models failed (%d): %s", resp.status, resp.body, allocator = allocator)
		}
		parsed, perr := sierra_parse_models_json(resp.body, allocator)
		if len(perr) > 0 {
			return nil, resp.body, perr
		}
		return parsed, resp.body, ""
	}

	if auth_provider(app.auth) == .Gemini {
		url := fmt.tprintf("%s/models", app.base_url)
		headers := gemini_headers(app.auth.gemini_api_key, {"Accept: application/json"})
		resp, herr := http_request_with_retry("GET", url, headers, timeout_secs = 30, reuse_handle = app.curl, allocator = allocator)
		if len(herr) > 0 {
			return nil, "", herr
		}
		if resp.status < 200 || resp.status >= 300 {
			return nil, resp.body, fmt.aprintf("GET /models failed (%d): %s", resp.status, resp.body, allocator = allocator)
		}
		parsed, perr := gemini_parse_models_json(resp.body, allocator)
		if len(perr) > 0 {
			return nil, resp.body, perr
		}
		return parsed, resp.body, ""
	}

	url := fmt.tprintf("%s/models", app.base_url)
	headers := copilot_headers(app.auth.copilot_token, {"Accept: application/json"})
	resp, herr := http_request_with_retry("GET", url, headers, timeout_secs = 30, reuse_handle = app.curl, allocator = allocator)
	if len(herr) > 0 {
		return nil, "", herr
	}
	if resp.status < 200 || resp.status >= 300 {
		return nil, resp.body, fmt.aprintf("GET /models failed (%d): %s", resp.status, resp.body, allocator = allocator)
	}

	parsed: struct {
		data: []Copilot_Model `json:"data"`,
	}
	if uerr := json.unmarshal_string(resp.body, &parsed, allocator = allocator); uerr != nil {
		return nil, resp.body, fmt.aprintf("failed to parse /models JSON: %v", uerr, allocator = allocator)
	}
	return parsed.data, resp.body, ""
}

copilot_resolve_api :: proc(app: ^App) -> API_Mode {
	prov := auth_provider(app.auth)
	if prov == .Sierra || prov == .Ollama || prov == .Gemini {
		return .Chat
	}
	if app.api != .Auto {
		return app.api
	}
	if len(app.models) == 0 {
		models, _, err := copilot_fetch_models(app, context.allocator)
		if len(err) == 0 {
			app.models = models
		}
	}
	for m in app.models {
		if m.id != app.model {
			continue
		}
		has_responses, has_messages: bool
		for ep in m.supported_endpoints {
			if ep == "/responses"   { has_responses = true }
			if ep == "/v1/messages" { has_messages = true }
		}
		if has_responses { return .Responses }
		if has_messages  { return .Messages }
		return .Chat
	}
	return .Chat
}

// --- JSON encoding helpers (hand-written into a scratch builder so arbitrary tool schemas embed cleanly) ---

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case:
			if c < 0x20 {
				fmt.sbprintf(b, `\u%04x`, c)
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}
@(private = "file")
valid_json_object_or_empty :: proc(raw: string) -> string {
	trimmed := strings.trim_space(raw)
	if len(trimmed) < 2 || trimmed[0] != '{' {
		return "{}"
	}
	val, err := json.parse_string(trimmed, allocator = context.temp_allocator)
	if err != nil {
		return "{}"
	}
	if _, is_obj := val.(json.Object); !is_obj {
		return "{}"
	}
	return trimmed
}

MIN_ANSWER_TOKENS :: 1024
DEFAULT_MESSAGES_MAX_TOKENS :: 16384
DEFAULT_THINKING_MAX_OUTPUT_TOKENS :: 32768

// Pi-aligned thinking budgets (DEFAULT_THINKING_BUDGETS + adjustMaxTokensForThinking).
// Leaves at least MIN_ANSWER_TOKENS for the final answer under the model's max_tokens ceiling.
anthropic_thinking_params :: proc(app: ^App) -> (max_tokens: int, budget_tokens: int) {
	model_max := 0
	if m, ok := copilot_find_model(app); ok && m.capabilities.limits.max_output_tokens > 0 {
		model_max = int(m.capabilities.limits.max_output_tokens)
	}
	if len(app.thinking_level) == 0 {
		if model_max > 0 {
			return min(DEFAULT_MESSAGES_MAX_TOKENS, model_max), 0
		}
		return DEFAULT_MESSAGES_MAX_TOKENS, 0
	}

	budget := 2048
	switch app.thinking_level {
	case "minimal":                budget = 1024
	case "low":                    budget = 2048
	case "medium":                 budget = 8192
	case "high", "xhigh", "max":   budget = 16384
	}

	ceiling := model_max if model_max > 0 else DEFAULT_THINKING_MAX_OUTPUT_TOKENS
	max_tok := min(DEFAULT_MESSAGES_MAX_TOKENS + budget, ceiling)
	if max_tok <= budget {
		budget = max(0, max_tok - MIN_ANSWER_TOKENS)
	}
	return max_tok, budget
}

build_request_json :: proc(app: ^App, api: API_Mode, disable_tools := false) -> (path: string, body: string) {
	b := strings.builder_make(context.temp_allocator)
	send_tools := !disable_tools && len(app.tools) > 0 && copilot_model_supports_tools(app)
	sys_prompt := effective_system_prompt(app, context.temp_allocator, include_tools = send_tools)
	switch api {
	case .Responses:
		path = "/responses"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		strings.write_string(&b, `,"stream":true`)
		if len(sys_prompt) > 0 {
			strings.write_string(&b, `,"instructions":`)
			write_json_string(&b, sys_prompt)
		}
		if len(app.thinking_level) > 0 {
			strings.write_string(&b, `,"reasoning":{"effort":`)
			write_json_string(&b, app.thinking_level)
			strings.write_string(&b, `,"summary":"auto"}`)
		}
		strings.write_string(&b, `,"input":[`)
		first := true
		for t in app.turns {
			switch t.role {
			case .User:
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"role":"user","content":`)
				write_json_string(&b, t.text)
				strings.write_byte(&b, '}')
			case .Assistant:
				if len(t.text) > 0 {
					if !first { strings.write_byte(&b, ',') }
					first = false
					strings.write_string(&b, `{"role":"assistant","content":`)
					write_json_string(&b, t.text)
					strings.write_byte(&b, '}')
				}
				for call in t.tool_calls {
					if !first { strings.write_byte(&b, ',') }
					first = false
					strings.write_string(&b, `{"type":"function_call","call_id":`)
					write_json_string(&b, call.id)
					strings.write_string(&b, `,"name":`)
					write_json_string(&b, call.name)
					strings.write_string(&b, `,"arguments":`)
					write_json_string(&b, call.arguments if len(call.arguments) > 0 else "{}")
					strings.write_byte(&b, '}')
				}
			case .Tool_Result:
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"type":"function_call_output","call_id":`)
				write_json_string(&b, t.call_id)
				strings.write_string(&b, `,"output":`)
				write_json_string(&b, t.text)
				strings.write_byte(&b, '}')
			}
		}
		strings.write_byte(&b, ']')
		if len(app.tools) > 0 {
			strings.write_string(&b, `,"tools":[`)
			for tool, i in app.tools {
				if i > 0 { strings.write_byte(&b, ',') }
				strings.write_string(&b, `{"type":"function","name":`)
				write_json_string(&b, tool.name)
				strings.write_string(&b, `,"description":`)
				write_json_string(&b, tool.description)
				strings.write_string(&b, `,"parameters":`)
				strings.write_string(&b, tool.schema_json)
				strings.write_byte(&b, '}')
			}
			strings.write_byte(&b, ']')
		}
		strings.write_byte(&b, '}')

	case .Messages:
		path = "/v1/messages"
		max_tok, think_budget := anthropic_thinking_params(app)
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		fmt.sbprintf(&b, `,"max_tokens":%d,"stream":true`, max_tok)
		if len(sys_prompt) > 0 {
			strings.write_string(&b, `,"system":[{"type":"text","text":`)
			write_json_string(&b, sys_prompt)
			strings.write_string(&b, `,"cache_control":{"type":"ephemeral"}}]`)
		}
		if think_budget > 0 {
			fmt.sbprintf(&b, `,"thinking":{{"type":"enabled","budget_tokens":%d}}`, think_budget)
		}
		// Place an ephemeral cache breakpoint on the final user/tool-result turn so
		// multi-turn coding sessions reuse cached conversation history across steps.
		last_cacheable_turn := -1
		for idx := len(app.turns) - 1; idx >= 0; idx -= 1 {
			if app.turns[idx].role == .User || app.turns[idx].role == .Tool_Result {
				last_cacheable_turn = idx
				break
			}
		}
		strings.write_string(&b, `,"messages":[`)
		first := true
		for i := 0; i < len(app.turns); i += 1 {
			t := app.turns[i]
			switch t.role {
			case .User:
				// Merge consecutive .User turns into a single Anthropic user message to preserve strict role alternation.
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"role":"user","content":[`)
				ufirst := true
				for i < len(app.turns) && app.turns[i].role == .User {
					ut := app.turns[i]
					if !ufirst { strings.write_byte(&b, ',') }
					ufirst = false
					strings.write_string(&b, `{"type":"text","text":`)
					write_json_string(&b, ut.text)
					if i == last_cacheable_turn {
						strings.write_string(&b, `,"cache_control":{"type":"ephemeral"}`)
					}
					strings.write_byte(&b, '}')
					i += 1
				}
				i -= 1
				strings.write_string(&b, `]}`)
			case .Assistant:
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"role":"assistant","content":[`)
				bfirst := true
				if len(t.thinking) > 0 && len(t.thinking_sig) > 0 {
					bfirst = false
					strings.write_string(&b, `{"type":"thinking","thinking":`)
					write_json_string(&b, t.thinking)
					strings.write_string(&b, `,"signature":`)
					write_json_string(&b, t.thinking_sig)
					strings.write_byte(&b, '}')
				}
				if len(t.text) > 0 {
					if !bfirst { strings.write_byte(&b, ',') }
					bfirst = false
					strings.write_string(&b, `{"type":"text","text":`)
					write_json_string(&b, t.text)
					strings.write_byte(&b, '}')
				}
				for call in t.tool_calls {
					if !bfirst { strings.write_byte(&b, ',') }
					bfirst = false
					strings.write_string(&b, `{"type":"tool_use","id":`)
					write_json_string(&b, call.id)
					strings.write_string(&b, `,"name":`)
					write_json_string(&b, call.name)
					strings.write_string(&b, `,"input":`)
					strings.write_string(&b, valid_json_object_or_empty(call.arguments))
					strings.write_byte(&b, '}')
				}
				strings.write_string(&b, `]}`)
			case .Tool_Result:
				// Group consecutive Tool_Result turns into one Anthropic user message.
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"role":"user","content":[`)
				rfirst := true
				for i < len(app.turns) && app.turns[i].role == .Tool_Result {
					rt := app.turns[i]
					if !rfirst { strings.write_byte(&b, ',') }
					rfirst = false
					strings.write_string(&b, `{"type":"tool_result","tool_use_id":`)
					write_json_string(&b, rt.call_id)
					strings.write_string(&b, `,"content":`)
					write_json_string(&b, rt.text)
					if rt.is_error {
						strings.write_string(&b, `,"is_error":true`)
					}
					if i == last_cacheable_turn {
						strings.write_string(&b, `,"cache_control":{"type":"ephemeral"}`)
					}
					strings.write_byte(&b, '}')
					i += 1
				}
				i -= 1
				strings.write_string(&b, `]}`)
			}
		}
		strings.write_byte(&b, ']')
		if len(app.tools) > 0 {
			strings.write_string(&b, `,"tools":[`)
			for tool, i in app.tools {
				if i > 0 { strings.write_byte(&b, ',') }
				strings.write_string(&b, `{"name":`)
				write_json_string(&b, tool.name)
				strings.write_string(&b, `,"description":`)
				write_json_string(&b, tool.description)
				strings.write_string(&b, `,"input_schema":`)
				strings.write_string(&b, tool.schema_json)
				if i == len(app.tools) - 1 {
					strings.write_string(&b, `,"cache_control":{"type":"ephemeral"}`)
				}
				strings.write_byte(&b, '}')
			}
			strings.write_byte(&b, ']')
		}
		strings.write_byte(&b, '}')

	case .Chat, .Auto:
		prov := auth_provider(app.auth)
		is_sierra := prov == .Sierra
		is_ollama := prov == .Ollama
		is_gemini := prov == .Gemini
		path = "/v1/chat/completions" if (is_sierra || is_ollama) else "/chat/completions"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		if is_sierra {
			strings.write_string(&b, `,"stream":true`)
		} else {
			strings.write_string(&b, `,"stream":true,"stream_options":{"include_usage":true}`)
			if len(app.thinking_level) > 0 {
				effort := app.thinking_level
				if (is_ollama || is_gemini) && effort == "off" {
					effort = "none"
				}
				strings.write_string(&b, `,"reasoning_effort":`)
				write_json_string(&b, effort)
			}
		}
		strings.write_string(&b, `,"messages":[`)
		first := true
		if len(sys_prompt) > 0 {
			first = false
			strings.write_string(&b, `{"role":"system","content":`)
			write_json_string(&b, sys_prompt)
			strings.write_byte(&b, '}')
		}
		for t in app.turns {
			if !first { strings.write_byte(&b, ',') }
			first = false
			switch t.role {
			case .User:
				strings.write_string(&b, `{"role":"user","content":`)
				write_json_string(&b, t.text)
				strings.write_byte(&b, '}')
			case .Assistant:
				strings.write_string(&b, `{"role":"assistant"`)
				if !send_tools {
					content_text := t.text
					if len(content_text) == 0 && len(t.tool_calls) > 0 {
						tb := strings.builder_make(context.temp_allocator)
						strings.write_string(&tb, "[Called tools: ")
						for call, ci in t.tool_calls {
							if ci > 0 { strings.write_string(&tb, ", ") }
							strings.write_string(&tb, call.name)
						}
						strings.write_byte(&tb, ']')
						content_text = strings.to_string(tb)
					}
					strings.write_string(&b, `,"content":`)
					write_json_string(&b, content_text)
				} else {
					if len(t.text) > 0 || len(t.tool_calls) == 0 {
						strings.write_string(&b, `,"content":`)
						write_json_string(&b, t.text)
					}
					if !is_sierra && !is_ollama && !is_gemini && len(t.thinking_sig) > 0 {
						if len(t.thinking) > 0 {
							strings.write_string(&b, `,"reasoning_text":`)
							write_json_string(&b, t.thinking)
						}
						strings.write_string(&b, `,"reasoning_opaque":`)
						write_json_string(&b, t.thinking_sig)
					}
					if len(t.tool_calls) > 0 {
						strings.write_string(&b, `,"tool_calls":[`)
						for call, ci in t.tool_calls {
							if ci > 0 { strings.write_byte(&b, ',') }
							strings.write_string(&b, `{"id":`)
							write_json_string(&b, call.id)
							strings.write_string(&b, `,"type":"function","function":{"name":`)
							write_json_string(&b, call.name)
							strings.write_string(&b, `,"arguments":`)
							write_json_string(&b, call.arguments if len(call.arguments) > 0 else "{}")
							strings.write_byte(&b, '}')
							if is_gemini && len(call.thought_sig) > 0 {
								strings.write_string(&b, `,"extra_content":{"google":{"thought_signature":`)
								write_json_string(&b, call.thought_sig)
								strings.write_string(&b, `}}`)
							}
							strings.write_byte(&b, '}')
						}
						strings.write_byte(&b, ']')
					}
				}
				strings.write_byte(&b, '}')
			case .Tool_Result:
				if !send_tools {
					strings.write_string(&b, `{"role":"user","content":`)
					write_json_string(&b, fmt.tprintf("[Tool result]\n%s", t.text))
					strings.write_byte(&b, '}')
				} else {
					strings.write_string(&b, `{"role":"tool","tool_call_id":`)
					write_json_string(&b, t.call_id)
					strings.write_string(&b, `,"content":`)
					write_json_string(&b, t.text)
					strings.write_byte(&b, '}')
				}
			}
		}
		strings.write_byte(&b, ']')
		if send_tools {
			strings.write_string(&b, `,"tools":[`)
			for tool, i in app.tools {
				if i > 0 { strings.write_byte(&b, ',') }
				strings.write_string(&b, `{"type":"function","function":{"name":`)
				write_json_string(&b, tool.name)
				strings.write_string(&b, `,"description":`)
				write_json_string(&b, tool.description)
				strings.write_string(&b, `,"parameters":`)
				strings.write_string(&b, tool.schema_json)
				strings.write_string(&b, `}}`)
			}
			strings.write_byte(&b, ']')
		}
		strings.write_byte(&b, '}')
	}
	return path, strings.to_string(b)
}

// --- Streaming SSE parser directly mutating App streaming state ---

Pending_Call_Buf :: struct {
	id:          string,
	name:        string,
	args:        strings.Builder,
	thought_sig: string,
}

Stream_Abort_Reason :: enum {
	None,
	User_Cancelled,
	First_Event_Timeout,
	Idle_Stall,
	In_Band_Error,
}

Stream_Ctx :: struct {
	app:                    ^App,
	api:                    API_Mode,
	silent:                 bool,
	line_buf:               [dynamic]byte,
	raw_body:               [dynamic]byte,
	calls:                  [dynamic]Pending_Call_Buf,
	sig_buf:                strings.Builder,
	cur_block_idx:          int,
	got_sse:                bool,
	current_event:          string,
	saw_terminal:           bool,
	saw_done_sentinel:      bool,
	got_first_progress:     bool,
	saw_thinking:           bool,
	has_output:             bool,
	thinking_block_open:    bool,
	thinking_sig_complete:  bool,
	start_tick:             time.Tick,
	last_progress_tick:     time.Tick,
	last_byte_tick:         time.Tick,
	first_event_timeout_ms: i64,
	idle_timeout_ms:        i64,
	abort_reason:           Stream_Abort_Reason,
	in_band_error:          string,
	in_band_status:         i64,
	usage:                  Turn_Usage,
	usage_seen:             bool,
}

@(private = "file")
stream_mark_progress :: proc(s: ^Stream_Ctx) {
	s.got_first_progress = true
	s.last_progress_tick = time.tick_now()
}

@(private = "file")
infer_in_band_error_status :: proc(err_type, err_code, err_msg: string) -> i64 {
	if strings.equal_fold(err_type, "overloaded_error") || strings.equal_fold(err_code, "overloaded_error") {
		return 529
	}
	if strings.equal_fold(err_type, "rate_limit_error") || strings.equal_fold(err_code, "rate_limit_exceeded") {
		return 429
	}
	if strings.equal_fold(err_type, "timeout_error") || strings.equal_fold(err_code, "timeout") {
		return 408
	}
	if strings.equal_fold(err_type, "api_error") ||
	   strings.equal_fold(err_type, "server_error") ||
	   strings.equal_fold(err_code, "server_error") ||
	   strings.equal_fold(err_code, "internal_error") {
		return 500
	}
	if strings.equal_fold(err_type, "invalid_request_error") ||
	   strings.equal_fold(err_type, "authentication_error") ||
	   strings.equal_fold(err_type, "permission_error") ||
	   strings.equal_fold(err_type, "not_found_error") {
		return 400
	}
	if len(err_msg) > 0 {
		lower := strings.to_lower(err_msg, context.temp_allocator)
		switch {
		case strings.contains(lower, "overloaded") || strings.contains(lower, "529"):
			return 529
		case strings.contains(lower, "rate limit") || strings.contains(lower, "too many requests") || strings.contains(lower, "429"):
			return 429
		case strings.contains(lower, "502") || strings.contains(lower, "bad gateway"):
			return 502
		case strings.contains(lower, "503") || strings.contains(lower, "service unavailable"):
			return 503
		case strings.contains(lower, "504") || strings.contains(lower, "gateway timeout"):
			return 504
		case strings.contains(lower, "server error") || strings.contains(lower, "internal error") || strings.contains(lower, "500"):
			return 500
		}
	}
	return 0
}

@(private = "file")
set_in_band_error :: proc(s: ^Stream_Ctx, err_type, err_code, err_msg: string) {
	status := infer_in_band_error_status(err_type, err_code, err_msg)
	detail := err_msg
	if len(detail) == 0 {
		detail = err_code if len(err_code) > 0 else err_type
	}
	if len(detail) == 0 {
		detail = "provider stream error"
	}
	if len(err_type) > 0 && !strings.contains(detail, err_type) {
		s.in_band_error = fmt.tprintf("%s: %s", err_type, detail)
	} else {
		s.in_band_error = strings.clone(detail, context.temp_allocator)
	}
	s.in_band_status = status
	s.abort_reason = .In_Band_Error
}

// Detect plain-text proxy throttle/gateway error frames emitted inside an HTTP 200 SSE stream.
@(private = "file")
detect_plain_text_stream_error :: proc(data: string) -> (status: i64, ok: bool) {
	lower := strings.to_lower(strings.trim_space(data), context.temp_allocator)
	if len(lower) == 0 {
		return 0, false
	}
	switch {
	case strings.contains(lower, "429") || strings.contains(lower, "too many requests") || strings.contains(lower, "rate limit"):
		return 429, true
	case strings.contains(lower, "502") || strings.contains(lower, "bad gateway"):
		return 502, true
	case strings.contains(lower, "503") || strings.contains(lower, "service unavailable"):
		return 503, true
	case strings.contains(lower, "504") || strings.contains(lower, "gateway timeout"):
		return 504, true
	case strings.contains(lower, "529") || strings.contains(lower, "overloaded"):
		return 529, true
	case strings.contains(lower, "500") && strings.contains(lower, "error"):
		return 500, true
	}
	return 0, false
}

@(private = "file")
ensure_call_slot :: proc(s: ^Stream_Ctx, idx: int) -> ^Pending_Call_Buf {
	for len(s.calls) <= idx {
		append(&s.calls, Pending_Call_Buf{args = strings.builder_make(context.temp_allocator)})
	}
	return &s.calls[idx]
}

@(private = "file")
parse_chat_completion_json :: proc(s: ^Stream_Ctx, data: string) {
	app := s.app
	chunk: struct {
		error: struct {
			message: string `json:"message"`,
			type:    string `json:"type"`,
			code:    string `json:"code"`,
		} `json:"error"`,
		choices: []struct {
			finish_reason: string `json:"finish_reason"`,
			delta:         struct {
				content:           string `json:"content"`,
				reasoning_content: string `json:"reasoning_content"`,
				reasoning_text:    string `json:"reasoning_text"`,
				reasoning:         string `json:"reasoning"`,
				reasoning_opaque:  string `json:"reasoning_opaque"`,
				tool_calls:        []struct {
					index:    int    `json:"index"`,
					id:       string `json:"id"`,
					function: struct {
						name:      string `json:"name"`,
						arguments: string `json:"arguments"`,
					} `json:"function"`,
					extra_content: struct {
						google: struct {
							thought_signature: string `json:"thought_signature"`,
						} `json:"google"`,
					} `json:"extra_content"`,
				} `json:"tool_calls"`,
			} `json:"delta"`,
			message: struct {
				content:           string `json:"content"`,
				reasoning_content: string `json:"reasoning_content"`,
				reasoning_text:    string `json:"reasoning_text"`,
				reasoning:         string `json:"reasoning"`,
				reasoning_opaque:  string `json:"reasoning_opaque"`,
				tool_calls:        []struct {
					index:    int    `json:"index"`,
					id:       string `json:"id"`,
					function: struct {
						name:      string `json:"name"`,
						arguments: string `json:"arguments"`,
					} `json:"function"`,
					extra_content: struct {
						google: struct {
							thought_signature: string `json:"thought_signature"`,
						} `json:"google"`,
					} `json:"extra_content"`,
				} `json:"tool_calls"`,
			} `json:"message"`,
		} `json:"choices"`,
		usage: struct {
			prompt_tokens:         i64 `json:"prompt_tokens"`,
			completion_tokens:     i64 `json:"completion_tokens"`,
			total_tokens:          i64 `json:"total_tokens"`,
			prompt_tokens_details: struct {
				cached_tokens: i64 `json:"cached_tokens"`,
			} `json:"prompt_tokens_details"`,
		} `json:"usage"`,
	}
	if json.unmarshal_string(data, &chunk, allocator = context.temp_allocator) != nil {
		if status, ok := detect_plain_text_stream_error(data); ok {
			s.in_band_error = strings.clone(strings.trim_space(data), context.temp_allocator)
			s.in_band_status = status
			s.abort_reason = .In_Band_Error
		}
		return
	}
	if len(chunk.error.message) > 0 || len(chunk.error.type) > 0 || len(chunk.error.code) > 0 {
		set_in_band_error(s, chunk.error.type, chunk.error.code, chunk.error.message)
		return
	}
	u := chunk.usage
	if u.prompt_tokens > 0 || u.completion_tokens > 0 || u.total_tokens > 0 {
		s.usage = Turn_Usage{
			input_tokens  = u.prompt_tokens,
			output_tokens = u.completion_tokens,
			cached_tokens = u.prompt_tokens_details.cached_tokens,
			total_tokens  = u.total_tokens,
		}
		s.usage_seen = true
		stream_mark_progress(s)
	}
	for ch in chunk.choices {
		if len(ch.finish_reason) > 0 {
			s.saw_terminal = true
			stream_mark_progress(s)
		}
		// Streaming responses populate `delta`; non-streaming responses populate `message`.
		msg := ch.delta
		if len(msg.content) == 0 && len(msg.reasoning_content) == 0 && len(msg.reasoning_text) == 0 && len(msg.reasoning) == 0 && len(msg.reasoning_opaque) == 0 && len(msg.tool_calls) == 0 {
			msg = ch.message
		}
		think := msg.reasoning_content
		if len(think) == 0 { think = msg.reasoning_text }
		if len(think) == 0 { think = msg.reasoning }
		if len(think) > 0 {
			s.saw_thinking = true
			stream_mark_progress(s)
			strings.write_string(&app.stream_think, think)
			if !s.silent { ui_stream_thinking(app, think) }
		}
		if len(msg.reasoning_opaque) > 0 {
			s.saw_thinking = true
			stream_mark_progress(s)
			s.thinking_sig_complete = true
			strings.write_string(&s.sig_buf, msg.reasoning_opaque)
		}
		if len(msg.content) > 0 {
			s.has_output = true
			stream_mark_progress(s)
			strings.write_string(&app.stream_text, msg.content)
			if !s.silent { ui_stream_text(app, msg.content) }
		}
		for tc, ti in msg.tool_calls {
			idx := tc.index
			if idx == 0 && ti > 0 {
				idx = ti
			}
			slot := ensure_call_slot(s, idx)
			if len(tc.id) > 0 {
				s.has_output = true
				slot.id = strings.clone(tc.id, context.temp_allocator)
				stream_mark_progress(s)
			}
			if len(tc.function.name) > 0 {
				s.has_output = true
				slot.name = strings.clone(tc.function.name, context.temp_allocator)
				stream_mark_progress(s)
			}
			if len(tc.function.arguments) > 0 {
				s.has_output = true
				stream_mark_progress(s)
				strings.write_string(&slot.args, tc.function.arguments)
			}
			if len(tc.extra_content.google.thought_signature) > 0 {
				s.has_output = true
				slot.thought_sig = strings.clone(tc.extra_content.google.thought_signature, context.temp_allocator)
				stream_mark_progress(s)
			}
		}
	}
}

sse_handle_line :: proc(s: ^Stream_Ctx, line: string) {
	trimmed := strings.trim_right(line, "\r")
	if len(trimmed) == 0 {
		s.current_event = ""
		return
	}
	if strings.has_prefix(trimmed, "event:") {
		s.got_sse = true
		s.current_event = strings.clone(strings.trim_space(trimmed[len("event:"):]), context.temp_allocator)
		return
	}
	if !strings.has_prefix(trimmed, "data:") {
		return
	}
	s.got_sse = true
	data := strings.trim_space(trimmed[len("data:"):])
	if len(data) == 0 {
		return
	}
	if data == "[DONE]" {
		s.saw_done_sentinel = true
		stream_mark_progress(s)
		return
	}

	app := s.app
	switch s.api {
	case .Responses:
		ev: struct {
			type:    string `json:"type"`,
			delta:   string `json:"delta"`,
			message: string `json:"message"`,
			code:    string `json:"code"`,
			error:   struct {
				type:    string `json:"type"`,
				code:    string `json:"code"`,
				message: string `json:"message"`,
			} `json:"error"`,
			item:    struct {
				type:      string `json:"type"`,
				call_id:   string `json:"call_id"`,
				name:      string `json:"name"`,
				arguments: string `json:"arguments"`,
			} `json:"item"`,
			response: struct {
				error: struct {
					type:    string `json:"type"`,
					code:    string `json:"code"`,
					message: string `json:"message"`,
				} `json:"error"`,
				usage: struct {
					input_tokens:         i64 `json:"input_tokens"`,
					output_tokens:        i64 `json:"output_tokens"`,
					total_tokens:         i64 `json:"total_tokens"`,
					input_tokens_details: struct {
						cached_tokens: i64 `json:"cached_tokens"`,
					} `json:"input_tokens_details"`,
				} `json:"usage"`,
			} `json:"response"`,
		}
		if json.unmarshal_string(data, &ev, allocator = context.temp_allocator) != nil {
			if status, ok := detect_plain_text_stream_error(data); ok {
				s.in_band_error = strings.clone(data, context.temp_allocator)
				s.in_band_status = status
				s.abort_reason = .In_Band_Error
			}
			return
		}
		switch ev.type {
		case "response.reasoning_summary_text.delta", "response.reasoning_text.delta", "response.reasoning.delta":
			if len(ev.delta) > 0 {
				s.saw_thinking = true
				stream_mark_progress(s)
				strings.write_string(&app.stream_think, ev.delta)
				if !s.silent { ui_stream_thinking(app, ev.delta) }
			}
		case "response.output_text.delta":
			if len(ev.delta) > 0 {
				s.has_output = true
				stream_mark_progress(s)
				strings.write_string(&app.stream_text, ev.delta)
				if !s.silent { ui_stream_text(app, ev.delta) }
			}
		case "response.function_call_arguments.delta":
			if len(ev.delta) > 0 {
				s.has_output = true
				stream_mark_progress(s)
			}
		case "response.reasoning_summary_part.added",
		     "response.reasoning_summary_text.done":
			s.saw_thinking = true
			stream_mark_progress(s)
		case "response.output_item.added",
		     "response.content_part.added",
		     "response.content_part.done",
		     "response.function_call_arguments.done":
			stream_mark_progress(s)
		case "response.output_item.done":
			stream_mark_progress(s)
			if ev.item.type == "function_call" && len(ev.item.name) > 0 {
				s.has_output = true
				slot := ensure_call_slot(s, len(s.calls))
				slot.id = strings.clone(ev.item.call_id, context.temp_allocator)
				slot.name = strings.clone(ev.item.name, context.temp_allocator)
				strings.write_string(&slot.args, ev.item.arguments)
			}
		case "response.completed", "response.incomplete":
			s.saw_terminal = true
			stream_mark_progress(s)
			u := ev.response.usage
			if u.input_tokens > 0 || u.output_tokens > 0 || u.total_tokens > 0 {
				s.usage = Turn_Usage{
					input_tokens  = u.input_tokens,
					output_tokens = u.output_tokens,
					cached_tokens = u.input_tokens_details.cached_tokens,
					total_tokens  = u.total_tokens,
				}
				s.usage_seen = true
			}
		case "response.failed":
			set_in_band_error(s, ev.response.error.type, ev.response.error.code, ev.response.error.message)
		case "error":
			msg := ev.error.message if len(ev.error.message) > 0 else ev.message
			code := ev.error.code if len(ev.error.code) > 0 else ev.code
			set_in_band_error(s, ev.error.type, code, msg)
		case:
			if s.current_event == "error" || s.current_event == "response.failed" {
				msg := ev.error.message if len(ev.error.message) > 0 else ev.message
				set_in_band_error(s, ev.error.type, ev.error.code, msg)
			}
		}

	case .Messages:
		ev: struct {
			type:  string `json:"type"`,
			index: int    `json:"index"`,
			error: struct {
				type:    string `json:"type"`,
				code:    string `json:"code"`,
				message: string `json:"message"`,
			} `json:"error"`,
			message: struct {
				usage: struct {
					input_tokens:                i64 `json:"input_tokens"`,
					output_tokens:               i64 `json:"output_tokens"`,
					cache_read_input_tokens:     i64 `json:"cache_read_input_tokens"`,
					cache_creation_input_tokens: i64 `json:"cache_creation_input_tokens"`,
				} `json:"usage"`,
			} `json:"message"`,
			content_block: struct {
				type: string `json:"type"`,
				id:   string `json:"id"`,
				name: string `json:"name"`,
			} `json:"content_block"`,
			delta: struct {
				type:         string `json:"type"`,
				text:         string `json:"text"`,
				thinking:     string `json:"thinking"`,
				signature:    string `json:"signature"`,
				partial_json: string `json:"partial_json"`,
				stop_reason:  string `json:"stop_reason"`,
			} `json:"delta"`,
			usage: struct {
				input_tokens:                i64 `json:"input_tokens"`,
				output_tokens:               i64 `json:"output_tokens"`,
				cache_read_input_tokens:     i64 `json:"cache_read_input_tokens"`,
				cache_creation_input_tokens: i64 `json:"cache_creation_input_tokens"`,
			} `json:"usage"`,
		}
		if json.unmarshal_string(data, &ev, allocator = context.temp_allocator) != nil {
			if status, ok := detect_plain_text_stream_error(data); ok {
				s.in_band_error = strings.clone(data, context.temp_allocator)
				s.in_band_status = status
				s.abort_reason = .In_Band_Error
			}
			return
		}
		if ev.type == "error" || s.current_event == "error" {
			set_in_band_error(s, ev.error.type, ev.error.code, ev.error.message)
			return
		}
		switch ev.type {
		case "message_start":
			mu := ev.message.usage
			in_total := mu.input_tokens + mu.cache_read_input_tokens + mu.cache_creation_input_tokens
			if in_total > 0 {
				s.usage.input_tokens = in_total
				s.usage.cached_tokens = mu.cache_read_input_tokens
				s.usage.cache_write_tokens = mu.cache_creation_input_tokens
				s.usage_seen = true
			}
			if mu.output_tokens > 0 {
				s.usage.output_tokens = mu.output_tokens
				s.usage_seen = true
			}
		case "content_block_start":
			switch ev.content_block.type {
			case "tool_use":
				s.has_output = true
				stream_mark_progress(s)
				s.cur_block_idx = len(s.calls)
				slot := ensure_call_slot(s, s.cur_block_idx)
				slot.id = strings.clone(ev.content_block.id, context.temp_allocator)
				slot.name = strings.clone(ev.content_block.name, context.temp_allocator)
			case "thinking":
				s.saw_thinking = true
				stream_mark_progress(s)
				s.thinking_block_open = true
				s.thinking_sig_complete = false
			case "redacted_thinking":
				s.saw_thinking = true
				stream_mark_progress(s)
			case "text":
				s.has_output = true
				stream_mark_progress(s)
			}
		case "content_block_stop":
			stream_mark_progress(s)
			if s.thinking_block_open {
				s.thinking_block_open = false
				if strings.builder_len(s.sig_buf) > 0 {
					s.thinking_sig_complete = true
				}
			}
		case "content_block_delta":
			switch ev.delta.type {
			case "thinking_delta":
				if len(ev.delta.thinking) > 0 {
					s.saw_thinking = true
					stream_mark_progress(s)
					strings.write_string(&app.stream_think, ev.delta.thinking)
					if !s.silent { ui_stream_thinking(app, ev.delta.thinking) }
				}
			case "signature_delta":
				if len(ev.delta.signature) > 0 {
					s.saw_thinking = true
					stream_mark_progress(s)
					strings.write_string(&s.sig_buf, ev.delta.signature)
				}
			case "text_delta":
				if len(ev.delta.text) > 0 {
					s.has_output = true
					stream_mark_progress(s)
					strings.write_string(&app.stream_text, ev.delta.text)
					if !s.silent { ui_stream_text(app, ev.delta.text) }
				}
			case "input_json_delta":
				if len(ev.delta.partial_json) > 0 {
					s.has_output = true
					stream_mark_progress(s)
				}
				if s.cur_block_idx >= 0 && s.cur_block_idx < len(s.calls) {
					strings.write_string(&s.calls[s.cur_block_idx].args, ev.delta.partial_json)
				}
			}
		case "message_delta":
			if len(ev.delta.stop_reason) > 0 {
				s.saw_terminal = true
				stream_mark_progress(s)
			}
			if ev.usage.input_tokens > 0 {
				s.usage.input_tokens = ev.usage.input_tokens + ev.usage.cache_read_input_tokens + ev.usage.cache_creation_input_tokens
				s.usage.cached_tokens = ev.usage.cache_read_input_tokens
				s.usage.cache_write_tokens = ev.usage.cache_creation_input_tokens
				s.usage_seen = true
				stream_mark_progress(s)
			}
			if ev.usage.output_tokens > 0 {
				s.usage.output_tokens = ev.usage.output_tokens
				s.usage_seen = true
				stream_mark_progress(s)
			}
		case "message_stop":
			s.saw_terminal = true
			stream_mark_progress(s)
		case "ping":
			// Keepalive ping intentionally does NOT reset idle watchdog deadline.
		}

	case .Chat, .Auto:
		parse_chat_completion_json(s, data)
	}
}

app_is_cancelled :: proc(app: ^App) -> bool {
	if app.cancel {
		return true
	}
	if app.parent_app != nil && app.parent_app.cancel {
		return true
	}
	return false
}

@(private = "file")
sse_on_chunk :: proc(chunk: []byte, userdata: rawptr) -> bool {
	s := (^Stream_Ctx)(userdata)
	if app_is_cancelled(s.app) {
		s.abort_reason = .User_Cancelled
		return false
	}
	if s.abort_reason != .None {
		return false
	}
	if len(chunk) > 0 {
		s.last_byte_tick = time.tick_now()
	}
	if !s.got_sse {
		append(&s.raw_body, ..chunk)
	}
	for b in chunk {
		if b == '\n' {
			sse_handle_line(s, string(s.line_buf[:]))
			clear(&s.line_buf)
			if s.abort_reason != .None {
				return false
			}
		} else {
			append(&s.line_buf, b)
		}
	}
	if app_is_cancelled(s.app) {
		s.abort_reason = .User_Cancelled
		return false
	}
	return s.abort_reason == .None
}

// Evaluate monotonic stream watchdog deadlines (zero timers/allocations).
// Before first meaningful content/tool delta -> first_event_timeout_ms;
// After streaming begins -> idle_timeout_ms between semantic progress events,
// extended to max(2x idle_timeout_ms, first_event_timeout_ms) when:
//   - the server is actively sending keepalive bytes (e.g., Anthropic pings / SSE comments), OR
//   - only reasoning/thinking has arrived so far with no visible output/tool calls yet
//     (e.g., Gemini on Copilot /chat/completions buffering a large `write` tool_calls JSON
//     server-side with zero SSE bytes while OS TCP keepalive guards against dead sockets).
stream_check_watchdog :: proc(s: ^Stream_Ctx, now: time.Tick) -> Stream_Abort_Reason {
	if !s.got_first_progress {
		if s.first_event_timeout_ms > 0 {
			elapsed_ms := i64(time.duration_milliseconds(time.tick_diff(s.start_tick, now)))
			if elapsed_ms >= s.first_event_timeout_ms {
				return .First_Event_Timeout
			}
		}
		return .None
	}
	if s.idle_timeout_ms > 0 {
		idle_ms := i64(time.duration_milliseconds(time.tick_diff(s.last_progress_tick, now)))
		if idle_ms >= s.idle_timeout_ms {
			byte_idle_ms := i64(time.duration_milliseconds(time.tick_diff(s.last_byte_tick, now)))
			pre_output_reasoning := s.saw_thinking && !s.has_output
			semantic_limit_ms := s.idle_timeout_ms
			if byte_idle_ms < s.idle_timeout_ms || pre_output_reasoning {
				semantic_limit_ms = max(s.idle_timeout_ms * 2, s.first_event_timeout_ms)
			}
			if idle_ms >= semantic_limit_ms {
				return .Idle_Stall
			}
		}
	}
	return .None
}

@(private = "file")
sse_on_progress :: proc(userdata: rawptr) -> bool {
	s := (^Stream_Ctx)(userdata)
	if s.app.parent_app == nil {
		task_input_poll(s.app)
		if !s.silent {
			ui_tick_cursor(s.app)
		}
	}
	if app_is_cancelled(s.app) {
		s.abort_reason = .User_Cancelled
		return false
	}
	if s.abort_reason != .None {
		return false
	}
	if reason := stream_check_watchdog(s, time.tick_now()); reason != .None {
		s.abort_reason = reason
		return false
	}
	return true
}

@(private = "file")
provider_stream_headers :: proc(app: ^App, initiator: string) -> []string {
	owner := app.parent_app if app.parent_app != nil else app
	sync.mutex_lock(&owner.auth_mu)
	auth_snap := owner.auth
	sync.mutex_unlock(&owner.auth_mu)

	if auth_provider(auth_snap) == .Ollama {
		return ollama_headers(
			{
				"Accept: text/event-stream, application/json",
				"Content-Type: application/json",
			},
		)
	}
	if auth_provider(auth_snap) == .Sierra {
		return sierra_headers(
			auth_snap.sierra_api_key,
			{
				"Accept: text/event-stream, application/json",
				"Content-Type: application/json",
			},
		)
	}
	if auth_provider(auth_snap) == .Gemini {
		return gemini_headers(
			auth_snap.gemini_api_key,
			{
				"Accept: text/event-stream, application/json",
				"Content-Type: application/json",
			},
		)
	}
	return copilot_headers(
		auth_snap.copilot_token,
		{
			"Accept: text/event-stream",
			"Content-Type: application/json",
			fmt.tprintf("X-Initiator: %s", initiator),
			"Openai-Intent: conversation-edits",
		},
	)
}

@(private = "file")
provider_base_url :: proc(app: ^App) -> string {
	owner := app.parent_app if app.parent_app != nil else app
	sync.mutex_lock(&owner.auth_mu)
	url := strings.clone(owner.base_url, context.temp_allocator)
	sync.mutex_unlock(&owner.auth_mu)
	return url
}

@(private = "file")
ensure_fresh_auth :: proc(app: ^App, force := false) -> bool {
	owner := app.parent_app if app.parent_app != nil else app
	sync.mutex_lock(&owner.auth_mu)
	defer sync.mutex_unlock(&owner.auth_mu)
	if auth_provider(owner.auth) != .Copilot {
		return false
	}
	if force || len(owner.auth.copilot_token) == 0 || owner.auth.expires_at <= time.to_unix_seconds(time.now()) + 300 {
		if refreshed, rerr := copilot_refresh_token(owner.auth, context.allocator); len(rerr) == 0 {
			owner.auth = refreshed
			owner.base_url = copilot_base_url(owner.auth, context.allocator)
			_ = copilot_save_auth(owner.auth)
			app.auth = owner.auth
			app.base_url = owner.base_url
			return true
		}
	} else if app != owner {
		app.auth = owner.auth
		app.base_url = owner.base_url
	}
	return false
}

// Retry & stream watchdog defaults (inspired by oh-my-pi, simplified for single-owner retries).
MAX_HTTP_RETRIES :: 5
RETRY_BASE_DELAY_MS :: 1000
RETRY_MAX_DELAY_MS :: 60_000
DEFAULT_STREAM_IDLE_TIMEOUT_SECS :: c.long(300)
MAX_EMPTY_COMPLETION_RETRIES :: 2
MAX_THINKING_DROP_RETRIES :: 1
MAX_STALL_CONTINUATIONS :: 2

is_retryable_http_status :: proc(status: i64) -> bool {
	return status == 408 || status == 429 || status >= 500
}

// Account/subscription quota or billing exhaustion errors should not be retried.
is_non_retryable_limit_error :: proc(body: string) -> bool {
	if len(body) == 0 {
		return false
	}
	lower := strings.to_lower(body, context.temp_allocator)
	patterns := [?]string{
		"insufficient_quota",
		"quota exceeded",
		"out of budget",
		"billing_not_active",
		"monthly usage limit reached",
		"gousagelimiterror",
		"freeusagelimiterror",
		"subscription_sharing_usage_limit_exceeded",
		"subscription_sharing_workplace_individual_usage_limit_exceeded",
	}
	for p in patterns {
		if strings.contains(lower, p) {
			return true
		}
	}
	return false
}

is_retryable_in_band_error :: proc(status: i64, msg: string) -> bool {
	if is_non_retryable_limit_error(msg) {
		return false
	}
	if status > 0 {
		return is_retryable_http_status(status)
	}
	if len(msg) == 0 {
		return false
	}
	lower := strings.to_lower(msg, context.temp_allocator)
	transient := [?]string{
		"overloaded",
		"rate limit",
		"too many requests",
		"server error",
		"internal error",
		"api_error",
		"temporarily unavailable",
		"service unavailable",
		"timeout",
		"timed out",
		"bad gateway",
		"upstream",
	}
	for p in transient {
		if strings.contains(lower, p) {
			return true
		}
	}
	return false
}

retry_backoff_ms :: proc(attempt: int, retry_after_secs: f64, base_delay_ms := RETRY_BASE_DELAY_MS) -> int {
	if retry_after_secs > 0 {
		ms := int(retry_after_secs * 1000.0)
		return clamp(ms, 250, RETRY_MAX_DELAY_MS)
	}
	// Exponential backoff: 1s, 2s, 4s, 8s, 16s... capped at RETRY_MAX_DELAY_MS (60s).
	ms := base_delay_ms
	for _ in 0 ..< attempt {
		if ms >= RETRY_MAX_DELAY_MS {
			return RETRY_MAX_DELAY_MS
		}
		ms *= 2
	}
	return min(ms, RETRY_MAX_DELAY_MS)
}

// Applies 75-100% jitter to exponential backoff to prevent thundering-herd retries across
// parallel sub-agents while honoring exact server Retry-After hints.
retry_backoff_jittered_ms :: proc(attempt: int, retry_after_secs: f64, base_delay_ms := RETRY_BASE_DELAY_MS) -> int {
	base := retry_backoff_ms(attempt, retry_after_secs, base_delay_ms)
	if retry_after_secs > 0 {
		return base
	}
	factor := 0.75 + rand.float64() * 0.25
	return max(int(f64(base) * factor), 250)
}

sleep_cancelable :: proc(app: ^App, total_ms: int) -> bool {
	remaining := total_ms
	for remaining > 0 {
		if app_is_cancelled(app) {
			return false
		}
		if app.parent_app == nil {
			task_input_poll(app)
			ui_tick_cursor(app)
		}
		step := min(remaining, 50)
		time.sleep(time.Duration(step) * time.Millisecond)
		remaining -= step
	}
	return !app_is_cancelled(app)
}

@(private = "file")
execute_streaming_request :: proc(
	app: ^App,
	api: API_Mode,
	path: string,
	payload: string,
	initiator: string,
	silent: bool,
) -> (s: Stream_Ctx, resp: HTTP_Response, herr: string, interrupted: bool) {
	auth_refreshed := false
	empty_retries := 0
	thinking_drop_retries := 0
	timeout_scale: i64 = 1

	for attempt := 0; attempt <= MAX_HTTP_RETRIES; attempt += 1 {
		url := fmt.tprintf("%s%s", provider_base_url(app), path)
		headers := provider_stream_headers(app, initiator)

		strings.builder_reset(&app.stream_think)
		strings.builder_reset(&app.stream_text)

		base_idle_ms := i64(app.idle_timeout_secs) * 1000 if app.idle_timeout_secs > 0 else 0
		base_first_ms := i64(app.timeout_secs) * 1000 if app.timeout_secs > 0 else 0
		if base_first_ms > 0 && base_idle_ms > base_first_ms {
			base_first_ms = base_idle_ms
		}

		now_tick := time.tick_now()
		s = Stream_Ctx {
			app                    = app,
			api                    = api,
			silent                 = silent,
			line_buf               = make([dynamic]byte, 0, 1024, context.temp_allocator),
			raw_body               = make([dynamic]byte, 0, 1024, context.temp_allocator),
			calls                  = make([dynamic]Pending_Call_Buf, 0, 4, context.temp_allocator),
			sig_buf                = strings.builder_make(context.temp_allocator),
			cur_block_idx          = -1,
			start_tick             = now_tick,
			last_progress_tick     = now_tick,
			last_byte_tick         = now_tick,
			first_event_timeout_ms = base_first_ms * timeout_scale,
			idle_timeout_ms        = base_idle_ms * timeout_scale,
		}

		// Disable libcurl's total wall-clock timeout (timeout_secs = 0) so long actively-streaming
		// responses are never killed mid-generation; first-event & idle watchdogs own deadlines.
		// Reuse the warm pooled handle on healthy attempts, and force a fresh socket on retries
		// or immediately after a previous stall/transport abort.
		use_fresh := attempt > 0 || app.force_fresh_connect
		app.force_fresh_connect = false
		resp, herr = http_request(
			"POST",
			url,
			headers,
			payload,
			sse_on_chunk,
			sse_on_progress,
			&s,
			timeout_secs = 0,
			reuse_handle = app.curl,
			fresh_connect = use_fresh,
			allocator = context.temp_allocator,
		)
		if s.abort_reason == .None && len(s.line_buf) > 0 {
			sse_handle_line(&s, string(s.line_buf[:]))
		}
		if s.abort_reason == .None && len(herr) == 0 && resp.status >= 200 && resp.status < 300 && !s.got_sse && len(s.raw_body) > 0 && (api == .Chat || api == .Auto) {
			parse_chat_completion_json(&s, string(s.raw_body[:]))
		}

		if s.abort_reason == .User_Cancelled || app_is_cancelled(app) {
			return s, resp, "cancelled", false
		}

		// Normalize watchdog aborts, in-band SSE error frames, and premature EOFs into a single decision flow.
		is_transient_stream_err := false
		switch s.abort_reason {
		case .First_Event_Timeout:
			elapsed_s := max(i64(time.duration_seconds(time.tick_since(s.start_tick))), s.first_event_timeout_ms / 1000)
			herr = fmt.tprintf("timed out waiting for first event (%ds)", elapsed_s)
			is_transient_stream_err = true
			app.force_fresh_connect = true
			timeout_scale = 2
		case .Idle_Stall:
			idle_s := max(i64(time.duration_seconds(time.tick_since(s.last_progress_tick))), s.idle_timeout_ms / 1000)
			if s.saw_thinking && !s.has_output {
				herr = fmt.tprintf("stream idle timeout (no progress for %ds after thinking)", idle_s)
			} else {
				herr = fmt.tprintf("stream idle timeout (no progress for %ds)", idle_s)
			}
			is_transient_stream_err = true
			app.force_fresh_connect = true
			timeout_scale = 2
		case .In_Band_Error:
			herr = fmt.tprintf("stream error: %s", s.in_band_error)
			is_transient_stream_err = is_retryable_in_band_error(s.in_band_status, s.in_band_error)
		case .None:
			if len(herr) > 0 {
				is_transient_stream_err = is_retryable_curl_code(resp.curl_code)
				if is_transient_stream_err {
					app.force_fresh_connect = true
				}
			} else if resp.status >= 200 && resp.status < 300 && s.got_sse && !s.saw_terminal && !s.saw_done_sentinel {
				herr = "stream closed prematurely before terminal event"
				is_transient_stream_err = true
				app.force_fresh_connect = true
			}
		case .User_Cancelled:
			return s, resp, "cancelled", false
		}

		has_visible_text := len(strings.trim_space(strings.to_string(app.stream_text))) > 0
		has_thinking := len(strings.trim_space(strings.to_string(app.stream_think))) > 0
		has_tool_calls := len(s.calls) > 0

		// Clean HTTP 2xx completion without stream errors.
		if len(herr) == 0 && resp.status >= 200 && resp.status < 300 {
			// Retry benign empty 200 completions (no visible text and no tool calls) up to MAX_EMPTY_COMPLETION_RETRIES.
			if !has_visible_text && !has_tool_calls && empty_retries < MAX_EMPTY_COMPLETION_RETRIES && attempt < MAX_HTTP_RETRIES {
				empty_retries += 1
				wait_ms := retry_backoff_jittered_ms(empty_retries - 1, 0, base_delay_ms = 500)
				if !silent {
					ui_stream_end(app)
					ui_info(
						app,
						"empty response from provider; retrying in %.1fs (%d/%d)...",
						f64(wait_ms) / 1000.0,
						empty_retries,
						MAX_EMPTY_COMPLETION_RETRIES,
					)
				}
				if !sleep_cancelable(app, wait_ms) {
					return s, resp, "cancelled", false
				}
				if !silent {
					ui_stream_begin(app)
				}
				continue
			}
			return s, resp, "", false
		}

		// Never silently replay once visible assistant text has been streamed to the user.
		// Signal `interrupted = true` on transient mid-stream drops so the agent loop can
		// preserve the partial turn and auto-continue cleanly.
		if has_visible_text {
			return s, resp, herr, is_transient_stream_err
		}

		// Thinking-only drops are replay-safe (no visible text or executed tools), bounded to 1 retry
		// so reasoning loops cannot burn the full retry budget.
		if has_thinking {
			if !is_transient_stream_err || thinking_drop_retries >= MAX_THINKING_DROP_RETRIES || attempt >= MAX_HTTP_RETRIES {
				return s, resp, herr, false
			}
			thinking_drop_retries += 1
		}

		// On HTTP 401 for Copilot, force-refresh token once and retry immediately.
		if len(herr) == 0 && resp.status == 401 && !auth_refreshed && auth_provider(app.auth) == .Copilot {
			if ensure_fresh_auth(app, force = true) {
				auth_refreshed = true
				attempt -= 1
				continue
			}
		}

		// Explicit server opt-outs and zero-quota plans fail fast.
		if resp.should_retry_set && !resp.should_retry {
			return s, resp, herr, false
		}
		if resp.status == 429 && resp.zero_rate_limit {
			return s, resp, herr, false
		}
		if resp.has_retry_after && resp.retry_after_secs > f64(RETRY_MAX_DELAY_MS) / 1000.0 {
			if len(herr) == 0 {
				herr = fmt.tprintf(
					"HTTP %d: server requested Retry-After %.0fs (exceeds %ds retry cap)",
					resp.status,
					resp.retry_after_secs,
					RETRY_MAX_DELAY_MS / 1000,
				)
			}
			return s, resp, herr, false
		}

		should_retry := false
		reason := ""
		if len(herr) > 0 {
			should_retry = is_transient_stream_err
			reason = herr
		} else if is_retryable_http_status(resp.status) && !is_non_retryable_limit_error(string(s.raw_body[:])) {
			should_retry = true
			reason = fmt.tprintf("HTTP %d", resp.status)
		}

		if !should_retry || attempt >= MAX_HTTP_RETRIES {
			return s, resp, herr, false
		}

		wait_ms := retry_backoff_jittered_ms(attempt, resp.retry_after_secs)
		if !silent {
			ui_stream_end(app)
			ui_info(
				app,
				"transient error (%s); retrying in %.1fs (%d/%d)...",
				reason,
				f64(wait_ms) / 1000.0,
				attempt + 1,
				MAX_HTTP_RETRIES,
			)
		}
		if !sleep_cancelable(app, wait_ms) {
			return s, resp, "cancelled", false
		}
		if !silent {
			ui_stream_begin(app)
		}
	}
	return s, resp, herr, false
}

// Streams one assistant turn into app.stream_think / app.stream_text and returns the completed Turn.
// When `interrupted == true`, visible text was emitted before a transient mid-stream drop; `turn`
// holds the preserved partial text (with tool_calls stripped so truncated tool args never run).
// When silent=true (used by sub-agents), suppresses terminal streaming output while preserving tool calls and usage.
copilot_stream_turn :: proc(app: ^App, initiator: string, silent := false) -> (turn: Turn, err_msg: string, interrupted: bool) {
	// Auto-refresh Copilot token if approaching expiry during a long session.
	_ = ensure_fresh_auth(app)

	api := copilot_resolve_api(app)
	path, payload := build_request_json(app, api)

	app.is_streaming = true
	if app.parent_app == nil {
		app.cancel = false
	}
	if !silent {
		ui_stream_begin(app)
	}

	s, resp, herr, was_interrupted := execute_streaming_request(app, api, path, payload, initiator, silent = silent)

	// SIERRA v1.6.0 rejects function tools on non-OpenAI models (400 unsupported_feature) and
	// currently on gpt-6.1-sol/gpt-6-luna (400 reasoning_effort). Fall back once to chat-only
	// (no tools) and remember for this session so calls still succeed until SIERRA fixes it.
	if len(herr) == 0 && resp.status == 400 && auth_provider(app.auth) == .Sierra && copilot_model_supports_tools(app) && len(app.tools) > 0 {
		raw_err := string(s.raw_body[:])
		if sierra_is_tools_unsupported_error(raw_err) {
			sierra_mark_model_no_tools(app, app.model)
			if !silent {
				ui_stream_end(app)
				ui_info(app, "SIERRA rejected tool calling for %s; retrying without tools (chat-only for this session)", app.model)
				ui_stream_begin(app)
			}
			path, payload = build_request_json(app, api, disable_tools = true)
			s, resp, herr, was_interrupted = execute_streaming_request(app, api, path, payload, initiator, silent = silent)
		}
	}

	app.is_streaming = false
	if !silent {
		ui_stream_end(app)
	}

	if was_interrupted {
		if s.usage_seen {
			app_record_turn_usage(app, s.usage)
		}
		alloc := app_session_allocator(app)
		// Only persist thinking_sig when the thinking block cleanly completed so truncated
		// signatures never trigger HTTP 400 errors on continuation turns.
		think_sig := strings.clone(strings.to_string(s.sig_buf), alloc) if s.thinking_sig_complete else ""
		turn = Turn {
			role         = .Assistant,
			text         = strings.clone(strings.to_string(app.stream_text), alloc),
			thinking     = strings.clone(strings.to_string(app.stream_think), alloc),
			thinking_sig = think_sig,
		}
		return turn, strings.clone(herr, context.allocator), true
	}

	if len(herr) > 0 {
		if app_is_cancelled(app) {
			return {}, "cancelled", false
		}
		return {}, strings.clone(herr, context.allocator), false
	}
	if resp.status < 200 || resp.status >= 300 {
		raw_err := string(s.raw_body[:])
		if len(raw_err) > 4096 {
			raw_err = raw_err[:4096]
		}
		return {}, fmt.aprintf("POST %s failed (%d): %s", path, resp.status, raw_err, allocator = context.allocator), false
	}

	if s.usage_seen {
		app_record_turn_usage(app, s.usage)
	}

	alloc := app_session_allocator(app)
	calls: []Tool_Call
	if len(s.calls) > 0 {
		calls = make([]Tool_Call, len(s.calls), alloc)
		for c, i in s.calls {
			calls[i] = Tool_Call {
				id          = strings.clone(c.id, alloc),
				name        = strings.clone(c.name, alloc),
				arguments   = strings.clone(strings.to_string(c.args), alloc),
				thought_sig = strings.clone(c.thought_sig, alloc) if len(c.thought_sig) > 0 else "",
			}
		}
	}

	turn = Turn {
		role         = .Assistant,
		text         = strings.clone(strings.to_string(app.stream_text), alloc),
		thinking     = strings.clone(strings.to_string(app.stream_think), alloc),
		thinking_sig = strings.clone(strings.to_string(s.sig_buf), alloc),
		tool_calls   = calls,
	}
	return turn, "", false
}

@(private = "file")
build_simple_text_request_json :: proc(
	app: ^App,
	api: API_Mode,
	system_prompt: string,
	user_prompt: string,
) -> (path: string, body: string) {
	b := strings.builder_make(context.temp_allocator)
	switch api {
	case .Responses:
		path = "/responses"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		strings.write_string(&b, `,"stream":true`)
		if len(system_prompt) > 0 {
			strings.write_string(&b, `,"instructions":`)
			write_json_string(&b, system_prompt)
		}
		if len(app.thinking_level) > 0 {
			strings.write_string(&b, `,"reasoning":{"effort":`)
			write_json_string(&b, app.thinking_level)
			strings.write_string(&b, `,"summary":"auto"}`)
		}
		strings.write_string(&b, `,"input":[{"role":"user","content":`)
		write_json_string(&b, user_prompt)
		strings.write_string(&b, `}]}`)

	case .Messages:
		path = "/v1/messages"
		max_tok, think_budget := anthropic_thinking_params(app)
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		fmt.sbprintf(&b, `,"max_tokens":%d,"stream":true`, max_tok)
		if len(system_prompt) > 0 {
			strings.write_string(&b, `,"system":`)
			write_json_string(&b, system_prompt)
		}
		if think_budget > 0 {
			fmt.sbprintf(&b, `,"thinking":{{"type":"enabled","budget_tokens":%d}}`, think_budget)
		}
		strings.write_string(&b, `,"messages":[{"role":"user","content":`)
		write_json_string(&b, user_prompt)
		strings.write_string(&b, `}]}`)

	case .Chat, .Auto:
		prov := auth_provider(app.auth)
		is_sierra := prov == .Sierra
		is_ollama := prov == .Ollama
		is_gemini := prov == .Gemini
		path = "/v1/chat/completions" if (is_sierra || is_ollama) else "/chat/completions"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		if is_sierra {
			strings.write_string(&b, `,"stream":true`)
		} else {
			strings.write_string(&b, `,"stream":true,"stream_options":{"include_usage":true}`)
			if len(app.thinking_level) > 0 {
				effort := app.thinking_level
				if (is_ollama || is_gemini) && effort == "off" {
					effort = "none"
				}
				strings.write_string(&b, `,"reasoning_effort":`)
				write_json_string(&b, effort)
			}
		}
		strings.write_string(&b, `,"messages":[`)
		if len(system_prompt) > 0 {
			strings.write_string(&b, `{"role":"system","content":`)
			write_json_string(&b, system_prompt)
			strings.write_string(&b, `},`)
		}
		strings.write_string(&b, `{"role":"user","content":`)
		write_json_string(&b, user_prompt)
		strings.write_string(&b, `}]}`)
	}
	return path, strings.to_string(b)
}

// Standalone silent LLM completion (no tools) used for context compaction summarization.
// Records token/cost totals without overwriting app.stats.context_tokens.
copilot_complete_text :: proc(
	app: ^App,
	system_prompt: string,
	user_prompt: string,
	initiator := "agent",
	allocator := context.temp_allocator,
) -> (text: string, err_msg: string) {
	_ = ensure_fresh_auth(app)

	api := copilot_resolve_api(app)
	path, payload := build_simple_text_request_json(app, api, system_prompt, user_prompt)

	app.is_streaming = true
	app.cancel = false

	s, resp, herr, _ := execute_streaming_request(app, api, path, payload, initiator, silent = true)

	app.is_streaming = false

	if len(herr) > 0 {
		if app.cancel {
			return "", "cancelled"
		}
		return "", strings.clone(herr, context.allocator)
	}
	if resp.status < 200 || resp.status >= 300 {
		raw_err := string(s.raw_body[:])
		if len(raw_err) > 4096 {
			raw_err = raw_err[:4096]
		}
		return "", fmt.aprintf("POST %s failed (%d): %s", path, resp.status, raw_err, allocator = context.allocator)
	}

	if s.usage_seen {
		// Add summarization tokens & cost to cumulative totals without clobbering context_tokens.
		prev_ctx := app.stats.context_tokens
		app_record_turn_usage(app, s.usage)
		app.stats.context_tokens = prev_ctx
	}

	return strings.clone(strings.to_string(app.stream_text), allocator), ""
}
