#!/usr/bin/env bash
# Deploys CoffeeReader to a k3s dev cluster set up by DevClusterBuilder (devcluster.sh): the app in its own
# "coffeereader" namespace, served by the cluster's Traefik at https://reader.<your dev domain>.
#
#   sudo ./deploy-cluster.sh                          # build this checkout, deploy it (run it again to update)
#   sudo ./deploy-cluster.sh --books-dir /srv/ebooks  # read the books from a folder on the server
#   sudo ./deploy-cluster.sh status
#   sudo ./deploy-cluster.sh logs
#   sudo ./deploy-cluster.sh backup                   # save the database (and uploaded books) to a file
#
# Run ./deploy-cluster.sh help for every option. For Docker Compose instead of Kubernetes, see docker-compose.yml.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST_DIR="$SCRIPT_DIR/deploy/k8s"
NS=coffeereader
LOCAL_IMAGE=localhost/coffeereader   # images built here are imported into k3s under this name
DEVCLUSTER_CONFIG=/etc/devcluster/config.env
APP_UID=1654                         # the "app" user of the .NET images, which the image runs as
MAINTENANCE_POD=coffeereader-maintenance

# Settings: from flags, then from the previous deployment (kept in the cluster), then defaults.
HOST=""
IMAGE=""
BUILDER=""
BOOKS_DIR=""
BOOKS_DIR_GIVEN=0   # --books-dir or --books-volume was passed
CONFIG_STORAGE="2Gi"
BOOKS_STORAGE="20Gi"
ASSUME_YES=0
declare -A SET=()   # app settings given as flags, by environment variable name

bold() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33mWarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: sudo ./deploy-cluster.sh [command] [options]

Deploys CoffeeReader to a k3s cluster set up with DevClusterBuilder. Run it on the cluster's server.

Commands:
  deploy          Build this checkout, load the image into k3s and deploy or update the app (the default).
  status          Show the pod, the address, where the books are and the app's health.
  logs            Follow the app's logs.
  backup [FILE]   Save the database, covers and sign-in keys, plus the books when they're stored in the cluster
                  (default: coffeereader-<date>.tar.gz in this directory). The app is offline while it copies.
  restore FILE    Replace the app's data with a backup (asks first; -y to skip).
  manifests       Print the Kubernetes manifests deploy would apply (no changes; no root needed).
  uninstall       Delete the app and its volumes: the database and any books stored in the cluster (asks first;
                  -y to skip). A --books-dir folder is left alone.
  help            Show this help.

Options for deploy (kept for later runs, so they're only needed when changing something):
  --host NAME             Address of the app. Default: reader.<domain from devcluster.sh>.
  --books-dir DIR         Use this folder on the server as the library, instead of a volume in the cluster. The app
                          runs as the folder's owner, so it can save uploads there (like PUID/PGID with Compose).
  --books-volume          Go back to keeping the books in a volume in the cluster (the default).
  --max-upload-mb N       Largest file an upload may be, in MB. Default: 512.
  --scan-interval MIN     Minutes between full library rescans, a fallback to noticing changes as they happen.
                          0 turns it off. Default: 60.
  --image REF             Deploy this image (from a registry the cluster can pull from) instead of building.
  --builder TOOL          Build with docker, podman or buildah. Default: whichever is installed; if none is,
                          buildah is installed (a small daemonless builder that leaves the network alone).
  --config-storage SIZE   Size of the database volume when it's first created. Default: 2Gi.
  --books-storage SIZE    Size of the books volume when it's first created. Default: 20Gi.
  -y, --yes               Don't ask for confirmation.
EOF
}

# ---------------------------------------------------------------- helpers

need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required. $2"; }

on_k3s_server() { command -v k3s >/dev/null 2>&1 && [[ -d /var/lib/rancher/k3s/server ]]; }

