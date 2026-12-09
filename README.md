# Movie Info API

TMDB에서 인기 영화 정보를 가져와 저장·조회하고, 자연어 요청으로 영화를 추천하는 Spring Boot REST API 서버입니다.

- API 문서 (Swagger): http://13.209.73.123:8080/swagger-ui/index.html

## 기술 스택

| 구분 | 사용 기술 |
|---|---|
| Language | Java 17 |
| Framework | Spring Boot 4.1, Spring Data JPA |
| Database | MySQL 8 |
| AI | 솔트룩스 LUXIA Cloud, Spring AI + Google Gemini |
| 외부 API | TMDB API |
| Secret 관리 | HashiCorp Vault (KV, Database 동적 자격증명, AppRole) |
| 배포 | AWS EC2, Docker Compose |
| CI/CD | GitHub Actions, GitHub Container Registry |

## API

| Method | Endpoint | 설명 |
|---|---|---|
| POST | `/tmdb/save` | TMDB 인기 영화 저장. 이미 있는 영화는 최신 정보로 갱신 |
| GET | `/movies` | 영화 목록 조회 (`?title=`로 제목 검색) |
| GET | `/movies/{id}` | 영화 상세 조회. 없으면 404 |
| POST | `/recommend` | 자연어 요청으로 저장된 영화 중에서 추천. IP당 하루 20회 |

## 구조

```
Controller ─▶ Service ─▶ Repository ─▶ MySQL
                 ├─▶ TmdbClient ─▶ TMDB API
                 └─▶ MovieRecommender ─▶ LUXIA / Gemini
```

## AI 영화 추천

```
POST /recommend  { "message": "평점 높은 액션 영화 하나만" }
   │
   ├─ 사용량 확인 (IP당 하루 20회, 초과 시 429)
   │
   └─ MovieRecommender (설정에 따라 하나가 주입됨)
        ├─ LUXIA  : 질문에서 장르·평점 조건을 뽑아 DB에서 후보를 검색해 요청과 함께 전달 (RAG) → LLM은 그 안에서 선택
        └─ Gemini : LLM이 searchMovies 도구를 호출해 DB에서 후보 조회 (Function Calling)
```

- **모델 교체**: `MovieRecommender` 인터페이스와 `@ConditionalOnProperty`로, 설정(`AI_PROVIDER`)만 바꿔 모델을 교체합니다
- **환각 방지**: DB에 있는 영화 안에서만 추천합니다
- **비용 관리**: 호출 횟수·입력 길이를 제한하고, LLM에 넘기는 줄거리는 150자로 줄였습니다

응답 시간 (같은 질문 기준, 평균)

| 모델 | 호출 방식 | 응답 시간 |
|---|---|---|
| gemini-3.5-flash | 도구 호출 | 39.4초 |
| gemini-3.5-flash-lite | 도구 호출 | 3.2초 |
| gemini-3.5-flash-lite | 후보 전달 | 1.5초 |
| luxia3 (LUXIA Cloud) | 후보 전달 | 2.0초 |

## Secret 관리 (HashiCorp Vault)

앱이 API 키와 DB 비밀번호를 직접 들고 있지 않고, 실행할 때 Vault에서 받아 씁니다.

```
app ──(AppRole 로그인: role_id + secret_id)──▶ Vault
 │                                              ├─ KV       secret/movie : TMDB·Gemini·LUXIA API 키
 │                                              └─ Database movie-app    : 요청마다 새 MySQL 계정 생성
 └──(Vault가 만든 일회성 계정으로 접속)──────────▶ MySQL
```

