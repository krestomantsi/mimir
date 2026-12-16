package mimir

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private = "file")
MAX_MATH_DEPTH :: 64

Math_Node_Kind :: enum {
	Seq,
	Text,
	Op,
	Frac,
	Binom,
	Sqrt,
	Script,
	Big_Op,
	Delim,
	Accent,
	Matrix,
	Style,
	Space,
	Under_Over,
}

Math_Style_Kind :: enum {
	Roman,
	Bold,
	Blackboard,
	Calligraphic,
}

Math_Node :: struct {
	kind:        Math_Node_Kind,
	text:        string,
	left_delim:  string,
	right_delim: string,
	is_integral: bool,
	style_kind:  Math_Style_Kind,
	space_width: int,
	children:    []^Math_Node,
	a:           ^Math_Node, // frac num, sqrt body, script base, delim/accent/style body
	b:           ^Math_Node, // frac den, sqrt index, script sup, big_op sup
	c:           ^Math_Node, // script sub, big_op sub
	rows:        [][]^Math_Node,
}

Math_Box :: struct {
	lines:    []string,
	width:    int,
	height:   int,
	baseline: int,
}

@(private = "file")
Math_Parser :: struct {
	src:   string,
	pos:   int,
	depth: int,
	alloc: mem.Allocator,
}

@(private = "file")
math_new_node :: proc(p: ^Math_Parser, kind: Math_Node_Kind) -> ^Math_Node {
	n := new(Math_Node, p.alloc)
	n.kind = kind
	return n
}

@(private = "file")
math_new_text :: proc(p: ^Math_Parser, text: string, kind: Math_Node_Kind = .Text) -> ^Math_Node {
	n := math_new_node(p, kind)
	n.text = text
	return n
}

@(private = "file")
math_skip_ws :: proc(p: ^Math_Parser) {
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
		} else {
			break
		}
	}
}

@(private = "file")
math_is_ascii_alpha :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "file")
math_read_cmd :: proc(p: ^Math_Parser) -> string {
	// Assumes p.src[p.pos] == '\\'
	p.pos += 1
	if p.pos >= len(p.src) {
		return ""
	}
	start := p.pos
	if math_is_ascii_alpha(p.src[p.pos]) {
		for p.pos < len(p.src) && math_is_ascii_alpha(p.src[p.pos]) {
			p.pos += 1
		}
		return p.src[start:p.pos]
	}
	// Single non-alpha character command (e.g. \{, \}, \\, \,, \;, \!, \ )
	_, w := utf8.decode_rune_in_string(p.src[p.pos:])
	if w <= 0 {
		w = 1
	}
	p.pos += w
	return p.src[start:p.pos]
}

@(private = "file")
math_peek_cmd :: proc(p: ^Math_Parser) -> (cmd: string, next_pos: int, ok: bool) {
	if p.pos >= len(p.src) || p.src[p.pos] != '\\' {
		return "", p.pos, false
	}
	saved := p.pos
	c := math_read_cmd(p)
	np := p.pos
	p.pos = saved
	return c, np, true
}

@(private = "file")
math_lookup_symbol :: proc(cmd: string) -> (sym: string, is_op: bool, found: bool) {
	switch cmd {
	// Lowercase Greek
	case "alpha":      return "α", false, true
	case "beta":       return "β", false, true
	case "gamma":      return "γ", false, true
	case "delta":      return "δ", false, true
	case "epsilon":    return "ϵ", false, true
	case "varepsilon": return "ε", false, true
	case "zeta":       return "ζ", false, true
	case "eta":        return "η", false, true
	case "theta":      return "θ", false, true
	case "vartheta":   return "ϑ", false, true
	case "iota":       return "ι", false, true
	case "kappa":      return "κ", false, true
	case "lambda":     return "λ", false, true
	case "mu":         return "μ", false, true
	case "nu":         return "ν", false, true
	case "xi":         return "ξ", false, true
	case "pi":         return "π", false, true
	case "varpi":      return "ϖ", false, true
	case "rho":        return "ρ", false, true
	case "varrho":     return "ϱ", false, true
	case "sigma":      return "σ", false, true
	case "varsigma":   return "ς", false, true
	case "tau":        return "τ", false, true
	case "upsilon":    return "υ", false, true
	case "phi":        return "ϕ", false, true
	case "varphi":     return "φ", false, true
	case "chi":        return "χ", false, true
	case "psi":        return "ψ", false, true
	case "omega":      return "ω", false, true

	// Uppercase Greek
	case "Gamma":   return "Γ", false, true
	case "Delta":   return "Δ", false, true
	case "Theta":   return "Θ", false, true
	case "Lambda":  return "Λ", false, true
	case "Xi":      return "Ξ", false, true
	case "Pi":      return "Π", false, true
	case "Sigma":   return "Σ", false, true
	case "Upsilon": return "Υ", false, true
	case "Phi":     return "Φ", false, true
	case "Psi":     return "Ψ", false, true
	case "Omega":   return "Ω", false, true

	// Binary operators & relations
	case "pm":         return "±", true, true
	case "mp":         return "∓", true, true
	case "times":      return "×", true, true
	case "cdot":       return "·", true, true
	case "ast":        return "∗", true, true
	case "star":       return "⋆", true, true
	case "div":        return "÷", true, true
	case "circ":       return "∘", true, true
	case "bullet":     return "•", true, true
	case "oplus":      return "⊕", true, true
	case "ominus":     return "⊖", true, true
	case "otimes":     return "⊗", true, true
	case "odot":       return "⊙", true, true
	case "neq", "ne":  return "≠", true, true
	case "leq", "le":  return "≤", true, true
	case "geq", "ge":  return "≥", true, true
	case "leqslant":   return "⩽", true, true
	case "geqslant":   return "⩾", true, true
	case "ll":         return "≪", true, true
	case "gg":         return "≫", true, true
	case "approx":     return "≈", true, true
	case "cong":       return "≅", true, true
	case "equiv":      return "≡", true, true
	case "sim":        return "∼", true, true
	case "simeq":      return "≃", true, true
	case "propto":     return "∝", true, true
	case "asymp":      return "≍", true, true
	case "doteq":      return "≐", true, true
	case "perp":       return "⊥", true, true
	case "parallel":   return "∥", true, true
	case "mid":        return "∣", true, true
	case "nmid":       return "∤", true, true
	case "vdash":      return "⊢", true, true
	case "models":     return "⊨", true, true
	case "colon":      return ":", false, true

	// Arrows
	case "to", "rightarrow":               return "→", true, true
	case "leftarrow", "gets":              return "←", true, true
	case "leftrightarrow":                 return "↔", true, true
	case "Rightarrow", "implies":          return "⇒", true, true
	case "Leftarrow":                      return "⇐", true, true
	case "Leftrightarrow", "iff":          return "⇔", true, true
	case "longrightarrow":                 return "⟶", true, true
	case "longleftarrow":                  return "⟵", true, true
	case "longleftrightarrow":             return "⟷", true, true
	case "Longrightarrow":                 return "⟹", true, true
	case "Longleftarrow":                  return "⟸", true, true
	case "Longleftrightarrow":             return "⟺", true, true
	case "mapsto":                         return "↦", true, true
	case "uparrow":                        return "↑", true, true
	case "downarrow":                      return "↓", true, true
	case "updownarrow":                    return "↕", true, true
	case "nearrow":                        return "↗", true, true
	case "searrow":                        return "↘", true, true
	case "swarrow":                        return "↙", true, true
	case "nwarrow":                        return "↖", true, true
	case "hookrightarrow":                 return "↪", true, true

	// Sets & logic
	case "in":                 return "∈", true, true
	case "notin":              return "∉", true, true
	case "ni":                 return "∋", true, true
	case "subset":             return "⊂", true, true
	case "subseteq":           return "⊆", true, true
	case "supset":             return "⊃", true, true
	case "supseteq":           return "⊇", true, true
	case "nsubseteq":          return "⊈", true, true
	case "cup":                return "∪", true, true
	case "cap":                return "∩", true, true
	case "setminus":           return "∖", true, true
	case "emptyset", "varnothing": return "∅", false, true
	case "forall":             return "∀", false, true
	case "exists":             return "∃", false, true
	case "nexists":            return "∄", false, true
	case "neg", "lnot":        return "¬", false, true
	case "land", "wedge":      return "∧", true, true
	case "lor", "vee":         return "∨", true, true
	case "top":                return "⊤", false, true
	case "bot":                return "⊥", false, true
	case "therefore":          return "∴", true, true
	case "because":            return "∵", true, true

	// Calculus, constants, misc
	case "infty":              return "∞", false, true
	case "partial":            return "∂", false, true
	case "nabla":              return "∇", false, true
	case "hbar":               return "ℏ", false, true
	case "ell":                return "ℓ", false, true
	case "Re":                 return "ℜ", false, true
	case "Im":                 return "ℑ", false, true
	case "aleph":              return "ℵ", false, true
	case "wp":                 return "℘", false, true
	case "angle":              return "∠", false, true
	case "triangle":           return "△", false, true
	case "square":             return "□", false, true
	case "diamond":            return "◇", false, true
	case "degree":             return "°", false, true
	case "prime":              return "′", false, true
	case "dots", "ldots":      return "…", false, true
	case "cdots":              return "⋯", false, true
	case "vdots":              return "⋮", false, true
	case "ddots":              return "⋱", false, true
	case "checkmark":          return "✓", false, true
	case "dagger":             return "†", false, true
	case "ddagger":            return "‡", false, true

	// Delimiters as standalone symbols
	case "langle": return "⟨", false, true
	case "rangle": return "⟩", false, true
	case "llangle": return "⟪", false, true
	case "rrangle": return "⟫", false, true
	case "llbracket", "lBrack": return "⟦", false, true
	case "rrbracket", "rBrack": return "⟧", false, true
	case "lfloor": return "⌊", false, true
	case "rfloor": return "⌋", false, true
	case "lceil":  return "⌈", false, true
	case "rceil":  return "⌉", false, true
	case "lbrace", "{": return "{", false, true
	case "rbrace", "}": return "}", false, true
	case "lvert", "rvert", "vert": return "|", false, true
	case "lVert", "rVert", "Vert", "|": return "‖", false, true
	case "backslash": return "\\", false, true
	case "%", "$", "&", "#", "_": return cmd, false, true
	}
	return "", false, false
}

