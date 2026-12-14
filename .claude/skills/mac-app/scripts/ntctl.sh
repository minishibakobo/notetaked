#!/bin/bash
# usage: ntctl.sh <start|stop|rotate|panel|status>
# 画面を介さずにappを操作する（フォーカスを取らない）。appのbundleのbinaryでappのUnix domain socketへ命令を送る（応答は`ok`か`rejected: <理由>`。appが動いていなければ非0で終わる）
exec "${NOTETAKE_APP_PATH:-/Applications/Notetake.app}/Contents/MacOS/notetaked" ctl "$@"
