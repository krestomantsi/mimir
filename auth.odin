package mimir

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

COPILOT_CLIENT_ID             :: "Iv1.b507a08c87ecfe98"
COPILOT_USER_AGENT            :: "GitHubCopilotChat/0.35.0"
COPILOT_EDITOR_VERSION        :: "vscode/1.107.0"
COPILOT_EDITOR_PLUGIN_VERSION :: "copilot-chat/0.35.0"
COPILOT_INTEGRATION_ID        :: "vscode-chat"
COPILOT_API_VERSION           :: "2026-06-01"
COPILOT_DEFAULT_BASE_URL      :: "https://api.individual.githubcopilot.com"
SIERRA_DEFAULT_BASE_URL       :: "https://api.sierra.absconsulting.com"
OLLAMA_DEFAULT_BASE_URL       :: "http://127.0.0.1:11434"
GEMINI_DEFAULT_BASE_URL       :: "https://generativelanguage.googleapis.com/v1beta/openai"

Provider :: enum {
	Copilot,
	Sierra,
	Ollama,
	Gemini,
}

provider_name :: proc(p: Provider) -> string {
	switch p {
	case .Copilot: return "copilot"
	case .Sierra:  return "sierra"
	case .Ollama:  return "ollama"
	case .Gemini:  return "gemini"
	}
	return "copilot"
}

parse_provider :: proc(s: string) -> (p: Provider, ok: bool) {
	switch strings.to_lower(s, context.temp_allocator) {
	case "copilot", "github", "github-copilot":
		return .Copilot, true
	case "sierra", "abs", "abs-sierra":
		return .Sierra, true
	case "ollama", "local":
		return .Ollama, true
	case "gemini", "google", "google-gemini":
		return .Gemini, true
	}
	return .Copilot, false
}

Copilot_Auth :: struct {
	provider:          string `json:"provider,omitempty"`, // "", "copilot", "sierra", "ollama", or "gemini"
	github_token:      string `json:"github_token,omitempty"`,
	copilot_token:     string `json:"copilot_token,omitempty"`,
	expires_at:        i64    `json:"expires_at,omitempty"`, // Unix timestamp (seconds)
	enterprise_domain: string `json:"enterprise_domain,omitempty"`,
	sierra_api_key:    string `json:"sierra_api_key,omitempty"`,
	sierra_base_url:   string `json:"sierra_base_url,omitempty"`,
	ollama_base_url:   string `json:"ollama_base_url,omitempty"`,
	gemini_api_key:    string `json:"gemini_api_key,omitempty"`,
	gemini_base_url:   string `json:"gemini_base_url,omitempty"`,
}

auth_provider :: proc(auth: Copilot_Auth) -> Provider {
	if p, ok := parse_provider(auth.provider); ok {
		return p
	}
	if len(auth.sierra_api_key) > 0 && len(auth.github_token) == 0 && len(auth.copilot_token) == 0 {
		return .Sierra
	}
	if len(auth.gemini_api_key) > 0 && len(auth.github_token) == 0 && len(auth.copilot_token) == 0 {
		return .Gemini
	}
	if len(auth.ollama_base_url) > 0 && len(auth.github_token) == 0 && len(auth.copilot_token) == 0 {
		return .Ollama
	}
	return .Copilot
}

auth_has_saved_data :: proc(auth: Copilot_Auth) -> bool {
	has_copilot := len(auth.github_token) > 0 || len(auth.copilot_token) > 0
	has_sierra := len(auth.sierra_api_key) > 0
	has_gemini := len(auth.gemini_api_key) > 0
	has_ollama := auth_provider(auth) == .Ollama || len(auth.ollama_base_url) > 0
	return has_copilot || has_sierra || has_gemini || has_ollama
}

