// xray.uc — разбор подписки и сборка конфига Xray.
//
// Подписка Remnawave для Happ — это массив готовых Xray-конфигов, по одному на
// группу серверов (LTE, WiFi ❯ Россия, WiFi ❯ USA, ...). Outbound'ы внутри уже
// в формате Xray, поэтому конвертировать ничего не нужно: берём их как есть,
// меняем только tag и собираем свой конфиг.
//
// Заглушка «Приложение не подходит» — два vless на 0.0.0.0:1 с нулевым uuid.
//
// Раздел (section) ровно один — как «Обход БС» в podkop:
//   auto — всё в туннель, белый список РФ напрямую (балансировщик leastPing).

'use strict';

const PROTOCOLS = [ "vless", "vmess", "trojan", "shadowsocks" ];
const SKIP_TAGS = [ "direct", "block", "dns-out", "dns", "api-out" ];

// Запасной список YouTube на случай, когда geo-файлов на роутере ещё нет:
// основной путь — ext:geosite.dat:youtube. В «Обходе БС» YouTube уходит в
// туннель до белого списка (см. build), поэтому набор нужен и здесь.
const YT_DOMAINS = [
	"domain:youtube.com", "domain:youtu.be", "domain:ytimg.com",
	"domain:youtube-nocookie.com", "domain:googlevideo.com",
	"domain:yt.be", "domain:youtubei.googleapis.com",
	"domain:youtubeembeddedplayer.googleapis.com",
	"domain:youtubekids.com", "domain:youtubegaming.com"
];

// Схема на geo-файлах fast4g.ru (одна, без режимов):
//   default: proxy, whitelist: direct, russian-block/youtube: proxy (до whitelist)


// lc() опускает только латиницу; кириллицу приводим сами, попарно по UTF-8
// (ucode работает с байтами, поэтому идём по двухбайтовым буквам).
const CYR_UP = "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ";
const CYR_LO = "абвгдеёжзийклмнопрстуфхцчшщъыьэюя";

