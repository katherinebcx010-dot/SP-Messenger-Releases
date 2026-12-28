#!/usr/bin/env bash
# Administrative release gate, no application source or signing keys.
set -euo pipefail
fail() { echo "::error::$1" >&2; exit 1; }
repo='katherinebcx010-dot/SP-Messenger-Releases'
cert='453b5178508107a62f35b778d24c527aff6e548a48f5ea0650fb97dfe23fdaa2'
[[ "${GITHUB_REPOSITORY:-}" == "$repo" && "${GITHUB_REF:-}" == refs/heads/main ]] || fail 'Repositorio o rama no autorizados'
[[ "$VERSION" =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]] || fail 'Version invalida'
[[ "$VERSION_CODE" =~ ^[1-9][0-9]{0,8}$ && "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || fail 'Codigo de version o SHA-256 invalido'
MODE="${MODE:-verify_public}"
case "$MODE" in
  verify_public) draft=false ;;
  verify_draft|publish_draft)
    draft=true
    [[ "${GITHUB_ACTOR:-}" == katherinebcx010-dot && "${GITHUB_TRIGGERING_ACTOR:-${GITHUB_ACTOR:-}}" == katherinebcx010-dot ]] || fail 'Solo la titular puede verificar o publicar borradores'
    ;;
  *) fail 'Modo invalido' ;;
esac
(( VERSION_CODE >= 84 )) || fail 'VersionCode inferior a la base verificada'
tag="v$VERSION"
asset="SP_Messenger_${VERSION}.apk"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tools_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[[ -n "$tools_root" ]] || fail 'Android SDK no disponible'
signer="$(find "$tools_root/build-tools" -name apksigner | sort -V | tail -n 1)"
[[ -x "$signer" && -x "$(dirname "$signer")/aapt" ]] || fail 'Herramientas Android no disponibles'
aapt="$(dirname "$signer")/aapt"
metadata() {
  gh release view "$1" -R "$repo" --json databaseId,tagName,isDraft,isPrerelease,assets
}
check_metadata() {
  jq -e --arg tag "$1" --arg asset "$2" --argjson draft "$3" \
    '.tagName == $tag and .isDraft == $draft and .isPrerelease == false and (.assets | length == 1) and .assets[0].name == $asset and .assets[0].size > 0' "$4" >/dev/null
}
check_apk() {
  local apk="$1" expected_version="$2" signature manifest code digest
  signature="$("$signer" verify --verbose --print-certs "$apk")" || fail "Verificacion criptografica fallida"
  printf '%s\n' "$signature" >&2
  digest="$(printf '%s\n' "$signature" | sed -En 's/^(Signer #[0-9]+|V2 Signer:)( certificate SHA-256 digest: )([0-9a-fA-F]{64})$/\3/p')"
  grep -Fxq 'Number of signers: 1' <<< "$signature" || fail 'Se requiere un unico firmante'
  [[ "${digest,,}" == "$cert" ]] || fail 'Firma original no coincide o existe mas de un firmante'
  printf '%s\n' "$signature" | grep -Eq '^Verified using v(2|3|3\.1) scheme .*: true$' || fail 'Firma APK moderna no verificada'
  manifest="$("$aapt" dump badging "$apk" | sed -n '/^package: /p')" || fail "Manifiesto Android no verificable"
  printf '%s\n' "$manifest" >&2
  [[ "$manifest" == "package: name='chat.sp.verde2' versionCode='"* ]] || fail 'Paquete Android incorrecto'
  [[ "$manifest" == *" versionName='$expected_version'"* ]] || fail 'VersionName no coincide'
  code="$(printf '%s\n' "$manifest" | sed -n "s/.* versionCode='\([0-9]\+\)'.*/\1/p")"
  [[ "$code" =~ ^[1-9][0-9]{0,8}$ ]] || fail 'VersionCode invalido'
  printf '%s\n' "$code"
}
metadata "$tag" > "$work/release.json"
check_metadata "$tag" "$asset" "$draft" "$work/release.json" || fail 'Release no valido: se requiere exactamente una APK, sin otros archivos ni pre-release'
if [[ "$draft" == true ]]; then
  release_id="$(jq -er '.databaseId | select(type == "number" and . > 0)' "$work/release.json")"
  gh api "repos/$repo/releases/$release_id" > "$work/draft-original.json"
  jq -e --arg tag "$tag" --arg asset "$asset" --arg sha "sha256:$EXPECTED_SHA256" --argjson id "$release_id" '
    .id == $id and .tag_name == $tag and .draft == true and .prerelease == false and
    (.assets | length == 1) and .assets[0].name == $asset and .assets[0].state == "uploaded" and
    .assets[0].size > 0 and .assets[0].digest == $sha
  ' "$work/draft-original.json" >/dev/null || fail 'El borrador debe tener una unica APK con el SHA-256 esperado registrado por GitHub'
