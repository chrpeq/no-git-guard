#!/usr/bin/env bash
# install.sh — install no-git-guard from this folder.
#
# Usage: bash install.sh [--prefix DIR] [--sysconfdir DIR] [--unitdir DIR] [--no-shim] [--replace-shim]
#   --prefix DIR      default /usr/local; programs go to DIR/lib/no-git-guard, links to DIR/sbin,
#                     the shim to DIR/bin/git, documentation to DIR/share/doc/no-git-guard
#   --sysconfdir DIR  default /etc; the config goes to DIR/no-git-guard/no-git-guard.toml and an
#                     existing config is never overwritten
#   --unitdir DIR     default /etc/systemd/system; rendered unit files go here
#   --no-shim         do not install the command shim
#   --replace-shim    allow replacing an existing DIR/bin/git that is not this shim
#
# It copies files only. It does not run systemctl; the commands to enable the units are printed.
# Exit status: 0 installed, 2 usage error or refusal.

set -euo pipefail

src="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
prefix="/usr/local"
sysconfdir="/etc"
unitdir="/etc/systemd/system"
install_shim=1
replace_shim=0

die() {
  printf 'install.sh: %s\n' "$1" >&2
  exit 2
}

while (( $# > 0 )); do
  case "$1" in
    --prefix|--sysconfdir|--unitdir)
      (( $# >= 2 )) || die "$1 needs a directory"
      case "$2" in /*) ;; *) die "$1 must be an absolute path" ;; esac
      case "$1" in
        --prefix) prefix="$2" ;;
        --sysconfdir) sysconfdir="$2" ;;
        --unitdir) unitdir="$2" ;;
      esac
      shift 2
      ;;
    --no-shim) install_shim=0; shift ;;
    --replace-shim) replace_shim=1; shift ;;
    -h|--help) grep '^#   \|^# Usage' "${BASH_SOURCE[0]}" | cut -c3-; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

libdir="${prefix}/lib/no-git-guard"
docdir="${prefix}/share/doc/no-git-guard"
config="${sysconfdir}/no-git-guard/no-git-guard.toml"
shim_target="${prefix}/bin/git"

if (( install_shim )) && [[ -e "$shim_target" ]] && ! cmp -s "$src/bin/git" "$shim_target" && (( ! replace_shim )); then
  die "${shim_target} exists and is not this shim; pass --replace-shim to replace it"
fi

install -d -m 0755 "$libdir/bin" "$libdir/lib" "$prefix/sbin" "$docdir" "$(dirname -- "$config")" "$unitdir"
install -m 0755 "$src/bin/no-git-guard" "$src/bin/no-git-verify" "$libdir/bin/"
install -m 0644 "$src/lib/ngg_config.py" "$src/lib/jsonc.py" "$libdir/lib/"
ln -sfn "$libdir/bin/no-git-guard" "$prefix/sbin/no-git-guard"
ln -sfn "$libdir/bin/no-git-verify" "$prefix/sbin/no-git-verify"
install -m 0644 "$src/README.md" "$src/LICENSE" "$docdir/"

if (( install_shim )); then
  install -d -m 0755 "$prefix/bin"
  install -m 0755 "$src/bin/git" "$shim_target"
fi

if [[ -e "$config" ]]; then
  printf 'kept existing config %s\n' "$config"
else
  install -m 0644 "$src/etc/no-git-guard.toml" "$config"
fi

# Escape a value for the replacement side of a sed `s|…|…|`: backslash, the delimiter and `&`.
sed_literal() {
  printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'
}
libdir_sed="$(sed_literal "$libdir")"
docdir_sed="$(sed_literal "$docdir")"
config_sed="$(sed_literal "$config")"
for unit in no-git-guard.service no-git-verify.service no-git-verify.timer; do
  sed -e "s|@LIBDIR@|${libdir_sed}|g" -e "s|@DOCDIR@|${docdir_sed}|g" -e "s|@CONFIG@|${config_sed}|g" \
    "$src/systemd/${unit}.in" > "${unitdir}/${unit}"
  chmod 0644 "${unitdir}/${unit}"
done

cat <<EOF
installed no-git-guard:
  programs  ${libdir}/bin (linked from ${prefix}/sbin)
  shim      $( (( install_shim )) && printf '%s' "$shim_target" || printf 'not installed' )
  config    ${config}
  units     ${unitdir}
next: edit the config, then
  systemctl daemon-reload
  systemctl enable --now no-git-guard.service no-git-verify.timer
EOF
