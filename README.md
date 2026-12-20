<p align="center">
  <a href="https://github.com/BranchSeeker/shoulderX/releases/latest"><img src="https://img.shields.io/github/v/release/BranchSeeker/shoulderX?label=release" alt="release"></a>
  <a href="https://github.com/BranchSeeker/shoulderX/actions/workflows/build.yml"><img src="https://github.com/BranchSeeker/shoulderX/actions/workflows/build.yml/badge.svg" alt="build"></a>
  <img src="https://img.shields.io/badge/OpenWrt-23.05%2B-blue" alt="OpenWrt">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="MIT">
</p>

# shoulderX

Генератор конфига **Xray** для роутера из подписки — младший брат
[shoulderkop](https://github.com/BranchSeeker/shoulderkop).

shoulderkop раскладывает узлы по секциям podkop (sing-box). shoulderX делает
другое: собирает полноценный клиентский конфиг Xray (`/etc/xray/config.json`)
из той же подписки — с балансировщиком, секцией и маршрутизацией. В комплекте
`luci-app-shoulderx`: одна страница в LuCI, как у shoulderkop.

## Зачем

Проверено на живой ноде провайдера (VLESS + REALITY + gRPC, порт 8004):

| Клиент | Результат |
|---|---|
| Xray 26.x | туннель поднимается, трафик идёт |
| sing-box 1.14.3-extended | `connection upload handshake: closed pipe` |
| sing-box 1.14.4 (официальный) | таймаут |

Часть серверов провайдера **умеет только Xray**. podkop работает на sing-box,
поэтому такие ноды для него бесполезны. shoulderX держит туннель на Xray, а
podkop (если нужен) просто ходит в его socks-порт.

## Режим и маршрут

Режим один — **«Обход БС»**: всё в туннель, напрямую только белый список РФ.

```
whitelist + private -> direct      (домены и IP)
russian-block, youtube -> proxy    (до whitelist: живут на Cloudflare)
всё остальное -> proxy (балансировщик auto)
```

Секция одна — `auto`: узлы из групп, подходящих под фильтр `lte_filter`
(по умолчанию «LTE»), в один балансировщик `leastPing`. Совпадений нет —
берутся все узлы подписки.

## Балансировщики

Как в podkop, только средствами Xray: на секцию — свой `balancer` со стратегией
`leastPing` плюс `observatory`, который раз в минуту проверяет все узлы секции
через `https://www.gstatic.com/generate_204`.

```json
"balancers": [
  { "tag": "auto", "selector": [ "auto" ], "strategy": { "type": "leastPing" }, "fallbackTag": "direct" }
]
```

Селектор матчит outbound'ы по префиксу тега, поэтому узлы секции называются
`auto-1`, `auto-2`, … Если в секции один узел, балансировщик не создаётся —
правило указывает прямо на outbound (иначе Xray не находит balancer и не
стартует).

## Синхронизация подписки

`shoulderx apply` каждый раз собирает конфиг **с нуля** из свежей подписки:

* новые серверы добавляются;
* серверы, которых больше нет в подписке, из конфига исчезают;
* в статусе видно, что именно изменилось (`added` / `removed`), это же
  показывается в LuCI.

Перед записью конфиг проверяется `xray run -test`. Если проверка не прошла,
остаётся прежний рабочий конфиг, а в консоль/LuCI уходит ошибка.

## Подписка: fast4g.ru и импорт с телефона

Подписку выдаёт сервис **[fast4g.ru](https://fast4g.ru)** — пакет её не продаёт и
не проверяет, он только собирает из ссылки конфиг Xray. Порядок:

1. зарегистрируйтесь на https://fast4g.ru и оформите подписку;
2. возьмите в личном кабинете ссылку подписки (https://…);
3. вставьте её в LuCI (**Сервисы → ShoulderX → Ссылки подписки**) — или передайте
   с телефона по QR, как описано ниже.

### Импорт с телефона (QR, приложение Fast4G)

Приложение Fast4G умеет передавать ссылку подписки на другое устройство по
локальной сети: одно устройство показывает QR, второе сканирует его и POST-ит
ссылку. shoulderX повторяет этот протокол на роутере:

* в LuCI → ShoulderX откройте блок **«Подписка с телефона (QR для приложения
  Fast4G)»** и нажмите «Показать QR»;
* на телефоне: Fast4G → Подписка → Управление устройствами → Сканировать QR;
* приложение присылает {"token":…,"subscription_url":…} на
  `http://<LAN-адрес роутера>:8474/pair`, роутер пишет ссылку в
  /etc/config/shoulderx и запускает shoulderx apply — дальше всё как обычно.

Детали: QR одноразовый и живёт 10 минут; порт слушается **только на LAN-адресе
роутера** (отдельный uhttpd из init.d/shoulderx-pair), наружу не смотрит.
Картинку рисует qrencode (пакет из фида); без него LuCI показывает приглашение
текстом — сам импорт работает. Порт меняется через
uci set shoulderx.settings.pair_port=8474 (0 — выключить приём).

Тот же протокол работает и без роутера, с телефона на телефон: приложение на
принимающем устройстве поднимает HTTP-сервер на случайном порту и ждёт POST /pair.
## Установка

Одной строкой на роутере (OpenWrt 23.05+, root):

```sh
wget -qO- https://github.com/BranchSeeker/shoulderX/releases/latest/download/shoulderx-install.sh | sh
```

Установщик сам:

1. проверяет платформу — OpenWrt, `DISTRIB_ARCH`, `apk` или `opkg`, место на диске;
2. ставит Xray нужной версии: бинарник под архитектуру из этого же релиза,
   иначе с upstream XTLS, иначе пакет из фида;
3. ставит пакеты `shoulderx` и `luci-app-shoulderx` (`.apk` для 24.10+/SNAPSHOT,
   `.ipk` для 23.x–24.10) со сверкой `SHA256SUMS`;
4. собирает конфиг: подписка напрямую → geo через туннель → туннель + tproxy.

```sh
# с подпиской сразу
wget -qO- https://github.com/BranchSeeker/shoulderX/releases/latest/download/shoulderx-install.sh \
  | sh -s -- --url='https://sub.example.com/TOKEN'
```

### Откуда берётся Xray

Установщик в режиме `auto` идёт по порядку:

1. **фид OpenWrt**, если там ровно запиненная версия (сейчас `26.10.21`) — быстро,
   штатный `/etc/init.d/xray`, обновляется вместе с прошивкой;
2. **архив из релиза shoulderX** (`xray-26.10.21-<арх>.zip`) — если в фиде другой
   версии нет или пакет не встал;
3. **upstream XTLS** с проверкой sha256;
4. фид с любой версией — последний вариант.

Принудительно: `--xray-from-release`, `--xray-from-upstream`, `--xray-from-feed`.

### Если GitHub недоступен

Установщик сам перебирает прокси-зеркала (`gh-proxy.com`, `ghfast.top`,
`ghproxy.net`) для пакетов и Xray. Сам скрипт можно взять через jsDelivr:

```sh
wget -qO- https://cdn.jsdelivr.net/gh/BranchSeeker/shoulderX@v0.7.0/installer/shoulderx-install.sh | sh
```

Своё зеркало (префикс к адресам GitHub):

```sh
… | sh -s -- --mirror=https://gh-proxy.com/
# или
SHOULDERX_MIRROR=https://gh-proxy.com/ sh shoulderx-install.sh
```

Флаги: `--lte-filter=`, `--no-tproxy`,
`--xray-from-upstream`, `--xray-from-feed`, `--no-apply`, `--dry-run`,
`--uninstall [--purge]`.

Вручную (если роутер без доступа к GitHub): скачать из релиза нужные пакеты,
положить на роутер и установить:

```sh
apk add --allow-untrusted ./shoulderx-*.apk ./luci-app-shoulderx-*.apk   # 24.10+
opkg install ./shoulderx_*.ipk ./luci-app-shoulderx_*.ipk                # 23.x–24.10
```

Порядок установки и инициализации — [docs/INSTALL.md](docs/INSTALL.md),
сборка и релиз — [docs/PACKAGING.md](docs/PACKAGING.md).

## Использование

```sh
shoulderx fetch                      # скачать подписку в /etc/shoulderx/sub.json
shoulderx list                       # что нашли, по секциям
shoulderx gen                        # собрать конфиг и показать сводку
shoulderx gen --write --restart      # записать и перезапустить xray
shoulderx apply                      # fetch + gen + write + restart
shoulderx check                      # проверить сервисы (туннель + напрямую)
shoulderx nodes                      # плитки серверов из конфига: пинг + выбранный
shoulderx status                     # секции, что добавлено/убрано, xray
```

Флаги `gen`:

```
--socks-port=20180      порт socks-инбаунда
--http-port=0           порт HTTP-прокси (0 — не поднимать)
--api-port=20190        порт локального API Xray (0 — не поднимать)
--tproxy-port=12345     порт прозрачного прокси (0 — выключить)
--lte-filter=           фильтр групп узлов (по умолчанию из uci)
--no-geo                собрать без geo-файлов (встроенный список YouTube)
--out=FILE              куда писать (по умолчанию /etc/xray/config.json)
--write                 записать (без флага только сводка)
--restart               перезапустить xray
--json                  напечатать готовый конфиг в stdout
```

## Проверка сервисов

`shoulderx check` — одна команда, чтобы увидеть, что реально работает и каким
путём идёт трафик:

```
$ shoulderx check --group=proxy
[ok]  YouTube   www.youtube.com   маршрут: tunnel  туннель: 200/534мс  напрямую: 000/7003мс
[ok]  Telegram  web.telegram.org  маршрут: tunnel  туннель: 200/912мс  напрямую: 200/970мс
...
$ shoulderx check --group=ru
[ok]  Яндекс  ya.ru  маршрут: direct  туннель: 000/7006мс  напрямую: 302/483мс
```

Каждый сервис проверяется **двумя путями** — через туннель (socks Xray, как
ходят клиенты) и напрямую, — а колонка «Маршрут» показывает, куда его отправит
текущий конфиг (совпадение с правилами `domain:` в `/etc/xray/config.json`).
Запросы идут параллельно, общий бюджет — один таймаут (7 с).

Группы: `--group=proxy` (YouTube, Telegram, ChatGPT, Instagram, X, Discord),
`--group=ru` (Яндекс, ВК, Кинопоиск, RuTube, Госуслуги, Ozon), `--group=all`.
`--json` — машинный вывод для LuCI.

Типичная картина «всё наоборот» сразу видна: у прокси-сервисов `туннель: 200`, а
`напрямую: 000`; у российских — наоборот.

## Плитки серверов

`shoulderx nodes` показывает узлы, которые сейчас лежат в конфиге, по секциям:

```
секция auto (3):
  [*] auto-1   ru01.example.net:443      tcp+reality      47мс
  [ ] auto-2   ru02.example.net:443      grpc+reality     98мс
  [ ] auto-3   203.0.113.10:443          grpc+reality     44мс
```

* `[*]` — узел, который балансировщик выбрал **прямо сейчас**. Данные берутся из
  самого Xray: `xray api bi` (для этого в конфиг добавляется локальный API на
  `127.0.0.1:20190`, `option api_port`).
* «Пинг» — время TCP-подключения к узлу (DNS + connect), запросы идут
  параллельно; `—` значит, что узел не отвечает.
* В LuCI это плитки: под каждой секцией карточки с тегом, адресом, транспортом и
  задержкой, выбранный узел подсвечен зелёным.

## LuCI

**Сервисы → ShoulderX**: ссылка подписки, HWID, фильтр групп узлов, порты,
расписание обновления, кнопки «Обновить подписку» и «Пересобрать», блок
статуса (секции, добавленные/убранные узлы, Xray), а также блок
«Подписка с телефона» с QR для приложения Fast4G.

## Если подписка не скачивается

Провайдер (Remnawave) отдаёт Xray JSON только клиенту Happ и привязывает конфиг
к устройству по заголовку `x-hwid`. Отсюда две типовые ошибки:

| Сообщение | Что делать |
|---|---|
| `curl не установлен (apk add curl)` | поставить `curl` (пакет объявлен в зависимостях, на живой системе он есть) |
| `провайдер вернул заглушку: устройство с hwid … не зарегистрировано` | исчерпан лимит устройств в подписке. Либо удалить лишнее устройство в кабинете/боте провайдера, либо вписать в поле **HWID** hwid уже зарегистрированного устройства (Happ: Настройки → о приложении) |

Хороший ответ — это JSON на 20–30 КБ; заглушка — 280–536 байт (base64 от
`vless://00000000-…@0.0.0.0:1`). Заглушкой кэш не затирается: остаётся прежний
рабочий конфиг.

Пустой HWID — shoulderX берёт MAC роутера (12 hex). Это отдельное устройство для
провайдера, поэтому на новом роутере он может не пройти, пока не освободится
слот.

## Если подписка истекла

Fast4G после окончания подписки выдаёт grace-период: в подписке остаётся один
сервер, через который работает только Telegram. Для роутера это не полноценный
VPN, поэтому shoulderX его не использует:

1. `xray` останавливается, `tproxy.sh stop` снимает nft-правила, `ip rule`,
   маршрут и возвращает dnsmasq/IPv6/flow offload — LAN сразу идёт напрямую;
2. автозапуск xray снимается, `shoulderx gen`, `service start` и `tproxy start`
   не дают поднять VPN вручную; после перезагрузки init-скрипт не собирает
   конфиг из кэша;
3. в `apply`, журнале, `status`/`state` и в LuCI появляется явное сообщение
   «Подписка истекла…» (для grace-сервера — с пометкой «только Telegram»);
4. cron `shoulderx apply --quiet` продолжает проверять подписку. Как только
   панель снова отдаёт все серверы, автозапуск возвращается, конфиг
   пересобирается, xray и tproxy поднимаются автоматически.

Признаки истёкшей подписки: HTTP 404/410, заголовок `Content-Disposition` с
`expired`, заглушки и хосты Remnawave («Подписка закончилась», «Свяжитесь с
администратором», «Продление -> fast4g.ru»), `subscription-userinfo: …;
expire=<unix>` в прошлом без настоящих серверов, а также grace-состояние —
одиночный настоящий профиль «Резерв ТЕЛЕГРАММ» (даже если `expire` в заголовке
ещё в будущем: так Fast4G обозначает конец grace-периода) либо `expire` в
прошлом и ровно один настоящий профиль. Сетевые ошибки и HTTP 5xx признаками
истечения не считаются: пауза не включается и не снимается, VPN остаётся как
есть. Для автоматического возврата должно быть включено «Обновлять по
расписанию».

Заглушка по HWID («Приложение не подходит» / «Рекомендуется Happ») — это не
истечение подписки, а незарегистрированное устройство: туннель при ней не
трогается, нужно поправить HWID.

## Маршрутизация по geo-файлам (fast4g.ru)

`option geo '1'` — маршрут строится на файлах
[BranchSeeker/fast4g.ru-geo-files](https://github.com/BranchSeeker/fast4g.ru-geo-files)
(собираются ежедневно, rolling-релиз `latest`).

Категории, которые использует shoulderX:

| категория | куда |
|---|---|
| `WHITELIST`, `PRIVATE` (geosite + geoip) | direct |
| `RUSSIAN-BLOCK`, `YOUTUBE` (geosite + geoip) | секция `auto` (proxy) |
| всё остальное | секция `auto` (proxy) |

Порядок правил: `russian-block`/`youtube` → белый список → default proxy.
Заблокированное в РФ уходит в туннель, даже если его адреса есть в whitelist
(иначе ChatGPT на Cloudflare отдаёт 403).

Файлы `geoip.dat` (~460 КБ) и `geosite.dat` (~2.4 МБ) **едут в пакете** —
`/usr/share/xray/`, поэтому сборка конфига работает офлайн. Обновить списки:

```sh
shoulderx geo      # тянет свежие с GitHub (rolling latest)
```

Автообновления нет (`geo_ttl=0`): в сети без доступа к GitHub сборка не должна
висеть на таймаутах. Обновление geo приезжает вместе с пакетом.

## Связка с podkop

podkop умеет ходить в socks-прокси как в обычный outbound:

```sh
uci set podkop.skop_lte.connection_type='proxy'
uci set podkop.skop_lte.proxy_config_type='outbound'
uci set podkop.skop_lte.outbound_json='{"type":"socks","server":"127.0.0.1","server_port":20180}'
uci commit podkop && /etc/init.d/podkop restart
```

Тогда podkop остаётся маршрутизатором (nft, tproxy, DNS, списки), а туннель
держит Xray. Проверено на Cudy WR3000U: LAN → podkop → socks → Xray → нода.

## Проверено

Виртуальный OpenWrt 25.12.6 (x86_64), xray-core 26.10.21, реальная подписка:

```
shoulderx gen --http-port=20181 --write
  секция auto: узлов 1
xray run -test -c /etc/xray/config.json        → Configuration OK
http_proxy=http://127.0.0.1:20181 wget -qO- http://ip-api.com/line/?fields=query
  → 198.51.100.7                              (выход ноды node.example.net:8443)
```

## Состояние

- [x] разбор подписки (Xray JSON), отсев заглушек, дубликатов и битых REALITY-узлов
- [x] один режим «Обход БС», секция `auto`
- [x] балансировщик `leastPing` + `observatory`
- [x] маршрут на geo-файлах fast4g.ru, вкомплектованных в пакет
- [x] синхронизация: добавленные/удалённые узлы, отчёт в статусе
- [x] валидация `xray run -test` перед записью
- [x] LuCI: страница, меню, ACL
- [x] tproxy для LAN (без podkop), восстановление правил после перезагрузки
- [ ] предварительная проба узлов перед записью (чтобы в конфиг не попадали мёртвые)
- [ ] сборка пакетов в CI и релизы

## Отличия от shoulderkop

| | shoulderkop | shoulderX |
|---|---|---|
| движок | sing-box (podkop) | Xray |
| результат | секции `skop_*` в uci | `/etc/xray/config.json` |
| режимы | только «домашний интернет» | только «обход БС» |
| списки | качает сам | geo-файлы fast4g.ru в пакете |
| зачем | «плечо» для podkop | обход ограничений sing-box на REALITY |
