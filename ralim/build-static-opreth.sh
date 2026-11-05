#!/usr/bin/env bash
# Build a fully static (musl-linked) op-reth binary.
#
# Why "static" has to mean musl: statically linking glibc is not a real option —
# glibc resolves hostnames through NSS modules it `dlopen`s at runtime, so a
# `-static` glibc op-reth would either fail or silently lose DNS, which a node
# needs for its dnsdisc bootnodes. The musl target has `crt-static` on by default
# and a self-contained resolver, so the result genuinely has no PT_INTERP: one
# file, `ldd` says "statically linked" (it is static-pie), and it does not care that the
# Rocky host ships glibc 2.34.
#
# Why the build host is glibc and only the *output* is musl: op-reth's C
# dependencies impose two requirements that pull in opposite directions.
#
#   1. bindgen (reth-mdbx-sys, librocksdb-sys, libproc) `dlopen`s libclang. A
#      build script is compiled for the *host* triple, so on a musl host it is
#      itself static, and musl's static dlopen is a stub — bindgen dies with
#      "the libclang shared library could not be opened: Dynamic loading not
#      supported". This rules out building natively inside Alpine, however
#      appealing that looks.
#   2. rocksdb is a hard dependency of reth-provider (`rocksdb.workspace = true`,
#      behind no feature gate), so the musl side needs a C++ compiler and a
#      musl-built libstdc++ — which Debian/Ubuntu's `musl-tools` does not ship.
#
# cross-rs's musl image satisfies both: Ubuntu userland (so build scripts are
# dynamic and bindgen works) plus a full musl cross toolchain including g++ and
# a musl-built libstdc++.a. This script adds the workspace's pinned
# Rust toolchain to it and drives plain cargo, so the only thing the build host
# needs is docker or podman.
#
# Usage:
#   ./ralim/build-static-opreth.sh                        # release, crate default features
#   ./ralim/build-static-opreth.sh --profile maxperf       # what upstream ships; slow, RAM hungry
#   ./ralim/build-static-opreth.sh --no-jemalloc           # drop jemalloc (see --help)
#   ./ralim/build-static-opreth.sh --ca-cert ~/ca.pem      # behind a TLS-inspecting proxy (Zscaler)
#   ./ralim/build-static-opreth.sh --help
set -euo pipefail

TRIPLE="x86_64-unknown-linux-musl"
PROFILE="release"
FEATURES=""
NO_JEMALLOC=0
ENGINE=""
CA_CERT=""
OUT=""
JOBS=""
REBUILD_IMAGE=0
CLEAN=0
CHECK=0
GIT_VERSION=""

usage() {
	# The header comment block, up to the first non-comment line.
	awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
	cat <<'EOF'

Options:
  --target T       x86_64-unknown-linux-musl (default) or aarch64-unknown-linux-musl
  --profile P      cargo profile: release (default), maxperf, profiling, dev
  --features "..." extra cargo features, added to the op-reth crate defaults
                   (jemalloc, otlp, js-tracer, keccak-cache-global, asm-keccak,
                   reth-optimism-evm/portable)
  --no-jemalloc    build with the system (musl) allocator instead of jemalloc.
                   Only for when jemalloc itself fails to build — musl's malloc
                   is markedly slower under a node's allocation pattern.
  --engine E       docker or podman (default: whichever is on PATH)
  --ca-cert PATH   extra CA certificate to trust inside the builder, for
                   networks that terminate TLS (Zscaler et al). Without it `apt`
                   and `cargo fetch` fail with "unknown issuer" on such a network.
  --out PATH       where to write the finished binary
                   (default: ralim/dist/op-reth-<triple>)
  --jobs N         cargo build jobs (default: container default)
  --git-version V  version reported by `op-reth --version` and in the p2p
                   client id (default: the op-reth/v* tag at HEAD, else the
                   nearest op-reth/v* tag below it, i.e. the base tag;
                   looked up on upstream when this clone has no such tag)
  --check         cargo check instead of cargo build: finds musl source errors
                   in minutes instead of at the end of a full build, and skips
                   the link and the static-binary check
  --rebuild-image  rebuild the builder image even if it already exists
  --clean          delete this build's cache volumes, then exit
  -h, --help       this text

The builder images are amd64-only, because that is all cross-rs publishes. On an
x86_64 build host they run natively; anywhere else they run under emulation, and
a workspace this size then takes hours.
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--target) TRIPLE="$2"; shift 2 ;;
	--profile) PROFILE="$2"; shift 2 ;;
	--features) FEATURES="$2"; shift 2 ;;
	--no-jemalloc) NO_JEMALLOC=1; shift ;;
	--engine) ENGINE="$2"; shift 2 ;;
	--ca-cert) CA_CERT="$2"; shift 2 ;;
	--out) OUT="$2"; shift 2 ;;
	--jobs) JOBS="$2"; shift 2 ;;
	--git-version) GIT_VERSION="$2"; shift 2 ;;
	--check) CHECK=1; shift ;;
	--rebuild-image) REBUILD_IMAGE=1; shift ;;
	--clean) CLEAN=1; shift ;;
	-h | --help) usage; exit 0 ;;
	*) echo "build-static-opreth: unknown argument: $1" >&2; usage >&2; exit 2 ;;
	esac
