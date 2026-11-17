"""JWKS(RSA) 를 PEM(SubjectPublicKeyInfo) 목록으로 바꾼다. 표준 라이브러리만 쓴다.

OpenBao JWT auth 의 jwt_validation_pubkeys 에 클러스터 ServiceAccount 서명 공개키를 넣는 데 쓴다 (ADR 0016).
"""
import base64
import json


def _b64int(value):
    value += "=" * (-len(value) % 4)
    return int.from_bytes(base64.urlsafe_b64decode(value), "big")


def _der_len(n):
    if n < 128:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def _tlv(tag, value):
    return bytes([tag]) + _der_len(len(value)) + value


def _der_int(i):
    b = i.to_bytes((i.bit_length() + 7) // 8, "big")
    if b[0] & 0x80:
        b = b"\x00" + b
    return _tlv(0x02, b)


def jwks_to_pem(jwks):
    if isinstance(jwks, str):
        jwks = json.loads(jwks)
    out = []
    for key in jwks.get("keys", []):
        if key.get("kty") != "RSA":
            continue
        rsa = _tlv(0x30, _der_int(_b64int(key["n"])) + _der_int(_b64int(key["e"])))
        alg = _tlv(0x30, bytes.fromhex("06092a864886f70d0101010500"))
        spki = _tlv(0x30, alg + _tlv(0x03, b"\x00" + rsa))
        body = base64.b64encode(spki).decode()
        lines = [body[i:i + 64] for i in range(0, len(body), 64)]
        out.append("-----BEGIN PUBLIC KEY-----\n" + "\n".join(lines) + "\n-----END PUBLIC KEY-----\n")
    return out


class FilterModule:
    def filters(self):
        return {"jwks_to_pem": jwks_to_pem, "extract_latest_public_key": extract_latest_public_key}


def extract_latest_public_key(key_data):
    """OpenBao transit/keys/<name> 응답의 data 에서 최신 버전 공개키(PEM)를 꺼낸다."""
    latest = str(key_data["latest_version"])
    return key_data["keys"][latest]["public_key"]
