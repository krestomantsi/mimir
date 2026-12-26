package mimir

import "core:encoding/json"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Sudo_Mode :: enum {
	Ask,
	Auto,
	Off,
	NoPasswd,
}

sudo_mode_name :: proc(mode: Sudo_Mode) -> string {
	switch mode {
	case .Ask:      return "ask"
	case .Auto:     return "auto"
	case .Off:      return "off"
	case .NoPasswd: return "nopasswd"
	}
	return "ask"
}

parse_sudo_mode :: proc(s: string) -> (mode: Sudo_Mode, ok: bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "ask", "prompt", "confirm":
		return .Ask, true
	case "auto", "auto-approve", "yes":
		return .Auto, true
	case "off", "disabled", "none", "false":
		return .Off, true
	case "nopasswd", "no-passwd", "non-interactive":
		return .NoPasswd, true
	}
	return .Ask, false
}

Settings :: struct {
	provider:                  string `json:"provider,omitempty"`,
	model:                     string `json:"model"`,
	thinking_level:            string `json:"thinking_level"`,
	theme:                     string `json:"theme,omitempty"`,
	api:                       string `json:"api"`,
	system_prompt:             string `json:"system_prompt"`,
	max_turns:                 int    `json:"max_turns"`,
	timeout_secs:              i64    `json:"timeout_secs"`,
	stream_idle_timeout_secs:  i64    `json:"stream_idle_timeout_secs"`,
	tools_disabled:            bool   `json:"tools_disabled"`,
	compaction_disabled:       bool   `json:"compaction_disabled,omitempty"`,
	compaction_reserve_tokens: i64    `json:"compaction_reserve_tokens,omitempty"`,
	compaction_keep_recent:    i64    `json:"compaction_keep_recent_tokens,omitempty"`,
	sudo_mode:                 string `json:"sudo_mode,omitempty"`,
	notify:                    string `json:"notify,omitempty"`,
}

settings_file_path :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	if cfg_dir, err := os.user_config_dir(context.temp_allocator); err == nil {
		joined, jerr := filepath.join({cfg_dir, "mimir", "settings.json"}, allocator)
		return joined, jerr == nil
	}
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return "", false
	}
	joined, jerr := filepath.join({home, ".config", "mimir", "settings.json"}, allocator)
	return joined, jerr == nil
}

api_mode_name :: proc(api: API_Mode) -> string {
	switch api {
	case .Auto:      return "auto"
	case .Chat:      return "chat"
	case .Responses: return "responses"
	case .Messages:  return "messages"
	}
	return "auto"
}

settings_apply_api :: proc(app: ^App, value: string) {
	switch value {
	case "auto":      app.api = .Auto
	case "chat":      app.api = .Chat
	case "responses": app.api = .Responses
	case "messages":  app.api = .Messages
	}
}

project_settings_file_path :: proc(cwd: string, allocator := context.allocator) -> (path: string, ok: bool) {
	base := cwd if len(cwd) > 0 else "."
	joined, jerr := filepath.join({base, ".mimir", "settings.json"}, allocator)
	return joined, jerr == nil
}

settings_apply_file :: proc(app: ^App, path: string, is_override := false) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return false
	}
	settings: Settings
	if json.unmarshal(data, &settings, allocator = context.temp_allocator) != nil {
		return false
	}
	raw_str := string(data)
	if len(settings.provider) > 0 {
		if p, pok := parse_provider(settings.provider); pok {
			app.preferred_provider = strings.clone(provider_name(p), context.allocator)
		}
	}
	if len(settings.model) > 0 {
		app.model = strings.clone(settings.model, context.allocator)
	}
	if !is_override || strings.contains(raw_str, `"thinking_level"`) {
		app.thinking_level = strings.clone(settings.thinking_level, context.allocator)
	}
	if len(settings.theme) > 0 {
		if applied_name, tok := theme_apply(settings.theme); tok {
			app.theme = strings.clone(applied_name, context.allocator)
		}
	}
	if len(settings.api) > 0 {
		settings_apply_api(app, settings.api)
	}
	// Ignore legacy built-in default so users automatically get the new pi-style default prompt.
	LEGACY_DEFAULT_SYSTEM_PROMPT :: "You are muse, a concise coding agent. Use the provided tools (read, edit, write, bash) to inspect and modify files when needed."
	if len(settings.system_prompt) > 0 && settings.system_prompt != LEGACY_DEFAULT_SYSTEM_PROMPT {
		app.system_prompt = strings.clone(settings.system_prompt, context.allocator)
	}
	if (!is_override || strings.contains(raw_str, `"max_turns"`)) && settings.max_turns >= 0 {
		app.max_turns = settings.max_turns
	}
	if settings.timeout_secs > 0 {
		app.timeout_secs = c.long(settings.timeout_secs)
	}
	if strings.contains(raw_str, `"stream_idle_timeout_secs"`) && settings.stream_idle_timeout_secs >= 0 {
		app.idle_timeout_secs = c.long(settings.stream_idle_timeout_secs)
	}
	if !is_override || strings.contains(raw_str, `"tools_disabled"`) {
		app.tools = nil if settings.tools_disabled else default_tools()
	}
	if !is_override || strings.contains(raw_str, `"compaction_disabled"`) {
		app.compaction.enabled = !settings.compaction_disabled
	}
	if settings.compaction_reserve_tokens > 0 {
		app.compaction.reserve_tokens = settings.compaction_reserve_tokens
	}
	if settings.compaction_keep_recent > 0 {
		app.compaction.keep_recent_tokens = settings.compaction_keep_recent
	}
	if len(settings.sudo_mode) > 0 {
		if sm, sok := parse_sudo_mode(settings.sudo_mode); sok {
			app.sudo_mode = sm
		}
	}
	if len(settings.notify) > 0 {
		if nm, nok := parse_notify_mode(settings.notify); nok {
			app.notify_mode = nm
		}
	}
	return true
}

