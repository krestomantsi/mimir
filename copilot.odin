package mimir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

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
	id:        string,
	name:      string,
	arguments: string,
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
		out[i].capabilities.supports.tool_calls = true
	}
	return out, ""
}

copilot_fetch_models :: proc(
	app: ^App,
	allocator := context.allocator,
) -> (models: []Copilot_Model, raw_json: string, err_msg: string) {
	if auth_provider(app.auth) == .Sierra {
		url := fmt.tprintf("%s/v1/chat/completions/models", app.base_url)
		headers := sierra_headers(app.auth.sierra_api_key, {"Accept: application/json"})
		resp, herr := http_request("GET", url, headers, timeout_secs = 30, reuse_handle = app.curl, allocator = allocator)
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

	url := fmt.tprintf("%s/models", app.base_url)
	headers := copilot_headers(app.auth.copilot_token, {"Accept: application/json"})
	resp, herr := http_request("GET", url, headers, timeout_secs = 30, reuse_handle = app.curl, allocator = allocator)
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
	if auth_provider(app.auth) == .Sierra {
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

build_request_json :: proc(app: ^App, api: API_Mode) -> (path: string, body: string) {
	b := strings.builder_make(context.temp_allocator)
	sys_prompt := effective_system_prompt(app, context.temp_allocator)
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
		is_sierra := auth_provider(app.auth) == .Sierra
		path = "/v1/chat/completions" if is_sierra else "/chat/completions"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		if is_sierra {
			strings.write_string(&b, `,"stream":true`)
		} else {
			strings.write_string(&b, `,"stream":true,"stream_options":{"include_usage":true}`)
			if len(app.thinking_level) > 0 {
				strings.write_string(&b, `,"reasoning_effort":`)
				write_json_string(&b, app.thinking_level)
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
				if len(t.text) > 0 || len(t.tool_calls) == 0 {
					strings.write_string(&b, `,"content":`)
					write_json_string(&b, t.text)
				}
				if !is_sierra && len(t.thinking_sig) > 0 {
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
						strings.write_string(&b, `}}`)
					}
					strings.write_byte(&b, ']')
				}
				strings.write_byte(&b, '}')
			case .Tool_Result:
				strings.write_string(&b, `{"role":"tool","tool_call_id":`)
				write_json_string(&b, t.call_id)
				strings.write_string(&b, `,"content":`)
				write_json_string(&b, t.text)
				strings.write_byte(&b, '}')
			}
		}
		strings.write_byte(&b, ']')
		if len(app.tools) > 0 {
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
	id:   string,
	name: string,
	args: strings.Builder,
}

Stream_Ctx :: struct {
	app:           ^App,
	api:           API_Mode,
	silent:        bool,
	line_buf:      [dynamic]byte,
	raw_body:      [dynamic]byte,
	calls:         [dynamic]Pending_Call_Buf,
	sig_buf:       strings.Builder,
	cur_block_idx: int,
	got_sse:       bool,
	usage:         Turn_Usage,
	usage_seen:    bool,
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
		choices: []struct {
			delta: struct {
				content:           string `json:"content"`,
				reasoning_content: string `json:"reasoning_content"`,
				reasoning_text:    string `json:"reasoning_text"`,
				reasoning_opaque:  string `json:"reasoning_opaque"`,
				tool_calls:        []struct {
					index:    int    `json:"index"`,
					id:       string `json:"id"`,
					function: struct {
						name:      string `json:"name"`,
						arguments: string `json:"arguments"`,
					} `json:"function"`,
				} `json:"tool_calls"`,
			} `json:"delta"`,
			message: struct {
				content:           string `json:"content"`,
				reasoning_content: string `json:"reasoning_content"`,
				reasoning_text:    string `json:"reasoning_text"`,
				reasoning_opaque:  string `json:"reasoning_opaque"`,
				tool_calls:        []struct {
					index:    int    `json:"index"`,
					id:       string `json:"id"`,
					function: struct {
						name:      string `json:"name"`,
						arguments: string `json:"arguments"`,
					} `json:"function"`,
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
	}
	for ch in chunk.choices {
		// Streaming responses populate `delta`; non-streaming responses populate `message`.
		msg := ch.delta
		if len(msg.content) == 0 && len(msg.reasoning_content) == 0 && len(msg.reasoning_text) == 0 && len(msg.reasoning_opaque) == 0 && len(msg.tool_calls) == 0 {
			msg = ch.message
		}
		think := msg.reasoning_content if len(msg.reasoning_content) > 0 else msg.reasoning_text
		if len(think) > 0 {
			strings.write_string(&app.stream_think, think)
			if !s.silent { ui_stream_thinking(app, think) }
		}
		if len(msg.reasoning_opaque) > 0 {
			strings.write_string(&s.sig_buf, msg.reasoning_opaque)
		}
		if len(msg.content) > 0 {
			strings.write_string(&app.stream_text, msg.content)
			if !s.silent { ui_stream_text(app, msg.content) }
		}
		for tc, ti in msg.tool_calls {
			idx := tc.index
			if idx == 0 && ti > 0 {
				idx = ti
			}
			slot := ensure_call_slot(s, idx)
			if len(tc.id) > 0            { slot.id = strings.clone(tc.id, context.temp_allocator) }
			if len(tc.function.name) > 0 { slot.name = strings.clone(tc.function.name, context.temp_allocator) }
			if len(tc.function.arguments) > 0 {
				strings.write_string(&slot.args, tc.function.arguments)
			}
		}
	}
}

sse_handle_line :: proc(s: ^Stream_Ctx, line: string) {
	trimmed := strings.trim_right(line, "\r")
	if !strings.has_prefix(trimmed, "data:") {
		return
	}
	s.got_sse = true
	data := strings.trim_space(trimmed[len("data:"):])
	if len(data) == 0 || data == "[DONE]" {
		return
	}

	app := s.app
	switch s.api {
	case .Responses:
		ev: struct {
			type:  string `json:"type"`,
			delta: string `json:"delta"`,
			item:  struct {
				type:      string `json:"type"`,
				call_id:   string `json:"call_id"`,
				name:      string `json:"name"`,
				arguments: string `json:"arguments"`,
			} `json:"item"`,
			response: struct {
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
			return
		}
		switch ev.type {
		case "response.reasoning_summary_text.delta":
			if len(ev.delta) > 0 {
				strings.write_string(&app.stream_think, ev.delta)
				if !s.silent { ui_stream_thinking(app, ev.delta) }
			}
		case "response.output_text.delta":
			if len(ev.delta) > 0 {
				strings.write_string(&app.stream_text, ev.delta)
				if !s.silent { ui_stream_text(app, ev.delta) }
			}
		case "response.output_item.done":
			if ev.item.type == "function_call" && len(ev.item.name) > 0 {
				slot := ensure_call_slot(s, len(s.calls))
				slot.id = strings.clone(ev.item.call_id, context.temp_allocator)
				slot.name = strings.clone(ev.item.name, context.temp_allocator)
				strings.write_string(&slot.args, ev.item.arguments)
			}
		case "response.completed":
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
		}

	case .Messages:
		ev: struct {
			type:          string `json:"type"`,
			index:         int    `json:"index"`,
			message:       struct {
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
			delta:         struct {
				type:         string `json:"type"`,
				text:         string `json:"text"`,
				thinking:     string `json:"thinking"`,
				signature:    string `json:"signature"`,
				partial_json: string `json:"partial_json"`,
			} `json:"delta"`,
			usage:         struct {
				input_tokens:                i64 `json:"input_tokens"`,
				output_tokens:               i64 `json:"output_tokens"`,
				cache_read_input_tokens:     i64 `json:"cache_read_input_tokens"`,
				cache_creation_input_tokens: i64 `json:"cache_creation_input_tokens"`,
			} `json:"usage"`,
		}
		if json.unmarshal_string(data, &ev, allocator = context.temp_allocator) != nil {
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
			if ev.content_block.type == "tool_use" {
				s.cur_block_idx = len(s.calls)
				slot := ensure_call_slot(s, s.cur_block_idx)
				slot.id = strings.clone(ev.content_block.id, context.temp_allocator)
				slot.name = strings.clone(ev.content_block.name, context.temp_allocator)
			}
		case "content_block_delta":
			switch ev.delta.type {
			case "thinking_delta":
				if len(ev.delta.thinking) > 0 {
					strings.write_string(&app.stream_think, ev.delta.thinking)
					if !s.silent { ui_stream_thinking(app, ev.delta.thinking) }
				}
			case "signature_delta":
				strings.write_string(&s.sig_buf, ev.delta.signature)
			case "text_delta":
				if len(ev.delta.text) > 0 {
					strings.write_string(&app.stream_text, ev.delta.text)
					if !s.silent { ui_stream_text(app, ev.delta.text) }
				}
			case "input_json_delta":
				if s.cur_block_idx >= 0 && s.cur_block_idx < len(s.calls) {
					strings.write_string(&s.calls[s.cur_block_idx].args, ev.delta.partial_json)
				}
			}
		case "message_delta":
			if ev.usage.input_tokens > 0 {
				s.usage.input_tokens = ev.usage.input_tokens + ev.usage.cache_read_input_tokens + ev.usage.cache_creation_input_tokens
				s.usage.cached_tokens = ev.usage.cache_read_input_tokens
				s.usage.cache_write_tokens = ev.usage.cache_creation_input_tokens
				s.usage_seen = true
			}
			if ev.usage.output_tokens > 0 {
				s.usage.output_tokens = ev.usage.output_tokens
				s.usage_seen = true
			}
		}

	case .Chat, .Auto:
		parse_chat_completion_json(s, data)
	}
}

@(private = "file")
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
		return false
	}
	if !s.got_sse {
		append(&s.raw_body, ..chunk)
	}
	for b in chunk {
		if b == '\n' {
			sse_handle_line(s, string(s.line_buf[:]))
			clear(&s.line_buf)
		} else {
			append(&s.line_buf, b)
		}
	}
	return !app_is_cancelled(s.app)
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
	return !app_is_cancelled(s.app)
}

@(private = "file")
provider_stream_headers :: proc(app: ^App, initiator: string) -> []string {
	owner := app.parent_app if app.parent_app != nil else app
	sync.mutex_lock(&owner.auth_mu)
	auth_snap := owner.auth
	sync.mutex_unlock(&owner.auth_mu)

	if auth_provider(auth_snap) == .Sierra {
		return sierra_headers(
			auth_snap.sierra_api_key,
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

// Pi-aligned retry defaults (settings-defaults.js / utils/retry.js).
MAX_HTTP_RETRIES :: 3
RETRY_BASE_DELAY_MS :: 2000
RETRY_MAX_DELAY_MS :: 60_000

is_retryable_http_status :: proc(status: i64) -> bool {
	return status == 408 ||
		status == 429 ||
		status == 500 ||
		status == 502 ||
		status == 503 ||
		status == 504 ||
		status == 520 ||
		status == 524 ||
		status == 525 ||
		status == 529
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

retry_backoff_ms :: proc(attempt: int, retry_after_secs: f64) -> int {
	if retry_after_secs > 0 {
		ms := int(retry_after_secs * 1000.0)
		return clamp(ms, 250, RETRY_MAX_DELAY_MS)
	}
	// Exponential backoff: 2s, 4s, 8s... capped at RETRY_MAX_DELAY_MS (60s).
	ms := RETRY_BASE_DELAY_MS
	for _ in 0 ..< attempt {
		ms *= 2
	}
	return min(ms, RETRY_MAX_DELAY_MS)
}

@(private = "file")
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
) -> (s: Stream_Ctx, resp: HTTP_Response, herr: string) {
	auth_refreshed := false

	for attempt := 0; attempt <= MAX_HTTP_RETRIES; attempt += 1 {
		url := fmt.tprintf("%s%s", provider_base_url(app), path)
		headers := provider_stream_headers(app, initiator)

		strings.builder_reset(&app.stream_think)
		strings.builder_reset(&app.stream_text)

		s = Stream_Ctx {
			app           = app,
			api           = api,
			silent        = silent,
			line_buf      = make([dynamic]byte, 0, 1024, context.temp_allocator),
			raw_body      = make([dynamic]byte, 0, 1024, context.temp_allocator),
			calls         = make([dynamic]Pending_Call_Buf, 0, 4, context.temp_allocator),
			sig_buf       = strings.builder_make(context.temp_allocator),
			cur_block_idx = -1,
		}

		resp, herr = http_request(
			"POST",
			url,
			headers,
			payload,
			sse_on_chunk,
			sse_on_progress,
			&s,
			timeout_secs = app.timeout_secs,
			reuse_handle = app.curl,
			allocator = context.temp_allocator,
		)
		if len(s.line_buf) > 0 {
			sse_handle_line(&s, string(s.line_buf[:]))
		}
		if len(herr) == 0 && resp.status >= 200 && resp.status < 300 && !s.got_sse && len(s.raw_body) > 0 && (api == .Chat || api == .Auto) {
			parse_chat_completion_json(&s, string(s.raw_body[:]))
		}

		if app_is_cancelled(app) {
			return s, resp, herr
		}

		// Never retry if partial assistant content was already emitted to the user.
		partial_output := strings.builder_len(app.stream_text) > 0 || strings.builder_len(app.stream_think) > 0 || len(s.calls) > 0
		if partial_output {
			return s, resp, herr
		}

		// On HTTP 401 for Copilot, force-refresh token once and retry immediately.
		if len(herr) == 0 && resp.status == 401 && !auth_refreshed && auth_provider(app.auth) == .Copilot {
			if ensure_fresh_auth(app, force = true) {
				auth_refreshed = true
				attempt -= 1
				continue
			}
		}

		should_retry := false
		reason := ""
		if len(herr) > 0 {
			should_retry = true
			reason = herr
		} else if is_retryable_http_status(resp.status) && !is_non_retryable_limit_error(string(s.raw_body[:])) {
			should_retry = true
			reason = fmt.tprintf("HTTP %d", resp.status)
		}

		if !should_retry || attempt >= MAX_HTTP_RETRIES {
			return s, resp, herr
		}

		wait_ms := retry_backoff_ms(attempt, resp.retry_after_secs)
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
			return s, resp, "cancelled"
		}
		if !silent {
			ui_stream_begin(app)
		}
	}
	return s, resp, herr
}

// Streams one assistant turn into app.stream_think / app.stream_text and returns the completed Turn.
// When silent=true (used by sub-agents), suppresses terminal streaming output while preserving tool calls and usage.
copilot_stream_turn :: proc(app: ^App, initiator: string, silent := false) -> (turn: Turn, err_msg: string) {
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

	s, resp, herr := execute_streaming_request(app, api, path, payload, initiator, silent = silent)

	app.is_streaming = false
	if !silent {
		ui_stream_end(app)
	}

	if len(herr) > 0 {
		if app_is_cancelled(app) {
			return {}, "cancelled"
		}
		return {}, strings.clone(herr, context.allocator)
	}
	if resp.status < 200 || resp.status >= 300 {
		raw_err := string(s.raw_body[:])
		if len(raw_err) > 4096 {
			raw_err = raw_err[:4096]
		}
		return {}, fmt.aprintf("POST %s failed (%d): %s", path, resp.status, raw_err, allocator = context.allocator)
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
				id        = strings.clone(c.id, alloc),
				name      = strings.clone(c.name, alloc),
				arguments = strings.clone(strings.to_string(c.args), alloc),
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
	return turn, ""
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
		is_sierra := auth_provider(app.auth) == .Sierra
		path = "/v1/chat/completions" if is_sierra else "/chat/completions"
		strings.write_string(&b, `{"model":`)
		write_json_string(&b, app.model)
		if is_sierra {
			strings.write_string(&b, `,"stream":true`)
		} else {
			strings.write_string(&b, `,"stream":true,"stream_options":{"include_usage":true}`)
			if len(app.thinking_level) > 0 {
				strings.write_string(&b, `,"reasoning_effort":`)
				write_json_string(&b, app.thinking_level)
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

	s, resp, herr := execute_streaming_request(app, api, path, payload, initiator, silent = true)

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
