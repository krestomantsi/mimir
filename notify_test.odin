package mimir

import "core:testing"
import "core:time"

@(test)
test_term_env_detection :: proc(t: ^testing.T) {
	none := term_env_from_values("", "", "", "", "", "")
	testing.expect(t, !none.in_zellij)
	testing.expect(t, !none.in_herdr_app)
	testing.expect(t, !none.in_herdr_tui)
	testing.expect(t, !term_env_has_host(none))
	testing.expect_value(t, term_env_describe(none, context.temp_allocator), "none")

	z := term_env_from_values("0", "mimir", "2", "", "", "")
	testing.expect(t, z.in_zellij)
	testing.expect(t, !z.in_herdr_app)
	testing.expect(t, !z.in_herdr_tui)
	testing.expect(t, term_env_has_host(z))
	testing.expect_value(t, term_env_describe(z, context.temp_allocator), "zellij")

	ha := term_env_from_values("", "", "", "t7", "", "")
	testing.expect(t, !ha.in_zellij)
	testing.expect(t, ha.in_herdr_app)
	testing.expect(t, !ha.in_herdr_tui)
	testing.expect_value(t, term_env_describe(ha, context.temp_allocator), "herdr-app")

	ht := term_env_from_values("", "", "", "", "1", "w1:p1")
	testing.expect(t, !ht.in_zellij)
	testing.expect(t, !ht.in_herdr_app)
	testing.expect(t, ht.in_herdr_tui)
	testing.expect_value(t, term_env_describe(ht, context.temp_allocator), "herdr")

	// Nested: Zellij inside herdr-app
	nested := term_env_from_values("0", "dev", "", "t12", "", "")
	testing.expect(t, nested.in_zellij && nested.in_herdr_app && !nested.in_herdr_tui)
	testing.expect_value(t, term_env_describe(nested, context.temp_allocator), "zellij, herdr-app")
}

@(test)
test_notify_mode_and_formatting :: proc(t: ^testing.T) {
	m, ok := parse_notify_mode("auto")
	testing.expect(t, ok && m == .Auto)
	testing.expect_value(t, notify_mode_name(m), "auto")

	m, ok = parse_notify_mode("ON")
	testing.expect(t, ok && m == .On)
	testing.expect_value(t, notify_mode_name(m), "on")

	m, ok = parse_notify_mode("off")
	testing.expect(t, ok && m == .Off)
	testing.expect_value(t, notify_mode_name(m), "off")

	_, bad := parse_notify_mode("invalid")
	testing.expect(t, !bad)

	testing.expect_value(t, format_osc_7501(.Working, context.temp_allocator), "\x1b]7501;state=working\x1b\\")
	testing.expect_value(t, format_osc_7501(.Done, context.temp_allocator), "\x1b]7501;state=done\x1b\\")
	testing.expect_value(t, format_osc_7501(.Idle, context.temp_allocator), "\x1b]7501;state=idle\x1b\\")
	testing.expect_value(t, format_osc_7501(.Error, context.temp_allocator), "\x1b]7501;state=error\x1b\\")

	testing.expect_value(
		t,
		format_osc_9("mimir: done\nnow\x07!", context.temp_allocator),
		"\x1b]9;mimir: done now!\x1b\\",
	)

	testing.expect_value(
		t,
		format_notify_summary(true, false, 4 * time.Second, context.temp_allocator),
		"Response ready (4.0s)",
	)
	testing.expect_value(
		t,
		format_notify_summary(false, false, 500 * time.Millisecond, context.temp_allocator),
		"Response failed",
	)
	testing.expect_value(
		t,
		format_notify_summary(false, true, 2 * time.Second, context.temp_allocator),
		"Cancelled (2.0s)",
	)

	// notify_should_emit guardrails
	app: App
	app.ui.is_tty = true
	app.notify_mode = .Auto
	testing.expect(t, !notify_should_emit(&app))

	app.ui.term_env.in_zellij = true
	testing.expect(t, notify_should_emit(&app))

	app.notify_mode = .Off
	testing.expect(t, !notify_should_emit(&app))

	app.notify_mode = .On
	app.ui.term_env = {}
	testing.expect(t, notify_should_emit(&app))

	// Sub-agents must never emit notifications
	parent: App
	app.parent_app = &parent
	testing.expect(t, !notify_should_emit(&app))
}

@(test)
test_sudo_notify_summary :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		format_sudo_notify_summary("apt-get update", context.temp_allocator),
		"Sudo approval needed: apt-get update",
	)
	testing.expect_value(
		t,
		format_sudo_notify_summary("  echo\n\thello\t  world \x07 ", context.temp_allocator),
		"Sudo approval needed: echo hello world",
	)
	testing.expect_value(
		t,
		format_sudo_notify_summary("   ", context.temp_allocator),
		"Sudo approval needed",
	)
	long_cmd := "systemctl restart very-long-service-name-alpha very-long-service-name-beta very-long-service-name-gamma"
	summary := format_sudo_notify_summary(long_cmd, context.temp_allocator)
	testing.expect(t, len(summary) <= len("Sudo approval needed: ") + SUDO_NOTIFY_CMD_MAX_LEN)
	testing.expect_value(
		t,
		summary,
		"Sudo approval needed: systemctl restart very-long-service-name-alpha very-long-service-name-beta ve...",
	)
}
