#!/usr/bin/env bash
set -euo pipefail

OTP_VERSION="28.5.0.10"
ELIXIR_VERSION="v1.19.6-otp-28"
OTP_URL="https://builds.hex.pm/builds/otp/ubuntu-24.04/OTP-${OTP_VERSION}.tar.gz"
ELIXIR_URL="https://builds.hex.pm/builds/elixir/${ELIXIR_VERSION}.zip"

OTP_DIR="${HOME}/.local/otp-${OTP_VERSION}"
ELIXIR_DIR="${HOME}/.local/elixir-${ELIXIR_VERSION#v}"
LOCAL_BIN_EXPORT='export PATH="$HOME/.local/elixir/bin:$HOME/.local/otp/bin:$HOME/.mix/escripts:$PATH"'

sed -i '/case \$- in/,/esac/d' "${HOME}/.bashrc" 2>/dev/null || true

if ! command -v sqlite3 >/dev/null 2>&1; then
  if command -v sudo >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sqlite3
  fi
fi

if ! command -v mix >/dev/null 2>&1; then
  mkdir -p "${HOME}/.local"

  if [ ! -x "${OTP_DIR}/bin/erl" ]; then
    rm -rf "${OTP_DIR}"
    mkdir -p "${OTP_DIR}"
    tmp_otp="$(mktemp -t otp.XXXXXX.tar.gz)"
    curl -fsSL "${OTP_URL}" -o "${tmp_otp}"
    tar -xzf "${tmp_otp}" --strip-components=1 -C "${OTP_DIR}"
    rm -f "${tmp_otp}"
    "${OTP_DIR}/Install" -minimal "${OTP_DIR}"
  fi
  ln -sfn "${OTP_DIR}" "${HOME}/.local/otp"

  if [ ! -x "${ELIXIR_DIR}/bin/elixir" ]; then
    rm -rf "${ELIXIR_DIR}"
    mkdir -p "${ELIXIR_DIR}"
    tmp_elixir="$(mktemp -t elixir.XXXXXX.zip)"
    curl -fsSL "${ELIXIR_URL}" -o "${tmp_elixir}"
    unzip -q -o "${tmp_elixir}" -d "${ELIXIR_DIR}"
    rm -f "${tmp_elixir}"
  fi
  ln -sfn "${ELIXIR_DIR}" "${HOME}/.local/elixir"

  touch "${HOME}/.bashrc"
  grep -qxF "${LOCAL_BIN_EXPORT}" "${HOME}/.bashrc" || echo "${LOCAL_BIN_EXPORT}" >> "${HOME}/.bashrc"
  export PATH="${HOME}/.local/elixir/bin:${HOME}/.local/otp/bin:${HOME}/.mix/escripts:${PATH}"
fi

mix local.hex --force --if-missing
mix local.rebar --force --if-missing

mix deps.get
mix assets.setup
mix compile
mix ecto.create --quiet
mix ecto.migrate --quiet
mix assets.build