done

cd "$(git rev-parse --show-toplevel)"
ROOT="$PWD"

# op-reth's --version and p2p client id come from the op-version crate, which
# reads GIT_VERSION, GIT_COMMIT, GIT_DATE and BUILD_PROFILE with option_env! at
# compile time. Upstream's DockerfileOp gets them as build args from
# docker-bake.hcl; without them the binary reports "0.0.0-dev" and "unknown".
# Resolve them here, on the host, and hand them to cargo in the container.
GIT_COMMIT="$(git rev-parse HEAD)"
GIT_DATE="$(git show -s --format=%ct HEAD)"
if [ -z "$GIT_VERSION" ]; then
	GIT_VERSION="$(git tag --points-at HEAD --list 'op-reth/v*' | sort -V | tail -n 1)"
	[ -n "$GIT_VERSION" ] || GIT_VERSION="$(git describe --tags --abbrev=0 --match 'op-reth/v*' HEAD 2>/dev/null || true)"
	# A clone of the fork alone has no op-reth/v* tags: the fork does not carry
	# them, and fetching upstream tags pulls in all of upstream history. The base
	# commit is already here, though, so list upstream tag names with ls-remote
	# (no objects are downloaded), keep the ones whose commit is an ancestor of
	# HEAD, and take the nearest. That tag is stored locally so later runs skip
	# the network.
	if [ -z "$GIT_VERSION" ]; then
		UPSTREAM_URL="$(git remote get-url upstream 2>/dev/null || echo https://github.com/ethereum-optimism/optimism.git)"
		echo "==> no op-reth/v* tag in this clone; looking one up on $UPSTREAM_URL" >&2
		best="" best_dist="" peeled='^{}'
		while read -r sha ref; do
			# An annotated tag lists twice; the peeled line ("<tag>^{}") has the commit.
			case "$ref" in refs/tags/op-reth/v*"$peeled") ;; *) continue ;; esac
			git merge-base --is-ancestor "$sha" HEAD 2>/dev/null || continue
			dist="$(git rev-list --count "$sha..HEAD")"
			if [ -z "$best_dist" ] || [ "$dist" -lt "$best_dist" ]; then
				best="${ref%"$peeled"}" best_dist="$dist"
			fi
		done < <(git ls-remote --tags "$UPSTREAM_URL" 'op-reth/v*' || true)
		if [ -n "$best" ]; then
			GIT_VERSION="${best#refs/tags/}"
			git fetch --quiet --no-tags "$UPSTREAM_URL" "$best:$best" 2>/dev/null || true
			echo "==> base tag $GIT_VERSION ($best_dist commits below HEAD)" >&2
		fi
	fi
	GIT_VERSION="${GIT_VERSION#op-reth/}"
fi
if [ -z "$GIT_VERSION" ]; then
	echo "build-static-opreth: no op-reth/v* tag at or below HEAD, here or upstream" >&2
	echo "                     (a shallow clone lacks the base commit); pass --git-version" >&2
	exit 1