settings_load :: proc(app: ^App) {
	if path, ok := settings_file_path(context.temp_allocator); ok {
		_ = settings_apply_file(app, path, is_override = false)
	}
	// Apply project-local .mimir/settings.json override if present in cwd.
	if proj_path, ok := project_settings_file_path(app.cwd, context.temp_allocator); ok && os.exists(proj_path) {
		_ = settings_apply_file(app, proj_path, is_override = true)
	}
}

settings_save :: proc(app: ^App) -> (path: string, err_msg: string) {
	settings_path, ok := settings_file_path(context.temp_allocator)
	if !ok {
		return "", "failed to determine settings directory"
	}
	path = settings_path
	dir := filepath.dir(path)
	if err := os.make_directory_all(dir); err != nil && err != .Exist {
		return "", fmt.aprintf("failed to create settings directory %s: %v", dir, err)
	}
	active_prov := app.preferred_provider
	if len(active_prov) == 0 && auth_has_credentials(app.auth) {
		active_prov = provider_name(auth_provider(app.auth))
	}
	settings := Settings{
		provider                  = active_prov,
		model                     = app.model,
		thinking_level            = app.thinking_level,
		theme                     = app.theme,
		api                       = api_mode_name(app.api),
		system_prompt             = app.system_prompt,
		max_turns                 = app.max_turns,
		timeout_secs              = i64(app.timeout_secs),
		stream_idle_timeout_secs  = i64(app.idle_timeout_secs),
		tools_disabled            = len(app.tools) == 0,
		compaction_disabled       = !app.compaction.enabled,
		compaction_reserve_tokens = app.compaction.reserve_tokens,
		compaction_keep_recent    = app.compaction.keep_recent_tokens,
		sudo_mode                 = sudo_mode_name(app.sudo_mode),
		notify                    = notify_mode_name(app.notify_mode),
	}
	data, merr := json.marshal(settings, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return "", fmt.aprintf("failed to encode settings: %v", merr)
	}
	if werr := atomic_write_file(path, data, {.Read_User, .Write_User}); werr != nil {
		return "", fmt.aprintf("failed to write %s: %v", path, werr)
	}
	return path, ""
}

// Atomically write a file by writing to a sibling .tmp file and renaming into place.
atomic_write_file :: proc(path: string, data: []byte, perm: os.Permissions = {.Read_User, .Write_User}) -> os.Error {
	tmp_path := fmt.tprintf("%s.tmp.%d", path, os.get_pid())
	if werr := os.write_entire_file(tmp_path, data, perm); werr != nil {
		_ = os.remove(tmp_path)
		return werr
	}
	if rerr := os.rename(tmp_path, path); rerr != nil {
		// On Windows, rename fails if target exists; move original to a backup first so we never lose it.
		when ODIN_OS == .Windows {
			bak_path := fmt.tprintf("%s.bak.%d", path, os.get_pid())
			moved_orig := os.rename(path, bak_path) == nil
			if rerr2 := os.rename(tmp_path, path); rerr2 == nil {
				if moved_orig {
					_ = os.remove(bak_path)
				}
				return nil
			}
			if moved_orig {
				_ = os.rename(bak_path, path)
			}
		}
		_ = os.remove(tmp_path)
		return rerr
	}
	return nil
}
