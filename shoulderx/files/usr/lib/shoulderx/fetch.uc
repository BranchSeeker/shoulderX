// fetch.uc — загрузка подписки.
//
// Remnawave отдаёт Xray JSON только «своим» клиентам: нужен UA Happ и заголовок
// x-hwid. Без них приходит заглушка на 500 байт («Приложение не подходит»).
// Заголовок x-hwid — 12 hex из MAC роутера, как в shoulderkop. Если у провайдера
// лимит устройств, hwid можно задать руками в /etc/config/shoulderx.

'use strict';

let fs = require("fs");

const UA_DEFAULT = "Happ/2.7.0";
const CONNECT_TIMEOUT = 8;
const MAX_TIME = 40;

let seq = 0;

function own_pid() {
	let s = fs.readfile("/proc/self/stat");
	if (s == null || s == "")
		return "" + time();
	let sp = index(s, " ");
	return (sp > 0) ? substr(s, 0, sp) : "" + time();
}
function tmpfile(tag) {
	seq++;
	return "/tmp/.shoulderx." + tag + "." + own_pid() + "." + seq;
}
// system() в этой сборке ucode не отдаёт stdout — пишем в файл и читаем.
function cmd_out(cmd) {
	let tmp = tmpfile("out");
	system(cmd + " > " + tmp + " 2>/dev/null");
	let out = fs.readfile(tmp);
	fs.unlink(tmp);
	return (out == null) ? "" : trim(out);
}
function cmd_quiet(cmd) {
	system(cmd + " >/dev/null 2>&1");
}
// Есть ли curl. Без него «нет связи» — не сеть виновата, а пакет.
function have_curl() {
	return (cmd_out("command -v curl") != "");
}
// HWID из MAC: 12 hex-символов в верхнем регистре.
function hwid(mac, fallback) {
	let hex = "";
	if (mac != null) {
		for (let i = 0; i < length(mac); i++) {
			let c = substr(mac, i, 1);
			if (index("0123456789abcdef", lc(c)) >= 0)
				hex += c;
		}
	}
	if (length(hex) > 12)
		hex = substr(hex, 0, 12);
	if (hex == "")
		hex = (fallback != null && fallback != "") ? fallback : "000000000000";
	return uc(hex);
}
// MAC первого доступного интерфейса.
function local_hwid() {
	let mac = fs.readfile("/sys/class/net/br-lan/address");
	if (mac == null)
		mac = fs.readfile("/sys/class/net/eth0/address");
	if (mac == null)
		mac = fs.readfile("/sys/class/net/wan/address");
	return hwid(mac, "");
}
// Заголовок ответа по имени (последнее вхождение: при редиректах их несколько).
function header_value(headers, name) {
	let found = null;
	name = lc("" + name);
	for (let line in split("" + headers, "\n")) {
		line = rtrim(line);
		let colon = index(line, ":");
		if (colon <= 0)
			continue;
		if (lc(trim(substr(line, 0, colon))) != name)
			continue;
		found = trim(substr(line, colon + 1));
	}
	return found;
}

// subscription-userinfo: upload=0; download=0; total=0; expire=1792610400
// expire=0 — бессрочная подписка. Панели иногда отдают expire в миллисекундах.
function userinfo(headers) {
	let ui = { upload: 0, download: 0, total: 0, expire: 0, present: false };
	let raw = header_value(headers, "subscription-userinfo");
	if (raw == null || raw == "")
		return ui;

	ui.present = true;
	for (let part in split(raw, ";")) {
		let eq = index(part, "=");
		if (eq <= 0)
			continue;
		let k = lc(trim(substr(part, 0, eq)));
		let v = trim(substr(part, eq + 1));
		if (k != "upload" && k != "download" && k != "total" && k != "expire")
			continue;
		ui[k] = int(v);
		if (ui[k] < 0)
			ui[k] = 0;
	}
	if (ui.expire > 100000000000)
		ui.expire = int(ui.expire / 1000);
	return ui;
}

// download(url, opts) -> { ok, code, body, error, headers, size }
// opts: ua, hwid, timeout, proxy (порт socks на 127.0.0.1), out (файл вместо буфера)
function download(url, opts) {
	opts = opts || {};
	let ua = opts.ua || UA_DEFAULT;
	let hdr = "";
	if (opts.hwid != null && opts.hwid != "")
		hdr = "-H 'x-hwid: " + opts.hwid + "' ";
	let prox = "";
	if (opts.proxy != null && opts.proxy > 0)
		prox = "-x socks5h://127.0.0.1:" + opts.proxy + " ";

	let body = (opts.out != null) ? opts.out : tmpfile("sub");
	// Заголовки нужны для subscription-userinfo (срок подписки) и 404/410.
	let headers_file = tmpfile("hdr");
	let maxt = (opts.timeout != null) ? opts.timeout : MAX_TIME;
	let args = "-sS -4 -D '" + headers_file + "' -o '" + body + "' -w '%{http_code}' " +
		"--connect-timeout " + CONNECT_TIMEOUT + " -m " + maxt + " " +
		prox + "-A '" + ua + "' " + hdr + "'" + url + "'";
	let code = cmd_out("curl " + args);

	// Часы роутера часто врут (нет NTP) — падает проверка сертификата, и это
	// выглядит как «нет связи». Пробуем ещё раз без проверки TLS.
	if ((code == "000" || code == "") && index("" + url, "https://") == 0) {
		code = cmd_out("curl -k " + args);
		if (code == "200") {
			let now = cmd_out("date");
			system("logger -t shoulderx 'TLS не проверялся (часы: " + now + ")'");
		}
	}
	let raw_headers = fs.readfile(headers_file);
	fs.unlink(headers_file);
	let res = { ok: false, code: code, body: "", error: "",
		headers: (raw_headers == null) ? "" : raw_headers };
	if (opts.out != null) {
		// файл: читать в память не нужно, только проверить размер
		let st = fs.stat(opts.out);
		res.size = (st != null) ? st.size : 0;
		if (code == "200" && res.size > 0) {
			res.ok = true;
			return res;
		}
		if (code == "200")
			res.error = "пустой файл";
		else if (code == "000" || code == "")
			res.error = have_curl() ? "curl: нет связи" : "curl не установлен (apk add curl)";
		else
			res.error = "http " + code;
		return res;
	}

	let data = fs.readfile(body);
	fs.unlink(body);
	if (data != null)
		res.body = data;

	if (code == "200" && length(res.body) > 0) {
		res.ok = true;
	} else if (code == "000" || code == "") {
		res.error = have_curl() ? "curl: нет связи" : "curl не установлен (apk add curl)";
	} else {
		res.error = "http " + code;
	}
	return res;
}

return {
	download: download,
	have_curl: have_curl,
	hwid: hwid,
	local_hwid: local_hwid,
	cmd_out: cmd_out,
	cmd_quiet: cmd_quiet,
	header_value: header_value,
	userinfo: userinfo
};
