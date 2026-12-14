package mimir

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:time"
import curl "vendor:curl"

HTTP_Response :: struct {
	status:           i64,
	body:             string,
	curl_code:        curl.code,
	retry_after_secs: f64,  // Longest positive server retry hint in seconds (0 if absent/unparseable)
	has_retry_after:  bool, // True when server explicitly sent a Retry-After / reset header
	should_retry_set: bool, // True when server sent x-should-retry: true|false
	should_retry:     bool,
	zero_rate_limit:  bool, // True when any x-ratelimit-limit-* header equals "0"
}

HTTP_Stream_Proc :: #type proc(chunk: []byte, userdata: rawptr) -> bool
HTTP_Progress_Proc :: #type proc(userdata: rawptr) -> bool

@(private = "file")
Write_State :: struct {
	ctx:              runtime.Context,
	buf:              [dynamic]byte,
	on_chunk:         HTTP_Stream_Proc,
	on_progress:      HTTP_Progress_Proc,
	userdata:         rawptr,
	retry_after_secs: f64,
	has_retry_after:  bool,
	should_retry_set: bool,
	should_retry:     bool,
	zero_rate_limit:  bool,
}

@(private = "file")
parse_positive_decimal :: proc(val: string) -> (num: f64, ok: bool) {
	if len(val) == 0 {
		return 0, false
	}
	n: f64 = 0
	frac: f64 = 0
	frac_div: f64 = 1
	in_frac := false
	has_digit := false
	for i := 0; i < len(val); i += 1 {
		ch := val[i]
		if ch >= '0' && ch <= '9' {
			has_digit = true
			if in_frac {
				frac_div *= 10
				frac += f64(ch - '0') / frac_div
			} else {
				n = n * 10 + f64(ch - '0')
			}
		} else if ch == '.' && !in_frac {
			in_frac = true
		} else {
			return 0, false
		}
	}
	if !has_digit {
		return 0, false
	}
	return n + frac, true
}

@(private = "file")
parse_ascii_uint :: proc(s: string) -> (val: i64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	out: i64 = 0
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		out = out * 10 + i64(ch - '0')
	}
	return out, true
}

// Parse RFC 9110 IMF-fixdate (e.g. "Mon, 20 Apr 2026 12:34:56 GMT") to UTC Unix seconds.
@(private = "file")
parse_http_date_unix :: proc(s: string) -> (unix_secs: i64, ok: bool) {
	trimmed := strings.trim_space(s)
	comma := strings.index_byte(trimmed, ',')
	if comma < 0 || comma + 1 >= len(trimmed) {
		return 0, false
	}
	rest := strings.trim_space(trimmed[comma + 1:])
	// Expect: DD Mon YYYY HH:MM:SS GMT
	fields: [6]string
	n := 0
	i := 0
	for i < len(rest) && n < len(fields) {
		for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t') {
			i += 1
		}
		if i >= len(rest) {
			break
		}
		start := i
		for i < len(rest) && rest[i] != ' ' && rest[i] != '\t' {
			i += 1
		}
		fields[n] = rest[start:i]
		n += 1
	}
	if n < 5 {
		return 0, false
	}
	if !strings.equal_fold(fields[4], "GMT") && !strings.equal_fold(fields[4], "UTC") {
		return 0, false
	}

	day, dok := parse_ascii_uint(fields[0])
	year, yok := parse_ascii_uint(fields[2])
	if !dok || !yok || day < 1 || day > 31 || year < 1970 || year > 2999 {
		return 0, false
	}

	month: i64 = 0
	switch {
	case strings.equal_fold(fields[1], "Jan"): month = 1
	case strings.equal_fold(fields[1], "Feb"): month = 2
	case strings.equal_fold(fields[1], "Mar"): month = 3
	case strings.equal_fold(fields[1], "Apr"): month = 4
	case strings.equal_fold(fields[1], "May"): month = 5
	case strings.equal_fold(fields[1], "Jun"): month = 6
	case strings.equal_fold(fields[1], "Jul"): month = 7
	case strings.equal_fold(fields[1], "Aug"): month = 8
	case strings.equal_fold(fields[1], "Sep"): month = 9
	case strings.equal_fold(fields[1], "Oct"): month = 10
	case strings.equal_fold(fields[1], "Nov"): month = 11
	case strings.equal_fold(fields[1], "Dec"): month = 12
	case:
		return 0, false
	}

	// HH:MM:SS
	hms := fields[3]
	if len(hms) != 8 || hms[2] != ':' || hms[5] != ':' {
		return 0, false
	}
	hour, hok := parse_ascii_uint(hms[0:2])
	minute, mok := parse_ascii_uint(hms[3:5])
	sec, sok := parse_ascii_uint(hms[6:8])
	if !hok || !mok || !sok || hour > 23 || minute > 59 || sec > 60 {
		return 0, false
	}

	// Howard Hinnant's civil-to-days since 1970-01-01 (Gregorian UTC).
	y := year - (1 if month <= 2 else 0)
	era := y / 400
	yoe := y - era * 400
	m_adj := month + (9 if month <= 2 else -3)
	doy := (153 * m_adj + 2) / 5 + day - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := era * 146097 + doe - 719468
	return days * 86400 + hour * 3600 + minute * 60 + sec, true
}