auth_has_credentials :: proc(auth: Copilot_Auth) -> bool {
	switch auth_provider(auth) {
	case .Ollama:
		return true
	case .Sierra:
		return len(auth.sierra_api_key) > 0
	case .Gemini:
		return len(auth.gemini_api_key) > 0
	case .Copilot:
		return len(auth.copilot_token) > 0
	}
	return false
}

ollama_normalize_base_url :: proc(raw: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_right(strings.trim_space(raw), "/")
	if len(trimmed) == 0 {
		return strings.clone(OLLAMA_DEFAULT_BASE_URL, allocator)
	}
	if !strings.has_prefix(trimmed, "http://") && !strings.has_prefix(trimmed, "https://") {
		return fmt.aprintf("http://%s", trimmed, allocator = allocator)
	}
	return strings.clone(trimmed, allocator)
}

ollama_env_base_url :: proc(allocator := context.temp_allocator) -> (url: string, found: bool) {
	if env_url, ok := os.lookup_env_alloc("OLLAMA_BASE_URL", context.temp_allocator); ok && len(strings.trim_space(env_url)) > 0 {
		return ollama_normalize_base_url(env_url, allocator), true
	}
	if env_host, ok := os.lookup_env_alloc("OLLAMA_HOST", context.temp_allocator); ok && len(strings.trim_space(env_host)) > 0 {
		return ollama_normalize_base_url(env_host, allocator), true
	}
	return "", false
}

ollama_headers :: proc(extra: []string = nil, allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, 0, len(extra), allocator)
	for h in extra {
		append(&list, h)
	}
	return list[:]
}

sierra_headers :: proc(api_key: string, extra: []string = nil, allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, 0, 1 + len(extra), allocator)
	append(&list, fmt.aprintf("Api-Key: %s", api_key, allocator = allocator))
	for h in extra {
		append(&list, h)
	}
	return list[:]
}

gemini_env_api_key :: proc(allocator := context.temp_allocator) -> (key: string, found: bool) {
	if env_key, ok := os.lookup_env_alloc("GEMINI_API_KEY", context.temp_allocator); ok && len(strings.trim_space(env_key)) > 0 {
		return strings.clone(strings.trim_space(env_key), allocator), true
	}
	if env_key, ok := os.lookup_env_alloc("GOOGLE_API_KEY", context.temp_allocator); ok && len(strings.trim_space(env_key)) > 0 {
		return strings.clone(strings.trim_space(env_key), allocator), true
	}
	return "", false
}

gemini_headers :: proc(api_key: string, extra: []string = nil, allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, 0, 1 + len(extra), allocator)
	append(&list, fmt.aprintf("Authorization: Bearer %s", api_key, allocator = allocator))
	for h in extra {
		append(&list, h)
	}
	return list[:]
}

provider_headers :: proc(auth: Copilot_Auth, extra: []string = nil, allocator := context.temp_allocator) -> []string {
	switch auth_provider(auth) {
	case .Ollama:
		return ollama_headers(extra, allocator)
	case .Sierra:
		return sierra_headers(auth.sierra_api_key, extra, allocator)
	case .Gemini:
		return gemini_headers(auth.gemini_api_key, extra, allocator)
	case .Copilot:
		return copilot_headers(auth.copilot_token, extra, allocator)
	}
	return copilot_headers(auth.copilot_token, extra, allocator)
}

copilot_headers :: proc(token: string, extra: []string = nil, allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, 0, 6 + len(extra), allocator)
	append(
		&list,
		fmt.aprintf("Authorization: Bearer %s", token, allocator = allocator),
		"User-Agent: " + COPILOT_USER_AGENT,
		"Editor-Version: " + COPILOT_EDITOR_VERSION,
		"Editor-Plugin-Version: " + COPILOT_EDITOR_PLUGIN_VERSION,
		"Copilot-Integration-Id: " + COPILOT_INTEGRATION_ID,
		"X-GitHub-Api-Version: " + COPILOT_API_VERSION,
	)
	for h in extra {
		append(&list, h)
	}
	return list[:]
}

