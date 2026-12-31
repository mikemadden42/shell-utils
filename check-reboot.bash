#!/bin/bash

if [ -f /var/run/reboot-required ]; then
	echo "Reboot required:"
	cat /var/run/reboot-required.pkgs 2>/dev/null
else echo "No reboot needed"; fi
