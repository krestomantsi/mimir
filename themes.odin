package mimir

import "core:fmt"
import "core:strings"

Theme_Palette :: struct {
	name:     string,
	is_light: bool,
	cyan:     string,
	blue:     string,
	magenta:  string,
	green:    string,
	yellow:   string,
	red:      string,
	orange:   string,
	purple:   string,
	sky:      string,
	bg_dark:  string,
	bg_code:  string,
	fg_gray:  string,
}

THEMES :: [?]Theme_Palette{
	{
		name = "default",
	},
	{
		name     = "deepwhite",
		is_light = true,
		cyan     = "#00A6A6",
		blue     = "#0000A6",
		magenta  = "#A6006F",
		green    = "#00A600",
		yellow   = "#B35900",
		red      = "#A60000",
		orange   = "#F27900",
		purple   = "#6F00A6",
		sky      = "#0080A6",
		bg_dark  = "#E6E4DF",
		bg_code  = "#F0EDE6",
		fg_gray  = "#1A1918",
	},
	{
		name     = "nvluna",
		is_light = true,
		cyan     = "#7b3a30",
		blue     = "#534341",
		magenta  = "#ba938d",
		green    = "#644641",
		yellow   = "#5d4b1f",
		red      = "#9f000c",
		orange   = "#b19965",
		purple   = "#9f000c",
		sky      = "#d98679",
		bg_dark  = "#e0cecb",
		bg_code  = "#f2e0dd",
		fg_gray  = "#231918",
	},
	{
		name     = "rose-pine",
		is_light = false,
		cyan     = "#9ccfd8",
		blue     = "#31748f",
		magenta  = "#c4a7e7",
		green    = "#95b1ac",
		yellow   = "#f6c177",
		red      = "#eb6f92",
		orange   = "#ebbcba",
		purple   = "#c4a7e7",
		sky      = "#9ccfd8",
		bg_dark  = "#1f1d2e",
		bg_code  = "#26233a",
		fg_gray  = "#e0def4",
	},
	{
		name     = "rose-pine-main",
		is_light = false,
		cyan     = "#9ccfd8",
		blue     = "#31748f",
		magenta  = "#c4a7e7",
		green    = "#95b1ac",
		yellow   = "#f6c177",
		red      = "#eb6f92",
		orange   = "#ebbcba",
		purple   = "#c4a7e7",
		sky      = "#9ccfd8",
		bg_dark  = "#1f1d2e",
		bg_code  = "#26233a",
		fg_gray  = "#e0def4",
	},
	{
		name     = "rose-pine-moon",
		is_light = false,
		cyan     = "#9ccfd8",
		blue     = "#3e8fb0",
		magenta  = "#c4a7e7",
		green    = "#95b1ac",
		yellow   = "#f6c177",
		red      = "#eb6f92",
		orange   = "#ea9a97",
		purple   = "#c4a7e7",
		sky      = "#9ccfd8",
		bg_dark  = "#2a273f",
		bg_code  = "#393552",
		fg_gray  = "#e0def4",
	},
	{
		name     = "rose-pine-dawn",
		is_light = true,
		cyan     = "#56949f",
		blue     = "#286983",
		magenta  = "#907aa9",
		green    = "#6d8f89",
		yellow   = "#ea9d34",
		red      = "#b4637a",
		orange   = "#d7827e",
		purple   = "#907aa9",
		sky      = "#56949f",
		bg_dark  = "#f2e9e1",
		bg_code  = "#fffaf3",
		fg_gray  = "#464261",
	},
	{
		name     = "catppuccin",
		is_light = false,
		cyan     = "#94e2d5",
		blue     = "#89b4fa",
		magenta  = "#f5c2e7",
		green    = "#a6e3a1",
		yellow   = "#f9e2af",
		red      = "#f38ba8",
		orange   = "#fab387",
		purple   = "#cba6f7",
		sky      = "#89dceb",
		bg_dark  = "#181825",
		bg_code  = "#313244",
		fg_gray  = "#cdd6f4",
	},
	{
		name     = "catppuccin-mocha",
		is_light = false,
		cyan     = "#94e2d5",
		blue     = "#89b4fa",
		magenta  = "#f5c2e7",
		green    = "#a6e3a1",
		yellow   = "#f9e2af",
		red      = "#f38ba8",
		orange   = "#fab387",
		purple   = "#cba6f7",
		sky      = "#89dceb",
		bg_dark  = "#181825",
		bg_code  = "#313244",
		fg_gray  = "#cdd6f4",
	},
	{
		name     = "catppuccin-macchiato",
		is_light = false,
		cyan     = "#8bd5ca",
		blue     = "#8aadf4",
		magenta  = "#f5bde6",
		green    = "#a6da95",
		yellow   = "#eed49f",
		red      = "#ed8796",
		orange   = "#f5a97f",
		purple   = "#c6a0f6",
		sky      = "#91d7e3",
		bg_dark  = "#1e2030",
		bg_code  = "#363a4f",
		fg_gray  = "#cad3f5",
	},
	{
		name     = "catppuccin-frappe",
		is_light = false,
		cyan     = "#81c8be",
		blue     = "#8caaee",
		magenta  = "#f4b8e4",
		green    = "#a6d189",
		yellow   = "#e5c890",
		red      = "#e78284",
		orange   = "#ef9f76",
		purple   = "#ca9ee6",
		sky      = "#99d1db",
		bg_dark  = "#292c3c",
		bg_code  = "#414559",
		fg_gray  = "#c6d0f5",
	},
	{
		name     = "catppuccin-latte",
		is_light = true,
		cyan     = "#179299",
		blue     = "#1e66f5",
		magenta  = "#ea76cb",
		green    = "#40a02b",
		yellow   = "#df8e1d",
		red      = "#d20f39",
		orange   = "#fe640b",
		purple   = "#8839ef",
		sky      = "#04a5e5",
		bg_dark  = "#e6e9ef",
		bg_code  = "#ccd0da",
		fg_gray  = "#4c4f69",
	},
	{
		name     = "kanagawa",
		is_light = false,
		cyan     = "#7AA89F",
		blue     = "#7E9CD8",
		magenta  = "#D27E99",
		green    = "#98BB6C",
		yellow   = "#E6C384",
		red      = "#E46876",
		orange   = "#FFA066",
		purple   = "#957FB8",
		sky      = "#7FB4CA",
		bg_dark  = "#181820",
		bg_code  = "#2A2A37",
		fg_gray  = "#DCD7BA",
	},
	{
		name     = "kanagawa-wave",
		is_light = false,
		cyan     = "#7AA89F",
		blue     = "#7E9CD8",
		magenta  = "#D27E99",
		green    = "#98BB6C",
		yellow   = "#E6C384",
		red      = "#E46876",
		orange   = "#FFA066",
		purple   = "#957FB8",
		sky      = "#7FB4CA",
		bg_dark  = "#181820",
		bg_code  = "#2A2A37",
		fg_gray  = "#DCD7BA",
	},
	{
		name     = "kanagawa-dragon",
		is_light = false,
		cyan     = "#8ea4a2",
		blue     = "#8ba4b0",
		magenta  = "#a292a3",
		green    = "#87a987",
		yellow   = "#c4b28a",
		red      = "#c4746e",
		orange   = "#b6927b",
		purple   = "#8992a7",
		sky      = "#949fb5",
		bg_dark  = "#12120f",
		bg_code  = "#282727",
		fg_gray  = "#c5c9c5",
	},
	{
		name     = "kanagawa-lotus",
		is_light = true,
		cyan     = "#597b75",
		blue     = "#4d699b",
		magenta  = "#b35b79",
		green    = "#6f894e",
		yellow   = "#de9800",
		red      = "#c84053",
		orange   = "#cc6d00",
		purple   = "#624c83",
		sky      = "#4e8ca2",
		bg_dark  = "#dcd5ac",
		bg_code  = "#e7dba0",
		fg_gray  = "#545464",
	},
	{
		name     = "vesper",
		is_light = false,
		cyan     = "#99FFE4",
		blue     = "#A0A0A0",
		magenta  = "#FFC799",
		green    = "#99FFE4",
		yellow   = "#FFC799",
		red      = "#FF8080",
		orange   = "#FFCFA8",
		purple   = "#FFCFA8",
		sky      = "#99FFE4",
		bg_dark  = "#161616",
		bg_code  = "#232323",
		fg_gray  = "#CCCCCC",
	},
	{
		name     = "everforest",
		is_light = false,
		cyan     = "#83c092",
		blue     = "#7fbbb3",
		magenta  = "#d699b6",
		green    = "#a7c080",
		yellow   = "#dbbc7f",
		red      = "#e67e80",
		orange   = "#e69875",
		purple   = "#d699b6",
		sky      = "#7fbbb3",
		bg_dark  = "#232a2e",
		bg_code  = "#343f44",
		fg_gray  = "#d3c6aa",
	},
	{
		name     = "github_dark",
		is_light = false,
		cyan     = "#76e3ea",
		blue     = "#79c0ff",
		magenta  = "#f778ba",
		green    = "#7ee787",
		yellow   = "#f2cc60",
		red      = "#ff7b72",
		orange   = "#ffa657",
		purple   = "#d2a8ff",
		sky      = "#a5d6ff",
		bg_dark  = "#161b22",
		bg_code  = "#21262d",
		fg_gray  = "#e6edf3",
	},
	{
		name     = "github_dark_default",
		is_light = false,
		cyan     = "#76e3ea",
		blue     = "#79c0ff",
		magenta  = "#f778ba",
		green    = "#7ee787",
		yellow   = "#f2cc60",
		red      = "#ff7b72",
		orange   = "#ffa657",
		purple   = "#d2a8ff",
		sky      = "#a5d6ff",
		bg_dark  = "#161b22",
		bg_code  = "#21262d",
		fg_gray  = "#e6edf3",
	},
	{
		name     = "github_dark_dimmed",
		is_light = false,
		cyan     = "#76e3ea",
		blue     = "#6cb6ff",
		magenta  = "#f692ce",
		green    = "#8ddb8c",
		yellow   = "#eac55f",
		red      = "#f47067",
		orange   = "#f69d50",
		purple   = "#dcbdfb",
		sky      = "#96d0ff",
		bg_dark  = "#1c2128",
		bg_code  = "#2d333b",
		fg_gray  = "#adbac7",
	},
	{
		name     = "github_dark_high_contrast",
		is_light = false,
		cyan     = "#76e3ea",
		blue     = "#91cbff",
		magenta  = "#ff9bce",
		green    = "#72f088",
		yellow   = "#fbd669",
		red      = "#ff9492",
		orange   = "#ffb757",
		purple   = "#dbb7ff",
		sky      = "#addcff",
		bg_dark  = "#151b23",
		bg_code  = "#272b33",
		fg_gray  = "#f0f3f6",
	},
	{
		name     = "github_dark_colorblind",
		is_light = false,
		cyan     = "#a5d6ff",
		blue     = "#79c0ff",
		magenta  = "#d2a8ff",
		green    = "#79c0ff",
		yellow   = "#f2cc60",
		red      = "#ec8e2c",
		orange   = "#fdac54",
		purple   = "#d2a8ff",
		sky      = "#a5d6ff",
		bg_dark  = "#161b22",
		bg_code  = "#21262d",
		fg_gray  = "#c9d1d9",
	},
	{
		name     = "github_dark_tritanopia",
		is_light = false,
		cyan     = "#a5d6ff",
		blue     = "#79c0ff",
		magenta  = "#ffa198",
		green    = "#79c0ff",
		yellow   = "#f2cc60",
		red      = "#ff7b72",
		orange   = "#ffa198",
		purple   = "#d2a8ff",
		sky      = "#a5d6ff",
		bg_dark  = "#161b22",
		bg_code  = "#21262d",
		fg_gray  = "#c9d1d9",
	},
	{
		name     = "github_light",
		is_light = true,
		cyan     = "#1b7c83",
		blue     = "#0550ae",
		magenta  = "#bf3989",
		green    = "#116329",
		yellow   = "#953800",
		red      = "#cf222e",
		orange   = "#bc4c00",
		purple   = "#6639ba",
		sky      = "#0a3069",
		bg_dark  = "#eaeef2",
		bg_code  = "#f6f8fa",
		fg_gray  = "#1f2328",
	},
	{
		name     = "github_light_default",
		is_light = true,
		cyan     = "#1b7c83",
		blue     = "#0550ae",
		magenta  = "#bf3989",
		green    = "#116329",
		yellow   = "#953800",
		red      = "#cf222e",
		orange   = "#bc4c00",
		purple   = "#6639ba",
		sky      = "#0a3069",
		bg_dark  = "#eaeef2",
		bg_code  = "#f6f8fa",
		fg_gray  = "#1f2328",
	},
	{
		name     = "github_light_high_contrast",
		is_light = true,
		cyan     = "#1b7c83",
		blue     = "#023b95",
		magenta  = "#971368",
		green    = "#024c1a",
		yellow   = "#702c00",
		red      = "#a0111f",
		orange   = "#953800",
		purple   = "#512598",
		sky      = "#032563",
		bg_dark  = "#e7ecf0",
		bg_code  = "#f6f8fa",
		fg_gray  = "#0e1116",
	},
	{
		name     = "github_light_colorblind",
		is_light = true,
		cyan     = "#0550ae",
		blue     = "#0550ae",
		magenta  = "#8250df",
		green    = "#0550ae",
		yellow   = "#8a4600",
		red      = "#b35900",
		orange   = "#b35900",
		purple   = "#6639ba",
		sky      = "#0a3069",
		bg_dark  = "#eaeef2",
		bg_code  = "#f6f8fa",
		fg_gray  = "#24292f",
	},
	{
		name     = "github_light_tritanopia",
		is_light = true,
		cyan     = "#0550ae",
		blue     = "#0550ae",
		magenta  = "#8250df",
		green    = "#0550ae",
		yellow   = "#a40e26",
		red      = "#cf222e",
		orange   = "#cf222e",
		purple   = "#6639ba",
		sky      = "#0a3069",
		bg_dark  = "#eaeef2",
		bg_code  = "#f6f8fa",
		fg_gray  = "#24292f",
	},
	{
		name     = "tokyonight",
		is_light = false,
		cyan     = "#7dcfff",
		blue     = "#7aa2f7",
		magenta  = "#bb9af7",
		green    = "#9ece6a",
		yellow   = "#e0af68",
		red      = "#f7768e",
		orange   = "#ff9e64",
		purple   = "#9d7cd8",
		sky      = "#89ddff",
		bg_dark  = "#16161e",
		bg_code  = "#292e42",
		fg_gray  = "#c0caf5",
	},
	{
		name     = "tokyonight-night",
		is_light = false,
		cyan     = "#7dcfff",
		blue     = "#7aa2f7",
		magenta  = "#bb9af7",
		green    = "#9ece6a",
		yellow   = "#e0af68",
		red      = "#f7768e",
		orange   = "#ff9e64",
		purple   = "#9d7cd8",
		sky      = "#89ddff",
		bg_dark  = "#16161e",
		bg_code  = "#292e42",
		fg_gray  = "#c0caf5",
	},
	{
		name     = "tokyonight-storm",
		is_light = false,
		cyan     = "#7dcfff",
		blue     = "#7aa2f7",
		magenta  = "#bb9af7",
		green    = "#9ece6a",
		yellow   = "#e0af68",
		red      = "#f7768e",
		orange   = "#ff9e64",
		purple   = "#9d7cd8",
		sky      = "#89ddff",
		bg_dark  = "#1f2335",
		bg_code  = "#292e42",
		fg_gray  = "#c0caf5",
	},
	{
		name     = "tokyonight-moon",
		is_light = false,
		cyan     = "#86e1fc",
		blue     = "#82aaff",
		magenta  = "#c099ff",
		green    = "#c3e88d",
		yellow   = "#ffc777",
		red      = "#ff757f",
		orange   = "#ff966c",
		purple   = "#fca7ea",
		sky      = "#89ddff",
		bg_dark  = "#1e2030",
		bg_code  = "#2f334d",
		fg_gray  = "#c8d3f5",
	},
	{
		name     = "tokyonight-day",
		is_light = true,
		cyan     = "#007197",
		blue     = "#2e7de9",
		magenta  = "#9854f1",
		green    = "#587539",
		yellow   = "#8c6c3e",
		red      = "#f52a65",
		orange   = "#b15c00",
		purple   = "#7847bd",
		sky      = "#006a83",
		bg_dark  = "#d0d5e3",
		bg_code  = "#c4c8da",
		fg_gray  = "#3760bf",
	},
}

