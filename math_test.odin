package mimir

import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
test_math_inline_symbols_and_scripts :: proc(t: ^testing.T) {
	testing.expect_value(t, math_render_inline(`E = mc^2`), "E = mc²")
	testing.expect_value(t, math_render_inline(`a_{i+1} + b_n = c^n`), "aᵢ₊₁ + bₙ = cⁿ")
	testing.expect_value(t, math_render_inline(`\alpha + \beta \leq \gamma \neq \Omega`), "α + β ≤ γ ≠ Ω")
	testing.expect_value(t, math_render_inline(`\forall x \in \mathbb{R}, x^2 \geq 0`), "∀x ∈ ℝ, x² ≥ 0")
	testing.expect_value(t, math_render_inline(`\frac{1}{2} + \frac{3}{4}`), "½ + ¾")
	testing.expect_value(t, math_render_inline(`\frac{a+b}{2c}`), "(a + b)/2c")
	testing.expect_value(t, math_render_inline(`\sqrt{x} + \sqrt[3]{x+1}`), "√x + ³√(x + 1)")
	testing.expect_value(t, math_render_inline(`x \to \infty \implies f(x) \approx 0`), "x → ∞ ⇒ f(x) ≈ 0")

	// Combining accent
	hat_x := math_render_inline(`\hat{x} + \vec{v}`)
	testing.expect(t, strings.contains(hat_x, "x\u0302") && strings.contains(hat_x, "v\u20d7"), hat_x)

	// Full Unicode subscript vs unmapped subscript/superscript fallback
	testing.expect_value(t, math_render_inline(`x_{max}`), "xₘₐₓ")
	fb := math_render_inline(`x_{bcd} + y^{\infty}`)
	testing.expect(t, strings.contains(fb, "x_(bcd)") && strings.contains(fb, "y^∞"), fb)
}

@(test)
test_math_inline_markdown_and_false_positives :: proc(t: ^testing.T) {
	in_code := false
	code_lang := ""

	// Inline $...$ and \(...\)
	s1 := ui_format_markdown_line(`Euler's identity is $e^{i\pi} + 1 = 0$ and \(\alpha \in \mathbb{C}\).`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(s1, ANSI_SKY), s1)
	testing.expect(t, strings.contains(s1, "e^(iπ) + 1 = 0"), s1)
	testing.expect(t, strings.contains(s1, "α ∈ ℂ"), s1)

	// Currency and shell variables must NOT be treated as math
	curr := ui_format_markdown_line(`It costs $5 or between $10 and $20 ($5,$10) using $HOME and \$x.`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, !strings.contains(curr, ANSI_SKY), fmt.tprintf("unexpected math styling in currency line: %q", curr))
	testing.expect(t, strings.contains(curr, "$5"), curr)
	testing.expect(t, strings.contains(curr, "$10 and $20"), curr)
	testing.expect(t, strings.contains(curr, "$HOME"), curr)
	testing.expect(t, strings.contains(curr, "$x"), curr)

	// Inline code span must NOT render math inside backticks
	code_span := ui_format_markdown_line("Raw latex `\\alpha^2` vs $\\alpha^2$", &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(code_span, `\alpha^2`), code_span)
	testing.expect(t, strings.contains(code_span, "α²"), code_span)

	// Math inside markdown table cells keeps aligned borders
	rows := []string{
		`| Formula | Meaning |`,
		`|:--------|:--------|`,
		`| $E = mc^2$ | Mass-energy |`,
		`| \(\sum_{i=1}^n i\) | Sum |`,
	}
	tbl := ui_format_markdown_table(rows, max_width = 80, allocator = context.temp_allocator)
	tlines := strings.split_lines(tbl, context.temp_allocator)
	testing.expect(t, strings.contains(tbl, "E = mc²"), tbl)
	testing.expect(t, strings.contains(tbl, "∑"), tbl)
	expected_w := visible_display_width(tlines[0])
	for line in tlines {
		testing.expect_value(t, visible_display_width(line), expected_w)
	}
}

