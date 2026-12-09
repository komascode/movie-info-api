# Vault 서버 설정 (dev 모드가 아닌 server 모드)
# dev 모드는 메모리에만 저장하고 자동 unseal 되어 편하지만, 재시작하면 모든 비밀값이 사라진다.

# 비밀값은 암호화된 상태로 컨테이너 볼륨(/vault/file)에 저장
storage "file" {
  path = "/vault/file"
}

# compose 내부 네트워크에서만 접근 (호스트 포트는 열지 않음)
# 같은 네트워크 안의 통신이라 TLS는 생략했다. 외부에 노출한다면 TLS가 필수다.
listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = 1
}

api_addr = "http://vault:8200"

# 컨테이너에서는 메모리 잠금(mlock) 권한이 없으므로 끈다
disable_mlock = true

ui = false
