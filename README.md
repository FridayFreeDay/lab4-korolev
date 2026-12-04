# Лабораторная работа №4 — Deploy to Cloud, Library System (вариант v4)

Продолжение [ЛР3](https://github.com/FridayFreeDay/lab3-korolev): та же система вместе с отказоустойчивостью,
развёрнутая в Managed Kubernetes (Yandex Cloud). Задание — [bmstu-rsoi/lab4-template](https://github.com/bmstu-rsoi/lab4-template),
описание варианта — [v4/README.md](v4/README.md).

Система из четырёх сервисов: читатель находит книгу в библиотеке, берёт её в аренду
и возвращает. Количество звёзд рейтинга задаёт, сколько книг можно держать на руках
одновременно.

## Сервисы

| Сервис | Порт | База | Отвечает за |
|---|---|---|---|
| gateway-service | 8080 | — | единая точка входа, оркестрация вызовов |
| reservation-service | 8070 | reservations | брони: кто, что, где, до какой даты |
| library-service | 8060 | libraries | библиотеки, книги, счётчик доступных экземпляров |
| rating-service | 8050 | ratings | рейтинг читателя в звёздах |

Сервисы между собой не общаются — все вызовы идут через gateway.

## API

```
GET  /api/v1/libraries?city=&page=&size=
GET  /api/v1/libraries/{libraryUid}/books?showAll=&page=&size=
GET  /api/v1/reservations                            X-User-Name
POST /api/v1/reservations                            X-User-Name
POST /api/v1/reservations/{reservationUid}/return    X-User-Name
GET  /api/v1/rating                                  X-User-Name
```

Полное описание — в [v4/[inst][v4] Library System.yml](<v4/[inst][v4] Library System.yml>).

## Правила начисления звёзд

Новый читатель получает 75 звёзд. При возврате:

* просрочка — минус 10;
* состояние хуже, чем при выдаче, — минус 10;
* возврат в срок и без ухудшения — плюс 1.

Итоговое значение ограничено диапазоном 1–100.

## Отказоустойчивость

Всё реализовано в gateway-service.

### Circuit Breaker — `gateway-service/src/circuit_breaker.py`

Отдельный breaker на каждый сервис, статистика хранится в памяти шлюза. Через него проходит любой
вызов сервиса (`clients._request`).

| Состояние | Поведение |
|---|---|
| CLOSED | запросы идут в сервис, отказы подряд считаются |
| OPEN | после **3** отказов подряд сервис не вызывается, сразу отдаётся fallback (503) |
| HALF_OPEN | через **5 с** пропускается один пробный запрос: успех закрывает breaker, отказ открывает снова |

Отказом считается сетевая ошибка или 5xx. Ответ 4xx означает, что сервис жив.
Параметры заданы в `gateway-service/src/config.py`.

### Деградация функциональности

* `GET /libraries`, `GET /libraries/{uid}/books`, `GET /rating` — источник критичный, при отказе 503.
  Сообщение для Rating Service — `Bonus Service unavailable`, этого требуют тесты шаблона.
* `GET /reservations` — без Reservation Service отдаётся 503. Без Library Service в `book` и `library`
  остаются только `bookUid` и `libraryUid`.

### Взять книгу — откат

1. Library, Rating и Reservation опрашиваются для проверок. Если хоть один недоступен — 503, и ничего не изменено.
2. Создаётся бронь в Reservation Service.
3. Library Service списывает экземпляр. При ошибке бронь удаляется (`DELETE /api/v1/reservations/{uid}`).
   Если и откат не прошёл, он уходит в очередь повторов.

### Вернуть книгу — очередь повторов (`gateway-service/src/retry_queue.py`)

1. Закрывается бронь в Reservation Service. Если он недоступен — 503.
2. Экземпляр возвращается в Library Service.
3. Меняется рейтинг в Rating Service.

Если на шаге 2 или 3 сервис недоступен, шаг попадает в очередь шлюза (`asyncio.Queue`), а пользователь
сразу получает 204. Фоновый воркер повторяет шаг раз в **10 с**, пока тот не пройдёт.

## Kubernetes

```
Internet ─► Ingress (ingress-nginx, статический IP) ─► gateway:8080
                                                       ├─► library:8060     ─┐
                                                       ├─► reservation:8070 ─┼─► postgres:5432
                                                       └─► rating:8050      ─┘   (базы libraries / reservations / ratings)
```

Всё живёт в namespace `test`. Наружу открыт только Ingress, остальные Service — ClusterIP.

### Универсальный чарт `k8s/service`

Один чарт на все четыре сервиса: Deployment + Service + (опционально) Ingress. Сервисы отличаются только
файлом `k8s/values/<service>.yaml`:

| values | что задаёт |
|---|---|
| `name` | имя Deployment/Service и label `app.kubernetes.io/name` |
| `port` | порт контейнера и Service, переменная `PORT` |
| `env` | обычные переменные (у gateway — адреса сервисов) |
| `database.name` | своя база сервиса; `DATABASE_URL` собирается из пароля в Secret `postgres` |
| `ingress.enabled` | включено только у gateway |

Liveness и readiness — `GET /manage/health`. Readiness решает, попадает ли под в endpoints Service:
пока rating не готов, gateway получает отказ соединения и отдаёт fallback.

### Postgres — `k8s/postgres`

Один StatefulSet `postgres:13` с PVC. Init-скрипты из `k8s/postgres/files` создают роль `program`
(пароль из Secret) и три базы. Скрипты выполняются только на пустом томе, поэтому смена пароля
после первого запуска делается через `ALTER ROLE`, а не через Secret.

### CI — `.github/workflows/classroom.yml`

1. unit-тесты (как в ЛР3);
2. `docker compose build --push` → `${DOCKERHUB_USERNAME}/lab4-<service>:<sha коммита>`;
3. `helm upgrade --install postgres k8s/postgres`, затем каждого сервиса `k8s/service -f k8s/values/<svc>.yaml`
   с тегом образа = SHA;
4. ожидание готовности gateway и autograding (`scripts/test-script.sh v4 rating test`).

Секреты репозитория: `KUBE_CONFIG`, `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`, `POSTGRES_PASSWORD`,
`POSTGRES_PROGRAM_PASSWORD`, `GOOGLE_API_KEY` (выдан курсом).

## Запуск локально

```shell
docker compose up -d --build
```

Порт Postgres можно переопределить через `POSTGRES_PORT` в `.env` (см. `.env.example`),
если 5432 на машине уже занят.

Справочные данные варианта library-service заводит сам при старте, отдельного
init-скрипта для них нет.

## Тесты

Unit-тесты идут на настоящем Postgres и используют базы `*_test`, поэтому не задевают
данные, на которых работает коллекция Postman.

```shell
export PG=postgresql+psycopg://program:test@localhost:5432
(cd library-service     && TEST_DATABASE_URL=$PG/libraries_test    python -m pytest)
(cd reservation-service && TEST_DATABASE_URL=$PG/reservations_test python -m pytest)
(cd rating-service      && TEST_DATABASE_URL=$PG/ratings_test      python -m pytest)
(cd gateway-service     && python -m pytest)
```

Тестам gateway база не нужна — он ходит только по HTTP, и в тестах этот транспорт
подменяется заглушкой.

Интеграционные — сценарий из шаблона: успешный прогон, затем дважды `kubectl scale deployment rating`
в 0 и обратно в 1. Нужен kubeconfig кластера и `newman`; `baseUrl` в `v4/postman/environment.json` —
адрес Ingress.

```shell
scripts/test-script.sh v4 rating test
git checkout v4/postman/environment.json   # newman перезаписывает файл переменными прогона
```

После `scale 0` скрипт ждёт удаления пода, после `scale 1` — `rollout status`: иначе первый запрос
шага попадает в ещё живой или ещё не готовый под.

## Замечания

* Init-скрипты Postgres выполняются только на пустом томе — после правок в `postgres/`
  нужен `docker compose down -v`.
* Версию образа Postgres выше 13 поднимать нельзя: начиная с 15-й роль, не владеющая
  базой, теряет право создавать таблицы в схеме `public`.
