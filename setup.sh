#!/usr/bin/env bash
# Host (non-Docker) environment for this Arena project.
#
# Syncs IsaacLab-Arena's uv venv (Isaac Lab, Arena, the GR00T policy client),
# installs arena-composer into it at the version pinned below, then activates
# that venv in the current shell.
#
# Must be sourced so activation sticks:
#   source ./setup.sh
#   # or: . ./setup.sh
#
# Options (pass after sourcing, e.g. `source ./setup.sh --wheel`):
#   --wheel   Use Arena's isaaclab-from-wheel group instead of from-source
#   --force   Re-run uv sync even if the venv already exists
#   --pinned  Install the pinned arena-composer release, ignoring ARENA_COMPOSER_SRC
#   -h/--help Show this help
#
# To work on arena-composer itself, name a checkout of it in .env (gitignored,
# one per checkout of this repo; a relative path is relative to the repo root):
#   ARENA_COMPOSER_SRC=~/repos/arena-composer
# Every run then installs that checkout editable, rebuilding its Rust part when
# it changed. ARENA_COMPOSER_SRC in the environment overrides .env for one run.
#
# Requires uv (https://docs.astral.sh/uv/), and a Rust toolchain only with
# ARENA_COMPOSER_SRC. Fetches the submodules a clone left out.

_setup_main() {
  local REPO_ROOT ARENA_DIR VENV_DIR COMPOSER_SRC FORCE=false WHEEL=false PINNED=false
  # The arena-composer release to install, from PyPI.
  # It moves together with the Arena submodule.
  local ARENA_COMPOSER_VERSION=0.9.0
  # gr00t-client: the Isaac-GR00T source plus pyzmq, pinned by Arena's lockfile,
  # which Gr00tRemoteClosedloopPolicy needs to reach a GR00T server.
  local UV_SYNC_ARGS=(--group gr00t-client)

  # Resolve repo root whether sourced or executed.
  if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  else
    REPO_ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
  fi
  ARENA_DIR="${REPO_ROOT}/submodules/IsaacLab-Arena"
  VENV_DIR="${ARENA_DIR}/.venv"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --wheel) WHEEL=true ;;
      --force) FORCE=true ;;
      --pinned) PINNED=true ;;
      -h|--help)
        sed -n '2,/^$/p' "${BASH_SOURCE[0]:-$0}" | sed 's/^# \?//'
        return 0
        ;;
      *)
        echo "setup.sh: unknown option: $1 (try --help)" >&2
        return 2
        ;;
    esac
    shift
  done

  # Fetch the submodules a clone left out, over HTTPS: Arena names its own by
  # SSH URL, which GitHub refuses without a registered key. Within Arena only the
  # missing ones, for a recursive clone that got Arena and failed on those: one
  # already checked out keeps its commit.
  local HTTPS=(-c url."https://github.com/".insteadOf=git@github.com:)
  if [[ ! -f "${ARENA_DIR}/pyproject.toml" ]]; then
    git -C "${REPO_ROOT}" "${HTTPS[@]}" submodule update --init --recursive || return 1
  fi
  git -C "${ARENA_DIR}" submodule status | awk '/^-/ { print $2 }' |
    xargs -r git -C "${ARENA_DIR}" "${HTTPS[@]}" submodule update --init --recursive -- || return 1

  if ! command -v uv >/dev/null 2>&1; then
    echo "setup.sh: uv not found on PATH. Install: https://docs.astral.sh/uv/" >&2
    return 1
  fi

  if [[ "${WHEEL}" == true ]]; then
    UV_SYNC_ARGS+=(--no-default-groups --group isaaclab-from-wheel)
  fi

  # Arena pins the uv that solves its lockfile (`required-version` in its
  # pyproject.toml), and any other uv refuses to work in its tree: every uv
  # below runs that one, through uvx, which fetches it once. Only an exact `==`
  # pin is read; another form is left to uv, which says what it needs.
  local UV=(uv) UV_PIN
  UV_PIN="$(sed -n 's/^required-version = "==\([^"]*\)"$/\1/p' "${ARENA_DIR}/pyproject.toml")"
  if [[ -n "${UV_PIN}" && "$(uv --version | cut -d' ' -f2)" != "${UV_PIN}" ]]; then
    UV=(uvx "uv@${UV_PIN}")
  fi

  # Sync on first use, when --force, when switching to the wheel flavor, when
  # Arena's lockfile changed since the last sync (a submodule bump), or when the
  # GR00T client is missing: any uv sync without that group removes it.
  local LOCK_STAMP="${VENV_DIR}/.setup-sh-uv-lock"
  if [[ "${FORCE}" == true || "${WHEEL}" == true || ! -x "${VENV_DIR}/bin/python" ]] ||
    [[ "$(cat "${LOCK_STAMP}" 2>/dev/null)" != "$(sha256sum "${ARENA_DIR}/uv.lock")" ]] ||
    ! "${VENV_DIR}/bin/python" -c 'import gr00t.policy.server_client' 2>/dev/null; then
    echo "setup.sh: syncing Arena environment in ${ARENA_DIR} ..."
    (cd "${ARENA_DIR}" && "${UV[@]}" sync "${UV_SYNC_ARGS[@]}") || return 1
    sha256sum "${ARENA_DIR}/uv.lock" >"${LOCK_STAMP}"
  else
    echo "setup.sh: Arena venv already present (pass --force to re-sync)"
  fi

  # arena-composer (arena-view, arena-mcp, ...) goes into Arena's venv with uv
  # pip, since uv venvs ship no pip. Arena's lockfile does not list it, so a
  # sync removes it: this runs after the sync, every time.
  #
  # First match wins: --pinned, ARENA_COMPOSER_SRC in the environment, then in
  # .env. .env is read in a subshell, so nothing else in it reaches the caller.
  # The path is resolved without checking it exists, so a wrong one fails the
  # install rather than falling back to the release.
  if [[ "${PINNED}" == false ]]; then
    COMPOSER_SRC="${ARENA_COMPOSER_SRC:-$(cd "${REPO_ROOT}" && [[ -f .env ]] && . ./.env &&
      [[ -n "${ARENA_COMPOSER_SRC:-}" ]] && realpath -m -- "${ARENA_COMPOSER_SRC}")}"
  fi
  if [[ -n "${COMPOSER_SRC}" ]]; then
    # uv rebuilds a local package on every install: about a second when nothing
    # changed, minutes for cargo on a cold cache.
    if ! command -v cargo >/dev/null 2>&1; then
      echo "setup.sh: cargo not found on PATH; ARENA_COMPOSER_SRC needs it. Install: https://rustup.rs/" >&2
      return 1
    fi
    echo "setup.sh: installing arena-composer editable from ${COMPOSER_SRC} ..."
    "${UV[@]}" pip install -q --python "${VENV_DIR}/bin/python" -e "${COMPOSER_SRC}" || return 1
  # Not installed, another version, or editable from an earlier
  # ARENA_COMPOSER_SRC run: install the pinned release.
  elif "${VENV_DIR}/bin/python" -c "
