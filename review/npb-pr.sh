#!/usr/bin/env nix
#!nix shell --extra-experimental-features nix-command --extra-experimental-features flakes nixpkgs#bash nixpkgs#curl nixpkgs#git nixpkgs#jq github:samestep/npb --command bash
# shellcheck shell=bash

set -euo pipefail

# Guard against stale TMPDIR inherited from an exited nix-shell (e.g. inside tmux).
if [ -n "${TMPDIR:-}" ] && [ ! -d "$TMPDIR" ]; then
	export TMPDIR=/tmp
fi

usage() {
	cat <<'EOF'
Usage: npb-pr.sh [--channel <name>] <PR_NUMBER> [npb args...]

Reviews a NixOS/nixpkgs PR with `npb` pinned to the latest Hydra-cached channel
commit from channels.nixos.org (`--base <commit> --pr <PR>`), pre-checking in
git that the PR applies cleanly and falling back to `npb --pr <PR>` on
conflicts.

Options:
  -c, --channel <name>  Channel to use (default: inferred from PR target branch)
      --no-channel      Skip channel lookup and run normal `npb --pr <PR>`
  -h, --help            Show this help

All other arguments (e.g. -C, -s, --no-tests, --retry, -p) are passed to npb.
EOF
}

git_clean() {
	local repo="$1"
	shift
	GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "$repo" "$@"
}

has_npb_13() {
	command -v npb >/dev/null 2>&1 || return 1
	local v
	v=$(npb --version 2>/dev/null | awk '{print $NF}')
	[ -n "$v" ] && [ "$(printf '%s\n1.3.0\n' "$v" | sort -V | head -n1)" = "1.3.0" ]
}

infer_channels() {
	local base_ref="$1"
	local os
	os=$(uname -s)

	case "$base_ref" in
	master)
		if [ "$os" = "Darwin" ]; then
			echo "nixpkgs-unstable"
		else
			echo "nixos-unstable"
			echo "nixos-unstable-small"
		fi
		;;
	release-*)
		local ver="${base_ref#release-}"
		if [ "$os" = "Darwin" ]; then
			echo "nixpkgs-${ver}-darwin"
		else
			echo "nixos-${ver}"
			echo "nixos-${ver}-small"
		fi
		;;
	*)
		if [ "$os" = "Darwin" ]; then
			echo "nixpkgs-unstable"
		else
			echo "nixos-unstable"
			echo "nixos-unstable-small"
		fi
		;;
	esac
}

can_apply_pr_to_base() {
	local repo="$1" base="$2" fork="$3" pr_head="$4"
	local tmpidx
	tmpidx=$(mktemp -u)
	# Bake literal path into trap so RETURN never hits unbound local vars.
	# shellcheck disable=SC2064
	trap "rm -f $(printf '%q' "$tmpidx")" RETURN

	GIT_INDEX_FILE="$tmpidx" git_clean "$repo" read-tree "$base" &&
		git_clean "$repo" diff --binary --full-index "$fork" "$pr_head" |
		GIT_INDEX_FILE="$tmpidx" git_clean "$repo" apply --cached --check 2>/dev/null
}

can_apply_patch_to_base() {
	local repo="$1" base="$2" patch_file="$3"
	local tmpidx
	tmpidx=$(mktemp -u)
	# shellcheck disable=SC2064
	trap "rm -f $(printf '%q' "$tmpidx")" RETURN

	GIT_INDEX_FILE="$tmpidx" git_clean "$repo" read-tree "$base" &&
		GIT_INDEX_FILE="$tmpidx" git_clean "$repo" apply --cached --check "$patch_file" 2>/dev/null
}

format_report() {
	awk '
	BEGIN { state = 0 }
	state == 0 && /^## \[`npb`\]/ {
		sub(/^## /, "#### ")
		print $0
		print ""
		print "<details><summary>Expand this for more info</summary>"
		print ""
		print "<p><p/>"
		print "To reproduce this, run:"
		print ""
		print "<p><p/>"
		print ""
		state = 1
		next
	}
	state == 1 {
		if ($0 ~ /^<details><summary>Expand this for a reproducible command/) {
			in_multi = 1
			next
		}
		if (in_multi && $0 == "</details>") {
			in_multi = 0
			next
		}
		if ($0 == "<details><summary>Expand this for a legend of all symbols below.</summary>") {
			state = 2
			skip_blank = 1
			next
		}
		if (!seen_repro && $0 == "") next
		seen_repro = 1
		print $0
		next
	}
	state == 2 {
		if (skip_blank && $0 == "") {
			skip_blank = 0
			next
		}
		skip_blank = 0
		print $0
		if ($0 == "</details>") {
			state = 3
		}
		next
	}
	{ print $0 }
	'
}

run_npb() {
	npb "$@" | format_report
}