// Static buffers for generated 24-bit ANSI escape sequences (zero heap allocations).
@(private = "file")
theme_ansi_bufs: [13][32]u8

@(private = "file")
hex_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private = "file")
parse_hex_rgb :: proc(hex: string) -> (r, g, b: u8, ok: bool) {
	s := hex
	if len(s) == 7 && s[0] == '#' {
		s = s[1:]
	}
	if len(s) != 6 {
		return 0, 0, 0, false
	}
	r1, ok1 := hex_digit(s[0])
	r2, ok2 := hex_digit(s[1])
	g1, ok3 := hex_digit(s[2])
	g2, ok4 := hex_digit(s[3])
	b1, ok5 := hex_digit(s[4])
	b2, ok6 := hex_digit(s[5])
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) {
		return 0, 0, 0, false
	}
	return r1 * 16 + r2, g1 * 16 + g2, b1 * 16 + b2, true
}

@(private = "file")
format_ansi_rgb :: proc(slot: int, hex: string, is_bg: bool) -> string {
	r, g, b, ok := parse_hex_rgb(hex)
	if !ok {
		return ""
	}
	mode := "48" if is_bg else "38"
	return fmt.bprintf(theme_ansi_bufs[slot][:], "\x1b[%s;2;%d;%d;%dm", mode, r, g, b)
}

