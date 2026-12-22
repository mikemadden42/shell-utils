#!/bin/bash
set -euo pipefail

if [ "$(uname -s)" != Linux ]; then
	echo "Error: this script only runs on Linux." >&2
	exit 1
fi

POWER_SUPPLY_DIR="/sys/class/power_supply"

# Prints a sysfs attribute, or $2 when it is missing or cannot be read (some
# drivers list attributes whose reads fail).
read_attr() {
	local value
	if [ -f "$1" ] && value=$(cat "$1" 2>/dev/null); then
		printf '%s' "$value"
	else
		printf '%s' "$2"
	fi
}

if [ ! -d "$POWER_SUPPLY_DIR" ]; then
	echo "Error: Power supply directory not found."
	exit 1
fi

echo "Scanning for batteries..."
echo "--------------------------------------------------"

found_battery=false

for bat_path in "$POWER_SUPPLY_DIR"/BAT*; do
	if [ -d "$bat_path" ]; then
		found_battery=true
		bat_name=$(basename "$bat_path")

		# --- Basic Stats ---
		# Cycle Count
		cycle_count=$(read_attr "$bat_path/cycle_count" N/A)

		# Capacity % (Current charge level)
		capacity=$(read_attr "$bat_path/capacity" N/A)

		# Status
		status=$(read_attr "$bat_path/status" Unknown)

		# --- Health Calculation ---
		# Some drivers use 'energy', others use 'charge'. We check both.
		current_max=0
		design_max=0

		# Check for current maximum capacity
		if [ -f "$bat_path/energy_full" ]; then
			current_max=$(read_attr "$bat_path/energy_full" 0)
		elif [ -f "$bat_path/charge_full" ]; then
			current_max=$(read_attr "$bat_path/charge_full" 0)
		fi

		# Check for original design capacity
		if [ -f "$bat_path/energy_full_design" ]; then
			design_max=$(read_attr "$bat_path/energy_full_design" 0)
		elif [ -f "$bat_path/charge_full_design" ]; then
			design_max=$(read_attr "$bat_path/charge_full_design" 0)
		fi

		# Calculate Health Percentage
		if [[ $design_max =~ ^[0-9]+$ && $current_max =~ ^[0-9]+$ ]] &&
			((design_max > 0 && current_max > 0)); then
			# Using awk for floating point division to get 2 decimal places
			health_percent=$(awk "BEGIN {printf \"%.2f\", ($current_max / $design_max) * 100}")
		else
			health_percent="N/A"
		fi

		# --- Output ---
		echo "Battery:       $bat_name"
		echo "Status:        $status"
		echo "Current Level: $capacity%"
		echo "Cycle Count:   $cycle_count"
		echo "Health:        $health_percent% of original capacity"

		# Optional: Print raw numbers if health is available for debugging
		if [ "$health_percent" != "N/A" ]; then
			echo "  (Current Max: $current_max / Design Max: $design_max)"
		fi
		echo "--------------------------------------------------"
	fi
done

if [ "$found_battery" = false ]; then
	echo "No batteries found."
fi
