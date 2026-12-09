#!/bin/sh
# Vault 초기 설정 자동화 스크립트
#
# 하는 일 (여러 번 실행해도 결과가 같도록 작성)
#   1. Vault 초기화(init) 및 unseal
#   2. KV 저장소에 API 키 등록 (secret/movie)
#   3. database 엔진: MySQL에 Vault 전용 관리 계정을 만들고, 앱용 동적 계정 역할(movie-app) 등록
#   4. 최소 권한 정책(movie-api) 작성
#   5. AppRole(movie-api) 발급 → role_id / secret_id를 .env에 기록
#
# 사용법 (프로젝트 루트에서)
#   docker compose up -d db vault
#   sh scripts/vault-setup.sh           # 전체 설정
#   sh scripts/vault-setup.sh unseal    # 재시작 후 잠긴(sealed) Vault만 다시 열기
set -eu

# Windows Git Bash가 /root 같은 경로를 C:/... 로 바꾸지 않도록
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")/.."

ENV_FILE=.env
KEYS_DIR=vault/keys
INIT_FILE=$KEYS_DIR/init.txt
APP_NET_CIDR=172.28.0.0/24

log() { printf '[vault-setup] %s\n' "$*"; }
die() { printf '[vault-setup] 오류: %s\n' "$*" >&2; exit 1; }