@(private = "file")
math_lookup_big_op :: proc(cmd: string) -> (op: string, is_integral: bool, found: bool) {
	switch cmd {
	case "sum":     return "∑", false, true
	case "prod":    return "∏", false, true
	case "coprod":  return "∐", false, true
	case "int":     return "∫", true, true
	case "iint":    return "∬", true, true
	case "iiint":   return "∭", true, true
	case "oint":    return "∮", true, true
	case "bigcup":  return "⋃", false, true
	case "bigcap":  return "⋂", false, true
	case "bigoplus": return "⨁", false, true
	case "bigotimes": return "⨂", false, true
	case "bigvee":  return "⋁", false, true
	case "bigwedge": return "⋀", false, true
	case "lim":     return "lim", false, true
	case "limsup":  return "lim sup", false, true
	case "liminf":  return "lim inf", false, true
	case "sup":     return "sup", false, true
	case "inf":     return "inf", false, true
	case "max":     return "max", false, true
	case "min":     return "min", false, true
	case "argmax":  return "argmax", false, true
	case "argmin":  return "argmin", false, true
	}
	return "", false, false
}

@(private = "file")
math_is_named_func :: proc(cmd: string) -> bool {
	switch cmd {
	case "sin", "cos", "tan", "cot", "sec", "csc",
	     "arcsin", "arccos", "arctan",
	     "sinh", "cosh", "tanh", "coth",
	     "log", "ln", "lg", "exp",
	     "det", "dim", "ker", "deg", "gcd", "lcm",
	     "Pr", "hom", "arg", "mod", "bmod", "pmod", "rank", "tr":
		return true
	}
	return false
}

@(private = "file")
math_read_delim_token :: proc(p: ^Math_Parser) -> string {
	math_skip_ws(p)
	if p.pos >= len(p.src) {
		return ""
	}
	if p.src[p.pos] == '\\' {
		cmd := math_read_cmd(p)
		switch cmd {
		case "{", "lbrace": return "{"
		case "}", "rbrace": return "}"
		case "|", "lVert", "rVert", "Vert": return "‖"
		case "lvert", "rvert", "vert": return "|"
		case "langle": return "⟨"
		case "rangle": return "⟩"
		case "llangle": return "⟪"
		case "rrangle": return "⟫"
		case "llbracket", "lBrack": return "⟦"
		case "rrbracket", "rBrack": return "⟧"
		case "lfloor": return "⌊"
		case "rfloor": return "⌋"
		case "lceil":  return "⌈"
		case "rceil":  return "⌉"
		case "backslash": return "\\"
		case: return cmd
		}
	}
	ch := p.src[p.pos : p.pos + 1]
	p.pos += 1
	if ch == "." {
		return ""
	}
	return ch
}

@(private = "file")
math_parse_group_text :: proc(p: ^Math_Parser) -> string {
	math_skip_ws(p)
	if p.pos >= len(p.src) {
		return ""
	}
	if p.src[p.pos] != '{' {
		r, w := utf8.decode_rune_in_string(p.src[p.pos:])
		if w <= 0 {
			w = 1
		}
		_ = r
		s := p.src[p.pos : p.pos + w]
		p.pos += w
		return s
	}
	p.pos += 1
	start := p.pos
	depth := 1
	for p.pos < len(p.src) && depth > 0 {
		if p.src[p.pos] == '\\' && p.pos + 1 < len(p.src) {
			p.pos += 2
			continue
		}
		if p.src[p.pos] == '{' {
			depth += 1
		} else if p.src[p.pos] == '}' {
			depth -= 1
			if depth == 0 {
				res := p.src[start:p.pos]
				p.pos += 1
				return res
			}
		}
		p.pos += 1
	}
	return p.src[start:p.pos]
}

@(private = "file")
math_parse_arg :: proc(p: ^Math_Parser) -> ^Math_Node {
	math_skip_ws(p)
	if p.pos >= len(p.src) || p.depth >= MAX_MATH_DEPTH {
		return math_new_text(p, "")
	}
	if p.src[p.pos] == '{' {
		p.pos += 1
		p.depth += 1
		node := math_parse_seq(p, stop_brace = true)
		p.depth -= 1
		if p.pos < len(p.src) && p.src[p.pos] == '}' {
			p.pos += 1
		}
		return node
	}
	return math_parse_atom(p)
}

@(private = "file")
math_parse_optional_bracket :: proc(p: ^Math_Parser) -> ^Math_Node {
	math_skip_ws(p)
	if p.pos >= len(p.src) || p.src[p.pos] != '[' {
		return nil
	}
	p.pos += 1
	start := p.pos
	depth := 1
	for p.pos < len(p.src) && depth > 0 {
		if p.src[p.pos] == '[' {
			depth += 1
		} else if p.src[p.pos] == ']' {
			depth -= 1
			if depth == 0 {
				inner := p.src[start:p.pos]
				p.pos += 1
				sub_p := Math_Parser{src = inner, pos = 0, depth = p.depth + 1, alloc = p.alloc}
				return math_parse_seq(&sub_p)
			}
		}
		p.pos += 1
	}
	return nil
}

@(private = "file")
math_parse_env :: proc(p: ^Math_Parser, env: string) -> ^Math_Node {
	// Skip column specification argument for \begin{array}{ccc}
	if env == "array" {
		_ = math_parse_group_text(p)
	}
	rows := make([dynamic][]^Math_Node, 0, 4, p.alloc)
	cur_row := make([dynamic]^Math_Node, 0, 4, p.alloc)

	p.depth += 1
	defer p.depth -= 1

	for p.pos < len(p.src) && p.depth < MAX_MATH_DEPTH {
		cell := math_parse_seq(p, stop_cell = true)
		append(&cur_row, cell)

		math_skip_ws(p)
		if p.pos >= len(p.src) {
			break
		}
		if p.src[p.pos] == '&' {
			p.pos += 1
			continue
		}
		if cmd, next_pos, ok := math_peek_cmd(p); ok {
			if cmd == "\\" {
				p.pos = next_pos
				// Optional vertical spacing like \\[4pt]
				_ = math_parse_optional_bracket(p)
				append(&rows, cur_row[:])
				cur_row = make([dynamic]^Math_Node, 0, 4, p.alloc)
				continue
			}
			if cmd == "end" {
				p.pos = next_pos
				_ = math_parse_group_text(p)
				break
			}
		}
		break
	}
	if len(cur_row) > 0 {
		// Avoid trailing empty row caused by trailing \\ before \end{...}
		all_empty := true
		for c in cur_row {
			if c != nil && (c.kind != .Seq || len(c.children) > 0) && (c.kind != .Text || len(c.text) > 0) {
				all_empty = false
				break
			}
		}
		if !all_empty || len(rows) == 0 {
			append(&rows, cur_row[:])
		}
	}

	m := math_new_node(p, .Matrix)
	m.text = env
	m.rows = rows[:]
	return m
}