main() {
	local upstream="https://github.com/NixOS/nixpkgs.git"
	local channel=""
	local no_channel=0
	local explicit_base=""
	local pr=""
	local repo="."
	local npb_args=()

	while [ $# -gt 0 ]; do
		case "$1" in
		-h | --help)
			usage
			exit 0
			;;
		-c | --channel)
			channel="${2:?missing value for $1}"
			shift 2
			;;
		--channel=*)
			channel="${1#--channel=}"
			shift
			;;
		--no-channel)
			no_channel=1
			shift
			;;
		-C)
			repo="${2:?missing value for -C}"
			npb_args+=("-C" "$repo")
			shift 2
			;;
		-C*)
			repo="${1#-C}"
			npb_args+=("$1")
			shift
			;;
		--base=*)
			no_channel=1
			explicit_base="${1#--base=}"
			npb_args+=("$1")
			shift
			;;
		--base)
			no_channel=1
			explicit_base="${2:?missing value for $1}"
			npb_args+=("$1" "$explicit_base")
			shift 2
			;;
		--no-merge)
			no_channel=1
			npb_args+=("$1")
			shift
			;;
		-s | --system | -p | --package | --overlay | --head | --patch)
			npb_args+=("$1" "${2:?missing value for $1}")
			shift 2
			;;
		--)
			shift
			npb_args+=("$@")
			break
			;;
		-*)
			npb_args+=("$1")
			shift
			;;
		*)
			if [ -z "$pr" ]; then
				pr="$1"
			else
				npb_args+=("$1")
			fi
			shift
			;;
		esac
	done

	if [ -z "$pr" ] || ! [[ "$pr" =~ ^[0-9]+$ ]]; then
		usage >&2
		exit 1
	fi

	if ! git_clean "$repo" rev-parse --git-dir >/dev/null 2>&1; then
		echo "error: '$repo' is not a git repository (cd into nixpkgs or pass -C <path>)" >&2
		exit 1
	fi

	local is_shallow
	is_shallow=$(git_clean "$repo" rev-parse --is-shallow-repository)

	if [ "$is_shallow" = "true" ]; then
		local tmp_merge_ref="refs/npb-pr-${pr}-$$/merge"
		local patch_file
		patch_file=$(mktemp --suffix=.patch)
		local repo_q merge_q patch_q
		printf -v repo_q '%q' "$repo"
		printf -v merge_q '%q' "$tmp_merge_ref"
		printf -v patch_q '%q' "$patch_file"
		local cleanup_cmd="GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C $repo_q update-ref -d $merge_q 2>/dev/null || true; rm -f $patch_q"
		# shellcheck disable=SC2064
		trap "$cleanup_cmd" EXIT

		if ! git_clean "$repo" fetch -q --depth=2 --force "$upstream" \
			"refs/pull/$pr/merge:$tmp_merge_ref" 2>/dev/null; then
			echo "No PR merge ref available (closed/merged/conflicted); running npb --pr $pr" >&2
			run_npb --pr "$pr" "${npb_args[@]}"
			return
		fi

		local target_sha merge_sha
		target_sha=$(git_clean "$repo" rev-parse "${tmp_merge_ref}^1")
		merge_sha=$(git_clean "$repo" rev-parse "$tmp_merge_ref")
		git_clean "$repo" diff --binary --full-index "$target_sha" "$merge_sha" >"$patch_file"

		if [ "$no_channel" -eq 1 ]; then
			if [ -n "$explicit_base" ]; then
				if [ -s "$patch_file" ]; then
					run_npb --head "$explicit_base" --patch "$patch_file" "${npb_args[@]}"
				else
					run_npb --head "$explicit_base" "${npb_args[@]}"
				fi
			else
				run_npb --base "$target_sha" --head "$merge_sha" "${npb_args[@]}"
			fi
			return
		fi

		local channels=()
		if [ -n "$channel" ]; then
			channels=("$channel")
		else
			local auth_hdr=()
			local tok="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
			[ -n "$tok" ] && auth_hdr=(-H "Authorization: Bearer $tok")

			local base_ref
			base_ref=$(curl -fsSL "${auth_hdr[@]}" "https://api.github.com/repos/NixOS/nixpkgs/pulls/$pr" |
				jq -r '.base.ref // "master"' 2>/dev/null || echo "master")
			local ch
			while IFS= read -r ch; do
				[ -n "$ch" ] && channels+=("$ch")
			done < <(infer_channels "$base_ref")
		fi

		local ch base
		for ch in "${channels[@]}"; do
			base=$(curl -fsSL "https://channels.nixos.org/$ch/git-revision" 2>/dev/null || true)
			[ -n "$base" ] || continue

			git_clean "$repo" cat-file -e "$base^{commit}" 2>/dev/null ||
				git_clean "$repo" fetch -q --depth=1 "$upstream" "$base"

			if can_apply_patch_to_base "$repo" "$base" "$patch_file"; then
				echo "Using $ch ($base) as --base for PR #$pr" >&2
				if [ -s "$patch_file" ]; then
					run_npb --base "$base" --head "$base" --patch "$patch_file" "${npb_args[@]}"
				else
					run_npb --base "$base" --head "$base" "${npb_args[@]}"
				fi
				return
			fi
			echo "PR #$pr conflicts with $ch ($base)" >&2
		done

		echo "All candidate channels conflicted; falling back to merge target $target_sha" >&2
		run_npb --base "$target_sha" --head "$merge_sha" "${npb_args[@]}"
		return
	fi

	if [ "$no_channel" -eq 1 ]; then
		run_npb --pr "$pr" "${npb_args[@]}"
		return
	fi

	if ! has_npb_13; then
		echo "warning: npb < 1.3.0 does not support --base with --pr; running npb --pr $pr" >&2
		run_npb --pr "$pr" "${npb_args[@]}"
		return
	fi

	local tmp_head_ref="refs/npb-pr-${pr}-$$/head"
	local tmp_merge_ref="refs/npb-pr-${pr}-$$/merge"
	local repo_q head_q merge_q
	printf -v repo_q '%q' "$repo"
	printf -v head_q '%q' "$tmp_head_ref"
	printf -v merge_q '%q' "$tmp_merge_ref"
	local cleanup_cmd="GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C $repo_q update-ref -d $head_q 2>/dev/null || true; GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C $repo_q update-ref -d $merge_q 2>/dev/null || true"
	# Bake literal values into EXIT trap so it remains valid after main returns.
	# shellcheck disable=SC2064
	trap "$cleanup_cmd" EXIT

	if ! git_clean "$repo" fetch -q --force "$upstream" \
		"refs/pull/$pr/head:$tmp_head_ref" \
		"refs/pull/$pr/merge:$tmp_merge_ref" 2>/dev/null; then
		echo "No PR merge ref available (closed/merged/conflicted); running npb --pr $pr" >&2
		eval "$cleanup_cmd"
		trap - EXIT
		run_npb --pr "$pr" "${npb_args[@]}"
		return
	fi

	local fork
	fork=$(git_clean "$repo" merge-base "${tmp_merge_ref}^1" "$tmp_head_ref")

	local channels=()
	if [ -n "$channel" ]; then
		channels=("$channel")
	else
		local auth_hdr=()
		local tok="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
		[ -n "$tok" ] && auth_hdr=(-H "Authorization: Bearer $tok")

		local base_ref
		base_ref=$(curl -fsSL "${auth_hdr[@]}" "https://api.github.com/repos/NixOS/nixpkgs/pulls/$pr" |
			jq -r '.base.ref // "master"' 2>/dev/null || echo "master")
		local ch
		while IFS= read -r ch; do
			[ -n "$ch" ] && channels+=("$ch")
		done < <(infer_channels "$base_ref")
	fi

	local ch base
	for ch in "${channels[@]}"; do
		base=$(curl -fsSL "https://channels.nixos.org/$ch/git-revision" 2>/dev/null || true)
		[ -n "$base" ] || continue

		git_clean "$repo" cat-file -e "$base^{commit}" 2>/dev/null ||
			git_clean "$repo" fetch -q "$upstream" "$base"

		if can_apply_pr_to_base "$repo" "$base" "$fork" "$tmp_head_ref"; then
			echo "Using $ch ($base) as --base for PR #$pr" >&2
			eval "$cleanup_cmd"
			trap - EXIT
			run_npb --base "$base" --pr "$pr" "${npb_args[@]}"
			return
		fi
		echo "PR #$pr conflicts with $ch ($base)" >&2
	done

	echo "All candidate channels conflicted; falling back to npb --pr $pr" >&2
	eval "$cleanup_cmd"
	trap - EXIT
	run_npb --pr "$pr" "${npb_args[@]}"
}

# Support both direct execution (via nix shell shebang) and `curl ... | bash -s -- ...`.
if ! has_npb_13 ||
	! command -v jq >/dev/null 2>&1 ||
	! command -v curl >/dev/null 2>&1 ||
	! command -v git >/dev/null 2>&1; then
	npb_flake="${NPB_FLAKE:-github:samestep/npb}"

	tmp_script=$(mktemp --suffix=.sh)
	{
		echo "set -euo pipefail"
		declare -f usage git_clean has_npb_13 infer_channels can_apply_pr_to_base can_apply_patch_to_base format_report run_npb main
		echo 'main "$@"'
	} >"$tmp_script"
	args_quoted=""
	if [ $# -gt 0 ]; then
		printf -v args_quoted ' %q' "$@"
	fi
	exec nix --extra-experimental-features "nix-command flakes" shell \
		nixpkgs#bash nixpkgs#curl nixpkgs#git nixpkgs#jq "$npb_flake" \
		--command bash -c \
		"$(printf 'trap "rm -f %q" EXIT; bash %q' "$tmp_script" "$tmp_script")${args_quoted}"
fi

main "$@"