copilot_auth_file_path :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	if cfg_dir, err := os.user_config_dir(context.temp_allocator); err == nil {
		joined, jerr := filepath.join({cfg_dir, "mimir", "auth.json"}, allocator)
		return joined, jerr == nil
	}
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return "", false
	}
	joined, jerr := filepath.join({home, ".config", "mimir", "auth.json"}, allocator)
	return joined, jerr == nil
}

copilot_save_auth :: proc(auth: Copilot_Auth) -> string {
	path, ok := copilot_auth_file_path(context.temp_allocator)
	if !ok {
		return "failed to determine config directory"
	}
	dir := filepath.dir(path)
	if err := os.make_directory_all(dir); err != nil && err != .Exist {
		return fmt.aprintf("failed to create config dir %s: %v", dir, err)
	}
	data, merr := json.marshal(auth, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return fmt.aprintf("failed to marshal auth: %v", merr)
	}
	if werr := os.write_entire_file(path, data, {.Read_User, .Write_User}); werr != nil {
		return fmt.aprintf("failed to write %s: %v", path, werr)
	}
	return ""
}

copilot_load_saved_auth :: proc(allocator := context.allocator) -> (auth: Copilot_Auth, ok: bool) {
	path, path_ok := copilot_auth_file_path(context.temp_allocator)
	if !path_ok {
		return {}, false
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || json.unmarshal(data, &auth, allocator = allocator) != nil {
		return {}, false
	}
	return auth, auth_has_saved_data(auth)
}

@(private = "file")
try_load_pi_auth :: proc(allocator := context.allocator) -> (auth: Copilot_Auth, ok: bool) {
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return {}, false
	}
	pi_path, jerr := filepath.join({home, ".pi", "agent", "auth.json"}, context.temp_allocator)
	if jerr != nil {
		return {}, false
	}
	data, rerr := os.read_entire_file(pi_path, context.temp_allocator)
	if rerr != nil {
		return {}, false
	}
	pi: struct {
		github_copilot: struct {
			refresh:        string `json:"refresh"`,
			access:         string `json:"access"`,
			expires:        i64    `json:"expires"`,
			enterprise_url: string `json:"enterpriseUrl"`,
		} `json:"github-copilot"`,
	}
	if json.unmarshal(data, &pi, allocator = context.temp_allocator) != nil {
		return {}, false
	}
	c := pi.github_copilot
	if len(c.refresh) == 0 && len(c.access) == 0 {
		return {}, false
	}
	return Copilot_Auth {
		github_token      = strings.clone(c.refresh, allocator),
		copilot_token     = strings.clone(c.access, allocator),
		expires_at        = c.expires / 1000,
		enterprise_domain = strings.clone(c.enterprise_url, allocator) if len(c.enterprise_url) > 0 else "",
	}, true
}

