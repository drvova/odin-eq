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

// A page for phones on the same network. The code on the screen holds its address and a secret
// that pairs one phone, see remote/pair.odin; to others EQ neither tells nor does anything. Everything runs on the main loop: the
// sockets never block, and Windows announces them to the window as it does for OSC.

Phone :: struct {
	on:     bool,
	secure: bool, // over HTTPS, for browsers that refuse anything else
	paired: [dynamic]Paired,
}

Paired :: struct { // the strings are owned
	id, name:   string,
	key:        string, // in hexadecimal digits
	counted:    remote.Counted `json:"-"`,
	seen_until: f64 `json:"-"`, // it asked recently
}

PHONE_KEY :: "OdinEQ.Phone" // of the certificate, in the key store of Windows

@(private="file") PHONE_PORT :: 9001
@(private="file") MOST_PAIRED :: 4 // the list has room for these at the smallest window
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
	code:       string, // owned; pairs one phone, "" unless the dialog shows it
	session:    string, // owned; new whenever the port opens, so that no older request counts again
	news:       string, // owned; shown in the dialog
	news_until: f64,
}

phone_update :: proc() {
	if !app.phone.on { phone_close(); return }
	if app.dialog != .Phone { set_string(&phone.code, "") } else if phone.code == "" { new_code() }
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
	phone.socket, phone.tried = 0, false
	set_string(&phone.code, "")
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
	set_string(&phone.session, random_hex(8))
}

// 80 bits, without letters that look alike.
@(private="file")
new_code :: proc() {
	letters := "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	random: [16]byte
	crypto.rand_bytes(random[:])
	for &b in random { b = letters[b % 32] }
	set_string(&phone.code, string(random[:]))
}

@(private="file")
random_hex :: proc($BYTES: int) -> string {
	random: [BYTES]byte
	crypto.rand_bytes(random[:])
	return remote.to_hex(random[:])
}

@(private="file")
say :: proc(news: string) { set_string(&phone.news, news); phone.news_until = rl.GetTime() + 4 }

