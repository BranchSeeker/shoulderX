// shoulderx — энтипоинт CLI.
//
// Команды:
//   fetch     — скачать подписку в кэш (/etc/shoulderx/sub.json)
//   list      — показать узлы из кэша или файла
//   gen       — собрать конфиг Xray (--write чтобы записать)
//   apply     — fetch + gen --write + restart (то, что зовёт LuCI и cron)
//   status    — состояние: секции, кэш, конфиг, xray
//   schedule  — переустановить cron-задачу обновления (off — снять)
//
// Режим один — «Обход БС»: узлы LTE-группы в один балансировщик, белый список
// РФ напрямую, всё остальное в туннель.

'use strict';

let fs = require("fs");
let uci = require("uci");
let fetchmod = require("fetch");
let linksmod = require("links");
let xraymod = require("xray");

const SUB_CACHE = "/etc/shoulderx/sub.json";
const STATE = "/etc/shoulderx/state.json";
const SUB_STATE = "/etc/shoulderx/subscription.json";
const SUSPENDED_FILE = "/etc/shoulderx/suspended";
const CRONTAB = "/etc/crontabs/root";
// Режим один и не настраивается: «Обход БС». Константа остаётся в status/state,
// чтобы LuCI и старые клиенты видели знакомое поле.
const MODE = "lte";

// Российские сервисы (russia_inside) в туннель не отправляем: они должны
// открываться напрямую, через ноду только тратят трафик и ломаются.
// geoblock — наоборот, туда входят ChatGPT/Claude (openai.com, chatgpt.com,
// claude.ai, anthropic.com): без туннеля они отдают 403.

// В режиме «Обход БС» эти списки идут в туннель В ПЕРВУЮ ОЧЕРЕДЬ — даже если
// сервис попал в список «доступно напрямую» (YouTube, Instagram, ChatGPT там
// есть, но из РФ они отдают заглушки).

// Российские сервисы, которым в туннеле делать нечего: они отлично работают
// напрямую. Списки itdoginfo про Яндекс/ВК забывают (inside-raw.lst их не
// содержит), поэтому держим базовый набор у себя — он дополняет список РКН.
const RU_DOMAINS = [
	"yandex.ru", "yandex.net", "yandex.com", "ya.ru", "yastatic.net", "dzen.ru",
	"vk.com", "vk.ru", "vkontakte.ru", "userapi.com", "vk-cdn.net", "ok.ru",
	"mail.ru", "my.com", "imgsmail.ru", "max.ru",
	"gosuslugi.ru", "nalog.gov.ru", "nalog.ru", "mos.ru", "rt.ru",
	"sber.ru", "sberbank.ru", "sberbank.com", "alfabank.ru", "tinkoff.ru", "tbank.ru",
	"vtb.ru", "gazprombank.ru", "psbank.ru", "raiffeisen.ru", "mkb.ru",
	"ozon.ru", "wildberries.ru", "wb.ru", "avito.ru", "dns-shop.ru", "mvideo.ru",
	"eldorado.ru", "citilink.ru", "leroymerlin.ru", "vseinstrumenti.ru",
	"kinopoisk.ru", "rutube.ru", "ivi.ru", "okko.tv", "more.tv", "wink.ru",
	"2gis.ru", "2gis.com", "avito.com", "hh.ru", "rabota.ru", "superjob.ru",
	"ria.ru", "lenta.ru", "rbc.ru", "vedomosti.ru", "kommersant.ru", "tass.ru",
	"mts.ru", "megafon.ru", "beeline.ru", "tele2.ru", "yota.ru",
	"rzd.ru", "aeroflot.ru", "s7.ru", "tutu.ru", "yandex.taxi",
	"gismeteo.ru", "mail.yandex.ru", "passport.yandex.ru", "taxi.yandex.ru"
];

// Сервисы для проверки: группа "proxy" — то, что должно идти в туннель,
// "ru" — то, что обычно должно открываться напрямую. Домены — обычные точки входа.
const SERVICES = [
	{ group: "proxy", name: "YouTube", domain: "www.youtube.com" },
	{ group: "proxy", name: "Telegram", domain: "web.telegram.org" },
	{ group: "proxy", name: "ChatGPT", domain: "chatgpt.com" },
	{ group: "proxy", name: "Instagram", domain: "www.instagram.com" },
	{ group: "proxy", name: "X (Twitter)", domain: "x.com" },
	{ group: "proxy", name: "Discord", domain: "discord.com" },
	{ group: "ru", name: "Яндекс", domain: "ya.ru" },
	{ group: "ru", name: "ВК", domain: "vk.com" },
	{ group: "ru", name: "Кинопоиск", domain: "www.kinopoisk.ru" },
	{ group: "ru", name: "RuTube", domain: "rutube.ru" },
	{ group: "ru", name: "Госуслуги", domain: "www.gosuslugi.ru" },
	{ group: "ru", name: "Ozon", domain: "ozon.ru" }
];

// geo-файлы RoscomVPN (профиль WHITELIST): whitelist-домены и адреса РФ идут
// напрямую, всё остальное — в туннель. Качаются ОТДЕЛЬНО от подписки и только
// через туннель: напрямую jsDelivr из РФ часто недоступен.
// Гео-файлы раздаём через jsDelivr (он доступен из РФ там, где GitHub нет),
// с откатом на raw.githubusercontent и на ассеты релиза. Тег берём из
// /usr/lib/shoulderx/version — он совпадает с тегом релиза.
const REPO_SLUG = "BranchSeeker/shoulderX";
// зеркала для случаев, когда GitHub недоступен напрямую
const MIRRORS_GITHUB = [ "https://gh-proxy.com/", "https://ghfast.top/" ];

const GEO_TTL = 604800;

const CHECK_TIMEOUT = 7;
const JOB_FILE = "/tmp/shoulderx-job.json";

// Импорт подписки с телефона (приложение Fast4G, схема fast4g://pair).
// Телефон сканирует QR, видит fast4g://pair?host=<lan>:<port>&token=<t> и
// делает POST http://<lan>:<port>/pair с {"token":...,"subscription_url":...}.
// Принимает CGI /usr/share/shoulderx/pair/pair (uhttpd на LAN-адресе,
// init.d/shoulderx-pair). Токен одноразовый и живёт PAIR_TTL секунд.
const PAIR_FILE = "/tmp/shoulderx-pair.json";
const PAIR_DONE = "/tmp/shoulderx-pair.done";
const PAIR_TTL = 600;
const PAIR_PORT = 8474;

function out(s) {
	print("" + s + "\n");
}
function ensure_dir(path) {
	system("mkdir -p '" + path + "' >/dev/null 2>&1");
}
function as_list(v, def) {
	if (v == null)
		return def;
	if (type(v) == "array") {
		let res = [];
		for (let x in v) {
			x = trim("" + x);
			if (x != "")
				push(res, x);
		}
		return (length(res) > 0) ? res : def;
	}
	let s = trim("" + v);
	if (s == "")
		return def;
	let res = [];
	for (let x in split(s, " "))
		for (let y in split(x, ","))
			if (trim(y) != "")
				push(res, trim(y));
	return (length(res) > 0) ? res : def;
}
// LuCI пишет изменения в /tmp/.uci (delta) и коммитит их только по кнопке
// «Сохранить». Наша кнопка сохраняет форму, но коммит из браузера может не
// пройти, поэтому фиксируем изменения сами: apply всегда работает с тем, что
// реально стоит в /etc/config/shoulderx.
function uci_commit_pending() {
	let c = uci.cursor();
	c.load("shoulderx");
	c.commit("shoulderx");
}
// "a,b,,c" -> [ "a", "b", "c" ]
function csv(str) {
	let out = [];
	for (let x in split("" + str, ",")) {
		x = trim(x);
		if (x != "")
			push(out, x);
	}
	return out;
}
function xray_ensure_enabled() {
	let cur = trim(fetchmod.cmd_out("uci -q get xray.enabled.enabled"));
	if (cur == "1")
		return;
	if (trim(fetchmod.cmd_out("uci -q show xray.enabled")) != "") {
		system("uci set xray.enabled.enabled='1' >/dev/null 2>&1");
		system("uci commit xray >/dev/null 2>&1");
	}
}
function xray_wait(want) {
	for (let i = 0; i < 5; i++) {
		let running = (trim(fetchmod.cmd_out("pidof xray")) != "");
		if (running == want)
			return true;
		system("sleep 1");
	}
	return false;
}
function bi_tag(text, section) {
	let in_sel = false;
	for (let l in split(text, "\n")) {
		l = trim("" + l);
		if (index(l, "Selects:") >= 0) {
			in_sel = true;
			continue;
		}
		if (!in_sel || l == "")
			continue;
		for (let tok in split(l, " ")) {
			tok = trim(tok);
			if (tok == "" || int(tok) != 0 && "" + int(tok) == tok)
				continue;
			if (section != "") {
				if (substr(tok, 0, length(section) + 1) == section + "-")
					return tok;
				continue;
			}
			let dash = index(tok, "-");
			if (dash > 0)
				return tok;
		}
	}
	return "";
}
function balancer_ready(api_port, tag) {
	if (api_port <= 0 || tag == "")
		return false;

	let text = fetchmod.cmd_out("/usr/bin/xray api bi -s 127.0.0.1:" + api_port + " " + tag + " 2>&1");
	return (bi_tag(text, tag) != "");
}
function wait_ready(s, tags) {
	if (trim(fetchmod.cmd_out("pidof xray")) == "")
		return false;
	if (length(tags) == 0)
		return true;

	for (let i = 0; i < 30; i++) {
		for (let tg in tags) {
			if (balancer_ready(s.api_port, tg))
				return true;
		}
		system("sleep 1");
	}
	return false;
}
// Включить прозрачный прокси. tproxy.sh ждёт ответа xray на DNS-порту и
// возвращает ненулевой код, если dnsmasq переключить не удалось, — вызывающий
// код может повторить попытку вместо «повторите apply руками».
function tproxy_start(port, dns_port) {
	let cmd = "SHOULDERX_TPROXY_PORT=" + port +
		" SHOULDERX_DNS_PORT=" + dns_port +
		" /usr/lib/shoulderx/tproxy.sh start >/dev/null 2>&1";
	return system(cmd) == 0;
}
function balancer_selected(api_port, section) {
	let text = fetchmod.cmd_out("/usr/bin/xray api bi -s 127.0.0.1:" + api_port + " " + section + " 2>&1");
	return bi_tag(text, section);
}
// Чем управлять Xray: явная настройка, иначе пакет из фида, иначе наш инстанс
// (установщик кладёт бинарник и /etc/init.d/shoulderx-xray).
function init_path(want) {
	if (want != "")
		return want;
	if (fs.stat("/etc/init.d/xray") != null)
		return "/etc/init.d/xray";
	return "/etc/init.d/shoulderx-xray";
}

