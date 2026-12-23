package remote

import "core:bytes"
import "core:fmt"
import "core:net"
import win "core:sys/windows"

// The server side of TLS 1.2, from Schannel, which is part of Windows. The certificate is signed
// by itself, so browsers warn about it once. Its private key stays in the key store of Windows,
// because Schannel works in another process and accepts no key from memory.

// The first byte that a browser sends when it wants TLS. No HTTP request starts with it.
TLS_HELLO :: 0x16

// What to answer when there is no certificate: a fatal alert, "handshake failure". Browsers that
// try HTTPS first then fall back to HTTP at once; without an answer they wait.
@(rodata)
TLS_REFUSAL := [7]byte{0x15, 3, 3, 0, 2, 2, 40}

Tls_Server :: struct {
	certificate: ^win.CERT_CONTEXT, // nil when closed
	credentials: Handle,
}

// One connection.
Tls :: struct {
	handle:         Handle,
	started, ready: bool, // ready: the handshake is over
	sizes:          Stream_Sizes,
}

// Makes a certificate for this address and, if there is none yet, the key of that name.
certificate_make :: proc(key_name: string, address: net.IP4_Address, allocator := context.allocator) -> (der: []byte, ok: bool) {
	provider, key: uintptr
	if NCryptOpenStorageProvider(&provider, KEY_STORE, 0) != 0 { return }
	defer NCryptFreeObject(provider)
	name := win.utf8_to_wstring(key_name)
	if NCryptOpenKey(provider, &key, name, 0, SILENT) != 0 {
		if NCryptCreatePersistedKey(provider, &key, win.L("ECDSA_P256"), name, 0, 0) != 0 { return }
		if NCryptFinalizeKey(key, 0) != 0 { NCryptFreeObject(key); return }
	}
	defer NCryptFreeObject(key)

	subject: [256]byte
	blob := win.CRYPTOAPI_BLOB{len(subject), raw_data(subject[:])}
	title := win.utf8_to_wstring(fmt.tprintf("CN=Odin EQ %s", net.address_to_string(address, context.temp_allocator)))
	if !CertStrToNameW(X509, title, CERT_X500_NAME_STR, nil, blob.pbData, &blob.cbData, nil) { return }

	alternative := address_name(address)
	usage := [?]byte{0x30, 10, 6, 8, 0x2B, 6, 1, 5, 5, 7, 3, 1} // for servers
	list := [2]win.CERT_EXTENSION{
		{pszObjId = raw_data(string("2.5.29.17")), Value = {len(alternative), raw_data(alternative[:])}},
		{pszObjId = raw_data(string("2.5.29.37")), Value = {len(usage), raw_data(usage[:])}},
	}
	extensions := Extensions{len(list), raw_data(list[:])}
	algorithm := win.CRYPT_ALGORITHM_IDENTIFIER{pszObjId = raw_data(string("1.2.840.10045.4.3.2"))} // ECDSA with SHA-256
	// Apple accepts at most 398 days. It starts yesterday, for a phone whose clock is behind.
	from, until: win.SYSTEMTIME
	now := file_time()
	start, end := to_file_time(now - DAY), to_file_time(now + 396 * DAY)
	win.FileTimeToSystemTime(&start, &from)
	win.FileTimeToSystemTime(&end, &until)
	info := Key_Info{container = name, provider = KEY_STORE, flags = SILENT}
	made := CertCreateSelfSignCertificate(key, &blob, 0, &info, &algorithm, &from, &until, &extensions)
	if made == nil { return }
	defer win.CertFreeCertificateContext(made)
	return bytes.clone(made.pbCertEncoded[:made.cbCertEncoded], allocator), true
}

// Whether it is for this address and lasts another two weeks.
certificate_fits :: proc(der: []byte, address: net.IP4_Address) -> bool {
	c := win.CertCreateCertificateContext(X509, ([^]win.BYTE)(raw_data(der)), u32(len(der)))
	if c == nil { return false }
	defer win.CertFreeCertificateContext(c)
	name, end := address_name(address), c.pCertInfo.NotAfter
	return bytes.contains(der, name[:]) && i64(end.dwHighDateTime) << 32 | i64(end.dwLowDateTime) > file_time() + 14 * DAY
}