fi
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
	echo "build-static-opreth: WARNING: the working tree has uncommitted changes, so the" >&2
	echo "                     binary will not match commit ${GIT_COMMIT:0:10} exactly" >&2
fi

# cross-rs publishes only a moving `main` tag, and its contents change under it:
# the image built on 2026-10-30 swapped musl-cross-make (/usr/local/bin/
# x86_64-linux-musl-*) for crosstool-ng (/x-tools/<triple>/bin/<triple>-*).
# Pin by digest so that kind of change arrives as a deliberate bump rather than
# a broken build. To bump, take the digest from
#   docker buildx imagetools inspect ghcr.io/cross-rs/<triple>:main
# — nothing else has to change as long as the image keeps exporting
# CROSS_TOOLCHAIN_PREFIX and CROSS_SYSROOT, which is what the build reads.
case "$TRIPLE" in
x86_64-unknown-linux-musl) CROSS_DIGEST="sha256:33dc93e5cbd980965d76f1c60dbae655ae13dfe068bebbf48b1d38cfbc97120d" ;;
aarch64-unknown-linux-musl) CROSS_DIGEST="sha256:183f923c24aaf6220d0107a26a737cdec7c18dcf04c571b2c52fe49ed9f6045e" ;;
*)
	echo "build-static-opreth: unsupported --target $TRIPLE" >&2
	echo "                     (x86_64-unknown-linux-musl or aarch64-unknown-linux-musl)" >&2
	exit 2
	;;
esac

# cargo puts the `dev` profile in target/debug; every other profile uses its name.
PROFILE_DIR="$PROFILE"
if [ "$PROFILE" = "dev" ]; then PROFILE_DIR="debug"; fi

if [ -z "$ENGINE" ]; then
	for candidate in docker podman; do
		if command -v "$candidate" >/dev/null 2>&1; then ENGINE="$candidate"; break; fi
	done
fi
if [ -z "$ENGINE" ] || ! command -v "$ENGINE" >/dev/null 2>&1; then
	echo "build-static-opreth: need docker or podman on PATH (on Rocky: dnf install -y podman)" >&2
	exit 1
fi

VOL_TARGET="opreth-musl-target-$TRIPLE"
VOL_CARGO="opreth-musl-cargo"

if [ "$CLEAN" = 1 ]; then
	"$ENGINE" volume rm -f "$VOL_TARGET" "$VOL_CARGO" || true
	exit 0
fi

if [ -n "$CA_CERT" ] && [ ! -s "$CA_CERT" ]; then
	echo "build-static-opreth: --ca-cert $CA_CERT is missing or empty" >&2
	exit 1
fi

# cross-rs publishes these images for amd64 only, so anywhere else every rustc
# and cc invocation runs under QEMU.
case "$(uname -m)" in
x86_64 | amd64) ;;
*)
	echo "build-static-opreth: WARNING: the builder image is amd64-only and this host is" >&2
	echo "                     $(uname -m), so the build runs under emulation and will take" >&2
	echo "                     hours. Run this on the x86_64 target box instead." >&2
	;;
esac

# reth-optimism-chainspec's build.rs needs one of the two: the prebuilt archive,
# or the submodule to regenerate it from. Fail now rather than 40 minutes in.
if [ ! -f rust/op-reth/crates/chainspec/res/superchain-configs.tar ] &&
	[ ! -f superchain-registry/chainList.json ]; then
	echo "build-static-opreth: neither rust/op-reth/crates/chainspec/res/superchain-configs.tar" >&2
	echo "                     nor the superchain-registry submodule is present." >&2
	echo "                     Run: just update-superchain-registry-submodule" >&2
	exit 1
fi