// Тег релиза из /usr/lib/shoulderx/version ("0.5.0-r1" -> "v0.5.0").
function geo_tag() {
	let v = fs.readfile("/usr/lib/shoulderx/version");
	if (v == null || trim(v) == "")
		return "main";
	v = trim(v);
	let i = index(v, "-r");
	if (i > 0)
		v = substr(v, 0, i);
	return "v" + v;
}

// Источники geo-файла: jsDelivr -> raw.githubusercontent -> ассеты релиза.
function geo_urls(which) {
	let tag = geo_tag();
	let rel = "/shoulderx/files/usr/share/xray/" + which + ".dat";
	return [
		"https://cdn.jsdelivr.net/gh/" + REPO_SLUG + "@" + tag + rel,
		"https://raw.githubusercontent.com/" + REPO_SLUG + "/" + tag + rel,
		"https://github.com/" + REPO_SLUG + "/releases/latest/download/" + which + ".dat"
	];
}

function settings() {

	let c = uci.cursor();
	c.load("shoulderx");

	function g(opt, def) {
		let v = c.get("shoulderx", "settings", opt);
		if (v == null || v == "")
			return def;
		return "" + v;
	}

	// subscription_url может быть списком: берём первую непустую ссылку.
	let urls = as_list(c.get("shoulderx", "settings", "subscription_url"), []);

	return {
		url: (length(urls) > 0) ? urls[0] : "",
		urls: urls,
		socks_port: int(g("socks_port", "20180")),
		http_port: int(g("http_port", "0")),
		api_port: int(g("api_port", "20190")),
		tproxy_port: int(g("tproxy_port", "12345")),
		dns_port: int(g("dns_port", "5353")),
		lte_filter: as_list(c.get("shoulderx", "settings", "lte_filter"), [ "LTE" ]),
		out: g("config_path", "/etc/xray/config.json"),
		init: init_path(g("xray_init", "")),
		ua: g("user_agent", "Happ/2.7.0"),
		hwid: g("hwid", ""),
		restart: g("restart_cmd", "/etc/init.d/xray restart"),
		schedule: (g("enable_schedule", "0") == "1"),
		interval: g("update_interval", "6h"),
		auto_update: g("auto_update", "1") == "1",
		// маршрутизация по geo-файлам RoscomVPN (whitelist -> direct)
		geo: (g("geo", "0") == "1"),
		geo_dir: g("geo_dir", "/usr/share/xray"),
		geoip_url: as_list(g("geoip_url", ""), geo_urls("geoip")),
		geosite_url: as_list(g("geosite_url", ""), geo_urls("geosite")),
		geo_ttl: int(g("geo_ttl", "0"))
	};
}
function parse_args(argv) {
	let a = {};
	for (let i = 1; i < length(argv); i++) {
		let v = argv[i];
		if (v == "--write")
			a.write = true;
		else if (v == "--restart")
			a.restart = true;
		else if (v == "--no-restart")
			a.no_restart = true;
		else if (v == "--json")
			a.json = true;
		else if (v == "--quiet")
			a.quiet = true;
		else if (v == "--refresh-lists")
			a.refresh_lists = true;
		else if (substr(v, 0, 6) == "--url=")
		{
			let u = substr(v, 6);
			if (type(a.url) != "array")
				a.url = [];
			push(a.url, u);
		}
		else if (substr(v, 0, 8) == "--group=")
			a.group = substr(v, 8);
		else if (substr(v, 0, 7) == "--file=")
			a.file = substr(v, 7);
		else if (substr(v, 0, 6) == "--out=")
			a.out = substr(v, 6);
		else if (substr(v, 0, 13) == "--socks-port=")
			a.socks_port = int(substr(v, 13));
		else if (substr(v, 0, 12) == "--http-port=")
			a.http_port = int(substr(v, 12));
		else if (substr(v, 0, 11) == "--api-port=")
			a.api_port = int(substr(v, 11));
		else if (substr(v, 0, 14) == "--tproxy-port=")
			a.tproxy_port = int(substr(v, 14));
		else if (substr(v, 0, 7) == "--safe=")
			a.safe = substr(v, 7);
		else if (substr(v, 0, 6) == "--ttl=")
			a.ttl = int(substr(v, 6));
		else if (v == "--status")
			a.status = true;
		else if (substr(v, 0, 13) == "--lte-filter=")
			a.lte_filter = substr(v, 13);
		else if (v == "--check")
			a.check = true;
		else if (v == "--force")
			a.force = true;
		else if (v == "--no-restart")
			a.no_restart = true;
		else if (v == "--async")
			a.async = true;
		else if (v == "--worker")
			a.worker = true;
	}
	return a;
}
function file_size(path) {
	let st = fs.stat(path);
	if (st == null)
		return -1;
	return st.size;
}
function load_text(a) {
	let path = a.file || SUB_CACHE;
	let t = fs.readfile(path);
	if (t == null)
		return { text: null, path: path };
	return { text: t, path: path };
}
// Скачать одну подписку: массив Xray-конфигов Happ. Возвращает результат
// с разбором ошибки (заглушка по hwid — самый частый случай) и статусом:
//   active  — есть настоящие серверы;
//   expired — заглушка, 404/410, expire в прошлом или grace с одним резервным профилем;
//   error   — сеть/формат: статус подписки не изменился.
function fetch_one(url, hw, ua, proxy) {
	let r = fetchmod.download(url, { ua: ua, hwid: hw, proxy: (proxy != null) ? proxy : 0 });
	let ui = fetchmod.userinfo(r.headers);
	let res = {
		url: url, http: r.code, expire: ui.expire, userinfo: ui,
		status: "error", reason: "", error: "", configs: [],
		stub: false, grace: false, size: 0
	};

	if (!r.ok) {
		if (r.code == "404" || r.code == "410") {
			res.status = "expired";
			res.reason = "HTTP " + r.code;
			res.error = "подписка истекла (HTTP " + r.code + ")";
		} else {
			res.error = r.error;
		}
		return res;
	}

	let body = r.body;
	res.size = length(body);

	// Некоторые панели помечают истёкшую подписку в Content-Disposition.
	let cd = fetchmod.header_value(r.headers, "content-disposition");
	if (cd != null && index(lc(cd), "expired") >= 0) {
		res.status = "expired";
		res.reason = "content-disposition=expired";
		res.error = "подписка истекла";
		return res;
	}

	let list = xraymod.configs_from(body);
	if (list == null) {
		// бывает подписка в виде share-ссылок (vless://…), а не Xray JSON
		let from_links = linksmod.payload(body);
		if (from_links != null)
			list = from_links;
	}
	if (list == null) {
		// Не JSON и не ссылки: остаётся разобрать текст ответа. Заглушка
		// «устройство не зарегистрировано» (лимит hwid) — это не истёкшая
		// подписка: туннель трогать нельзя, нужно поправить HWID.
		if (xraymod.hwid_text(body)) {
			res.stub = true;
			res.reason = "hwid";
			res.error = "заглушка: устройство с hwid " + hw + " не зарегистрировано " +
				"(укажи hwid из Happ или удали лишнее устройство у провайдера)";
			return res;
		}
		if (xraymod.has_expired_marker(body)) {
			res.status = "expired";
			res.reason = "панель сообщает, что подписка неактивна";
			res.error = "подписка истекла или отключена";
			return res;
		}
		if (xraymod.is_stub_payload(body)) {
			res.stub = true;
			if (ui.expire > 0 && ui.expire <= time()) {
				res.status = "expired";
				res.reason = "заглушка подписки";
				res.error = "подписка истекла";
			} else {
				res.reason = "hwid";
				res.error = "заглушка: устройство с hwid " + hw + " не зарегистрировано " +
					"(укажи hwid из Happ или удали лишнее устройство у провайдера)";
			}
			return res;
		}
		res.error = "ответ не похож ни на Xray JSON, ни на ссылки vless://";
		return res;
	}
	res.configs = list;

	let cls = xraymod.classify_configs(list);
	if (cls.real_configs > 0) {
		// Fast4G на grace-период отдаёт один настоящий профиль «Резерв
		// ТЕЛЕГРАММ». При этом expire в заголовке может быть ещё в будущем,
		// поэтому grace определяем и по имени профиля, а не только по сроку.
		let expired_by_time = (ui.expire > 0 && ui.expire <= time());
		let reserve_only = (cls.reserve_configs > 0 && cls.real_nodes <= 1);
		if (cls.real_configs <= 1 && (expired_by_time || reserve_only)) {
			res.status = "expired";
			res.grace = true;
			res.reason = "grace: доступен только один резервный сервер для Telegram";
			res.error = "подписка истекла: доступен только grace-сервер для Telegram";
			return res;
		}
		res.status = "active";
		res.error = "";
		return res;
	}

	if (cls.expired_marker) {
		res.status = "expired";
		res.stub = true;
		res.reason = "заглушка подписки";
		res.error = "подписка истекла или неактивна";
		return res;
	}
	if (cls.hwid_marker) {
		res.stub = true;
		res.reason = "hwid";
		res.error = "заглушка: устройство с hwid " + hw + " не зарегистрировано " +
			"(укажи hwid из Happ или удали лишнее устройство у провайдера)";
		return res;
	}
	if (cls.configs > 0) {
		res.stub = true;
		if (ui.expire > 0 && ui.expire <= time()) {
			res.status = "expired";
			res.reason = "заглушка подписки";
			res.error = "подписка истекла";
		} else {
			res.reason = "no usable nodes";
			res.error = "в подписке нет пригодных узлов (заглушка или битые профили)";
		}
		return res;
	}

	if (ui.expire > 0 && ui.expire <= time()) {
		res.status = "expired";
		res.reason = "срок подписки истёк (expire=" + ui.expire + ")";
		res.error = "подписка истекла";
		return res;
	}

	res.error = "в подписке нет узлов";
	return res;
}
// Скачать все подписки из списка и склеить в один массив конфигов.
// Кэш не затирается, если ни одна ссылка не дала рабочий конфиг.
function fetch_subscription(s, urls, proxy) {
	let hw = (s.hwid != "") ? s.hwid : fetchmod.local_hwid();
	let merged = [], results = [];
	let active = 0, expired = 0, failed = 0;
	let grace = false, reason = "", error = "", expire = 0;

	for (let u in urls) {
		let r = fetch_one(u, hw, s.ua, proxy);
		push(results, r);
		if (r.status == "active") {
			active++;
			for (let c in r.configs)
				push(merged, c);
		} else if (r.status == "expired") {
			expired++;
			if (r.grace === true)
				grace = true;
			if (reason == "")
				reason = r.reason;
			if (error == "")
				error = r.error;
		} else {
			failed++;
			if (error == "")
				error = r.error;
		}
		if (r.expire > 0 && expire == 0)
			expire = r.expire;
	}

	let status = "error";
	if (active > 0)
		status = "active";
	else if (expired > 0 && failed == 0)
		status = "expired";

	if (status == "active") {
		ensure_dir("/etc/shoulderx");
		fs.writefile(SUB_CACHE, sprintf("%J", merged));
	}

	return { ok: (status == "active"), status: status, error: error, reason: reason,
	         grace: grace, expire: expire, hwid: hw, results: results,
	         active: active, expired: expired, failed: failed,
	         size: (status == "active") ? file_size(SUB_CACHE) : -1,
	         configs: length(merged) };
}
function result_rows(results) {
	let rows = [];
	if (type(results) != "array")
		return rows;
	for (let one in results)
		push(rows, {
			url: one.url, status: one.status, reason: one.reason,
			error: one.error, expire: one.expire, grace: (one.grace === true)
		});
	return rows;
}
function subscription_message(r) {
	if (r == null)
		return "";
	if (r.status == "expired") {
		let why = (r.grace === true)
			? "доступен только grace-сервер, через него работает только Telegram"
			: ((r.reason != null && r.reason != "") ? r.reason : "подписка неактивна");
		return "Подписка истекла (" + why + "). VPN отключён, интернет идёт напрямую. " +
			"Продлите подписку — shoulderX продолжит проверять её и включит все серверы автоматически.";
	}
	if (r.status == "error") {
		let why = (r.error != null && r.error != "") ? (": " + r.error) : "";
		return "Не удалось проверить подписку" + why + ".";
	}
	return "";
}
function read_sub_state() {
	let t = fs.readfile(SUB_STATE);
	if (t == null || trim("" + t) == "")
		return null;
	try { return json(t); } catch (e) { return null; }
}
function write_sub_state(st) {
	ensure_dir("/etc/shoulderx");
	fs.writefile(SUB_STATE, sprintf("%J", st) + "\n");
}
function is_suspended() {
	if (fs.stat(SUSPENDED_FILE) != null)
		return true;
	let st = read_sub_state();
	return (st != null && st.suspended === true);
}
function xray_running() {
	return (trim(fetchmod.cmd_out("pidof xray")) != "");
}
function suspend_vpn(r) {
	let s = settings();
	let prev = read_sub_state();
	let was_suspended = (prev != null && prev.suspended === true);
	let autostart_was = (was_suspended && prev.autostart_was != null)
		? (prev.autostart_was === true)
		: (trim(fetchmod.cmd_out("ls /etc/rc.d/S*xray 2>/dev/null")) != "");
	let running_was = (was_suspended && prev.running_was != null)
		? (prev.running_was === true)
		: xray_running();
	let message = subscription_message(r);
	if (!s.schedule)
		message += " Обновление по расписанию выключено — включите его, чтобы shoulderX сам проверил подписку.";

	// Сначала снимаем прозрачный прокси: tproxy.sh stop удаляет nft-таблицу,
	// ip rule, маршрут и флаг tproxy.on, возвращает dnsmasq/ipv6/offload.
	system("/usr/lib/shoulderx/tproxy.sh stop >/dev/null 2>&1");
	// Затем гасим xray и его автозапуск, чтобы после перезагрузки VPN не поднялся.
	system(s.init + " stop >/dev/null 2>&1");
	xray_wait(false);
	system(s.init + " disable >/dev/null 2>&1");

	// Не обещаем «VPN выключен», если что-то осталось: пусть сообщение будет
	// честным, а ошибка видна в LuCI/статусе.
	let autostart_left = (trim(fetchmod.cmd_out("ls /etc/rc.d/S*xray 2>/dev/null")) != "");
	if (xray_running() || autostart_left ||
	    system("/usr/lib/shoulderx/tproxy.sh status >/dev/null 2>&1") == 0)
		message += " Внимание: не всё удалось снять (xray/маршрутизация) — проверьте вручную.";

	let st = {
		status: "expired",
		message: message,
		reason: (r != null && r.reason != null) ? r.reason : "",
		grace: (r != null && r.grace === true),
		expire: (r != null && r.expire != null) ? r.expire : 0,
		checked: time(),
		suspended: true,
		suspended_at: (was_suspended && prev.suspended_at != null) ? prev.suspended_at : time(),
		autostart_was: autostart_was,
		running_was: running_was,
		results: result_rows((r != null) ? r.results : [])
	};
	write_sub_state(st);
	fs.writefile(SUSPENDED_FILE, message + "\n");
	if (!was_suspended)
		system("logger -t shoulderx 'подписка истекла: туннель остановлен, маршрутизация снята, VPN выключен'");
	return st;
}
function resume_vpn() {
	let prev = read_sub_state();
	let was_suspended = ((prev != null && prev.suspended === true) ||
		fs.stat(SUSPENDED_FILE) != null);
	if (!was_suspended)
		return false;

	let s = settings();
	if (prev != null && prev.autostart_was === true)
		system(s.init + " enable >/dev/null 2>&1");
	fs.unlink(SUSPENDED_FILE);
	if (prev != null) {
		prev.suspended = false;
		prev.resumed_at = time();
		write_sub_state(prev);
	}
	return true;
}