copilot_login_device_flow :: proc(enterprise_domain := "", allocator := context.allocator) -> (auth: Copilot_Auth, err_msg: string) {
	domain := enterprise_domain if len(enterprise_domain) > 0 else "github.com"
	headers := []string{
		"Accept: application/json",
		"Content-Type: application/x-www-form-urlencoded",
		"User-Agent: " + COPILOT_USER_AGENT,
	}

	resp, herr := http_request(
		"POST",
		fmt.tprintf("https://%s/login/device/code", domain),
		headers,
		"client_id=" + COPILOT_CLIENT_ID + "&scope=read%3Auser",
		timeout_secs = 30,
		allocator = context.temp_allocator,
	)
	if len(herr) > 0 {
		return {}, herr
	}
	if resp.status < 200 || resp.status >= 300 {
		return {}, fmt.aprintf("device code request failed (%d): %s", resp.status, resp.body, allocator = allocator)
	}

	dev: struct {
		device_code:      string `json:"device_code"`,
		user_code:        string `json:"user_code"`,
		verification_uri: string `json:"verification_uri"`,
		expires_in:       i64    `json:"expires_in"`,
		interval:         i64    `json:"interval"`,
	}
	if uerr := json.unmarshal_string(resp.body, &dev, allocator = context.temp_allocator); uerr != nil {
		return {}, fmt.aprintf("failed to parse device code response: %v", uerr, allocator = allocator)
	}
	if len(dev.device_code) == 0 || len(dev.user_code) == 0 || len(dev.verification_uri) == 0 {
		return {}, "device code response missing required fields"
	}

	fmt.eprintf("\nOpen %s in your browser and enter code: %s\nWaiting for authorization...\n", dev.verification_uri, dev.user_code)

	interval := dev.interval if dev.interval > 0 else 5
	deadline := time.to_unix_seconds(time.now()) + (dev.expires_in if dev.expires_in > 0 else 900)
	token_url := fmt.tprintf("https://%s/login/oauth/access_token", domain)
	poll_body := fmt.tprintf(
		"client_id=%s&device_code=%s&grant_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Agrant-type%%3Adevice_code",
		COPILOT_CLIENT_ID,
		dev.device_code,
	)

	for time.to_unix_seconds(time.now()) < deadline {
		time.sleep(time.Duration(interval) * time.Second)
		presp, perr := http_request("POST", token_url, headers, poll_body, timeout_secs = 30, allocator = context.temp_allocator)
		if len(perr) > 0 {
			return {}, perr
		}
		if presp.status < 200 || presp.status >= 300 {
			return {}, fmt.aprintf("token poll failed (%d): %s", presp.status, presp.body, allocator = allocator)
		}

		tok: struct {
			access_token:      string `json:"access_token"`,
			error:             string `json:"error"`,
			error_description: string `json:"error_description"`,
			interval:          i64    `json:"interval"`,
		}
		if uerr := json.unmarshal_string(presp.body, &tok, allocator = context.temp_allocator); uerr != nil {
			return {}, fmt.aprintf("failed to parse token poll response: %v", uerr, allocator = allocator)
		}
		if len(tok.access_token) > 0 {
			auth.github_token = strings.clone(tok.access_token, allocator)
			break
		}
		switch tok.error {
		case "authorization_pending":
		case "slow_down":
			interval = tok.interval if tok.interval > 0 else interval + 5
		case "":
			return {}, "unexpected empty token poll response"
		case:
			return {}, fmt.aprintf("device flow failed (%s): %s", tok.error, tok.error_description, allocator = allocator)
		}
	}

	if len(auth.github_token) == 0 {
		return {}, "device flow timed out waiting for authorization"
	}
	if len(enterprise_domain) > 0 {
		auth.enterprise_domain = strings.clone(enterprise_domain, allocator)
	}

	refreshed, rerr := copilot_refresh_token(auth, allocator)
	if len(rerr) > 0 {
		return {}, rerr
	}
	// Preserve any existing Sierra/Ollama/Gemini credentials saved on disk while setting Copilot active.
	if existing, ok := copilot_load_saved_auth(allocator); ok {
		refreshed.sierra_api_key = existing.sierra_api_key
		refreshed.sierra_base_url = existing.sierra_base_url
		refreshed.ollama_base_url = existing.ollama_base_url
		refreshed.gemini_api_key = existing.gemini_api_key
		refreshed.gemini_base_url = existing.gemini_base_url
	}
	refreshed.provider = strings.clone("copilot", allocator)
	if serr := copilot_save_auth(refreshed); len(serr) > 0 {
		fmt.eprintf("warning: %s\n", serr)
	}
	return refreshed, ""
}