# The archive is gitignored, so a clone that built an older tag still holds that
# tag's copy, and build.rs rejects it against the new .sha256 — but only once the
# container is well into the build. It is generated, so drop it here and let
# build.rs regenerate it from the submodule.
SC_TAR=rust/op-reth/crates/chainspec/res/superchain-configs.tar
if [ -f "$SC_TAR" ]; then
	want_sha="$(awk '{ print $1; exit }' "$SC_TAR.sha256")"
	if command -v sha256sum >/dev/null 2>&1; then
		have_sha="$(sha256sum "$SC_TAR" | awk '{ print $1 }')"
	else
		have_sha="$(shasum -a 256 "$SC_TAR" | awk '{ print $1 }')"
	fi
	if [ "$have_sha" != "$want_sha" ]; then
		if [ ! -f superchain-registry/chainList.json ]; then
			echo "build-static-opreth: $SC_TAR is stale (left over from another tag)" >&2
			echo "                     and the superchain-registry submodule is missing." >&2
			echo "                     Run: git submodule update --init --depth 1 -- superchain-registry" >&2
			exit 1
		fi
		echo "==> $SC_TAR is from another tag; removing it so build.rs regenerates it"
		rm -f "$SC_TAR"
	fi
fi

# `git pull` does not move submodules, so after a tag bump the checkout can sit
# at the old commit and regenerate an archive that fails the same hash check.
# `+` in `git submodule status` means checked out at something other than the pin.
if [ ! -f "$SC_TAR" ] && git submodule status -- superchain-registry 2>/dev/null | grep -q '^+'; then
	echo "build-static-opreth: the superchain-registry submodule is not at the commit this tag pins." >&2
	echo "                     Run: git submodule update --init --depth 1 -- superchain-registry" >&2
	exit 1
fi

CHANNEL="$(sed -n 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' rust/rust-toolchain.toml | head -1)"
if [ -z "$CHANNEL" ]; then
	echo "build-static-opreth: could not read the toolchain channel from rust/rust-toolchain.toml" >&2
	exit 1
fi

CROSS_IMAGE="ghcr.io/cross-rs/$TRIPLE@$CROSS_DIGEST"
# The digest is in the tag so that bumping the pin rebuilds the image by itself.
IMAGE="opreth-musl-builder:$CHANNEL-$TRIPLE-${CROSS_DIGEST:7:12}"
[ -n "$OUT" ] || OUT="$ROOT/ralim/dist/op-reth-$TRIPLE"
mkdir -p "$(dirname "$OUT")"
OUT_DIR="$(cd "$(dirname "$OUT")" && pwd)"   # absolute: the engine needs it for -v
OUT_NAME="$(basename "$OUT")"

echo "==> engine=$ENGINE target=$TRIPLE toolchain=$CHANNEL profile=$PROFILE"
echo "==> version=$GIT_VERSION commit=${GIT_COMMIT:0:10} date=$GIT_DATE"

# ---------------------------------------------------------------------------
# Builder image: cross-rs's musl toolchain image + the workspace's pinned Rust.
# Built from a scratch context so nothing of the repo is uploaded to the daemon.
# ---------------------------------------------------------------------------
if [ "$REBUILD_IMAGE" = 1 ] || ! "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
	CTX="$(mktemp -d)"
	trap 'rm -rf "$CTX"' EXIT
	if [ -n "$CA_CERT" ]; then cp "$CA_CERT" "$CTX/ca.pem"; else : >"$CTX/ca.pem"; fi
	cat >"$CTX/Dockerfile" <<'DOCKERFILE'
ARG CHANNEL=1
ARG TRIPLE=x86_64-unknown-linux-musl
ARG CROSS_IMAGE

# The pinned toolchain, with the musl target's std, from the official image —
# cheaper and more predictable than running rustup.sh in the builder.
FROM rust:${CHANNEL}-bookworm AS toolchain
ARG TRIPLE
COPY ca.pem /tmp/ca.pem
RUN if [ -s /tmp/ca.pem ]; then cat /tmp/ca.pem >> /etc/ssl/certs/ca-certificates.crt; fi
RUN rustup target add "$TRIPLE" && rustup component add rustfmt