@(private = "file")
math_parse_atom :: proc(p: ^Math_Parser) -> ^Math_Node {
	math_skip_ws(p)
	if p.pos >= len(p.src) || p.depth >= MAX_MATH_DEPTH {
		return nil
	}
	c := p.src[p.pos]
	if c == '{' {
		p.pos += 1
		p.depth += 1
		node := math_parse_seq(p, stop_brace = true)
		p.depth -= 1
		if p.pos < len(p.src) && p.src[p.pos] == '}' {
			p.pos += 1
		}
		return node
	}
	if c == '\\' {
		cmd := math_read_cmd(p)
		switch cmd {
		case "frac", "dfrac", "tfrac", "cfrac":
			n := math_new_node(p, .Frac)
			p.depth += 1
			n.a = math_parse_arg(p)
			n.b = math_parse_arg(p)
			p.depth -= 1
			return n
		case "binom", "dbinom", "tbinom":
			n := math_new_node(p, .Binom)
			p.depth += 1
			n.a = math_parse_arg(p)
			n.b = math_parse_arg(p)
			p.depth -= 1
			return n
		case "sqrt":
			n := math_new_node(p, .Sqrt)
			p.depth += 1
			n.b = math_parse_optional_bracket(p)
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "left":
			ld := math_read_delim_token(p)
			p.depth += 1
			body := math_parse_seq(p, stop_right = true)
			p.depth -= 1
			rd := ""
			if rcmd, next_pos, ok := math_peek_cmd(p); ok && rcmd == "right" {
				p.pos = next_pos
				rd = math_read_delim_token(p)
			}
			n := math_new_node(p, .Delim)
			n.left_delim = ld
			n.right_delim = rd
			n.a = body
			return n
		case "begin":
			env := strings.trim_space(math_parse_group_text(p))
			return math_parse_env(p, env)
		case "hat", "widehat":
			n := math_new_node(p, .Accent)
			n.text = "\u0302"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "bar", "overline":
			n := math_new_node(p, .Accent)
			n.text = "\u0304"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "vec":
			n := math_new_node(p, .Accent)
			n.text = "\u20d7"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "tilde", "widetilde":
			n := math_new_node(p, .Accent)
			n.text = "\u0303"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "dot":
			n := math_new_node(p, .Accent)
			n.text = "\u0307"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "ddot":
			n := math_new_node(p, .Accent)
			n.text = "\u0308"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "underline":
			n := math_new_node(p, .Accent)
			n.text = "\u0332"
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "mathbb":
			n := math_new_node(p, .Style)
			n.style_kind = .Blackboard
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "mathcal", "mathscr":
			n := math_new_node(p, .Style)
			n.style_kind = .Calligraphic
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "underbrace", "overbrace":
			n := math_new_node(p, .Under_Over)
			n.text = cmd
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "underset":
			n := math_new_node(p, .Under_Over)
			n.text = cmd
			p.depth += 1
			n.c = math_parse_arg(p)
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "overset", "stackrel":
			n := math_new_node(p, .Under_Over)
			n.text = cmd
			p.depth += 1
			n.b = math_parse_arg(p)
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "text", "textrm", "mbox", "hbox":
			raw := math_parse_group_text(p)
			return math_new_text(p, math_unescape_text(raw, p.alloc), .Text)
		case "mathrm", "operatorname", "mathsf", "mathtt", "textit", "mathit", "mathfrak":
			n := math_new_node(p, .Style)
			n.style_kind = .Roman
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case "mathbf", "textbf", "boldsymbol", "bm":
			n := math_new_node(p, .Style)
			n.style_kind = .Bold
			p.depth += 1
			n.a = math_parse_arg(p)
			p.depth -= 1
			return n
		case ",", ";", ":", " ":
			n := math_new_node(p, .Space)
			n.space_width = 1
			return n
		case "quad":
			n := math_new_node(p, .Space)
			n.space_width = 2
			return n
		case "qquad":
			n := math_new_node(p, .Space)
			n.space_width = 4
			return n
		case "!", "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle",
		     "limits", "nolimits", "big", "Big", "bigg", "Bigg",
		     "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr",
		     "nonumber", "notag":
			return math_new_text(p, "")
		case "tag", "label", "hspace", "vspace", "phantom":
			_ = math_parse_group_text(p)
			return math_new_text(p, "")
		case "not":
			// Handle \not\in -> ∉, \not= -> ≠
			math_skip_ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == '=' {
				p.pos += 1
				return math_new_text(p, "≠", .Op)
			}
			if ncmd, np, ok := math_peek_cmd(p); ok {
				if ncmd == "in" {
					p.pos = np
					return math_new_text(p, "∉", .Op)
				}
				if ncmd == "equiv" {
					p.pos = np
					return math_new_text(p, "≢", .Op)
				}
				if ncmd == "subset" {
					p.pos = np
					return math_new_text(p, "⊄", .Op)
				}
			}
			return math_new_text(p, "¬", .Text)
		}

		if op, is_int, found := math_lookup_big_op(cmd); found {
			n := math_new_node(p, .Big_Op)
			n.text = op
			n.is_integral = is_int
			return n
		}
		if sym, is_op, found := math_lookup_symbol(cmd); found {
			return math_new_text(p, sym, .Op if is_op else .Text)
		}
		if math_is_named_func(cmd) {
			return math_new_text(p, cmd, .Text)
		}
		return math_new_text(p, cmd, .Text)
	}

	// Binary operator characters
	if c == '=' || c == '+' || c == '-' || c == '<' || c == '>' {
		p.pos += 1
		return math_new_text(p, p.src[p.pos - 1 : p.pos], .Op)
	}
	if c == '\'' {
		p.pos += 1
		return math_new_text(p, "′", .Text)
	}
	if c == '~' {
		n := math_new_node(p, .Space)
		n.space_width = 1
		p.pos += 1
		return n
	}

	// Regular UTF-8 rune
	_, w := utf8.decode_rune_in_string(p.src[p.pos:])
	if w <= 0 {
		w = 1
	}
	s := p.src[p.pos : p.pos + w]
	p.pos += w
	return math_new_text(p, s, .Text)
}

@(private = "file")
math_parse_seq :: proc(
	p: ^Math_Parser,
	stop_brace := false,
	stop_right := false,
	stop_cell := false,
) -> ^Math_Node {
	items := make([dynamic]^Math_Node, 0, 8, p.alloc)

	for p.pos < len(p.src) {
		math_skip_ws(p)
		if p.pos >= len(p.src) {
			break
		}
		c := p.src[p.pos]
		if stop_brace && c == '}' {
			break
		}
		if stop_cell && c == '&' {
			break
		}
		if c == '\\' {
			if cmd, _, ok := math_peek_cmd(p); ok {
				if stop_right && cmd == "right" {
					break
				}
				if stop_cell && (cmd == "\\" || cmd == "end") {
					break
				}
				// Stray \right or \end at top level
				if cmd == "right" || cmd == "end" {
					break
				}
			}
		}

		// Attach ^ and _ scripts to the previous item
		if c == '^' || c == '_' {
			is_sup := c == '^'
			p.pos += 1
			p.depth += 1
			script_arg := math_parse_arg(p)
			p.depth -= 1

			if len(items) > 0 {
				prev := items[len(items) - 1]
				if prev.kind == .Big_Op || prev.kind == .Under_Over {
					if is_sup {
						prev.b = script_arg
					} else {
						prev.c = script_arg
					}
					continue
				}
				if prev.kind == .Script {
					if is_sup {
						prev.b = script_arg
					} else {
						prev.c = script_arg
					}
					continue
				}
				sc := math_new_node(p, .Script)
				sc.a = prev
				if is_sup {
					sc.b = script_arg
				} else {
					sc.c = script_arg
				}
				items[len(items) - 1] = sc
				continue
			} else {
				sc := math_new_node(p, .Script)
				sc.a = math_new_text(p, "")
				if is_sup {
					sc.b = script_arg
				} else {
					sc.c = script_arg
				}
				append(&items, sc)
				continue
			}
		}

		prev_pos := p.pos
		atom := math_parse_atom(p)
		if atom != nil {
			if atom.kind != .Text || len(atom.text) > 0 {
				append(&items, atom)
			}
		}
		if p.pos == prev_pos {
			// Guarantee forward progress on unexpected input
			p.pos += 1
		}
	}

	if len(items) == 1 {
		return items[0]
	}
	seq := math_new_node(p, .Seq)
	seq.children = items[:]
	return seq
}

math_parse :: proc(src: string, allocator := context.temp_allocator) -> ^Math_Node {
	p := Math_Parser{
		src   = src,
		pos   = 0,
		depth = 0,
		alloc = allocator,
	}
	return math_parse_seq(&p)
}

// --- Unicode Character Mappings (Blackboard, Calligraphic, Superscripts, Subscripts) ---

@(private = "file")
math_map_blackboard :: proc(r: rune) -> (string, bool) {
	switch r {
	case 'A': return "𝔸", true
	case 'B': return "𝔹", true
	case 'C': return "ℂ", true
	case 'D': return "𝔻", true
	case 'E': return "𝔼", true
	case 'F': return "𝔽", true
	case 'G': return "𝔾", true
	case 'H': return "ℍ", true
	case 'I': return "𝕀", true
	case 'J': return "𝕁", true
	case 'K': return "𝕂", true
	case 'L': return "𝕃", true
	case 'M': return "𝕄", true
	case 'N': return "ℕ", true
	case 'O': return "𝕆", true
	case 'P': return "ℙ", true
	case 'Q': return "ℚ", true
	case 'R': return "ℝ", true
	case 'S': return "𝕊", true
	case 'T': return "𝕋", true
	case 'U': return "𝕌", true
	case 'V': return "𝕍", true
	case 'W': return "𝕎", true
	case 'X': return "𝕏", true
	case 'Y': return "𝕐", true
	case 'Z': return "ℤ", true
	case '0': return "𝟘", true
	case '1': return "𝟙", true
	}
	return "", false
}