key_delete :: proc(key_name: string) {
	provider, key: uintptr
	if NCryptOpenStorageProvider(&provider, KEY_STORE, 0) != 0 { return }
	defer NCryptFreeObject(provider)
	if NCryptOpenKey(provider, &key, win.utf8_to_wstring(key_name), 0, SILENT) == 0 { NCryptDeleteKey(key, 0) } // frees it too
}

// Looks in this one store only. The search that Windows offers also asks for a smart card.
@(private="file")
key_matches_certificate :: proc(key_name: string, wanted: win.CRYPT_BIT_BLOB) -> bool {
	provider, key: uintptr
	if NCryptOpenStorageProvider(&provider, KEY_STORE, 0) != 0 { return false }
	defer NCryptFreeObject(provider)
	if NCryptOpenKey(provider, &key, win.utf8_to_wstring(key_name), 0, SILENT) != 0 { return false }
	defer NCryptFreeObject(key)
	HEADER :: 8 // then both coordinates; the certificate has them after one byte
	public: [HEADER + 64]byte
	size: u32
	if NCryptExportKey(key, 0, win.L("ECCPUBLICBLOB"), nil, raw_data(public[:]), len(public), &size, SILENT) != 0 || size != len(public) { return false }
	return wanted.cbData == 65 && bytes.equal(wanted.pbData[1:65], public[HEADER:])
}

// Fails when the key no longer exists or belongs to another certificate.
tls_open :: proc(der: []byte, key_name: string) -> (server: Tls_Server, ok: bool) {
	c := win.CertCreateCertificateContext(X509, ([^]win.BYTE)(raw_data(der)), u32(len(der)))
	if c == nil { return }
	defer if !ok { win.CertFreeCertificateContext(c) }
	if !key_matches_certificate(key_name, c.pCertInfo.SubjectPublicKeyInfo.PublicKey) { return }
	info := Key_Info{container = win.utf8_to_wstring(key_name), provider = KEY_STORE, flags = SILENT}
	if !CertSetCertificateContextProperty(c, 2, 0, &info) { return } // CERT_KEY_PROV_INFO_PROP_ID
	wanted := Schannel_Credentials{version = 4, count = 1, certificates = &c, protocols = 0x400} // TLS 1.2, as a server
	if AcquireCredentialsHandleW(nil, SCHANNEL, 1, nil, &wanted, nil, nil, &server.credentials, nil) != 0 { return }
	server.certificate = c
	return server, true
}

// After all its connections.
tls_close :: proc(server: ^Tls_Server) {
	if server.certificate == nil { return }
	FreeCredentialsHandle(&server.credentials)
	win.CertFreeCertificateContext(server.certificate)
	server^ = {}
}

tls_free :: proc(t: ^Tls) {
	if t.started { DeleteSecurityContext(&t.handle) }
	t^ = {}
}

