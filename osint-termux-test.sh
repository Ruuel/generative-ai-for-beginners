#!/usr/bin/env bash
# osint-termux-test.sh: install and smoke-test the OSINT tools listed in
# osint-termux-tools.md on an Android device running Termux.
#
# For each tool it runs an install step, then a harmless check (--version or
# --help). It never queries a person, account, phone number or domain.
#
# Usage:
#   bash osint-termux-test.sh                  # all groups
#   bash osint-termux-test.sh --groups native,pip
#   bash osint-termux-test.sh --only nmap,sherlock,phoneinfoga
#   bash osint-termux-test.sh --skip-heavy     # skip the slow amass build
#   bash osint-termux-test.sh --no-install     # only run the checks
#   bash osint-termux-test.sh --list           # show tests and exit
#
# Groups: native (pkg), pip (Python venv), go (go install), bin (release
# binary), git (clone + requirements.txt).
#
# Output: $OSINT_TEST_DIR (default ~/osint-test)/report.md, results.tsv, and
# one log per tool in logs/. Paste report.md back to share the results.

set -u

WORK="${OSINT_TEST_DIR:-$HOME/osint-test}"
LOGS="$WORK/logs"
SRC="$WORK/src"
RESULTS="$WORK/results.tsv"
REPORT="$WORK/report.md"
VENV="$WORK/venv"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-1200}"
CHECK_TIMEOUT="${CHECK_TIMEOUT:-60}"

ONLY=""
GROUPS_SEL="native,pip,go,bin,git"
SKIP_HEAVY=0
NO_INSTALL=0
LIST=0
FORCE=0

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --only) ONLY="${2:-}"; shift 2 ;;
    --groups) GROUPS_SEL="${2:-}"; shift 2 ;;
    --skip-heavy) SKIP_HEAVY=1; shift ;;
    --no-install) NO_INSTALL=1; shift ;;
    --list) LIST=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

in_csv() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

selected() { # name group
  if [ -n "$ONLY" ]; then in_csv "$1" "$ONLY"; else in_csv "$2" "$GROUPS_SEL"; fi
}

if [ "$LIST" = 0 ] && [ "$FORCE" = 0 ]; then
  if [ -z "${PREFIX:-}" ] || ! command -v pkg >/dev/null 2>&1; then
    echo "This does not look like Termux (no \$PREFIX or pkg). Re-run with --force to try anyway." >&2
    exit 1
  fi
fi

mkdir -p "$LOGS" "$SRC"
export PATH="$HOME/go/bin:$VENV/bin:$PATH"
export VENV SRC
# Some Android builds (maturin, cryptography) read this.
ANDROID_API_LEVEL="$(getprop ro.build.version.sdk 2>/dev/null || true)"
[ -n "$ANDROID_API_LEVEL" ] && export ANDROID_API_LEVEL

PASS=0; WARN=0; FAIL=0; SKIP=0

record() { # name group status secs note
  local note="${5//$'\t'/ }"
  note="${note//$'\n'/ }"
  printf '%s\t%s\t%s\t%ss\t%s\n' "$1" "$2" "$3" "$4" "$note" >>"$RESULTS"
  printf '%s (%ss) %s\n' "$3" "$4" "$note"
  case "$3" in
    PASS) PASS=$((PASS + 1)) ;; WARN) WARN=$((WARN + 1)) ;;
    FAIL) FAIL=$((FAIL + 1)) ;; SKIP) SKIP=$((SKIP + 1)) ;;
  esac
}

run_test() { # name group install_cmd check_cmd [heavy]
  local name=$1 group=$2 install=$3 check=$4 heavy=${5:-0}
  selected "$name" "$group" || return 0
  if [ "$LIST" = 1 ]; then printf '%-7s %s\n' "$group" "$name"; return 0; fi
  printf '[%s] %s ... ' "$group" "$name"
  if [ "$heavy" = 1 ] && [ "$SKIP_HEAVY" = 1 ]; then
    record "$name" "$group" SKIP 0 "heavy, --skip-heavy"; return 0
  fi
  local log="$LOGS/$name.log" start=$SECONDS out rc
  : >"$log"
  if [ "$NO_INSTALL" = 0 ]; then
    if ! timeout "$INSTALL_TIMEOUT" bash -c "$install" >>"$log" 2>&1; then
      record "$name" "$group" FAIL $((SECONDS - start)) "install failed: $(tail -n 1 "$log" | cut -c1-120)"
      return 0
    fi
  fi
  out=$(timeout "$CHECK_TIMEOUT" bash -c "$check" </dev/null 2>&1); rc=$?
  { echo "--- check: $check (rc=$rc)"; echo "$out"; } >>"$log"
  if [ "$rc" = 0 ]; then
    record "$name" "$group" PASS $((SECONDS - start)) "$(printf '%s' "$out" | head -n 1 | cut -c1-80)"
  elif [ "$rc" -ne 124 ] && [ "$rc" -ne 126 ] && [ "$rc" -ne 127 ] && [ -n "$out" ]; then
    record "$name" "$group" WARN $((SECONDS - start)) "check exit $rc but it printed output"
  else
    record "$name" "$group" FAIL $((SECONDS - start)) "check failed (rc=$rc)"
  fi
}

pip_install() { "$VENV/bin/pip" install -q "$@"; }