@(private = "file")
math_map_calligraphic :: proc(r: rune) -> (string, bool) {
	switch r {
	case 'A': return "𝒜", true
	case 'B': return "ℬ", true
	case 'C': return "𝒞", true
	case 'D': return "𝒟", true
	case 'E': return "ℰ", true
	case 'F': return "ℱ", true
	case 'G': return "𝒢", true
	case 'H': return "ℋ", true
	case 'I': return "ℐ", true
	case 'J': return "𝒥", true
	case 'K': return "𝒦", true
	case 'L': return "ℒ", true
	case 'M': return "ℳ", true
	case 'N': return "𝒩", true
	case 'O': return "𝒪", true
	case 'P': return "𝒫", true
	case 'Q': return "𝒬", true
	case 'R': return "ℛ", true
	case 'S': return "𝒮", true
	case 'T': return "𝒯", true
	case 'U': return "𝒰", true
	case 'V': return "𝒱", true
	case 'W': return "𝒲", true
	case 'X': return "𝒳", true
	case 'Y': return "𝒴", true
	case 'Z': return "𝒵", true
	}
	return "", false
}

@(private = "file")
math_map_superscript_rune :: proc(r: rune) -> (string, bool) {
	switch r {
	case '0': return "⁰", true
	case '1': return "¹", true
	case '2': return "²", true
	case '3': return "³", true
	case '4': return "⁴", true
	case '5': return "⁵", true
	case '6': return "⁶", true
	case '7': return "⁷", true
	case '8': return "⁸", true
	case '9': return "⁹", true
	case '+': return "⁺", true
	case '-': return "⁻", true
	case '=': return "⁼", true
	case '(': return "⁽", true
	case ')': return "⁾", true
	case 'a': return "ᵃ", true
	case 'b': return "ᵇ", true
	case 'c': return "ᶜ", true
	case 'd': return "ᵈ", true
	case 'e': return "ᵉ", true
	case 'f': return "ᶠ", true
	case 'g': return "ᵍ", true
	case 'h': return "ʰ", true
	case 'i': return "ⁱ", true
	case 'j': return "ʲ", true
	case 'k': return "ᵏ", true
	case 'l': return "ˡ", true
	case 'm': return "ᵐ", true
	case 'n': return "ⁿ", true
	case 'o': return "ᵒ", true
	case 'p': return "ᵖ", true
	case 'r': return "ʳ", true
	case 's': return "ˢ", true
	case 't': return "ᵗ", true
	case 'u': return "ᵘ", true
	case 'v': return "ᵛ", true
	case 'w': return "ʷ", true
	case 'x': return "ˣ", true
	case 'y': return "ʸ", true
	case 'z': return "ᶻ", true
	case 'A': return "ᴬ", true
	case 'B': return "ᴮ", true
	case 'D': return "ᴰ", true
	case 'E': return "ᴱ", true
	case 'G': return "ᴳ", true
	case 'H': return "ᴴ", true
	case 'I': return "ᴵ", true
	case 'J': return "ᴶ", true
	case 'K': return "ᴷ", true
	case 'L': return "ᴸ", true
	case 'M': return "ᴹ", true
	case 'N': return "ᴺ", true
	case 'O': return "ᴼ", true
	case 'P': return "ᴾ", true
	case 'R': return "ᴿ", true
	case 'T': return "ᵀ", true
	case 'U': return "ᵁ", true
	case 'V': return "ⱽ", true
	case 'W': return "ᵂ", true
	case 'α': return "ᵅ", true
	case 'β': return "ᵝ", true
	case 'γ': return "ᵞ", true
	case 'δ': return "ᵟ", true
	case 'θ': return "ᶿ", true
	case 'ι': return "ᶥ", true
	case 'φ': return "ᵠ", true
	case 'χ': return "ᵡ", true
	case ' ': return "", true
	}
	return "", false
}

@(private = "file")
math_map_subscript_rune :: proc(r: rune) -> (string, bool) {
	switch r {
	case '0': return "₀", true
	case '1': return "₁", true
	case '2': return "₂", true
	case '3': return "₃", true
	case '4': return "₄", true
	case '5': return "₅", true
	case '6': return "₆", true
	case '7': return "₇", true
	case '8': return "₈", true
	case '9': return "₉", true
	case '+': return "₊", true
	case '-': return "₋", true
	case '=': return "₌", true
	case '(': return "₍", true
	case ')': return "₎", true
	case 'a': return "ₐ", true
	case 'e': return "ₑ", true
	case 'h': return "ₕ", true
	case 'i': return "ᵢ", true
	case 'j': return "ⱼ", true
	case 'k': return "ₖ", true
	case 'l': return "ₗ", true
	case 'm': return "ₘ", true
	case 'n': return "ₙ", true
	case 'o': return "ₒ", true
	case 'p': return "ₚ", true
	case 'r': return "ᵣ", true
	case 's': return "ₛ", true
	case 't': return "ₜ", true
	case 'u': return "ᵤ", true
	case 'v': return "ᵥ", true
	case 'x': return "ₓ", true
	case 'β': return "ᵦ", true
	case 'γ': return "ᵧ", true
	case 'ρ': return "ᵨ", true
	case 'φ': return "ᵩ", true
	case 'χ': return "ᵪ", true
	case ' ': return "", true
	}
	return "", false
}

@(private = "file")
math_try_script_string :: proc(s: string, is_sup: bool, allocator := context.temp_allocator) -> (out: string, ok: bool) {
	if len(s) == 0 {
		return "", true
	}
	b := strings.builder_make(allocator)
	for r in s {
		mapped: string
		m_ok: bool
		if is_sup {
			mapped, m_ok = math_map_superscript_rune(r)
		} else {
			mapped, m_ok = math_map_subscript_rune(r)
		}
		if !m_ok {
			return "", false
		}
		strings.write_string(&b, mapped)
	}
	return strings.to_string(b), true
}