function cmd_fetch(a) {
	let s = settings();
	let urls = (type(a.url) == "array" && length(a.url) > 0) ? a.url : s.urls;
	if (length(urls) == 0) {
		out("нет ссылки подписки: задай option subscription_url или --url=");
		return 2;
	}

	let r = fetch_subscription(s, urls);
	for (let one in r.results) {
		let mark = (one.status == "active") ? "[ok]  " :
			((one.status == "expired") ? "[--]  " : "[!!]  ");
		out(mark + one.url + " — " +
			((one.status == "active")
				? (one.size + " байт, конфигов " + length(one.configs))
				: one.error));
	}

	if (r.status == "expired") {
		out(subscription_message(r));
		return 1;
	}
	if (r.status != "active") {
		out("ни одна подписка не дала конфиг — кэш не тронут");
		return 1;
	}

	out("кэш: " + r.size + " байт, конфигов " + r.configs + " → " + SUB_CACHE);
	return 0;
}
function print_nodes(nodes) {
	for (let i = 0; i < length(nodes); i++) {
		let n = nodes[i];
		print(sprintf("  %2d  %-46s %-9s %s\n", i + 1, n.endpoint,
			(n.tag != null) ? n.tag : "", (n.name != null) ? n.name : ""));
	}
}
function cmd_list(a) {
	let src = load_text(a);
	if (src.text == null) {
		out("нет файла " + src.path + " — сначала shoulderx fetch");
		return 1;
	}
	if (xraymod.is_stub_payload(src.text)) {
		out("в кэше заглушка провайдера — нужен hwid зарегистрированного устройства (LuCI → ShoulderX → HWID)");
		return 1;
	}
	let parsed = xraymod.nodes_from_text(src.text);
	if (parsed.error != "") {
		out("ошибка разбора: " + parsed.error);
		return 1;
	}
	let s0 = settings();
	let fopts = {
		lte_filter: (a.lte_filter != null) ? csv(a.lte_filter) : s0.lte_filter
	};
	let groups = xraymod.split_groups(parsed.nodes, fopts);
	out("всего узлов: " + length(parsed.nodes));
	for (let g in groups) {
		out("  секция " + g.tag + ": " + length(g.nodes));
		print_nodes(g.nodes);
	}
	return 0;
}
// Узлы из готового конфига — чтобы показать, что подписка добавила и убрала.
function previous_endpoints(path) {
	let text = fs.readfile(path);
	if (text == null)
		return [];
	let c = json(text);
	let res = [];
	if (type(c) != "object" || type(c.outbounds) != "array")
		return res;
	for (let o in c.outbounds) {
		if (type(o) != "object")
			continue;
		let tag = (o.tag != null) ? "" + o.tag : "";
		if (tag == "direct" || tag == "block")
			continue;
		let ep = xraymod.endpoint(o);
		if (ep != "")
			push(res, ep);
	}
	return res;
}
function diff_nodes(old_eps, new_nodes) {
	let old_set = {}, new_set = {}, added = [], removed = [];
	for (let e in old_eps)
		old_set[e] = true;
	for (let n in new_nodes) {
		new_set[n.endpoint] = true;
		if (old_set[n.endpoint] == null)
			push(added, n.endpoint);
	}
	for (let e in old_eps)
		if (new_set[e] == null)
			push(removed, e);
	return { added: added, removed: removed };
}
// Детали узлов из готового конфига: tag, адрес, порт, SNI, транспорт.
// Нужны плиткам в LuCI и команде nodes — в самом конфиге имя сервера не хранится.
function node_details(cfg) {
	let res = [];
	if (type(cfg) != "object" || type(cfg.outbounds) != "array")
		return res;

	for (let o in cfg.outbounds) {
		if (type(o) != "object")
			continue;
		let tag = (o.tag != null) ? "" + o.tag : "";
		if (tag == "direct" || tag == "block" || tag == "api")
			continue;

		let s = (type(o.settings) == "object") ? o.settings : {};
		let v = null;
		if (type(s.vnext) == "array" && length(s.vnext) > 0)
			v = s.vnext[0];
		else if (type(s.servers) == "array" && length(s.servers) > 0)
			v = s.servers[0];
		if (v == null)
			continue;

		let ss = (type(o.streamSettings) == "object") ? o.streamSettings : {};
		let rs = (type(ss.realitySettings) == "object") ? ss.realitySettings : {};
		let ts = (type(ss.tlsSettings) == "object") ? ss.tlsSettings : {};
		let sni = "";
		if (rs.serverName != null)
			sni = "" + rs.serverName;
		else if (ts.serverName != null)
			sni = "" + ts.serverName;

		let net = (ss.network != null) ? "" + ss.network : "tcp";
		let sec = (ss.security != null) ? "" + ss.security : "none";

		push(res, {
			tag: tag,
			section: split(tag, "-")[0],
			server: "" + v.address,
			port: int(v.port),
			sni: sni,
			net: net + ((sec != "none") ? ("+" + sec) : ""),
			endpoint: "" + v.address + ":" + v.port
		});
	}
	return res;
}
function save_state(built, diff) {
	// Имена серверов из подписки в конфиг не попадают (там только теги),
	// поэтому кладём их рядом — из них собираются плитки в LuCI.
	let name_by_tag = {};
	for (let n in built.nodes)
		name_by_tag[n.tag] = n.name;

	let details = node_details(built.config);
	for (let d in details)
		d.name = (name_by_tag[d.tag] != null) ? name_by_tag[d.tag] : d.tag;

	let st = {
		updated: time(),
		mode: MODE,
		nodes: length(built.nodes),
		sections: built.sections,
		added: diff.added,
		removed: diff.removed,
		details: details
	};
	ensure_dir("/etc/shoulderx");
	fs.writefile(STATE, sprintf("%J", st) + "\n");
}
function geo_path(s, which) {
	return s.geo_dir + "/" + which;
}
function geo_age(s, which) {
	let st = fs.stat(geo_path(s, which));
	if (st == null)
		return -1;
	return time() - st.mtime;
}
// Нужно ли (пере)качать geo: файлов нет или они старше TTL.
// geo_ttl = 0 — не обновлять автоматически: файлы едут в пакете, обновление
// вручную (`shoulderx geo`) или вместе с пакетом. Иначе каждая сборка в сети
// без доступа к CDN висела бы на таймаутах.
function geo_need(s) {
	if (!s.geo)
		return false;
	if (geo_age(s, "geoip.dat") < 0 || geo_age(s, "geosite.dat") < 0)
		return true;
	if (s.geo_ttl <= 0)
		return false;
	return (geo_age(s, "geoip.dat") > s.geo_ttl || geo_age(s, "geosite.dat") > s.geo_ttl);
}
// Готовы ли файлы для конфига.
function geo_ready(s) {
	return s.geo && geo_age(s, "geoip.dat") >= 0 && geo_age(s, "geosite.dat") >= 0;
}
// Скачать geo-файлы. via_proxy = порт socks (0 — напрямую).
// Качаем в .new и подменяем только при успехе: рабочий конфиг не ломаем.
function geo_download(s, via_proxy) {
	ensure_dir(s.geo_dir);
	let res = { ok: false, error: "", sizes: [] };

	let files = [ [ s.geoip_url, "geoip.dat" ], [ s.geosite_url, "geosite.dat" ] ];
	for (let f in files) {
		let dst = geo_path(s, f[1]);
		let tmp = dst + ".new";
		let urls = as_list(f[0], []);
		let r = null;
		let err = "";

		// источники по очереди: jsDelivr -> raw -> ассеты релиза
		for (let u in urls) {
			u = trim("" + u);
			if (u == "")
				continue;
			r = fetchmod.download(u, { out: tmp, proxy: via_proxy, timeout: 45 });
			if (r.ok)
				break;
			err = r.error;
			system("rm -f '" + tmp + "' >/dev/null 2>&1");
			r = null;
		}

		if (r == null) {
			res.error = f[1] + ": " + err;
			return res;
		}
		system("mv '" + tmp + "' '" + dst + "' >/dev/null 2>&1");
		push(res.sizes, f[1] + " " + r.size + " байт");
	}
	res.ok = true;
	return res;
}
function cmd_geo(a) {
	let s = settings();
	if (!s.geo) {
		out("geo-маршрутизация выключена (option geo '0')");
		return 2;
	}

	let via = 0;
	if (a.direct !== true) {
		/* через туннель: напрямую jsDelivr из РФ обычно недоступен */
		via = s.socks_port;
		if (trim(fetchmod.cmd_out("pidof xray")) == "") {
			out("xray не запущен — сначала поднимите туннель (shoulderx gen --write --restart)");
			return 1;
		}
	}

	let r = geo_download(s, via);
	if (!r.ok) {
		out("не удалось скачать geo: " + r.error);
		return 1;
	}
	out("geo обновлены (" + ((via > 0) ? "через туннель" : "напрямую") + "):");
	for (let x in r.sizes)
		out("  " + x);
	return 0;
}
function cmd_gen(a) {
	uci_commit_pending();
	if (is_suspended()) {
		let st = read_sub_state();
		out((st != null && st.message != null && st.message != "")
			? st.message
			: "Подписка истекла — VPN выключен. Продлите подписку, shoulderX проверит её сам.");
		return 1;
	}
	let s = settings();

	let src = load_text(a);
	if (src.text == null) {
		out("нет файла " + src.path + " — сначала shoulderx fetch");
		return 1;
	}
	if (xraymod.is_stub_payload(src.text)) {
		out("в кэше заглушка провайдера — нужен hwid зарегистрированного устройства (LuCI → ShoulderX → HWID)");
		return 1;
	}

	let parsed = xraymod.nodes_from_text(src.text);
	if (parsed.error != "") {
		out("ошибка разбора подписки: " + parsed.error);
		return 1;
	}

	let s0 = settings();
	let fopts = {
		lte_filter: (a.lte_filter != null) ? csv(a.lte_filter) : s0.lte_filter
	};
	let groups = xraymod.split_groups(parsed.nodes, fopts);
	if (length(groups) == 0) {
		out("нет узлов (всего в подписке: " + length(parsed.nodes) + ")");
		return 1;
	}

	let warnings = [];
	// allow-domains больше не используем: маршрут определяют geo-файлы
	// RoscomVPN (whitelist РФ -> напрямую, всё остальное -> туннель).
	let geo_on = (geo_ready(s) && a.no_geo !== true);
	if (s.geo && !geo_on && !a.quiet)
		push(warnings, "geo-файлов нет — работаю по встроенному списку YouTube");

	let port = a.socks_port || s.socks_port;
	let built = xraymod.build({
		groups: groups,
		geo: geo_on,
		socks_port: port,
		http_port: (a.http_port != null) ? a.http_port : s.http_port,
		api_port: (a.api_port != null) ? a.api_port : s.api_port,
		tproxy_port: (a.tproxy_port != null) ? a.tproxy_port : s.tproxy_port
	});
	if (built.error != "") {
		out("ошибка сборки конфига: " + built.error);
		return 1;
	}

	let target = a.out || s.out;
	let diff = diff_nodes(previous_endpoints(target), built.nodes);

	if (a.json) {
		print(sprintf("%J", built.config) + "\n");
		return 0;
	}

	if (!a.write) {
		out("socks 127.0.0.1:" + port);
		for (let sec in built.sections)
			out("  секция " + sec.tag + ": узлов " + sec.nodes);
		print_nodes(built.nodes);
		if (length(diff.added) > 0)
			out("новые: " + join(",", diff.added));
		if (length(diff.removed) > 0)
			out("убраны: " + join(",", diff.removed));
		for (let w in warnings)
			out("внимание: " + w);
		out("конфиг не записан — добавь --write (цель: " + target + ")");
		return 0;
	}

	// Временный файл обязан кончаться на .json: xray выбирает формат по
	// расширению и на "config.json.new" падает с "failed to read config".
	let tmp = target + ".new.json";
	let wrote = fs.writefile(tmp, sprintf("%J", built.config) + "\n");
	if (wrote == null) {
		out("не удалось записать " + tmp + " (нет каталога?)");
		return 1;
	}
	if (system("/usr/bin/xray run -test -c '" + tmp + "' >/dev/null 2>&1") != 0) {
		out("конфиг не прошёл проверку xray run -test — оставил прежний");
		fs.unlink(tmp);
		return 1;
	}

	system("mv -f '" + tmp + "' '" + target + "'");
	save_state(built, diff);

	if (!a.quiet) {
		out("конфиг записан: " + target);
		for (let sec in built.sections)
			out("  секция " + sec.tag + ": узлов " + sec.nodes);
		out("новых: " + length(diff.added) + ", убрано: " + length(diff.removed));
		for (let w in warnings)
			out("внимание: " + w);
	}

	if (a.restart && !a.no_restart) {
		// Сначала снимаем tproxy: он держит DNS клиентов на xray (dnsmasq ->
		// 127.0.0.1:5353). Если оставить, observatory не сможет отрезолвить
		// probeUrl (DNS крутится через тот же xray) и балансировщик не выберет
		// узел — LAN останется без интернета. pause снимает правила, но помнит,
		// что прокси должен быть включён: его вернёт старт ниже или watchdog.
		if (a.write)
			system("/usr/lib/shoulderx/tproxy.sh pause >/dev/null 2>&1");

		// пакет xray-core не стартует без xray.enabled.enabled=1
		xray_ensure_enabled();
		let rc = system(s.restart + " >/dev/null 2>&1");
		xray_wait(true);
		if (!a.quiet)
			out("перезапуск xray: " + ((rc == 0) ? "ok" : "код " + rc));
	}

	// прозрачный прокси для LAN: включаем/выключаем вместе с конфигом
	let tport = (a.tproxy_port != null) ? a.tproxy_port : s.tproxy_port;
	if (a.write) {
		if (tport > 0) {
			// ждём, пока балансировщик выберет живой узел: включать tproxy
			// раньше — значит отдать DNS в fallbackTag (direct), а провайдер
			// отдаёт на заблокированное NXDOMAIN — «не заводится».
			let tags = [];
			for (let g in built.sections) {
				if (g.nodes > 1)
					push(tags, g.tag);
			}
			let ready = true;
			if (a.restart && !a.no_restart && length(tags) > 0) {
				ready = false;
				for (let i = 0; i < 75; i++) {
					let all = true;
					for (let tg in tags) {
						if (!balancer_ready(s.api_port, tg)) {
							all = false;
							break;
						}
					}
					if (all) {
						ready = true;
						break;
					}
					system("sleep 1");
				}
			}
			// tproxy.sh start сам ждёт ответа xray на DNS-порту (до 30 с) и
			// возвращает ошибку, если dnsmasq переключить не удалось. На первом
			// запуске балансировщику нужно время — повторяем попытку, вместо
			// «повторите apply вручную».
			let started = tproxy_start(tport, s.dns_port);
			if (!started && ready) {
				system("sleep 5");
				started = tproxy_start(tport, s.dns_port);
			}
			if (!started) {
				// правила снимаем, чтобы LAN не ушёл в мёртвый tproxy, но флаг
				// включения оставляем: watchdog поднимет прокси, когда xray оживёт
				system("/usr/lib/shoulderx/tproxy.sh pause >/dev/null 2>&1");
				out("внимание: xray ещё не отвечает на DNS-порту — правила сняты, watchdog включит прокси, когда туннель поднимется");
			} else if (!a.quiet) {
				out("прозрачный прокси LAN: 127.0.0.1:" + tport);
			}
		} else {
			system("/usr/lib/shoulderx/tproxy.sh stop >/dev/null 2>&1");
		}
	}

	return 0;
}
function job_read() {
	let t = fs.readfile(JOB_FILE);
	if (t == null)
		return null;
	try {
		return json(t);
	} catch (e) {
		return null;
	}
}
function job_write(obj) {
	fs.writefile(JOB_FILE, sprintf("%J", obj) + "\n");
}
function job_phase(name) {
	let j = job_read();
	job_write({ state: "running", started: (j != null) ? j.started : time(),
	            phase: name, rc: 0 });
}
function cmd_job(a) {
	let j = job_read();
	if (j == null)
		j = { state: "idle" };
	print(sprintf("%J", j) + "\n");
	return 0;
}
// Значения, пришедшие из LuCI аргументами, сразу пишем в uci: иначе после
// смены режима в браузере конфиг соберётся по старым настройкам.
function uci_store_args(a) {
	let c = uci.cursor();
	c.load("shoulderx");
	let changed = false;

	if (type(a.url) == "array" && length(a.url) > 0) {
		c.set("shoulderx", "settings", "subscription_url", a.url);
		changed = true;
	}
	if (a.lte_filter != null) {
		c.set("shoulderx", "settings", "lte_filter", csv(a.lte_filter));
		changed = true;
	}

	if (changed)
		c.commit("shoulderx");
}
function cmd_apply(a) {
	// --async: запускаем себя в фоне и сразу отвечаем — LuCI не ждёт таймаут
	if (a.async === true && a.worker !== true) {
		let parts = [ "apply", "--worker", "--quiet" ];
		if (a.lte_filter != null) push(parts, "--lte-filter=" + a.lte_filter);
		if (type(a.url) == "array") {
			for (let u in a.url)
				push(parts, "--url=" + u);
		}

		job_write({ state: "running", started: time(), phase: "старт", rc: 0 });
		// setsid отвязывает воркер от ssh-сессии: иначе его убивает SIGHUP
		// и в job-файле навсегда остаётся «подписка»
		system("setsid /usr/bin/shoulderx " + join(" ", parts) + " >>/tmp/shoulderx-apply.log 2>&1 &");
		out("применяю в фоне");
		return 0;
	}

	if (a.worker === true)
		job_write({ state: "running", started: time(), phase: "подписка", rc: 0 });

	uci_commit_pending();
	uci_store_args(a);
	let s = settings();

	// в журнал — с чем именно пришли: помогает понять, что прислала LuCI
	let dbg = [];
	if (a.lte_filter != null) push(dbg, "--lte=" + a.lte_filter);
	system("logger -t shoulderx 'apply " + join(" ", dbg) + " (lte=" + join(",", s.lte_filter) + ")'");

	let urls = (type(a.url) == "array" && length(a.url) > 0) ? a.url : s.urls;
	let resumed = false;
	if (length(urls) > 0) {
		// 1. подписка — напрямую (провайдер доступен без туннеля),
		//    при сетевой ошибке пробуем через уже поднятый туннель
		let r = fetch_subscription(s, urls);
		if (r.status == "error" && xray_running()) {
			let r2 = fetch_subscription(s, urls, s.socks_port);
			if (r2.status != "error")
				r = r2;
			else if (!a.quiet)
				out("подписка: напрямую " + r.error + "; через туннель " + r2.error);
		}

		if (!a.quiet) {
			for (let one in r.results) {
				let mark = (one.status == "active") ? "[ok]  " :
					((one.status == "expired") ? "[--]  " : "[!!]  ");
				out(mark + one.url + " — " +
					((one.status == "active")
						? (one.size + " байт")
						: one.error));
			}
		}

		if (r.status == "expired") {
			let st = suspend_vpn(r);
			out(st.message);
			if (a.worker === true)
				job_write({ state: "done",
					started: (job_read() != null) ? job_read().started : time(),
					phase: "подписка истекла", rc: 0, message: st.message,
					subscription_status: "expired", finished: time() });
			return 0;
		}

		if (r.status == "error") {
			if (is_suspended()) {
				// Уже на паузе: сеть/панель недоступны — не рискуем поднимать
				// туннель, но и не снимаем паузу. Продолжаем проверять.
				let prev = read_sub_state();
				let msg = subscription_message(r);
				if (prev != null) {
					prev.status = "error";
					prev.message = msg;
					prev.checked = time();
					prev.results = result_rows(r.results);
					write_sub_state(prev);
				}
				out(msg + " VPN остаётся выключенным.");
				if (a.worker === true)
					job_write({ state: "done",
						started: (job_read() != null) ? job_read().started : time(),
						phase: "ошибка проверки подписки", rc: 1, message: msg,
						subscription_status: "error", finished: time() });
				return 1;
			}
			write_sub_state({
				status: "error", message: subscription_message(r),
				reason: r.reason, grace: false, expire: r.expire,
				checked: time(), suspended: false,
				results: result_rows(r.results)
			});
			out("подписки не скачались (" + r.error + ") — собираю из кэша");
		} else if (r.status == "active") {
			// Подписка снова активна (или была активной): если стояла пауза,
			// возвращаем автозапуск и снимаем флаг. Дальше обычный gen поднимет
			// xray и tproxy.
			if (is_suspended())
				resumed = resume_vpn();
			write_sub_state({
				status: "active", message: "", reason: "", grace: false,
				expire: r.expire, checked: time(), suspended: false,
				results: result_rows(r.results)
			});
		}
	} else if (is_suspended()) {
		let st = read_sub_state();
		let msg = (st != null && st.message != null && st.message != "")
			? st.message
			: "Подписка истекла — VPN выключен.";
		out(msg);
		if (a.worker === true)
			job_write({ state: "done",
				started: (job_read() != null) ? job_read().started : time(),
				phase: "подписка истекла", rc: 0, message: msg,
				subscription_status: "expired", finished: time() });
		return 0;
	}

	// 2. geo-файлы — только через туннель: для этого поднимаем bootstrap
	if (geo_need(s)) {
		let boot = {};
		for (let k in a)
			boot[k] = a[k];
		boot.write = true;
		boot.restart = true;
		boot.no_geo = true;
		boot.quiet = true;

		if (!a.quiet)
			out("geo нет или устарели — поднимаю туннель, чтобы их скачать");
		cmd_gen(boot);
		wait_ready(s, [ "auto" ]);

		if (a.worker === true)
			job_phase("geo");

		let gr = geo_download(s, s.socks_port);
		if (!gr.ok)
			gr = geo_download(s, 0);
		if (!a.quiet)
			out(gr.ok ? ("geo обновлены" + ((gr.sizes != null) ? (": " + join(", ", gr.sizes)) : ""))
			          : ("geo не скачались: " + gr.error));
	}

	let g = {};
	for (let k in a)
		g[k] = a[k];
	g.write = true;
	if (!a.no_restart)
		g.restart = true;

	if (a.worker === true)
		job_phase("конфиг и перезапуск");

	let rc = cmd_gen(g);
	if (rc == 0 && resumed)
		system("logger -t shoulderx 'подписка активна: туннель возвращён'");
	if (a.worker === true)
		job_write({ state: "done", started: (job_read() != null) ? job_read().started : time(),
		            phase: (rc == 0) ? "готово" : "ошибка", rc: rc, finished: time() });
	return rc;
}
function read_state() {
	let t = fs.readfile(STATE);
	if (t == null)
		return null;
	return json(t);
}

