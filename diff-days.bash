#!/bin/bash
set -euo pipefail

# Replace with your desired date in the past (YYYY-MM-DD format)
past_date="2020-07-06"

# Get timestamps in seconds since epoch for today and the past date's local
# midnight: GNU date reads it with --date, BSD/macOS date with -j -f.
now_seconds=$(date +%s)
if ! past_seconds=$(date +%s --date="$past_date" 2>/dev/null) &&
	! past_seconds=$(date -j -f '%Y-%m-%d %H:%M:%S' "$past_date 00:00:00" +%s 2>/dev/null); then
	echo "Error: could not read the date '$past_date' (expected YYYY-MM-DD)." >&2
	exit 1
fi

# Calculate the difference in seconds
difference_seconds=$((now_seconds - past_seconds))

# Convert the difference to days (consider rounding behavior)
number_of_days=$((difference_seconds / (60 * 60 * 24)))

echo "There are $number_of_days days between today and '$past_date'."