@(private = "file")
math_apply_style :: proc(s: string, kind: Math_Style_Kind, allocator := context.temp_allocator) -> string {
	if kind != .Blackboard && kind != .Calligraphic {
		return s
	}
	b := strings.builder_make(allocator)
	for r in s {
		if kind == .Blackboard {
			if m, ok := math_map_blackboard(r); ok {
				strings.write_string(&b, m)
				continue
			}
		} else if kind == .Calligraphic {
			if m, ok := math_map_calligraphic(r); ok {
				strings.write_string(&b, m)
				continue
			}
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

@(private = "file")
math_vulgar_fraction :: proc(num, den: string) -> (string, bool) {
	if num == "1" {
		switch den {
		case "2": return "½", true
		case "3": return "⅓", true
		case "4": return "¼", true
		case "5": return "⅕", true
		case "6": return "⅙", true
		case "8": return "⅛", true
		}
	} else if num == "2" {
		switch den {
		case "3": return "⅔", true
		case "5": return "⅖", true
		}
	} else if num == "3" {
		switch den {
		case "4": return "¾", true
		case "5": return "⅗", true
		case "8": return "⅜", true
		}
	} else if num == "4" && den == "5" {
		return "⅘", true
	} else if num == "5" {
		switch den {
		case "6": return "⅚", true
		case "8": return "⅝", true
		}
	} else if num == "7" && den == "8" {
		return "⅞", true
	}
	return "", false
}

@(private = "file")
math_needs_parens_inline :: proc(s: string) -> bool {
	if len(s) <= 1 {
		return false
	}
	depth := 0
	for r, idx in s {
		if r == '(' || r == '[' || r == '{' {
			depth += 1
		} else if r == ')' || r == ']' || r == '}' {
			depth = max(depth - 1, 0)
		} else if depth == 0 && (r == ' ' || r == '+' || (r == '-' && idx > 0) || r == '=' || r == '±' || r == '∓') {
			return true
		}
	}
	return false
}

@(private = "file")
math_is_unary_context :: proc(prev: ^Math_Node) -> bool {
	if prev == nil {
		return true
	}
	if prev.kind == .Op || prev.kind == .Big_Op {
		return true
	}
	if prev.kind == .Text {
		switch prev.text {
		case "(", "[", "{", ",", ";", ":", "|", "⟨", "⌊", "⌈":
			return true
		}
	}
	return false
}

// --- Layer A: Inline 1D Unicode Math Renderer ---

@(private = "file")
math_render_node_inline :: proc(node: ^Math_Node, b: ^strings.Builder, allocator := context.temp_allocator) {
	if node == nil {
		return
	}
	switch node.kind {
	case .Seq:
		var_prev: ^Math_Node = nil
		for child in node.children {
			if child == nil {
				continue
			}
			if child.kind == .Op {
				if (child.text == "-" || child.text == "+" || child.text == "±" || child.text == "∓") && math_is_unary_context(var_prev) {
					strings.write_string(b, child.text)
				} else {
					if strings.builder_len(b^) > 0 {
						cur := strings.to_string(b^)
						if cur[len(cur) - 1] != ' ' {
							strings.write_byte(b, ' ')
						}
					}
					strings.write_string(b, child.text)
					strings.write_byte(b, ' ')
				}
			} else {
				// Add a space after a comma if not already spaced
				if var_prev != nil && var_prev.kind == .Text && (var_prev.text == "," || var_prev.text == ";") {
					cur := strings.to_string(b^)
					if len(cur) > 0 && cur[len(cur) - 1] != ' ' {
						strings.write_byte(b, ' ')
					}
				}
				math_render_node_inline(child, b, allocator)
			}
			var_prev = child
		}
	case .Text:
		strings.write_string(b, node.text)
	case .Op:
		strings.write_string(b, node.text)
	case .Space:
		for _ in 0 ..< max(node.space_width, 1) {
			strings.write_byte(b, ' ')
		}
	case .Frac:
		nb := strings.builder_make(allocator)
		db := strings.builder_make(allocator)
		math_render_node_inline(node.a, &nb, allocator)
		math_render_node_inline(node.b, &db, allocator)
		num := strings.trim_space(strings.to_string(nb))
		den := strings.trim_space(strings.to_string(db))
		if vf, ok := math_vulgar_fraction(num, den); ok {
			strings.write_string(b, vf)
			return
		}
		if math_needs_parens_inline(num) {
			strings.write_byte(b, '(')
			strings.write_string(b, num)
			strings.write_byte(b, ')')
		} else {
			strings.write_string(b, num)
		}
		strings.write_byte(b, '/')
		if math_needs_parens_inline(den) {
			strings.write_byte(b, '(')
			strings.write_string(b, den)
			strings.write_byte(b, ')')
		} else {
			strings.write_string(b, den)
		}
	case .Binom:
		nb := strings.builder_make(allocator)
		db := strings.builder_make(allocator)
		math_render_node_inline(node.a, &nb, allocator)
		math_render_node_inline(node.b, &db, allocator)
		strings.write_string(b, "C(")
		strings.write_string(b, strings.trim_space(strings.to_string(nb)))
		strings.write_string(b, ", ")
		strings.write_string(b, strings.trim_space(strings.to_string(db)))
		strings.write_byte(b, ')')
	case .Sqrt:
		if node.b != nil {
			ib := strings.builder_make(allocator)
			math_render_node_inline(node.b, &ib, allocator)
			idx_s := strings.trim_space(strings.to_string(ib))
			if sup, ok := math_try_script_string(idx_s, true, allocator); ok {
				strings.write_string(b, sup)
			} else {
				strings.write_string(b, idx_s)
			}
		}
		bb := strings.builder_make(allocator)
		math_render_node_inline(node.a, &bb, allocator)
		body := strings.trim_space(strings.to_string(bb))
		strings.write_string(b, "√")
		if utf8.rune_count_in_string(body) > 1 {
			strings.write_byte(b, '(')
			strings.write_string(b, body)
			strings.write_byte(b, ')')
		} else {
			strings.write_string(b, body)
		}
	case .Script:
		math_render_node_inline(node.a, b, allocator)
		if node.c != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.c, &sb, allocator)
			sub := strings.trim_space(strings.to_string(sb))
			if mapped, ok := math_try_script_string(sub, false, allocator); ok {
				strings.write_string(b, mapped)
			} else if utf8.rune_count_in_string(sub) == 1 {
				strings.write_byte(b, '_')
				strings.write_string(b, sub)
			} else {
				strings.write_string(b, "_(")
				strings.write_string(b, sub)
				strings.write_byte(b, ')')
			}
		}
		if node.b != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.b, &sb, allocator)
			sup := strings.trim_space(strings.to_string(sb))
			if mapped, ok := math_try_script_string(sup, true, allocator); ok {
				strings.write_string(b, mapped)
			} else if utf8.rune_count_in_string(sup) == 1 {
				strings.write_byte(b, '^')
				strings.write_string(b, sup)
			} else {
				strings.write_string(b, "^(")
				strings.write_string(b, sup)
				strings.write_byte(b, ')')
			}
		}
	case .Big_Op:
		strings.write_string(b, node.text)
		if node.c != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.c, &sb, allocator)
			sub := strings.trim_space(strings.to_string(sb))
			if mapped, ok := math_try_script_string(sub, false, allocator); ok {
				strings.write_string(b, mapped)
			} else if utf8.rune_count_in_string(sub) == 1 {
				strings.write_byte(b, '_')
				strings.write_string(b, sub)
			} else {
				strings.write_string(b, "_(")
				strings.write_string(b, sub)
				strings.write_byte(b, ')')
			}
		}
		if node.b != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.b, &sb, allocator)
			sup := strings.trim_space(strings.to_string(sb))
			if mapped, ok := math_try_script_string(sup, true, allocator); ok {
				strings.write_string(b, mapped)
			} else if utf8.rune_count_in_string(sup) == 1 {
				strings.write_byte(b, '^')
				strings.write_string(b, sup)
			} else {
				strings.write_string(b, "^(")
				strings.write_string(b, sup)
				strings.write_byte(b, ')')
			}
		}
		strings.write_byte(b, ' ')
	case .Delim:
		strings.write_string(b, node.left_delim)
		math_render_node_inline(node.a, b, allocator)
		strings.write_string(b, node.right_delim)
	case .Accent:
		ab := strings.builder_make(allocator)
		math_render_node_inline(node.a, &ab, allocator)
		inner := strings.to_string(ab)
		if utf8.rune_count_in_string(inner) == 1 {
			strings.write_string(b, inner)
			strings.write_string(b, node.text)
		} else {
			for r in inner {
				strings.write_rune(b, r)
				strings.write_string(b, node.text)
			}
		}
	case .Style:
		sb := strings.builder_make(allocator)
		math_render_node_inline(node.a, &sb, allocator)
		strings.write_string(b, math_apply_style(strings.to_string(sb), node.style_kind, allocator))
	case .Matrix:
		ld, rd := math_env_delims(node.text)
		strings.write_string(b, ld)
		for row, ri in node.rows {
			if ri > 0 {
				strings.write_string(b, "; ")
			}
			for cell, ci in row {
				if ci > 0 {
					strings.write_string(b, ", ")
				}
				cb := strings.builder_make(allocator)
				math_render_node_inline(cell, &cb, allocator)
				strings.write_string(b, strings.trim_space(strings.to_string(cb)))
			}
		}
		strings.write_string(b, rd)
	case .Under_Over:
		math_render_node_inline(node.a, b, allocator)
		if node.text == "underbrace" && node.c != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.c, &sb, allocator)
			sub := strings.trim_space(strings.to_string(sb))
			if len(sub) > 0 {
				strings.write_string(b, " [")
				strings.write_string(b, sub)
				strings.write_byte(b, ']')
			}
		} else if node.text == "overbrace" && node.b != nil {
			sb := strings.builder_make(allocator)
			math_render_node_inline(node.b, &sb, allocator)
			sup := strings.trim_space(strings.to_string(sb))
			if len(sup) > 0 {
				strings.write_string(b, " [")
				strings.write_string(b, sup)
				strings.write_byte(b, ']')
			}
		} else {
			if node.c != nil {
				sb := strings.builder_make(allocator)
				math_render_node_inline(node.c, &sb, allocator)
				sub := strings.trim_space(strings.to_string(sb))
				if len(sub) > 0 {
					if mapped, ok := math_try_script_string(sub, false, allocator); ok {
						strings.write_string(b, mapped)
					} else if utf8.rune_count_in_string(sub) == 1 {
						strings.write_byte(b, '_')
						strings.write_string(b, sub)
					} else {
						strings.write_string(b, "_(")
						strings.write_string(b, sub)
						strings.write_byte(b, ')')
					}
				}
			}
			if node.b != nil {
				sb := strings.builder_make(allocator)
				math_render_node_inline(node.b, &sb, allocator)
				sup := strings.trim_space(strings.to_string(sb))
				if len(sup) > 0 {
					if mapped, ok := math_try_script_string(sup, true, allocator); ok {
						strings.write_string(b, mapped)
					} else if utf8.rune_count_in_string(sup) == 1 {
						strings.write_byte(b, '^')
						strings.write_string(b, sup)
					} else {
						strings.write_string(b, "^(")
						strings.write_string(b, sup)
						strings.write_byte(b, ')')
					}
				}
			}
		}
	}
}

math_render_inline :: proc(latex: string, allocator := context.temp_allocator) -> string {
	node := math_parse(latex, context.temp_allocator)
	b := strings.builder_make(allocator)
	math_render_node_inline(node, &b, context.temp_allocator)
	return strings.trim_space(strings.to_string(b))
}

// --- Layer B: 2D Box-Model Display Equation Renderer ---

@(private = "file")
math_env_delims :: proc(env: string) -> (left, right: string) {
	switch env {
	case "pmatrix", "smallmatrix":
		return "(", ")"
	case "bmatrix":
		return "[", "]"
	case "Bmatrix":
		return "{", "}"
	case "vmatrix":
		return "|", "|"
	case "Vmatrix":
		return "‖", "‖"
	case "cases", "dcases", "rcases":
		return "{", ""
	}
	return "", ""
}

@(private = "file")
math_spaces :: proc(n: int, allocator := context.temp_allocator) -> string {
	if n <= 0 {
		return ""
	}
	return strings.repeat(" ", n, allocator)
}

