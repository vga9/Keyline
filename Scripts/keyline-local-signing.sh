#!/bin/zsh
# Inspect, guide or delete the local self-signed code-signing identity used by
# Plan 1 (KeylineLocalSigning). This script NEVER generates private key
# material and never imports or exports a private key or p12: same-user
# processes can read any temporary file in a user-owned directory and can read
# process argv/environment, so key generation must happen inside the keychain
# via Keychain Access Certificate Assistant. The private key is created by and
# stays inside the keychain from generation to storage; scripts only inspect
# or delete the result. No Apple or shared developer account is used.
set -euo pipefail
umask 077

SIGNING_DIR="${KEYLINE_SIGNING_DIR:-$HOME/Library/Application Support/Keyline/LocalSigning}"
DEFAULT_KEYCHAIN_DB="$SIGNING_DIR/KeylineLocalSigning.keychain-db"
DEFAULT_KEYCHAIN_LEGACY="$SIGNING_DIR/KeylineLocalSigning.keychain"
ENV_KEYCHAIN_OVERRIDE=0
AMBIGUOUS_KEYCHAIN=0
# Keychain Access can save a Keychain Name+Location keychain as either
# `<name>.keychain-db` or `<name>.keychain` depending on macOS version. Accept
# both; prefer the modern `.keychain-db` when both are present and warn about
# the ambiguity. An explicit KEYLINE_SIGNING_KEYCHAIN always wins.
if [[ -n "${KEYLINE_SIGNING_KEYCHAIN:-}" ]]; then
  ENV_KEYCHAIN_OVERRIDE=1
  KEYCHAIN="$KEYLINE_SIGNING_KEYCHAIN"