@(test)
test_math_display_2d_boxes :: proc(t: ^testing.T) {
	// Quadratic formula: stacked fraction + square root
	quad := ui_format_display_math(`x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}`, max_width = 80)
	qlines := strings.split_lines(quad, context.temp_allocator)
	testing.expect(t, len(qlines) == 5, fmt.tprintf("expected 5 lines (top + 3 eq + bot), got %d:\n%s", len(qlines), quad))
	testing.expect(t, strings.contains(quad, "-b ± √(b² - 4ac)"), quad)
	testing.expect(t, strings.contains(quad, "───"), quad)
	testing.expect(t, strings.contains(quad, "2a"), quad)
	// Every row in the framed display box must have identical visible width
	qw := visible_display_width(qlines[0])
	for line in qlines {
		testing.expect_value(t, visible_display_width(line), qw)
	}

	// Summation with stacked bounds
	sum_box := math_render_display_box(`\sum_{i=1}^{n} \frac{1}{i^2} = \frac{\pi^2}{6}`)
	testing.expect(t, sum_box.height == 3, fmt.tprintf("expected height 3, got %d", sum_box.height))
	sum_joined := strings.join(sum_box.lines, "\n", context.temp_allocator)
	testing.expect(t, strings.contains(sum_joined, "∑"), sum_joined)
	testing.expect(t, strings.contains(sum_joined, "i = 1") || strings.contains(sum_joined, "i=1"), sum_joined)
	testing.expect(t, strings.contains(sum_joined, "π²"), sum_joined)

	// Definite integral with tall glyphs
	int_box := math_render_display_box(`\int_{0}^{\infty} e^{-x} dx = 1`)
	testing.expect(t, int_box.height == 3, fmt.tprintf("expected height 3, got %d", int_box.height))
	int_joined := strings.join(int_box.lines, "\n", context.temp_allocator)
	testing.expect(t, strings.contains(int_joined, "⌠") && strings.contains(int_joined, "⌡") && strings.contains(int_joined, "∞"), int_joined)

	// Matrix (pmatrix) & cases
	mat_box := math_render_display_box(`A = \begin{pmatrix} a & b \\ c & d \end{pmatrix}`)
	testing.expect(t, mat_box.height == 2, fmt.tprintf("expected height 2, got %d", mat_box.height))
	mat_joined := strings.join(mat_box.lines, "\n", context.temp_allocator)
	testing.expect(t, strings.contains(mat_joined, "⎛") && strings.contains(mat_joined, "⎠"), mat_joined)

	cases_box := math_render_display_box(`|x| = \begin{cases} x & x \geq 0 \\ -x & x < 0 \end{cases}`)
	cases_joined := strings.join(cases_box.lines, "\n", context.temp_allocator)
	testing.expect(t, strings.contains(cases_joined, "⎧") && strings.contains(cases_joined, "⎩"), cases_joined)

	// Single-line display math via ui_format_markdown_line ($$...$$ and \[...\])
	in_code := false
	code_lang := ""
	dm1 := ui_format_markdown_line(`$$ \frac{a}{b} $$`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(dm1, "╭") && strings.contains(dm1, "─") && strings.contains(dm1, "╰"), dm1)
	dm2 := ui_format_markdown_line(`\[ \binom{n}{k} \]`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(dm2, "⎛") && strings.contains(dm2, "⎠"), dm2)

	// Narrow terminal fallback collapses wide 2D box to 1D Unicode
	narrow := ui_format_display_math(`x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}`, max_width = 20)
	nlines := strings.split_lines(narrow, context.temp_allocator)
	testing.expect(t, len(nlines) == 3, fmt.tprintf("expected 3-line fallback box, got %d:\n%s", len(nlines), narrow))

	// Malformed input must not crash or hang
	_ = math_render_inline(`\frac{a}{ \begin{pmatrix} 1 & 2 \left( {{{{{`)
	_ = math_render_display_box(`\sqrt{\frac{1}{ \left[`)
}