@(private = "file")
math_box_text :: proc(s: string, allocator := context.temp_allocator) -> Math_Box {
	lines := make([]string, 1, allocator)
	lines[0] = s
	return Math_Box{
		lines    = lines,
		width    = visible_display_width(s),
		height   = 1,
		baseline = 0,
	}
}

@(private = "file")
math_box_empty :: proc(allocator := context.temp_allocator) -> Math_Box {
	return math_box_text("", allocator)
}

@(private = "file")
math_box_pad_h :: proc(box: Math_Box, target_w: int, align: Table_Align, allocator := context.temp_allocator) -> Math_Box {
	if box.width >= target_w {
		return box
	}
	pad := target_w - box.width
	lpad := 0
	rpad := pad
	switch align {
	case .Left:
		lpad = 0
		rpad = pad
	case .Right:
		lpad = pad
		rpad = 0
	case .Center:
		lpad = pad / 2
		rpad = pad - lpad
	}
	lp := math_spaces(lpad, context.temp_allocator)
	rp := math_spaces(rpad, context.temp_allocator)
	lines := make([]string, box.height, allocator)
	for line, i in box.lines {
		b := strings.builder_make(allocator)
		strings.write_string(&b, lp)
		strings.write_string(&b, line)
		strings.write_string(&b, rp)
		lines[i] = strings.to_string(b)
	}
	return Math_Box{
		lines    = lines,
		width    = target_w,
		height   = box.height,
		baseline = box.baseline,
	}
}

@(private = "file")
math_box_hcat :: proc(boxes: []Math_Box, allocator := context.temp_allocator) -> Math_Box {
	if len(boxes) == 0 {
		return math_box_empty(allocator)
	}
	if len(boxes) == 1 {
		return boxes[0]
	}
	max_above := 0
	max_below := 0
	total_w := 0
	for bx in boxes {
		if bx.height == 0 {
			continue
		}
		above := bx.baseline
		below := bx.height - 1 - bx.baseline
		if above > max_above {
			max_above = above
		}
		if below > max_below {
			max_below = below
		}
		total_w += bx.width
	}
	total_h := max_above + 1 + max_below
	lines := make([]string, total_h, allocator)
	for r in 0 ..< total_h {
		b := strings.builder_make(allocator)
		for bx in boxes {
			if bx.height == 0 {
				continue
			}
			src_r := r - (max_above - bx.baseline)
			if src_r >= 0 && src_r < bx.height {
				strings.write_string(&b, bx.lines[src_r])
			} else {
				for _ in 0 ..< bx.width {
					strings.write_byte(&b, ' ')
				}
			}
		}
		lines[r] = strings.to_string(b)
	}
	return Math_Box{
		lines    = lines,
		width    = total_w,
		height   = total_h,
		baseline = max_above,
	}
}

@(private = "file")
math_box_delim_col :: proc(delim: string, height: int, baseline: int, allocator := context.temp_allocator) -> Math_Box {
	if len(delim) == 0 {
		return math_box_empty(allocator)
	}
	h := max(height, 1)
	if h == 1 {
		return math_box_text(delim, allocator)
	}
	lines := make([]string, h, allocator)
	mid := clamp(baseline, 0, h - 1)
	for i in 0 ..< h {
		switch delim {
		case "(":
			if i == 0 {
				lines[i] = "⎛"
			} else if i == h - 1 {
				lines[i] = "⎝"
			} else {
				lines[i] = "⎜"
			}
		case ")":
			if i == 0 {
				lines[i] = "⎞"
			} else if i == h - 1 {
				lines[i] = "⎠"
			} else {
				lines[i] = "⎟"
			}
		case "[":
			if i == 0 {
				lines[i] = "⎡"
			} else if i == h - 1 {
				lines[i] = "⎣"
			} else {
				lines[i] = "⎢"
			}
		case "]":
			if i == 0 {
				lines[i] = "⎤"
			} else if i == h - 1 {
				lines[i] = "⎦"
			} else {
				lines[i] = "⎥"
			}
		case "{":
			if h == 2 {
				lines[i] = "⎧" if i == 0 else "⎩"
			} else if i == 0 {
				lines[i] = "⎧"
			} else if i == h - 1 {
				lines[i] = "⎩"
			} else if i == mid {
				lines[i] = "⎨"
			} else {
				lines[i] = "⎪"
			}
		case "}":
			if h == 2 {
				lines[i] = "⎫" if i == 0 else "⎭"
			} else if i == 0 {
				lines[i] = "⎫"
			} else if i == h - 1 {
				lines[i] = "⎭"
			} else if i == mid {
				lines[i] = "⎬"
			} else {
				lines[i] = "⎪"
			}
		case "|":
			lines[i] = "│"
		case "‖":
			lines[i] = "║"
		case "⌊":
			lines[i] = "⎣" if i == h - 1 else "⎢"
		case "⌋":
			lines[i] = "⎦" if i == h - 1 else "⎥"
		case "⌈":
			lines[i] = "⎡" if i == 0 else "⎢"
		case "⌉":
			lines[i] = "⎤" if i == 0 else "⎥"
		case "⟦":
			if i == 0 {
				lines[i] = "╔"
			} else if i == h - 1 {
				lines[i] = "╚"
			} else {
				lines[i] = "║"
			}
		case "⟧":
			if i == 0 {
				lines[i] = "╗"
			} else if i == h - 1 {
				lines[i] = "╝"
			} else {
				lines[i] = "║"
			}
		case:
			dw := max(visible_display_width(delim), 1)
			lines[i] = delim if i == mid else math_spaces(dw, allocator)
		}
	}
	max_w := 0
	for line in lines {
		w := visible_display_width(line)
		if w > max_w {
			max_w = w
		}
	}
	return Math_Box{
		lines    = lines,
		width    = max_w,
		height   = h,
		baseline = mid,
	}
}