elif [[ -e "$DEFAULT_KEYCHAIN_DB" && -e "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  AMBIGUOUS_KEYCHAIN=1
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
elif [[ -e "$DEFAULT_KEYCHAIN_DB" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
elif [[ -e "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
  KEYCHAIN="$DEFAULT_KEYCHAIN_LEGACY"
else
  KEYCHAIN="$DEFAULT_KEYCHAIN_DB"
fi
LEGACY_PASSWORD_PATH="$SIGNING_DIR/.keychain-password"
IDENTITY="${KEYLINE_SIGNING_IDENTITY:-KeylineLocalSigning}"
KEYCHAIN_DIR="${KEYCHAIN:h}"
KEYCHAIN_NAME="${KEYCHAIN:t}"
KEYCHAIN_NAME="${KEYCHAIN_NAME%.keychain-db}"
KEYCHAIN_NAME="${KEYCHAIN_NAME%.keychain}"

usage() {
  print -u2 -- "Usage: zsh Scripts/keyline-local-signing.sh <create|status|fingerprint|delete>"
  print -u2 -- "  create       Check for an existing identity; otherwise print exact Keychain Access Certificate Assistant steps and fail closed."
  print -u2 -- "  status       Check for legacy/temp key material, then show keychain path, identity name and certificate SHA-1 (no secrets)."
  print -u2 -- "  fingerprint  Print the 40-hex certificate SHA-1 used for requirement pinning."
  print -u2 -- "  delete       Remove the local keychain and any legacy password/temp key residue (destructive)."
  print -u2 -- "Environment overrides: KEYLINE_SIGNING_DIR, KEYLINE_SIGNING_KEYCHAIN, KEYLINE_SIGNING_IDENTITY."
  print -u2 -- "Keychain file suffix: both KeylineLocalSigning.keychain-db and KeylineLocalSigning.keychain are supported."
  print -u2 -- "No password is accepted, read, written or passed on the command line by this script."
}

warn_ambiguous_keychain() {
  if (( AMBIGUOUS_KEYCHAIN )); then
    print -u2 -- "WARNING: both $DEFAULT_KEYCHAIN_DB and $DEFAULT_KEYCHAIN_LEGACY exist; using $KEYCHAIN. Run 'zsh Scripts/keyline-local-signing.sh delete' to remove both."
  fi
}

certificate_pem_for() {
  /usr/bin/security find-certificate -c "$IDENTITY" -p "$1" 2>/dev/null
}

certificate_pem() {
  certificate_pem_for "$KEYCHAIN"
}

fingerprint_for() {
  local pem
  pem="$(certificate_pem_for "$1")" || return 1
  [[ -n "$pem" ]] || return 1
  /usr/bin/printf '%s' "$pem" | /usr/bin/openssl x509 -noout -fingerprint -sha1 2>/dev/null \
    | /usr/bin/sed 's/.*=//; s/://g' | /usr/bin/tr '[:lower:]' '[:upper:]'
}

fingerprint() {
  fingerprint_for "$KEYCHAIN"
}

print_create_steps() {
  print -u2 -- "Refusing to create signing key material automatically: this script never writes"
  print -u2 -- "an unencrypted key/p12 to a same-user-readable path or passes a password in argv/env."
  print -u2 -- "Create the identity once with macOS Keychain Access Certificate Assistant instead:"
  print -u2 -- ""
  print -u2 -- "1. Open Keychain Access:"
  print -u2 -- "   open \"/System/Library/CoreServices/Applications/Keychain Access.app\""
  print -u2 -- "2. Create a dedicated keychain: File > New Keychain..."
  print -u2 -- "   Keychain Name: $KEYCHAIN_NAME (exact, no spaces)"
  print -u2 -- "   Location: $KEYCHAIN_DIR (expected exact path after creation: $KEYCHAIN)"
  print -u2 -- "   macOS may save the file as KeylineLocalSigning.keychain or KeylineLocalSigning.keychain-db;"
  print -u2 -- "   this script accepts either suffix (both existing is treated as ambiguous; delete removes both)."
  print -u2 -- "   Set a strong password, and do NOT save the password in any file,"
  print -u2 -- "   environment variable, or shell history."
  print -u2 -- "3. Select the new keychain in the left sidebar so it is the active keychain."
  print -u2 -- "4. Choose Keychain Access > Certificate Assistant > Create a Certificate..."
  print -u2 -- "   Certificate Name: $IDENTITY (exact, no spaces)"
  print -u2 -- "   Identity Type: Self Signed Root"
  print -u2 -- "   Certificate Type: Code Signing"
  print -u2 -- "   Validity: 3650 days"
  print -u2 -- "   Do not import a key or certificate from a file. The private key is generated"
  print -u2 -- "   inside the keychain and never exists as a temporary key file."
  print -u2 -- "5. Click Create, then lock the new keychain (File > Lock Keychain). Do not"
  print -u2 -- "   configure trusted applications or partition lists; codesign should ask for"
  print -u2 -- "   interactive keychain/item authorization."
  print -u2 -- "6. Verify the identity (no secrets are printed):"
  print -u2 -- "   zsh Scripts/keyline-local-signing.sh status"
  print -u2 -- ""
  print -u2 -- "If you previously ran an older script that left key.pem/p12/.keychain-password"
  print -u2 -- "or .create.* residue, run 'zsh Scripts/keyline-local-signing.sh delete' first"
  print -u2 -- "and treat any identity created by the old flow as exposed/rotated."
  exit 1
}

check_residue() {
  local found=0
  local residue_path
  if [[ -e "$LEGACY_PASSWORD_PATH" ]]; then
    print -u2 -- "WARNING: legacy plaintext password file exists at $LEGACY_PASSWORD_PATH; delete it and rotate the identity."
    found=1
  fi
  local -a leftovers
  leftovers=("$SIGNING_DIR"/.create.*(N) "$SIGNING_DIR"/key.pem(N) "$SIGNING_DIR"/identity.p12(N)
    "$SIGNING_DIR"/*.p12(N) "$SIGNING_DIR"/*.key(N))
  for residue_path in "${leftovers[@]}"; do
    print -u2 -- "WARNING: leftover temporary/private key material exists at $residue_path; delete it and rotate the identity."
    found=1
  done
  return $found
}

cleanup_residue() {
  /bin/rm -f -- "$LEGACY_PASSWORD_PATH" "$SIGNING_DIR/key.pem" "$SIGNING_DIR/cert.pem" \
    "$SIGNING_DIR/ext.cnf" "$SIGNING_DIR/identity.p12"
  /bin/rm -f -- "$SIGNING_DIR"/*.p12(N) "$SIGNING_DIR"/*.key(N)
  /bin/rm -rf -- "$SIGNING_DIR"/.create.*(N)
}

case "${1:-status}" in
  create)
    existing_paths=()
    if (( ENV_KEYCHAIN_OVERRIDE )); then
      if [[ -e "$KEYCHAIN" ]]; then
        existing_paths+=("$KEYCHAIN")
      fi
    else
      if [[ -e "$DEFAULT_KEYCHAIN_DB" ]]; then
        existing_paths+=("$DEFAULT_KEYCHAIN_DB")
      fi
      if [[ -e "$DEFAULT_KEYCHAIN_LEGACY" ]]; then
        existing_paths+=("$DEFAULT_KEYCHAIN_LEGACY")
      fi
    fi
    if (( ${#existing_paths[@]} > 0 )); then
      for candidate_path in "${existing_paths[@]}"; do
        if [[ -n "$(certificate_pem_for "$candidate_path" || true)" ]]; then
          KEYCHAIN="$candidate_path"
          warn_ambiguous_keychain
          print "Local signing identity already exists (nothing changed)."
          print "Keychain: $KEYCHAIN"
          print "Identity: $IDENTITY"
          print "Certificate SHA-1: $(fingerprint)"
          if [[ -e "$LEGACY_PASSWORD_PATH" ]]; then
            print -u2 -- "WARNING: legacy plaintext password file exists at $LEGACY_PASSWORD_PATH."
            print -u2 -- "Remove it and rotate the identity with delete/create before relying on private-key isolation."
          fi
          check_residue || true
          exit 0
        fi
      done
      warn_ambiguous_keychain
      print -u2 -- "Refusing to overwrite an existing keychain without the identity: $KEYCHAIN"
      print -u2 -- "Keep this keychain and create the '$IDENTITY' certificate inside it with"
      print -u2 -- "Keychain Access > Certificate Assistant > Create a Certificate... (Certificate Name: $IDENTITY; Self Signed Root; Code Signing; Validity: 3650 days)."
      exit 1
    fi
    [[ -n "$IDENTITY" ]] || { print -u2 -- 'Identity name must not be empty.'; exit 1; }
    /bin/mkdir -p "$SIGNING_DIR"
    /bin/chmod 700 "$SIGNING_DIR"
    if [[ -e "$LEGACY_PASSWORD_PATH" ]]; then
      print -u2 -- "WARNING: legacy plaintext password file exists at $LEGACY_PASSWORD_PATH; run delete before creating a new identity."
    fi
    print_create_steps
    ;;
  status)
    residue_ok=1
    check_residue || residue_ok=0
    if [[ ! -e "$KEYCHAIN" ]]; then
      print -u2 -- "No local signing keychain at $KEYCHAIN"
      if (( ! ENV_KEYCHAIN_OVERRIDE )); then
        print -u2 -- "Checked $DEFAULT_KEYCHAIN_DB and $DEFAULT_KEYCHAIN_LEGACY (either suffix is accepted)."
      fi
      if (( residue_ok == 0 )); then
        print -u2 -- "Residue must be removed with: zsh Scripts/keyline-local-signing.sh delete"
        exit 1
      fi
      print -u2 -- "Create the identity via Keychain Access Certificate Assistant; see: zsh Scripts/keyline-local-signing.sh create"
      exit 1
    fi
    warn_ambiguous_keychain
    if (( residue_ok == 0 )); then
      print -u2 -- "Refusing to report a clean signing state: remove residual password/key material and rotate the identity."
      exit 1
    fi
    if ! fp="$(fingerprint)"; then
      print -u2 -- "Identity not found in $KEYCHAIN"
      print -u2 -- "The keychain exists but has no '$IDENTITY' certificate. Create it inside this keychain with"
      print -u2 -- "Keychain Access > Certificate Assistant > Create a Certificate... (Certificate Name: $IDENTITY; Self Signed Root; Code Signing; Validity: 3650 days)."
      exit 1
    fi
    print "Keychain: $KEYCHAIN"
    print "Identity: $IDENTITY"
    print "Certificate SHA-1: $fp"
    print "Private key: created and stored by Keychain Access inside the local keychain; no plaintext password or temporary key/p12 file is used by this script."
    print "Note: the keychain password must not be saved in files, environment variables or shell history; this script never accepts or passes the keychain password, and builds use interactive unlock/codesign authorization only."
    ;;
  fingerprint)
    if [[ ! -e "$KEYCHAIN" ]]; then
      print -u2 -- "No local signing keychain at $KEYCHAIN"
      exit 1
    fi
    warn_ambiguous_keychain
    fingerprint || { print -u2 -- "Identity not found in $KEYCHAIN"; exit 1; }
    ;;
  delete)
    cleanup_residue
    deleted=0
    if (( ENV_KEYCHAIN_OVERRIDE )); then
      delete_targets=("$KEYCHAIN")
    else
      delete_targets=("$DEFAULT_KEYCHAIN_DB" "$DEFAULT_KEYCHAIN_LEGACY")
    fi
    for target_path in "${delete_targets[@]}"; do
      if [[ -e "$target_path" ]]; then
        /usr/bin/security delete-keychain "$target_path"
        deleted=1
      fi
    done
    if (( deleted == 0 )); then
      print "No local signing keychain to delete."
    fi
    print "Deleted local signing keychain and any legacy password/temp key residue. Existing TCC/helper approvals will require a new identity and reinstall."
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage
    exit 64
    ;;
esac