// ── пауза VPN при истёкшей подписке ────────────────────────────────────────
// Fast4G после окончания подписки выдаёт grace-период: в подписке остаётся
// один сервер, через который работает только Telegram. Для роутера это не
// рабочий VPN: туннель гасим, маршрутизацию снимаем (LAN идёт напрямую), а
// cron продолжает проверять подписку. Как только вернутся все серверы,
// apply снова включит xray и tproxy.

// ── автообновление самого shoulderX ────────────────────────────────────────
// Обновление качается ЧЕРЕЗ ТУННЕЛЬ (socks рядом), затем ставится локально:
// в релизе лежит архив shoulderx-<версия>-<apk|ipk>.tar.gz с пакетами и
// geo-файлами, поэтому установка офлайн и без повторных запросов.

function ver_parts(v) {
	let out = [];
	for (let x in split("" + v, "."))
		push(out, int(x));
	return out;
}

function ver_gt(a, b) {
	let pa = ver_parts(a), pb = ver_parts(b);
	for (let i = 0; i < 3; i++) {
		let x = (i < length(pa)) ? pa[i] : 0;
		let y = (i < length(pb)) ? pb[i] : 0;
		if (x > y) return true;
		if (x < y) return false;
	}
	return false;
}

function installed_version() {
	let v = fs.readfile("/usr/lib/shoulderx/version");
	if (v == null)
		return "0.0.0";
	v = trim(v);
	let i = index(v, "-r");
	return (i > 0) ? substr(v, 0, i) : v;
}