@(private = "file")
math_render_node_box :: proc(node: ^Math_Node, allocator := context.temp_allocator) -> Math_Box {
	if node == nil {
		return math_box_empty(allocator)
	}
	switch node.kind {
	case .Seq:
		parts := make([dynamic]Math_Box, 0, len(node.children) * 2, context.temp_allocator)
		var_prev: ^Math_Node = nil
		for child in node.children {
			if child == nil {
				continue
			}
			if child.kind == .Op {
				if (child.text == "-" || child.text == "+" || child.text == "±" || child.text == "∓") && math_is_unary_context(var_prev) {
					append(&parts, math_box_text(child.text, allocator))
				} else {
					if len(parts) > 0 {
						append(&parts, math_box_text(" ", allocator))
					}
					append(&parts, math_box_text(child.text, allocator))
					append(&parts, math_box_text(" ", allocator))
				}
			} else {
				if var_prev != nil && var_prev.kind == .Text && (var_prev.text == "," || var_prev.text == ";") {
					append(&parts, math_box_text(" ", allocator))
				}
				bx := math_render_node_box(child, allocator)
				if bx.width > 0 {
					append(&parts, bx)
				}
			}
			var_prev = child
		}
		return math_box_hcat(parts[:], allocator)

	case .Text, .Op:
		return math_box_text(node.text, allocator)

	case .Space:
		return math_box_text(math_spaces(max(node.space_width, 1), allocator), allocator)

	case .Frac:
		num_b := math_render_node_box(node.a, allocator)
		den_b := math_render_node_box(node.b, allocator)
		bar_w := max(max(num_b.width, den_b.width), 1)
		if bar_w > 1 {
			bar_w += 2
		}
		num_p := math_box_pad_h(num_b, bar_w, .Center, allocator)
		den_p := math_box_pad_h(den_b, bar_w, .Center, allocator)
		total_h := num_p.height + 1 + den_p.height
		lines := make([]string, total_h, allocator)
		for i in 0 ..< num_p.height {
			lines[i] = num_p.lines[i]
		}
		lines[num_p.height] = strings.repeat("─", bar_w, allocator)
		for i in 0 ..< den_p.height {
			lines[num_p.height + 1 + i] = den_p.lines[i]
		}
		return Math_Box{
			lines    = lines,
			width    = bar_w,
			height   = total_h,
			baseline = num_p.height,
		}

	case .Binom:
		top_b := math_render_node_box(node.a, allocator)
		bot_b := math_render_node_box(node.b, allocator)
		w := max(max(top_b.width, bot_b.width), 1)
		top_p := math_box_pad_h(top_b, w, .Center, allocator)
		bot_p := math_box_pad_h(bot_b, w, .Center, allocator)
		total_h := top_p.height + bot_p.height
		lines := make([]string, total_h, allocator)
		for i in 0 ..< top_p.height {
			lines[i] = top_p.lines[i]
		}
		for i in 0 ..< bot_p.height {
			lines[top_p.height + i] = bot_p.lines[i]
		}
		inner := Math_Box{lines = lines, width = w, height = total_h, baseline = top_p.height - 1}
		ld := math_box_delim_col("(", inner.height, inner.baseline, allocator)
		rd := math_box_delim_col(")", inner.height, inner.baseline, allocator)
		return math_box_hcat({ld, inner, rd}, allocator)

	case .Sqrt:
		body := math_render_node_box(node.a, allocator)
		idx_str := ""
		if node.b != nil {
			ib := strings.builder_make(context.temp_allocator)
			math_render_node_inline(node.b, &ib, context.temp_allocator)
			raw_idx := strings.trim_space(strings.to_string(ib))
			if sup, ok := math_try_script_string(raw_idx, true, allocator); ok {
				idx_str = sup
			} else {
				idx_str = raw_idx
			}
		}
		if body.height == 1 {
			// Single-line body: √(body) or √x cleanly
			b := strings.builder_make(allocator)
			strings.write_string(&b, idx_str)
			strings.write_string(&b, "√")
			inner := body.lines[0]
			if utf8.rune_count_in_string(inner) > 1 {
				strings.write_byte(&b, '(')
				strings.write_string(&b, inner)
				strings.write_byte(&b, ')')
			} else {
				strings.write_string(&b, inner)
			}
			return math_box_text(strings.to_string(b), allocator)
		}
		// Multi-line body: overbar + left radical stem
		idx_w := visible_display_width(idx_str)
		stem_w := max(idx_w + 1, 2)
		total_h := body.height + 1
		lines := make([]string, total_h, allocator)
		// Top overbar
		top_b := strings.builder_make(allocator)
		for _ in 0 ..< stem_w {
			strings.write_byte(&top_b, ' ')
		}
		for _ in 0 ..< body.width {
			strings.write_string(&top_b, "─")
		}
		lines[0] = strings.to_string(top_b)
		for r in 0 ..< body.height {
			rb := strings.builder_make(allocator)
			if r == body.height - 1 {
				if idx_w > 0 {
					for _ in 0 ..< max(stem_w - 2, 0) {
						strings.write_byte(&rb, ' ')
					}
					strings.write_string(&rb, "╲╱")
				} else {
					strings.write_string(&rb, "╲╱")
				}
			} else if r == body.height - 2 && idx_w > 0 {
				strings.write_string(&rb, idx_str)
				for _ in 0 ..< max(stem_w - idx_w - 1, 0) {
					strings.write_byte(&rb, ' ')
				}
				strings.write_string(&rb, "│")
			} else {
				for _ in 0 ..< (stem_w - 1) {
					strings.write_byte(&rb, ' ')
				}
				strings.write_string(&rb, "│")
			}
			strings.write_string(&rb, body.lines[r])
			lines[r + 1] = strings.to_string(rb)
		}
		return Math_Box{
			lines    = lines,
			width    = stem_w + body.width,
			height   = total_h,
			baseline = body.baseline + 1,
		}

	case .Script:
		base_b := math_render_node_box(node.a, allocator)
		if base_b.height == 1 {
			// Compact inline Unicode scripts on 1-line bases
			b := strings.builder_make(allocator)
			strings.write_string(&b, base_b.lines[0])
			if node.c != nil {
				sb := strings.builder_make(context.temp_allocator)
				math_render_node_inline(node.c, &sb, context.temp_allocator)
				sub := strings.trim_space(strings.to_string(sb))
				if mapped, ok := math_try_script_string(sub, false, context.temp_allocator); ok {
					strings.write_string(&b, mapped)
				} else if utf8.rune_count_in_string(sub) == 1 {
					strings.write_byte(&b, '_')
					strings.write_string(&b, sub)
				} else {
					strings.write_string(&b, "_(")
					strings.write_string(&b, sub)
					strings.write_byte(&b, ')')
				}
			}
			if node.b != nil {
				sb := strings.builder_make(context.temp_allocator)
				math_render_node_inline(node.b, &sb, context.temp_allocator)
				sup := strings.trim_space(strings.to_string(sb))
				if mapped, ok := math_try_script_string(sup, true, context.temp_allocator); ok {
					strings.write_string(&b, mapped)
				} else if utf8.rune_count_in_string(sup) == 1 {
					strings.write_byte(&b, '^')
					strings.write_string(&b, sup)
				} else {
					strings.write_string(&b, "^(")
					strings.write_string(&b, sup)
					strings.write_byte(&b, ')')
				}
			}
			return math_box_text(strings.to_string(b), allocator)
		}
		// Tall base (e.g. parenthesized fraction or matrix): place sup at top-right and sub at bottom-right
		sup_s := ""
		sub_s := ""
		if node.b != nil {
			sb := strings.builder_make(context.temp_allocator)
			math_render_node_inline(node.b, &sb, context.temp_allocator)
			sup_s = strings.trim_space(strings.to_string(sb))
		}
		if node.c != nil {
			sb := strings.builder_make(context.temp_allocator)
			math_render_node_inline(node.c, &sb, context.temp_allocator)
			sub_s = strings.trim_space(strings.to_string(sb))
		}
		sw := max(visible_display_width(sup_s), visible_display_width(sub_s))
		if sw == 0 {
			return base_b
		}
		lines := make([]string, base_b.height, allocator)
		for r in 0 ..< base_b.height {
			rb := strings.builder_make(allocator)
			strings.write_string(&rb, base_b.lines[r])
			if r == 0 && len(sup_s) > 0 {
				strings.write_string(&rb, sup_s)
				for _ in 0 ..< (sw - visible_display_width(sup_s)) {
					strings.write_byte(&rb, ' ')
				}
			} else if r == base_b.height - 1 && len(sub_s) > 0 {
				strings.write_string(&rb, sub_s)
				for _ in 0 ..< (sw - visible_display_width(sub_s)) {
					strings.write_byte(&rb, ' ')
				}
			} else {
				for _ in 0 ..< sw {
					strings.write_byte(&rb, ' ')
				}
			}
			lines[r] = strings.to_string(rb)
		}
		return Math_Box{
			lines    = lines,
			width    = base_b.width + sw,
			height   = base_b.height,
			baseline = base_b.baseline,
		}

	case .Big_Op:
		sup_s := ""
		sub_s := ""
		if node.b != nil {
			sb := strings.builder_make(context.temp_allocator)
			math_render_node_inline(node.b, &sb, context.temp_allocator)
			sup_s = strings.trim_space(strings.to_string(sb))
		}
		if node.c != nil {
			sb := strings.builder_make(context.temp_allocator)
			math_render_node_inline(node.c, &sb, context.temp_allocator)
			sub_s = strings.trim_space(strings.to_string(sb))
		}
		if node.is_integral && (len(sup_s) > 0 || len(sub_s) > 0) && node.text == "∫" {
			// Tall 3-row integral with limits to the right: ⌠b / │ / ⌡a
			lim_w := max(visible_display_width(sup_s), visible_display_width(sub_s))
			lines := make([]string, 3, allocator)
			lines[0] = fmt_integral_row("⌠", sup_s, lim_w, allocator)
			lines[1] = fmt_integral_row("│", "", lim_w, allocator)
			lines[2] = fmt_integral_row("⌡", sub_s, lim_w, allocator)
			return Math_Box{
				lines    = lines,
				width    = 1 + lim_w + 1,
				height   = 3,
				baseline = 1,
			}
		}
		if len(sup_s) == 0 && len(sub_s) == 0 {
			return math_box_text(strings.concatenate({node.text, " "}, allocator), allocator)
		}
		op_w := visible_display_width(node.text)
		sup_w := visible_display_width(sup_s)
		sub_w := visible_display_width(sub_s)
		col_w := max(max(op_w, sup_w), sub_w)
		rows := make([dynamic]string, 0, 3, allocator)
		base_row := 0
		if len(sup_s) > 0 {
			append(&rows, math_box_pad_h(math_box_text(sup_s, allocator), col_w, .Center, allocator).lines[0])
			base_row = 1
		}
		append(&rows, math_box_pad_h(math_box_text(node.text, allocator), col_w, .Center, allocator).lines[0])
		if len(sub_s) > 0 {
			append(&rows, math_box_pad_h(math_box_text(sub_s, allocator), col_w, .Center, allocator).lines[0])
		}
		op_box := Math_Box{
			lines    = rows[:],
			width    = col_w,
			height   = len(rows),
			baseline = base_row,
		}
		return math_box_hcat({op_box, math_box_text(" ", allocator)}, allocator)

	case .Delim:
		inner := math_render_node_box(node.a, allocator)
		ld := math_box_delim_col(node.left_delim, inner.height, inner.baseline, allocator)
		rd := math_box_delim_col(node.right_delim, inner.height, inner.baseline, allocator)
		return math_box_hcat({ld, inner, rd}, allocator)

	case .Accent:
		ib := strings.builder_make(allocator)
		math_render_node_inline(node, &ib, context.temp_allocator)
		return math_box_text(strings.to_string(ib), allocator)

	case .Style:
		inner := math_render_node_box(node.a, allocator)
		if node.style_kind == .Blackboard || node.style_kind == .Calligraphic {
			lines := make([]string, inner.height, allocator)
			max_w := 0
			for line, i in inner.lines {
				lines[i] = math_apply_style(line, node.style_kind, allocator)
				w := visible_display_width(lines[i])
				if w > max_w {
					max_w = w
				}
			}
			return Math_Box{lines = lines, width = max_w, height = inner.height, baseline = inner.baseline}
		}
		return inner

	case .Matrix:
		if len(node.rows) == 0 {
			return math_box_empty(allocator)
		}
		num_cols := 0
		for r in node.rows {
			if len(r) > num_cols {
				num_cols = len(r)
			}
		}
		if num_cols == 0 {
			return math_box_empty(allocator)
		}
		cell_boxes := make([][]Math_Box, len(node.rows), context.temp_allocator)
		col_w := make([]int, num_cols, context.temp_allocator)
		for row, ri in node.rows {
			cell_boxes[ri] = make([]Math_Box, num_cols, context.temp_allocator)
			for ci in 0 ..< num_cols {
				bx := math_render_node_box(row[ci], allocator) if ci < len(row) else math_box_empty(allocator)
				cell_boxes[ri][ci] = bx
				if bx.width > col_w[ci] {
					col_w[ci] = bx.width
				}
			}
		}

		is_aligned := node.text == "aligned" || node.text == "align" || node.text == "align*" || node.text == "split"
		is_cases := node.text == "cases" || node.text == "dcases"
		col_gap := " " if is_aligned else "  "

		all_lines := make([dynamic]string, 0, len(node.rows) * 2, allocator)
		for ri in 0 ..< len(node.rows) {
			row_parts := make([dynamic]Math_Box, 0, num_cols * 2, context.temp_allocator)
			for ci in 0 ..< num_cols {
				if ci > 0 {
					append(&row_parts, math_box_text(col_gap, allocator))
				}
				align: Table_Align = .Center
				if is_cases {
					align = .Left
				} else if is_aligned {
					align = .Right if (ci % 2 == 0) else .Left
				}
				append(&row_parts, math_box_pad_h(cell_boxes[ri][ci], col_w[ci], align, allocator))
			}
			row_box := math_box_hcat(row_parts[:], allocator)
			for line in row_box.lines {
				append(&all_lines, line)
			}
		}

		total_w := 0
		for line in all_lines {
			w := visible_display_width(line)
			if w > total_w {
				total_w = w
			}
		}
		inner := Math_Box{
			lines    = all_lines[:],
			width    = total_w,
			height   = len(all_lines),
			baseline = len(all_lines) / 2,
		}
		ld_s, rd_s := math_env_delims(node.text)
		if len(ld_s) == 0 && len(rd_s) == 0 {
			return inner
		}
		parts := make([dynamic]Math_Box, 0, 5, context.temp_allocator)
		if len(ld_s) > 0 {
			append(&parts, math_box_delim_col(ld_s, inner.height, inner.baseline, allocator))
			append(&parts, math_box_text(" ", allocator))
		}
		append(&parts, inner)
		if len(rd_s) > 0 {
			append(&parts, math_box_text(" ", allocator))
			append(&parts, math_box_delim_col(rd_s, inner.height, inner.baseline, allocator))
		}
		return math_box_hcat(parts[:], allocator)

	case .Under_Over:
		body_b := math_render_node_box(node.a, allocator)
		over_b := math_render_node_box(node.b, allocator) if node.b != nil else math_box_empty(allocator)
		under_b := math_render_node_box(node.c, allocator) if node.c != nil else math_box_empty(allocator)
		has_over := node.b != nil && over_b.width > 0
		has_under := node.c != nil && under_b.width > 0

		col_w := max(body_b.width, 1)
		if has_over && over_b.width > col_w {
			col_w = over_b.width
		}
		if has_under && under_b.width > col_w {
			col_w = under_b.width
		}

		rows := make([dynamic]string, 0, body_b.height + over_b.height + under_b.height + 2, allocator)
		if has_over {
			over_p := math_box_pad_h(over_b, col_w, .Center, allocator)
			for line in over_p.lines {
				append(&rows, line)
			}
		}
		if node.text == "overbrace" {
			brace := math_horizontal_brace(max(body_b.width, 1), true, allocator)
			brace_p := math_box_pad_h(math_box_text(brace, allocator), col_w, .Center, allocator)
			append(&rows, brace_p.lines[0])
		}
		baseline := len(rows) + body_b.baseline
		body_p := math_box_pad_h(body_b, col_w, .Center, allocator)
		for line in body_p.lines {
			append(&rows, line)
		}
		if node.text == "underbrace" {
			brace := math_horizontal_brace(max(body_b.width, 1), false, allocator)
			brace_p := math_box_pad_h(math_box_text(brace, allocator), col_w, .Center, allocator)
			append(&rows, brace_p.lines[0])
		}
		if has_under {
			under_p := math_box_pad_h(under_b, col_w, .Center, allocator)
			for line in under_p.lines {
				append(&rows, line)
			}
		}
		return Math_Box{
			lines    = rows[:],
			width    = col_w,
			height   = len(rows),
			baseline = baseline,
		}
	}
	return math_box_empty(allocator)
}