function lower(str) {
	let s = lc("" + str);
	let out = "", i = 0;
	while (i < length(s)) {
		let pair = substr(s, i, 2);
		let k = index(CYR_UP, pair);
		if (k >= 0 && (k % 2) == 0) {
			out += substr(CYR_LO, k, 2);
			i += 2;
		} else {
			out += substr(s, i, 1);
			i += 1;
		}
	}
	return out;
}
function has(hay, needle) {
	return index(lower(hay), lower(needle)) >= 0;
}
function is_proxy(o) {
	if (type(o) != "object" || o.protocol == null)
		return false;
	if (index(PROTOCOLS, "" + o.protocol) < 0)
		return false;
	let tag = (o.tag != null) ? "" + o.tag : "";
	if (index(SKIP_TAGS, tag) >= 0)
		return false;
	return true;
}
// Похоже ли это на рабочий outbound. Xray падает на всём конфиге, если у узла
// security=reality без realitySettings, поэтому такие узлы отбрасываем заранее.
// Ключ бывает в двух полях: publicKey (старый формат) или password (новый,
// так его отдаёт панель для Xray 25+); принимаем оба.
function outbound_ok(o) {
	let ss = o.streamSettings;
	if (type(ss) != "object")
		return true;
	if ("" + ss.security != "reality")
		return true;
	let rs = ss.realitySettings;
	if (type(rs) != "object")
		return false;

	let key = rs.publicKey;
	if (key == null || key == "")
		key = rs.password;
	if (key == null || key == "")
		return false;
	if (rs.serverName == null || rs.serverName == "")
		return false;
	return true;
}
// "адрес:порт#id" — ключ дедупликации и человекочитаемый endpoint.
function endpoint(o) {
	let s = o.settings;
	if (type(s) != "object")
		return "";

	let vn = s.vnext;
	if (type(vn) == "array" && length(vn) > 0) {
		let v = vn[0];
		let id = "";
		if (type(v.users) == "array" && length(v.users) > 0 && v.users[0].id != null)
			id = "" + v.users[0].id;
		return "" + v.address + ":" + v.port + "#" + id;
	}

	let sv = s.servers;
	if (type(sv) == "array" && length(sv) > 0) {
		let v = sv[0];
		let id = (v.password != null) ? "" + v.password : "";
		return "" + v.address + ":" + v.port + "#" + id;
	}

	return "";
}
function is_stub(ep) {
	return (substr("" + ep, 0, 10) == "0.0.0.0:1#");
}
// Провайдер вместо конфига может отдать заглушку: base64 от
// vless://00000000-0000-0000-0000-000000000000@0.0.0.0:1 или короткий текст.
// Это значит «устройство не зарегистрировано» (лимит hwid), а не «нет связи».
function is_stub_payload(text) {
	if (text == null)
		return true;
	let t = trim("" + text);
	if (length(t) < 64)
		return true;
	if (substr(lc(t), 0, 16) == "dmxlc3m6ly8wmdawn")
		return true;
	if (substr(t, 0, 20) == "dmxlc3M6Ly8wMDAwMDAw")
		return true;
	if (index(t, "vless://00000000-0000-0000-0000-000000000000") >= 0)
		return true;
	return false;
}
// Признаки неактивной подписки в тексте ответа/именах профилей. Remnawave на
// истёкшую подписку отдаёт не HTTP-ошибку, а заглушку с такими remarks.
const EXPIRED_MARKERS = [
	"подписка закончилась", "подписка истекла", "подписка неактивна",
	"свяжитесь с администратором",
	// после grace Fast4G присылает хосты «Подписка закончилась» и
	// «Продление -> fast4g.ru»; второй тоже признак неактивной подписки
	"продление", "продлить", "продлите",
	"subscription expired", "subscription is expired",
	"no active subscription", "user not found", "subscription not found"
];
// Заглушка «устройство не зарегистрировано» (лимит hwid) — это не истёкшая
// подписка: туннель трогать нельзя, пользователю нужно поправить HWID.
const HWID_MARKERS = [ "приложение не подходит", "рекомендуется happ" ];
function expired_text(s) {
	if (s == null)
		return false;
	let text = lower("" + s);
	for (let m in EXPIRED_MARKERS)
		if (index(text, lower(m)) >= 0)
			return true;
	return false;
}
function hwid_text(s) {
	if (s == null)
		return false;
	let text = lower("" + s);
	for (let m in HWID_MARKERS)
		if (index(text, lower(m)) >= 0)
			return true;
	return false;
}
function has_expired_marker(text) {
	return expired_text(text);
}
function grace_text(s) {
	if (s == null)
		return false;
	// Именно одиночный grace-профиль Fast4G: «Резерв ТЕЛЕГРАММ».
	return has(s, "резерв") && (has(s, "телеграм") || has(s, "telegram"));
}