// Takes what has arrived so far. `left` bytes of it are moved to the front, because the rest of
// their record is still to come. Appends what the browser said to `text` and what it has to be
// sent now to `reply`.
tls_receive :: proc(server: ^Tls_Server, t: ^Tls, data: []byte, text, reply: ^[dynamic]byte) -> (left: int, ok: bool) {
	left = len(data)
	for left > 0 {
		used := data[:left]
		buffers: [4]Buffer
		status: i32
		if !t.ready {
			buffers = {0 = {u32(left), BUFFER_TOKEN, raw_data(used)}}
			output := Buffer{kind = BUFFER_TOKEN}
			input, answer := Buffers{0, 2, &buffers[0]}, Buffers{0, 1, &output}
			attributes: u32
			ACCEPT :: 0x4 | 0x8 | 0x10 | 0x100 | 0x10000 // replays, order, secrecy, memory from Windows, a stream
			status = AcceptSecurityContext(&server.credentials, &t.handle if t.started else nil, &input, ACCEPT, 0, &t.handle, &answer, &attributes, nil)
			if status == INCOMPLETE { return left, true }
			if status == 0 || status == CONTINUE { t.started = true }
			if output.data != nil {
				append(reply, ..output.data[:output.size])
				FreeContextBuffer(output.data)
			}
			if status != 0 && status != CONTINUE { return 0, false }
			if status == 0 {
				if QueryContextAttributesW(&t.handle, 4, &t.sizes) != 0 { return 0, false } // SECPKG_ATTR_STREAM_SIZES
				t.ready = true
			}
		} else {
			buffers = {0 = {u32(left), BUFFER_DATA, raw_data(used)}}
			message := Buffers{0, 4, &buffers[0]}
			status = DecryptMessage(&t.handle, &message, 0, nil)
			if status == INCOMPLETE { return left, true }
			if status != 0 { return 0, false } // also when the browser says goodbye
			for b in buffers { if b.kind == BUFFER_DATA { append(text, ..b.data[:b.size]) } }
		}
		extra := 0
		for b in buffers { if b.kind == BUFFER_EXTRA { extra = int(b.size) } }
		copy(data, used[left - extra:])
		left = extra
	}
	return 0, true
}

// Appends `text` to `reply` as TLS records.
tls_seal :: proc(t: ^Tls, text: []byte, reply: ^[dynamic]byte) -> bool {
	rest := text
	for len(rest) > 0 {
		part := rest[:min(len(rest), int(t.sizes.message))]
		rest = rest[len(part):]
		head, start := int(t.sizes.header), len(reply)
		resize(reply, start + head + len(part) + int(t.sizes.trailer))
		record := reply[start:]
		copy(record[head:], part)
		buffers := [4]Buffer{
			{t.sizes.header, 7, raw_data(record)},
			{u32(len(part)), BUFFER_DATA, raw_data(record[head:])},
			{t.sizes.trailer, 6, raw_data(record[head + len(part):])},
			{},
		}
		message := Buffers{0, 4, &buffers[0]}
		if EncryptMessage(&t.handle, 0, &message, 0) != 0 { return false }
		resize(reply, start + int(buffers[0].size + buffers[1].size + buffers[2].size)) // the end can be shorter
	}
	return true
}

// The address as an alternative name, which is where browsers look for it.
@(private="file")
address_name :: proc(a: net.IP4_Address) -> [8]byte { return {0x30, 6, 0x87, 4, a[0], a[1], a[2], a[3]} }

@(private="file") DAY :: i64(24 * 60 * 60 * 10_000_000)

@(private="file")
file_time :: proc() -> i64 {
	now: win.FILETIME
	win.GetSystemTimeAsFileTime(&now)
	return i64(now.dwHighDateTime) << 32 | i64(now.dwLowDateTime)
}

@(private="file")
to_file_time :: proc(t: i64) -> win.FILETIME { return {u32(t & 0xFFFF_FFFF), u32(t >> 32)} }

// ---- Windows ----

@(private="file") KEY_STORE :: "Microsoft Software Key Storage Provider"
@(private="file") SCHANNEL  :: "Microsoft Unified Security Protocol Provider"
@(private="file") X509 :: 1
@(private="file") SILENT :: 0x40 // never show a window
@(private="file") CERT_X500_NAME_STR :: 3
@(private="file") CONTINUE   :: 0x00090312
@(private="file") INCOMPLETE :: -0x7FF6FCE8 // SEC_E_INCOMPLETE_MESSAGE, 0x80090318
@(private="file") BUFFER_DATA  :: 1
@(private="file") BUFFER_TOKEN :: 2
@(private="file") BUFFER_EXTRA :: 5

