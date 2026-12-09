#!/bin/bash

WHRUNKIT_NETWORKNAME=webhare-runkit

function onexit()
{
  rv=$? #Make sure we don't destroy the exit code
  [ -n "$WEBHARE_RUNKIT_KEYFILE" ] && rm "$WEBHARE_RUNKIT_KEYFILE"
  exit $rv
}

function die()
{
  echo "$@" 1>&2
  exit 1
}

function logWithTime() {
  local now
  if [[ "$OSTYPE" == "darwin"* ]]; then  #mac doesn't support .%3N
    now=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
  else
    now=$(date -u +'%Y-%m-%dT%H:%M:%S.%3NZ')
  fi

  echo "[$now]" "$@" 1>&2
}

function ensurecommands()
{
  if ! hash "$@" >/dev/null 2>&1 ; then
    "$WHRUNKIT_ROOT/libexec/atrunkit/install-deps.sh"
  fi
}

function iscontainerup()
{
  [ "$(podman inspect -f '{{.State.Running}}' "$1" 2>/dev/null )" == true ] && return 0 || return 1
}

function killcontainer()
{
  if podman inspect "$1" > /dev/null 2>&1 ; then
    (podman stop "$1" 2>/dev/null && sleep 1) || true
    podman kill "$1" 2>/dev/null || true
    podman rm -f "$1" 2>/dev/null || true
  fi
}

# Join arguments into a command line for a systemd unit (eg ExecStart=). Arguments with unescaped whitespace are put in
# double quotes, other arguments are passed as is (eg. those already escaped with printf %q, which systemd understands)
function systemd_cmdline()
{
  local arg out=()
  for arg in "$@"; do
    if [[ "$arg" =~ (^|[^\\])[[:space:]] ]]; then # unescaped whitespace
      arg="${arg//\\/\\\\}"
      arg="${arg//\"/\\\"}"
      arg="${arg//\$/\$\$}"
      arg="${arg//%/%%}"
      arg="\"$arg\""
    fi
    out+=("$arg")
  done
  echo "${out[*]}"
}

function configure_runkit_podman()
{
  if [ -z "$WHRUNKIT_REGISTRYROOT" ]; then
    WHRUNKIT_REGISTRYROOT=$( cat "$WHRUNKIT_DATADIR/_settings/registryroot" 2>/dev/null || echo "docker.io/webhare" )
  fi

  if [ -z "$DID_CONFIGURE_RUNKIT_PODMAN" ]; then
    local NETWORKPREFIX
    get_runkit_var NETWORKPREFIX networkprefix
    # This gives us an IP range to use:
    ensurecommands podman jq
    [ -f "$WHRUNKIT_DATADIR"/_settings/configure-podman.sh ] && source "$WHRUNKIT_DATADIR"/_settings/configure-podman.sh

    if ! podman network inspect "$WHRUNKIT_NETWORKNAME" > /dev/null 2>&1 ; then
      echo -n "Creating $WHRUNKIT_NETWORKNAME network: "
      podman network create $WHRUNKIT_NETWORKNAME --opt isolate=false --subnet=${NETWORKPREFIX}.0/24
    fi

    DID_CONFIGURE_RUNKIT_PODMAN=1
  fi
}