sierra_login_api_key :: proc(api_key: string, base_url := "", allocator := context.allocator) -> (auth: Copilot_Auth, err_msg: string) {
	trimmed := strings.trim_space(api_key)
	if len(trimmed) == 0 {
		return {}, "empty SIERRA API key"
	}
	endpoint := strings.trim_right(strings.trim_space(base_url), "/")
	if len(endpoint) == 0 {
		endpoint = SIERRA_DEFAULT_BASE_URL
	}

	// Verify key against GET /v1/chat/completions/models before saving.
	url := fmt.tprintf("%s/v1/chat/completions/models", endpoint)
	headers := sierra_headers(trimmed, {"Accept: application/json"})
	resp, herr := http_request("GET", url, headers, timeout_secs = 30, allocator = context.temp_allocator)
	if len(herr) > 0 {
		return {}, fmt.aprintf("SIERRA login failed: %s", herr, allocator = allocator)
	}
	if resp.status < 200 || resp.status >= 300 {
		return {}, fmt.aprintf("SIERRA API key verification failed (%d): %s", resp.status, resp.body, allocator = allocator)
	}

	if len(resp.body) > 0 {
		// Check if response JSON returned valid models array vs error/HTML.
		if _, perr := sierra_parse_models_json(resp.body, context.temp_allocator); len(perr) > 0 {
			return {}, fmt.aprintf("SIERRA API key verification failed (invalid models response): %s", perr, allocator = allocator)
		}
	}

	// Preserve any existing Copilot credentials while switching active provider to Sierra.
	if existing, ok := copilot_load_saved_auth(allocator); ok {
		auth = existing
	}
	auth.provider = strings.clone("sierra", allocator)
	auth.sierra_api_key = strings.clone(trimmed, allocator)
	if endpoint != SIERRA_DEFAULT_BASE_URL {
		auth.sierra_base_url = strings.clone(endpoint, allocator)
	} else {
		auth.sierra_base_url = ""
	}

	if serr := copilot_save_auth(auth); len(serr) > 0 {
		fmt.eprintf("warning: %s\n", serr)
	}
	return auth, ""
}

ollama_login :: proc(base_url := "", allocator := context.allocator) -> (auth: Copilot_Auth, err_msg: string) {
	endpoint := ""
	if len(strings.trim_space(base_url)) > 0 {
		endpoint = ollama_normalize_base_url(base_url, context.temp_allocator)
	} else if env_url, ok := ollama_env_base_url(context.temp_allocator); ok {
		endpoint = env_url
	} else {
		endpoint = OLLAMA_DEFAULT_BASE_URL
	}

	// Verify Ollama server is reachable via GET /api/tags before saving.
	url := fmt.tprintf("%s/api/tags", endpoint)
	resp, herr := http_request("GET", url, {"Accept: application/json"}, timeout_secs = 15, allocator = context.temp_allocator)
	if len(herr) > 0 {
		return {}, fmt.aprintf("Ollama connection failed (%s): %s", endpoint, herr, allocator = allocator)
	}
	if resp.status < 200 || resp.status >= 300 {
		return {}, fmt.aprintf("Ollama /api/tags failed (%d): %s", resp.status, resp.body, allocator = allocator)
	}

	if existing, ok := copilot_load_saved_auth(allocator); ok {
		auth = existing
	}
	auth.provider = strings.clone("ollama", allocator)
	if endpoint != OLLAMA_DEFAULT_BASE_URL {
		auth.ollama_base_url = strings.clone(endpoint, allocator)
	} else {
		auth.ollama_base_url = ""
	}
	if serr := copilot_save_auth(auth); len(serr) > 0 {
		fmt.eprintf("warning: %s\n", serr)
	}
	return auth, ""
}