theme_format_muted_into :: proc(buf: []u8, t: Theme_Palette) -> string {
	if t.name == "default" {
		return ANSI_DEFAULT_MUTED
	}
	fr, fg, fb, ok1 := parse_hex_rgb(t.fg_gray)
	br, bg, bb, ok2 := parse_hex_rgb(t.bg_dark)
	if !ok1 || !ok2 {
		return ANSI_DEFAULT_MUTED
	}
	// Blend 55% foreground + 45% background for crisp secondary text on both dark and light themes.
	r := u8((int(fr) * 55 + int(br) * 45) / 100)
	g := u8((int(fg) * 55 + int(bg) * 45) / 100)
	b := u8((int(fb) * 55 + int(bb) * 45) / 100)
	return fmt.bprintf(buf, "\x1b[38;2;%d;%d;%dm", r, g, b)
}

theme_find :: proc(name: string) -> (Theme_Palette, bool) {
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 {
		return THEMES[0], true
	}
	for t in THEMES {
		if t.name == trimmed {
			return t, true
		}
	}
	for t in THEMES {
		if strings.equal_fold(t.name, trimmed) {
			return t, true
		}
	}
	return {}, false
}

theme_apply :: proc(name: string) -> (applied_name: string, ok: bool) {
	t, found := theme_find(name)
	if !found {
		return "", false
	}
	if t.name == "default" {
		ANSI_CYAN    = ANSI_DEFAULT_CYAN
		ANSI_BLUE    = ANSI_DEFAULT_BLUE
		ANSI_MAGENTA = ANSI_DEFAULT_MAGENTA
		ANSI_GREEN   = ANSI_DEFAULT_GREEN
		ANSI_YELLOW  = ANSI_DEFAULT_YELLOW
		ANSI_RED     = ANSI_DEFAULT_RED
		ANSI_ORANGE  = ANSI_DEFAULT_ORANGE
		ANSI_PURPLE  = ANSI_DEFAULT_PURPLE
		ANSI_SKY     = ANSI_DEFAULT_SKY
		ANSI_BG_DARK = ANSI_DEFAULT_BG_DARK
		ANSI_BG_CODE = ANSI_DEFAULT_BG_CODE
		ANSI_FG_GRAY = ANSI_DEFAULT_FG_GRAY
		ANSI_MUTED   = ANSI_DEFAULT_MUTED
		return t.name, true
	}

	ANSI_CYAN    = format_ansi_rgb(0, t.cyan, false)
	ANSI_BLUE    = format_ansi_rgb(1, t.blue, false)
	ANSI_MAGENTA = format_ansi_rgb(2, t.magenta, false)
	ANSI_GREEN   = format_ansi_rgb(3, t.green, false)
	ANSI_YELLOW  = format_ansi_rgb(4, t.yellow, false)
	ANSI_RED     = format_ansi_rgb(5, t.red, false)
	ANSI_ORANGE  = format_ansi_rgb(6, t.orange, false)
	ANSI_PURPLE  = format_ansi_rgb(7, t.purple, false)
	ANSI_SKY     = format_ansi_rgb(8, t.sky, false)
	ANSI_BG_DARK = format_ansi_rgb(9, t.bg_dark, true)
	ANSI_BG_CODE = format_ansi_rgb(10, t.bg_code, true)
	ANSI_FG_GRAY = format_ansi_rgb(11, t.fg_gray, false)
	ANSI_MUTED   = theme_format_muted_into(theme_ansi_bufs[12][:], t)
	return t.name, true
}