@(private = "file")
has_prefix_fold :: proc(s, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	return strings.equal_fold(s[:len(prefix)], prefix)
}

@(private = "file")
record_retry_hint :: proc(resp: ^HTTP_Response, secs: f64) {
	if secs > 0 {
		resp.has_retry_after = true
		if secs > resp.retry_after_secs {
			resp.retry_after_secs = secs
		}
	}
}

// Parse retry/rate-limit control headers into `resp` without heap allocations.
// Recognizes: Retry-After (seconds or HTTP-date), retry-after-ms,
// x-ratelimit-reset, x-ratelimit-reset-ms, x-ratelimit-reset-after,
// x-should-retry, and x-ratelimit-limit-* == 0.
parse_response_header :: proc(resp: ^HTTP_Response, line: string, now_unix_secs: f64 = 0) {
	trimmed := strings.trim_space(line)
	colon := strings.index_byte(trimmed, ':')
	if colon <= 0 {
		return
	}
	name := strings.trim_space(trimmed[:colon])
	val := strings.trim_space(trimmed[colon + 1:])
	if len(val) == 0 {
		return
	}

	now_secs := now_unix_secs
	if now_secs <= 0 {
		now_secs = f64(time.to_unix_nanoseconds(time.now())) / 1e9
	}

	switch {
	case strings.equal_fold(name, "Retry-After"):
		if secs, ok := parse_positive_decimal(val); ok {
			record_retry_hint(resp, secs)
		} else if target_unix, dok := parse_http_date_unix(val); dok {
			delta := f64(target_unix) - now_secs
			if delta > 0 {
				record_retry_hint(resp, delta)
			}
		}

	case strings.equal_fold(name, "retry-after-ms"):
		if ms, ok := parse_positive_decimal(val); ok && ms > 0 {
			record_retry_hint(resp, ms / 1000.0)
		}

	case strings.equal_fold(name, "x-ratelimit-reset-ms"):
		if num, ok := parse_positive_decimal(val); ok && num > 0 {
			// > 1e12 -> epoch ms; > 1e9 -> epoch s; otherwise delta ms.
			if num > 1e12 {
				delta := (num / 1000.0) - now_secs
				if delta > 0 {
					record_retry_hint(resp, delta)
				}
			} else if num > 1e9 {
				delta := num - now_secs
				if delta > 0 {
					record_retry_hint(resp, delta)
				}
			} else {
				record_retry_hint(resp, num / 1000.0)
			}
		}

	case strings.equal_fold(name, "x-ratelimit-reset"):
		if num, ok := parse_positive_decimal(val); ok && num > 0 {
			if num > 1e12 {
				delta := (num / 1000.0) - now_secs
				if delta > 0 {
					record_retry_hint(resp, delta)
				}
			} else if num > 1e9 {
				delta := num - now_secs
				if delta > 0 {
					record_retry_hint(resp, delta)
				}
			} else {
				record_retry_hint(resp, num)
			}
		}

	case strings.equal_fold(name, "x-ratelimit-reset-after"):
		if secs, ok := parse_positive_decimal(val); ok && secs > 0 {
			record_retry_hint(resp, secs)
		}

	case strings.equal_fold(name, "x-should-retry"):
		if strings.equal_fold(val, "true") {
			resp.should_retry_set = true
			resp.should_retry = true
		} else if strings.equal_fold(val, "false") {
			resp.should_retry_set = true
			resp.should_retry = false
		}

	case has_prefix_fold(name, "x-ratelimit-limit-"):
		if val == "0" {
			resp.zero_rate_limit = true
		}
	}
}