gemini_login_api_key :: proc(api_key: string, base_url := "", allocator := context.allocator) -> (auth: Copilot_Auth, err_msg: string) {
	trimmed := strings.trim_space(api_key)
	if len(trimmed) == 0 {
		return {}, "empty Gemini API key"
	}
	endpoint := strings.trim_right(strings.trim_space(base_url), "/")
	if len(endpoint) == 0 {
		endpoint = GEMINI_DEFAULT_BASE_URL
	}

	// Verify key against GET /models before saving.
	url := fmt.tprintf("%s/models", endpoint)
	headers := gemini_headers(trimmed, {"Accept: application/json"})
	resp, herr := http_request("GET", url, headers, timeout_secs = 30, allocator = context.temp_allocator)
	if len(herr) > 0 {
		return {}, fmt.aprintf("Gemini login failed: %s", herr, allocator = allocator)
	}
	if resp.status < 200 || resp.status >= 300 {
		return {}, fmt.aprintf("Gemini API key verification failed (%d): %s", resp.status, resp.body, allocator = allocator)
	}
	if len(resp.body) > 0 {
		if _, perr := gemini_parse_models_json(resp.body, context.temp_allocator); len(perr) > 0 {
			return {}, fmt.aprintf("Gemini API key verification failed (invalid models response): %s", perr, allocator = allocator)
		}
	}

	if existing, ok := copilot_load_saved_auth(allocator); ok {
		auth = existing
	}
	auth.provider = strings.clone("gemini", allocator)
	auth.gemini_api_key = strings.clone(trimmed, allocator)
	if endpoint != GEMINI_DEFAULT_BASE_URL {
		auth.gemini_base_url = strings.clone(endpoint, allocator)
	} else {
		auth.gemini_base_url = ""
	}
	if serr := copilot_save_auth(auth); len(serr) > 0 {
		fmt.eprintf("warning: %s\n", serr)
	}
	return auth, ""
}

copilot_refresh_token :: proc(auth: Copilot_Auth, allocator := context.allocator) -> (out: Copilot_Auth, err_msg: string) {
	if len(auth.github_token) == 0 {
		return {}, "missing GitHub OAuth token; run `mimir login` first"
	}
	domain := auth.enterprise_domain if len(auth.enterprise_domain) > 0 else "github.com"
	url := fmt.tprintf("https://api.%s/copilot_internal/v2/token", domain)
	headers := copilot_headers(auth.github_token, {"Accept: application/json"})

	resp, herr := http_request_with_retry("GET", url, headers, timeout_secs = 30, allocator = context.temp_allocator)
	if len(herr) > 0 {
		return {}, herr
	}
	if resp.status < 200 || resp.status >= 300 {
		return {}, fmt.aprintf("failed to exchange Copilot token (%d): %s", resp.status, resp.body, allocator = allocator)
	}

	parsed: struct {
		token:      string `json:"token"`,
		expires_at: i64    `json:"expires_at"`,
	}
	if uerr := json.unmarshal_string(resp.body, &parsed, allocator = context.temp_allocator); uerr != nil {
		return {}, fmt.aprintf("failed to parse Copilot token response: %v", uerr, allocator = allocator)
	}
	if len(parsed.token) == 0 {
		return {}, "Copilot token response had empty token"
	}

	out = auth
	out.copilot_token = strings.clone(parsed.token, allocator)
	out.expires_at = parsed.expires_at
	return out, ""
}

