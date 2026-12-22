#!/bin/sh
# Fails when a view writes a number into a padding, a spacing, a frame, a corner radius or a line spacing:
# those come from Altranscribe/Design/Metrics.swift. Run from apple/iOS.
cd "$(dirname "$0")/.." || exit 1
found=$(grep -nE '(padding\([^)]*|spacing: *|frame\([^)]*|cornerRadius: *|lineSpacing\()[^A-Za-z_.0-9][0-9]+(\.[0-9]+)?|(spacing: *|cornerRadius: *|lineSpacing\()[0-9]' Altranscribe/Views/*.swift Widgets/*.swift)
if [ -n "$found" ]; then
    echo "Numbers outside Design/Metrics.swift:"
    echo "$found"
    exit 1
fi
echo "Spacing: every value comes from Design/Metrics.swift."