# Download the PhoneInfoga release binary that matches this CPU.
install_phoneinfoga() {
  local arch pat url tmp
  case "$(uname -m)" in
    aarch64|arm64) pat='Linux_arm64' ;;
    x86_64) pat='Linux_x86_64' ;;
    *) pat='Linux_armv' ;;
  esac
  url=$(curl -fsSL https://api.github.com/repos/sundowndev/phoneinfoga/releases/latest \
    | grep -o '"browser_download_url": *"[^"]*"' | cut -d'"' -f4 \
    | grep "$pat" | grep -v -e '\.sbom' -e '\.sig' -e '\.pem' | head -n 1)
  [ -n "$url" ] || { echo "no release asset matching $pat"; return 1; }
  tmp=$(mktemp -d)
  curl -fsSL "$url" -o "$tmp/pi.tar.gz" && tar -xzf "$tmp/pi.tar.gz" -C "$tmp" \
    && install -m 755 "$tmp/phoneinfoga" "$PREFIX/bin/phoneinfoga"
}

# Clone a repo and install its requirements into the shared venv.
git_install() { # name url
  local dir="$SRC/$1"
  [ -d "$dir/.git" ] || git clone --depth 1 "$2" "$dir" || return 1
  cd "$dir" || return 1
  if [ -f requirements.txt ]; then pip_install -r requirements.txt
  elif [ -f pyproject.toml ] || [ -f setup.py ]; then pip_install .
  fi
}
export -f pip_install install_phoneinfoga git_install

if [ "$LIST" = 0 ]; then
  : >"$RESULTS"
  if [ "$NO_INSTALL" = 0 ]; then
    echo "Installing base build dependencies..."
    DEBIAN_FRONTEND=noninteractive pkg update -y >"$LOGS/_base.log" 2>&1
    DEBIAN_FRONTEND=noninteractive pkg install -y python git curl golang clang rust make \
      pkg-config binutils libxml2 libxslt libffi openssl >>"$LOGS/_base.log" 2>&1 \
      || echo "warning: base dependency install had errors, see $LOGS/_base.log"
    [ -x "$VENV/bin/python" ] || python -m venv "$VENV" >>"$LOGS/_base.log" 2>&1
  fi
fi

# --- native Termux packages ---------------------------------------------
pkg_test() { # package check_cmd
  run_test "$1" native "DEBIAN_FRONTEND=noninteractive pkg install -y $1" "$2"
}
pkg_test nmap 'nmap -V'
pkg_test rustscan 'rustscan --version'
pkg_test whois 'whois --version'
pkg_test dnsutils 'dig -v'
pkg_test ldns 'drill -v'
pkg_test findomain 'findomain --version'
pkg_test exiftool 'exiftool -ver'
pkg_test tor 'tor --version'
pkg_test torsocks 'torsocks --version'
pkg_test proxychains-ng 'command -v proxychains4'

# --- pip tools (Python venv) --------------------------------------------
pip_test() { # name pip_package check_cmd
  run_test "$1" pip "pip_install $2" "$3"
}
pip_test sherlock sherlock-project 'sherlock --help'
pip_test maigret maigret 'maigret --version'
pip_test holehe holehe 'holehe --help'
pip_test socialscan socialscan 'socialscan --version'
pip_test h8mail h8mail 'h8mail --help'
pip_test shodan shodan 'shodan --help'
pip_test ghunt ghunt 'ghunt --help'

# --- Go tools -----------------------------------------------------------
go_test() { # name module check_cmd [heavy]
  run_test "$1" go "go install $2" "$3" "${4:-0}"
}
go_test subfinder github.com/projectdiscovery/subfinder/v2/cmd/subfinder@latest 'subfinder -version'
go_test assetfinder github.com/tomnomnom/assetfinder@latest 'command -v assetfinder'
go_test waybackurls github.com/tomnomnom/waybackurls@latest 'command -v waybackurls'
go_test gau github.com/lc/gau/v2/cmd/gau@latest 'gau --version'
go_test amass github.com/owasp-amass/amass/v4/...@master 'amass -version' 1

# --- release binary -----------------------------------------------------
run_test phoneinfoga bin install_phoneinfoga 'phoneinfoga version'

# --- git clones ---------------------------------------------------------
git_test() { # name url check_cmd [heavy]
  run_test "$1" git "git_install $1 $2" "cd $SRC/$1 && $3" "${4:-0}"
}
git_test blackbird https://github.com/p1ngul1n0/blackbird 'python blackbird.py --help'
git_test theHarvester https://github.com/laramies/theHarvester 'python theHarvester.py -h'
git_test recon-ng https://github.com/lanmaster53/recon-ng 'python recon-ng --help'
git_test spiderfoot https://github.com/smicallef/spiderfoot 'python sf.py -h' 1

[ "$LIST" = 1 ] && exit 0

# --- report -------------------------------------------------------------
{
  echo "# OSINT Termux test report"
  echo
  echo "- Date: $(date -u +%Y-%m-%dT%H:%MZ)"
  echo "- Android: $(getprop ro.build.version.release 2>/dev/null || echo unknown) (SDK ${ANDROID_API_LEVEL:-unknown})"
  echo "- CPU: $(uname -m)"
  echo "- Termux: ${TERMUX_VERSION:-unknown}"
  echo "- Python: $(python --version 2>&1)"
  echo "- Result: $PASS pass, $WARN warn, $FAIL fail, $SKIP skip"
  echo
  echo "| Tool | Group | Status | Time | Note |"
  echo "|---|---|---|---|---|"
  awk -F'\t' '{printf "| %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5}' "$RESULTS"
} >"$REPORT"

echo
cat "$REPORT"
echo
echo "Report: $REPORT   Logs: $LOGS"
[ "$FAIL" = 0 ]