# cross-rs's image carries the musl-cross toolchain (gcc *and* g++, with a
# musl-built libstdc++.a that librocksdb-sys needs) on an Ubuntu userland, so
# build scripts are dynamically linked and bindgen can dlopen libclang.
FROM ${CROSS_IMAGE}
COPY ca.pem /tmp/ca.pem
RUN if [ -s /tmp/ca.pem ]; then cat /tmp/ca.pem >> /etc/ssl/certs/ca-certificates.crt; fi
COPY --from=toolchain /usr/local/rustup /usr/local/rustup
COPY --from=toolchain /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup \
    PATH=/usr/local/cargo/bin:$PATH
RUN git --version && cargo --version \
 && "${CROSS_TOOLCHAIN_PREFIX:?the cross-rs image no longer exports CROSS_TOOLCHAIN_PREFIX}g++" --version \
 && test -d "${CROSS_SYSROOT:?the cross-rs image no longer exports CROSS_SYSROOT}"
DOCKERFILE
	echo "==> building $IMAGE"
	"$ENGINE" build --platform linux/amd64 \
		--build-arg "CHANNEL=$CHANNEL" --build-arg "TRIPLE=$TRIPLE" \
		--build-arg "CROSS_IMAGE=$CROSS_IMAGE" \
		-t "$IMAGE" "$CTX"
	rm -rf "$CTX"
	trap - EXIT
fi

# ---------------------------------------------------------------------------
# The build itself.
# ---------------------------------------------------------------------------
FEATURE_ARGS=()
if [ "$NO_JEMALLOC" = 1 ]; then
	# cargo cannot subtract a default feature, so restate the defaults minus jemalloc.
	FEATURE_ARGS+=(--no-default-features --features
		"otlp,js-tracer,keccak-cache-global,asm-keccak,reth-optimism-evm/portable${FEATURES:+,$FEATURES}")
elif [ -n "$FEATURES" ]; then
	FEATURE_ARGS+=(--features "$FEATURES")
fi

# Build state lives in engine-managed volumes, not on the bind mount. Three
# reasons, in order of how badly each bites:
#   - rootless podman (the Rocky default) remaps uids, so a container writing to
#     a bind-mounted target/ hits EPERM unless --userns=keep-id lines up exactly;
#   - a bind mount over virtiofs/9p (Docker Desktop) is not coherent enough for a
#     build this parallel — rustc has been seen to miss an rlib another rustc had
#     just written, surfacing as a bogus "can't find crate for alloy_primitives";
#   - nothing under the repo ends up root-owned.
# The repo itself is still mounted, because build.rs scripts read it (and
# reth-optimism-chainspec's may regenerate its superchain archive in place).
RUN_ARGS=(
	--rm --init
	--platform linux/amd64
	# Rocky enforces SELinux; without this a bind mount is denied rather than
	# relabelled. A no-op where SELinux is not in play.
	--security-opt label=disable
	-v "$ROOT:/src"
	-v "$VOL_TARGET:/build/target"
	-v "$VOL_CARGO:/build/cargo-home"
	-v "$OUT_DIR:/out"
	-e CARGO_HOME=/build/cargo-home
	-e CARGO_TARGET_DIR=/build/target
	-e CARGO_NET_RETRY=5
	-e CARGO_TERM_COLOR=always
	-e "HOST_UID=$(id -u)"
	-e "HOST_GID=$(id -g)"
	-e "OUT_NAME=$OUT_NAME"
	-e "CHECK=$CHECK"
	-e "GIT_VERSION=$GIT_VERSION"
	-e "GIT_COMMIT=$GIT_COMMIT"
	-e "GIT_DATE=$GIT_DATE"
	-e "BUILD_PROFILE=$PROFILE"
)
if [ -n "$JOBS" ]; then RUN_ARGS+=(-e "CARGO_BUILD_JOBS=$JOBS"); fi
# jemalloc bakes in the page size; aarch64 kernels may use 64K pages and a
# 4K-assuming build then aborts at startup. Mirrors op-reth's own Cross.toml.
if [ "$TRIPLE" = "aarch64-unknown-linux-musl" ]; then
	RUN_ARGS+=(-e JEMALLOC_SYS_WITH_LG_PAGE=16)
fi

