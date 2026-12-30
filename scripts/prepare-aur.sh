#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

# Run from the repository root as a non-root user.
out=${1:?output directory required}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/downloads" "$work/packages"

# AUR is the source of the current version and packaging revision.
query=()
for recipe in */PKGBUILD.in */PKGBUILD; do
	package=${recipe%/*}
	if [[ -f $package/PKGBUILD.in && -f $package/PKGBUILD ]]; then
		printf 'package cannot define both PKGBUILD and PKGBUILD.in: %s\n' "$package" >&2
		exit 1
	fi
	query+=(--data-urlencode "arg[]=$package")
done
published='{"results":[]}'
if ((${#query[@]})); then
	published=$(curl --fail --silent --show-error --get \
		https://aur.archlinux.org/rpc/v5/info "${query[@]}")
fi
declare -A checksums

for template in */PKGBUILD.in; do
	package=${template%/PKGBUILD.in}
	directory="$work/packages/$package"
	mkdir "$directory"
	current=$(jq -r --arg name "$package" \
		'[.results[] | select(.Name == $name)][0].Version // "0-1"' <<<"$published")
	version=${current%-*}
	published_version=${version#*:}
	revision=${current##*-}
	pkgbuild="$directory/PKGBUILD"
	sed -e "s/@VERSION@/$published_version/g" -e "s/^pkgrel=.*/pkgrel=$revision/" \
		"$template" >"$pkgbuild"
	cp "$package/.nvchecker.toml" "$directory/"
	# pkgctl's spinner fails with TERM=dumb, including in headless CI.
	TERM=xterm pkgctl version upgrade --no-update-checksums "$directory"

	metadata=$(bash -c 'source "$1"; printf "%s\t%s\t%s\t%s" "$pkgver" "$url" "${_release:-v$pkgver}" "${source[0]:-}"' bash "$pkgbuild")
	IFS=$'\t' read -r next_version url tag source_entry <<<"$metadata"
	if [[ ! $url =~ ^https://github.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/?$ ]]; then
		printf 'template url must identify a GitHub repository: %s\n' "$template" >&2
		exit 1
	fi
	repo=${BASH_REMATCH[1]}
	downloads="$work/downloads/$repo/$tag"
	if [[ -n $source_entry ]]; then
		asset_url=${source_entry#*::}
		filename=${source_entry%%::*}
		filename=${filename##*/}
		mkdir -p "$downloads"
		if [[ ! -f $downloads/$filename ]]; then
			curl --fail --silent --show-error --location "$asset_url" -o "$downloads/$filename"
		fi
		checksum=$(sha256sum "$downloads/$filename")
		checksum=${checksum%% *}
		sed -i "s/@SHA256@/$checksum/g" "$pkgbuild"
	else
		if [[ ! -f $downloads/SHA256SUMS ]]; then
			mkdir -p "$downloads"
			if ! gh release download "$tag" --repo "$repo" --pattern SHA256SUMS --dir "$downloads" 2>/dev/null; then
				gh api "repos/$repo/releases/tags/$tag" \
					--jq '.assets[] | select(.digest != null) | "\(.digest | sub("^sha256:"; ""))  \(.name)"' \
					>"$downloads/SHA256SUMS"
			fi
		fi
		checksums=()
		while read -r checksum filename; do
			checksums["$filename"]=$checksum
		done <"$downloads/SHA256SUMS"

		while read -r architecture url; do
			filename=${url##*/}
			checksum=${checksums[$filename]:-}
			if [[ ! $checksum =~ ^[[:xdigit:]]{64}$ ]]; then
				printf 'missing or invalid upstream checksum: %s\n' "$filename" >&2
				exit 1
			fi
			if [[ $next_version != "$published_version" ]]; then
				if [[ ! -f $downloads/$filename ]]; then
					gh release download "$tag" --repo "$repo" --pattern "$filename" --dir "$downloads"
				fi
				printf '%s  %s\n' "$checksum" "$downloads/$filename" | sha256sum --check
			fi
			sed -i "s/@SHA256_${architecture^^}@/$checksum/g" "$pkgbuild"
		done < <(bash -c '
			source "$1"
			for architecture in "${arch[@]}"; do
				declare -n sources="source_${architecture}"
				printf "%s %s\n" "$architecture" "${sources[0]}"
			done
		' bash "$pkgbuild")
	fi
	if [[ $(<"$pkgbuild") =~ @(VERSION|SHA256(_[A-Z0-9_]+)?)@ ]]; then
		printf 'unfilled template: %s\n' "$template" >&2
		exit 1
	fi
	makepkg --dir "$directory" --printsrcinfo >"$directory/.SRCINFO"
	printf 'prepared %s from %s %s\n' "$package" "$repo" "$tag"
done

for recipe in */PKGBUILD; do
	package=${recipe%/PKGBUILD}
	directory="$work/packages/$package"
	mkdir "$directory"
	cp "$recipe" "$directory/PKGBUILD"
	current=$(jq -r --arg name "$package" \
		'[.results[] | select(.Name == $name)][0].Version // ""' <<<"$published")
	if [[ -n $current ]]; then
		version=${current%-*}
		published_version=${version#*:}
		revision=${current##*-}
		sed -i -e "s/^pkgver=.*/pkgver=$published_version/" \
			-e "s/^pkgrel=.*/pkgrel=$revision/" "$directory/PKGBUILD"
	fi
	makepkg --dir "$directory" --printsrcinfo >"$directory/.SRCINFO"
	printf 'prepared %s\n' "$package"
done

# Do not expose partial output if a check fails.
mkdir -p "$out"
cp -a "$work/packages/." "$out/"
printf 'generated AUR recipes in %s\n' "$out"
