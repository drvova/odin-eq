package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import rl "vendor:raylib"

import "audio"
import "remote"

// A page for phones on the same network. The code on the screen holds its address and a key,
// without which EQ neither tells nor does anything. Everything runs on the main loop: the
// sockets never block, and Windows announces them to the window as it does for OSC.

Phone :: struct {
	on:     bool,
	secure: bool, // over HTTPS, for browsers that refuse anything else
	key:    string, // owned; "" until first turned on
}

PHONE_KEY :: "OdinEQ.Phone" // of the certificate, in the key store of Windows

@(private="file") PHONE_PORT :: 9001
@(private="file") PAGE := #load("assets/remote.html", string)

@(private="file")
Visitor :: struct {
	socket: net.TCP_Socket,
	until:  f64, // when to give up on it
	raw:    [8192]byte, // as received
	unread: int, // bytes of `raw` whose record is not complete yet
	data:   [dynamic]byte, // the request
	tls:    Maybe(remote.Tls), // nil without HTTPS
}

@(private="file")
phone: struct {
	socket:     net.TCP_Socket, // 0 when closed
	tried:      bool, // since it was turned on
	visitors:   [dynamic]^Visitor,
	address:    string, // owned; "" without a network
	server:     remote.Tls_Server,
	certified:  string, // owned; the address that `server` was opened or tried for
	next_check: f64,
	library_until: f64, // read the preset folder again after this
	seen_until: f64, // a phone with the right key asked recently
}

phone_update :: proc() {
	if !app.phone.on { phone_close(); return }
	if app.phone.key == "" { new_key() }
	if !phone.tried { phone_open() }
	if phone.socket == 0 { return }
	if (app.dialog == .Phone || (app.phone.secure && phone.address == "")) && rl.GetTime() > phone.next_check {
		phone.next_check = rl.GetTime() + 3
		find_address()
	}
	if app.phone.secure && phone.address != "" && phone.address != phone.certified { certify() }
	LIMIT :: 24 // browsers open some connections in advance
	for len(phone.visitors) < LIMIT {
		client, _, err := net.accept_tcp(phone.socket)
		if err != nil { break }
		notify(client, FD_READ | FD_CLOSE)
		visitor := new(Visitor)
		visitor.socket, visitor.until = client, rl.GetTime() + 5
		append(&phone.visitors, visitor)
	}
	if rl.IsMouseButtonDown(.LEFT) { return } // after the drag, as with hot keys
	#reverse for visitor, i in phone.visitors {
		if serve(visitor) && rl.GetTime() < visitor.until { continue }
		forget(visitor)
		unordered_remove(&phone.visitors, i)
	}
}

phone_close :: proc() {
	for visitor in phone.visitors { forget(visitor) }
	clear(&phone.visitors)
	if phone.socket != 0 { net.close(phone.socket) }
	phone.socket, phone.tried, phone.seen_until = 0, false, 0
	remote.tls_close(&phone.server)
	set_string(&phone.certified, "")
}

@(private="file")
forget :: proc(v: ^Visitor) {
	if tls, ok := &v.tls.?; ok { remote.tls_free(tls) }
	net.close(v.socket)
	delete(v.data)
	free(v)
}

// Opens the certificate for the present address. It is kept in a file, because a phone that has
// accepted one asks again about every other.
@(private="file")
certify :: proc() {
	for visitor in phone.visitors { forget(visitor) }
	clear(&phone.visitors)
	remote.tls_close(&phone.server)
	set_string(&phone.certified, phone.address)
	address, is_ip4 := net.parse_ip4_address(phone.address)
	path, found := session_path("phone.cer")
	if is_ip4 && found {
		if der, err := os.read_entire_file(path, context.temp_allocator); err == nil && remote.certificate_fits(der, address) {
			if server, ok := remote.tls_open(der, PHONE_KEY); ok { phone.server = server; return }
		}
		if der, made := remote.certificate_make(PHONE_KEY, address, context.temp_allocator); made {
			if server, ok := remote.tls_open(der, PHONE_KEY); ok {
				phone.server = server
				if !replace_file(path, der) { warn("The certificate for phones could not be saved. They will ask about it again.") }
				return
			}
		}
	}
	warn("HTTPS for phones could not be started.")
}

@(private="file") FD_READ   :: 1
@(private="file") FD_ACCEPT :: 8
@(private="file") FD_CLOSE  :: 32

@(private="file")
notify :: proc(socket: net.TCP_Socket, events: i32) -> bool {
	return WSAAsyncSelect(win.SOCKET(socket), win.HWND(rl.GetWindowHandle()), NETWORK_MESSAGE, events) == 0
}

@(private="file")
phone_open :: proc() {
	phone.tried, phone.next_check = true, 0
	socket, err := net.listen_tcp({net.IP4_Any, PHONE_PORT}, 32)
	if err != nil { warn("The phone remote could not start. Another app uses port %d.", PHONE_PORT); return }
	if !notify(socket, FD_ACCEPT) { net.close(socket); warn("The phone remote could not start."); return }
	phone.socket = socket
}

