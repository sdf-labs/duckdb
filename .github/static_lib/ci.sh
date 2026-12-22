#!/usr/bin/env bash
# Build a static DuckDB library that contains the internal C++ symbols.
# The official Windows duckdb.dll exports only the DUCKDB_API symbols.
#
# Usage:
#   ci.sh describe
#   ci.sh build BUILD_DIR
#   ci.sh package BUILD_DIR PLATFORM DIST_DIR
#   ci.sh headers DIST_DIR
#   ci.sh smoke-test PACKAGE_DIR BUILD_DIR
set -euo pipefail
shopt -s nullglob

source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) os=windows ;;
Darwin) os=macos ;;
*) os=linux ;;
esac

fail() {
	echo "error: $*" >&2
	exit 1
}

native_path() {
	if [[ $os == windows ]]; then
		cygpath -m "$1"
	else
		printf '%s\n' "$1"
	fi
}

compiler_args=()
if [[ $os == windows ]]; then
	compiler_args=(-DCMAKE_C_COMPILER=cl -DCMAKE_CXX_COMPILER=cl)
fi

# A fork does not have the upstream release tags. Thus add a local tag for
# each upstream release commit that HEAD contains.
cmd_describe() {
	local upstream_url=${DUCKDB_UPSTREAM_URL:-https://github.com/duckdb/duckdb.git}
	git -C "$source_dir" ls-remote --tags "$upstream_url" 'v*.*.*' | while read -r sha ref; do
		local tag=${ref#refs/tags/}
		tag=${tag%'^{}'}
		if ! git -C "$source_dir" rev-parse --quiet --verify "refs/tags/$tag" >/dev/null &&
			git -C "$source_dir" merge-base --is-ancestor "$sha" HEAD 2>/dev/null; then
			git -C "$source_dir" tag "$tag" "$sha"
		fi
	done
	git -C "$source_dir" describe --tags --long --match 'v*.*.*'
}

cmd_build() {
	local build_dir=$1
	local args=(
		-G Ninja
		-DCMAKE_BUILD_TYPE=Release
		-DDUCKDB_EXTENSION_CONFIGS="$(native_path "$source_dir/.github/config/bundled_extensions.cmake")"
		-DENABLE_EXTENSION_AUTOLOADING=1
		-DENABLE_EXTENSION_AUTOINSTALL=1
		-DBUILD_SHELL=0
		-DBUILD_UNITTESTS=0
	)
	args+=(${compiler_args[@]+"${compiler_args[@]}"})
	if [[ -n ${OVERRIDE_GIT_DESCRIBE:-} ]]; then
		args+=(-DOVERRIDE_GIT_DESCRIBE="$OVERRIDE_GIT_DESCRIBE")
	fi

	# DUCKDB_STATIC_BUILD makes DUCKDB_API empty. Thus the objects do not
	# export symbols, and the consumers do not import them from a DLL.
	export CFLAGS="${CFLAGS:-} -DDUCKDB_STATIC_BUILD"
	export CXXFLAGS="${CXXFLAGS:-} -DDUCKDB_STATIC_BUILD"

	cmake -S "$(native_path "$source_dir")" -B "$(native_path "$build_dir")" "${args[@]}"
	cmake --build "$(native_path "$build_dir")" --target duckdb_static
}

# Print the BUILD_INFO.txt lines that identify the DuckDB source.
source_info() {
	local describe commit
	describe=${OVERRIDE_GIT_DESCRIBE:-$(git -C "$source_dir" describe --tags --long --match 'v*.*.*')}
	commit=$(git -C "$source_dir" rev-parse HEAD)
	echo "git_describe=$describe"
	echo "git_commit=$commit"
}

# Usage: zip_stage DIST_DIR NAME ENTRY...
# Zip the entries of DIST_DIR/NAME into DIST_DIR/NAME.zip, and write the
# SHA-256 of the zip file into DIST_DIR/NAME.zip.sha256.
zip_stage() {
	local dist_dir=$1 name=$2
	shift 2
	(cd "$dist_dir/$name" && cmake -E tar cf "../$name.zip" --format=zip "$@")
	(cd "$dist_dir" && cmake -E sha256sum "$name.zip" >"$name.zip.sha256")
}

cmd_package() {
	local build_dir platform dist_dir
	build_dir=$(cd "$1" && pwd)
	platform=$2
	mkdir -p "$3"
	dist_dir=$(cd "$3" && pwd)

	local name=libduckdb-static-$platform
	local stage_dir=$dist_dir/$name
	rm -rf "$stage_dir" "$dist_dir/$name.zip" "$dist_dir/$name.zip.sha256"
	mkdir -p "$stage_dir/lib"

	local library defines system_libs core inputs
	if [[ $os == windows ]]; then
		library=duckdb_static.lib
		core=$build_dir/src/duckdb_static.lib
		inputs=("$build_dir"/third_party/*/duckdb_*.lib "$build_dir"/extension/*/*_extension.lib)
		# The library uses _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR to stay
		# compatible with the msvcp140.dll of MSVC 2019.
		defines="DUCKDB_STATIC_BUILD _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR"
		system_libs="ws2_32 rstrtmgr bcrypt"
	else
		library=libduckdb_static.a
		core=$build_dir/src/libduckdb_static.a
		inputs=("$build_dir"/third_party/*/libduckdb_*.a "$build_dir"/extension/*/lib*_extension.a)
		defines="DUCKDB_STATIC_BUILD"
		if [[ $os == linux ]]; then
			system_libs="pthread dl"
		else
			system_libs=""
		fi
	fi
	[[ -f $core ]] || fail "$core does not exist. Do 'ci.sh build' first."
	inputs=("$core" "${inputs[@]}")

	local output=$stage_dir/lib/$library
	case $os in
	windows)
		local native_inputs=() input
		for input in "${inputs[@]}"; do
			native_inputs+=("$(native_path "$input")")
		done
		lib -nologo -out:"$(native_path "$output")" "${native_inputs[@]}"
		;;
	macos)
		libtool -static -no_warning_for_no_symbols -o "$output" "${inputs[@]}"
		;;
	linux)
		{
			echo "create $output"
			printf 'addlib %s\n' "${inputs[@]}"
			echo "save"
			echo "end"
		} | ar -M
		;;
	esac

	local extensions=() input base
	for input in "${inputs[@]}"; do
		base=$(basename "$input")
		if [[ $base == *_extension.* ]]; then
			base=${base#lib}
			extensions+=("${base%_extension.*}")
		fi
	done

	local compiler_files=("$build_dir"/CMakeFiles/*/CMakeCXXCompiler.cmake)
	[[ ${#compiler_files[@]} -gt 0 ]] || fail "no CMakeCXXCompiler.cmake in $build_dir/CMakeFiles"
	local compiler_id compiler_version
	compiler_id=$(sed -n 's/^set(CMAKE_CXX_COMPILER_ID "\(.*\)")$/\1/p' "${compiler_files[0]}")
	compiler_version=$(sed -n 's/^set(CMAKE_CXX_COMPILER_VERSION "\(.*\)")$/\1/p' "${compiler_files[0]}")

	cp -R "$source_dir/src/include" "$stage_dir/include"
	{
		source_info
		cat <<EOF
platform=$platform
library=lib/$library
defines=$defines
system_libs=$system_libs
extensions=${extensions[*]:-}
compiler=$compiler_id $compiler_version
EOF
	} >"$stage_dir/BUILD_INFO.txt"
	cat "$stage_dir/BUILD_INFO.txt"

	zip_stage "$dist_dir" "$name" BUILD_INFO.txt include lib
	ls -l "$output" "$dist_dir/$name.zip"
}

# The headers are the same for all platforms. Thus a release has one headers
# zip file, and the consumers of the official DuckDB libraries can use it.
cmd_headers() {
	mkdir -p "$1"
	local dist_dir name=libduckdb-headers
	dist_dir=$(cd "$1" && pwd)
	local stage_dir=$dist_dir/$name
	rm -rf "$stage_dir" "$dist_dir/$name.zip" "$dist_dir/$name.zip.sha256"
	mkdir -p "$stage_dir"

	cp -R "$source_dir/src/include" "$stage_dir/include"
	source_info >"$stage_dir/BUILD_INFO.txt"
	cat "$stage_dir/BUILD_INFO.txt"

	zip_stage "$dist_dir" "$name" BUILD_INFO.txt include
	ls -l "$dist_dir/$name.zip"
}

cmd_smoke_test() {
	local package_dir build_dir
	package_dir=$(cd "$1" && pwd)
	build_dir=$2
	local args=(
		-G Ninja
		-DCMAKE_BUILD_TYPE=Release
		-DDUCKDB_PACKAGE_DIR="$(native_path "$package_dir")"
	)
	args+=(${compiler_args[@]+"${compiler_args[@]}"})

	cmake -S "$(native_path "$source_dir/.github/static_lib/smoke")" -B "$(native_path "$build_dir")" "${args[@]}"
	cmake --build "$(native_path "$build_dir")"

	local extensions
	extensions=$(sed -n 's/^extensions=//p' "$package_dir/BUILD_INFO.txt")
	# shellcheck disable=SC2086 # The extension names are separate arguments.
	(cd "$build_dir" && ./smoke $extensions)
}

command=${1:-}
[[ $# -gt 0 ]] && shift
case $command in
describe) cmd_describe "$@" ;;
build) cmd_build "$@" ;;
package) cmd_package "$@" ;;
headers) cmd_headers "$@" ;;
smoke-test) cmd_smoke_test "$@" ;;
*) fail "usage: ci.sh describe | build BUILD_DIR | package BUILD_DIR PLATFORM DIST_DIR | headers DIST_DIR | smoke-test PACKAGE_DIR BUILD_DIR" ;;
esac