// Сколько в ответе настоящих профилей/узлов и сколько заглушек. Одиночный
// профиль «Резерв ТЕЛЕГРАММ» — это grace-период Fast4G: в подписке остаётся
// один сервер, через который работает только Telegram (expire при этом может
// быть ещё в будущем). Такой ответ нельзя считать активной подпиской
// (shoulderX должен погасить туннель).
function classify_configs(list) {
	let res = { configs: 0, real_configs: 0, real_nodes: 0, stub_configs: 0,
		reserve_configs: 0, expired_marker: false, hwid_marker: false };
	if (type(list) != "array")
		return res;

	for (let cfg in list) {
		if (type(cfg) != "object")
			continue;
		res.configs++;
		let remarks = (cfg.remarks != null) ? "" + cfg.remarks : "";
		if (expired_text(remarks)) {
			res.expired_marker = true;
			res.stub_configs++;
			continue;
		}
		if (hwid_text(remarks)) {
			res.hwid_marker = true;
			res.stub_configs++;
			continue;
		}
		let rn = 0;
		let obs = cfg.outbounds;
		if (type(obs) == "array") {
			for (let o in obs) {
				if (!is_proxy(o) || !outbound_ok(o))
					continue;
				let ot = (o.tag != null) ? "" + o.tag : "";
				if (expired_text(ot)) {
					res.expired_marker = true;
					continue;
				}
				if (hwid_text(ot)) {
					res.hwid_marker = true;
					continue;
				}
				let ep = endpoint(o);
				if (ep == "" || is_stub(ep))
					continue;
				rn++;
			}
		}
		if (rn > 0) {
			res.real_configs++;
			res.real_nodes += rn;
			if (grace_text(remarks))
				res.reserve_configs++;
		} else {
			res.stub_configs++;
		}
	}
	return res;
}
function configs(text) {
	let d;
	try {
		d = json(text);
	} catch (e) {
		return null;
	}
	if (d == null)
		return null;
	if (type(d) == "array")
		return d;
	if (type(d) == "object")
		return [ d ];
	return null;
}
// nodes_from_text(text) -> { nodes: [ { name, group, endpoint, outbound } ], error }
function nodes_from_text(text) {
	let list = configs(text);
	if (list == null)
		return { nodes: [], error: "не JSON-конфиг Xray (возможно, заглушка)" };

	let nodes = [], seen = {};

	for (let cfg in list) {
		if (type(cfg) != "object")
			continue;
		let group = (cfg.remarks != null) ? "" + cfg.remarks : "";
		if (expired_text(group) || hwid_text(group))
			continue;
		let obs = cfg.outbounds;
		if (type(obs) != "array")
			continue;
		for (let o in obs) {
			if (!is_proxy(o))
				continue;
			if (expired_text(o.tag))
				continue;
			if (!outbound_ok(o))
				continue;
			let ep = endpoint(o);
			if (ep == "" || is_stub(ep) || seen[ep] != null)
				continue;
			seen[ep] = true;
			// Имя сервера в подписке — это remarks группы; tag внутри группы
			// обычно безликий («proxy-1»), поэтому для плиток берём группу.
			let name = (group != "") ? group : ((o.tag != null) ? "" + o.tag : "");
			push(nodes, { name: name, group: group, endpoint: ep, outbound: o });
		}
	}

	return { nodes: nodes, error: "" };
}
// Совпадает ли узел с одним из фильтров (подстрока в имени группы, без учёта
// регистра). Фильтр задаётся в LuCI: «LTE» — какие группы брать в туннель.
function matches(n, filters) {
	for (let f in filters) {
		f = trim("" + f);
		if (f == "")
			continue;
		if (has(n.group, f) || has(n.name, f))
			return true;
	}
	return false;
}
function default_lte_filter(opts) {
	return (opts != null && opts.lte_filter != null && length(opts.lte_filter) > 0)
		? opts.lte_filter : [ "LTE" ];
}
// Одна секция "auto": узлы «Обхода БС» (фильтр по имени группы), балансировщик
// leastPing. Нет совпадений или пустой фильтр — берём все узлы подписки.
function split_groups(nodes, opts) {
	let picked = [];
	for (let n in nodes) {
		if (matches(n, default_lte_filter(opts)))
			push(picked, n);
	}
	if (length(picked) == 0)
		picked = nodes;
	if (length(picked) == 0)
		return [];
	return [ { tag: "auto", nodes: picked } ];
}
// Цель правила: балансировщик группы, если узлов больше одного, иначе outbound.
function target_for(g) {
	if (length(g.nodes) > 1)
		return { balancerTag: g.tag };
	return { outboundTag: g.tag + "-1" };
}
// build(opts) -> { config, nodes, sections, error }
//
// opts:
//   groups     — [ { tag: "auto", nodes } ]
//   socks_port, http_port, api_port, tproxy_port, dns_port, log_level
function build(opts) {
	let groups = opts.groups || [];
	if (length(groups) == 0)
		return { config: null, nodes: [], sections: [], error: "нет узлов для конфига" };

	let port = (opts.socks_port != null) ? opts.socks_port : 20180;
	let outs = [], balancers = [], selectors = [], meta = [], sections = [];

	for (let g in groups) {
		let tags = [];
		for (let i = 0; i < length(g.nodes); i++) {
			let n = g.nodes[i];
			let copy = json(sprintf("%J", n.outbound));
			copy.tag = g.tag + "-" + (i + 1);
			push(outs, copy);
			push(tags, copy.tag);
			push(meta, { tag: copy.tag, section: g.tag, name: n.name, endpoint: n.endpoint });
		}
		if (length(tags) > 1) {
			push(balancers, {
				tag: g.tag,
				selector: [ g.tag ],
				// если все узлы секции мертвы — пускаем напрямую: LAN без
				// интернета хуже, чем LAN без обхода
				fallbackTag: "direct",
				strategy: { type: "leastPing" }
			});
			push(selectors, g.tag);
		}
		push(sections, { tag: g.tag, nodes: length(tags), domains: length(g.domains || []) });
	}

	push(outs, { tag: "direct", protocol: "freedom", settings: {} });
	push(outs, { tag: "block", protocol: "blackhole", settings: {} });

	// Схема маршрутизации на geo-файлах fast4g.ru — одна, «Обход БС»:
	// напрямую только whitelist/private, всё остальное — в туннель.
	let rules = [];
	let geo = (opts.geo === true);
	let geo_site = (opts.geo_site != null) ? opts.geo_site : "geosite.dat";
	let geo_ip = (opts.geo_ip != null) ? opts.geo_ip : "geoip.dat";
	let site = function (tag) { return "ext:" + geo_site + ":" + tag; };
	let ipt = function (tag) { return "ext:" + geo_ip + ":" + tag; };
	let target_rule = function (tg) {
		let r = { type: "field" };
		if (tg.balancerTag != null)
			r.balancerTag = tg.balancerTag;
		else
			r.outboundTag = tg.outboundTag;
		return r;
	};

	let autog = null;
	for (let g in groups) {
		if (g.tag == "auto")
			autog = g;
	}

	// DNS-запросы из dns-in всегда через туннель: провайдер перехватывает 53-й
	// порт и на заблокированное отдаёт NXDOMAIN — с «прямым» DNS YouTube не
	// открывается вовсе.
	let dns_group = autog;
	if (geo && dns_group != null) {
		let dr = target_rule(target_for(dns_group));
		dr.inboundTag = [ "dns-in" ];
		push(rules, dr);
	}

	// белые списки мобильного интернета + приватные диапазоны — всегда напрямую
	let push_direct = function () {
		let r1 = { type: "field", outboundTag: "direct" };
		let r2 = { type: "field", outboundTag: "direct" };
		if (geo) {
			r1.domain = [ site("WHITELIST"), site("PRIVATE") ];
			r2.ip = [ ipt("WHITELIST"), ipt("PRIVATE") ];
		} else {
			r1.domain = [ "geosite:whitelist", "geosite:private" ];
			r2.ip = [ "geoip:whitelist", "geoip:private" ];
		}
		push(rules, r1);
		push(rules, r2);
	};

	// Обход БС: напрямую только белый список, остальное — в туннель.
	// Заблокированное в РФ — явно в туннель ДО белого списка: домены
	// вроде chatgpt.com живут на Cloudflare, чьи адреса есть в geoip:WHITELIST,
	// и без этого правила уходили напрямую (403).
	if (geo && autog != null) {
		let pr = target_rule(target_for(autog));
		pr.domain = [ site("RUSSIAN-BLOCK"), site("YOUTUBE") ];
		for (let d in YT_DOMAINS)
			push(pr.domain, d);
		push(rules, pr);
	}
	push_direct();
	if (autog != null) {
		let r = target_rule(target_for(autog));
		r.network = "tcp,udp";
		push(rules, r);
	} else {
		push(rules, { type: "field", network: "tcp,udp", outboundTag: "direct" });
	}

	let inbounds = [ {
		tag: "socks-in",
		listen: "127.0.0.1",
		port: port,
		protocol: "socks",
		settings: { auth: "noauth", udp: true }
	} ];

	if (opts.http_port != null && opts.http_port > 0) {
		push(inbounds, {
			tag: "http-in",
			listen: "127.0.0.1",
			port: opts.http_port,
			protocol: "http",
			settings: {}
		});
	}

	// tproxy-in: прозрачный приём LAN-трафика (nft tproxy). Sniffing нужен,
	// чтобы правила по домену работали: адрес назначения при tproxy — это
	// уже IP сервиса, а имя берём из TLS SNI / HTTP Host.
	let tproxy_port = (opts.tproxy_port != null) ? opts.tproxy_port : 0;
	if (tproxy_port > 0) {
		push(inbounds, {
			tag: "tproxy-in",
			listen: "0.0.0.0",
			port: tproxy_port,
			protocol: "dokodemo-door",
			settings: { network: "tcp,udp", followRedirect: true },
			streamSettings: { sockopt: { tproxy: "tproxy" } },
			sniffing: { enabled: true, destOverride: [ "http", "tls", "quic" ], routeOnly: false }
		});

		// DNS через туннель: у БС свой DNS, который отдаёт NXDOMAIN на
		// заблокированные домены (www.youtube.com) и уводит всё в IPv6.
		// dnsmasq спрашивает этот вход, а он уходит в туннель.
		let dns_port = (opts.dns_port != null) ? opts.dns_port : 5353;
		if (dns_port > 0) {
			push(inbounds, {
				tag: "dns-in",
				listen: "127.0.0.1",
				port: dns_port,
				protocol: "dokodemo-door",
				settings: { address: "1.1.1.1", port: 53, network: "udp,tcp" }
			});
		}
	}

	// API нужен, чтобы LuCI показывал плитки серверов: `xray api bi` отдаёт,
	// какой outbound выбрал каждый балансировщик, `statsquery` — трафик.
	let api_port = (opts.api_port != null) ? opts.api_port : 0;
	let api_rule = null;
	if (api_port > 0) {
		push(inbounds, {
			tag: "api-in",
			listen: "127.0.0.1",
			port: api_port,
			protocol: "dokodemo-door",
			settings: { address: "127.0.0.1" }
		});
		// правило API обязано стоять первым, иначе оно перехватит чужой трафик
		let with_api = [ { type: "field", inboundTag: [ "api-in" ], outboundTag: "api" } ];
		for (let r in rules)
			push(with_api, r);
		rules = with_api;
	}

	let cfg = {
		log: { loglevel: (opts.log_level != null) ? opts.log_level : "warning" },
		inbounds: inbounds,
		outbounds: outs,
		// IPIfNonMatch: если домен не поймали правилом — Xray резолвит его и
		// проверяет IP-правила (белые списки РФ по geoip)
		routing: { domainStrategy: "IPIfNonMatch", rules: rules, balancers: balancers }
	};

	if (api_port > 0)
		cfg.api = { tag: "api", services: [ "HandlerService", "RoutingService", "StatsService" ] };

	if (length(selectors) > 0) {
		cfg.observatory = {
			subjectSelector: selectors,
			// IP вместо домена: observatory не должен зависеть от DNS роутера,
			// который сам ходит через туннель (иначе deadlock на старте)
			probeUrl: "https://8.8.8.8/",
			probeInterval: "1m",
			enableConcurrency: true
		};
	}

	return { config: cfg, nodes: meta, sections: sections, error: "" };
}

return {
	nodes_from_text: nodes_from_text,
	configs_from: configs,
	split_groups: split_groups,
	build: build,
	endpoint: endpoint,
	is_stub: is_stub,
	is_stub_payload: is_stub_payload,
	matches: matches,
	expired_text: expired_text,
	hwid_text: hwid_text,
	has_expired_marker: has_expired_marker,
	grace_text: grace_text,
	classify_configs: classify_configs
};