@(private = "file")
curl_header_cb :: proc "c" (ptr: [^]byte, size, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 {
		return 0
	}
	state := (^Write_State)(userdata)
	context = state.ctx
	line := string(ptr[:int(total)])
	tmp: HTTP_Response = {
		retry_after_secs = state.retry_after_secs,
		has_retry_after  = state.has_retry_after,
		should_retry_set = state.should_retry_set,
		should_retry     = state.should_retry,
		zero_rate_limit  = state.zero_rate_limit,
	}
	parse_response_header(&tmp, line)
	state.retry_after_secs = tmp.retry_after_secs
	state.has_retry_after = tmp.has_retry_after
	state.should_retry_set = tmp.should_retry_set
	state.should_retry = tmp.should_retry
	state.zero_rate_limit = tmp.zero_rate_limit
	return total
}

@(private = "file")
curl_write_cb :: proc "c" (ptr: [^]byte, size, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 {
		return 0
	}
	state := (^Write_State)(userdata)
	context = state.ctx

	chunk := ptr[:int(total)]
	if state.on_chunk != nil {
		return total if state.on_chunk(chunk, state.userdata) else 0
	}
	append(&state.buf, ..chunk)
	return total
}

@(private = "file")
curl_xferinfo_cb :: proc "c" (userdata: rawptr, _, _, _, _: curl.off_t) -> c.int {
	state := (^Write_State)(userdata)
	context = state.ctx
	if state.on_progress != nil && !state.on_progress(state.userdata) {
		return 1
	}
	return 0
}

// Classify libcurl transport errors that are transient and safe to retry on a fresh socket.
// Fatal local/config/TLS-verification errors (e.g. bad cert, malformed URL) fail fast.
is_retryable_curl_code :: proc(code: curl.code) -> bool {
	#partial switch code {
	case .E_COULDNT_RESOLVE_PROXY,
	     .E_COULDNT_RESOLVE_HOST,
	     .E_COULDNT_CONNECT,
	     .E_OPERATION_TIMEDOUT,
	     .E_GOT_NOTHING,
	     .E_SEND_ERROR,
	     .E_RECV_ERROR,
	     .E_PARTIAL_FILE,
	     .E_HTTP2,
	     .E_HTTP2_STREAM,
	     .E_SSL_CONNECT_ERROR,
	     .E_AGAIN:
		return true
	}
	return false
}

@(private = "file")
extract_url_host :: proc(url: string) -> string {
	s := url
	if idx := strings.index(s, "://"); idx >= 0 {
		s = s[idx + 3:]
	}
	if slash := strings.index_byte(s, '/'); slash >= 0 {
		s = s[:slash]
	}
	if q := strings.index_byte(s, '?'); q >= 0 {
		s = s[:q]
	}
	return s if len(s) > 0 else "the API host"
}

format_curl_error :: proc(code: curl.code, url: string, allocator := context.allocator) -> string {
	host := extract_url_host(url)
	detail := curl.easy_strerror(code)
	#partial switch code {
	case .E_COULDNT_RESOLVE_HOST, .E_COULDNT_RESOLVE_PROXY:
		return fmt.aprintf("couldn't reach %s (%v: %s) — check your network or DNS", host, code, detail, allocator = allocator)
	case .E_COULDNT_CONNECT:
		return fmt.aprintf("couldn't connect to %s (%v: %s)", host, code, detail, allocator = allocator)
	case .E_PEER_FAILED_VERIFICATION:
		return fmt.aprintf("TLS certificate verification failed for %s (%v: %s)", host, code, detail, allocator = allocator)
	case .E_OPERATION_TIMEDOUT:
		return fmt.aprintf("connection to %s timed out (%v: %s)", host, code, detail, allocator = allocator)
	case .E_HTTP2, .E_HTTP2_STREAM, .E_RECV_ERROR, .E_SEND_ERROR, .E_PARTIAL_FILE, .E_GOT_NOTHING:
		return fmt.aprintf("connection dropped by %s (%v: %s)", host, code, detail, allocator = allocator)
	}
	return fmt.aprintf("curl error (%v): %s", code, detail, allocator = allocator)
}