function set_container_image() # out: resolvedimage, basename, setimage, nopull
{
  local OUT_RESOLVEDIMAGE="$1"
  local BASENAME="$2"
  local SETIMAGE="$3"
  local NOPULL="$4" #If set, don't pull the image, just resolve it
  local retval FINALIMAGE _RESOLVEDIMAGE

  configure_runkit_podman # Ensures WHRUNKIT_REGISTRYROOT is known

  if [[ $SETIMAGE =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    #A ##.##.## tag maps directly to images
    FINALIMAGE="$WHRUNKIT_REGISTRYROOT/$BASENAME:$SETIMAGE"
  elif [[ $SETIMAGE =~ ^[0-9]+\.[0-9]+$ ]]; then
    #A #.# tag is mapped to a release branch release-#-#
    FINALIMAGE="$(echo "$SETIMAGE" | tr -- "." "-")"
    FINALIMAGE="$WHRUNKIT_REGISTRYROOT/$BASENAME:release-$FINALIMAGE"
  elif [[ $SETIMAGE =~ ^custom- ]] || [[ $SETIMAGE =~ ^edge- ]]|| [[ $SETIMAGE =~ ^feature- ]]; then
    #branch names map directly to images
    FINALIMAGE="$WHRUNKIT_REGISTRYROOT/$BASENAME:$SETIMAGE"
  elif [[ $SETIMAGE =~ ^release/ ]]; then
    #slugify the image. eg release/5.2 will become release-5-2
    FINALIMAGE="$(echo "$SETIMAGE" | tr -- "/." "--")"
    FINALIMAGE="$WHRUNKIT_REGISTRYROOT/$BASENAME:$FINALIMAGE"
  elif [[ $SETIMAGE =~ ^webhare/$BASENAME: ]]; then
    #prefix docker.io
    FINALIMAGE="docker.io/$SETIMAGE"
  elif [ "$BASENAME" == "platform" ] && { [ "$SETIMAGE" == "main" ] || [ "$SETIMAGE" == "beta" ] || [ "$SETIMAGE" == "stable" ]; }; then #'well known' names
    FINALIMAGE="$(curl https://www.webhare.dev/meta/buildimage/$SETIMAGE)"
    if [ -z "$FINALIMAGE" ]; then
      echo "Unable to map branch '$SETIMAGE' to an image"
      exit 1
    fi
  elif [ "$BASENAME" == "proxy" ] && { [ "$SETIMAGE" == "main" ]; }; then
    FINALIMAGE="$WHRUNKIT_REGISTRYROOT/proxy:master" # TODO needs a dynamic URL too?
    if [ -z "$FINALIMAGE" ]; then
      echo "Unable to map branch '$SETIMAGE' to an image"
      exit 1
    fi
  else
    FINALIMAGE="$SETIMAGE"
  fi

  if [[ $FINALIMAGE =~ :devbuild$ ]] || [[ $FINALIMAGE =~ ^localhost/ ]]; then
    NOPULL="1" # A :devbuild or localhost/* image is always local
  fi

  if  [ -z "$NOPULL" ]; then #
    retval=0
    _RESOLVEDIMAGE="$(podman pull "$FINALIMAGE")" || retval=$?
    if [ "$retval" != "0" ]; then
      if [ "$FINALIMAGE" != "$SETIMAGE" ]; then
        echo "Failed to pull $SETIMAGE (resolved to $FINALIMAGE) - errorcode $retval"
      else
        echo "Failed to pull $SETIMAGE - errorcode $retval"
      fi

      exit 1
    fi
  else
    _RESOLVEDIMAGE="$(podman image ls --format '{{.Id}}' "$FINALIMAGE" | head -n1)" # podman will return a hash for every image matching the tag
    if [ -z "$_RESOLVEDIMAGE" ]; then
      if [ "$FINALIMAGE" != "$SETIMAGE" ]; then
        echo "Image $SETIMAGE (resolved to $FINALIMAGE) not found, please pull it first"
      else
        echo "Image $SETIMAGE not found, please pull it first"
      fi
      exit 1
    fi
  fi

  eval "$OUT_RESOLVEDIMAGE=\$_RESOLVEDIMAGE"
  return 0
}

function set_webhare_image() # setimage, nopull
{
  local SETIMAGE="$1"
  local NOPULL="$2"
  local RESOLVEDIMAGE

  set_container_image "RESOLVEDIMAGE" "platform" "$SETIMAGE" "$NOPULL"

  COMMITREF="$(podman image inspect "$RESOLVEDIMAGE" | jq -r '.[0].Labels["com.webhare.webhare.git-commit-ref"]')"
  [ -z "$COMMITREF" ] && [ -z "$__WHRUNKIT_DISABLE_IMAGE_CHECK" ] && die "Image does not appear to be a WebHare image"

  echo "$SETIMAGE" > "$WHRUNKIT_TARGETDIR/container.requestedimage"
  echo "$RESOLVEDIMAGE" > "$WHRUNKIT_TARGETDIR/container.image"
  return 0
}

function createCacheDirTagFile
{
  cat << HERE > "$1/CACHEDIR.TAG"
Signature: 8a477f597d28d172789f06886806bc55
# This file is a cache directory tag created by webhare-runkit.
# For information about cache directory tags, see:
# https://bford.info/cachedir/
HERE
}

function applyborgsettings() {
  ensurecommands borg

  WHRUNKIT_TARGETSERVER="$1"

  if [ -f "$WHRUNKIT_DATADIR/_settings/getborgsettings.sh" ]; then
    #Note: getborgsettings is specifically allowed (encouraged?) to update WHRUNKIT_TARGETSERVER
    # shellcheck disable=SC1091
    source "$WHRUNKIT_DATADIR/_settings/getborgsettings.sh"
  fi

  validate_servername "$WHRUNKIT_TARGETSERVER"
  loadtargetsettings

  if [ -z "$BORG_REPO" ]; then
    BORG_PRIVATEKEY=
    BORG_PASSPHRASE=

    BORGSETTINGSFILE="$WHRUNKIT_TARGETDIR/borgsettings.restore"
    if [ ! -f "$BORGSETTINGSFILE" ]; then
      echo Cannot locate expected settings file at "$BORGSETTINGSFILE"
      [ -n "$WHRUNKIT_ONMISSINGSETTINGS" ] && echo "$WHRUNKIT_ONMISSINGSETTINGS"
      exit 1
    fi
    # shellcheck disable=SC1090
    source "$BORGSETTINGSFILE"
  else
    logWithTime "Using borg settings from environment"
  fi

  [ -n "$BORG_REPO" ] || die "Missing BORG_REPO"
  [ -n "$BORG_PRIVATEKEY" ] || die "Missing BORG_PRIVATEKEY"
  [ -n "$BORG_PASSPHRASE" ] || die "Missing BORG_PASSPHRASE"

  # Ensure BORG env vars are exported to borg subprocesses
  export BORG_PRIVATEKEY
  export BORG_REPO
  export BORG_PASSPHRASE

  # TODO is there a way to not persist the privatesshkey ? and avoiding ssh-agent which comes with its own persisting process problems ?
  SAVEUMASK=$(umask)
  WEBHARE_RUNKIT_KEYFILE="$(mktemp)"
  umask 077
  echo "$BORG_PRIVATEKEY" > "$WEBHARE_RUNKIT_KEYFILE"
  umask "$SAVEUMASK"

  #TODO how risky is accept-new (in practice) ?
  # -S none is needed to be able to connect to rsync.net - we need to avoid muxing or we'll get "Repository path not allowed" when an earlier connection with different ssh key is already up
  export BORG_RSH="ssh -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -S none -i $WEBHARE_RUNKIT_KEYFILE"
  mkdir -p "$WHRUNKIT_TARGETDIR"
}

function settargetdir() {
  if [ -z "$WHRUNKIT_TARGETSERVER" ]; then
    echo "WHRUNKIT_TARGETSERVER must be set!"
    exit 1
  fi

  if [ "$WHRUNKIT_TARGETSERVER" == "default" ]; then
    if [ -f "$WHRUNKIT_DATADIR/_settings/defaultwebhare" ]; then
      WHRUNKIT_TARGETSERVER="$(cat "$WHRUNKIT_DATADIR/_settings/defaultwebhare")"
    else
      for SERVER in $( cd "$WHRUNKIT_DATADIR" ; echo * | sort); do
        set_from_file BASEPORT "$WHRUNKIT_DATADIR/$SERVER/baseport"
        if [ "$BASEPORT" == "13679" ]; then
          WHRUNKIT_TARGETSERVER="$SERVER"
          break
        fi
      done

      if [ "$WHRUNKIT_TARGETSERVER" == "default" ]; then
        echo "No server is listening on port 13679 - cannot find the default"
        echo "See also: https://github.com/webhare/runkit#managing-webhare-installations"
        exit 1
      fi
    fi
  fi

  WHRUNKIT_TARGETDIR="$WHRUNKIT_DATADIR/$WHRUNKIT_TARGETSERVER"
}

function trysetsourcerootfromglobal
{
  if [ -f "$WHRUNKIT_DATADIR/_settings/sourceroot" ]; then
    WEBHARE_CHECKEDOUT_TO="$(cat "$WHRUNKIT_DATADIR/_settings/sourceroot")"
    WEBHARE_DIR="${WEBHARE_CHECKEDOUT_TO%/}/whtree"
  fi
  export WEBHARE_CHECKEDOUT_TO WEBHARE_DIR
}

function loadtargetsettings() {
  settargetdir

  export WEBHARE_INITIALDB=postgresql #will soon be obsolete, if not already
  WEBHARE_ISRESTORED=""
  set_from_file WEBHARE_BASEPORT "$WHRUNKIT_TARGETDIR/baseport"
  set_from_file WEBHARE_DATAROOT "$WHRUNKIT_TARGETDIR/dataroot"

  if [ -d "$WHRUNKIT_TARGETDIR" ]; then #Only create subdirs when the targetdir exists to prevent `runkit @nosuchserver wh dirs` from littering files
    if [ -z "$WEBHARE_DATAROOT" ]; then
      WEBHARE_DATAROOT="$WHRUNKIT_TARGETDIR/whdata"
      mkdir -p "$WEBHARE_DATAROOT"
    fi
  fi

  if [ -f "$WHRUNKIT_TARGETDIR/sourceroot" ]; then
    WEBHARE_CHECKEDOUT_TO="$(cat "$WHRUNKIT_TARGETDIR/sourceroot")"
    WEBHARE_DIR="${WEBHARE_CHECKEDOUT_TO%/}/whtree" # strip any slash
  else
    trysetsourcerootfromglobal
  fi

  if [ -f "$WEBHARE_DATAROOT/webhare.restoremode" ]; then #FIXME WebHare should implement this itself, see https://gitlab.webhare.com/webharebv/codekloppers/-/issues/583 - and retain this a while for compatibility!
    WEBHARE_ISRESTORED="$(cat "$WEBHARE_DATAROOT/webhare.restoremode")"
  fi

  WHRUNKIT_CONTAINERIMAGE="$(cat "$WHRUNKIT_TARGETDIR/container.image" 2>/dev/null || true)"
  if [ -n "$WHRUNKIT_CONTAINERIMAGE" ]; then
    WHRUNKIT_CONTAINERNAME="runkit-wh-$WHRUNKIT_TARGETSERVER"
  else
    WHRUNKIT_CONTAINERNAME=""
  fi

  export WEBHARE_CHECKEDOUT_TO WEBHARE_BASEPORT WEBHARE_DATAROOT WEBHARE_DIR WHRUNKIT_CONTAINERNAME WHRUNKIT_CONTAINERIMAGE
  if [ -n "$WEBHARE_ISRESTORED" ]; then
    export WEBHARE_ISRESTORED
  fi
}

function download_backup()
{
  local RESTOREARCHIVE RESTORETO
  RESTOREARCHIVE="$1"
  RESTORETO="$2"

  if [ -z "$RESTOREARCHIVE" ]; then
    RESTOREARCHIVE="$(borg list --short --last 1)"
    [ -z "$RESTOREARCHIVE" ] && echo "No archive found!" && exit 1
  fi
  # Just assume a specified archive will exist, checking using borg info is very slow (it'll download the chuck caches of *all* archives to do diskspace calculation

  echo "$RESTOREARCHIVE" > "$WHRUNKIT_TARGETDIR/restore.archive" #FIXME also apply to webhare.restore file
  date "+%Y-%m-%d" > "$WHRUNKIT_TARGETDIR/restore.date"
  echo "$BORG_REPO" > "$WHRUNKIT_TARGETDIR/restore.borgrepo"

  # remove any existing restore directory
  logWithTime "Downloading archive $RESTOREARCHIVE to $RESTORETO"

  [ -d "$RESTORETO" ] && rm -rf "$RESTORETO"
  mkdir -p "$RESTORETO"
  cd "$RESTORETO" || exit 1

  borg extract "${BORGOPTIONS[@]}" "::$RESTOREARCHIVE" $BORGPATHS
  return 0
}

function validate_servername()
{
  # NOTE: what more characters to allow? at least not '.' or '@' to prevent future ambiguity with metadata or remote server names
  if ! [[ $1 =~ ^[0-9a-z][-a-z0-9]*$ ]]; then
    echo "Invalid server name '$1'" 1>&2
    exit 1
  fi
  if [ "$1" == "default" ]; then
    echo "You may not name a server 'default', it's an alias for the server hosted on port 13679"
    exit 1
  fi
}

function ensure_server_baseport()
{
  [ -n "$WHRUNKIT_TARGETDIR" ] || die WHRUNKIT_TARGETDIR must be set before invoking ensure_server_baseport
  [ -f "$WHRUNKIT_TARGETDIR/baseport" ] || echo "$(( RANDOM / 10 * 10 + 20000 ))" > "$WHRUNKIT_TARGETDIR/baseport"
}

function resolve_whrunkit_command()
{
  [ -z "$WEBHARE_DIR" ] && trysetsourcerootfromglobal

  if [ -z "$WEBHARE_DIR" ]; then
    # TODO Should we go around *ensuring* this is set everywhere? Or is this a very acceptible convention?
    #      Or we could just request you set a config option in the datadir point to the SOURCE checkout as that's what runkit needs/manages
    if [ -x "$WHRUNKIT_PROJECTS/webhare/whtree/bin/wh" ]; then
      echo "runkit had to fall back to hardcoded $WHRUNKIT_PROJECTS/webhare/whtree path" >&2
      echo "Please create a file with the full path to your WebHare installation in $WHRUNKIT_DATADIR/_settings/sourceroot" >&2
      echo "\$ echo $WHRUNKIT_PROJECTS/webhare > $WHRUNKIT_DATADIR/_settings/sourceroot" >&2
      exit 1
      WEBHARE_DIR="$WHRUNKIT_PROJECTS/webhare/whtree"
    fi
  fi

  [ -n "$WEBHARE_DIR" ] && WHRUNKIT_WHCOMMAND="$WEBHARE_DIR/bin/wh"

  export WHRUNKIT_WHCOMMAND
}

function ensure_whrunkit_command()
{
  resolve_whrunkit_command
  [ -n "$WHRUNKIT_WHCOMMAND" ] || die "Don't know where to find your bin/wh, or container.image not setup"
  [ -x "$WHRUNKIT_WHCOMMAND" ] || die "Don't know where to find your bin/wh, tried '$WHRUNKIT_WHCOMMAND'"
}

# Safely (ie don't trigger 'set -e' abort) set an environment value from a file which may not exist
set_from_file()
{
  local VARNAME="$1"
  # shellcheck disable=SC2034 disable=SC2155
  local RESULT="$(cat "$2" 2>/dev/null || true)"
  eval "$VARNAME"=\$RESULT
}

get_runkit_var()
{
  local VARNAME="$1"
  local TOGET="$2"
  local RESULT

  case "$TOGET" in
    forgeroot)
      RESULT="$(cat "$WHRUNKIT_DATADIR"/_settings/forgeroot 2>/dev/null || true)"
      [ -n "$RESULT" ] || RESULT="https://github.com/webhare/"
      ;;
    defaultnetworkprefix)
      RESULT="10.15.19"
      ;;
    networkprefix)
      RESULT="$(cat "$WHRUNKIT_DATADIR"/_settings/networkprefix 2>/dev/null || true)"
      [ -n "$RESULT" ] || RESULT="10.15.19"
      ;;
    *)
      echo "Unknown variable '$TOGET'"
      exit 1
      ;;
  esac

  eval "$VARNAME"=\$RESULT
  return 0
}