# .env에서 KEY의 값을 읽는다 (값에 '='가 있어도 그대로)
env_get() {
  grep -E "^$1=" "$ENV_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

# .env의 KEY를 새 값으로 바꾼다 (줄이 중복되지 않게)
env_set() {
  tmp=$(mktemp)
  grep -v -E "^$1=" "$ENV_FILE" > "$tmp" || true
  printf '%s=%s\n' "$1" "$2" >> "$tmp"
  cat "$tmp" > "$ENV_FILE"
  rm -f "$tmp"
}

# vault 컨테이너 안에서 vault CLI 실행
v() { docker compose exec -T vault vault "$@"; }

vault_status_rc() {
  rc=0
  v status > /dev/null 2>&1 || rc=$?
  echo "$rc"
}

wait_for_vault() {
  i=0
  while [ "$(vault_status_rc)" = "1" ]; do
    i=$((i + 1))
    [ "$i" -gt 30 ] && die "vault 컨테이너에 연결할 수 없습니다. 'docker compose up -d vault'를 먼저 실행하세요."
    sleep 2
  done
}

load_init_file() {
  [ -f "$INIT_FILE" ] || die "$INIT_FILE 이 없습니다. 이 Vault를 초기화한 키 파일이 필요합니다."
  UNSEAL_KEY=$(grep '^UNSEAL_KEY=' "$INIT_FILE" | cut -d= -f2-)
  ROOT_TOKEN=$(grep '^ROOT_TOKEN=' "$INIT_FILE" | cut -d= -f2-)
}

unseal() {
  if v status 2>/dev/null | grep -q 'Sealed *false'; then
    log "이미 unseal 상태입니다."
    return
  fi
  load_init_file
  # 키가 명령줄 인자(프로세스 목록)에 남지 않도록 표준입력으로 전달
  printf '%s' "$UNSEAL_KEY" | v write sys/unseal key=- > /dev/null
  log "unseal 완료"
}

# ---------------------------------------------------------------
# 1. 초기화 + unseal
# ---------------------------------------------------------------
init_and_unseal() {
  wait_for_vault
  if v status 2>/dev/null | grep -q 'Initialized *true'; then
    log "이미 초기화된 Vault입니다."
  else
    log "Vault 초기화 (데모용: 키 1개 중 1개로 unseal)"
    out=$(v operator init -key-shares=1 -key-threshold=1)
    UNSEAL_KEY=$(printf '%s\n' "$out" | grep 'Unseal Key 1:' | awk '{print $NF}' | tr -d '\r')
    ROOT_TOKEN=$(printf '%s\n' "$out" | grep 'Initial Root Token:' | awk '{print $NF}' | tr -d '\r')
    [ -n "$UNSEAL_KEY" ] && [ -n "$ROOT_TOKEN" ] || die "init 결과를 읽지 못했습니다."
    mkdir -p "$KEYS_DIR"
    ( umask 077; printf 'UNSEAL_KEY=%s\nROOT_TOKEN=%s\n' "$UNSEAL_KEY" "$ROOT_TOKEN" > "$INIT_FILE" )
    log "unseal 키와 root 토큰을 $INIT_FILE 에 저장했습니다 (git에서 제외됨)."
  fi
  unseal
  load_init_file
  # 이후 명령은 root 토큰으로 실행 (컨테이너 안 토큰 파일에만 저장하고 마지막에 지운다)
  printf '%s\n' "$ROOT_TOKEN" | v login -no-print - > /dev/null
}

# ---------------------------------------------------------------
# 2. KV: API 키 등록
# ---------------------------------------------------------------
setup_kv() {
  v secrets list | grep -q '^secret/' || v secrets enable -path=secret kv-v2 > /dev/null

  tmdb=$(env_get TMDB_API_KEY)
  gemini=$(env_get GEMINI_API_KEY)
  luxia=$(env_get LUXIA_API_KEY)

  if [ -z "$tmdb" ]; then
    if v kv get secret/movie > /dev/null 2>&1; then
      log "KV: .env에 키가 없어 기존 secret/movie 값을 유지합니다."
      return
    fi
    die ".env에 TMDB_API_KEY가 없습니다. Vault에 넣을 원본 값이 필요합니다."
  fi

  # 값이 명령줄 인자에 남지 않도록 표준입력(JSON)으로 전달
  printf '{"TMDB_API_KEY":"%s","GEMINI_API_KEY":"%s","LUXIA_API_KEY":"%s"}' \
    "$tmdb" "$gemini" "$luxia" | v kv put secret/movie - > /dev/null
  log "KV: secret/movie 에 API 키 3개 등록"
}

# ---------------------------------------------------------------
# 3. database 엔진: MySQL 동적 계정
# ---------------------------------------------------------------
setup_database() {
  v secrets list | grep -q '^database/' || v secrets enable database > /dev/null

  if v read database/config/movie-db > /dev/null 2>&1; then
    log "database: 연결 설정이 이미 있습니다 (관리 계정 비밀번호는 Vault만 알고 있음)."
  else
    db_root_pw=$(env_get DB_PASSWORD)
    [ -n "$db_root_pw" ] || die ".env에 DB_PASSWORD(MySQL root)가 없습니다."

    # Vault 전용 관리 계정: 앱 DB 권한 + 계정 생성 권한만. root는 사람이 관리용으로 남겨 둔다.
    admin_pw=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
    docker compose exec -T db sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD"' 2>/dev/null <<SQL
CREATE USER IF NOT EXISTS 'vault-admin'@'%' IDENTIFIED BY '$admin_pw';
ALTER USER 'vault-admin'@'%' IDENTIFIED BY '$admin_pw';
GRANT CREATE USER ON *.* TO 'vault-admin'@'%';
GRANT ALL PRIVILEGES ON movie_db.* TO 'vault-admin'@'%' WITH GRANT OPTION;
SQL

    v write database/config/movie-db \
      plugin_name=mysql-database-plugin \
      connection_url='{{username}}:{{password}}@tcp(db:3306)/' \
      allowed_roles=movie-app \
      username=vault-admin \
      password="$admin_pw" > /dev/null

    # 관리 계정 비밀번호를 Vault가 새로 바꿔서, 이제 사람도 모르게 만든다
    v write -f database/rotate-root/movie-db > /dev/null
    log "database: vault-admin 계정 생성 후 비밀번호를 Vault가 교체(rotate-root)"
  fi

  # 앱이 요청할 때마다 새 MySQL 계정을 만들고, 기한이 지나거나 반납하면 삭제
  v write database/roles/movie-app \
    db_name=movie-db \
    creation_statements="CREATE USER '{{name}}'@'%' IDENTIFIED BY '{{password}}'; GRANT ALL PRIVILEGES ON movie_db.* TO '{{name}}'@'%';" \
    revocation_statements="DROP USER IF EXISTS '{{name}}'@'%';" \
    default_ttl=1h \
    max_ttl=24h > /dev/null
  log "database: 역할 movie-app (TTL 1시간, 최대 24시간)"
}

# ---------------------------------------------------------------
# 4. 최소 권한 정책
# ---------------------------------------------------------------
setup_policy() {
  v policy write movie-api - > /dev/null <<'HCL'
# 영화 API가 할 수 있는 일: 자기 API 키 읽기, 자기 DB 계정 발급받기, 받은 계정 연장·반납
path "secret/data/movie" {
  capabilities = ["read"]
}
path "database/creds/movie-app" {
  capabilities = ["read"]
}
path "sys/leases/renew" {
  capabilities = ["update"]
}
path "sys/leases/revoke" {
  capabilities = ["update"]
}
HCL
  log "정책: movie-api (위 4개 경로 외에는 모두 거부)"
}

# ---------------------------------------------------------------
# 5. AppRole
# ---------------------------------------------------------------
setup_approle() {
  v auth list | grep -q '^approle/' || v auth enable approle > /dev/null

  # secret_id와 토큰은 compose 네트워크(movie-net) 안에서만 쓸 수 있다.
  # .env가 유출되더라도 다른 곳에서는 로그인할 수 없다.
  v write auth/approle/role/movie-api \
    token_policies=movie-api \
    token_ttl=1h \
    token_max_ttl=24h \
    secret_id_bound_cidrs="$APP_NET_CIDR" \
    token_bound_cidrs="$APP_NET_CIDR" > /dev/null

  role_id=$(v read -field=role_id auth/approle/role/movie-api/role-id | tr -d '\r')
  secret_id=$(v write -f -field=secret_id auth/approle/role/movie-api/secret-id | tr -d '\r')

  [ -f "$ENV_FILE" ] || : > "$ENV_FILE"
  env_set VAULT_ROLE_ID "$role_id"
  env_set VAULT_SECRET_ID "$secret_id"
  log "AppRole: movie-api 발급, role_id/secret_id를 $ENV_FILE 에 기록"
}

cleanup_token() {
  docker compose exec -T vault rm -f /root/.vault-token > /dev/null 2>&1 || true
}

case "${1:-setup}" in
  unseal)
    wait_for_vault
    unseal
    ;;
  setup)
    trap cleanup_token EXIT
    init_and_unseal
    setup_kv
    setup_database
    setup_policy
    setup_approle
    log "완료. 'docker compose up -d app' 으로 앱을 실행하세요."
    ;;
  *)
    die "알 수 없는 명령: $1 (setup | unseal)"
    ;;
esac