# Killing the client does not kill the container, and an orphan holds cargo's
# package-cache lock — the next run then hangs on "Blocking waiting for file
# lock" forever. Name it and tear it down on any exit.
CONTAINER="opreth-musl-build-$$"
cleanup_container() { "$ENGINE" rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup_container EXIT INT TERM

"$ENGINE" run --name "$CONTAINER" "${RUN_ARGS[@]}" \
	-w /src/rust "$IMAGE" bash -euc '
		TRIPLE="$1"; PROFILE="$2"; PROFILE_DIR="$3"; shift 3
		git config --global --add safe.directory /src

		# rust-toolchain.toml pins the channel as e.g. "1.94", which rustup treats
		# as a name to resolve over the network even though the image already ships
		# that exact toolchain — left alone it re-downloads the channel on every
		# run. RUSTUP_TOOLCHAIN outranks rust-toolchain.toml, so pin it to what is
		# installed. Read the name off disk rather than from `rustup toolchain
		# list`, because invoking any rustup proxy is itself the trigger.
		RUSTUP_TOOLCHAIN="$(ls "${RUSTUP_HOME:-/usr/local/rustup}/toolchains" | head -1)"
		export RUSTUP_TOOLCHAIN
		[ -n "$RUSTUP_TOOLCHAIN" ] || { echo "no toolchain in the builder image" >&2; exit 1; }
		echo "==> toolchain $RUSTUP_TOOLCHAIN, host $(rustc -vV | sed -n "s/^host: //p")"

		# Point every stage of the target build at the musl toolchain in the image:
		# the final link by rustc, the C and C++ compiles by the cc crate, and the
		# header parse by bindgen. These have to agree, or one of the C dependencies
		# quietly builds against the wrong libc. The names come from the CROSS_*
		# variables the image exports, because its layout is for cross-rs to change.
		# The linker override wants the triple SHOUTED; cc and bindgen want it
		# lowercased with underscores.
		PREFIX="${CROSS_TOOLCHAIN_PREFIX:?builder image exports no CROSS_TOOLCHAIN_PREFIX}"
		SYSROOT="${CROSS_SYSROOT:?builder image exports no CROSS_SYSROOT}"
		TRIPLE_ENV="$(printf %s "$TRIPLE" | tr "a-z-" "A-Z_")"
		TRIPLE_US="$(printf %s "$TRIPLE" | tr "-" "_")"
		export "CC_${TRIPLE_US}=${PREFIX}gcc" "CXX_${TRIPLE_US}=${PREFIX}g++"

		# The final link goes through a wrapper that keeps only the last bare -lc.
		# tracing-logfmt (a dependency of reth-tracing) declares #[link(name = "c")],
		# so rustc puts a -lc in the middle of the link line, ahead of jemalloc.
		# ld scans archives once, in order: at that -lc, musl libc.a supplies
		# posix_memalign and aligned_alloc to rocksdb, which references them
		# earlier on the line. jemalloc, which replaces the whole malloc family in
		# this build, then defines them a second time, and the link fails with
		# "multiple definition of posix_memalign". Whether it fails depends on the
		# order of crates on the link line, so it can appear on any tag bump.
		# Dropping the early -lc is safe: the last one, which std adds near the end,
		# resolves every libc symbol left undefined before it.
		#
		# The wrapper also appends the libgcc.a of the cross gcc, ahead of the closing crtend
		# objects. GCC 10 and later report __has_builtin(__builtin_cpu_supports), so
		# libmdbx compiles its runtime SSE2/AVX2/AVX-512 dispatch (scan4seq_resolver).
		# That code references __cpu_model and __cpu_indicator_init, which only
		# libgcc defines. rustc links with -nodefaultlibs and its compiler_builtins
		# does not provide them, so the link fails with "undefined reference to
		# __cpu_model". The cross-rs images before 2026-10-30 shipped GCC 9, which
		# lacks __has_builtin, so libmdbx skipped the dispatch and nothing needed
		# libgcc. Placed last, the archive only fills symbols still undefined, so it
		# overrides nothing that compiler_builtins or musl already resolved.
		export MUSL_LINK_CC="${PREFIX}gcc"
		MUSL_LIBGCC="$(${PREFIX}gcc -print-libgcc-file-name)"
		[ -f "$MUSL_LIBGCC" ] || { echo "no libgcc.a at $MUSL_LIBGCC" >&2; exit 1; }
		export MUSL_LIBGCC
		cat >/tmp/musl-link <<-"LINK"
		#!/usr/bin/env bash
		set -euo pipefail
		last=0 i=0
		for a in "$@"; do
			i=$((i + 1))
			case "$a" in
			-lc) last=$i ;;
			@*) echo "musl-link: the linker arguments are in a response file ($a), so the -lc filter cannot apply" >&2; exit 1 ;;
			esac
		done
		args=() i=0 libgcc=0
		for a in "$@"; do
			i=$((i + 1))
			if [ "$a" = -lc ] && [ "$i" -ne "$last" ]; then continue; fi
			case "$a" in
			*/crtend.o | */crtendS.o)
				if [ "$libgcc" = 0 ]; then args+=("$MUSL_LIBGCC"); libgcc=1; fi ;;
			esac
			args+=("$a")
		done
		if [ "$libgcc" = 0 ]; then args+=("$MUSL_LIBGCC"); fi
		exec "$MUSL_LINK_CC" "${args[@]}"
		LINK
		chmod +x /tmp/musl-link
		export "CARGO_TARGET_${TRIPLE_ENV}_LINKER=/tmp/musl-link"
		export "AR_${TRIPLE_US}=${PREFIX}ar" "RANLIB_${TRIPLE_US}=${PREFIX}ranlib"
		export "BINDGEN_EXTRA_CLANG_ARGS_${TRIPLE_US}=--sysroot=$SYSROOT"
		echo "==> C/C++ $(${PREFIX}gcc -dumpfullversion) (${PREFIX}gcc), sysroot $SYSROOT"

		if [ "$CHECK" = 1 ]; then
			cargo check --locked --bin op-reth \
				--manifest-path /src/rust/op-reth/bin/Cargo.toml \
				--target "$TRIPLE" --profile "$PROFILE" "$@"
			echo "==> check passed; rerun without --check to produce a binary"
			exit 0
		fi

		cargo build --locked --bin op-reth \
			--manifest-path /src/rust/op-reth/bin/Cargo.toml \
			--target "$TRIPLE" --profile "$PROFILE" "$@"

		BIN="/build/target/$TRIPLE/$PROFILE_DIR/op-reth"
		echo "==> verifying the binary is actually static"
		file "$BIN"
		if readelf -l "$BIN" | grep -q INTERP; then
			echo "FAIL: $BIN has a PT_INTERP segment, so it is dynamically linked" >&2
			readelf -d "$BIN" >&2
			exit 1
		fi
		echo "OK: no PT_INTERP — no runtime loader, no libc to match on the host"

		install -m 0755 "$BIN" "/out/$OUT_NAME"
		# Under rootful docker the container is root and everything it wrote to the
		# bind mounts would land root-owned; hand it back. Under rootless podman
		# these are already the invoking user and the chown is a harmless no-op.
		chown "$HOST_UID:$HOST_GID" "/out/$OUT_NAME" 2>/dev/null || true
		chown -R "$HOST_UID:$HOST_GID" /src/rust/op-reth/crates/chainspec/res 2>/dev/null || true
	' _ "$TRIPLE" "$PROFILE" "$PROFILE_DIR" ${FEATURE_ARGS[@]+"${FEATURE_ARGS[@]}"}

if [ "$CHECK" = 1 ]; then exit 0; fi

echo
echo "==> $OUT_DIR/$OUT_NAME"
ls -l "$OUT_DIR/$OUT_NAME"
if command -v sha256sum >/dev/null 2>&1; then
	sha256sum "$OUT_DIR/$OUT_NAME"
elif command -v shasum >/dev/null 2>&1; then
	shasum -a 256 "$OUT_DIR/$OUT_NAME"
fi
echo
echo "On the Rocky host: \`ldd $OUT_NAME\` should say \"statically linked\" (static-pie)."
if [ "$PROFILE" = "release" ]; then
	echo "For the profile upstream ships its images with, rerun with --profile maxperf."
fi
exit 0