| 항목 | 전 | 후 |
|---|---|---|
| API 키 | `.env` 평문 → 컨테이너 환경변수 | Vault KV에 암호화 저장, 앱이 시작할 때 조회 |
| DB 계정 | `root` 고정 비밀번호 공유 | 앱이 뜰 때마다 Vault가 새 계정 발급 (TTL 1시간, 최대 24시간), 앱 종료 시 삭제 |
| Vault의 DB 관리 계정 | – | 권한을 `movie_db` + 계정 생성으로 제한, 비밀번호는 `rotate-root`로 Vault만 알게 교체 |
| 앱 인증 | – | AppRole. secret_id와 토큰을 Compose 네트워크 대역(`172.28.0.0/24`)에서만 쓸 수 있게 제한 |
| 권한 | – | 정책 `movie-api`: 자기 API 키 읽기, 자기 DB 계정 발급·연장·반납만 허용 |

초기 설정은 [`scripts/vault-setup.sh`](scripts/vault-setup.sh) 하나로 자동화했습니다. init·unseal → KV 등록 → DB 엔진·역할 → 정책 → AppRole 발급 순서이고, 여러 번 실행해도 결과가 같습니다.

**검증 결과**

- 앱 컨테이너 환경변수에 API 키·DB 비밀번호가 없음 (`docker inspect`)
- 실행 중에는 MySQL에 `v-approle-movie-app-...` 계정이 생기고, 앱을 종료하면 삭제되며, 재시작하면 다른 이름으로 새로 생성됨
- AppRole 토큰으로 `secret/movie` 쓰기, 다른 경로 읽기, DB 관리 설정 읽기를 시도하면 모두 거부됨
- 같은 role_id·secret_id라도 Compose 네트워크 밖에서 로그인하면 거부됨 (`unauthorized by CIDR restrictions`)

**한계와 다음 단계**

- 아직 `.env`에 secret_id가 있습니다. 처음 비밀값을 어떻게 전달하느냐 하는 문제(secret zero)가 남아 있으며, 네트워크 대역 제한으로 피해 범위만 줄였습니다.
- Vault가 재시작되면 잠긴(sealed) 상태가 되어 `sh scripts/vault-setup.sh unseal`이 필요합니다. 운영 환경이라면 KMS 같은 auto-unseal을 씁니다.
- DB 계정의 최대 TTL(24시간)이 지나면 계정이 삭제됩니다. 24시간 넘게 켜 두는 서비스라면, 만료 전에 새 계정을 받아 커넥션 풀에 바꿔 끼우는 처리가 필요합니다.
- 같은 네트워크 안의 통신이라 TLS를 생략했습니다.
- 현재 로컬 Docker Compose 환경에서 구축·검증했고, EC2 배포 파이프라인은 아직 기존 방식(GitHub Secrets → `.env`)입니다.

## CI/CD

```
push (main)
  ├─ test       : MySQL 컨테이너를 띄워 테스트
  ├─ build-push : Docker 이미지 빌드 → GHCR 업로드
  └─ deploy     : EC2에 SSH 접속 → 앱 컨테이너만 새 이미지로 교체
```

- 배포하는 동안에만 GitHub Actions 러너 IP를 보안 그룹에 허용하고, 끝나면 삭제합니다 (최소 권한 IAM)
- API 키는 GitHub Secrets로 관리합니다

## 실행 방법

`.env`에 값을 채운 뒤 Docker Compose로 실행합니다. (`.env`는 저장소에 올라가지 않습니다)

```properties
DB_PASSWORD=your_password
TMDB_API_KEY=your_tmdb_api_key
LUXIA_API_KEY=your_luxia_api_key
GEMINI_API_KEY=your_gemini_api_key
```

```bash
docker compose up -d db vault     # MySQL과 Vault 실행
sh scripts/vault-setup.sh         # Vault 초기 설정 (.env의 키를 Vault로 옮기고 AppRole 발급)
docker compose up -d --build app  # 앱 실행 (Vault에서 키와 DB 계정을 받아 시작)
```

IDE에서 바로 실행하거나 테스트할 때는 Vault 없이 `.env` 값을 사용합니다. (`VAULT_ENABLED` 기본값 false)