fi
gh release download "$tag" -R "$repo" --pattern "$asset" --dir "$work"
apk="$work/$asset"
printf '%s  %s\n' "$EXPECTED_SHA256" "$apk" | sha256sum --check
code="$(check_apk "$apk" "$VERSION")"
[[ "$code" == "$VERSION_CODE" ]] || fail 'VersionCode no coincide'
echo "PASS: SHA-256, firma original, paquete y version $VERSION ($code)"
if [[ "$draft" == true ]]; then
  latest="$(gh release view -R "$repo" --json tagName --jq .tagName)"
  [[ "$latest" =~ ^v(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]] || fail 'No se puede verificar la version anterior'
  [[ "$latest" != "$tag" && "$(printf '%s\n' "$latest" "$tag" v1.7.23 | sort -V | tail -1)" == "$tag" && "$tag" != v1.7.23 ]] || fail 'La version debe ser posterior a la estable y a 1.7.23'
  previous_version="${latest#v}"
  previous_asset="SP_Messenger_${previous_version}.apk"
  metadata "$latest" > "$work/latest.json"
  check_metadata "$latest" "$previous_asset" false "$work/latest.json" || fail 'No se pudo verificar el release estable'
  mkdir "$work/previous"
  gh release download "$latest" -R "$repo" --pattern "$previous_asset" --dir "$work/previous"
  old_code="$(check_apk "$work/previous/$previous_asset" "$previous_version")"
  (( VERSION_CODE > old_code && VERSION_CODE > 84 )) || fail 'VersionCode debe aumentar'
  gh api "repos/$repo/releases/$release_id" > "$work/draft-recheck.json"
  fingerprint() {
    jq -cS '{id,tag_name,target_commitish,name,body,draft,prerelease,assets:[.assets[]|{id,name,state,size,digest,updated_at}]}' "$1"
  }
  [[ "$(fingerprint "$work/draft-original.json")" == "$(fingerprint "$work/draft-recheck.json")" ]] || fail 'El borrador cambio durante la verificacion'
  [[ "$(gh release view -R "$repo" --json tagName --jq .tagName)" == "$latest" ]] || fail 'La version estable cambio'
  echo "PASS: borrador verificado, version anterior $latest ($old_code), nueva version $tag ($VERSION_CODE)"
  if [[ "$MODE" == publish_draft ]]; then
    gh api --method PATCH "repos/$repo/releases/$release_id" -F draft=false -f make_latest=true > "$work/published.json"
    jq -e --arg tag "$tag" --arg asset "$asset" --arg sha "sha256:$EXPECTED_SHA256" --argjson id "$release_id" '
      .id == $id and .tag_name == $tag and .draft == false and .prerelease == false and
      (.assets | length == 1) and .assets[0].name == $asset and .assets[0].digest == $sha
    ' "$work/published.json" >/dev/null || fail 'Respuesta inesperada despues de publicar: revisar estado en GitHub'
    echo "PUBLICADA: $tag"
  else
    echo 'Borrador verificado: no se publico ni modifico.'
  fi
else
  echo 'Modo solo lectura: ninguna publicacion modificada.'
fi
