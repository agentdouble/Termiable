#!/bin/sh
case "$1" in
    idle|working|blocked|done|error) ;;
    *) exit 0 ;;
esac

printf '%s\n' '{"terminalSequence":"\u001b]777;termia;state='"$1"':app=claude\u0007"}'