http_global_init :: proc() -> bool {
	return curl.global_init(curl.GLOBAL_DEFAULT) == .E_OK
}

http_global_cleanup :: proc() {
	curl.global_cleanup()
}

http_request :: proc(
	method: string,
	url: string,
	headers: []string,
	body: string = "",
	on_chunk: HTTP_Stream_Proc = nil,
	on_progress: HTTP_Progress_Proc = nil,
	userdata: rawptr = nil,
	timeout_secs: c.long = 60,
	reuse_handle: ^curl.CURL = nil,
	fresh_connect: bool = false,
	forbid_reuse: bool = false,
	allocator := context.allocator,
) -> (resp: HTTP_Response, err_msg: string) {
	handle := reuse_handle
	owned := handle == nil
	if owned {
		handle = curl.easy_init()
		if handle == nil {
			return {}, "curl_easy_init failed"
		}
	} else {
		curl.easy_reset(handle)
	}
	defer if owned {
		curl.easy_cleanup(handle)
	}

	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .TIMEOUT, timeout_secs if timeout_secs > 0 else c.long(0))
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(15))
	// Enable OS-level TCP keepalive probes so half-open dead sockets are detected quickly.
	curl.easy_setopt(handle, .TCP_KEEPALIVE, c.long(1))
	curl.easy_setopt(handle, .TCP_KEEPIDLE, c.long(30))
	curl.easy_setopt(handle, .TCP_KEEPINTVL, c.long(15))
	curl.easy_setopt(handle, .TCP_KEEPCNT, c.long(4))
	if fresh_connect {
		curl.easy_setopt(handle, .FRESH_CONNECT, c.long(1))
	}
	if forbid_reuse {
		curl.easy_setopt(handle, .FORBID_REUSE, c.long(1))
	}

	if method != "GET" {
		curl.easy_setopt(handle, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
	}
	if len(body) > 0 {
		curl.easy_setopt(handle, .POSTFIELDS, raw_data(body))
		curl.easy_setopt(handle, .POSTFIELDSIZE_LARGE, curl.off_t(len(body)))
	}

	slist: ^curl.slist
	for h in headers {
		slist = curl.slist_append(slist, strings.clone_to_cstring(h, context.temp_allocator))
	}
	defer if slist != nil {
		curl.slist_free_all(slist)
	}
	if slist != nil {
		curl.easy_setopt(handle, .HTTPHEADER, slist)
	}

	state := Write_State {
		ctx         = context,
		on_chunk    = on_chunk,
		on_progress = on_progress,
		userdata    = userdata,
	}
	if on_chunk == nil {
		state.buf = make([dynamic]byte, 0, 4096, allocator)
	}
	curl.easy_setopt(handle, .WRITEFUNCTION, curl_write_cb)
	curl.easy_setopt(handle, .WRITEDATA, &state)
	curl.easy_setopt(handle, .HEADERFUNCTION, curl_header_cb)
	curl.easy_setopt(handle, .HEADERDATA, &state)

	if on_progress != nil {
		curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
		curl.easy_setopt(handle, .XFERINFOFUNCTION, curl_xferinfo_cb)
		curl.easy_setopt(handle, .XFERINFODATA, &state)
	}

	code := curl.easy_perform(handle)
	status: c.long
	curl.easy_getinfo(handle, .RESPONSE_CODE, &status)
	resp.status = i64(status)
	resp.curl_code = code
	resp.retry_after_secs = state.retry_after_secs
	resp.has_retry_after = state.has_retry_after
	resp.should_retry_set = state.should_retry_set
	resp.should_retry = state.should_retry
	resp.zero_rate_limit = state.zero_rate_limit

	if code != .E_OK {
		if on_chunk == nil {
			delete(state.buf)
		}
		return resp, format_curl_error(code, url, allocator)
	}

	if on_chunk == nil {
		resp.body = string(state.buf[:])
	}
	return resp, ""
}
