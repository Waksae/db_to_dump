#!/usr/bin/env bash
set -Eeuo pipefail

#############################################
# 0) 기본 설정 (필요에 따라 수정)
#############################################
# 덤프 저장(우분투 로컬) 경로
UBUNTU_BACKUP_DIR="${UBUNTU_BACKUP_DIR:-/tmp/db_backups}"

# 윈도우 저장 경로 (WSL일 때만 사용: /mnt/c/Users/… 형태)
WINDOWS_MNT_PATH="${WINDOWS_MNT_PATH:-/mnt/c/Backups/db}"

# 리모트 전송(우분투 -> 윈도우)용 SSH 설정 (WSL이 아닌 경우 사용)
WIN_SSH_USER="${WIN_SSH_USER:-YourWinUser}"
WIN_SSH_HOST="${WIN_SSH_HOST:-192.168.101.216}"   # 윈도우 PC IP
WIN_SSH_PORT="${WIN_SSH_PORT:-22}"
WIN_SSH_DEST_DIR="${WIN_SSH_DEST_DIR:-C:/Backups/db}"  # 윈도우 쪽 실제 경로

# 보관일수(우분투 로컬 백업 폴더에서 오래된 것 삭제)
RETENTION_DAYS="${RETENTION_DAYS:-7}"

# 타임스탬프
TS="$(date +%Y-%m-%d_%H%M%S)"

#############################################
# 1) MariaDB 접속 정보
#############################################
MHOST="${MARIADB_HOST:-127.0.0.1}"
MPORT="${MARIADB_PORT:-3306}"
MUSER="${MARIADB_USER:-root}"
MPASS="${MARIADB_PASSWORD:-}"       # 비우면 -p 프롬프트 또는 ~/.my.cnf 사용
# 비우면 서버 전체 덤프, 특정 DB만 원하면 이름 지정
MDB="${MARIADB_DB:-}"               # 예: ODS_DB

#############################################
# 2) PostgreSQL 접속 정보
#############################################
PGHOST="${PG_HOST:-127.0.0.1}"
PGPORT="${PG_PORT:-5432}"
PGUSER="${PG_USER:-postgres}"
PGPASS="${PG_PASSWORD:-}"           # 비우면 PGPASSFILE 또는 ~/.pgpass 사용
# 비우면 서버 전체(pg_dumpall), 특정 DB만 원하면 이름 지정
PGDB="${PG_DB:-}"                   # 예: rec_db

#############################################
# 내부 유틸
#############################################
log() { echo "[$(date +%H:%M:%S)] $*"; }
ensure_bin() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERR: '$1' 명령이 필요합니다."; exit 1; }
}

mkdir -p "$UBUNTU_BACKUP_DIR"

#############################################
# 3) MariaDB 덤프
#############################################
dump_mariadb() {
  ensure_bin mariadb-dump || ensure_bin mysqldump
  local base="mariadb-dump"
  command -v mariadb-dump >/dev/null 2>&1 || base="mysqldump"

  local opts="--single-transaction --quick --routines --events --triggers --set-gtid-purged=OFF"
  local auth="-h ${MHOST} -P ${MPORT} -u ${MUSER}"

  if [[ -n "$MPASS" ]]; then
    auth="${auth} -p${MPASS}"
  fi

  if [[ -n "$MDB" ]]; then
    local out="${UBUNTU_BACKUP_DIR}/maria_${MDB}_${TS}.sql.gz"
    log "MariaDB: ${MDB} 덤프 → ${out}"
    bash -lc "${base} ${auth} --databases '${MDB}' ${opts} | gzip > '${out}'"
  else
    local out="${UBUNTU_BACKUP_DIR}/maria_all_${TS}.sql.gz"
    log "MariaDB: 서버 전체 덤프 → ${out}"
    bash -lc "${base} ${auth} --all-databases ${opts} | gzip > '${out}'"
  fi
}

#############################################
# 4) PostgreSQL 덤프
#############################################
dump_postgres() {
  ensure_bin pg_dump
  ensure_bin pg_dumpall
  local envcmd=""
  if [[ -n "$PGPASS" ]]; then
    envcmd="PGPASSWORD='${PGPASS}'"
  fi

  if [[ -n "$PGDB" ]]; then
    local out="${UBUNTU_BACKUP_DIR}/pg_${PGDB}_${TS}.dump"
    log "PostgreSQL: ${PGDB} 덤프(Fc) → ${out}"
    bash -lc "${envcmd} pg_dump -h '${PGHOST}' -p '${PGPORT}' -U '${PGUSER}' -d '${PGDB}' -Fc -Z 9 -f '${out}'"
  else
    local out_globals="${UBUNTU_BACKUP_DIR}/pg_globals_${TS}.sql"
    local out_all="${UBUNTU_BACKUP_DIR}/pg_all_${TS}.sql"
    log "PostgreSQL: 글로벌 오브젝트 덤프 → ${out_globals}"
    bash -lc "${envcmd} pg_dumpall -h '${PGHOST}' -p '${PGPORT}' -U '${PGUSER}' -g > '${out_globals}'"
    log "PostgreSQL: 서버 전체(SQL) 덤프 → ${out_all}"
    bash -lc "${envcmd} pg_dumpall -h '${PGHOST}' -p '${PGPORT}' -U '${PGUSER}' > '${out_all}'"
  fi
}

#############################################
# 5) 윈도우로 복사
#############################################
copy_to_windows() {
  # (A) WSL 환경: /mnt/c 가 있으면 직접 복사
  if [[ -d "/mnt/c" && -n "${WINDOWS_MNT_PATH}" ]]; then
    local dst="${WINDOWS_MNT_PATH%/}"
    mkdir -p "${dst}"
    log "WSL 감지: ${UBUNTU_BACKUP_DIR} → ${dst} 로 복사"
    cp -f "${UBUNTU_BACKUP_DIR}/"*_"${TS}".* "${dst}" 2>/dev/null || true
    # Maria / PG 모두 실행된 경우, TS가 같은 파일들만 복사됨
  else
    # (B) 리모트 우분투 → 윈도우 PC(SSH 서버 구동 필요: OpenSSH Server)
    ensure_bin scp
    log "SCP 전송: ${UBUNTU_BACKUP_DIR}/*_${TS}.* → ${WIN_SSH_USER}@${WIN_SSH_HOST}:${WIN_SSH_DEST_DIR}"
    # 경로에 공백 있을 수 있으므로 따옴표 처리
    scp -P "${WIN_SSH_PORT}" "${UBUNTU_BACKUP_DIR}/"*_"${TS}".* \
        "${WIN_SSH_USER}@${WIN_SSH_HOST}":"${WIN_SSH_DEST_DIR}"
  fi
}

#############################################
# 6) 오래된 파일 정리(우분투 로컬)
#############################################
cleanup_old() {
  log "보관기간 ${RETENTION_DAYS}일 초과 파일 정리: ${UBUNTU_BACKUP_DIR}"
  find "${UBUNTU_BACKUP_DIR}" -type f -mtime "+${RETENTION_DAYS}" -print -delete || true
}

#############################################
# 실행
#############################################
dump_mariadb
dump_postgres
copy_to_windows
cleanup_old
log "완료!"