# Initialize COMP_WORDS, COMP_CWORD and COMPREPLY. Split on whitespace only, ignoring COMP_WORDBREAKS
autocomplete_init_compwords()
{
  # Parse COMP_LINE, split on whitespace only. Append a char to make sure trailing whitespace isn't lost
  if [ -n "$COMP_POINT" ]; then
    read -r -a COMP_WORDS <<< "${COMP_LINE:0:$COMP_POINT}z"
  else
    read -r -a COMP_WORDS <<< "${COMP_LINE}z"
  fi
  # Find last word and remove the added char from it
  COMP_CWORD=$(( ${#COMP_WORDS[@]} - 1))
  COMP_WORDS[COMP_CWORD]=${COMP_WORDS[$COMP_CWORD]:0:${#COMP_WORDS[$COMP_CWORD]}-1}
  # Make sure COMPREPLY is initialized
  COMPREPLY=()
}

# Print all matches from COMPREPLY, but only those that don't change stuff left to the cursor
autocomplete_print_compreply()
{
  local LASTWORD_PARTS LASTWORD_LASTPART STRIP_CHARS PREFIX
  # Parse the last word using the COMP_WORDBREAKS, append a char to detect stuff ending on a word break
  IFS="\$:\"'=" read -r -a LASTWORD_PARTS <<< "${COMP_WORDS[$COMP_CWORD]}z"
  # And remove that added character again
  LASTWORD_LASTPART=${LASTWORD_PARTS[${#LASTWORD_PARTS[@]}-1]}

  #echo "COMP_WORDBREAKS: $COMP_WORDBREAKS" 1>&2
  #echo "COMP_WORDS[$COMP_CWORD]: ${COMP_WORDS[$COMP_CWORD]}" 1>&2
  #echo "LASTWORD_LASTPART: $LASTWORD_LASTPART" 1>&2


  # calc how many characters from the last word won't be replaced by the shell
  STRIP_CHARS=$((${#COMP_WORDS[$COMP_CWORD]} - ${#LASTWORD_LASTPART} + 1))
  # Make sure we only let suggestions through that append (not those that change stuff left to the cursor)
  TESTLEN=${#COMP_WORDS[$COMP_CWORD]}
  PREFIX="${COMP_WORDS[$COMP_CWORD]:0:TESTLEN}"
  for i in "${COMPREPLY[@]}"; do
    if [ "${i:0:$TESTLEN}" == "$PREFIX" ]; then
      echo "${i:$STRIP_CHARS}"
      #echo "completion: ${i:$STRIP_CHARS}" 1>&2
    fi
  done
}

if [ -z "$WHRUNKIT_DATADIR" ]; then
  if [ "$EUID" == "0" ]; then
    WHRUNKIT_DATADIR="/opt/runkit-data"
    if [ ! -d "$WHRUNKIT_DATADIR" ] && [ -d /opt/whrunkit ] ; then
      mv /opt/whrunkit "$WHRUNKIT_DATADIR"
    fi
  else
    WHRUNKIT_DATADIR="$HOME/whrunkit"
  fi
fi

# Needs WHRUNKIT_TARGETDIR
allocate_container_ipv4()
{
  local NETWORKPREFIX
  get_runkit_var NETWORKPREFIX networkprefix
  USEIP="$(cat "$WHRUNKIT_TARGETDIR"/container.ipv4 2>/dev/null || true)"
  if [ -z "$USEIP" ]; then
    (
      [ "$(uname)" == "Darwin" ] || flock 200 # No flock on macOS, but we'll take our chances as macOS is not server-production-ready anyway
      # Find a free IP address
      for LASTOCTET in $(seq 2 253) ; do
        ISINUSE=0
        USEIP="${NETWORKPREFIX}.${LASTOCTET}"
        for IP in $(cat "$WHRUNKIT_DATADIR"/*/container.ipv4 2>/dev/null || true); do
          if [ "$IP" == "$USEIP" ]; then
            ISINUSE=1
            break;
          fi
        done
        if [ "$ISINUSE" == "0" ]; then
          break;
        fi
      done
      [ "$ISINUSE" == "0" ] || die "Unable to find a free IP address"
      echo "$USEIP" > "$WHRUNKIT_TARGETDIR"/container.ipv4
    ) 200>"$WHRUNKIT_DATADIR"/.lock
    USEIP="$(cat "$WHRUNKIT_TARGETDIR"/container.ipv4 2>/dev/null || true)"
  fi
  echo "$USEIP"
}

[ -n "$WHRUNKIT_PROJECTS" ] || WHRUNKIT_PROJECTS="$HOME/projects"

export WHRUNKIT_DATADIR WHRUNKIT_ROOT
export REGISTRY_AUTH_FILE="$WHRUNKIT_DATADIR/_settings/registry-auth.json" # To persist podman auth settings

mkdir -p "$WHRUNKIT_DATADIR"
WEBHARE_RUNKIT_KEYFILE=""
trap onexit EXIT #Cleanup WEBHARE_RUNKIT_KEYFILE if it exists