theme_list_print :: proc(active_theme: string, is_tty: bool) {
	active := active_theme if len(active_theme) > 0 else "default"
	if is_tty {
		fmt.printf("%s%sAvailable themes%s %s(%d)%s\n", ANSI_BOLD, ANSI_CYAN, ANSI_RESET, ANSI_MUTED, len(THEMES), ANSI_RESET)
		ui_divider(56, true)
	} else {
		fmt.printf("Available themes (%d):\n", len(THEMES))
	}
	for t in THEMES {
		is_active := strings.equal_fold(t.name, active)
		kind := "light" if t.is_light else "dark "
		if is_tty {
			marker := fmt.tprintf("%s●%s", ANSI_GREEN, ANSI_RESET) if is_active else " "
			name_col := fmt.tprintf("%s%s", ANSI_BOLD, ANSI_CYAN) if is_active else ""
			kind_col := ANSI_YELLOW if t.is_light else ANSI_MUTED
			if t.name != "default" {
				// Render small color swatch using the theme's accent palette.
				sw_bufs: [5][32]u8
				c1 := ""
				c2 := ""
				c3 := ""
				c4 := ""
				c5 := ""
				if r, g, b, ok := parse_hex_rgb(t.cyan); ok {
					c1 = fmt.bprintf(sw_bufs[0][:], "\x1b[38;2;%d;%d;%dm", r, g, b)
				}
				if r, g, b, ok := parse_hex_rgb(t.green); ok {
					c2 = fmt.bprintf(sw_bufs[1][:], "\x1b[38;2;%d;%d;%dm", r, g, b)
				}
				if r, g, b, ok := parse_hex_rgb(t.yellow); ok {
					c3 = fmt.bprintf(sw_bufs[2][:], "\x1b[38;2;%d;%d;%dm", r, g, b)
				}
				if r, g, b, ok := parse_hex_rgb(t.purple); ok {
					c4 = fmt.bprintf(sw_bufs[3][:], "\x1b[38;2;%d;%d;%dm", r, g, b)
				}
				if r, g, b, ok := parse_hex_rgb(t.red); ok {
					c5 = fmt.bprintf(sw_bufs[4][:], "\x1b[38;2;%d;%d;%dm", r, g, b)
				}
				fmt.printf(
					"  %s %s%-28s%s %s[%s]%s %s██%s██%s██%s██%s██%s\n",
					marker, name_col, t.name, ANSI_RESET, kind_col, kind, ANSI_RESET, c1, c2, c3, c4, c5, ANSI_RESET,
				)
			} else {
				fmt.printf(
					"  %s %s%-28s%s %s[%s]%s %s(terminal defaults)%s\n",
					marker, name_col, t.name, ANSI_RESET, kind_col, kind, ANSI_RESET, ANSI_MUTED, ANSI_RESET,
				)
			}
		} else {
			marker := "*" if is_active else " "
			fmt.printf("  %s %-28s [%s]\n", marker, t.name, kind)
		}
	}
	if is_tty {
		fmt.printf("\n%sActive theme:%s %s%s%s\n", ANSI_MUTED, ANSI_RESET, ANSI_BOLD, active, ANSI_RESET)
	} else {
		fmt.printf("\nActive theme: %s\n", active)
	}
}
