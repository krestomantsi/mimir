package mimir

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import curl "vendor:curl"

HTTP_Response :: struct {
	status:            i64,
	body:              string,
	retry_after_secs:  f64, // Parsed Retry-After header in seconds (0 if absent/unparseable)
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
}

@(private = "file")
parse_retry_after_header :: proc(line: string) -> (secs: f64, ok: bool) {
	trimmed := strings.trim_space(line)
	colon := strings.index_byte(trimmed, ':')
	if colon <= 0 {
		return 0, false
	}
	name := strings.trim_space(trimmed[:colon])
	if !strings.equal_fold(name, "Retry-After") {
		return 0, false
	}
	val := strings.trim_space(trimmed[colon + 1:])
	if len(val) == 0 {
		return 0, false
	}
	// Parse positive decimal seconds (most LLM APIs return integer or float seconds).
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
curl_header_cb :: proc "c" (ptr: [^]byte, size, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := size * nmemb
	if total == 0 {
		return 0
	}
	state := (^Write_State)(userdata)
	context = state.ctx
	line := string(ptr[:int(total)])
	if secs, ok := parse_retry_after_header(line); ok {
		state.retry_after_secs = secs
	}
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
	curl.easy_setopt(handle, .TIMEOUT, timeout_secs)
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(15))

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
	resp.retry_after_secs = state.retry_after_secs

	if code != .E_OK {
		if on_chunk == nil {
			delete(state.buf)
		}
		return resp, fmt.aprintf("curl error (%v): %s", code, curl.easy_strerror(code), allocator = allocator)
	}

	if on_chunk == nil {
		resp.body = string(state.buf[:])
	}
	return resp, ""
}