@(private="file") Handle  :: struct { lower, upper: uintptr }
@(private="file") Buffer  :: struct { size, kind: u32, data: [^]byte }
@(private="file") Buffers :: struct { version, count: u32, buffers: [^]Buffer }
@(private="file") Stream_Sizes :: struct { header, trailer, message, buffers, block: u32 }
@(private="file") Extensions   :: struct { count: u32, list: [^]win.CERT_EXTENSION }

@(private="file")
Key_Info :: struct {
	container, provider:  cstring16,
	type, flags, count:   u32,
	parameters:           rawptr,
	spec:                 u32,
}

@(private="file")
Schannel_Credentials :: struct {
	version, count:       u32,
	certificates:         ^^win.CERT_CONTEXT,
	root_store:           rawptr,
	mapper_count:         u32,
	mappers:              rawptr,
	algorithm_count:      u32,
	algorithms:           rawptr,
	protocols, weakest, strongest, lifespan, flags, format: u32,
}

foreign import secur32 "system:Secur32.lib"
foreign import ncrypt "system:Ncrypt.lib"
foreign import crypt32 "system:Crypt32.lib"

@(default_calling_convention="system", private="file")
foreign secur32 {
	AcquireCredentialsHandleW :: proc(principal, package_name: cstring16, use: u32, logon, data, get_key, argument: rawptr, credentials: ^Handle, expiry: ^i64) -> i32 ---
	FreeCredentialsHandle     :: proc(credentials: ^Handle) -> i32 ---
	AcceptSecurityContext     :: proc(credentials, handle: ^Handle, input: ^Buffers, wanted, representation: u32, new_handle: ^Handle, output: ^Buffers, attributes: ^u32, expiry: ^i64) -> i32 ---
	DeleteSecurityContext     :: proc(handle: ^Handle) -> i32 ---
	FreeContextBuffer         :: proc(buffer: rawptr) -> i32 ---
	QueryContextAttributesW   :: proc(handle: ^Handle, attribute: u32, buffer: rawptr) -> i32 ---
	EncryptMessage            :: proc(handle: ^Handle, quality: u32, message: ^Buffers, sequence: u32) -> i32 ---
	DecryptMessage            :: proc(handle: ^Handle, message: ^Buffers, sequence: u32, quality: ^u32) -> i32 ---
}

@(default_calling_convention="system", private="file")
foreign ncrypt {
	NCryptOpenStorageProvider :: proc(provider: ^uintptr, name: cstring16, flags: u32) -> i32 ---
	NCryptOpenKey             :: proc(provider: uintptr, key: ^uintptr, name: cstring16, spec, flags: u32) -> i32 ---
	NCryptCreatePersistedKey  :: proc(provider: uintptr, key: ^uintptr, algorithm, name: cstring16, spec, flags: u32) -> i32 ---
	NCryptFinalizeKey         :: proc(key: uintptr, flags: u32) -> i32 ---
	NCryptExportKey           :: proc(key, export_key: uintptr, type: cstring16, parameters: rawptr, output: [^]byte, size: u32, written: ^u32, flags: u32) -> i32 ---
	NCryptDeleteKey           :: proc(key: uintptr, flags: u32) -> i32 ---
	NCryptFreeObject          :: proc(object: uintptr) -> i32 ---
}

@(default_calling_convention="system", private="file")
foreign crypt32 {
	CertStrToNameW                    :: proc(encoding: u32, text: cstring16, type: u32, reserved: rawptr, encoded: [^]byte, size: ^u32, error: ^cstring16) -> win.BOOL ---
	CertCreateSelfSignCertificate     :: proc(key: uintptr, subject: ^win.CRYPTOAPI_BLOB, flags: u32, info: ^Key_Info, algorithm: ^win.CRYPT_ALGORITHM_IDENTIFIER, start, end: ^win.SYSTEMTIME, extensions: ^Extensions) -> ^win.CERT_CONTEXT ---
	CertSetCertificateContextProperty :: proc(certificate: ^win.CERT_CONTEXT, property, flags: u32, data: rawptr) -> win.BOOL ---
}
