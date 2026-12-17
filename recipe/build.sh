#!/usr/bin/env bash

set -eu -o pipefail

# Environment setup
export PKG_CONFIG_PATH="${BUILD_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:+:}${PKG_CONFIG_PATH:-}"
export LIBRARY_PATH="${BUILD_PREFIX}/lib:${PREFIX}/lib${LIBRARY_PATH:+:}${LIBRARY_PATH:-}"
export PATH="${BUILD_PREFIX}/bin${PATH:+:}${PATH:-}"

unset build_alias
unset host_alias

if [[ "${target_platform}" == "win-"* ]]; then
  export CABAL_DIR="${SRC_DIR}/.cabal"
  mkdir -p "${SRC_DIR}/.cabal"
  # rattler-build sets USERPROFILE to the work dir; SHGetFolderPath(CSIDL_APPDATA) fails unless these exist
  mkdir -p "${USERPROFILE}/AppData/Roaming" "${USERPROFILE}/AppData/Local"
fi

# Clean cabal environment
clean_cabal() {
  "${CABAL}" clean
  rm -rf dist-newstyle
  rm -rf ~/.cabal/store ~/.cabal/packages
  # Also clean the new v3.10.3.0 store location
  rm -rf ~/.local/state/cabal/store
  "${CABAL}" update
}

# Install cabal with given parameters
install_cabal() {
  local install_dir="${1}"

  "${CABAL}" install \
    --project-file="${SRC_DIR}/cabal.release.constraints.project" \
    --installdir="${install_dir}" \
    --install-method=copy \
    --minimize-conflict-set \
    ${CABAL_CONFIG_FLAGS[@]+"${CABAL_CONFIG_FLAGS[@]}"} \
    cabal-install
}

check_ghc_build() {
  # ghc 9.6.7 builds < 4 are known bad (win ffi DLL linkage); fail early
  local min=4 meta bn
  meta=$(ls "${BUILD_PREFIX}"/conda-meta/ghc-9.6.7-*.json 2>/dev/null | head -n 1 || true)
  if [[ -z "${meta}" ]]; then
    echo "ERROR: ghc 9.6.7 conda-meta record not found in ${BUILD_PREFIX}/conda-meta" >&2
    exit 1
  fi
  bn=$(sed -n 's/.*"build_number": *\([0-9][0-9]*\).*/\1/p' "${meta}" | head -n 1)
  if [[ -z "${bn}" ]] || (( bn < min )); then
    echo "ERROR: ghc 9.6.7 build ${bn:-unknown} found (${meta}); build >= ${min} required" >&2
    exit 1
  fi
  echo "ghc 9.6.7 build ${bn} OK (>= ${min})"
}