@(test)
test_render_markdown_block_replay :: proc(t: ^testing.T) {
	md := strings.join({
		"# Recap",
		"Inline $E = mc^2$ and **bold**.",
		"$$",
		`\frac{1}{2} + \frac{1}{3}`,
		"$$",
		"| A | B |",
		"|---|---|",
		"| 1 | 2 |",
		"```odin",
		"proc main() {}",
		"```",
	}, "\n", context.temp_allocator)

	out := ui_render_markdown_block(md, context.temp_allocator)
	testing.expect(t, strings.contains(out, "Recap"), out)
	testing.expect(t, strings.contains(out, "E = mc²"), out)
	testing.expect(t, strings.contains(out, "───"), out) // 2D fraction bar
	testing.expect(t, strings.contains(out, "╭") && strings.contains(out, "┴") && strings.contains(out, "╯"), out) // table borders
	testing.expect(t, strings.contains(out, ANSI_PURPLE) && strings.contains(out, "proc"), out) // syntax highlighted code
}

@(test)
test_math_nested_in_markdown_formatting :: proc(t: ^testing.T) {
	in_code := false
	code_lang := ""

	// Math nested inside **bold** in ordered list items
	l1 := ui_format_markdown_line(`1. **Sources vanish identically ($\sigma_W = 0$)**: continuous normal velocity.`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(l1, "σ_W = 0"), l1)
	testing.expect(t, !strings.contains(l1, `\sigma`), l1)
	testing.expect(t, !strings.contains(l1, "$"), l1)

	l2 := ui_format_markdown_line(`2. **Doublets survive ($\mu_W = \Delta\phi_W$)**: stays **$O(1)$** bounded.`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(l2, "μ_W = Δϕ_W"), l2)
	testing.expect(t, strings.contains(l2, "O(1)"), l2)
	testing.expect(t, !strings.contains(l2, "$"), l2)

	// Inline math and *italic* inside ATX headings
	h3 := ui_format_markdown_line(`### 3. Why the Body $S_B$ Has *Both* Sources and Doublets`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(h3, "S_B"), h3)
	testing.expect(t, strings.contains(h3, ANSI_ITALIC) && strings.contains(h3, "Both"), h3)
	testing.expect(t, !strings.contains(h3, "$S_B$"), h3)
	testing.expect(t, !strings.contains(h3, "*Both*"), h3)

	// Italic wrapping math that itself contains '*' (e.g. $a^*$)
	it := ui_format_markdown_line(`*adjoint $a^* = b$ note*`, &in_code, context.temp_allocator, &code_lang)
	testing.expect(t, strings.contains(it, ANSI_ITALIC), it)
	testing.expect(t, strings.contains(it, "a^* = b") || strings.contains(it, "a* = b"), it)
	testing.expect(t, !strings.contains(it, "$"), it)

	// Bold math inside markdown table cells (Morino BEM table regression)
	rows := []string{
		`| Choice of interior $\phi^-$ | Resulting singularities on $S_B$ |`,
		`|:----------------------------|:---------------------------------|`,
		`| **$\phi^- = \phi^+$ on $S_B$** | Sources only ($\mu_B = 0$) |`,
		`| **$\frac{\partial\phi^-}{\partial n_B} = \frac{\partial\phi^+}{\partial n_B}$ on $S_B$** | Doublets only ($\sigma_B = 0$) |`,
		`| **$\phi^- \equiv 0$ in $\Omega^-$ (Morino)** | Sources + Doublets ($\sigma_B = \partial\phi/\partial n_B$, $\mu_B = \phi$) |`,
	}
	tbl := ui_format_markdown_table(rows, max_width = 140, allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(tbl, "$"), tbl)
	testing.expect(t, !strings.contains(tbl, `\phi`), tbl)
	testing.expect(t, !strings.contains(tbl, `\frac`), tbl)
	testing.expect(t, strings.contains(tbl, "ϕ⁻ = ϕ⁺"), tbl)
	testing.expect(t, strings.contains(tbl, "ϕ⁻ ≡ 0"), tbl)
	testing.expect(t, strings.contains(tbl, "Ω⁻"), tbl)
	tlines := strings.split_lines(tbl, context.temp_allocator)
	expected_w := visible_display_width(tlines[0])
	for line in tlines {
		testing.expect_value(t, visible_display_width(line), expected_w)
	}
}

