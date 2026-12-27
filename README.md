<div align="center">

<img src="docs/images/logo.svg" width="96" alt="">

# Easy VLESS

**VLESS и Trojan на роутере с OpenWrt.**<br>
Вся домашняя сеть выходит в интернет через ваш сервер,<br>
а правила решают, что идёт через него, а что — напрямую.

[![Релиз](https://img.shields.io/github/v/release/quargelk/easy-vless?label=%D1%80%D0%B5%D0%BB%D0%B8%D0%B7&color=36d1b7)](https://github.com/quargelk/easy-vless/releases/latest)
[![Загрузки](https://img.shields.io/github/downloads/quargelk/easy-vless/total?label=%D0%B7%D0%B0%D0%B3%D1%80%D1%83%D0%B7%D0%BA%D0%B8&color=4c7fb0)](https://github.com/quargelk/easy-vless/releases)
[![Сборка](https://github.com/quargelk/easy-vless/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/quargelk/easy-vless/actions/workflows/build.yml?query=branch%3Amain)
![OpenWrt 24.10 и 25.12](https://img.shields.io/badge/OpenWrt-24.10%20%7C%2025.12-00a3e0?logo=openwrt&logoColor=white)
[![Лицензия](https://img.shields.io/github/license/quargelk/easy-vless?label=%D0%BB%D0%B8%D1%86%D0%B5%D0%BD%D0%B7%D0%B8%D1%8F&color=6b7280)](LICENSE)

[**Установка**](#установка) · [Первая настройка](#первая-настройка) · [Интерфейс](#интерфейс) · [Решение проблем](#решение-проблем) · [FAQ](#faq) · [Руководство](docs/guide.md)

[<img src="docs/images/main-11.png" width="720" alt="Главная страница Easy VLESS: служба работает, российские сайты идут напрямую, остальной трафик — через сервер">](docs/images/main-11.png)

</div>

**Текущая версия: 1.2.0-r1**

Easy VLESS ставится на роутер и работает сразу для всех устройств сети: на телефонах, компьютерах и телевизорах ничего настраивать не нужно. Роутер перехватывает соединения (nftables, TPROXY) и передаёт их в [sing-box](https://sing-box.sagernet.org/), который соединяется с вашим сервером.

> [!NOTE]
> Easy VLESS не предоставляет серверы. Нужен свой сервер VLESS или Trojan либо подписка провайдера.

## Возможности

| Возможность | Что входит |
|---|---|
| **Протоколы** | VLESS (TCP, WebSocket, gRPC, HTTPUpgrade; TLS, Reality, uTLS, `xtls-rprx-vision`) и Trojan |
| **Мастер настройки** | от ссылки `vless://`, `trojan://` или подписки до работающей службы, с откатом при ошибке |
| **Подписки** | ссылки списком, Clash YAML, sing-box JSON; автообновление, User-Agent HAPP, HWID |
| **Правила** | по доменам, IP, портам, протоколу и источнику; готовые RUSSIA, PROXY, QUIC, UDP |
| **Проверки серверов** | настоящий запрос через сервер, а не ping; группы с выбором самого быстрого |
| **Диагностика** | что не работает и почему; Route Explain — по какому правилу идёт конкретный сайт |
| **DNS** | отдельные прямой и удалённый DNS, DoT, DoH, FakeDNS |
| **Обслуживание** | обновление из интерфейса с откатом, резервная копия, импорт и экспорт |
| **Язык** | русский и английский |

## Интерфейс

Нажмите на снимок, чтобы открыть его целиком.

| [<img src="docs/images/node-list-11.png" width="420" alt="Список узлов: серверы VLESS и Trojan с задержкой и статусом">](docs/images/node-list-11.png) | [<img src="docs/images/routing-11.png" width="420" alt="Правила: порядок, условия и цель каждого правила">](docs/images/routing-11.png) |
|:---:|:---:|
| **Список узлов** — серверы, задержка, выбор одной кнопкой | **Правила** — что идёт через сервер, а что напрямую |
| [<img src="docs/images/route-explain.png" width="420" alt="Route Explain: для youtube.com показаны правило, причина, цель и DNS">](docs/images/route-explain.png) | [<img src="docs/images/route-explain-11.png" width="420" alt="Диагностика соединения: ядро, DNS, nftables, TPROXY, сервер, маршрутизация и интернет работают">](docs/images/route-explain-11.png) |
| **Route Explain** — почему сайт идёт именно так | **Диагностика** — все части в одном списке |
| [<img src="docs/images/connection-diagnostics-10.png" width="420" alt="Проверка соединения на главной: цели, задержка и ответ сервера">](docs/images/connection-diagnostics-10.png) | [<img src="docs/images/forwarding-diagnostics.png" width="420" alt="Диагностика перенаправления: nftables и TPROXY по пунктам">](docs/images/forwarding-diagnostics.png) |
| **Проверка соединения** — отвечают ли серверы | **Перенаправление** — перехватывается ли трафик |

## Совместимость

| Что | Требование |
|---|---|
| OpenWrt | стабильные **24.10** (`opkg`, `.ipk`) и **25.12** (`apk`, `.apk`); release candidate и snapshot не поддерживаются |
| Память | 256 МБ RAM, 128 МБ flash |
| Свободное место | installer считает его сам; для Cudy TR3000 v1 нужно около 32 МБ |
| Ядро | `sing-box` или `sing-box-tiny` 1.12 и новее; если ядра нет, installer поставит `sing-box-tiny` |
| DNS | `dnsmasq-full`; installer предложит заменить стандартный `dnsmasq` |
| Конфликты | PassWall и PassWall2 должны быть остановлены |

Пакеты Easy VLESS не зависят от архитектуры, а ядро и модули берутся из официальных репозиториев OpenWrt. На PowerPC и `armeb_xscale` в репозиториях нет `sing-box`, поэтому там Easy VLESS не установится.

<details>
<summary><b>Что и где проверено</b></summary>

- **Реальный роутер:** Cudy TR3000 v1 (`aarch64_cortex-a53`). Версия 1.2.0 — на OpenWrt 25.12.6, версия 1.1.0 — на 24.10.3.
- **Автоматические тесты** в официальных образах OpenWrt: 24.10 и 25.12 на x86-64, ARMv8, ARMv7 и MIPS, 25.12 ещё и на i386.
- **Только по репозиториям:** на OpenWrt 25.12.6 зависимости разрешаются для 87 из 94 подцелей, но на большинстве из них установка не запускалась.

Список архитектур — в [технической документации](docs/technical.md#архитектуры).

</details>

## Установка

Понадобятся доступ к роутеру по SSH и интернет на нём.

> [!IMPORTANT]
> Не скачивайте файлы релиза с `github.com` командой `wget`. `wget` из OpenWrt не читает HTTP-заголовки длиннее 4 КБ, а GitHub сейчас присылает такие, и загрузка заканчивается ошибкой `Connection timed out`. Это не блокировка провайдера. Команды ниже используют `curl`.

**1. Подключитесь к роутеру** (замените адрес, если он у вас другой):

```sh
ssh root@192.168.1.1
```

**2. Установите `curl`** — одну из двух команд, по версии OpenWrt:

```sh
opkg update && opkg install curl     # OpenWrt 24.10
```

```sh
apk update && apk add curl           # OpenWrt 25.12
```

**3. Скачайте релиз и проверьте контрольные суммы** (одинаково для обеих версий):

```sh
mkdir -p /tmp/easy-vless && cd /tmp/easy-vless
R=https://github.com/quargelk/easy-vless/releases/download/v1.2.0
curl -fLO $R/SHA256SUMS
for f in $(awk '{print $2}' SHA256SUMS); do curl -fLO $R/$f; done
sha256sum -c SHA256SUMS
```

У каждого файла должно быть `OK`. Если это не так, не продолжайте.

**4. Проверьте роутер, затем установите:**

```sh
sh install.sh --local /tmp/easy-vless --check    # только проверка, ничего не меняет
sh install.sh --local /tmp/easy-vless            # установка
```

Installer сам выберет пакеты нужного формата. Если нужно заменить `dnsmasq` на `dnsmasq-full`, он спросит разрешение; DHCP и DNS на роутере на несколько секунд остановятся.

**5. Откройте LuCI → «Службы» → «Easy VLESS».**

<details>
<summary><b>Что делает installer</b></summary>

1. Проверяет выпуск OpenWrt, менеджер пакетов, архитектуру, память, место, системное время, HTTPS, DNS и репозитории.
2. Проверяет каждый пакет Easy VLESS по `SHA256SUMS`.
3. Ставит `sing-box-tiny` из официального репозитория или оставляет уже установленный `sing-box`.
4. С вашего согласия меняет `dnsmasq` на `dnsmasq-full`; при ошибке возвращает прежний.
5. Устанавливает пакеты и включает автозапуск.

До установки на роутере не меняется ничего, кроме списков пакетов и, при необходимости, системного времени. Скрипт можно прочитать заранее: [install.sh](https://github.com/quargelk/easy-vless/releases/download/v1.2.0/install.sh).

| Параметр | Назначение |
|---|---|
| `--check`, `--dry-run` | только проверки |
| `--local <dir>` | взять пакеты и `SHA256SUMS` из директории |
| `--base-url <url>` | скачивать файлы релиза с HTTPS-зеркала |
| `--replace-dnsmasq`, `--yes` | заменить `dnsmasq` без вопроса |
| `--no-start` | не перезапускать службу в конце |
| `--help` | все параметры |

</details>

### Другие способы установки

<details>
<summary><b>С компьютера, если роутер не может скачать файлы с GitHub</b></summary>

Скачайте на компьютер из [релиза](https://github.com/quargelk/easy-vless/releases/latest) `install.sh`, `SHA256SUMS` и три пакета своей версии OpenWrt:

| OpenWrt | Пакеты |
|---|---|
| 24.10 | `easy-vless_1.2.0-r1_all.ipk`<br>`easy-vless-sing-box_1.2.0-r1_all.ipk`<br>`luci-app-easy-vless_1.2.0-r1_all.ipk` |
| 25.12 | `easy-vless-1.2.0-r1.apk`<br>`easy-vless-sing-box-1.2.0-r1.apk`<br>`luci-app-easy-vless-1.2.0-r1.apk` |

Перенесите их на роутер из папки, куда скачали (для 25.12 вместо `*.ipk` укажите `*.apk`):

```sh
ssh root@192.168.1.1 mkdir -p /tmp/easy-vless
scp -O install.sh SHA256SUMS *.ipk root@192.168.1.1:/tmp/easy-vless/
ssh -t root@192.168.1.1 sh /tmp/easy-vless/install.sh --local /tmp/easy-vless
```

Зависимости роутер по-прежнему берёт из репозиториев OpenWrt, так что интернет на нём нужен.

</details>

<details>
<summary><b>Через зеркало, если github.com недоступен</b></summary>

Сначала убедитесь, что дело в доступе: если `curl -I https://github.com` на роутере отвечает, зеркало не нужно.

Скрипт берётся с `raw.githubusercontent.com` (это тот же файл, что в релизе), а пакеты — через зеркало:

```sh
wget -O /tmp/install.sh https://raw.githubusercontent.com/quargelk/easy-vless/v1.2.0/scripts/install.sh
M="https://gh-proxy.com/https://github.com/quargelk/easy-vless/releases/download/v1.2.0"
sh /tmp/install.sh --check --base-url "$M"
sh /tmp/install.sh --base-url "$M"
```

Если зеркало не отвечает, можно попробовать другое того же вида, например `ghproxy.net` или `ghfast.top`: их доступность меняется.

> [!WARNING]
> Зеркало — сторонний сервис, и пакеты приходят от него вместе с `SHA256SUMS`. Контрольная сумма здесь защищает от повреждённого файла, но не от подмены самим зеркалом. Если это важно, скачайте релиз на компьютере и установите его локально.

</details>

### HTTPS на новом роутере

Все загрузки идут по HTTPS с проверкой сертификата. Отключать проверку не нужно: у ошибки почти всегда есть простая причина.

| Сообщение | Причина | Что сделать |
|---|---|---|
| `Connection timed out` при загрузке с `github.com` | `wget` не читает длинные заголовки GitHub | использовать `curl` |
| `SSL verify error`, `Invalid SSL certificate` | неверное системное время: после загрузки стоит дата сборки прошивки | `ntpd -n -q -p 0.openwrt.pool.ntp.org`, затем проверить `date` |
| `self-signed or not signed by a trusted CA` | нет корневых сертификатов | установить `ca-bundle` |
| `SSL support not available` | нет TLS-библиотеки | установить `libustream-mbedtls` и `ca-bundle` |
| `Operation not permitted` | не работает DNS или мешает оставшийся PassWall | проверить `nslookup github.com` |

Если TLS-библиотеку скачать нечем, её можно [перенести с компьютера](docs/technical.md#https-без-tls-библиотеки).

## Первая настройка

На ненастроенном роутере сразу открывается **мастер настройки**:

1. Вставьте ссылку `vless://`, `trojan://` или ссылку на подписку.
2. Выберите сервер и дождитесь, пока проверки покажут «ОК».
3. Выберите маршрутизацию. Рекомендуемая — российские сайты напрямую, остальное через сервер.
4. Проверьте изменения и нажмите **Применить**.
5. Откройте «Диагностику» и нажмите **Запустить диагностику**.

Если запустить службу не удалось, мастер возвращает прежнюю конфигурацию и показывает причину.

<details>
<summary><b>Как выглядит шаг «Обзор»</b></summary>

[<img src="docs/images/wizard-6.png" width="460" alt="Мастер настройки, шаг «Обзор»: сервер, маршрутизация, DNS и перенаправление перед применением">](docs/images/wizard-6.png)

</details>

**Русский интерфейс.** Easy VLESS использует язык LuCI. Установите `luci-i18n-base-ru` (`opkg install` или `apk add`) и выберите язык в **Система → Система → Язык и тема**.

**Без мастера:** добавьте сервер в «Списке узлов», выберите его на «Главной» в поле **Узел**, включите **Главный переключатель** и нажмите **Сохранить и запустить**.

Все страницы и настройки описаны в [руководстве пользователя](docs/guide.md).

## Обновление

**Из интерфейса:** «Обслуживание» → **Обновить**. Easy VLESS проверит файлы по `SHA256SUMS`, сохранит копию для отката и вернёт прежнюю версию, если установка не удалась. Сам по себе он не обновляется.

**Вручную:** повторите [установку](#установка) с нужной версией. Настройки, серверы и правила сохраняются.

## Резервное копирование

В «Обслуживании» нажмите **Скачать резервную копию**: в один файл попадут настройки, серверы, правила, подписки и HWID. Восстановление сначала проверяет файл и показывает содержимое, а затем его можно отменить. Отдельно можно экспортировать только серверы, правила или подписки.

> [!CAUTION]
> Копия содержит пароли, UUID и ссылки подписок. Храните её как пароль и не прикладывайте к сообщениям об ошибках.

## Удаление

```sh
opkg remove luci-app-easy-vless easy-vless-sing-box easy-vless     # OpenWrt 24.10
apk del luci-app-easy-vless easy-vless-sing-box easy-vless         # OpenWrt 25.12
```

Служба остановится, её правила и изменения DNS будут убраны. `sing-box-tiny`, `dnsmasq-full` и настройки (`/etc/config/easy_vless`, `/etc/easy_vless`) останутся; ненужное удалите вручную.

## Решение проблем

Начните с **Диагностика → Запустить диагностику**: она покажет, какая часть не работает и почему.

| Проблема | Что делать |
|---|---|
| Installer отказывается устанавливать | запустить с `--check`: он назовёт невыполненное требование |
| Служба не запускается | **Проверить конфигурацию** на «Главной»; в поле **Узел** должно быть что-то выбрано |
| Служба работает, сайты не открываются | пункты «Сервер» и «Интернет» в диагностике, затем проверка сервера |
| Сервер не проходит проверку | адрес, порт, UUID или пароль, ключ Reality, SNI и время на роутере |
| Сайт идёт не туда | **Route Explain** покажет сработавшее правило |
| Правило не срабатывает | столбец **Проверки**: возможно, его перекрывает правило выше |
| Подписка не обновляется | причина в столбце **Статус**; попробуйте User-Agent HAPP и HWID |
| Изменения не действуют | **Сохранить** только записывает настройки — нажмите **Применить** |

Журнал — в блоке **Последние записи журнала** на «Главной» или `logread | grep easy_vless`. Если проблема осталась, [откройте issue](https://github.com/quargelk/easy-vless/issues): укажите версию OpenWrt, модель роутера и вывод диагностики, но без ссылок на серверы, паролей и UUID.

## FAQ

<details>
<summary><b>Нужно ли что-то ставить на телефоны и компьютеры?</b></summary>

Нет. Трафик перехватывает роутер. Шифрованный DNS, включённый в самом браузере или телефоне, идёт мимо DNS роутера.

</details>

<details>
<summary><b>Чем <code>sing-box</code> отличается от <code>sing-box-tiny</code> и что выбрать?</b></summary>

Easy VLESS работает с обоими, нужна версия 1.12 или новее. `sing-box-tiny` меньше и ставится по умолчанию; установленный `sing-box` installer не заменяет.

</details>

<details>
<summary><b>Почему <code>wget</code> не скачивает с GitHub, а <code>curl</code> скачивает?</b></summary>

`wget` в OpenWrt — это `uclient-fetch`. Строку HTTP-заголовка длиннее 4 КБ он прочитать не может и завершается по таймауту, а GitHub сейчас присылает такую (`Content-Security-Policy`). Проверено на OpenWrt 24.10.3 и 25.12.6. У `curl` этого ограничения нет.

</details>

<details>
<summary><b>Переживут ли настройки перезагрузку и обновление прошивки?</b></summary>

Перезагрузку — да. При обновлении прошивки с сохранением настроек конфигурация и HWID остаются, а пакеты Easy VLESS нужно установить заново. Перед обновлением всё равно сделайте резервную копию.

</details>

<details>
<summary><b>Подписаны ли релизы?</b></summary>

Нет. Файлы скачиваются по HTTPS и проверяются по `SHA256SUMS` того же релиза: это проверка целостности, а не подпись автора.

</details>

## Что готовится в 1.3.0

> [!NOTE]
> Версия 1.3.0 ещё не выпущена. Этих функций нет в 1.2.0.

- **Automatic Failover** — переключение между избранными серверами, когда текущий перестал отвечать или стал слишком медленным.
- **Избранные серверы.**
- **Одна проверка вместо двух:** кнопки Test и Test All, одна задержка на сервер.
- **Свой адрес проверки задержки:** Cloudflare, Google или любой другой.
- Улучшения интерфейса.
- Installer, который сам переходит на `curl`, если `wget` не справляется с GitHub.

## Документация

- [Руководство пользователя](docs/guide.md) — страницы, подписки, правила, DNS, диагностика, ограничения.
- [Техническая документация](docs/technical.md) — устройство, конфигурация, installer, ручная установка, сборка и тесты.
- [Релизы](https://github.com/quargelk/easy-vless/releases) и [Issues](https://github.com/quargelk/easy-vless/issues).

## Благодарности и лицензия

Easy VLESS использует [sing-box](https://github.com/SagerNet/sing-box); часть runtime основана на коде [PassWall2](https://github.com/Openwrt-Passwall/openwrt-passwall2) 25.5.15-1, уведомления об авторских правах сохранены в исходных файлах.

Лицензия — [GPL-3.0-only](LICENSE).
