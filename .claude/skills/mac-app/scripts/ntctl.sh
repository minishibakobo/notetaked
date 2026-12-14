#!/bin/bash
# usage: ntctl.sh <start|stop|rotate|panel|status>
# 画面を介さずにappを操作する（フォーカスを取らない）。appのbundleのbinaryでローカルの通知を送る
exec "${NOTETAKE_APP_PATH:-/Applications/Notetake.app}/Contents/MacOS/notetaked" ctl "$@"