@(test)
test_math_double_brackets_underbrace_and_text_escapes :: proc(t: ^testing.T) {
	// Standalone \llbracket / \rrbracket and single-rune big-op subscript (\oint_C)
	testing.expect_value(t, math_render_inline(`\llbracket \phi \rrbracket`), "⟦ϕ⟧")
	testing.expect_value(t, math_render_inline(`\Gamma = \oint_C V \cdot dl = \Delta\phi_W`), "Γ = ∮_C V · dl = Δϕ_W")

	// Display math with \left\llbracket ... \right\rrbracket must render tall brackets and keep box aligned
	jump := ui_format_display_math(
		`\left\llbracket \frac{\partial\phi}{\partial n_W} \right\rrbracket = \frac{\partial\phi^+}{\partial n_W} - \frac{\partial\phi^-}{\partial n_W} = 0.`,
		max_width = 100,
	)
	testing.expect(t, !strings.contains(jump, "llbracket"), jump)
	testing.expect(t, !strings.contains(jump, "rrbracket"), jump)
	testing.expect(t, strings.contains(jump, "╔") && strings.contains(jump, "╗"), jump)
	jlines := strings.split_lines(jump, context.temp_allocator)
	jw := visible_display_width(jlines[0])
	for line in jlines {
		testing.expect_value(t, visible_display_width(line), jw)
	}

	// \underbrace in display math (Green's identity wake terms)
	ub := ui_format_display_math(
		`G \underbrace{\left(\frac{\partial\phi^+}{\partial n_W} - \frac{\partial\phi^-}{\partial n_W}\right)}_{\llbracket \partial\phi/\partial n_W \rrbracket} - \underbrace{(\phi^+ - \phi^-)}_{\Delta\phi_W = \llbracket \phi \rrbracket}`,
		max_width = 160,
	)
	testing.expect(t, !strings.contains(ub, "underbrace"), ub)
	testing.expect(t, !strings.contains(ub, "llbracket"), ub)
	testing.expect(t, !strings.contains(ub, "rrbracket"), ub)
	testing.expect(t, strings.contains(ub, "⟦"), ub)
	testing.expect(t, strings.contains(ub, "⟧"), ub)
	testing.expect(t, strings.contains(ub, "┬"), ub)
	ub_lines := strings.split_lines(ub, context.temp_allocator)
	ub_w := visible_display_width(ub_lines[0])
	for line in ub_lines {
		testing.expect_value(t, visible_display_width(line), ub_w)
	}

	// \overbrace, \overset, \underset in display math
	ov := ui_format_display_math(`\overbrace{a + b}^{n} \overset{!}{=} \underset{x \to 0}{f(x)}`, max_width = 100)
	testing.expect(t, !strings.contains(ov, "overbrace"), ov)
	testing.expect(t, !strings.contains(ov, "overset"), ov)
	testing.expect(t, !strings.contains(ov, "underset"), ov)
	testing.expect(t, strings.contains(ov, "┴"), ov)
	ov_lines := strings.split_lines(ov, context.temp_allocator)
	ov_w := visible_display_width(ov_lines[0])
	for line in ov_lines {
		testing.expect_value(t, visible_display_width(line), ov_w)
	}

	// Escaped underscore inside \text{...}
	tx := ui_format_display_math(`\sigma_B = \frac{\partial\phi}{\partial n_B} \quad \text{(known from @eq:neuman\_bc)}`, max_width = 120)
	testing.expect(t, strings.contains(tx, "@eq:neuman_bc"), tx)
	testing.expect(t, !strings.contains(tx, `\_`), tx)

	// Unknown multi-char delimiter still keeps uniform framed box width
	unk := ui_format_display_math(`\left\foo \frac{a}{b} \right\bar`, max_width = 80)
	unk_lines := strings.split_lines(unk, context.temp_allocator)
	unk_w := visible_display_width(unk_lines[0])
	for line in unk_lines {
		testing.expect_value(t, visible_display_width(line), unk_w)
	}
}
