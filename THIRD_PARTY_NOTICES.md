# Сторонние компоненты

## Исходники и ресурсы

- Исходники Zapret2 v1.0.8 и поставляемые скрипты OpenWrt используют MIT. Copyright 2016–2026 bol-van. [Исходники Zapret2](https://github.com/bol-van/zapret2/tree/93fbe9af8110107f44b70dba1ee956a0902f65b6) · [Лицензия](licenses/Zapret2-LICENSE.txt)
- Стратегии, списки, fake-файлы и Lua происходят из Flowseal 2.0.0. Все 27 записей под `seed/bin/` и шесть файлов под `seed/lua/` совпадают по байтам с ресурсами этого выпуска, включая ресурсы bol-van. Уведомление Flowseal сохранено целиком. Оно также описывает WinDivert в исходной поставке для Windows. В архиве ZapretBridge есть только исполняемый файл Linux ARM64. [Исходники Flowseal](https://github.com/Flowseal/zapret-discord-youtube/tree/7c8937de28e0cf6534e565f2ee3820450018e7f0) · [Лицензия](licenses/Flowseal-LICENSE.txt)
- OpenWrt и LuCI предоставляют среду исполнения, тему и API. Пакеты среды и утилиты устанавливаются из OpenWrt. Сборщик русской локализации использует формат LMO из LuCI и алгоритм SuperFastHash Пола Хсие. [OpenWrt](https://github.com/openwrt/openwrt) · [LuCI LMO](https://github.com/openwrt/luci/blob/openwrt-25.12/modules/luci-base/src/lib/lmo.c) · [Apache 2.0](licenses/Apache-2.0.txt) · [Уведомление SuperFastHash](licenses/SuperFastHash-LICENSE.txt)

MIT-лицензия в корне относится к собственному коду ZapretBridge. [Лицензия менеджера](LICENSE)

## Linux ARM64 nfqws2 в установщиках v0.2.1 и v0.2.2

Бинарник совпадает с `binaries/linux-arm64/nfqws2` из официального Zapret2 v1.0.8. После распаковки UPX его ELF побайтно совпал с артефактом официальной сборки до упаковки. В ELF отсутствуют динамический сегмент и интерпретатор. Журнал линковки показывает статическую сборку с LuaJIT, zlib и библиотеками Netfilter. [Скрипт CI](https://github.com/bol-van/zapret2/blob/93fbe9af8110107f44b70dba1ee956a0902f65b6/.github/workflows/build.yml) · [Журнал сборки Linux ARM64](https://github.com/bol-van/zapret2/actions/runs/45576113932/job/139074347408)

| Компонент | Лицензия и происхождение |
|---|---|
| libnetfilter_queue 1.0.5 | GPL-2.0-or-later для основной библиотеки. [Исходники и уведомления](https://www.netfilter.org/pub/libnetfilter_queue/libnetfilter_queue-1.0.5.tar.bz2) · [GPL 2.0](licenses/GPL-2.0.txt) |
| libnfnetlink 1.0.2 | GPL-2.0-only по заголовку основной реализации. [Исходники и уведомления](https://www.netfilter.org/pub/libnfnetlink/libnfnetlink-1.0.2.tar.bz2) · [GPL 2.0](licenses/GPL-2.0.txt) |
| libmnl 1.0.5 | LGPL-2.1-or-later. [Исходники и уведомления](https://www.netfilter.org/pub/libmnl/libmnl-1.0.5.tar.bz2) · [LGPL 2.1](licenses/LGPL-2.1.txt) |
| OpenResty LuaJIT2 | Тег `v2.1-20250826`, версия ELF `2.1.1756211046`. [Исходники](https://github.com/openresty/luajit2/tree/dcc9c9ee67e1a5d3d636bd7745e95ddb4a1c70bc) · [Исходное уведомление](licenses/LuaJIT-COPYRIGHT) |
| zlib | Встроенная библиотека под лицензией zlib. CI берёт выпуск `latest`. Точный тег сборки не установлен. Уведомление из исходников v1.3.1 приведено для справки. [Исходный проект](https://github.com/madler/zlib) · [Уведомление](licenses/zlib-NOTICE.txt) |
| musl и компоненты GCC | CI использует тарболл `aarch64-unknown-linux-musl` по ссылке `latest`, статически линкует стандартную библиотеку и задаёт `-static-libgcc`. Точный архив toolchain и перечень объектов runtime GCC требуют подтверждения. Уведомление musl 1.2.5 и текст исключения GCC приведены для справки. [Toolchain](https://github.com/bol-van/musl-cross/releases) · [Уведомление musl](licenses/musl-COPYRIGHT) · [Исключение GCC Runtime Library](licenses/GCC-Runtime-Library-Exception-3.1.txt) |
| UPX 4.2.4 | Упаковщик и встроенный распаковщик. На распространение сжатого исполняемого файла распространяется специальное разрешение UPX. [Лицензия и специальное исключение](licenses/UPX-LICENSE.txt) |

### Статус распространения

Архив v0.2.1 содержит оригинальный бинарник, уведомления и тексты лицензий. Найденные материалы сборки подготовлены отдельно от установщика. В их числе исходники закреплённого Zapret2 с его CI, OpenResty LuaJIT2 и трёх библиотек Netfilter. Полнота соответствующих исходников для конкретного бинарника и возможность повторной линковки пока не подтверждены.

Для распространения этого бинарного комплекта требуется закрыть обязательства GPL для статически связанных библиотек Netfilter. Выбранный вариант предполагает предоставление полного соответствующего исходного кода, включая необходимые сценарии сборки. Для libmnl требуется обеспечить предусмотренную LGPL возможность повторной линковки с изменённой библиотекой. Необходимые материалы следует поставлять отдельным архивом вместе с бинарным комплектом. Уточнение входов сборки и проверка этого комплекта остаются открытыми задачами. [GPL 2.0, раздел 3](https://www.gnu.org/licenses/old-licenses/gpl-2.0.html#section3) · [LGPL 2.1, раздел 6](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html#section6)