# containerd's ctr, talking to k3s's containerd (never Docker's) in the namespace Kubernetes uses.
k3s_ctr() {
  local sock=/run/k3s/containerd/containerd.sock
  if k3s ctr --help >/dev/null 2>&1; then k3s ctr --address "$sock" -n k8s.io "$@"
  else ctr --address "$sock" -n k8s.io "$@"; fi
}

setup_kubectl() {
  need kubectl "Run this on the k3s server (or install kubectl and point KUBECONFIG at the cluster)."
  if [[ -z "${KUBECONFIG:-}" && -r /etc/rancher/k3s/k3s.yaml ]]; then export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; fi
  kubectl get --raw /readyz >/dev/null 2>&1 \
    || die "Can't reach the cluster with kubectl. On the k3s server, run this with sudo."
}

valid_host() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
valid_size() { [[ "$1" =~ ^[1-9][0-9]*(Mi|Gi|Ti)$ ]]; }
# An absolute path that can go in a double-quoted YAML string as it is.
valid_dir() { [[ "$1" == /* && "$1" != *[\"\\]* && "$1" != *$'\n'* ]]; }

# kv CONFIGMAP KEY: a value from a ConfigMap in the namespace (empty if there isn't one).
kv() { kubectl -n "$NS" get configmap "$1" -o "go-template={{index .data \"$2\"}}" 2>/dev/null | grep -v '^<no value>$' || true; }

exists() { kubectl -n "$NS" get "$@" >/dev/null 2>&1; }

confirm() { # confirm "What happens" WORD
  [[ $ASSUME_YES -eq 0 ]] || return 0
  [[ -t 0 ]] || die "Pass -y to confirm."
  warn "$1"
  local answer=""
  read -r -p "Type the word $2 to continue: " answer
  [[ "$answer" == "$2" ]] || die "Cancelled."
}

# The books volume, as it goes under "- name: books" in the pod specs.
books_volume() {
  if [[ -n "$BOOKS_DIR" ]]; then printf 'hostPath: {path: "%s", type: Directory}' "$BOOKS_DIR"
  else printf 'persistentVolumeClaim: {claimName: coffeereader-books}'; fi
}

# render FILE: print a manifest with its {{PLACEHOLDERS}} filled in.
render() {
  local content
  content="$(<"$1")"
  content="${content//"{{HOST}}"/"$HOST"}"
  content="${content//"{{IMAGE}}"/"$IMAGE"}"
  content="${content//"{{PULL_POLICY}}"/"$PULL_POLICY"}"
  content="${content//"{{RUN_UID}}"/"$RUN_UID"}"
  content="${content//"{{RUN_GID}}"/"$RUN_GID"}"
  content="${content//"{{BOOKS_VOLUME}}"/"$(books_volume)"}"
  content="${content//"{{TMP_SIZE}}"/"$TMP_SIZE"}"
  content="${content//"{{CONFIG_STORAGE}}"/"$CONFIG_STORAGE"}"
  content="${content//"{{BOOKS_STORAGE}}"/"$BOOKS_STORAGE"}"
  content="${content//"{{CONFIG_HASH}}"/"$CONFIG_HASH"}"
  printf '%s\n' "$content"
}

# The folder on the server behind a volume (k3s's local-path storage), if it can be found.
volume_path() {
  local pv
  pv="$(kubectl -n "$NS" get pvc "$1" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  [[ -n "$pv" ]] || return 0
  kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}' 2>/dev/null || true
}

# ---------------------------------------------------------------- parse arguments

COMMAND="deploy"
if [[ $# -gt 0 && "$1" != -* ]]; then COMMAND="$1"; shift; fi
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="${2:?--host needs a value}"; shift ;;
    --books-dir) BOOKS_DIR="${2:?--books-dir needs a folder}"; BOOKS_DIR_GIVEN=1; shift ;;
    --books-volume) BOOKS_DIR=""; BOOKS_DIR_GIVEN=1 ;;
    --max-upload-mb) SET[Uploads__MaxFileSizeMb]="${2:?--max-upload-mb needs a number}"; shift ;;
    --scan-interval) SET[LibraryScan__IntervalMinutes]="${2:?--scan-interval needs a number of minutes}"; shift ;;
    --image) IMAGE="${2:?--image needs a value}"; shift ;;
    --builder) BUILDER="${2:?--builder needs a value}"; shift ;;
    --config-storage) CONFIG_STORAGE="${2:?--config-storage needs a size}"; shift ;;
    --books-storage) BOOKS_STORAGE="${2:?--books-storage needs a size}"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "Unknown option: $1" ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done

# ---------------------------------------------------------------- settings

PREVIOUS_BOOKS_DIR=""
RUN_UID=""
RUN_GID=""

# The previous deployment's settings, so a plain re-run keeps them.
load_previous() {
  [[ -n "$HOST" ]] || HOST="$(kv deploy-settings HOST)"
  PREVIOUS_BOOKS_DIR="$(kv deploy-settings BOOKS_DIR)"
  [[ $BOOKS_DIR_GIVEN -eq 1 ]] || BOOKS_DIR="$PREVIOUS_BOOKS_DIR"
  RUN_UID="$(kv deploy-settings RUN_UID)"
  RUN_GID="$(kv deploy-settings RUN_GID)"
  local key value
  for key in Uploads__MaxFileSizeMb LibraryScan__IntervalMinutes; do
    if [[ -z "${SET[$key]:-}" ]]; then
      value="$(kv coffeereader-settings "$key")"
      [[ -z "$value" ]] || SET[$key]="$value"
    fi
  done
}

resolve_settings() {
  local domain=""
  [[ -r "$DEVCLUSTER_CONFIG" ]] && domain="$(sed -n 's/^DOMAIN=//p' "$DEVCLUSTER_CONFIG" | head -n1)"
  domain="${domain,,}"
  if [[ -z "$HOST" ]]; then
    [[ -n "$domain" ]] || die "Pass --host (e.g. --host reader.dev.example.com); no devcluster.sh domain was found."
    HOST="reader.$domain"
  fi
  HOST="${HOST,,}"
  valid_host "$HOST" || die "'$HOST' isn't a valid host name."
  if [[ -n "$domain" && "${HOST#*.}" != "$domain" ]]; then
    warn "The cluster's certificate covers *.$domain, which doesn't include $HOST; browsers will reject it."
  fi

  : "${SET[Uploads__MaxFileSizeMb]:=512}"
  : "${SET[LibraryScan__IntervalMinutes]:=60}"
  [[ "${SET[Uploads__MaxFileSizeMb]}" =~ ^[1-9][0-9]{0,4}$ ]] || die "--max-upload-mb must be a number from 1 to 99999."
  [[ "${SET[LibraryScan__IntervalMinutes]}" =~ ^[0-9]{1,5}$ ]] || die "--scan-interval must be a number of minutes."
  # Room for an upload in progress (the app receives it in /tmp before saving it to the library).
  TMP_SIZE="$(( SET[Uploads__MaxFileSizeMb] + 512 ))Mi"
  valid_size "$CONFIG_STORAGE" || die "--config-storage must be a size such as 2Gi."
  valid_size "$BOOKS_STORAGE" || die "--books-storage must be a size such as 20Gi."

  resolve_books_dir
}

# Who the app runs as: the books folder's owner, so it can save uploads there, or else the image's own user.
resolve_books_dir() {
  if [[ -z "$BOOKS_DIR" ]]; then
    RUN_UID=$APP_UID
    RUN_GID=$APP_UID
    return
  fi
  [[ "$BOOKS_DIR" == / ]] || BOOKS_DIR="${BOOKS_DIR%/}"
  valid_dir "$BOOKS_DIR" || die "--books-dir must be an absolute path without double quotes or backslashes."
  if [[ ! -d "$BOOKS_DIR" ]]; then
    # Only the server can check the folder. From elsewhere, keep what was found there last time.
    if ! on_k3s_server && [[ "$BOOKS_DIR" == "$PREVIOUS_BOOKS_DIR" && -n "$RUN_UID" && -n "$RUN_GID" ]]; then return; fi
    on_k3s_server || die "--books-dir is a folder on the server: run this there to set it."
    die "$BOOKS_DIR doesn't exist on this server (or isn't a folder). Create it, or check the path."
  fi
  case "$BOOKS_DIR" in
    /|/bin|/boot|/dev|/etc|/lib|/lib64|/proc|/root|/run|/sbin|/sys|/usr|/var|/var/lib|/var/lib/rancher*)
      die "$BOOKS_DIR is a system folder; use a folder of its own for the books." ;;
  esac
  RUN_UID="$(stat -c %u "$BOOKS_DIR")"
  RUN_GID="$(stat -c %g "$BOOKS_DIR")"
  if [[ "$RUN_UID" == 0 ]]; then
    warn "$BOOKS_DIR belongs to root, and the app doesn't run as root: it can read the books (if they're readable"
    warn "by everyone) but can't save uploads or delete books there. To allow that: sudo chown -R $APP_UID:$APP_UID $BOOKS_DIR"
    RUN_UID=$APP_UID
    RUN_GID=$APP_UID
  fi
}

# ---------------------------------------------------------------- image

image_tag() {
  local git=(git -C "$SCRIPT_DIR" -c safe.directory="$SCRIPT_DIR") tag
  if tag="$("${git[@]}" rev-parse --short=12 HEAD 2>/dev/null)"; then
    # Uncommitted changes get their own tag, so every deploy of them rolls out.
    if [[ -n "$("${git[@]}" status --porcelain 2>/dev/null)" ]]; then tag+="-dirty-$(date +%Y%m%d%H%M%S)"; fi
  else
    tag="build-$(date +%Y%m%d%H%M%S)"
  fi
  printf '%s' "$tag"
}

pick_builder() {
  if [[ -n "$BUILDER" ]]; then
    case "$BUILDER" in docker|podman|buildah) ;; *) die "--builder must be docker, podman or buildah." ;; esac
    need "$BUILDER" "Install it or pick another --builder."
    return
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then BUILDER=docker
  elif command -v podman >/dev/null 2>&1; then BUILDER=podman
  elif command -v buildah >/dev/null 2>&1; then BUILDER=buildah
  else
    info "No container builder found; installing buildah (from Ubuntu's repositories)."
    if ! { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq buildah >/dev/null; }; then
      die "Couldn't install buildah. Install docker, podman or buildah, or pass --image."
    fi
    BUILDER=buildah
  fi
}

build_and_import() {
  bold "Building the image"
  [[ $EUID -eq 0 ]] || die "Building and loading the image into k3s needs root: run with sudo (or pass --image)."
  on_k3s_server || die "Run this on the k3s server to build there, or pass --image with an image from a registry."
  [[ -f "$SCRIPT_DIR/Dockerfile" ]] || die "No Dockerfile in $SCRIPT_DIR."
  pick_builder

  # The Dockerfile picks the .NET runtime for the target from these. Builders without BuildKit don't set them.
  local arch
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "CoffeeReader's image is built for amd64 and arm64, not $(uname -m)." ;;
  esac
  local build_args=(--build-arg "BUILDPLATFORM=linux/$arch" --build-arg "TARGETARCH=$arch")

  IMAGE="$LOCAL_IMAGE:$(image_tag)"
  info "$IMAGE with $BUILDER (the first build downloads the .NET and Node images; later ones reuse them)"
  local archive
  archive="$(mktemp --suffix=.tar)"
  # shellcheck disable=SC2064 # expand now: the path is fixed
  trap "rm -f '$archive'" EXIT
  case "$BUILDER" in
    docker)
      docker build "${build_args[@]}" -t "$IMAGE" "$SCRIPT_DIR"
      docker save -o "$archive" "$IMAGE" ;;
    podman)
      podman build --network host "${build_args[@]}" -t "$IMAGE" "$SCRIPT_DIR"
      podman save --format docker-archive -o "$archive" "$IMAGE" ;;
    buildah)
      buildah bud --network host --layers "${build_args[@]}" -t "$IMAGE" "$SCRIPT_DIR"
      rm -f "$archive"
      buildah push "$IMAGE" "docker-archive:$archive:$IMAGE" ;;
  esac

  bold "Loading the image into k3s"
  k3s_ctr images import "$archive" >/dev/null
  rm -f "$archive"
  k3s_ctr images ls -q | grep -qx "$IMAGE" || die "The image didn't show up in k3s after importing it."
  info "Loaded $IMAGE"
}

# Remove images from earlier builds, in k3s and in the builder (the latest stays, as the builder's cache).
prune_images() {
  local old
  old="$(k3s_ctr images ls -q | grep "^$LOCAL_IMAGE:" | grep -vx "$IMAGE" || true)"
  if [[ -n "$old" ]]; then
    # shellcheck disable=SC2086 # one image per word
    k3s_ctr images rm $old >/dev/null 2>&1 || true
  fi
  local ref
  case "$BUILDER" in
    docker) docker images --format '{{.Repository}}:{{.Tag}}' "$LOCAL_IMAGE" ;;
    podman) podman images --format '{{.Repository}}:{{.Tag}}' "$LOCAL_IMAGE" ;;
    buildah) buildah images --format '{{.Name}}:{{.Tag}}' "$LOCAL_IMAGE" ;;
  esac 2>/dev/null | grep -vx "$IMAGE" | while read -r ref; do
    "$BUILDER" rmi "$ref" >/dev/null 2>&1 || true
  done
}

# ---------------------------------------------------------------- deploy

cmd_deploy() {
  setup_kubectl
  [[ -d "$MANIFEST_DIR" ]] || die "Can't find $MANIFEST_DIR."
  kubectl get crd ingressroutes.traefik.io >/dev/null 2>&1 \
    || die "Traefik's IngressRoute type isn't installed. Set the cluster up with devcluster.sh first."
  load_previous
  resolve_settings

  local built=0
  if [[ -n "$IMAGE" ]]; then
    PULL_POLICY=IfNotPresent
  else
    build_and_import
    PULL_POLICY=Never   # it's only in this server's k3s, not in any registry
    built=1
  fi

  bold "Deploying to https://$HOST"
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # Volumes are created once: their size can't change afterwards, and they must never be replaced.
  if ! exists pvc coffeereader-config; then
    render "$MANIFEST_DIR/config-volume.yaml" | kubectl apply -f - >/dev/null
  fi
  if [[ -z "$BOOKS_DIR" ]]; then
    if ! exists pvc coffeereader-books; then
      render "$MANIFEST_DIR/books-volume.yaml" | kubectl apply -f - >/dev/null
    fi
    info "Books are kept in a volume in the cluster. Upload them in the app."
  else
    info "Books come from $BOOKS_DIR on the server; the app runs as its owner ($RUN_UID:$RUN_GID)."
    if exists pvc coffeereader-books; then
      warn "The books volume used before is still there, and no longer shown in the app. Copy out anything you want"
      warn "from $(volume_path coffeereader-books || true), then delete it: kubectl -n $NS delete pvc coffeereader-books"
    fi
  fi

  # App settings, as environment variables. Traefik passes on the visitor's address and https.
  local settings=(--from-literal=ReverseProxy__TrustForwardedHeaders=true) key
  for key in "${!SET[@]}"; do settings+=(--from-literal="$key=${SET[$key]}"); done
  kubectl -n "$NS" create configmap coffeereader-settings "${settings[@]}" --dry-run=client -o yaml \
    | kubectl apply -f - >/dev/null
  kubectl -n "$NS" create configmap deploy-settings --from-literal=HOST="$HOST" --from-literal=BOOKS_DIR="$BOOKS_DIR" \
    --from-literal=RUN_UID="$RUN_UID" --from-literal=RUN_GID="$RUN_GID" --dry-run=client -o yaml \
    | kubectl apply -f - >/dev/null

  # Pods only read settings when they start, so a hash of them goes into the pod template: changing a setting
  # (even without a new image) rolls the app out again.
  CONFIG_HASH="$(kubectl -n "$NS" get configmap coffeereader-settings -o jsonpath='{.data}' | sha256sum | cut -c1-16)"
  render "$MANIFEST_DIR/app.yaml" | kubectl apply -f - >/dev/null

  info "Waiting for the app to start"
  if ! kubectl -n "$NS" rollout status deployment/coffeereader --timeout=600s >/dev/null; then
    die "The app didn't become ready. See: sudo $0 logs   (and: kubectl -n $NS get pods)"
  fi
  info "Running $IMAGE"
  [[ $built -eq 0 ]] || prune_images

  check_app
  print_summary
}

check_app() {
  bold "Checking https://$HOST"
  local url="https://$HOST/health" args=(-s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10)
  # On the server, go through Traefik directly (also works before DNS has caught up).
  if on_k3s_server; then args+=(--resolve "$HOST:443:127.0.0.1"); fi
  local code="" attempt
  # Traefik takes a moment to notice a new pod, so give it up to half a minute.
  for attempt in $(seq 1 15); do
    code="$(curl "${args[@]}" "$url" || true)"
    if [[ "$code" == 200 ]]; then
      info "The app answers through Traefik over HTTPS."
      return
    elif code="$(curl "${args[@]}" -k "$url" || true)" && [[ "$code" == 200 ]]; then
      warn "The app answers, but the certificate isn't trusted yet (still being issued, or Let's Encrypt staging)."
      return
    fi
    [[ $attempt -eq 15 ]] || sleep 2
  done
  warn "https://$HOST/health answered '$code'. See: kubectl -n kube-system logs deploy/traefik"
}

# Whether nobody has created the administrator account yet (asked through the Kubernetes API's service proxy).
needs_setup() {
  local status
  status="$(kubectl -n "$NS" get --raw "/api/v1/namespaces/$NS/services/coffeereader:http/proxy/api/auth/status" 2>/dev/null || true)"
  [[ "$status" == *'"setupRequired":true'* ]]
}

print_summary() {
  bold "Done"
  info "Open https://$HOST on a device on your Meshnet."
  if needs_setup; then
    info "Create the administrator account there now: the first account made becomes the administrator."
  fi
  if [[ -n "$BOOKS_DIR" ]]; then
    info "Add books by uploading them in the app or by copying them into $BOOKS_DIR; the library notices either."
  else
    info "Add books by uploading them in the app. On the server they're in $(volume_path coffeereader-books || true)."
  fi
  cat <<EOF

    Update after pulling new code:  sudo $0
    Status / logs / backup:         sudo $0 status | logs | backup
EOF
}

# ---------------------------------------------------------------- status and logs

cmd_status() {
  setup_kubectl
  load_previous
  if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
    info "Not deployed (no namespace $NS). Deploy with: sudo $0"
    return
  fi
  bold "Pods"
  kubectl -n "$NS" get pods -o wide
  bold "Image"
  info "$(kubectl -n "$NS" get deployment coffeereader -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo none)"
  bold "Storage"
  info "Database, covers and sign-in keys: $(volume_path coffeereader-config || true)"
  if [[ -n "$BOOKS_DIR" ]]; then
    info "Books: $BOOKS_DIR (the app runs as $RUN_UID:$RUN_GID)"
  else
    info "Books: $(volume_path coffeereader-books || true)"
  fi
  if [[ -n "$HOST" ]]; then
    check_app
  fi
}

cmd_logs() {
  setup_kubectl
  kubectl -n "$NS" logs deployment/coffeereader -c app --tail=200 -f
}

# ---------------------------------------------------------------- backup and restore

APP_STOPPED=0

# Stop the app so nothing writes to its database while it's copied. resume_app (also run on exit) starts it again.
stop_app() {
  info "Stopping the app"
  APP_STOPPED=1
  trap resume_app EXIT
  kubectl -n "$NS" scale deployment/coffeereader --replicas=0 >/dev/null
  kubectl -n "$NS" wait --for=delete pod -l app.kubernetes.io/name=coffeereader --timeout=180s >/dev/null 2>&1 || true
}

resume_app() {
  kubectl -n "$NS" delete pod "$MAINTENANCE_POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  [[ $APP_STOPPED -eq 1 ]] || return 0
  APP_STOPPED=0
  info "Starting the app again"
  kubectl -n "$NS" scale deployment/coffeereader --replicas=1 >/dev/null
  kubectl -n "$NS" rollout status deployment/coffeereader --timeout=600s >/dev/null \
    || warn "The app didn't become ready again. See: sudo $0 logs"
}

# A pod with the app's volumes (deploy/k8s/maintenance.yaml), running the deployed image as the app's user.
start_maintenance() {
  IMAGE="$(kubectl -n "$NS" get deployment coffeereader -o jsonpath='{.spec.template.spec.containers[0].image}')"
  PULL_POLICY="$(kubectl -n "$NS" get deployment coffeereader -o jsonpath='{.spec.template.spec.containers[0].imagePullPolicy}')"
  [[ -n "$RUN_UID" && -n "$RUN_GID" ]] || { RUN_UID=$APP_UID; RUN_GID=$APP_UID; }
  kubectl -n "$NS" delete pod "$MAINTENANCE_POD" --ignore-not-found --wait=true >/dev/null
  render "$MANIFEST_DIR/maintenance.yaml" | kubectl apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$MAINTENANCE_POD" --timeout=180s >/dev/null \
    || die "The maintenance pod didn't start. See: kubectl -n $NS describe pod $MAINTENANCE_POD"
}

in_maintenance() { kubectl -n "$NS" exec -i "$MAINTENANCE_POD" -- "$@"; }

require_deployed() {
  setup_kubectl
  exists deployment coffeereader || die "CoffeeReader isn't deployed (no deployment in namespace $NS)."
  load_previous
}

cmd_backup() {
  require_deployed
  local file="${POSITIONAL[0]:-$PWD/coffeereader-$(date +%Y%m%d-%H%M%S).tar.gz}"
  [[ ! -e "$file" ]] || die "$file already exists."
  local parts=(config)
  [[ -n "$BOOKS_DIR" ]] || parts+=(books)
  bold "Backing up CoffeeReader to $file"
  if [[ -n "$BOOKS_DIR" ]]; then
    info "The database, covers and sign-in keys. The books are in $BOOKS_DIR on the server; back that up too."
  else
    info "The database, covers and sign-in keys, and the books."
  fi
  info "The app is offline while it copies, so the database is saved as a whole."
  stop_app
  start_maintenance
  info "Copying"
  if ! ( umask 077; in_maintenance tar -C / -czf - "${parts[@]}" >"$file" ); then
    rm -f "$file"
    die "Copying failed."
  fi
  resume_app
  info "Saved $(du -h "$file" | cut -f1). Restore it with: sudo $0 restore $file"
}

cmd_restore() {
  require_deployed
  local file="${POSITIONAL[0]:-}"
  [[ -n "$file" ]] || die "Which backup? sudo $0 restore FILE"
  [[ -r "$file" ]] || die "Can't read $file."
  local entries
  entries="$(tar -tzf "$file" 2>/dev/null | cut -d/ -f1 | sort -u)" || die "$file isn't a CoffeeReader backup (a .tar.gz)."
  grep -qx config <<<"$entries" || die "$file has no config folder, so it isn't a CoffeeReader backup."
  local parts=(config) what="the database (accounts, shelves, reading progress), covers and sign-in keys"
  if grep -qx books <<<"$entries"; then
    if [[ -z "$BOOKS_DIR" ]]; then
      parts+=(books)
      what+=", and every book in the cluster's books volume"
    else
      warn "The backup also has books, but they now come from $BOOKS_DIR, which this leaves alone."
      warn "To get them: tar -xzf $file books/"
    fi
  fi
  bold "Restoring $file"
  confirm "This replaces CoffeeReader's $what with the backup's." restore
  stop_app
  start_maintenance
  info "Replacing the data"
  # Empty the volumes first, so nothing newer than the backup is left behind.
  # shellcheck disable=SC2016 # expanded by the pod's shell
  in_maintenance sh -c 'for part; do find "/$part" -mindepth 1 -delete; done' sh "${parts[@]}" \
    || die "Couldn't empty the volumes."
  in_maintenance tar -C / -xzf - --no-same-owner --no-overwrite-dir "${parts[@]}" <"$file" \
    || die "Couldn't unpack the backup. The app's data may be incomplete: restore again, or restore another backup."
  resume_app
  info "Restored."
}

# ---------------------------------------------------------------- other commands

cmd_manifests() {
  HOST="${HOST:-reader.dev.example.com}"
  IMAGE="${IMAGE:-$LOCAL_IMAGE:TAG}"
  PULL_POLICY=$([[ "$IMAGE" == "$LOCAL_IMAGE:"* ]] && echo Never || echo IfNotPresent)
  CONFIG_HASH=example
  RUN_UID=$APP_UID
  RUN_GID=$APP_UID
  TMP_SIZE="$(( ${SET[Uploads__MaxFileSizeMb]:-512} + 512 ))Mi"
  if [[ -n "$BOOKS_DIR" ]]; then
    valid_dir "$BOOKS_DIR" || die "--books-dir must be an absolute path without double quotes or backslashes."
  fi
  local file
  for file in config-volume.yaml books-volume.yaml app.yaml maintenance.yaml; do
    echo "# ---- $file"
    render "$MANIFEST_DIR/$file"
    echo "---"
  done
}

cmd_uninstall() {
  setup_kubectl
  kubectl get namespace "$NS" >/dev/null 2>&1 || { info "Nothing to remove (no namespace $NS)."; return; }
  load_previous
  local what="CoffeeReader, its database (every account, shelf and reading position)"
  if exists pvc coffeereader-books; then what+=" and the books stored in the cluster"; fi
  confirm "This deletes $what. Consider: sudo $0 backup" delete
  kubectl delete namespace "$NS" --wait=true
  if on_k3s_server && [[ $EUID -eq 0 ]]; then
    local images
    images="$(k3s_ctr images ls -q | grep "^$LOCAL_IMAGE:" || true)"
    # shellcheck disable=SC2086 # one image per word
    [[ -z "$images" ]] || k3s_ctr images rm $images >/dev/null 2>&1 || true
  fi
  info "Removed."
  [[ -z "$BOOKS_DIR" ]] || info "The books in $BOOKS_DIR are still there."
}

PULL_POLICY=""
CONFIG_HASH=""
TMP_SIZE=""
case "$COMMAND" in
  deploy) cmd_deploy ;;
  status) cmd_status ;;
  logs) cmd_logs ;;
  backup) cmd_backup ;;
  restore) cmd_restore ;;
  manifests) cmd_manifests ;;
  uninstall) cmd_uninstall ;;
  help|-h|--help) usage ;;
  *) usage >&2; die "Unknown command: $COMMAND" ;;
esac
