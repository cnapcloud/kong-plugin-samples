# test.sh 와 gen-jwks.sh 가 같이 쓰는 함수 (source 해서 쓴다). openssl 만 필요하다.
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
hex2bin() { printf "$(sed 's/../\\x&/g')"; }
new_rsa_key() { openssl genrsa -out "$1" 2048 2>/dev/null; }
jwk_for() { # jwk_for <pem> <kid>  -> RSA 공개키 JWK (한 줄 JSON)
  local n
  n=$(openssl rsa -in "$1" -noout -modulus | sed 's/^Modulus=//' | hex2bin | b64url)
  printf '{"kty":"RSA","use":"sig","alg":"RS256","kid":"%s","n":"%s","e":"AQAB"}' "$2" "$n"
}