// Auth resolution order:
//   If explicit provider requested (e.g. --provider sierra or copilot):
//     Sierra:  SIERRA_API_KEY -> saved auth.json sierra_api_key
//     Copilot: COPILOT_GITHUB_TOKEN -> saved auth.json -> ~/.pi/agent/auth.json
//   Otherwise (default):
//     1. SIERRA_API_KEY (if set)
//     2. COPILOT_GITHUB_TOKEN (if set)
//     3. ~/.config/mimir/auth.json (uses its active `provider`)
//     4. ~/.pi/agent/auth.json (Copilot fallback)
copilot_resolve_auth :: proc(preferred_provider := "", allocator := context.allocator) -> (auth: Copilot_Auth, err_msg: string) {
	from_disk := false
	saved, has_saved := copilot_load_saved_auth(allocator)

	pref_valid := false
	pref: Provider
	if len(preferred_provider) > 0 {
		pref, pref_valid = parse_provider(preferred_provider)
	}

	if pref_valid && pref == .Ollama {
		if has_saved {
			auth = saved
		}
		if env_url, found := ollama_env_base_url(allocator); found {
			auth.ollama_base_url = env_url
		}
		auth.provider = strings.clone("ollama", allocator)
		return auth, ""
	}

	if pref_valid && pref == .Sierra {
		if has_saved {
			auth = saved
		}
		if env_key, found := os.lookup_env_alloc("SIERRA_API_KEY", context.temp_allocator); found && len(strings.trim_space(env_key)) > 0 {
			auth.sierra_api_key = strings.clone(strings.trim_space(env_key), allocator)
		}
		if env_url, found := os.lookup_env_alloc("SIERRA_BASE_URL", context.temp_allocator); found && len(strings.trim_space(env_url)) > 0 {
			auth.sierra_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
		}
		auth.provider = strings.clone("sierra", allocator)
		if len(auth.sierra_api_key) == 0 {
			return {}, "not logged in to SIERRA; run `mimir login sierra` or set SIERRA_API_KEY"
		}
		return auth, ""
	}

	if pref_valid && pref == .Gemini {
		if has_saved {
			auth = saved
		}
		if env_key, found := gemini_env_api_key(allocator); found {
			auth.gemini_api_key = env_key
		}
		if env_url, found := os.lookup_env_alloc("GEMINI_BASE_URL", context.temp_allocator); found && len(strings.trim_space(env_url)) > 0 {
			auth.gemini_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
		}
		auth.provider = strings.clone("gemini", allocator)
		if len(auth.gemini_api_key) == 0 {
			return {}, "not logged in to Gemini; run `mimir login gemini` or set GEMINI_API_KEY"
		}
		return auth, ""
	}

	if pref_valid && pref == .Copilot {
		if env_tok, found := os.lookup_env_alloc("COPILOT_GITHUB_TOKEN", context.temp_allocator); found && len(env_tok) > 0 {
			auth.github_token = strings.clone(env_tok, allocator)
		} else if has_saved && (len(saved.github_token) > 0 || len(saved.copilot_token) > 0) {
			auth = saved
			from_disk = true
		} else if pi_saved, ok := try_load_pi_auth(allocator); ok {
			auth = pi_saved
		} else {
			return {}, "not logged in to Copilot; run `mimir login` or set COPILOT_GITHUB_TOKEN"
		}
		auth.provider = strings.clone("copilot", allocator)
	} else {
		if env_key, found := os.lookup_env_alloc("SIERRA_API_KEY", context.temp_allocator); found && len(strings.trim_space(env_key)) > 0 {
			if has_saved {
				auth = saved
			}
			auth.provider = strings.clone("sierra", allocator)
			auth.sierra_api_key = strings.clone(strings.trim_space(env_key), allocator)
			if env_url, ufound := os.lookup_env_alloc("SIERRA_BASE_URL", context.temp_allocator); ufound && len(strings.trim_space(env_url)) > 0 {
				auth.sierra_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
			}
			return auth, ""
		} else if env_key, found := gemini_env_api_key(allocator); found {
			if has_saved {
				auth = saved
			}
			auth.provider = strings.clone("gemini", allocator)
			auth.gemini_api_key = env_key
			if env_url, ufound := os.lookup_env_alloc("GEMINI_BASE_URL", context.temp_allocator); ufound && len(strings.trim_space(env_url)) > 0 {
				auth.gemini_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
			}
			return auth, ""
		} else if env_tok, found := os.lookup_env_alloc("COPILOT_GITHUB_TOKEN", context.temp_allocator); found && len(env_tok) > 0 {
			auth.provider = strings.clone("copilot", allocator)
			auth.github_token = strings.clone(env_tok, allocator)
		} else if has_saved {
			auth = saved
			from_disk = true
			if auth_provider(auth) == .Ollama {
				if env_url, ufound := ollama_env_base_url(allocator); ufound {
					auth.ollama_base_url = env_url
				}
				return auth, ""
			}
			if auth_provider(auth) == .Sierra {
				if env_url, ufound := os.lookup_env_alloc("SIERRA_BASE_URL", context.temp_allocator); ufound && len(strings.trim_space(env_url)) > 0 {
					auth.sierra_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
				}
				if len(auth.sierra_api_key) > 0 {
					return auth, ""
				}
				return {}, "not logged in to SIERRA; run `mimir login sierra` or set SIERRA_API_KEY"
			}
			if auth_provider(auth) == .Gemini {
				if env_url, ufound := os.lookup_env_alloc("GEMINI_BASE_URL", context.temp_allocator); ufound && len(strings.trim_space(env_url)) > 0 {
					auth.gemini_base_url = strings.clone(strings.trim_right(strings.trim_space(env_url), "/"), allocator)
				}
				if len(auth.gemini_api_key) > 0 {
					return auth, ""
				}
				return {}, "not logged in to Gemini; run `mimir login gemini` or set GEMINI_API_KEY"
			}
		} else if pi_saved, ok := try_load_pi_auth(allocator); ok {
			auth = pi_saved
			auth.provider = strings.clone("copilot", allocator)
		} else {
			return {}, "not logged in; run `mimir login` (Copilot), `mimir login gemini`, or `mimir login sierra`, or set COPILOT_GITHUB_TOKEN / GEMINI_API_KEY / SIERRA_API_KEY"
		}
	}

	if len(auth.copilot_token) == 0 || auth.expires_at <= time.to_unix_seconds(time.now()) + 300 {
		refreshed, rerr := copilot_refresh_token(auth, allocator)
		if len(rerr) > 0 {
			return {}, rerr
		}
		auth = refreshed
		if from_disk {
			if serr := copilot_save_auth(auth); len(serr) > 0 {
				fmt.eprintf("warning: %s\n", serr)
			}
		}
	}
	return auth, ""
}