// curl через туннель (если socks поднят), иначе напрямую; при неудаче — зеркала
function gh_fetch(s, url, out_file) {
	let px = "";
	if (s.socks_port > 0 && trim(fetchmod.cmd_out("pidof xray")) != "")
		px = "-x socks5h://127.0.0.1:" + s.socks_port + " ";
	let o = (out_file != null) ? ("-o '" + out_file + "'") : "";
	let cmd = "curl -sS -m 40 --connect-timeout 8 " + px;
	if (out_file != null)
		return fetchmod.cmd_out(cmd + " " + o + " -w '%{http_code}' '" + url + "'");

	let body = fetchmod.cmd_out(cmd + " '" + url + "'");
	if (trim(body) != "")
		return body;
	body = fetchmod.cmd_out("curl -sS -m 40 '" + url + "'");
	if (trim(body) != "")
		return body;
	for (let m in MIRRORS_GITHUB) {
		body = fetchmod.cmd_out("curl -sS -m 40 '" + m + url + "'");
		if (trim(body) != "")
			return body;
	}
	return "";
}

function cmd_selfupdate(a) {
	let s = settings();
	let cur = installed_version();
	let quiet = (a.quiet === true);

	let api = "https://api.github.com/repos/" + REPO_SLUG + "/releases/latest";
	let body = gh_fetch(s, api);
	let mm = match(body, /"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)"/);
	let tag = (mm != null) ? mm[1] : "";
	if (tag == "") {
		if (!quiet)
			out("не удалось узнать последнюю версию (нет связи ни напрямую, ни через туннель)");
		return 3;
	}

	let latest = (substr(tag, 0, 1) == "v") ? substr(tag, 1) : tag;
	if (!ver_gt(latest, cur)) {
		if (!quiet)
			out("установлена последняя версия " + cur);
		return 0;
	}

	if (!quiet)
		out("доступна " + latest + " (установлена " + cur + ")");

	if (a.check === true) {
		out(latest);
		return 0;
	}

	let ext = (fetchmod.cmd_out("command -v apk") != "") ? "apk" : "ipk";
	let name = "shoulderx-" + latest + "-" + ext + ".tar.gz";
	let base = "https://github.com/" + REPO_SLUG + "/releases/download/" + tag + "/";

	let dir = "/tmp/shoulderx-update";
	system("rm -rf " + dir + " && mkdir -p " + dir);

	if (!quiet)
		out("качаю " + name + " через туннель");
	let code = gh_fetch(s, base + name, dir + "/pkg.tar.gz");
	if (code != "200") {
		out("не скачался архив обновления (" + code + ")");
		return 4;
	}

	let sums = gh_fetch(s, base + "SHA256SUMS");
	let want = "";
	for (let line in split(sums, "\n")) {
		let parts = split(trim(line), " ");
		if (length(parts) >= 2 && parts[length(parts) - 1] == name)
			want = parts[0];
	}
	if (want != "") {
		let have = trim(fetchmod.cmd_out("sha256sum " + dir + "/pkg.tar.gz | cut -d' ' -f1"));
		if (have != want) {
			out("sha256 не совпал — обновление отменено");
			return 5;
		}
	}

	if (system("tar -xzf " + dir + "/pkg.tar.gz -C " + dir + " >/dev/null 2>&1") != 0) {
		out("не удалось распаковать архив");
		return 6;
	}

	let files = "";
	for (let f in split(trim(fetchmod.cmd_out("ls " + dir)), "\n"))
		push(files, dir + "/" + f);

	let rc;
	if (ext == "apk")
		rc = system("apk add --allow-untrusted " + dir + "/*.apk >/dev/null 2>&1");
	else
		rc = system("opkg install " + dir + "/*.ipk >/dev/null 2>&1");
	if (rc != 0) {
		out("установка пакетов не прошла");
		return 7;
	}

	// geo-файлы из архива (если приложены) — чтобы списки были ровно из релиза
	if (fs.stat(dir + "/geoip.dat") != null && fs.stat(dir + "/geoip.dat").size > 1000)
		system("cp -f " + dir + "/geoip.dat " + s.geo_dir + "/geoip.dat");
	if (fs.stat(dir + "/geosite.dat") != null && fs.stat(dir + "/geosite.dat").size > 1000)
		system("cp -f " + dir + "/geosite.dat " + s.geo_dir + "/geosite.dat");

	// конфиг пересобираем новым кодом и перезапускаем xray без сети
	system("/usr/bin/shoulderx gen --write --quiet >/dev/null 2>&1");
	system("/usr/bin/shoulderx schedule >/dev/null 2>&1");
	// на паузе по истёкшей подписке xray не поднимаем: gen вернул ошибку,
	// а рестарт здесь обошёл бы запрет и запустил старый конфиг
	if (a.no_restart !== true && !is_suspended())
		system("/etc/init.d/xray restart >/dev/null 2>&1");

	system("rm -rf " + dir);
	system("logger -t shoulderx 'selfupdate: " + cur + " -> " + latest + "'");
	out("обновлено: " + cur + " → " + latest);
	return 0;
}