// 80 bits, without letters that look alike.
@(private="file")
new_key :: proc() {
	letters := "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	random: [16]byte
	crypto.rand_bytes(random[:])
	for &b in random { b = letters[b % 32] }
	set_string(&app.phone.key, string(random[:]))
	phone.seen_until = 0
}

// The address of this PC on the network that leads out. Connecting a UDP socket sends
// nothing; Windows only chooses the way.
@(private="file")
find_address :: proc() {
	set_string(&phone.address, "")
	socket, err := net.make_unbound_udp_socket(.IP4)
	if err != nil { return }
	defer net.close(socket)
	anywhere := win.sockaddr_in{sin_family = u16(win.AF_INET), sin_port = 53, sin_addr = transmute(win.in_addr)net.IP4_Address{192, 0, 2, 1}}
	if win.connect(win.SOCKET(socket), (^win.SOCKADDR_STORAGE_LH)(&anywhere), size_of(anywhere)) != 0 { return }
	own, bound := net.bound_endpoint(socket)
	if bound != nil { return }
	set_string(&phone.address, net.address_to_string(own.address, context.temp_allocator))
}

// False once the visitor is done with.
@(private="file")
serve :: proc(v: ^Visitor) -> (waiting: bool) {
	LONGEST :: 4096 // request
	size, err := net.recv_tcp(v.socket, v.raw[v.unread:])
	if err == .Would_Block { return true }
	if err != nil || size == 0 { return false }
	arrived := v.raw[:v.unread + size]
	if v.tls == nil && len(v.data) == 0 && arrived[0] == remote.TLS_HELLO {
		if !app.phone.secure || phone.server.certificate == nil {
			refusal := remote.TLS_REFUSAL
			net.send_tcp(v.socket, refusal[:])
			return false
		}
		v.tls = remote.Tls{}
	}
	if tls, ok := &v.tls.?; ok {
		reply := make([dynamic]byte, context.temp_allocator)
		v.unread, ok = remote.tls_receive(&phone.server, tls, arrived, &v.data, &reply)
		if len(reply) > 0 { net.send_tcp(v.socket, reply[:]) }
		if !ok || v.unread == len(v.raw) { return false }
	} else {
		append(&v.data, ..arrived)
	}
	request, status := remote.http_parse(v.data[:])
	switch status {
	case .Incomplete: return len(v.data) < LONGEST
	case .Bad:        answer(v, "400 Bad Request", "text/plain", ""); return false
	case .Ok:
	}
	if request.method == "GET" {
		switch request.path {
		case "/":             answer(v, "200 OK", "text/html; charset=utf-8", PAGE); return false
		case "/medium.ttf":   answer(v, "200 OK", "font/ttf", string(FONT_MEDIUM)); return false
		case "/semibold.ttf": answer(v, "200 OK", "font/ttf", string(FONT_SEMIBOLD)); return false
		}
	}
	asks, acts := request.method == "GET" && request.path == "/state", request.method == "POST" && request.path == "/do"
	switch {
	case !asks && !acts: answer(v, "404 Not Found", "text/plain", ""); return false
	case !remote.key_matches(request.key, app.phone.key): answer(v, "403 Forbidden", "text/plain", ""); return false
	}
	phone.seen_until = rl.GetTime() + 5
	if acts && phone_act(request.query) { compile() } // see hot_keys_update
	answer(v, "200 OK", "application/json", phone_state())
	return false
}

@(private="file")
answer :: proc(v: ^Visitor, status, type, body: string) {
	// The page may load nothing from elsewhere, and no other site may show or read it.
	head := fmt.tprintf("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n" +
		"Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'\r\n\r\n", status, type, len(body))
	message := transmute([]byte)strings.concatenate({head, body}, context.temp_allocator)
	if tls, ok := &v.tls.?; ok {
		sealed := make([dynamic]byte, context.temp_allocator)
		if !remote.tls_seal(tls, message, &sealed) { return }
		message = sealed[:]
	}
	net.send_tcp(v.socket, message) // fits the buffer of a new socket
}

@(private="file")
phone_act :: proc(query: string) -> bool {
	if listen, ok := remote.query_number(query, "listen"); ok {
		if listen < 0 || listen >= len(audio.Listen) { return false }
		app.monitor.listen = audio.Listen(int(listen))
		return true
	}
	if minutes, ok := remote.query_number(query, "sleep"); ok {
		sleep_set(clamp(minutes, 0, 180))
		return true
	}
	if encoded, ok := remote.query_value(query, "preset"); ok {
		wanted := net.percent_decode(encoded, context.temp_allocator) or_return
		at := slice.linear_search(app.library[:], wanted) or_return // never a path from outside
		library_open(app.library[at])
		return true
	}
	name := remote.query_value(query, "action") or_return
	action := action_named(name) or_return
	if action == .Volume {
		app.volume_db = clamp(remote.query_number(query, "db") or_return, -80, 0)
	} else if on, ok := remote.query_number(query, "on"); ok {
		perform(action, on > 0.5)
	} else {
		perform(action)
	}
	return true
}

