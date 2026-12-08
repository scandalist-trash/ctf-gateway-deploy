# Docker-стенд шлюза CTF с Webmin

Стенд поднимает Squid, штатный Webmin, свой HTTPS-сайт, FreeRADIUS и макет борды с WireGuard. Тестовые клиенты и ключи создаются внутри Docker.

Штатная панель Webmin доступна на [127.0.0.1:8780](http://127.0.0.1:8780/). Откройте её на том компьютере, где запущен Docker. Вход — `ctf-demo`. Стенд генерирует отдельный временный пароль при каждом запуске контейнера Squid.

```sh
docker compose exec -T squid cat /run/ctf-webmin-password
```

Откройте [Squid Proxy Server](http://127.0.0.1:8780/squid/) и нажмите **Access Control**. Задайте домены в `allowed_hosts` и `denied_hosts`, сохраните список и нажмите **Apply changes**. Явный запрет имеет приоритет.

Для установки рядом с существующим шлюзом используйте [скрипт настройки и отдельный Compose](infra/README.md).
Для установки прямо на Debian 13 используйте [нативный установщик](infra/NATIVE.md). Сервисы могут работать без Docker.
Нативный установщик можно прогнать отдельно в [одноразовом Debian-контейнере](tests/native/README.md).

Для проверки правил внутри TLS отдельно доступны `approved_path` и `denied_path`. По исходной политике `/guide/index.html` возвращает `200`, а `/guide/private.html` — `403`. Проверка через Squid из контейнера:

```sh
docker compose run --rm probe -sS -o /dev/null -w '%{http_code}\n' https://docs.ctf.test/guide/index.html
```

## Запуск и остановка

Запустите команды из папки с `compose.yaml`. Для первого запуска Docker загрузит образы и пакеты.

```sh
docker compose up --build -d
docker compose ps -a
```

На хосте публикуется только порт панели на `127.0.0.1`. Если порт занят, задайте `CTF_DEMO_PORT` перед запуском. `init`, `board-keys` и `board-check` выполняются один раз и в норме завершаются с кодом `0`.

```sh
docker compose down
```

Данные политики, конфигурация Squid и тестовые сертификаты хранятся в именованных томах. Обычная остановка сохраняет их.

## Повторяемые проверки исходной конфигурации

Запустите отдельный проект, чтобы проверка использовала свои тома и исходные списки. Этот запуск не публикует порт панели.

```sh
docker compose -p ctf-gateway-lab up --build -d --wait squid radius board
docker compose -p ctf-gateway-lab run --rm web-check
docker compose -p ctf-gateway-lab exec -T radius ctf-test-eap --save
docker compose -p ctf-gateway-lab run --rm --no-deps board-check
```

Для проверки прямого подключения по известному IP передайте IPv4 контейнера `origin` в `web-check`. В PowerShell используйте:

```powershell
$originIp = docker compose -p ctf-gateway-lab exec -T origin hostname -i
docker compose -p ctf-gateway-lab run --rm -e CTF_TEST_ORIGIN_IP=$originIp web-check
```

В Bash используйте `origin_ip=$(docker compose -p ctf-gateway-lab exec -T origin hostname -i)`, затем `docker compose -p ctf-gateway-lab run --rm -e CTF_TEST_ORIGIN_IP="$origin_ip" web-check`.

| Проверка | Ожидаемый результат |
| --- | --- |
| HTTPS через Squid | Разрешённая страница открывается. Запрещённый путь, путь вне списка и запрос к другому хосту получают `403`. |
| TLS без CA инспекции | Клиент отклоняет сертификат прокси. |
| HTTPS напрямую | Имя сайта не разрешается в сети клиента. При передаче IP прямое TCP-соединение тоже не устанавливается. |
| EAP-TLS | FreeRADIUS принимает сертификат стенда, отклоняет сторонний сертификат и запрос без сертификата. |
| Борда | Прямой доступ блокируется. Через WireGuard проходят рукопожатие и HTTP-запрос. |

Остановка отдельного проекта — `docker compose -p ctf-gateway-lab down`.

## Границы стенда

Прокси стенда работает с тестовым доменом `docs.ctf.test` во внутренней сети Docker. Squid завершает TLS и применяет политику к путям, проверяя сертификат тестового сайта на второй стороне. Тестовый клиент доверяет стендовому CA только при пробных запросах. В системное хранилище хоста сертификаты добавлять не требуется.

EAP-TLS проверяется программным клиентом на loopback контейнера FreeRADIUS. Настройка физического коммутатора, точки доступа и правил площадки в этот прогон не входит. Макет борды использует WireGuard внутри отдельной сети Docker. Возможность `NET_ADMIN` нужна двум его контейнерам для настройки `wg0` в их сетевых пространствах.