function cmd_status(a) {

	let s = settings();
	let state = read_state();
	let sub = read_sub_state();
	let st = {
		mode: MODE,
		socks_port: s.socks_port,
		http_port: s.http_port,
		config: s.out,
		cache_bytes: file_size(SUB_CACHE),
		config_bytes: file_size(s.out),
		nodes: 0,
		running: false,
		updated: (state != null) ? state.updated : null,
		sections: (state != null) ? state.sections : [],
		added: (state != null) ? state.added : [],
		removed: (state != null) ? state.removed : [],
		subscription_status: (sub != null && sub.status != null) ? sub.status : "",
		subscription_message: (sub != null && sub.message != null) ? sub.message : "",
		subscription_checked: (sub != null) ? sub.checked : null,
		subscription_expire: (sub != null) ? sub.expire : 0,
		suspended: is_suspended()
	};

	let text = fs.readfile(s.out);
	if (text != null) {
		let c = json(text);
		if (type(c) == "object" && type(c.outbounds) == "array") {
			for (let o in c.outbounds) {
				let tag = (o.tag != null) ? "" + o.tag : "";
				if (tag != "direct" && tag != "block")
					st.nodes++;
			}
		}
	}

	st.running = (fetchmod.cmd_out("pidof xray") != "");

	if (a.json) {
		print(sprintf("%J", st) + "\n");
		return 0;
	}

	out("socks 127.0.0.1:" + st.socks_port +
		((st.http_port > 0) ? (", http 127.0.0.1:" + st.http_port) : ""));
	if (length(st.sections) > 0) {
		let parts = [];
		for (let sec in st.sections)
			push(parts, sec.tag + ": " + sec.nodes + " узлов");
		out("секции: " + join("; ", parts));
	}
	out("подписка: " + ((st.cache_bytes >= 0) ? ("кэш " + st.cache_bytes + " байт") : "не скачана"));
	if (st.suspended)
		out(st.subscription_message != "" ? st.subscription_message
			: "Подписка истекла — VPN выключен, интернет идёт напрямую.");
	else if (st.subscription_status == "error")
		out(st.subscription_message != "" ? st.subscription_message
			: "Не удалось проверить подписку.");
	out("конфиг: " + st.config + " (" + ((st.config_bytes >= 0) ? (st.config_bytes + " байт, узлов " + st.nodes) : "нет") + ")");
	if (length(st.added) > 0)
		out("добавлены в этот раз: " + join(",", st.added));
	if (length(st.removed) > 0)
		out("убраны в этот раз: " + join(",", st.removed));
	out("xray: " + (st.running ? "работает" : "не запущен"));
	return 0;
}
function interval_minutes(iv) {
	iv = "" + iv;
	if (length(iv) > 1 && substr(iv, length(iv) - 1) == "h")
		return int(substr(iv, 0, length(iv) - 1)) * 60;
	if (length(iv) > 1 && substr(iv, length(iv) - 1) == "m")
		return int(substr(iv, 0, length(iv) - 1));
	return 360;
}
function cmd_schedule(off) {
	let s = settings();
	let enabled = off ? false : s.schedule;

	let cur = fs.readfile(CRONTAB);
	let lines = (cur == null) ? [] : split(cur, "\n");
	let kept = [];
	for (let l in lines) {
		if (trim(l) == "")
			continue;
		if (index(l, "/usr/bin/shoulderx") >= 0)
			continue;
		push(kept, l);
	}

	if (enabled) {
		let mins = interval_minutes(s.interval);
		let spec;
		if (mins <= 60)
			spec = "*/" + mins + " * * * *";
		else
			spec = "0 */" + int(mins / 60) + " * * *";
		push(kept, spec + " /usr/bin/shoulderx apply --quiet");
	}

	// автообновление самого shoulderX — раз в сутки ночью
	if (s.auto_update === true)
		push(kept, "17 4 * * * /usr/bin/shoulderx selfupdate --quiet");

	ensure_dir("/etc/crontabs");
	let body = "";
	for (let l in kept)
		body += l + "\n";
	fs.writefile(CRONTAB, body);
	system("/etc/init.d/cron restart >/dev/null 2>&1");

	out(enabled ? ("cron: каждые " + s.interval) : "cron: выключен");
	return 0;
}
// Куда уйдёт домен по текущему конфигу: "tunnel" | "direct" | "?".
// Повторяет порядок правил Xray: первое совпадение выигрывает, правило без
// доменов и IP — это catch-all в конце.
function route_for(domain, cfg) {
	let rules = null;
	if (type(cfg) == "object" && type(cfg.routing) == "object")
		rules = cfg.routing.rules;
	if (type(rules) != "array")
		return "?";

	let dom = lc("" + domain);

	for (let r in rules) {
		if (type(r) != "object")
			continue;

		// Правила для конкретного входа (api-in → api) клиентский трафик не
		// описывают — иначе они выглядят как catch-all и «уводят в туннель» всё.
		if (r.inboundTag != null)
			continue;

		if (type(r.domain) == "array") {
			for (let d in r.domain) {
				d = "" + d;
				if (substr(d, 0, 7) != "domain:")
					continue;
				let suffix = lc(substr(d, 7));
				let hit = (dom == suffix) ||
					(length(dom) > length(suffix) &&
					 substr(dom, length(dom) - length(suffix) - 1) == "." + suffix);
				if (hit)
					return (r.outboundTag == "direct") ? "direct" : "tunnel";
			}
			continue;
		}

		// правило без условий по домену/IP — общий случай
		if (r.domain == null && r.ip == null) {
			if (r.balancerTag != null)
				return "tunnel";
			if (r.outboundTag == "direct")
				return "direct";
			if (r.outboundTag != null)
				return "tunnel";
		}
	}
	return "?";
}
// curl отдаёт секунды "1.234567"; double() в этой сборке ucode нет, считаем сами.
function seconds_to_ms(str) {
	let s = trim("" + str);
	let dot = index(s, ".");
	let sec = 0, frac = 0;
	if (dot < 0) {
		sec = int(s);
	} else {
		sec = (dot > 0) ? int(substr(s, 0, dot)) : 0;
		let f = substr(s, dot + 1) + "000";
		frac = int(substr(f, 0, 3));
	}
	return sec * 1000 + frac;
}
function read_result(path) {
	let s = fs.readfile(path);
	if (s == null)
		return { ok: false, code: "000", ms: 0 };
	let parts = split(trim("" + s), " ");
	let code = (length(parts) > 0) ? parts[0] : "000";
	let ms = (length(parts) > 1) ? seconds_to_ms(parts[1]) : 0;
	// 403/451 — это тоже «не работает»: именно так отвечает Cloudflare, когда
	// сервис блокирует страну/адрес ноды (ChatGPT через заблокированную ноду).
	let d = substr("" + code, 0, 1);
	let ok = (d == "2" || d == "3");
	return { ok: ok, code: code, ms: ms };
}
// Проверка сервисов: и через туннель (socks xray, как ходят клиенты), и напрямую.
// Все запросы запускаются параллельно одним sh, чтобы уложиться в один таймаут.
function run_checks(svcs, proxy_port) {
	// rand() в этой сборке ucode нет, pid оболочки достаточно для уникальности
	let dir = "/tmp/.shoulderx.check." + time() + "." + fetchmod.cmd_out("echo $$");
	ensure_dir(dir);

	let script = "cd '" + dir + "' 2>/dev/null\n";
	for (let i = 0; i < length(svcs); i++) {
		let d = svcs[i].domain;
		// РФ-сервисы через туннель не проверяем — они туда и не должны ходить
		if (svcs[i].tunnel != false)
			script += "curl -x socks5h://127.0.0.1:" + proxy_port + " -m " + CHECK_TIMEOUT +
				" -s -o /dev/null -w '%{http_code} %{time_total}' 'https://" + d + "/' > t" + i + " 2>/dev/null &\n";
		script += "curl -m " + CHECK_TIMEOUT +
			" -s -o /dev/null -w '%{http_code} %{time_total}' 'https://" + d + "/' > d" + i + " 2>/dev/null &\n";
	}
	script += "wait\n";

	system("sh -c '" + replace(script, "'", "'\\''") + "' >/dev/null 2>&1");

	let res = [];
	for (let i = 0; i < length(svcs); i++) {
		let via = (svcs[i].tunnel != false)
			? read_result(dir + "/t" + i)
			: { ok: false, code: "", ms: 0, skipped: true };
		push(res, { via: via, direct: read_result(dir + "/d" + i) });
	}

	system("rm -rf '" + dir + "' >/dev/null 2>&1");
	return res;
}
// В geo-режиме маршрут определяют бинарные списки RoscomVPN: заранее по
// конфигу его не посчитать, поэтому проверяем оба пути и смотрим, что вышло.
function cfg_geo_mode(cfg) {
	if (type(cfg) != "object" || type(cfg.routing) != "object")
		return false;
	let rules = cfg.routing.rules;
	if (type(rules) != "array")
		return false;
	for (let r in rules) {
		if (type(r) != "object" || type(r.domain) != "array")
			continue;
		for (let d in r.domain) {
			if (substr("" + d, 0, 4) == "ext:")
				return true;
		}
	}
	return false;
}
function cmd_check(a) {
	let s = settings();
	let cfg = json(fs.readfile(s.out) || "null");
	let geo = cfg_geo_mode(cfg);
	let svcs = [];

	for (let sv in SERVICES) {
		if (a.group != null && a.group != "all" && sv.group != a.group)
			continue;
		push(svcs, { group: sv.group, name: sv.name, domain: sv.domain,
		             route: geo ? "geo" : route_for(sv.domain, cfg),
		             // РФ-сервисы проверяем только напрямую (кроме geo-режима)
		             tunnel: geo ? true : (sv.group != "ru") });
	}
	if (length(svcs) == 0) {
		out("нет сервисов для группы " + a.group);
		return 1;
	}

	let results = run_checks(svcs, s.socks_port);
	let rows = [];
	let failed = 0;

	for (let i = 0; i < length(svcs); i++) {
		let sv = svcs[i];
		let via = results[i].via;
		let dir = results[i].direct;
		// РФ-сервисы должны открываться напрямую — их и проверяем только так.
		// Прокси-сервисы — тем путём, которым пойдут по текущему конфигу.
		let ok = (sv.route == "geo") ? via.ok : (sv.tunnel ? ((sv.route == "direct") ? dir.ok : via.ok) : dir.ok);
		if (!ok)
			failed++;
		push(rows, {
			group: sv.group, name: sv.name, domain: sv.domain, route: sv.route,
			ok: ok,
			via_skipped: (via.skipped === true),
			via_code: via.code, via_ms: via.ms,
			direct_code: dir.code, direct_ms: dir.ms
		});
	}

	if (a.json) {
		print(sprintf("%J", { ts: time(), mode: MODE, rows: rows, failed: failed }) + "\n");
		return (failed > 0) ? 1 : 0;
	}

	for (let r in rows) {
		let mark = r.ok ? "[ok]  " : "[!!]  ";
		let via_s = r.via_skipped ? "не проверяется" :
			(r.via_code + ((r.via_ms > 0) ? ("/" + r.via_ms + "мс") : ""));
		let route_s = (r.route == "geo") ? "по спискам" : r.route;
		print(sprintf("%s%-14s %-22s маршрут: %-7s туннель: %-14s напрямую: %s\n",
			mark, r.name, r.domain, route_s, via_s,
			r.direct_code + ((r.direct_ms > 0) ? ("/" + r.direct_ms + "мс") : "")));
	}
	out(failed == 0 ? "все сервисы отвечают" : ("не отвечают: " + failed));
	return (failed > 0) ? 1 : 0;
}
// TCP-время до узла (DNS + connect) — «пинг» для плиток, как в podkop.
function ping_nodes(nodes) {
	let dir = "/tmp/.shoulderx.ping." + time() + "." + fetchmod.cmd_out("echo $$");
	ensure_dir(dir);

	let script = "cd '" + dir + "' 2>/dev/null\n";
	for (let i = 0; i < length(nodes); i++)
		script += "curl -s -o /dev/null -m 5 -w '%{time_connect}' 'http://" + nodes[i].server + ":" +
			nodes[i].port + "/' > p" + i + " 2>/dev/null &\n";
	script += "wait\n";
	system("sh -c '" + replace(script, "'", "'\\''") + "' >/dev/null 2>&1");

	let ms = [];
	for (let i = 0; i < length(nodes); i++) {
		let r = fs.readfile(dir + "/p" + i);
		push(ms, (r == null) ? 0 : seconds_to_ms(r));
	}
	system("rm -rf '" + dir + "' >/dev/null 2>&1");
	return ms;
}
function cmd_nodes(a) {
	let s = settings();
	if (is_suspended()) {
		let sub = read_sub_state();
		let msg = (sub != null && sub.message != null && sub.message != "")
			? sub.message
			: "Подписка истекла — серверы недоступны, VPN выключен.";
		if (a.json) {
			print(sprintf("%J", { ts: time(), suspended: true, message: msg, sections: [] }) + "\n");
			return 0;
		}
		out(msg);
		return 0;
	}
	let st = read_state();
	let details = (st != null && type(st.details) == "array") ? st.details : [];

	// state.json мог остаться от прежнего конфига — тогда берём узлы из конфига.
	if (length(details) == 0) {
		let cfg = json(fs.readfile(s.out) || "null");
		details = node_details(cfg);
	}

	if (length(details) == 0) {
		out("в конфиге нет узлов — сначала shoulderx apply");
		return 1;
	}

	let ms = ping_nodes(details);
	let sections = [], seen = {}, selected = {};

	for (let i = 0; i < length(details); i++) {
		let d = details[i];
		if (selected[d.section] == null && s.api_port > 0)
			selected[d.section] = balancer_selected(s.api_port, d.section);
		if (seen[d.section] == null) {
			seen[d.section] = true;
			push(sections, { tag: d.section, nodes: [] });
		}
		d.ms = ms[i];
		d.selected = (selected[d.section] == d.tag);
		push(sections[length(sections) - 1].nodes, d);
	}

	if (a.json) {
		print(sprintf("%J", { ts: time(), sections: sections }) + "\n");
		return 0;
	}

	for (let sec in sections) {
		out("секция " + sec.tag + " (" + length(sec.nodes) + "):");
		for (let n in sec.nodes)
			print(sprintf("  %s %-8s %-42s %-18s %s\n",
				n.selected ? "[*]" : "[ ]", n.tag, n.endpoint, n.net,
				(n.ms > 0) ? (n.ms + "мс") : "—"));
	}
	return 0;
}
// Состояние сервиса: автозапуск (симлинк в /etc/rc.d) и запущенный процесс.
function xray_autostart(init) {
	let out_s = fetchmod.cmd_out("ls /etc/rc.d/S*xray 2>/dev/null");
	return (trim(out_s) != "");
}
function cmd_state(a) {
	let s = settings();
	let pid = trim(fetchmod.cmd_out("pidof xray"));
	let sub = read_sub_state();
	let st = {
		autostart: xray_autostart(s.init),
		running: (pid != ""),
		pid: pid,
		init: s.init,
		suspended: is_suspended(),
		subscription_status: (sub != null && sub.status != null) ? sub.status : "",
		subscription_message: (sub != null && sub.message != null) ? sub.message : ""
	};

	if (a.json) {
		print(sprintf("%J", st) + "\n");
		return 0;
	}

	out("автозапуск: " + (st.autostart ? "включён" : "выключен"));
	out("xray: " + (st.running ? ("работает, pid " + st.pid) : "остановлен"));
	if (st.suspended)
		out(st.subscription_message != "" ? st.subscription_message
			: "Подписка истекла — VPN выключен, интернет идёт напрямую.");
	return 0;
}
function cmd_autostart(a) {
	let s = settings();
	let what = (ARGV[1] != null) ? ARGV[1] : "";

	if ((what == "on" || what == "1") && is_suspended()) {
		let sub = read_sub_state();
		out((sub != null && sub.message != null && sub.message != "")
			? sub.message
			: "Подписка истекла — VPN выключен.");
		return 1;
	}

	if (what == "on" || what == "1")
		system(s.init + " enable >/dev/null 2>&1");
	else if (what == "off" || what == "0")
		system(s.init + " disable >/dev/null 2>&1");
	else {
		out("usage: shoulderx autostart on|off");
		return 2;
	}

	let st = { autostart: xray_autostart(s.init), running: (trim(fetchmod.cmd_out("pidof xray")) != "") };
	if (a.json) {
		print(sprintf("%J", st) + "\n");
		return 0;
	}
	out("автозапуск: " + (st.autostart ? "включён" : "выключен"));
	return 0;
}
function cmd_service(a) {
	let s = settings();
	let what = (ARGV[1] != null) ? ARGV[1] : "";

	if ((what == "start" || what == "on") && is_suspended()) {
		let sub = read_sub_state();
		out((sub != null && sub.message != null && sub.message != "")
			? sub.message
			: "Подписка истекла — VPN выключен.");
		return 1;
	}

	if (what == "start" || what == "on") {
		xray_ensure_enabled();
		system(s.init + " start >/dev/null 2>&1");
		xray_wait(true);
	} else if (what == "stop" || what == "off") {
		// сначала снимаем правила tproxy, иначе LAN останется без интернета
		system("/usr/lib/shoulderx/tproxy.sh stop >/dev/null 2>&1");
		system(s.init + " stop >/dev/null 2>&1");
		xray_wait(false);
	} else {
		out("usage: shoulderx service start|stop");
		return 2;
	}

	let st = { autostart: xray_autostart(s.init), running: (trim(fetchmod.cmd_out("pidof xray")) != "") };
	if (a.json) {
		print(sprintf("%J", st) + "\n");
		return 0;
	}
	out("xray: " + (st.running ? "работает" : "остановлен"));
	return 0;
}
// Прозрачный прокси для LAN: start/stop/status/confirm, реализация в tproxy.sh.
function cmd_tproxy(a) {
	let s = settings();
	let what = (ARGV[1] != null) ? ARGV[1] : "status";
	let env = "SHOULDERX_TPROXY_PORT=" + ((s.tproxy_port > 0) ? s.tproxy_port : 12345) + " ";
	let sh = "/usr/lib/shoulderx/tproxy.sh";

	if (what == "start") {
		if (is_suspended()) {
			let sub = read_sub_state();
			out((sub != null && sub.message != null && sub.message != "")
				? sub.message
				: "Подписка истекла — VPN выключен.");
			return 1;
		}
		let safe = (a.safe != null) ? (" --safe=" + a.safe) : "";
		system(env + sh + " start" + safe);
	} else if (what == "stop") {
		system(sh + " stop");
	} else if (what == "confirm") {
		system(sh + " confirm");
	} else {
		system(env + sh + " status");
	}
	return 0;
}