// The phone has shown that it knows the code, which is used up by this.
@(private="file")
pair :: proc(v: ^Visitor, id, query: string) {
	name := "Phone"
	if encoded, ok := remote.query_value(query, "name"); ok {
		given, decoded := net.percent_decode(encoded, context.temp_allocator)
		plain := decoded && len(given) > 0 && len(given) <= 20
		for ch in given { plain &&= ch == ' ' || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') }
		if plain { name = given }
	}
	at := -1
	for p, i in app.phone.paired { if p.id == id { at = i } }
	if at < 0 && len(app.phone.paired) == MOST_PAIRED { answer(v, "409 Conflict", "text/plain", ""); return }
	if at >= 0 { unpair(at) }
	first := name
	for number := 2; ; number += 1 {
		taken := false
		for p in app.phone.paired { taken ||= p.name == name }
		if !taken { break }
		name = fmt.tprintf("%s %d", first, number)
	}
	salt := random_hex(16)
	key := remote.pair_key(phone.code, id, salt)
	append(&app.phone.paired, Paired{id = strings.clone(id), name = strings.clone(name), key = remote.to_hex(key[:], context.allocator)})
	set_string(&phone.code, "")
	say(fmt.tprintf("%s is paired", name))
	proof := remote.sign(key[:], "EQ") // tells the phone that this is the EQ which showed the code
	answer(v, "200 OK", "application/json", fmt.tprintf(`{{"salt":"%s","proof":"%s"}}`, salt, remote.to_hex(proof[:])))
}

@(private="file")
unpair :: proc(i: int) {
	p := app.phone.paired[i]
	delete(p.id); delete(p.name); delete(p.key)
	ordered_remove(&app.phone.paired, i)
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
	pairs := request.method == "POST" && request.path == "/pair"
	if !asks && !acts && !pairs { answer(v, "404 Not Found", "text/plain", ""); return false }
	signature, signed := remote.signature_parse(request.key)
	if pairs {
		if signed && len(signature.id) == 32 && phone.code != "" && remote.signature_fits(signature, transmute([]byte)phone.code, request) {
			pair(v, signature.id, request.query)
		} else {
			answer(v, "403 Forbidden", "text/plain", "")
		}
		return false
	}
	asker: ^Paired
	if signed { for &p in app.phone.paired { if p.id == signature.id { asker = &p } } }
	key: remote.Pair_Key
	if asker == nil || !remote.from_hex(key[:], asker.key) || !remote.signature_fits(signature, key[:], request) {
		answer(v, "403 Forbidden", "text/plain", "")
		return false
	}
	if signature.session != phone.session || !remote.count_once(&asker.counted, signature.count) {
		answer(v, "401 Unauthorized", "application/json", fmt.tprintf(`{{"session":"%s","count":%d}}`, phone.session, remote.count_highest(asker.counted)))
		return false
	}
	asker.seen_until = rl.GetTime() + 5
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
	ROW  :: 34
	r := dialog_frame("Phone remote", w, h, 520, 41 + 96 + CODE + 60 + 60 + (42 + ROW * f32(len(app.phone.paired)) if len(app.phone.paired) > 0 else 0))
	x, y := r.x + 20, r.y + 53
	explain({x, y, r.width - 40, 30}, "Serves a page with the volume, outputs and switches to phones on your network")
	toggle({"phone-on", 0}, {x, y, r.width - 40, 30}, &app.phone.on, "Allow phones on this network")
	y += 38
	explain({x, y, r.width - 40, 30}, "For iPhones on which Safari opens only HTTPS pages. It also encrypts the connection")
	if toggle({"phone-secure", 0}, {x, y, r.width - 40, 30}, &app.phone.secure, "Use HTTPS, if Safari does not open the page") { phone_close() }
	y += 46
	code := rl.Rectangle{snap(x), snap(y), CODE, CODE}
	left, width := x + CODE + 22, r.width - CODE - 62
	message := "Turn it on to pair a phone."
	if app.phone.on && phone.tried {
		switch {
		case phone.socket == 0:   message = "Another app uses its port. Close that app, then turn this off and on."
		case phone.address == "": message = "This PC is not connected to a network."
		case app.phone.secure && phone.server.certificate == nil: message = "HTTPS could not be started. Turn it off and on again."
		case:                     message = ""
		}
	}
	if message != "" || phone.code == "" {
		sunken(code, 10)
		text_wrapped({left, y, width, 22}, message, theme.muted)
	} else {
		url := fmt.tprintf("%s://%s:%d/#%s", "https" if app.phone.secure else "http", phone.address, PHONE_PORT, phone.code)
		draw_code(code, url)
		text_wrapped({left, y, width, 22}, "Scan this with the camera of a phone on the same network to pair it.")
		hint := "The code works once, while this window is open. The phone stays paired. If Windows asks, allow EQ on private networks."
		if app.phone.secure { hint = "The code works once, while this window is open. Safari warns, as EQ made the certificate itself: tap Show Details, then visit this website." }
		text_wrapped({left, y + 54, width, 19}, hint, theme.muted, .Small)
		field := rl.Rectangle{x, y + CODE + 14, r.width - 40 - 88, 34}
		explain(field, "The address in the code, to type or send to a phone. It works once, like the code")
		sunken(field, 7)
		text_fitted(inset(field, 12, 0), url, theme.text, .Small)
		if button({"phone-copy", 0}, {field.x + field.width + 8, field.y, 80, 34}, "Copy") {
			rl.SetClipboardText(strings.clone_to_cstring(url, context.temp_allocator))
			say("Copied. It pairs one phone.")
		}
	}
	if len(app.phone.paired) > 0 {
		top := y + CODE + 60
		text({x, top, 200, 26}, "Paired phones", theme.muted, .Small)
		rule_y := top + 30
		rl.DrawRectangleRec({x, snap(rule_y), r.width - 40, 1}, theme.border)
		remove := -1
		for p, i in app.phone.paired {
			row := rl.Rectangle{x, rule_y + 8 + f32(i) * ROW, r.width - 40, ROW - 4}
			seen := rl.GetTime() < p.seen_until
			lamp({x + 5, row.y + row.height / 2}, theme.good if seen else theme.faint, seen)
			text({x + 20, row.y, 220, row.height}, p.name)
			text({x + 240, row.y, 130, row.height}, "Connected" if seen else "Not connected", theme.muted, .Small)
			area := rl.Rectangle{row.x + row.width - 80, row.y + 1, 80, row.height - 2}
			explain(area, "It can no longer control EQ until it is paired again")
			if button({"phone-remove", i}, area, "Remove") { remove = i }
		}
		if remove >= 0 { unpair(remove) }
	}
	if rl.GetTime() < phone.news_until { text({x, r.y + r.height - 52, 320, 36}, phone.news, theme.good, .Small) }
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