// Resolves base URL for the active provider.
// For Copilot: extracts `proxy-ep=...;` from the Copilot token and rewrites `proxy.` -> `api.`.
// For Sierra: returns `sierra_base_url` or SIERRA_DEFAULT_BASE_URL.
// For Ollama: returns `ollama_base_url` or OLLAMA_DEFAULT_BASE_URL.
copilot_base_url :: proc(auth: Copilot_Auth, allocator := context.allocator) -> string {
	if auth_provider(auth) == .Ollama {
		if len(auth.ollama_base_url) > 0 {
			return ollama_normalize_base_url(auth.ollama_base_url, allocator)
		}
		return strings.clone(OLLAMA_DEFAULT_BASE_URL, allocator)
	}
	if auth_provider(auth) == .Sierra {
		if len(auth.sierra_base_url) > 0 {
			return strings.clone(strings.trim_right(auth.sierra_base_url, "/"), allocator)
		}
		return strings.clone(SIERRA_DEFAULT_BASE_URL, allocator)
	}
	if auth_provider(auth) == .Gemini {
		if len(auth.gemini_base_url) > 0 {
			return strings.clone(strings.trim_right(auth.gemini_base_url, "/"), allocator)
		}
		return strings.clone(GEMINI_DEFAULT_BASE_URL, allocator)
	}
	if idx := strings.index(auth.copilot_token, "proxy-ep="); idx >= 0 {
		rest := auth.copilot_token[idx + len("proxy-ep="):]
		end := strings.index_byte(rest, ';')
		host := rest[:end] if end >= 0 else rest
		if strings.has_prefix(host, "proxy.") {
			host = fmt.tprintf("api.%s", host[len("proxy."):])
		}
		if len(host) > 0 {
			return fmt.aprintf("https://%s", host, allocator = allocator)
		}
	}
	if len(auth.enterprise_domain) > 0 {
		return fmt.aprintf("https://copilot-api.%s", auth.enterprise_domain, allocator = allocator)
	}
	return strings.clone(COPILOT_DEFAULT_BASE_URL, allocator)
}
