#!/bin/sh
#
# Draw the coverage badge README.md renders. The SVG is plain enough to
# write out here, so no badge service is involved: the coverage workflow
# force-pushes the result to the badge branch, and README.md links it
# through raw.githubusercontent.com.
set -eu

total=$(sed -nE 's/^Total[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+([0-9.]+)%$/\1/p' luacov.report.out | tail -n 1)
if [ -z "$total" ]; then
    echo 'coverage: luacov.report.out holds no Total line' >&2
    exit 1
fi

pct=$(awk -v total="$total" 'BEGIN { printf "%.1f", total }')
color=$(awk -v total="$total" 'BEGIN { if (total + 0 >= 90) print "#44cc11"; else if (total + 0 >= 75) print "#dfb317"; else print "#e05d44" }')

rm -rf coverage-badge
mkdir -p coverage-badge

cat > coverage-badge/coverage.svg <<EOF
<svg xmlns="http://www.w3.org/2000/svg" width="98" height="20" role="img" aria-label="coverage: ${pct}%">
  <linearGradient id="s" x2="0" y2="100%"><stop offset="0" stop-color="#bbb" stop-opacity=".1"/><stop offset="1" stop-opacity=".1"/></linearGradient>
  <clipPath id="r"><rect width="98" height="20" rx="3"/></clipPath>
  <g clip-path="url(#r)">
    <rect width="53" height="20" fill="#555"/>
    <rect x="53" width="45" height="20" fill="${color}"/>
    <rect width="98" height="20" fill="url(#s)"/>
  </g>
  <g fill="#fff" text-anchor="middle" font-family="Verdana,Geneva,DejaVu Sans,sans-serif" font-size="110">
    <text aria-hidden="true" x="275" y="150" fill="#010101" fill-opacity=".3" transform="scale(.1)" textLength="430">coverage</text>
    <text x="275" y="150" transform="scale(.1)" textLength="430">coverage</text>
    <text aria-hidden="true" x="745" y="150" fill="#010101" fill-opacity=".3" transform="scale(.1)" textLength="350">${pct}%</text>
    <text x="745" y="150" transform="scale(.1)" textLength="350">${pct}%</text>
  </g>
</svg>
EOF