// --- импорт подписки с телефона (Fast4G pairing) ---------------------------
//
// `shoulderx pair` печатает инвайт для QR и пишет одноразовый токен;
// `shoulderx pair --status` — состояние (waiting/done/expired) для LuCI.
// Сам приём — CGI на LAN-адресе роутера (uhttpd из init.d/shoulderx-pair).
function conf_get(sec, opt) {
	let c = uci.cursor();
	c.load("shoulderx");
	let v = c.get("shoulderx", sec, opt);
	return (v == null) ? "" : "" + v;
}
function lan_ip() {
	let c = uci.cursor();
	c.load("network");
	let ip = c.get("network", "lan", "ipaddr");
	if (ip == null || "" + ip == "")
		return "192.168.1.1";
	ip = "" + ip;
	let slash = index(ip, "/");
	if (slash >= 0)
		ip = substr(ip, 0, slash);
	return ip;
}
function pair_port() {
	let p = int(conf_get("settings", "pair_port"));
	return (p > 0) ? p : PAIR_PORT;
}
function pair_token() {
	let t = "";
	for (let i = 0; i < 2; i++)
		t += replace(trim("" + fs.readfile("/proc/sys/kernel/random/uuid")), "-", "");
	return substr(t, 0, 48);
}
// QR рисует qrencode (пакет из фида). Нет его — отдаём null, LuCI покажет
// инвайт текстом: сам импорт работает и без картинки.
function qr_svg(text) {
	if (system("command -v qrencode >/dev/null 2>&1") != 0)
		return null;
	let p = fs.popen("qrencode -t SVG -o - -m 2 -s 5 '" + text + "' 2>/dev/null");
	if (p == null)
		return null;
	let svg = p.read("all");
	p.close();
	if (svg == null || length(trim("" + svg)) == 0)
		return null;
	svg = "" + svg;
	// LuCI вставляет ответ в innerHTML: XML-пролог и комментарий qrencode там
	// лишние, оставляем только сам <svg>
	let at = index(svg, "<svg");
	if (at > 0)
		svg = substr(svg, at);
	return svg;
}
function pair_status(a) {
	let st = null;
	let raw = fs.readfile(PAIR_FILE);
	if (raw != null) {
		try { st = json(raw); } catch (e) { st = null; }
	}
	let done = fs.readfile(PAIR_DONE);
	let state = "idle";
	let url = "";
	if (done != null && trim("" + done) != "") {
		state = "done";
		url = trim("" + done);
	} else if (st != null) {
		if (st.expires != null && time() > st.expires)
			state = "expired";
		else
			state = "waiting";
	}
	if (a.json === true) {
		let res = { state: state, url: url,
		            expires: (st != null) ? st.expires : 0,
		            host: (st != null) ? st.host : "",
		            port: (st != null) ? st.port : 0 };
		print(sprintf("%J", res) + "\n");
	} else {
		out(state + ((url != "") ? (": " + url) : ""));
	}
	return 0;
}
function cmd_pair(a) {
	if (a.status === true)
		return pair_status(a);

	let token = pair_token();
	let ip = lan_ip();
	let port = pair_port();
	let ttl = (a.ttl != null && a.ttl > 0) ? a.ttl : PAIR_TTL;
	let uri = "fast4g://pair?host=" + ip + ":" + port + "&token=" + token;

	let st = { token: token, host: ip, port: port, uri: uri,
	           created: time(), expires: time() + ttl };
	fs.writefile(PAIR_FILE, sprintf("%J", st) + "\n");
	fs.unlink(PAIR_DONE);

	let svg = qr_svg(uri);
	if (a.json === true) {
		let res = { uri: uri, host: ip, port: port, token: token,
		            ttl: ttl, expires: st.expires, svg: svg };
		print(sprintf("%J", res) + "\n");
	} else {
		out(uri);
		if (svg == null)
			out("qrencode не установлен — QR не нарисовать (opkg install qrencode)");
	}
	return 0;
}

