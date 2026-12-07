#!/bin/sh /etc/rc.common
START=17

start() {
	[ ! -f /opt/zapret2/cutover/pending ] || /opt/zapret2/install.sh expire
}