# Main build process
main() {
  check_ghc_build

  CABAL_CONFIG_FLAGS=()
  export CABAL="$(find "${SRC_DIR}"/cabal-bootstrap -name "cabal*" -type f | head -1)"
  chmod +x "${CABAL}"

  if [[ "${target_platform}" == "win-"* ]]; then
    export CC=${GCC:-x86_64-w64-mingw32-gcc}
    CABAL_CONFIG_FLAGS=(--enable-static --disable-shared --ghc-options=-static)
    
  elif [[ "${target_platform}" == "osx-"* ]]; then
    CABAL_CONFIG_FLAGS=()

  elif [[ "${target_platform}" == "linux-64" || "${target_platform}" == "linux-aarch64" ]]; then
    # Per-architecture values
    if [[ "${target_platform}" == "linux-aarch64" ]]; then
      arch="aarch64"
      loader="/lib/ld-linux-aarch64.so.1"
    else
      arch="x86_64"
      loader="/lib64/ld-linux-x86-64.so.2"
    fi
    conda_triple="${HOST:-${arch}-conda-linux-gnu}"

    # Correct the libc.so script to avoid trying to load /lib64/libc.so.6
    sysroot_libc_script="${BUILD_PREFIX}/${conda_triple}/sysroot/usr/lib64/libc.so"
    sed -i "s|/lib64/libc.so.6|libc.so.6|g" "$sysroot_libc_script"
    sed -i "s|/usr/lib64/libc_nonshared.a|libc_nonshared.a|g" "$sysroot_libc_script"
    sed -i "s|${loader}|ld-2.17.so|g" "$sysroot_libc_script"

    # The aarch64 bootstrap cabal (deb10 bindist) needs glibc >= 2.28 and is a
    # build-time tool only, so it runs on the build image glibc. The shipped
    # binary is still linked against the 2.17 sysroot.
    if [[ "${arch}" == "x86_64" ]]; then
      # Ensure sysroot used for cabal
      patchelf --remove-rpath "${CABAL}"
      patchelf --force-rpath --set-rpath "${BUILD_PREFIX}/${conda_triple}/sysroot/lib64:${BUILD_PREFIX}/${conda_triple}/sysroot/usr/lib64:${BUILD_PREFIX}/lib/ghc-9.6.7/lib/${arch}-linux-ghc-9.6.7:${BUILD_PREFIX}/${conda_triple}/lib:${BUILD_PREFIX}/lib" "${CABAL}"

      # Set interpreter for compilation by bootstrap
      patchelf --set-interpreter "${BUILD_PREFIX}/${conda_triple}/sysroot/lib64/ld-2.17.so" "${CABAL}"
    fi
    
    CABAL_CONFIG_FLAGS=()
    export C_INCLUDE_PATH="${BUILD_PREFIX}/include:${C_INCLUDE_PATH:-}"
    
  else
    echo "Conda system ${target_platform} not supported"
    exit 1
  fi

  clean_cabal

  # Append release project if it exists
  if [[ -f cabal.release.project ]]; then
    cat cabal.release.project > cabal.release.constraints.project
  elif [[ -f cabal.project.release ]]; then
    cat cabal.project.release > cabal.release.constraints.project
  elif [[ -f cabal.project ]]; then
    cat cabal.project > cabal.release.constraints.project
  else
    echo "No cabal project file found"
    exit 1
  fi

  # Remove static linking zlib (no longer an issue post 3.14)
  sed -i 's|package zlib$||' cabal.release.constraints.project
  sed -i 's|  flags: -pkg-config +bundled-c-zlib||' cabal.release.constraints.project
  
  # Create project configuration
  cat >> cabal.release.constraints.project << EOF
allow-newer:
    *:base
EOF

  # Add architecture flags for macOS to ensure consistent compilation
  if [[ "${target_platform}" == "linux-"* ]]; then
    # lukko requires OFD introduced in GLIBC 2.20
    cat >> cabal.release.constraints.project << EOF
constraints:
    lukko -ofd-locking
EOF
  fi
  
  # Try building with bootstrap cabal
  if ! install_cabal "${PREFIX}/bin"; then
    echo "Binary dist cabal-install-${PKG_VERSION} failed to build"
    mv /home/conda/.cache/cabal/logs "${SRC_DIR}/_logs" 2>/dev/null || true
    exit 1
  fi

  if [[ "${target_platform}" == "linux-64" || "${target_platform}" == "linux-aarch64" ]]; then
    # Reset interpreter to default (it should work with any libc >= 2.17)
    patchelf --remove-rpath "${CABAL}"
    patchelf --force-rpath --set-rpath "${PREFIX}/${conda_triple}/sysroot/lib64:${PREFIX}/${conda_triple}/sysroot/usr/lib64:${PREFIX}/lib/ghc-9.6.7/lib/${arch}-linux-ghc-9.6.7:${PREFIX}/${conda_triple}/lib:${PREFIX}/lib" "${CABAL}"
    patchelf --set-interpreter "${loader}" "${PREFIX}"/bin/cabal
  fi
}

# Run main function
main