let cmd = ARGV[0] || "help";
let a = parse_args(ARGV);

if (cmd == "fetch") {
	exit(cmd_fetch(a));
} else if (cmd == "list") {
	exit(cmd_list(a));
} else if (cmd == "gen") {
	exit(cmd_gen(a));
} else if (cmd == "apply") {
	exit(cmd_apply(a));
} else if (cmd == "check") {
	exit(cmd_check(a));
} else if (cmd == "nodes") {
	exit(cmd_nodes(a));
} else if (cmd == "state") {
	exit(cmd_state(a));
} else if (cmd == "autostart") {
	exit(cmd_autostart(a));
} else if (cmd == "service") {
	exit(cmd_service(a));
} else if (cmd == "tproxy") {
	exit(cmd_tproxy(a));
} else if (cmd == "geo") {
	exit(cmd_geo(a));
} else if (cmd == "selfupdate") {
	exit(cmd_selfupdate(a));
} else if (cmd == "job") {
	exit(cmd_job(a));
} else if (cmd == "pair") {
	exit(cmd_pair(a));
} else if (cmd == "status") {
	exit(cmd_status(a));
} else if (cmd == "schedule") {
	exit(cmd_schedule(ARGV[1] == "off"));
} else {
	print("usage: shoulderx <fetch|list|gen|apply|check|nodes|state|autostart|service|tproxy|geo|status|schedule|pair>\n" +
	      "       [--url=..] [--file=..] [--group=proxy|ru|all]\n" +
	      "       [--socks-port=20180] [--http-port=0] [--api-port=20190] [--tproxy-port=12345]\n" +
	      "       [--no-geo] [--out=FILE] [--write] [--restart] [--json] [--quiet]\n" +
	      "       [--safe=SEC] [--direct] [--ttl=SEC] [--status]\n" +
	      "       autostart on|off, service start|stop, tproxy start|stop|status|confirm,\n" +
	      "       geo [--direct], schedule off, pair [--json|--status]\n");
	exit(2);
}
