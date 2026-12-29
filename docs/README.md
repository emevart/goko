# Документация Гоко: карта

Единая точка входа. Факты о системе живут здесь, `CLAUDE.md` в корне — тонкий
слой правил для агентов.

## С чего начать

Текущий итог: [что готово, ограничения и следующие этапы](research/2026-09-15-stage1-wrapup.md).

1. [Спека](superpowers/specs/2026-09-07-goko-voice-go-opponent-design.md) —
   что строим, протокол, архитектура, стадии. Читать первой.
2. [NOW.md](NOW.md) — где мы сейчас, открытые вопросы founder'у, следующий шаг.
3. [Процесс для агентов](process/agent-development.md) — как подготовить
   окружение и какие проверки запускать.
4. [Codex Cloud и браузерные проверки](process/cloud-codex.md),
   [текущая передача продолжения](process/2026-10-05-cloud-continuation.md).

## Разделы

| Папка | Что там | Статус |
| --- | --- | --- |
| `superpowers/specs/` | дизайн-спеки (brainstorming → спека) | спека v1 |
| `superpowers/plans/` | планы реализации (writing-plans) | стадия 0, стадия 1 ядро, стадия 1 голос и веб |
| `research/` | результаты замеров, спайков и приёмки | [стадия 0](research/stage0-results.md), [приёмка стадии 1](research/2026-09-14-stage1-acceptance.md), [отзыв с телефона](research/2026-09-14-voice-feedback.md) |
| `journal/` | журналы исполнения по стадиям: задача, проверка, коммиты | стадия 0, [стадия 1 ядро](journal/2026-09-08-stage1-core.md), [голос и веб](journal/2026-09-14-stage1-voice-web.md) |
| `decisions/` | журнал решений после спеки, `D-NNNN` | [реестр](decisions/README.md), D-0001…D-0016 |
| `process/` | как работают агенты и founder | [agent-development](process/agent-development.md) |
| `runbooks/` | эксплуатация: [vps](runbooks/vps.md) — деплой, логи, режимы API, откат, ресурсы | стадия 1 |
| `runbooks/` | [переезд на общую машину](runbooks/obshchaya-mashina.md) — порядок, порты, выход к OpenAI, дорога назад | подготовлен 29.12.2026 |
| `reference/` | грабли и находки, на которые больно наступать дважды | `[TODO]` по мере появления |

Итерация 15.09: [спека общего разговора](superpowers/specs/2026-09-15-goko-conversation-design.md),
[журнал](journal/2026-09-15-conversation.md),
[проверка с записью](research/2026-09-15-conversation-acceptance.md).
Повторная итерация: [спека GPT-Live](superpowers/specs/2026-09-15-goko-live-polish.md),
[план](superpowers/plans/2026-09-15-goko-live-polish.md),
[результаты проверок](research/2026-09-15-live-polish-acceptance.md).

Разбор последней партии 16.09: [позиция, шум и состояния орба](research/2026-09-16-last-party-state-review.md).

Итерация Cloud 05.10: [продуктовая приёмка](research/2026-10-05-cloud-product-acceptance.md),
[голосовой smoke и одобренный следующий цикл](research/2026-10-05-cloud-voice-acceptance.md),
[журнал](journal/2026-10-05-cloud-product.md), [D-0017](decisions/0017-cloud-repeat-and-ui.md).

Составные команды 16.09: [последовательное выполнение нескольких действий](research/2026-09-16-multi-action-intents.md).

Орб 16.09: [спецификация живого 3D-орба](superpowers/specs/2026-09-16-orb-visual-design.md),
[план](superpowers/plans/2026-09-16-orb-visual-design.md).

## Правила базы знаний

- Один факт — одно место. Спека описывает замысел; если реализация ушла от
  неё, правится спека и пишется решение, а не второй документ.
- Frontmatter у живых документов: `status: draft | living | done`,
  `area`, `updated`.
- По-русски, без эмодзи, маркеры `[OK] [!] [FIX] [X] [WIP] [TODO]`.
- Ничего личного и секретного: ни ключей, ни адресов личной инфраструктуры.
  Репозиторий публичный.