// As many as surely fit the buffer of a new socket, see `answer`.
@(private="file")
phone_presets :: proc() -> []string {
	left := 16384 // bytes of names
	for name, i in app.library {
		left -= len(name) + 3
		if left < 0 { return app.library[:i] }
	}
	return app.library[:]
}

@(private="file")
phone_state :: proc() -> string {
	known :: proc(v: f64) -> Maybe(f64) { return v if v > audio.NO_LOUDNESS else nil } // JSON has no infinity
	State :: struct {
		volume, level:                  f64,
		keys:                           [3]f64,
		mute, dim, night, bypass, compare, running: bool,
		listen, output, sleep:          int, // `sleep` in minutes, 0 when off
		light:                          bool,
		preset:                         string,
		presets, outputs:               []string,
		short, integrated, range, peak: Maybe(f64),
	}
	if rl.GetTime() > phone.library_until { library_refresh(); phone.library_until = rl.GetTime() + 5 }
	now := audio.engine_loudness(app.engine)
	data, err := json.marshal(State{
		volume = app.volume_db, level = f64(app.meter_out), keys = app.volume_keys,
		mute = app.monitor.mute, dim = app.monitor.dim, night = app.monitor.night, bypass = app.bypass, running = audio_wanted(),
		compare = app.compare.enabled && app.compare.listen_b,
		listen = int(app.monitor.listen), output = app.slot, sleep = sleep_minutes(), light = app.light, outputs = output_labels(),
		preset = app.presets[app.preset].name, presets = phone_presets(),
		short = known(now.short), integrated = known(now.integrated), range = known(now.range), peak = known(now.peak),
	}, allocator = context.temp_allocator)
	return string(data) if err == nil else "{}"
}

draw_phone_dialog :: proc(w, h: f32) {
	CODE :: 200
	r := dialog_frame("Phone remote", w, h, 520, 41 + 96 + CODE + 24 + 60)
	x, y := r.x + 20, r.y + 53
	explain({x, y, r.width - 40, 30}, "Serves a page with the volume, outputs and switches to phones on your network")
	toggle({"phone-on", 0}, {x, y, r.width - 40, 30}, &app.phone.on, "Allow phones on this network")
	y += 38
	explain({x, y, r.width - 40, 30}, "For iPhones on which Safari opens only HTTPS pages. It also encrypts the connection")
	if toggle({"phone-secure", 0}, {x, y, r.width - 40, 30}, &app.phone.secure, "Use HTTPS, if Safari does not open the page") { phone_close() }
	y += 46
	code := rl.Rectangle{snap(x), snap(y), CODE, CODE}
	left, width := x + CODE + 22, r.width - CODE - 62
	message := "Turn it on to get a code for your phone."
	if app.phone.on && phone.tried {
		switch {
		case phone.socket == 0:   message = "Another app uses its port. Close that app, then turn this off and on."
		case phone.address == "": message = "This PC is not connected to a network."
		case app.phone.secure && phone.server.certificate == nil: message = "HTTPS could not be started. Turn it off and on again."
		case:                     message = ""
		}
	}
	if message != "" {
		sunken(code, 10)
		text_wrapped({left, y, width, 22}, message, theme.muted)
	} else {
		url := fmt.tprintf("%s://%s:%d/#%s", "https" if app.phone.secure else "http", phone.address, PHONE_PORT, app.phone.key)
		draw_code(code, url)
		text_wrapped({left, y, width, 22}, "Scan this with the camera of a phone on the same network.")
		hint := "If Windows asks, allow EQ on private networks. Anyone with this code can control EQ."
		if app.phone.secure { hint = "Safari warns once, as EQ made the certificate itself. Tap Show Details, then visit this website." }
		text_wrapped({left, y + 54, width, 19}, hint, theme.muted, .Small)
		seen := rl.GetTime() < phone.seen_until
		lamp({left + 5, y + 143}, theme.good if seen else theme.faint, seen)
		text({left + 18, y + 132, width - 18, 22}, "A phone is connected" if seen else "No phone is connected", theme.text if seen else theme.muted, .Small)
		area := rl.Rectangle{left, y + CODE - 34, 110, 34}
		explain(area, "Makes a new code. Phones with the old one can no longer control EQ")
		if button({"phone-key", 0}, area, "New code") { new_key() }
	}
	if primary_button({"phone-close", 0}, {r.x + r.width - 140, r.y + r.height - 52, 120, 36}, "Done") { app.dialog = .None }
}

// Dark on white in every theme, because many readers know nothing else.
@(private="file")
draw_code :: proc(r: rl.Rectangle, content: string) {
	BORDER :: 4
	dark, ok := remote.qr_encode(content)
	if !ok { return }
	rounded(r, rl.WHITE, 8)
	size := f32(int(r.width * ui.font_scale) / (remote.QR_SIZE + 2 * BORDER)) / ui.font_scale // whole screen pixels
	start := snap((r.width - size * remote.QR_SIZE) / 2)
	for row, y in dark {
		for on, x in row { if on { rl.DrawRectangleRec({r.x + start + f32(x) * size, r.y + start + f32(y) * size, size, size}, rl.BLACK) } }
	}
}