@(private = "file")
math_unescape_text :: proc(raw: string, allocator := context.temp_allocator) -> string {
	if !strings.contains_rune(raw, '\\') {
		return raw
	}
	b := strings.builder_make(allocator)
	i := 0
	for i < len(raw) {
		if raw[i] == '\\' && i + 1 < len(raw) {
			next := raw[i + 1]
			switch next {
			case '_', '%', '&', '#', '$', '{', '}', ' ', '~', '^', '\\':
				strings.write_byte(&b, next)
				i += 2
				continue
			}
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
math_horizontal_brace :: proc(w: int, is_over: bool, allocator := context.temp_allocator) -> string {
	if w <= 1 {
		return "┴" if is_over else "┬"
	}
	if w == 2 {
		return "╭╮" if is_over else "╰╯"
	}
	left_ch := "╭" if is_over else "╰"
	mid_ch := "┴" if is_over else "┬"
	right_ch := "╮" if is_over else "╯"
	inner := w - 2
	l_bars := (inner - 1) / 2
	r_bars := inner - 1 - l_bars
	b := strings.builder_make(allocator)
	strings.write_string(&b, left_ch)
	for _ in 0 ..< l_bars {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, mid_ch)
	for _ in 0 ..< r_bars {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, right_ch)
	return strings.to_string(b)
}

@(private = "file")
fmt_integral_row :: proc(glyph, lim: string, lim_w: int, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, glyph)
	strings.write_string(&b, lim)
	for _ in 0 ..< (lim_w - visible_display_width(lim) + 1) {
		strings.write_byte(&b, ' ')
	}
	return strings.to_string(b)
}

math_render_display_box :: proc(latex: string, allocator := context.temp_allocator) -> Math_Box {
	trimmed := strings.trim_space(latex)
	if len(trimmed) == 0 {
		return math_box_empty(allocator)
	}
	node := math_parse(trimmed, context.temp_allocator)
	return math_render_node_box(node, allocator)
}

// Formats a display equation block ($$ ... $$ or \[ ... \]) as a framed 2D terminal box,
// falling back to 1D Unicode rendering if the 2D box exceeds max_width.
ui_format_display_math :: proc(
	latex: string,
	indent := "",
	max_width := 0,
	allocator := context.temp_allocator,
) -> string {
	trimmed := strings.trim_space(latex)
	if len(trimmed) == 0 {
		return ""
	}
	term_w := max_width if max_width > 0 else terminal_columns()
	indent_w := visible_display_width(indent)
	// Frame overhead: indent + "│  " (3) + "  │" (3) = indent_w + 6
	avail := (term_w - indent_w - 6) if term_w > 0 else 0

	box := math_render_display_box(trimmed, context.temp_allocator)
	if avail > 0 && box.width > avail {
		// Fallback to compact 1D Unicode rendering
		inline := math_render_inline(trimmed, context.temp_allocator)
		box = math_box_text(inline, context.temp_allocator)
	}

	inner_w := max(box.width, 1)
	b := strings.builder_make(allocator)

	// Top border: ╭──────╮
	strings.write_string(&b, indent)
	strings.write_string(&b, ANSI_MUTED)
	strings.write_string(&b, "╭")
	for _ in 0 ..< (inner_w + 4) {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "╮")
	strings.write_string(&b, ANSI_RESET)
	strings.write_byte(&b, '\n')

	// Equation lines
	for line in box.lines {
		vis_w := visible_display_width(line)
		pad := max(inner_w - vis_w, 0)
		strings.write_string(&b, indent)
		strings.write_string(&b, ANSI_MUTED)
		strings.write_string(&b, "│")
		strings.write_string(&b, ANSI_RESET)
		strings.write_string(&b, "  ")
		strings.write_string(&b, ANSI_SKY)
		strings.write_string(&b, line)
		strings.write_string(&b, ANSI_RESET)
		for _ in 0 ..< (pad + 2) {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, ANSI_MUTED)
		strings.write_string(&b, "│")
		strings.write_string(&b, ANSI_RESET)
		strings.write_byte(&b, '\n')
	}

	// Bottom border: ╰──────╯
	strings.write_string(&b, indent)
	strings.write_string(&b, ANSI_MUTED)
	strings.write_string(&b, "╰")
	for _ in 0 ..< (inner_w + 4) {
		strings.write_string(&b, "─")
	}
	strings.write_string(&b, "╯")
	strings.write_string(&b, ANSI_RESET)
	return strings.to_string(b)
}
