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

	metadata=$(bash -c 'source "$1"; printf "%s\t%s\t%s\t%s" "$pkgver" "$url" "${_release:-v$pkgver}" "${_checksums_url:-}"' bash "$pkgbuild")
	IFS=$'\t' read -r next_version url tag checksums_url <<<"$metadata"
	if [[ -n $checksums_url ]]; then
		if [[ $checksums_url != https://* ]]; then
			printf 'template _checksums_url must use https: %s\n' "$template" >&2
			exit 1
		fi
		downloads="$work/downloads/$package/$next_version"
		if [[ ! -f $downloads/SHA256SUMS ]]; then
			mkdir -p "$downloads"
			curl --fail --silent --show-error --location "$checksums_url" -o "$downloads/SHA256SUMS"
		fi
		source_label=$checksums_url
	else
		if [[ ! $url =~ ^https://github.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/?$ ]]; then
			printf 'template url must identify a GitHub repository: %s\n' "$template" >&2
			exit 1
		fi
		repo=${BASH_REMATCH[1]}
		downloads="$work/downloads/$repo/$tag"
		if [[ ! -f $downloads/SHA256SUMS ]]; then
			mkdir -p "$downloads"
			gh release download "$tag" --repo "$repo" --pattern SHA256SUMS --dir "$downloads"
		fi
		source_label="$repo $tag"
	fi
	checksums=()
	while read -r checksum filename; do
		checksums["$filename"]=$checksum
	done <"$downloads/SHA256SUMS"

	while read -r architecture entry; do
		asset_url=${entry#*::}
		filename=${asset_url##*/}
		checksum=${checksums[$filename]:-}
		if [[ ! $checksum =~ ^[[:xdigit:]]{64}$ ]]; then
			printf 'missing or invalid upstream checksum: %s\n' "$filename" >&2
			exit 1
		fi
		placeholder="@SHA256_${architecture^^}@"
		if [[ $next_version != "$published_version" ]]; then
			if [[ ! -f $downloads/$filename ]]; then
				if [[ -n $checksums_url ]]; then
					curl --fail --silent --show-error --location \
						"${asset_url//$placeholder/$checksum}" -o "$downloads/$filename"
				else
					gh release download "$tag" --repo "$repo" --pattern "$filename" --dir "$downloads"
				fi
			fi
			printf '%s  %s\n' "$checksum" "$downloads/$filename" | sha256sum --check
		fi
		sed -i "s/$placeholder/$checksum/g" "$pkgbuild"
	done < <(bash -c '
		source "$1"
		for architecture in "${arch[@]}"; do
			declare -n sources="source_${architecture}"
			printf "%s %s\n" "$architecture" "${sources[0]}"
		done
	' bash "$pkgbuild")
	if [[ $(<"$pkgbuild") =~ @(VERSION|SHA256_[A-Z0-9_]+)@ ]]; then
		printf 'unfilled template: %s\n' "$template" >&2
		exit 1
	fi
	makepkg --dir "$directory" --printsrcinfo >"$directory/.SRCINFO"
	printf 'prepared %s from %s\n' "$package" "$source_label"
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