import importlib.metadata as m, json, sys
d = m.distribution('arena-composer')
editable = json.loads(d.read_text('direct_url.json') or '{}').get('dir_info', {}).get('editable', False)
sys.exit(d.version != '${ARENA_COMPOSER_VERSION}' or editable)" 2>/dev/null; then
    echo "setup.sh: arena-composer ${ARENA_COMPOSER_VERSION} already installed"
  else
    echo "setup.sh: installing arena-composer ${ARENA_COMPOSER_VERSION} ..."
    "${UV[@]}" pip install --python "${VENV_DIR}/bin/python" "arena-composer==${ARENA_COMPOSER_VERSION}" || return 1
  fi

  # Links the skills arena-composer ships into .agents/skills/, from the install
  # just made. The launcher and client configs are committed, and init keeps them.
  "${VENV_DIR}/bin/arena-composer" init "${REPO_ROOT}" >/dev/null || return 1

  # shellcheck disable=SC1091
  source "${VENV_DIR}/bin/activate" || return 1

  export OMNI_KIT_ACCEPT_EULA=YES
  export ACCEPT_EULA=Y

  cd "${REPO_ROOT}" || return 1

  echo "setup.sh: ready — python=$(command -v python)"
}

# Refuse bare execution: activation must apply to the caller's shell.
if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
  echo "setup.sh: source this script instead of executing it:" >&2
  echo "  source ./setup.sh" >&2
  exit 1
fi

_setup_main "$@"
_setup_rc=$?
unset -f _setup_main
return "${_setup_rc}"
